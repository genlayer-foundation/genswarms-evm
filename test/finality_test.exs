defmodule Genswarms.Evm.FinalityTest.FakeRpc do
  def block_number(%{latest: latest}) when is_integer(latest), do: latest
  def block_number(_rpc), do: raise("latest must not be read")

  def finalized_block_number(%{finalized: finalized}), do: finalized
  def finalized_block_number(_rpc), do: raise("finalized unavailable")
end

defmodule Genswarms.Evm.FinalityTest.ReceiptRpc do
  def receipt(agent, _hash) do
    Agent.get_and_update(agent, fn state ->
      {receipt, state} =
        case state.receipt do
          [receipt | rest] -> {receipt, Map.put(state, :receipt, rest)}
          receipt -> {receipt, state}
        end

      {receipt, Map.update!(state, :receipt_calls, &(&1 + 1))}
    end)
  end

  def finalized_block_number(agent) do
    Agent.get_and_update(agent, fn %{finalized: [head | rest]} = state ->
      {head,
       state
       |> Map.put(:finalized, rest)
       |> Map.update!(:finalized_calls, &(&1 + 1))}
    end)
  end
end

defmodule Genswarms.Evm.FinalityTest do
  use ExUnit.Case, async: true

  alias Genswarms.Evm.{Chain, Finality}
  alias Genswarms.Evm.FinalityTest.{FakeRpc, ReceiptRpc}

  test "default policy: only Ethereum mainnet and Arbitrum One use finalized, and only in prod" do
    assert Finality.policy(42_161, :prod) == :finalized
    assert Finality.policy(1, :prod) == :finalized
    assert Finality.policy(42_161, :dev) == :receipt
    assert Finality.policy(421_614, :prod) == :receipt
    assert Finality.policy(8_453, :prod) == :receipt
    assert Finality.policy(4_221, :prod) == :receipt
  end

  test "the finalized chain list is configurable" do
    assert Finality.policy(8_453, :prod, finalized_chains: [8_453]) == :finalized
    assert Finality.policy(1, :prod, finalized_chains: []) == :receipt
  end

  test "finalized scan heads do not consult latest or subtract confirmations" do
    assert Finality.scan_head(:finalized, FakeRpc, %{finalized: 80}, 20) == 80
    assert Finality.scan_head(:receipt, FakeRpc, %{latest: 80}, 20) == 60
  end

  test "missing and malformed finalized heads fail instead of downgrading" do
    assert_raise RuntimeError, ~r/finalized unavailable/, fn ->
      Finality.scan_head(:finalized, FakeRpc, %{}, 20)
    end

    assert_raise RuntimeError, ~r/invalid finalized block number/, fn ->
      Finality.scan_head(:finalized, FakeRpc, %{finalized: "0x50"}, 20)
    end
  end

  test "successful and reverted receipts both wait for their block to finalize" do
    rpc = %{finalized: 9}

    for status <- ["0x1", "0x0"] do
      receipt = %{"status" => status, "blockNumber" => "0xa"}
      refute Finality.receipt_ready?(:finalized, FakeRpc, rpc, receipt)
      assert Finality.receipt_ready?(:receipt, FakeRpc, rpc, receipt)
    end

    assert Finality.receipt_ready?(:finalized, FakeRpc, %{finalized: 10}, %{
             "status" => "0x1",
             "blockNumber" => "0xa"
           })
  end

  defp chain(rpc, finality, sleeps) do
    %Chain{
      rpc: rpc,
      chain_id: 1,
      signer: self(),
      sender: "0x0000000000000000000000000000000000000001",
      rpc_mod: ReceiptRpc,
      finality: finality,
      sleep_fn: fn ms -> Agent.update(sleeps, &[ms | &1]) end
    }
  end

  test "a mined receipt backs off while its block is not finalized" do
    {:ok, rpc} =
      Agent.start_link(fn ->
        %{
          receipt: %{"status" => "0x1", "blockNumber" => "0xa"},
          finalized: [9, 10],
          receipt_calls: 0,
          finalized_calls: 0
        }
      end)

    {:ok, sleeps} = Agent.start_link(fn -> [] end)

    assert {:ok, %{"status" => "0x1"}} =
             Chain.await_receipt(
               chain(rpc, :finalized, sleeps),
               "0xtx",
               System.monotonic_time(:millisecond) + 10_000
             )

    assert Agent.get(sleeps, &Enum.reverse/1) == [5_000]

    assert Agent.get(rpc, &Map.take(&1, [:receipt_calls, :finalized_calls])) == %{
             receipt_calls: 2,
             finalized_calls: 2
           }
  end

  test "receipt mode polls a pending receipt every 200ms" do
    {:ok, rpc} =
      Agent.start_link(fn ->
        %{
          receipt: [nil, %{"status" => "0x1"}],
          finalized: [],
          receipt_calls: 0,
          finalized_calls: 0
        }
      end)

    {:ok, sleeps} = Agent.start_link(fn -> [] end)

    assert {:ok, %{"status" => "0x1"}} =
             Chain.await_receipt(
               chain(rpc, :receipt, sleeps),
               "0xtx",
               System.monotonic_time(:millisecond) + 1_000
             )

    assert Agent.get(sleeps, &Enum.reverse/1) == [200]
  end

  test "finalized mode polls a missing receipt once per second" do
    {:ok, rpc} =
      Agent.start_link(fn ->
        %{
          receipt: [nil, %{"status" => "0x1", "blockNumber" => "0xa"}],
          finalized: [10],
          receipt_calls: 0,
          finalized_calls: 0
        }
      end)

    {:ok, sleeps} = Agent.start_link(fn -> [] end)

    assert {:ok, %{"status" => "0x1"}} =
             Chain.await_receipt(
               chain(rpc, :finalized, sleeps),
               "0xtx",
               System.monotonic_time(:millisecond) + 2_000
             )

    assert Agent.get(sleeps, &Enum.reverse/1) == [1_000]
  end

  test "a reverted receipt is reported with its status once final" do
    {:ok, rpc} =
      Agent.start_link(fn ->
        %{
          receipt: %{"status" => "0x0", "blockNumber" => "0xa"},
          finalized: [10],
          receipt_calls: 0,
          finalized_calls: 0
        }
      end)

    {:ok, sleeps} = Agent.start_link(fn -> [] end)

    assert {:reverted, "0x0", _} =
             Chain.await_receipt(
               chain(rpc, :finalized, sleeps),
               "0xtx",
               System.monotonic_time(:millisecond) + 2_000
             )
  end
end
