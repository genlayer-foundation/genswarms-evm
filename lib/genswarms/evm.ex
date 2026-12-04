defmodule Genswarms.Evm do
  @moduledoc """
  EVM toolkit for genswarms swarms. A library package: it ships no swarm object; objects
  in the host (or in other packages) start a `Genswarms.Evm.Signer` per wallet and chain
  and call `Genswarms.Evm.Chain` from their own Tasks.

  | Module | Role |
  |---|---|
  | `Genswarms.Evm.Rpc` | JSON-RPC over curl, ordered same-chain failover, scrubbed errors |
  | `Genswarms.Evm.Transaction` | legacy EIP-155 encoding + signing (value supported) |
  | `Genswarms.Evm.Key` | signer-backend behaviour + fail-closed env loader (`Local`, `AwsKms`) |
  | `Genswarms.Evm.Signer` | nonce authority GenServer, write-ahead action-key ledger, sweep, reorg rules |
  | `Genswarms.Evm.Store` | injected ledger behaviour; `Store.Memory` for dev; `StoreConformance` |
  | `Genswarms.Evm.Finality` | `:receipt` vs `:finalized` policy |
  | `Genswarms.Evm.Chain` | caller-side send / deploy / await receipt / typed view |
  | `Genswarms.Evm.{Abi, Address, Keccak, Secp256k1}` | pure primitives, no NIFs |
  """

  @doc "Package version."
  def version, do: unquote(Mix.Project.config()[:version])
end
