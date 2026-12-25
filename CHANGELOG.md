# Changelog

## 0.1.0 — unreleased

- Rate-limited JSON-RPC errors (code `-32005` or `-32017`, or a "rate limit" / "too many
  requests" / "limit exceeded" message; never a revert) now fail over to the next
  endpoint, even under HTTP 200. On the last endpoint a rate limit (or HTTP 429) is
  retried up to `:rate_limit_retries` times (default 2) with doubling
  `:rate_limit_backoff_ms` (default 500). `eth_sendRawTransaction` still never fails over
  or retries. Exhausted retries return the usual `{:rpc_error, method, error}`;
  `Rpc.rate_limited?/1` tells a rate limit apart.

- Signer: an action whose nonce another program used no longer stays stuck. The signer
  reads from the chain which transaction holds the nonce, and only frees the action when
  it is somebody else's; without proof it re-sends nothing and logs an error.
  `Genswarms.Evm.SpentNonce`, `Rpc.nonce_at/3`, `Rpc.block_with_txs/2`.
- JSON-RPC over curl with ordered failover, URL scrubbing, endpoint verification.
  `rpc:` takes one URL, a comma-separated string, or a list of URLs.
- Legacy EIP-155 signing, Keccak-256, secp256k1 (RFC 6979), ABI and EIP-55 helpers.
- `Genswarms.Evm.Key` behaviour with `Local` and `AwsKms` backends; prod refuses raw keys.
- `Genswarms.Evm.Signer`: nonce authority with durable action-key ledger, write-ahead,
  restart replay, stuck-tx rebroadcast, reorg handling. Carries tx `value`.
- `Genswarms.Evm.Finality`, `Genswarms.Evm.Chain` facade.
- `Genswarms.Evm.Store` behaviour, memory store, conformance suite, reference SQL schema.
