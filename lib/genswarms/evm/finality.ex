defmodule Genswarms.Evm.Finality do
  @moduledoc """
  When is a mined transaction safe to act on?

    * `:receipt` — a receipt with a status is enough. Fine for testnets, dev nodes and
      chains where a reorg is not a money risk for you.
    * `:finalized` — the receipt's block must be at or below the chain's `finalized`
      block (`eth_getBlockByNumber("finalized")`). Successful **and** reverted receipts
      both wait, so a reorg can never turn a recorded outcome into a different one.
      A missing or malformed finalized head raises; it never silently downgrades to
      `:receipt`.

  `policy/3` picks one from the chain id and the run mode. By default only Ethereum
  mainnet (1) and Arbitrum One (42161) use `:finalized` in `:prod`; pass
  `finalized_chains:` to widen that list, or pass an explicit policy to the signer.
  """

  alias Genswarms.Evm.Rpc

  @default_finalized_chains [1, 42_161]

  @type policy :: :receipt | :finalized

  @spec policy(pos_integer(), :dev | :prod, keyword()) :: policy()
  def policy(chain_id, mode, opts \\ []) do
    chains = Keyword.get(opts, :finalized_chains, @default_finalized_chains)
    if mode == :prod and chain_id in chains, do: :finalized, else: :receipt
  end

  @doc "Highest block a scanner may treat as settled under the policy."
  def scan_head(:receipt, rpc_mod, rpc, confirmations)
      when is_integer(confirmations) and confirmations >= 0,
      do: max(apply(rpc_mod, :block_number, [rpc]) - confirmations, 0)

  def scan_head(:finalized, rpc_mod, rpc, _confirmations) do
    case apply(rpc_mod, :finalized_block_number, [rpc]) do
      block when is_integer(block) and block >= 0 -> block
      _ -> raise "invalid finalized block number"
    end
  end

  @doc "True when `receipt` may be treated as terminal under the policy."
  def receipt_ready?(:receipt, _rpc_mod, _rpc, _receipt), do: true

  def receipt_ready?(:finalized, rpc_mod, rpc, receipt) do
    receipt_block = receipt |> Map.fetch!("blockNumber") |> Rpc.hex_to_int()
    receipt_block <= scan_head(:finalized, rpc_mod, rpc, 0)
  end
end
