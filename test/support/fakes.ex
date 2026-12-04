defmodule Genswarms.Evm.Test.FakeRpc do
  @moduledoc false
  # Injectable stand-in for the Genswarms.Evm.Rpc surface the signer and chain use.
  @name __MODULE__.Agent

  @initial %{
    chain_nonce: 0,
    sends: [],
    fail_next: nil,
    receipts: %{},
    gas_price: 1_000,
    gas_raises: false,
    receipt_raises: false,
    finalized_head: 0,
    latest: 0,
    estimate: {:ok, 100_000}
  }

  def start do
    case Agent.start(fn -> @initial end, name: @name) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end
  end

  def reset, do: Agent.update(@name, fn _ -> @initial end)

  # Int (fixed) or list (each nonce() read pops one; last value sticks) — the list form
  # models a racer advancing the chain between reconciles.
  def set_chain_nonce(n), do: Agent.update(@name, &Map.put(&1, :chain_nonce, n))
  def set_finalized_head(n), do: Agent.update(@name, &Map.put(&1, :finalized_head, n))
  def set_estimate(v), do: Agent.update(@name, &Map.put(&1, :estimate, v))
  def fail_next(err, times \\ 1), do: Agent.update(@name, &Map.put(&1, :fail_next, {err, times}))

  def set_receipt(hash, rcpt),
    do: Agent.update(@name, fn s -> %{s | receipts: Map.put(s.receipts, hash, rcpt)} end)

  # Reorg seam: the receipt that existed vanishes from the canonical chain.
  def drop_receipt(hash),
    do: Agent.update(@name, fn s -> %{s | receipts: Map.delete(s.receipts, hash)} end)

  def set_receipt_raises(v), do: Agent.update(@name, &Map.put(&1, :receipt_raises, v))
  def set_gas_raises(v), do: Agent.update(@name, &Map.put(&1, :gas_raises, v))

  def sends, do: Agent.get(@name, & &1.sends) |> Enum.reverse()

  def nonce(_rpc, _addr) do
    Agent.get_and_update(@name, fn s ->
      case s.chain_nonce do
        [n] -> {n, %{s | chain_nonce: n}}
        [n | rest] -> {n, %{s | chain_nonce: rest}}
        n -> {n, s}
      end
    end)
  end

  def gas_price(_rpc) do
    if Agent.get(@name, & &1.gas_raises), do: raise("gas_price rpc down")
    Agent.get(@name, & &1.gas_price)
  end

  def estimate_gas(_rpc, _tx), do: Agent.get(@name, & &1.estimate)

  def receipt(_rpc, hash) do
    if Agent.get(@name, & &1.receipt_raises), do: raise("receipt rpc down")
    Agent.get(@name, &Map.get(&1.receipts, hash))
  end

  def finalized_block_number(_rpc), do: Agent.get(@name, & &1.finalized_head)
  def block_number(_rpc), do: Agent.get(@name, & &1.latest)

  def send_raw(_rpc, raw) do
    Agent.get_and_update(@name, fn s ->
      case s.fail_next do
        nil -> {{:ok, raw}, %{s | sends: [raw | s.sends]}}
        {err, 1} -> {{:error, err}, %{s | fail_next: nil}}
        {err, n} -> {{:error, err}, %{s | fail_next: {err, n - 1}}}
      end
    end)
  end
end

defmodule Genswarms.Evm.Test.FakeTx do
  @moduledoc false
  def legacy_digest(params), do: :crypto.hash(:sha256, :erlang.term_to_binary(params))

  # Deterministic, unique per (nonce, gas_price) so a fresh nonce or a gas bump changes
  # the hash.
  def encode_signed_legacy(%{nonce: nonce, gas_price: gp} = params, _signature) do
    tag = "#{nonce}:#{gp}"

    {%{raw: tag, nonce: nonce, gas_price: gp, value: Map.get(params, :value, 0)},
     "0x" <> Base.encode16(:crypto.hash(:sha256, tag), case: :lower)}
  end
end

defmodule Genswarms.Evm.Test.FakeKey do
  @moduledoc false
  # A Genswarms.Evm.Key backend with a settable address and an injectable failure.
  @behaviour Genswarms.Evm.Key
  @name __MODULE__.Agent

  defstruct address: "0xBOT"

  def start do
    case Agent.start(fn -> nil end, name: @name) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end
  end

  def reset, do: Agent.update(@name, fn _ -> nil end)
  def fail_next(reason), do: Agent.update(@name, fn _ -> reason end)

  @impl true
  def address(%__MODULE__{address: a}), do: a

  @impl true
  def sign_digest(%__MODULE__{}, <<_::binary-size(32)>>) do
    case Agent.get_and_update(@name, fn reason -> {reason, nil} end) do
      nil -> {:ok, {<<1::256>>, <<1::256>>, 0}}
      reason -> {:error, reason}
    end
  end
end

defmodule Genswarms.Evm.Test.FailingLedger do
  @moduledoc false
  # A store whose write-ahead FAILS (a configured DB rejecting the row); reads delegate
  # to the memory store.
  @behaviour Genswarms.Evm.Store
  alias Genswarms.Evm.Store.Memory

  @impl true
  def record_tx(_row), do: {:error, :db_down}
  @impl true
  defdelegate get_tx(c, s, k), to: Memory
  @impl true
  defdelegate bump_tx(c, s, k, g, h), to: Memory
  @impl true
  defdelegate mark_tx(c, s, k, st), to: Memory
  @impl true
  defdelegate load_pending_txs(c, s), to: Memory
  @impl true
  defdelegate max_tx_nonce(c, s), to: Memory
end
