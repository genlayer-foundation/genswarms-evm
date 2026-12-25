# genswarms-evm

EVM toolkit for [genswarms](https://github.com/genlayerlabs/genswarms) swarms: the
pieces an agent needs to move value on an EVM chain **without ever sending a transaction
twice**.

- JSON-RPC over `curl` with ordered failover across up to 4 same-chain endpoints
  (`eth_sendRawTransaction` never fails over; errors are scrubbed of URLs and keys).
  Rate limits fail over too, including providers that answer them with HTTP 200 and a
  JSON-RPC error (codes `-32005`/`-32017` or a "rate limit" message); the last endpoint
  gets a short bounded retry (`:rate_limit_retries`, default 2, with backoff).
- Legacy EIP-155 signing (RFC 6979 secp256k1 via OTP `:crypto`, pure-Elixir Keccak-256),
  ABI helpers (`ex_abi`), EIP-55 addresses.
- Pluggable signer backends behind `Genswarms.Evm.Key`: `Local` (dev) and `AwsKms`
  (prod, `ECC_SECG_P256K1` keys). **Prod mode refuses raw keys.**
- `Genswarms.Evm.Signer`: one GenServer per (wallet, chain), the nonce authority, with a
  durable tx ledger keyed by `action_key`, write-ahead of broadcast, replay after
  restart, stuck-tx rebroadcast, reorg handling.
- `Genswarms.Evm.Finality`: when a receipt is safe to act on (`finalized` tag on chains
  that have it, confirmation depth elsewhere).
- `Genswarms.Evm.Chain`: a thin facade (submit / send / deploy / await / view).

It is a library package (`kind: "library"` in `swarmidx.json`): no swarm objects, no
supervision tree of its own. The host starts signers in its own tree.

## Install

```elixir
# mix.exs of the host app — genswarms itself is a peer dependency the host supplies
{:genswarms_evm, github: "genlayer-foundation/genswarms-evm"},
# only when using the AWS KMS backend:
{:ex_aws, "~> 2.6"}, {:ex_aws_kms, "~> 2.6"}, {:hackney, "~> 1.25"}
```

`curl` must be on `PATH`.

## Usage

```elixir
{:ok, key} = Genswarms.Evm.Key.load(mode: :prod, prefix: "SETTLEMENT")   # SETTLEMENT_SIGNER=aws_kms …

{:ok, signer} =
  Genswarms.Evm.Signer.start_link(
    rpc: rpc_urls, chain_id: 8453, key: key,
    store_mod: MyApp.EvmTxStore,          # implements Genswarms.Evm.Store
    mode: :prod, finality: Genswarms.Evm.Finality.policy(8453, :prod)
  )

chain = Genswarms.Evm.Chain.new(rpc: rpc_urls, chain_id: 8453, signer: signer, verify: true)

# The action key is the idempotency key: same key → same tx, forever.
{:ok, %{hash: h, receipt: r}} = Genswarms.Evm.Chain.send(chain, "payout:job-42", token, data)
```

### Public API

| Module | Functions |
|---|---|
| `Genswarms.Evm.Rpc` | `call/3,4`, `call!/3,4`, `endpoints/1`, `verify_endpoints!/3`, `chain_id/1`, `gas_price/1`, `nonce/2`, `nonce_at/3`, `block_with_txs/2`, `block_number/1`, `finalized_block_number/1`, `balance/2`, `estimate_gas/2`, `eth_call/4`, `call_tx/3`, `eth_call_as/4`, `code/2`, `send_raw/2`, `receipt/2`, `get_logs/2`, `hex_to_int/1`, `int_to_hex/1` |
| `Genswarms.Evm.Transaction` | `sign_legacy/2`, `sign_legacy_with/2`, `legacy_digest/1`, `encode_signed_legacy/2` |
| `Genswarms.Evm.Key` (behaviour) | callbacks `address/1`, `sign_digest/2`; `load/1` |
| `Genswarms.Evm.Key.Local` / `.AwsKms` | backends |
| `Genswarms.Evm.Signer` | `start_link/1`, `submit/3`, `known_tx/2`, `notify_mined/2`, `notify_failed/2`, `sweep_now/1`, `next_nonce/1`, `address/1` |
| `Genswarms.Evm.Chain` | `new/1`, `submit/5`, `send/5`, `deploy/4`, `await_tx/3`, `await_receipt/2,3`, `estimate/2`, `view/7`, `has_code?/2` |
| `Genswarms.Evm.Finality` | `policy/3`, `scan_head/4`, `receipt_ready?/4` |
| `Genswarms.Evm.Store` (behaviour) | `record_tx/1`, `get_tx/3`, `bump_tx/5`, `mark_tx/4`, `load_pending_txs/2`, `max_tx_nonce/2` |
| `Genswarms.Evm.Store.Memory` | in-memory store for dev and tests (refused in prod unless `allow_ephemeral: true`) |
| `Genswarms.Evm.StoreConformance` | `run!/1` — run it against your adapter |
| `Genswarms.Evm.Keccak`, `.Secp256k1`, `.Address`, `.Abi` | primitives |

## Signer keys

`Genswarms.Evm.Key.load(mode:, prefix: "EVM")` reads `<P>_SIGNER` (`local` | `aws_kms`),
`<P>_PRIVATE_KEY` (local only), `<P>_ADDRESS` (optional identity check),
`<P>_KMS_KEY_ID`, `<P>_KMS_REGION`. In `:prod` the backend must be explicit, `local` is
refused, and **any** `<P>_PRIVATE_KEY` in the environment is refused
(`:raw_key_forbidden_in_prod`), even next to a KMS config. Key structs never print the
private key (`Inspect` shows only the address).

## Signer guarantees

1. **One action key → at most one live transaction.** `submit/3` with a known key
   returns the recorded tx instead of signing again. A mined row is a permanent tombstone.
2. **Write-ahead.** The ledger row (nonce, data, value, gas, gas price, hash) is written
   before broadcast; a store failure means nothing is broadcast.
3. **Replay after restart.** On start the signer reloads pending rows and seeds its
   nonce from `max(chain pending nonce, ledger max + 1)`.
4. **Stuck tx.** The sweep rebroadcasts a pending tx at the same nonce with gas price
   +15% after `stuck_after_ms`, as long as the nonce is free.
   **Nonce taken by another program.** If a pending action's nonce is spent, the signer
   finds the transaction that holds it (`Genswarms.Evm.SpentNonce`). Ours (same hash, or
   same target, data and value): adopted. Somebody else's: the row is failed and the
   action takes a fresh nonce, at once on submit or on the caller's next submit after a
   sweep. No clear answer (rate limit, pruned state): nothing is re-sent, the row stays
   pending, `submit/3` returns `{:error, {:nonce_unresolved, nonce, why}}` if it was the
   one to notice, and an error is logged. The endpoint must serve
   `eth_getTransactionCount` back to the block that used the nonce. Under `:receipt` one
   block is proof enough; `:finalized` waits until the other transaction is final.
5. **Reorgs.** Under a `:finalized` policy a tx is terminal only once its block is at
   or below the finalized head; if an unfinalized receipt disappears the sweep
   rebroadcasts at the original nonce. Under `:receipt` a reorged-out mined tx is not
   re-driven; use `:finalized` where that matters.

## Store

Inject a module implementing `Genswarms.Evm.Store`. `priv/reference_schema.sql` is the
reference SQL schema (one table, `evm_txs`, keyed by `(chain_id, sender, action_key)`);
values and gas prices are `NUMERIC(78,0)` because they exceed 64 bits. Prove an adapter
with `Genswarms.Evm.StoreConformance.run!(MyStore)`.

## Not supported (yet)

EIP-1559 / typed transactions (all txs are legacy EIP-155), EIP-712, contract-wallet
signers, a Postgres adapter (hosts own their database; the schema is provided).

## Checks

`checks/run.sh` — brand / private-host grep gate, formatter, `mix test`. Live read-only
tests: `mix test --only integration` (GenLayer Chain Testnet public RPC, no key).

## Why GenLayer support is a separate package

GenLayer transactions are EVM transactions, but their encoding (GenVM calldata,
`addTransaction` params, fees, consensus status codes) follows the consensus contracts,
which change with each protocol release (Phase 2 → Phase 3 → Clarke all changed
`addTransaction`). Signing, nonces and the ledger do not. Keeping them apart lets EVM-only
users (relayers, settlement keepers) skip the GenLayer surface and lets
[`genswarms-genlayer`](https://github.com/genlayer-foundation/genswarms-genlayer) release
on the protocol's cadence, with its vector tooling (genlayer-js via node) kept out of
this package.

## License

MIT
