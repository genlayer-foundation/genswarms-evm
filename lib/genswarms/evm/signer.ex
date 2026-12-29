defmodule Genswarms.Evm.Signer do
  @moduledoc """
  Single nonce authority + durable tx sender for **one wallet on one chain**.

  Every transaction from the wallet goes through this GenServer, which is the only thing
  that assigns the wallet's nonce, so concurrent callers (one Task per job) stay
  nonce-safe while running in parallel. Only nonce-assign + sign + broadcast happen
  inside the GenServer (fast); gas estimation, gas price and receipt waiting stay in the
  caller (see `Genswarms.Evm.Chain`), so the signer is never a throughput bottleneck.

  Guarantees:

    * **Gap-free nonces.** `next_nonce` is seeded at boot from
      `max(chain "pending" nonce, ledger max + 1)` and handed out in submit order.
    * **Idempotency by `action_key`.** A retried op (same tick, or after a restart)
      submits with the same stable key; if that key already has a `pending` or `mined`
      row, the signer returns the existing hash with **no** re-broadcast.
    * **Write-ahead, fail closed.** The ledger row is written *before* the broadcast; if
      the store rejects it, nothing is broadcast and the nonce is not consumed.
    * **Self-healing.** A `:sweep` tick re-broadcasts a `pending` tx that has not mined
      within `stuck_after_ms` at the **same nonce** with a gas price bumped ≥15% (clears
      the usual 10% replacement floor).
    * **Reorg-safe.** Under `finality: :finalized` a receipt only becomes terminal once
      its block is finalized; if an unfinalized receipt disappears the sweep re-broadcasts
      at the original nonce. A `mined` row is a permanent dedup tombstone (see
      `Genswarms.Evm.Store`). Under `finality: :receipt` a mined tx that a reorg later
      drops is **not** re-driven by the signer: recovery relies on the network
      re-including the original raw tx — use `:finalized` where that matters.
    * **Nonce taken by another program.** When a pending action's nonce is already spent
      ("nonce too low" on submit, or found by the sweep), the signer reads from the chain
      which transaction holds it (`Genswarms.Evm.SpentNonce`). If it is ours (same hash, or
      the same target, data and value, e.g. an earlier gas bump), that transaction is
      adopted. Only if it is somebody else's is the row failed, so the action can take a
      fresh nonce: at once on submit, on the caller's next submit after a sweep. If the
      chain does not give a clear answer, the row stays pending, nothing is re-sent, and
      an error is logged on every sweep until it does.

  ## Options

    * `:rpc` (required) — endpoint list for `Genswarms.Evm.Rpc`.
    * `:chain_id` (required).
    * `:key` (required) — any `Genswarms.Evm.Key` backend struct.
    * `:store_mod` (required) — a `Genswarms.Evm.Store`. `Genswarms.Evm.Store.Memory`
      is refused in `mode: :prod` unless `allow_ephemeral: true`.
    * `:mode` — `:dev` (default) | `:prod`.
    * `:finality` — `:receipt` (default) | `:finalized`. See `Genswarms.Evm.Finality`.
    * `:name`, `:stuck_after_ms` (45_000), `:sweep_ms` (15_000), `:auto_sweep` (true).
    * Test seams: `:rpc_mod` (default `Genswarms.Evm.Rpc`), `:tx_mod`
      (default `Genswarms.Evm.Transaction`), `:key_mod` (default `Genswarms.Evm.Key`).
  """

  use GenServer
  require Logger

  alias Genswarms.Evm.{Finality, Key, Rpc, SpentNonce, Transaction}

  @default_stuck_after_ms 45_000
  @default_sweep_ms 15_000
  # Legacy replacement must clear the node's ~10% underpriced floor — use 15%.
  @bump_num 115
  @bump_den 100
  # Finding who holds a spent nonce takes a few dozen reads inside the signer.
  @call_timeout_ms 60_000

  # ── lifecycle ────────────────────────────────────────────────────────────────
  def start_link(opts) do
    case Keyword.get(opts, :name) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      restart: :permanent
    }
  end

  @impl true
  def init(opts) do
    rpc_mod = Keyword.get(opts, :rpc_mod, Rpc)
    key_mod = Keyword.get(opts, :key_mod, Key)
    store_mod = Keyword.fetch!(opts, :store_mod)
    rpc = Keyword.fetch!(opts, :rpc)
    chain_id = Keyword.fetch!(opts, :chain_id)
    key = Keyword.fetch!(opts, :key)
    mode = Keyword.get(opts, :mode, :dev)

    with :ok <- check_store(store_mod, mode, Keyword.get(opts, :allow_ephemeral, false)) do
      sender = key_mod.address(key)
      scope = %{chain_id: chain_id, sender: String.downcase(sender)}

      pending =
        store_mod.load_pending_txs(scope.chain_id, scope.sender)
        |> Map.new(fn row -> {row.action_key, meta_from_row(row)} end)

      state = %{
        rpc: rpc,
        rpc_mod: rpc_mod,
        tx_mod: Keyword.get(opts, :tx_mod, Transaction),
        key_mod: key_mod,
        key: key,
        store_mod: store_mod,
        chain_id: chain_id,
        sender: sender,
        scope: scope,
        next_nonce: seed_nonce(rpc_mod, rpc, sender, store_mod, scope),
        pending: pending,
        finality: Keyword.get(opts, :finality, :receipt),
        stuck_after_ms: Keyword.get(opts, :stuck_after_ms, @default_stuck_after_ms),
        sweep_ms: Keyword.get(opts, :sweep_ms, @default_sweep_ms),
        auto_sweep: Keyword.get(opts, :auto_sweep, true)
      }

      if state.auto_sweep, do: Process.send_after(self(), :sweep, state.sweep_ms)
      {:ok, state}
    end
  end

  defp check_store(Genswarms.Evm.Store.Memory, :prod, false),
    do: {:stop, :ephemeral_store_in_prod}

  defp check_store(nil, _mode, _allow), do: {:stop, :store_required}
  defp check_store(_store, mode, _allow) when mode in [:dev, :prod], do: :ok
  defp check_store(_store, _mode, _allow), do: {:stop, :invalid_mode}

  # ── public API ───────────────────────────────────────────────────────────────
  @doc """
  Submit a tx idempotently under `action_key`. `params`: `%{to, data, gas, gas_price}`
  plus optional `value` (wei, default 0). `to` is `:create` | an `0x…` address; `data` is
  raw bytes. Returns `{:ok, hash, nonce}` (the broadcast or already-known tx) |
  `{:error, reason}`. On an error the caller's op stays where it is and retries later.
  """
  def submit(signer, action_key, params) when is_binary(action_key),
    do: GenServer.call(signer, {:submit, action_key, params}, @call_timeout_ms)

  @doc "The receipt for `action_key` landed successfully: mark `mined`, drop from pending."
  def notify_mined(signer, action_key),
    do: GenServer.cast(signer, {:terminal, action_key, "mined"})

  @doc "The tx for `action_key` reverted: mark `failed` (a later submit re-arms at a fresh nonce)."
  def notify_failed(signer, action_key),
    do: GenServer.cast(signer, {:terminal, action_key, "failed"})

  @doc "Known `{:ok, hash, nonce}` for a pending/mined action, else `:none` (no side effects)."
  def known_tx(signer, action_key),
    do: GenServer.call(signer, {:known_tx, action_key}, @call_timeout_ms)

  @doc "Force a stuck-tx sweep now."
  def sweep_now(signer), do: GenServer.call(signer, :sweep_now, @call_timeout_ms)

  @doc "Current next nonce."
  def next_nonce(signer), do: GenServer.call(signer, :next_nonce)

  @doc "Checksummed sender address."
  def address(signer), do: GenServer.call(signer, :address)

  # ── callbacks ────────────────────────────────────────────────────────────────
  @impl true
  def handle_call({:submit, action_key, params}, _from, state) do
    case existing_tx(state, action_key) do
      {:ok, hash, nonce} -> {:reply, {:ok, hash, nonce}, state}
      :none -> do_submit(action_key, params, state)
    end
  end

  def handle_call({:known_tx, action_key}, _from, state),
    do: {:reply, existing_tx(state, action_key), state}

  def handle_call(:next_nonce, _from, state), do: {:reply, state.next_nonce, state}
  def handle_call(:address, _from, state), do: {:reply, state.sender, state}
  def handle_call(:sweep_now, _from, state), do: {:reply, :ok, do_sweep(state)}

  @impl true
  def handle_cast({:terminal, action_key, status}, state),
    do: {:noreply, terminal(action_key, status, state)}

  @impl true
  def handle_info(:sweep, state) do
    state = do_sweep(state)
    if state.auto_sweep, do: Process.send_after(self(), :sweep, state.sweep_ms)
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # ── submit ───────────────────────────────────────────────────────────────────
  # WRITE-AHEAD: the nonce is claimed and the row recorded (durably + in memory) BEFORE
  # the broadcast, so a crash anywhere around `send_raw` can never lose the action_key —
  # on restart the pending row is reloaded and the op dedups on it instead of
  # rebroadcasting at a fresh nonce (for a deploy that would be a duplicate contract).
  # A failed `send_raw` is not fatal: the row stays pending and the sweep re-broadcasts.
  defp do_submit(action_key, params, state, retried? \\ false) do
    nonce = state.next_nonce
    gas_price = Map.fetch!(params, :gas_price)
    to = Map.get(params, :to, :create)
    data = Map.fetch!(params, :data)
    gas = Map.fetch!(params, :gas)
    value = Map.get(params, :value, 0)

    with {:ok, {raw, hash}} <- sign(state, nonce, to, data, gas, gas_price, value) do
      row = %{
        chain_id: state.scope.chain_id,
        sender: state.scope.sender,
        action_key: action_key,
        nonce: nonce,
        to: to_db(to),
        data: hexdata(data),
        value: value,
        gas: gas,
        gas_price: gas_price,
        hash: hash
      }

      case safe_record(state.store_mod, row) do
        :ok ->
          meta = %{
            action_key: action_key,
            nonce: nonce,
            to: to,
            data: data,
            value: value,
            gas: gas,
            gas_price: gas_price,
            hash: hash,
            broadcast_at: now_ms()
          }

          state = %{
            state
            | next_nonce: nonce + 1,
              pending: Map.put(state.pending, action_key, meta)
          }

          case state.rpc_mod.send_raw(state.rpc, raw) do
            {:ok, _sent} ->
              {:reply, {:ok, hash, nonce}, state}

            {:error, reason} ->
              if nonce_too_low?(reason) do
                nonce_taken(meta, params, reason, state, retried?)
              else
                state = if nonce_error?(reason), do: reconcile_nonce(state), else: state

                Logger.warning(
                  "[evm.signer] send_raw #{action_key} nonce=#{nonce} failed: #{inspect(reason)}"
                )

                {:reply, {:error, reason}, state}
              end
          end

        {:error, reason} ->
          Logger.error(
            "[evm.signer] ledger write failed for #{action_key} — refusing to broadcast"
          )

          {:reply, {:error, {:ledger_unavailable, reason}}, state}
      end
    else
      _ ->
        Logger.warning("[evm.signer] signing unavailable for #{state.sender}")
        {:reply, {:error, :signing_unavailable}, state}
    end
  end

  # The node says the nonce is spent. A fresh nonce only once the chain shows that another
  # program's tx holds this one; the refused send may itself have got through.
  defp nonce_taken(meta, params, reason, state, retried?) do
    case settle_spent(meta, state) do
      {:ours, hash, state} ->
        {:reply, {:ok, hash, meta.nonce}, state}

      {:freed, state} when retried? ->
        {:reply, {:error, reason}, state}

      {:freed, state} ->
        do_submit(meta.action_key, params, state, true)

      {:unclear, why, state} ->
        {:reply, {:error, {:nonce_unresolved, meta.nonce, why}}, reconcile_nonce(state)}

      :unspent ->
        # The endpoints disagree: leave the row to the sweep.
        {:reply, {:error, {:nonce_unresolved, meta.nonce, :unspent}}, reconcile_nonce(state)}
    end
  end

  defp safe_record(store_mod, row) do
    case store_mod.record_tx(row) do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
      other -> {:error, {:unexpected_store_reply, other}}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  # Idempotency: already broadcast (in memory) or recorded pending/mined in the ledger.
  defp existing_tx(state, action_key) do
    case Map.get(state.pending, action_key) do
      %{hash: hash, nonce: nonce} ->
        {:ok, hash, nonce}

      nil ->
        case state.store_mod.get_tx(state.scope.chain_id, state.scope.sender, action_key) do
          %{status: status, hash: hash, nonce: nonce} when status in ["pending", "mined"] ->
            {:ok, hash, nonce}

          _ ->
            :none
        end
    end
  end

  defp sign(state, nonce, to, data, gas, gas_price, value) do
    params = %{
      nonce: nonce,
      gas_price: gas_price,
      gas: gas,
      to: to,
      value: value,
      data: data,
      chain_id: state.chain_id
    }

    with digest <- state.tx_mod.legacy_digest(params),
         {:ok, signature} <- state.key_mod.sign_digest(state.key, digest) do
      {:ok, state.tx_mod.encode_signed_legacy(params, signature)}
    else
      _ -> {:error, :signing_unavailable}
    end
  rescue
    _ -> {:error, :signing_unavailable}
  catch
    _, _ -> {:error, :signing_unavailable}
  end

  # ── stuck-tx sweep ───────────────────────────────────────────────────────────
  defp do_sweep(state) do
    Enum.reduce(state.pending, state, fn {action_key, meta}, st ->
      try do
        sweep_one(action_key, meta, st)
      rescue
        e ->
          Logger.warning("[evm.signer] sweep #{action_key} crashed: #{Exception.message(e)}")
          st
      end
    end)
  end

  defp sweep_one(action_key, meta, state) do
    case state.rpc_mod.receipt(state.rpc, meta.hash) do
      nil ->
        if now_ms() - meta.broadcast_at >= state.stuck_after_ms,
          do: recover(action_key, meta, state),
          else: state

      %{"status" => "0x1"} = receipt ->
        if Finality.receipt_ready?(state.finality, state.rpc_mod, state.rpc, receipt),
          do: terminal(action_key, "mined", state),
          else: state

      %{"status" => _} = receipt ->
        if Finality.receipt_ready?(state.finality, state.rpc_mod, state.rpc, receipt),
          do: terminal(action_key, "failed", state),
          else: state
    end
  end

  # No receipt for the latest hash. Re-broadcast only while the nonce is free.
  defp recover(action_key, meta, state) do
    case settle_spent(meta, state) do
      :unspent -> rebroadcast(action_key, meta, state)
      {:ours, _hash, state} -> state
      {:freed, state} -> state
      {:unclear, _why, state} -> state
    end
  end

  # Who holds this pending action's nonce?
  #   :unspent              nobody yet
  #   {:ours, hash, state}  our tx; its hash is recorded, its receipt decides the rest
  #   {:freed, state}       another program's tx, so ours can never mine: row failed
  #   {:unclear, why, state} no proof either way: row untouched, reported
  defp settle_spent(meta, state) do
    case SpentNonce.find(state.rpc_mod, state.rpc, state.sender, meta.nonce) do
      :unspent ->
        :unspent

      {:ok, holder} ->
        cond do
          ours?(holder, meta) ->
            {:ours, holder.hash, adopt(meta, holder.hash, state)}

          not holder_settled?(holder, state) ->
            unclear(meta, {:holder_not_finalized, holder.hash}, state)

          true ->
            Logger.warning(
              "[evm.signer] #{meta.action_key} nonce=#{meta.nonce} was used by another " <>
                "program's tx #{holder.hash}; ours never mined, the action may take a new nonce"
            )

            {:freed, meta.action_key |> terminal("failed", state) |> reconcile_nonce()}
        end

      {:error, why} ->
        unclear(meta, why, state)
    end
  end

  defp unclear(meta, why, state) do
    Logger.error(
      "[evm.signer] #{meta.action_key} nonce=#{meta.nonce}: cannot establish which tx used " <>
        "the nonce (#{inspect(why)}); not re-sending, will check again"
    )

    {:unclear, why, state}
  end

  defp ours?(%{hash: hash, tx: tx}, meta) do
    down(hash) == down(meta.hash) or
      (down(tx["to"]) == down(to_db(meta.to)) and
         down(tx["input"] || tx["data"]) == hexdata(meta.data) and
         Rpc.hex_to_int(tx["value"]) == meta.value)
  end

  # Under :finalized a reorg could still drop the other tx and let ours mine.
  defp holder_settled?(_holder, %{finality: :receipt}), do: true

  defp holder_settled?(holder, state) do
    holder.block <= state.rpc_mod.finalized_block_number(state.rpc)
  rescue
    _ -> false
  end

  defp adopt(%{hash: hash}, hash, state), do: state

  defp adopt(meta, hash, state) do
    Logger.info("[evm.signer] #{meta.action_key} nonce=#{meta.nonce} mined as #{hash}")

    state.store_mod.bump_tx(
      state.scope.chain_id,
      state.scope.sender,
      meta.action_key,
      meta.gas_price,
      hash
    )

    %{state | pending: Map.put(state.pending, meta.action_key, %{meta | hash: hash})}
  end

  defp terminal(action_key, status, state) do
    state.store_mod.mark_tx(state.scope.chain_id, state.scope.sender, action_key, status)
    %{state | pending: Map.delete(state.pending, action_key)}
  end

  # Re-sign the SAME nonce with a bumped gas price and rebroadcast (replacement tx).
  defp rebroadcast(action_key, meta, state) do
    bumped = bump_gas_price(state, meta.gas_price)

    case sign(state, meta.nonce, meta.to, meta.data, meta.gas, bumped, meta.value) do
      {:ok, {raw, hash}} ->
        case state.rpc_mod.send_raw(state.rpc, raw) do
          {:ok, _sent} ->
            state.store_mod.bump_tx(
              state.scope.chain_id,
              state.scope.sender,
              action_key,
              bumped,
              hash
            )

            Logger.info(
              "[evm.signer] rebroadcast #{action_key} nonce=#{meta.nonce} gas_price #{meta.gas_price}→#{bumped}"
            )

            new_meta = %{meta | gas_price: bumped, hash: hash, broadcast_at: now_ms()}
            %{state | pending: Map.put(state.pending, action_key, new_meta)}

          {:error, reason} ->
            # The next sweep checks the receipt and who holds the nonce.
            Logger.warning("[evm.signer] rebroadcast #{action_key} failed: #{inspect(reason)}")
            state
        end

      {:error, _reason} ->
        Logger.warning("[evm.signer] replacement signing unavailable for #{state.sender}")
        state
    end
  end

  defp bump_gas_price(state, gas_price) do
    network = safe_gas_price(state)
    Enum.max([div(gas_price * @bump_num, @bump_den), network, gas_price + 1])
  end

  defp safe_gas_price(state) do
    state.rpc_mod.gas_price(state.rpc)
  rescue
    _ -> 0
  end

  # ── nonce seeding / reconcile ────────────────────────────────────────────────
  defp seed_nonce(rpc_mod, rpc, sender, store_mod, scope) do
    chain = chain_nonce(rpc_mod, rpc, sender)
    ledger = store_mod.max_tx_nonce(scope.chain_id, scope.sender)
    max(chain, ledger_next(ledger))
  end

  defp reconcile_nonce(state) do
    chain = chain_nonce(state.rpc_mod, state.rpc, state.sender)
    ledger = state.store_mod.max_tx_nonce(state.scope.chain_id, state.scope.sender)
    %{state | next_nonce: max(chain, ledger_next(ledger))}
  end

  defp chain_nonce(rpc_mod, rpc, sender) do
    rpc_mod.nonce(rpc, sender)
  rescue
    _ -> 0
  end

  defp ledger_next(nil), do: 0
  defp ledger_next(n) when is_integer(n), do: n + 1

  # ── helpers ──────────────────────────────────────────────────────────────────
  defp meta_from_row(row) do
    %{
      action_key: row.action_key,
      nonce: row.nonce,
      to: from_db(row.to),
      data: dehex(row.data),
      value: Map.get(row, :value, 0),
      gas: row.gas,
      gas_price: row.gas_price,
      hash: row.hash,
      # Unknown original broadcast time after a restart — treat as stale so the sweep
      # re-checks/rebroadcasts promptly.
      broadcast_at: now_ms() - @default_stuck_after_ms
    }
  end

  defp nonce_error?(reason) do
    s = String.downcase(inspect(reason))

    nonce_too_low?(reason) or String.contains?(s, "already known") or
      String.contains?(s, "replacement transaction underpriced")
  end

  defp nonce_too_low?(reason),
    do: reason |> inspect() |> String.downcase() |> String.contains?("nonce too low")

  defp down(nil), do: nil
  defp down(hex) when is_binary(hex), do: String.downcase(hex)

  defp to_db(:create), do: nil
  defp to_db(<<_::binary-size(20)>> = bin), do: "0x" <> Base.encode16(bin, case: :lower)
  defp to_db(addr) when is_binary(addr), do: addr

  defp from_db(nil), do: :create
  defp from_db(addr) when is_binary(addr), do: addr

  defp hexdata(bin) when is_binary(bin), do: "0x" <> Base.encode16(bin, case: :lower)
  defp dehex("0x" <> hex), do: Base.decode16!(hex, case: :mixed)
  defp dehex(other) when is_binary(other), do: Base.decode16!(other, case: :mixed)

  defp now_ms, do: System.monotonic_time(:millisecond)
end
