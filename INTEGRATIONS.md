# INTEGRATIONS — genswarms-evm

A library: it opens no ports and has no inbound consumers of its own. Every connection is
made on behalf of the host app, with configuration the host passes in.

## Outbound

| # | To | Transport | Auth | Endpoint | Cadence | Degrades to | Code |
|---|---|---|---|---|---|---|---|
| 1 | EVM JSON-RPC node(s) | HTTPS POST via `curl` subprocess; URL in a 0600 `--config` tempfile, never in argv | API key, if any, embedded in the URL the host passes (`rpc:` option; host chooses the env var) | host-supplied; one URL, a comma-separated string, or a list of URLs: ≤ 4 same-chain endpoints in failover order | per call; signer sweep every `sweep_ms` (default 15 s) while txs are pending | next endpoint on curl failure / 429 / 5xx / JSON-RPC rate-limit error (`-32005`, `-32017`, or a rate-limit message, even under HTTP 200); on the last endpoint a rate limit is retried up to 2 times with backoff (`:rate_limit_retries`, `:rate_limit_backoff_ms`); none of this for `eth_sendRawTransaction`; then `{:error, _}` | `lib/genswarms/evm/rpc.ex:69`, `lib/genswarms/evm/rpc.ex:121`, `lib/genswarms/evm/rpc.ex:199`, `lib/genswarms/evm/rpc.ex:287` |
| 2 | AWS KMS (`GetPublicKey`, `Sign`) | HTTPS via `ex_aws` / `hackney` (optional deps) | standard ExAws credential chain (`AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` / instance role); key from `<P>_KMS_KEY_ID`, region `<P>_KMS_REGION` | regional KMS endpoint | `GetPublicKey` once at load; `Sign` once per signed tx | `{:error, :kms_unavailable}`; nothing is broadcast | `lib/genswarms/evm/key/aws_kms.ex:63`, `lib/genswarms/evm/key/aws_kms.ex:150` |

## Inbound

None.

## Storage

Host-supplied `Genswarms.Evm.Store` implementation (reference schema
`priv/reference_schema.sql`). Written before every broadcast; read on signer start.

## Environment variables

Read only by `Genswarms.Evm.Key.load/1` (`lib/genswarms/evm/key.ex:56`), prefix `<P>`
chosen by the host (default `EVM`):

| Name | Use |
|---|---|
| `<P>_SIGNER` | `local` or `aws_kms` (required in prod) |
| `<P>_PRIVATE_KEY` | raw key, `local` only; its presence is fatal in prod |
| `<P>_ADDRESS` | optional expected signer address |
| `<P>_KMS_KEY_ID` | KMS key id / ARN |
| `<P>_KMS_REGION` | KMS region |
