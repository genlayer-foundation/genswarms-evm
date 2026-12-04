defmodule Genswarms.Evm.IntegrationTest do
  # Live, read-only, no key. Run with: mix test --only integration
  # Target: GenLayer Chain Testnet (Arbitrum Orbit, chain id 4221), public RPC.
  use ExUnit.Case, async: true

  alias Genswarms.Evm.Rpc

  @moduletag :integration
  @rpc System.get_env("EVM_INTEGRATION_RPC", "https://rpc.testnet-chain.genlayer.com")

  test "chain id and endpoint verification" do
    assert Rpc.chain_id(@rpc) == 4_221
    assert :ok = Rpc.verify_endpoints!(@rpc, 4_221)
  end

  test "finalized head is at or below latest" do
    latest = Rpc.block_number(@rpc)
    finalized = Rpc.finalized_block_number(@rpc)
    assert finalized <= latest and finalized > 0
  end
end
