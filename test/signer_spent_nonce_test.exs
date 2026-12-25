# The wallet is shared: another program can use the nonce of an action whose send was
# refused. The action must recover, and must never run twice.
defmodule Genswarms.Evm.SignerSpentNonceTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias Genswarms.Evm.Test.{FakeKey, FakeRpc, FakeTx}
  alias Genswarms.Evm.Store.Memory
  alias Genswarms.Evm.{Signer, SpentNonce}

  @limited {:rate_limited, -32_017, "Rate Limit Exceeded"}
  @too_low %{"message" => "nonce too low"}
  @params %{to: "0xTARGET", data: <<1, 2, 3>>, gas: 100_000, gas_price: 1_000}

  setup do
    :ok = Memory.ensure_started()
    :ok = FakeRpc.start()
    :ok = FakeKey.start()
    Memory.reset()
    FakeRpc.reset()
    FakeKey.reset()
  end

  defp start_signer(opts \\ []) do
    name = :"spent_nonce_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Signer,
       Keyword.merge(
         [
           name: name,
           rpc: "fake",
           rpc_mod: FakeRpc,
           tx_mod: FakeTx,
           store_mod: Memory,
           chain_id: 31_337,
           key: %FakeKey{address: "0xBOT"},
           auto_sweep: false,
           stuck_after_ms: 0
         ],
         opts
       )}
    )

    name
  end

  defp row(key \\ "a"), do: Memory.get_tx(31_337, "0xbot", key)
  defp send_nonces, do: Enum.map(FakeRpc.sends(), & &1.nonce)

  # On chain, a tx of ours carries the action's target, data and value.
  defp mine_ours(nonce, hash),
    do: FakeRpc.mine(nonce, %{"hash" => hash, "to" => "0xtarget", "input" => "0x010203"})

  defp refused(s) do
    FakeRpc.fail_next(@limited)
    assert {:error, @limited} = Signer.submit(s, "a", @params)
    assert %{status: "pending", nonce: 0} = row()
  end

  describe "refused send, then the nonce is taken by another program" do
    test "the sweep frees the action and the next submit runs it once at a fresh nonce" do
      s = start_signer()
      refused(s)
      FakeRpc.mine(0)
      FakeRpc.set_chain_nonce(1)
      FakeRpc.advance(500)

      Signer.sweep_now(s)
      assert row().status == "failed"
      assert send_nonces() == []

      assert {:ok, hash, 1} = Signer.submit(s, "a", @params)
      assert {:ok, ^hash, 1} = Signer.submit(s, "a", @params)
      Signer.sweep_now(start_signer(stuck_after_ms: 60_000))
      assert Enum.uniq(send_nonces()) == [1]
    end

    test "several of the other program's txs, some in later blocks" do
      s = start_signer()
      refused(s)
      for n <- 0..6, do: FakeRpc.mine(n)
      FakeRpc.set_chain_nonce(7)
      Signer.sweep_now(s)
      assert {:ok, _, 7} = Signer.submit(s, "a", @params)
    end

    test "under :finalized it waits until the other tx is final" do
      s = start_signer(finality: :finalized)
      refused(s)
      FakeRpc.mine(0)

      assert capture_log(fn -> Signer.sweep_now(s) end) =~ "holder_not_finalized"
      assert row().status == "pending"

      FakeRpc.set_finalized_head(1)
      Signer.sweep_now(s)
      assert row().status == "failed"
    end
  end

  describe "refused send that got through" do
    test "the mined tx is adopted, nothing is re-sent" do
      s = start_signer()
      refused(s)
      hash = row().hash
      mine_ours(0, hash)

      # the receipt is not served yet, only the block
      Signer.sweep_now(s)
      assert %{status: "pending", hash: ^hash} = row()
      FakeRpc.set_receipt(hash, %{"status" => "0x1"})
      Signer.sweep_now(s)

      assert row().status == "mined"
      assert {:ok, ^hash, 0} = Signer.submit(s, "a", @params)
      assert send_nonces() == []
    end

    test "an earlier gas bump that mined is recognised by its content" do
      s = start_signer()
      assert {:ok, first, 0} = Signer.submit(s, "a", @params)
      Signer.sweep_now(s)
      assert row().hash != first
      mine_ours(0, first)

      Signer.sweep_now(s)
      assert %{status: "pending", hash: ^first} = row()
      FakeRpc.set_receipt(first, %{"status" => "0x1"})
      Signer.sweep_now(s)
      assert row().status == "mined"
      assert send_nonces() == [0, 0]
    end

    test "'nonce too low' because our own tx already mined does not run the action again" do
      s = start_signer()
      FakeRpc.on_refusal(fn _raw -> mine_ours(0, "0xours") end)
      FakeRpc.fail_next(@too_low)

      assert {:ok, "0xours", 0} = Signer.submit(s, "a", @params)
      assert %{status: "pending", hash: "0xours"} = row()
      assert send_nonces() == []
    end
  end

  describe "plain clash" do
    test "'nonce too low' with another program's tx on the nonce resubmits once" do
      s = start_signer()
      FakeRpc.mine(0)
      FakeRpc.set_chain_nonce(1)
      FakeRpc.fail_next(@too_low)
      assert {:ok, _, 1} = Signer.submit(s, "a", @params)
      assert send_nonces() == [1]
    end

    test "'nonce too low' the chain does not confirm: stop, report, keep the row" do
      s = start_signer()
      FakeRpc.fail_next(@too_low)
      assert {:error, {:nonce_unresolved, 0, :unspent}} = Signer.submit(s, "a", @params)
      assert row().status == "pending"

      FakeRpc.set_lookup_raises(:always)
      FakeRpc.fail_next(@too_low)

      log =
        capture_log(fn ->
          assert {:error, {:nonce_unresolved, 1, {:lookup_failed, _}}} =
                   Signer.submit(s, "b", @params)
        end)

      assert log =~ "not re-sending"
      assert row("b").status == "pending"
      assert send_nonces() == []
    end
  end

  describe "restart in the middle" do
    test "refused, restarted, nonce taken: recovers once" do
      s = start_signer()
      refused(s)
      stop_supervised!(s)
      FakeRpc.mine(0)
      FakeRpc.set_chain_nonce(1)

      s = start_signer()
      Signer.sweep_now(s)
      assert row().status == "failed"
      stop_supervised!(s)

      # and again between freeing the action and re-sending it
      s = start_signer()
      assert {:ok, _, 1} = Signer.submit(s, "a", @params)
      assert send_nonces() == [1]
    end

    test "a bump whose hash was lost in the crash is still recognised as ours" do
      s = start_signer()
      assert {:ok, _, 0} = Signer.submit(s, "a", @params)
      stop_supervised!(s)
      mine_ours(0, "0xlostbump")

      s = start_signer()
      Signer.sweep_now(s)
      assert %{status: "pending", hash: "0xlostbump"} = row()
      assert {:ok, "0xlostbump", 0} = Signer.submit(s, "a", @params)
      assert send_nonces() == [0]
    end
  end

  describe "repeated rate limits" do
    test "no new nonce while the chain cannot be read, recovery once it can" do
      s = start_signer()
      refused(s)
      FakeRpc.mine(0)
      FakeRpc.set_chain_nonce(1)
      FakeRpc.set_lookup_raises(:always)

      for _ <- 1..5 do
        assert capture_log(fn -> Signer.sweep_now(s) end) =~ "cannot establish"
        assert {:ok, _, 0} = Signer.submit(s, "a", @params)
      end

      assert row().status == "pending"
      assert send_nonces() == []

      FakeRpc.set_lookup_raises(0)
      Signer.sweep_now(s)
      assert {:ok, _, 1} = Signer.submit(s, "a", @params)
      assert send_nonces() == [1]
    end

    test "refused again and again with the nonce free: always the same nonce" do
      s = start_signer()
      refused(s)
      FakeRpc.fail_next(@limited, 3)
      for _ <- 1..4, do: Signer.sweep_now(s)
      assert send_nonces() == [0]
      assert row().status == "pending"
    end
  end

  test "SpentNonce finds every holder, and says so when it cannot" do
    for n <- 0..20 do
      FakeRpc.mine(n)
      FakeRpc.advance(rem(n * 7, 13))
    end

    for n <- 0..20 do
      assert {:ok, %{tx: %{"nonce" => hex}}} = SpentNonce.find(FakeRpc, "fake", "0xBOT", n)
      assert hex == "0x" <> Integer.to_string(n, 16)
    end

    assert :unspent = SpentNonce.find(FakeRpc, "fake", "0xBOT", 21)
    # a count that moved without a visible tx is no evidence
    FakeRpc.mine(21, %{"block" => -1})
    assert {:error, {:holder_not_found, 0}} = SpentNonce.find(FakeRpc, "fake", "0xBOT", 21)
  end
end
