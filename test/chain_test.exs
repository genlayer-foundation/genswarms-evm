defmodule Genswarms.Evm.StoreConformanceTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO

  alias Genswarms.Evm.{Store.Memory, StoreConformance}

  setup_all do
    :ok = Memory.ensure_started()
    :ok
  end

  test "the memory store passes the conformance suite" do
    out = capture_io(fn -> assert StoreConformance.run!(Memory) == :ok end)
    refute out =~ "FAIL"
  end

  test "a store that forgets rows is rejected" do
    assert_raise RuntimeError, ~r/conformance failed: get_tx hit returns the row/, fn ->
      capture_io(fn -> StoreConformance.run!(Genswarms.Evm.SignerReorgTest.NullLedger) end)
    end
  end
end

defmodule Genswarms.Evm.ChainTest do
  # Caller-side plumbing over a real Signer with fake RPC/Tx/Key and the memory store.
  use ExUnit.Case, async: false

  alias Genswarms.Evm.{Chain, Signer}
  alias Genswarms.Evm.Store.Memory
  alias Genswarms.Evm.Test.{FakeKey, FakeRpc, FakeTx}

  @sender "0x00000000000000000000000000000000000000bb"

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

  defp start(opts \\ []) do
    signer =
      start_supervised!(
        {Signer,
         Keyword.merge(
           [
             rpc: "fake",
             rpc_mod: FakeRpc,
             tx_mod: FakeTx,
             store_mod: Memory,
             chain_id: 4_221,
             key: %FakeKey{address: @sender},
             auto_sweep: false
           ],
           opts
         )}
      )

    %Chain{
      rpc: "fake",
      chain_id: 4_221,
      signer: signer,
      sender: @sender,
      rpc_mod: FakeRpc,
      sleep_fn: fn _ -> :ok end,
      receipt_timeout_ms: 50
    }
  end

  defp row(k), do: Memory.get_tx(4_221, @sender, k)

  test "send: estimate with 30% buffer, carry value, mark mined on success" do
    chain = start()
    FakeRpc.set_estimate({:ok, 100_000})

    # The receipt must exist before await; FakeTx hashes are deterministic per nonce+price.
    {_, hash} = FakeTx.encode_signed_legacy(%{nonce: 0, gas_price: 1_000}, nil)
    FakeRpc.set_receipt(hash, %{"status" => "0x1", "blockNumber" => "0x1"})

    assert {:ok, %{hash: ^hash, nonce: 0, receipt: %{"status" => "0x1"}}} =
             Chain.send(chain, "job:1", "0x" <> String.duplicate("1", 40), <<1>>, value: 42)

    assert [%{value: 42}] = FakeRpc.sends()
    Signer.next_nonce(chain.signer)
    assert %{status: "mined", gas: 130_000, value: 42} = row("job:1")
  end

  test "a known action resumes without any gas read" do
    chain = start()
    assert {:ok, hash, 0} = Chain.submit(chain, "job:2", "0x" <> String.duplicate("1", 40), <<1>>)
    FakeRpc.set_gas_raises(true)
    FakeRpc.set_estimate({:error, :would_revert})

    assert {:ok, ^hash, 0} =
             Chain.submit(chain, "job:2", "0x" <> String.duplicate("1", 40), <<1>>)
  end

  test "an estimate failure is an error and broadcasts nothing" do
    chain = start()

    FakeRpc.set_estimate(
      {:error, {:rpc_error, "eth_estimateGas", %{"message" => "execution reverted"}}}
    )

    assert {:error, {:estimate_gas_failed, _}} =
             Chain.submit(chain, "job:3", "0x" <> String.duplicate("1", 40), <<1>>)

    assert FakeRpc.sends() == []
  end

  test "a reverted receipt marks the row failed and a retry re-arms at a fresh nonce" do
    chain = start()
    {_, hash} = FakeTx.encode_signed_legacy(%{nonce: 0, gas_price: 1_000}, nil)
    FakeRpc.set_receipt(hash, %{"status" => "0x0", "blockNumber" => "0x1"})

    assert {:error, {:reverted, "0x0", _}} =
             Chain.send(chain, "job:4", "0x" <> String.duplicate("1", 40), <<1>>, gas: 50_000)

    Signer.next_nonce(chain.signer)
    assert row("job:4").status == "failed"

    assert {:ok, _hash, 1} =
             Chain.submit(chain, "job:4", "0x" <> String.duplicate("1", 40), <<1>>, gas: 50_000)
  end

  test "a receipt timeout leaves the row pending (the sweep owns it)" do
    chain = start()

    assert {:error, {:receipt_timeout, :receipt}} =
             Chain.send(chain, "job:5", "0x" <> String.duplicate("1", 40), <<1>>, gas: 50_000)

    assert row("job:5").status == "pending"
  end

  test "deploy derives the CREATE address when the receipt omits it" do
    chain = start()
    {_, hash} = FakeTx.encode_signed_legacy(%{nonce: 0, gas_price: 1_000}, nil)
    FakeRpc.set_receipt(hash, %{"status" => "0x1", "blockNumber" => "0x1"})

    assert {:ok, %{address: address}} = Chain.deploy(chain, "job:6", <<0x60, 0x00>>, gas: 90_000)
    assert address == Genswarms.Evm.Address.create_address(@sender, 0)
    assert row("job:6").to == nil
  end

  test "prod refuses the ephemeral memory store unless explicitly allowed" do
    Process.flag(:trap_exit, true)

    assert {:error, :ephemeral_store_in_prod} =
             Signer.start_link(
               rpc: "fake",
               rpc_mod: FakeRpc,
               store_mod: Memory,
               chain_id: 1,
               key: %FakeKey{},
               mode: :prod,
               auto_sweep: false
             )

    assert {:ok, _} =
             Signer.start_link(
               rpc: "fake",
               rpc_mod: FakeRpc,
               store_mod: Memory,
               chain_id: 1,
               key: %FakeKey{},
               mode: :prod,
               allow_ephemeral: true,
               auto_sweep: false
             )
  end
end
