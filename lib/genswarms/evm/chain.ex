defmodule Genswarms.Evm.Chain do
  @moduledoc """
  Caller-side transaction plumbing over a running `Genswarms.Evm.Signer`: gas reads,
  submit by action key, receipt waiting under the finality policy, deploys and typed view
  calls. Runs in the caller's process (one Task per job), so only nonce-assign + sign +
  broadcast serialize on the signer.

  Every function returns `{:ok, _}` | `{:error, _}`; nothing here raises on chain errors.

      chain = Chain.new(rpc: url, chain_id: 4221, signer: pid, finality: :receipt)
      {:ok, %{hash: h, receipt: r}} = Chain.send(chain, "job-7:resolve", to, calldata, value: fee)

  A timeout does **not** mark the action terminal: the tx may still be pending, the
  signer's sweep keeps it alive, and a retry with the same action key dedups onto it.
  """

  alias Genswarms.Evm.{Abi, Address, Finality, Rpc, Signer}

  @receipt_timeout_ms 120_000
  @receipt_poll_ms 200
  @finalized_receipt_poll_ms 1_000
  @finality_poll_ms 5_000
  @gas_buffer_num 130
  @gas_buffer_den 100

  @enforce_keys [:rpc, :chain_id, :signer]
  defstruct [
    :rpc,
    :chain_id,
    :signer,
    :sender,
    finality: :receipt,
    rpc_mod: Rpc,
    sleep_fn: &Process.sleep/1,
    receipt_timeout_ms: @receipt_timeout_ms
  ]

  @doc """
  Build a chain handle. Options: `:rpc`, `:chain_id`, `:signer` (required), `:finality`,
  `:receipt_timeout_ms`, `:verify` (default false — when true, every endpoint must report
  `chain_id`, and `:min_rpc_endpoints` applies), plus the `:rpc_mod`/`:sleep_fn` seams.
  """
  def new(opts) do
    opts = Map.new(opts)

    if Map.get(opts, :verify, false) do
      Rpc.verify_endpoints!(opts.rpc, opts.chain_id, Map.get(opts, :min_rpc_endpoints, 1))
    end

    chain = struct!(__MODULE__, Map.drop(opts, [:verify, :min_rpc_endpoints]))
    %{chain | sender: chain.sender || Signer.address(chain.signer)}
  end

  @doc """
  Submit idempotently. Resumes a known action before any gas read (estimating an
  already-mined-but-unfinalized retry against latest can revert). Options: `:gas`
  (skip estimation), `:value` (wei), `:gas_price`.
  Returns `{:ok, hash, nonce}` | `{:error, reason}`.
  """
  def submit(%__MODULE__{} = chain, action_key, to, data, opts \\ []) do
    case Signer.known_tx(chain.signer, action_key) do
      {:ok, hash, nonce} -> {:ok, hash, nonce}
      :none -> submit_new(chain, action_key, to, data, opts)
    end
  end

  defp submit_new(chain, action_key, to, data, opts) do
    value = Keyword.get(opts, :value, 0)

    with {:ok, gas_price} <-
           read(fn -> opts[:gas_price] || chain.rpc_mod.gas_price(chain.rpc) end),
         {:ok, gas} <- gas(chain, to, data, value, opts[:gas]) do
      Signer.submit(chain.signer, action_key, %{
        to: to,
        data: data,
        gas: gas,
        gas_price: gas_price,
        value: value
      })
    end
  end

  defp gas(_chain, _to, _data, _value, gas) when is_integer(gas) and gas > 0, do: {:ok, gas}

  defp gas(chain, to, data, value, nil) do
    tx =
      %{from: chain.sender, data: hexdata(data), value: Rpc.int_to_hex(value)}
      |> then(fn tx -> if to == :create, do: tx, else: Map.put(tx, :to, to) end)

    estimate(chain, tx)
  end

  @doc "eth_estimateGas with a 30% buffer."
  def estimate(%__MODULE__{} = chain, tx) do
    case chain.rpc_mod.estimate_gas(chain.rpc, tx) do
      {:ok, est} -> {:ok, div(est * @gas_buffer_num, @gas_buffer_den)}
      {:error, reason} -> {:error, {:estimate_gas_failed, reason}}
    end
  end

  @doc "Submit then wait for the receipt. `{:ok, %{hash, nonce, receipt}}` | `{:error, _}`."
  def send(%__MODULE__{} = chain, action_key, to, data, opts \\ []) do
    with {:ok, hash, nonce} <- submit(chain, action_key, to, data, opts),
         {:ok, receipt} <- await_tx(chain, action_key, hash) do
      {:ok, %{hash: hash, nonce: nonce, receipt: receipt}}
    end
  end

  @doc """
  Deploy `initcode` (creation bytecode ++ encoded constructor args). Waits for the
  receipt and for code at the address. `{:ok, %{address, hash, receipt}}` | `{:error, _}`.
  """
  def deploy(%__MODULE__{} = chain, action_key, initcode, opts \\ []) do
    with {:ok, hash, nonce} <- submit(chain, action_key, :create, initcode, opts),
         {:ok, receipt} <- await_tx(chain, action_key, hash) do
      address =
        case Map.get(receipt, "contractAddress") do
          addr when is_binary(addr) and byte_size(addr) > 2 -> Address.checksum(addr)
          _ -> Address.create_address(chain.sender, nonce)
        end

      {:ok, %{address: address, hash: hash, receipt: receipt}}
    end
  end

  @doc """
  Wait for `hash`'s receipt and tell the signer: success → `mined`, revert → `failed`
  (a later retry re-submits at a fresh nonce). A timeout leaves the row pending.
  """
  def await_tx(%__MODULE__{} = chain, action_key, hash) do
    case await_receipt(chain, hash) do
      {:ok, receipt} ->
        Signer.notify_mined(chain.signer, action_key)
        {:ok, receipt}

      {:reverted, status, receipt} ->
        Signer.notify_failed(chain.signer, action_key)
        {:error, {:reverted, status, receipt}}

      :timeout ->
        {:error, {:receipt_timeout, chain.finality}}

      {:error, _} = error ->
        error
    end
  end

  @doc "Poll for a receipt honoring the finality policy. `{:ok, r}` | `{:reverted, status, r}` | `:timeout`."
  def await_receipt(%__MODULE__{} = chain, hash),
    do: await_receipt(chain, hash, System.monotonic_time(:millisecond) + chain.receipt_timeout_ms)

  def await_receipt(%__MODULE__{} = chain, hash, deadline) do
    if System.monotonic_time(:millisecond) >= deadline do
      :timeout
    else
      case read(fn -> chain.rpc_mod.receipt(chain.rpc, hash) end) do
        {:ok, nil} ->
          poll_ms =
            if chain.finality == :finalized,
              do: @finalized_receipt_poll_ms,
              else: @receipt_poll_ms

          pause(chain, hash, deadline, poll_ms)

        {:ok, %{"status" => status} = receipt} ->
          if Finality.receipt_ready?(chain.finality, chain.rpc_mod, chain.rpc, receipt) do
            if status == "0x1", do: {:ok, receipt}, else: {:reverted, status, receipt}
          else
            pause(chain, hash, deadline, @finality_poll_ms)
          end

        {:error, _} ->
          pause(chain, hash, deadline, @finalized_receipt_poll_ms)
      end
    end
  end

  defp pause(chain, hash, deadline, poll_ms) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)
    chain.sleep_fn.(min(poll_ms, remaining))
    await_receipt(chain, hash, deadline)
  end

  @doc """
  Typed view call: `view(chain, to, "balanceOf", [:address], [addr], [{:uint, 256}])`.
  `{:ok, [values]}` | `{:error, reason}`.
  """
  def view(%__MODULE__{} = chain, to, name, types, args, out_types, block \\ "latest") do
    data = hexdata(Abi.encode_call(name, types, args))

    with {:ok, ret} <- Rpc.call_tx(chain.rpc, %{to: to, data: data}, block) do
      {:ok, Abi.decode_result(out_types, dehex(ret))}
    end
  rescue
    e -> {:error, {:decode_failed, Exception.message(e)}}
  end

  @doc "Three-valued code check: `true` | `false` | `{:error, _}` (an RPC failure is never \"no code\")."
  def has_code?(%__MODULE__{} = chain, addr) do
    case Rpc.call(chain.rpc, "eth_getCode", [addr, "latest"]) do
      {:ok, "0x"} -> false
      {:ok, code} when is_binary(code) and byte_size(code) > 2 -> true
      {:ok, other} -> {:error, {:unexpected_code, other}}
      {:error, _} = error -> error
    end
  end

  defp read(fun) do
    {:ok, fun.()}
  rescue
    e -> {:error, {:rpc_failed, Exception.message(e)}}
  end

  def hexdata(bin) when is_binary(bin), do: "0x" <> Base.encode16(bin, case: :lower)
  def dehex("0x" <> hex), do: Base.decode16!(hex, case: :mixed)
  def dehex(hex) when is_binary(hex), do: Base.decode16!(hex, case: :mixed)
end
