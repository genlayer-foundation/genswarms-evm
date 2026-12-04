# Changelog

## 0.1.0 — unreleased

- JSON-RPC over curl with ordered failover, URL scrubbing, endpoint verification.
  `rpc:` takes one URL, a comma-separated string, or a list of URLs.
- Legacy EIP-155 signing, Keccak-256, secp256k1 (RFC 6979), ABI and EIP-55 helpers.
- `Genswarms.Evm.Key` behaviour with `Local` and `AwsKms` backends; prod refuses raw keys.
- `Genswarms.Evm.Signer`: nonce authority with durable action-key ledger, write-ahead,
  restart replay, stuck-tx rebroadcast, reorg handling. Carries tx `value`.
- `Genswarms.Evm.Finality`, `Genswarms.Evm.Chain` facade.
- `Genswarms.Evm.Store` behaviour, memory store, conformance suite, reference SQL schema.
