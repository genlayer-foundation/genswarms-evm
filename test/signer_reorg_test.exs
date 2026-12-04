# Layer 1 (no chain): Genswarms.Evm.Signer under CHAIN REORG — what happens when a
# tx for action_key K mines, `notify_mined/2` drops K from state.pending, and THEN a reorg
# erases the tx from the canonical chain while upstream (the caller) re-requests
# the SAME action_key.
#
# Verdict pinned here (see the per-describe comments for the mechanism):
#
#   * WITH a durable ledger (the durable store): SAFE. `existing_tx/2` misses
#     state.pending but falls through to `store_mod.get_tx/3`, which matches
#     `status in ["pending", "mined"]` — the mined row is a permanent dedup tombstone, so
#     a mined-then-reorged resubmit returns the ORIGINAL hash+nonce with NO re-broadcast.
#     This is also nonce-correct: a reorg reverts the account nonce too, so the original
#     raw tx (same nonce) simply re-enters the mempool and re-mines; a fresh-nonce
#     rebroadcast would be the wrong recovery anyway.
#
#   * WITH a store that keeps no rows (a host adapter whose writes silently no-op):
#     DOUBLE-BROADCAST GAP. `get_tx` returns nil, so the same resubmit falls into
#     `do_submit`, claims a FRESH nonce, and broadcasts a SECOND tx — for a deploy
#     action_key that is a duplicate contract. Pinned below so nobody ships such a store;
#     `Genswarms.Evm.Store.Memory` keeps tombstones, and `StoreConformance` rejects a
#     store that forgets them.
#
#   * Residual (both modes): the Signer itself never re-drives a reorged "mined" tx — the
#     sweep iterates state.pending only, and terminal(K) removed K. Recovery relies on
#     the network re-including the original raw tx, not on the Signer.
#
#   mix test test/signer_reorg_test.exs

defmodule Genswarms.Evm.SignerReorgTest.NullLedger do
  # A store that accepts writes and keeps nothing (the anti-pattern pinned below).
  @behaviour Genswarms.Evm.Store
  @impl true
  def load_pending_txs(_chain_id, _sender), do: []
  @impl true
  def max_tx_nonce(_chain_id, _sender), do: nil
  @impl true
  def get_tx(_chain_id, _sender, _action_key), do: nil
  @impl true
  def mark_tx(_chain_id, _sender, _action_key, _status), do: :ok
  @impl true
  def bump_tx(_chain_id, _sender, _action_key, _gas_price, _hash), do: :ok
  @impl true
  def record_tx(_row), do: :ok
end

