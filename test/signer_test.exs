# Genswarms.Evm.Signer correctness with injected fake RPC / Tx / Key and the memory
# store. Proves the nonce authority, action_key idempotency, nonce reconcile, write-ahead,
# fail-closed ledger and the stuck-tx sweep — no chain, no curl.
#
#   mix test test/signer_test.exs

defmodule Genswarms.Evm.SignerTest do
  # FakeRpc, FakeKey and the memory store are globally named Agents shared by every scenario.
  use ExUnit.Case, async: false

  alias Genswarms.Evm.Test.{FailingLedger, FakeKey, FakeRpc, FakeTx}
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

  defp row(action_key, sender \\ "0xbot"), do: Memory.get_tx(31_337, sender, action_key)

  defp start_signer(opts \\ []) do
    defaults = [
      name: :"signer_test_#{System.unique_integer([:positive])}",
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

  describe "fail closed when the signing backend is unavailable" do
    test "submit records nothing, broadcasts nothing, and leaves the nonce untouched" do
      s = start_signer()
      FakeKey.fail_next({:aws_error, "private-provider-payload"})

      assert {:error, :signing_unavailable} = Signer.submit(s, "kms:fail", params())
      assert row("kms:fail") == nil
      assert FakeRpc.sends() == []
      assert Signer.next_nonce(s) == 0
    end

    test "a replacement signing failure leaves the original pending row unchanged" do
      s = start_signer(stuck_after_ms: 0)
      assert {:ok, first_hash, 0} = Signer.submit(s, "kms:sweep", params())
      FakeKey.fail_next(:kms_timeout)

      assert :ok = Signer.sweep_now(s)
      assert length(FakeRpc.sends()) == 1

      assert %{hash: ^first_hash, attempts: 1, status: "pending"} =
               row("kms:sweep")
    end
  end

  defp params do
    %{to: "0xTARGET", data: <<1, 2, 3>>, gas: 100_000, gas_price: 1_000}
  end

  defp three_submits do
    s = start_signer()
    assert {:ok, h_a, _} = Signer.submit(s, "7:a", params())
    assert {:ok, _h_b, _} = Signer.submit(s, "7:b", params())
    assert {:ok, _h_c, _} = Signer.submit(s, "7:c", params())
    {s, h_a}
  end

  describe "gap-free nonces in submit order" do
    test "three submits broadcast nonces 0,1,2" do
      three_submits()
      assert FakeRpc.sends() |> Enum.map(& &1.nonce) == [0, 1, 2]
    end

    test "next_nonce advanced to 3" do
      {s, _h_a} = three_submits()
      assert Signer.next_nonce(s) == 3
    end
  end

  test "distinct signer addresses keep independent nonce authorities" do
    a = start_signer(key: %FakeKey{address: "0xAAA"})
    assert {:ok, _, 0} = Signer.submit(a, "a:1", params())

    b = start_signer(key: %FakeKey{address: "0xBBB"})
    assert {:ok, _, 0} = Signer.submit(b, "b:1", params())
  end

  describe "idempotency by action_key — second submit re-uses the tx" do
    test "idempotent submit returns the same hash" do
      {s, h_a} = three_submits()
      assert {:ok, h_a2, _} = Signer.submit(s, "7:a", params())
      assert h_a2 == h_a
    end

    test "idempotent submit does NOT re-broadcast" do
      {s, _h_a} = three_submits()
      before = length(FakeRpc.sends())
      assert {:ok, _, _} = Signer.submit(s, "7:a", params())
      assert length(FakeRpc.sends()) == before
    end
  end

  describe "concurrent submits" do
    test "25 concurrent submits → unique gap-free nonces 0..24" do
      s = start_signer()

      tasks =
        for i <- 1..25 do
          Task.async(fn -> Signer.submit(s, "m:#{i}", params()) end)
        end

      Enum.each(tasks, fn task -> assert {:ok, _, _} = Task.await(task) end)
      conc_nonces = FakeRpc.sends() |> Enum.map(& &1.nonce) |> Enum.sort()
      assert conc_nonces == Enum.to_list(0..24)
    end
  end

  # Nonce-too-low self-heals in ONE submit call: reconcile from chain + resubmit once
  # (an out-of-band tx consumed our nonce; the caller must never see a lone drift event).
  describe "nonce-too-low self-heal" do
    defp healed_submit do
      s = start_signer()
      FakeRpc.set_chain_nonce(9)
      for n <- 0..8, do: FakeRpc.mine(n)
      FakeRpc.fail_next(%{"message" => "nonce too low"})
      assert {:ok, _hash, healed_nonce} = Signer.submit(s, "x:1", params())
      {s, healed_nonce}
    end

    test "nonce-too-low submit self-heals at the reconciled chain nonce (9)" do
      {_s, healed_nonce} = healed_submit()
      assert healed_nonce == 9
    end

    test "healed submit broadcast exactly one accepted tx" do
      healed_submit()
      assert length(FakeRpc.sends()) == 1
    end

    test "next_nonce advanced past the healed submit (10)" do
      {s, _healed_nonce} = healed_submit()
      assert Signer.next_nonce(s) == 10
    end

    test "healed action's write-ahead row is pending at the fresh nonce" do
      healed_submit()
      assert row("x:1").status == "pending"
      assert row("x:1").nonce == 9
    end
  end

  # PERSISTENT nonce-too-low (a racer keeps consuming our nonce; chain advances
  # between reconciles) stays bounded: exactly one internal resubmit, then the error
  # surfaces and the caller's FSM owns the retry.
  describe "persistent nonce-too-low stays bounded" do
    defp persistent_nonce_too_low do
      s = start_signer()
      FakeRpc.set_chain_nonce([9, 10])
      for n <- 0..9, do: FakeRpc.mine(n)
      FakeRpc.fail_next(%{"message" => "nonce too low"}, 2)
      assert {:error, _} = Signer.submit(s, "x:1", params())
      s
    end

    test "persistent nonce-too-low reconciles next_nonce to the racer's chain tip (10)" do
      s = persistent_nonce_too_low()
      assert Signer.next_nonce(s) == 10
    end

    test "persistent nonce-too-low marks the stale write-ahead row failed" do
      persistent_nonce_too_low()
      assert row("x:1").status == "failed"
    end

    test "persistent nonce-too-low broadcast nothing" do
      persistent_nonce_too_low()
      assert FakeRpc.sends() == []
    end

    # and the same action can still retry at the reconciled nonce instead of deduping
    # to the stale failed tx.
    test "same action retry after reconcile uses nonce 10" do
      s = persistent_nonce_too_low()
      assert {:ok, _, _} = Signer.submit(s, "x:1", params())
      assert List.last(FakeRpc.sends()).nonce == 10
    end
  end

  describe "boot reconcile seeds next_nonce from max(chain, ledger+1)" do
    test "boot reconcile seeds next_nonce to ledger max+1 (6)" do
      Memory.record_tx(%{
        chain_id: 31_337,
        sender: "0xBOT",
        action_key: "old:1",
        nonce: 5,
        to: "0xTARGET",
        data: "0x0102",
        gas: 100_000,
        gas_price: 1_000,
        hash: "0xOLDHASH"
      })

      s = start_signer()
      assert Signer.next_nonce(s) == 6
    end

    test "boot reconcile ignores tx ledger rows for a different chain/wallet" do
      Memory.record_tx(%{
        chain_id: 1,
        sender: "0xOTHER",
        action_key: "foreign:1",
        nonce: 99,
        to: "0xTARGET",
        data: "0x0102",
        gas: 100_000,
        gas_price: 1_000,
        hash: "0xFOREIGN"
      })

      s = start_signer(chain_id: 31_337)
      assert Signer.next_nonce(s) == 0
    end
  end

  describe "stuck-tx sweep rebroadcasts the same nonce with bumped gas" do
    defp swept_stuck_tx do
      s = start_signer(stuck_after_ms: 0)
      assert {:ok, first_hash, _} = Signer.submit(s, "stuck:1", params())
      first_send = List.last(FakeRpc.sends())
      Signer.sweep_now(s)
      {first_hash, first_send, List.last(FakeRpc.sends())}
    end

    test "sweep rebroadcasts at the SAME nonce" do
      {_first_hash, first_send, last_send} = swept_stuck_tx()
      assert length(FakeRpc.sends()) == 2
      assert last_send.nonce == first_send.nonce
    end

    test "sweep bumps the gas price (≥115%)" do
      {_first_hash, first_send, last_send} = swept_stuck_tx()
      assert last_send.gas_price >= div(first_send.gas_price * 115, 100)
    end

    test "sweep records attempt #2 + new hash in the ledger" do
      {first_hash, _first_send, _last_send} = swept_stuck_tx()
      ledger = row("stuck:1")
      assert ledger.attempts == 2
      assert ledger.hash != first_hash
    end
  end

  describe "terminal receipts and notify_failed" do
    defp mined_and_swept do
      s = start_signer(stuck_after_ms: 0)
      assert {:ok, mined_hash, _} = Signer.submit(s, "mine:1", params())
      FakeRpc.set_receipt(mined_hash, %{"status" => "0x1"})
      Signer.sweep_now(s)
      s
    end

    defp failed_via_notify do
      s = start_signer(stuck_after_ms: 0)
      assert {:ok, _, _} = Signer.submit(s, "rev:1", params())
      Signer.notify_failed(s, "rev:1")
      # notify_failed is a cast; the next_nonce call is a synchronous barrier that
      # guarantees it has been processed before we read the ledger.
      Signer.next_nonce(s)
      s
    end

    test "sweep marks mined tx 'mined' in the ledger" do
      mined_and_swept()
      assert row("mine:1").status == "mined"
    end

    test "a mined tx is no longer swept (no rebroadcast)" do
      s = mined_and_swept()
      sends_before = length(FakeRpc.sends())
      Signer.sweep_now(s)
      assert length(FakeRpc.sends()) == sends_before
    end

    test "notify_failed marks the tx 'failed'" do
      failed_via_notify()
      assert row("rev:1").status == "failed"
    end

    test "a failed tx is dropped from pending (no rebroadcast)" do
      s = failed_via_notify()
      sb = length(FakeRpc.sends())
      Signer.sweep_now(s)
      assert length(FakeRpc.sends()) == sb
    end
  end

  # Write-ahead survives a restart: the durable row exists before broadcast, so a fresh
  # Signer (same store) reloads it and does NOT rebroadcast at a new nonce — the crash
  # window that could otherwise duplicate a deploy is closed.
  describe "write-ahead survives a restart" do
    defp restarted_signer do
      a = start_signer()
      assert {:ok, h9, _} = Signer.submit(a, "deploy:9", params())
      stop_supervised!(a)
      sends_pre_restart = length(FakeRpc.sends())
      # Fresh Signer, SAME store (a process restart).
      b = start_signer()
      {b, h9, sends_pre_restart}
    end

    test "write-ahead: ledger row exists right after submit" do
      s = start_signer()
      assert {:ok, _, _} = Signer.submit(s, "deploy:9", params())
      assert row("deploy:9").status == "pending"
    end

    test "restart reloads the pending row → seeds nonce past it" do
      {b, _h9, _sends_pre_restart} = restarted_signer()
      assert Signer.next_nonce(b) == 1
    end

    test "restart: re-submit of the same action returns the existing hash" do
      {b, h9, _sends_pre_restart} = restarted_signer()
      assert {:ok, h9b, _} = Signer.submit(b, "deploy:9", params())
      assert h9b == h9
    end

    test "restart: NO duplicate broadcast (no second deploy)" do
      {b, _h9, sends_pre_restart} = restarted_signer()
      assert {:ok, _, _} = Signer.submit(b, "deploy:9", params())
      assert length(FakeRpc.sends()) == sends_pre_restart
    end
  end

  # Fail closed: a durable-ledger write failure must NOT broadcast and must NOT consume
  # the nonce (otherwise a tx with no durable row could duplicate after a restart).
  describe "fail closed on ledger write failure" do
    test "ledger write failure → submit returns {:error, :ledger_unavailable}" do
      s = start_signer(store_mod: FailingLedger)
      assert {:error, {:ledger_unavailable, _}} = Signer.submit(s, "deploy:fail", params())
    end

    test "ledger write failure → NO broadcast" do
      s = start_signer(store_mod: FailingLedger)
      sends0 = length(FakeRpc.sends())
      assert {:error, _} = Signer.submit(s, "deploy:fail", params())
      assert length(FakeRpc.sends()) == sends0
    end

    test "ledger write failure → nonce NOT consumed" do
      s = start_signer(store_mod: FailingLedger)
      nonce0 = Signer.next_nonce(s)
      assert {:error, _} = Signer.submit(s, "deploy:fail", params())
      assert Signer.next_nonce(s) == nonce0
    end
  end

  # Send-error classification and the stuck-tx sweep's edge branches: a generic
  # broadcast failure keeps the row pending WITHOUT reconciling; a nonce-class
  # error reconciles next_nonce from chain; and the sweep tolerates a reverted
  # receipt, a not-yet-stuck tx, a failing rebroadcast, a crashing receipt read,
  # and a failing gas_price read.
  describe "send-error and sweep edge branches" do
    test "a generic (non-nonce) send error surfaces, keeps the row pending, does NOT reconcile" do
      # seed reads 0; a reconcile (if any) would read 7 — so an unchanged
      # next_nonce of 1 proves no reconcile happened.
      FakeRpc.set_chain_nonce([0, 7])
      s = start_signer()
      FakeRpc.fail_next("some generic broadcast failure")

      assert {:error, "some generic broadcast failure"} = Signer.submit(s, "gen:1", params())
      # Write-ahead row stays pending -> the sweep owns the retry.
      assert row("gen:1").status == "pending"
      # nonce was consumed by the durable write and NOT reconciled from chain.
      assert Signer.next_nonce(s) == 1
    end

    test "an 'already known' send error reconciles next_nonce from chain" do
      FakeRpc.set_chain_nonce([0, 7])
      s = start_signer()
      FakeRpc.fail_next("already known")

      assert {:error, "already known"} = Signer.submit(s, "ak:1", params())
      assert Signer.next_nonce(s) == 7
      assert row("ak:1").status == "pending"
    end

    test "a 'replacement transaction underpriced' send error reconciles the nonce" do
      FakeRpc.set_chain_nonce([0, 7])
      s = start_signer()
      FakeRpc.fail_next("replacement transaction underpriced")

      assert {:error, _} = Signer.submit(s, "rep:1", params())
      assert Signer.next_nonce(s) == 7
    end

    test "sweep marks a reverted receipt failed and stops rebroadcasting it" do
      s = start_signer(stuck_after_ms: 0)
      assert {:ok, hash, _} = Signer.submit(s, "rev:1", params())
      FakeRpc.set_receipt(hash, %{"status" => "0x0"})

      Signer.sweep_now(s)
      assert row("rev:1").status == "failed"

      before = length(FakeRpc.sends())
      Signer.sweep_now(s)
      assert length(FakeRpc.sends()) == before
    end

    test "sweep leaves a not-yet-stuck pending tx untouched" do
      s = start_signer(stuck_after_ms: 60_000_000)
      assert {:ok, _hash, _} = Signer.submit(s, "fresh:1", params())

      before = length(FakeRpc.sends())
      Signer.sweep_now(s)
      assert length(FakeRpc.sends()) == before
      assert row("fresh:1").status == "pending"
    end

    test "a rebroadcast whose send fails leaves the tx pending, not bumped" do
      s = start_signer(stuck_after_ms: 0)
      assert {:ok, _hash, _} = Signer.submit(s, "stuck:1", params())

      # The rebroadcast send fails -> the row stays pending at the same gas.
      FakeRpc.fail_next("nonce too low")
      Signer.sweep_now(s)

      row = row("stuck:1")
      assert row.status == "pending"
      assert row.gas_price == 1_000
    end

    test "a crash inside sweep_one is swallowed; the signer survives" do
      s = start_signer(stuck_after_ms: 0)
      assert {:ok, _hash, _} = Signer.submit(s, "crash:1", params())

      FakeRpc.set_receipt_raises(true)
      assert :ok = Signer.sweep_now(s)
      assert row("crash:1").status == "pending"
    end

    test "a gas_price read failure during rebroadcast falls back to 0 and still bumps" do
      s = start_signer(stuck_after_ms: 0)
      assert {:ok, _hash, _} = Signer.submit(s, "gp:1", params())

      FakeRpc.set_gas_raises(true)
      Signer.sweep_now(s)

      # bump_gas_price = max(115% * 1000, network=0, 1000+1) = 1150.
      assert row("gp:1").gas_price == 1_150
    end

    test "handle_info :sweep and unknown messages keep the signer alive" do
      s = start_signer(auto_sweep: false)
      pid = Process.whereis(s)

      send(pid, :sweep)
      send(pid, :some_unexpected_message)

      # next_nonce is a synchronous barrier: it only replies if both info
      # messages were handled without crashing.
      assert is_integer(Signer.next_nonce(s))
    end
  end
end