defmodule Genswarms.Evm.SignerReorgTest do
  use ExUnit.Case, async: false

  alias Genswarms.Evm.SignerReorgTest.NullLedger
  alias Genswarms.Evm.Test.{FakeKey, FakeRpc, FakeTx}
  alias Genswarms.Evm.Store.Memory
  alias Genswarms.Evm.Signer

  setup_all do
    :ok = Memory.ensure_started()
    :ok = FakeRpc.start()
    :ok = FakeKey.start()
    :ok
  end

  setup do
    Memory.reset()
    FakeRpc.reset()
    FakeKey.reset()
    :ok
  end

  defp row(action_key), do: Memory.get_tx(31_337, "0xbot", action_key)

  defp start_signer(opts \\ []) do
    defaults = [
      name: :"signer_reorg_test_#{System.unique_integer([:positive])}",
      rpc: "fake",
      rpc_mod: FakeRpc,
      tx_mod: FakeTx,
      store_mod: Memory,
      chain_id: 31_337,
      key: %FakeKey{address: "0xBOT"},
      auto_sweep: false
    ]

    opts = Keyword.merge(defaults, opts)
    start_supervised!({Signer, opts})
    opts[:name]
  end

  defp params do
    %{to: "0xTARGET", data: <<1, 2, 3>>, gas: 100_000, gas_price: 1_000}
  end

  # notify_mined/notify_failed are casts; a synchronous call is the barrier that
  # guarantees the terminal has been processed (same trick as signer_test.exs).
  defp sync(s), do: Signer.next_nonce(s)

  # submit K → receipt lands → notify_mined(K) → reorg drops the receipt. K is now gone
  # from state.pending AND from the canonical chain, but the ledger row says "mined".
  defp mined_then_reorged(action_key) do
    s = start_signer()
    assert {:ok, hash, nonce} = Signer.submit(s, action_key, params())
    FakeRpc.set_receipt(hash, %{"status" => "0x1"})
    Signer.notify_mined(s, action_key)
    sync(s)
    FakeRpc.drop_receipt(hash)
    {s, hash, nonce}
  end

  # ── 1) sanity: mined (no reorg) — resubmit dedups on the mined LEDGER row ───────
  # state.pending no longer has K (notify_mined deleted it); existing_tx/2 falls through
  # to store_mod.get_tx and matches `status in ["pending", "mined"]` — the mined row is
  # the dedup, not the in-memory map.
  describe "reorg-free mined idempotency (store-backed)" do
    test "resubmit after mined returns the ORIGINAL hash and nonce" do
      s = start_signer()
      assert {:ok, h1, n1} = Signer.submit(s, "deploy:1", params())
      Signer.notify_mined(s, "deploy:1")
      sync(s)
      assert row("deploy:1").status == "mined"

      assert {:ok, h2, n2} = Signer.submit(s, "deploy:1", params())
      assert h2 == h1
      assert n2 == n1
    end

    test "resubmit after mined does NOT re-broadcast" do
      s = start_signer()
      assert {:ok, _, _} = Signer.submit(s, "deploy:1", params())
      Signer.notify_mined(s, "deploy:1")
      sync(s)

      before = length(FakeRpc.sends())
      assert {:ok, _, _} = Signer.submit(s, "deploy:1", params())
      assert length(FakeRpc.sends()) == before
    end

    test "resubmit after mined does not consume a nonce" do
      s = start_signer()
      assert {:ok, _, _} = Signer.submit(s, "deploy:1", params())
      Signer.notify_mined(s, "deploy:1")
      nonce_after_mine = sync(s)
      assert {:ok, _, _} = Signer.submit(s, "deploy:1", params())
      assert Signer.next_nonce(s) == nonce_after_mine
    end
  end

  # ── 2) THE REORG RESUBMIT (store-backed): SAFE — the mined row is a tombstone ────
  # Even though the tx no longer exists on the canonical chain, the resubmit dedups on
  # the durable "mined" row. NO second broadcast, NO fresh nonce, NO duplicate deploy.
  # This is also the nonce-correct recovery: the reorg reverted the account nonce too,
  # so the original raw tx re-enters the mempool at its original nonce and re-mines;
  # a Signer rebroadcast at a fresh nonce would race it.
  describe "mined-then-reorged resubmit (store-backed) — SAFE, dedups on the mined row" do
    test "resubmit of a reorged action_key returns the original hash at the original nonce" do
      {s, hash, nonce} = mined_then_reorged("deploy:42")
      assert {:ok, ^hash, ^nonce} = Signer.submit(s, "deploy:42", params())
    end

    test "resubmit of a reorged action_key broadcasts NOTHING (exactly 1 total send)" do
      {s, _hash, _nonce} = mined_then_reorged("deploy:42")
      assert {:ok, _, _} = Signer.submit(s, "deploy:42", params())
      assert length(FakeRpc.sends()) == 1
    end

    # Residual pinned honestly: the Signer will never re-drive the reorged tx either —
    # the sweep only walks state.pending and terminal(K) removed K, so if the network
    # does NOT re-include the original raw tx, the action is wedged behind a "mined"
    # tombstone whose hash is no longer canonical. Recovery is the mempool's job (or an
    # operator flipping the ledger row), never the Signer's.
    test "the reorged tx is a tombstone: sweep does not rebroadcast it" do
      {s, _hash, _nonce} = mined_then_reorged("deploy:42")
      before = length(FakeRpc.sends())
      Signer.sweep_now(s)
      assert length(FakeRpc.sends()) == before
    end
  end

  # ── 3) concurrent duplicate submit while pending — exactly one broadcast ─────────
  describe "concurrent duplicate submits of one action_key" do
    test "two racing submits of the same K → one broadcast, both get the same hash+nonce" do
      s = start_signer()

      [r1, r2] =
        for _ <- 1..2 do
          Task.async(fn -> Signer.submit(s, "deploy:race", params()) end)
        end
        |> Task.await_many()

      assert {:ok, hash, nonce} = r1
      assert {:ok, ^hash, ^nonce} = r2
      assert length(FakeRpc.sends()) == 1
      assert hd(FakeRpc.sends()).nonce == nonce
    end
  end

  describe "production finality keeps reversible receipts pending" do
    test "an unfinalized receipt that disappears rebroadcasts only its original nonce" do
      s = start_signer(finality: :finalized, stuck_after_ms: 0)
      assert {:ok, hash, nonce} = Signer.submit(s, "deploy:finality-reorg", params())

      FakeRpc.set_receipt(hash, %{"status" => "0x1", "blockNumber" => "0xa"})
      FakeRpc.set_finalized_head(9)
      Signer.sweep_now(s)

      assert row("deploy:finality-reorg").status == "pending"
      assert length(FakeRpc.sends()) == 1

      FakeRpc.drop_receipt(hash)
      Signer.sweep_now(s)

      assert row("deploy:finality-reorg").status == "pending"
      assert Enum.map(FakeRpc.sends(), & &1.nonce) == [nonce, nonce]
    end

    test "restart reloads the same pending action hash and nonce" do
      a = start_signer(finality: :finalized)
      assert {:ok, hash, nonce} = Signer.submit(a, "deploy:finality-restart", params())

      FakeRpc.set_receipt(hash, %{"status" => "0x1", "blockNumber" => "0xa"})
      FakeRpc.set_finalized_head(9)
      Signer.sweep_now(a)
      assert row("deploy:finality-restart").status == "pending"

      stop_supervised!(a)
      b = start_signer(finality: :finalized)

      assert {:ok, ^hash, ^nonce} = Signer.submit(b, "deploy:finality-restart", params())
      assert length(FakeRpc.sends()) == 1
      assert row("deploy:finality-restart").status == "pending"
    end
  end

  # ── 4) restart after the reorg — mined rows are NOT reloaded into pending, and the
  # store fallback (not the pending map) is what still holds the dedup line ──────────
  describe "restart after mined-then-reorg" do
    defp restarted_after_reorg do
      {a, hash, nonce} = mined_then_reorged("deploy:9")
      stop_supervised!(a)
      sends_pre_restart = length(FakeRpc.sends())
      # Fresh Signer, SAME store (a process restart). load_pending_txs loads ONLY
      # status="pending" rows — the mined-then-reorged K is not in state.pending.
      b = start_signer()
      {b, hash, nonce, sends_pre_restart}
    end

    test "the mined-then-reorged tx does not resurrect as pending (sweep sends nothing)" do
      {b, _hash, _nonce, sends_pre_restart} = restarted_after_reorg()
      Signer.sweep_now(b)
      assert length(FakeRpc.sends()) == sends_pre_restart
    end

    test "boot still seeds next_nonce PAST the mined row (max_tx_nonce counts any status)" do
      {b, _hash, nonce, _} = restarted_after_reorg()
      assert Signer.next_nonce(b) == nonce + 1
    end

    test "post-restart resubmit of the reorged K dedups on the mined store row" do
      {b, hash, nonce, sends_pre_restart} = restarted_after_reorg()
      assert {:ok, ^hash, ^nonce} = Signer.submit(b, "deploy:9", params())
      assert length(FakeRpc.sends()) == sends_pre_restart
    end
  end

  # ── THE GAP (pinned): a store that keeps no rows double-broadcasts ──
  # get_tx returns nil, so after notify_mined deletes K from state.pending there
  # is NO trace of K anywhere. A mined-then-reorged (or merely re-requested) K falls
  # into do_submit, claims a FRESH nonce, and broadcasts a SECOND tx. For a deploy
  # action_key that is a DUPLICATE CONTRACT; for a settle/payout it is a second
  # broadcast whose safety then rests entirely on the contract's own idempotency.
  # The memory store and StoreConformance exist to rule this out.
  describe "a store that keeps no rows — mined-then-reorged K DOUBLE-BROADCASTS" do
    defp null_ledger_reorg_resubmit do
      s = start_signer(store_mod: NullLedger)
      assert {:ok, h1, n1} = Signer.submit(s, "deploy:7", params())
      Signer.notify_mined(s, "deploy:7")
      sync(s)
      # Reorg + upstream retry of the same action_key:
      assert {:ok, h2, n2} = Signer.submit(s, "deploy:7", params())
      {h1, n1, h2, n2}
    end

    test "GAP: the resubmit broadcasts a SECOND tx (2 sends total)" do
      null_ledger_reorg_resubmit()
      assert length(FakeRpc.sends()) == 2
    end

    test "GAP: the second broadcast is at a FRESH nonce with a new hash" do
      {h1, n1, h2, n2} = null_ledger_reorg_resubmit()
      assert n2 == n1 + 1
      assert h2 != h1
      assert FakeRpc.sends() |> Enum.map(& &1.nonce) == [n1, n2]
    end
  end
end
