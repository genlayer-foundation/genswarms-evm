-- ============================================================================
-- Genswarms.Evm — REFERENCE PostgreSQL schema for the Genswarms.Evm.Store contract
-- ============================================================================
--
-- A REFERENCE, not a migration runner: the host owns its schema and runs its own
-- migrations. Copy these statements, then prove your adapter with
-- `Genswarms.Evm.StoreConformance.run!(YourStore)` against a throwaway database —
-- the conformance suite, not this file, is the authority.
--
-- One row per logical on-chain transaction, keyed by (chain_id, sender, action_key).
-- The caller derives action_key from its own stable ids, e.g. "job-7:deploy".
-- Scoping by chain and sender keeps a shared database from letting one signer's rows
-- poison another signer's nonce selection or dedup.
--
-- The Signer is the single nonce authority for the sender; it assigns a gap-free nonce,
-- records this row BEFORE broadcasting (write-ahead, fail closed), and a background
-- sweep re-broadcasts a pending tx at the SAME nonce with a bumped gas_price. to_addr,
-- data, value and gas are stored so the replacement can be re-signed after a restart.
--
-- Wei amounts (value, gas_price) can exceed BIGINT; they are NUMERIC(78,0). The adapter
-- converts them to Elixir integers (Postgrex returns Decimal for NUMERIC).

CREATE TABLE IF NOT EXISTS evm_txs (
  chain_id    BIGINT NOT NULL,
  sender      TEXT   NOT NULL,                       -- lowercase 0x address
  action_key  TEXT   NOT NULL,
  nonce       BIGINT NOT NULL,
  to_addr     TEXT,                                  -- NULL = contract creation
  data        TEXT   NOT NULL DEFAULT '0x',          -- 0x calldata / initcode
  value       NUMERIC(78,0) NOT NULL DEFAULT 0,      -- wei
  gas         BIGINT NOT NULL,
  gas_price   NUMERIC(78,0) NOT NULL,                -- current (possibly bumped)
  hash        TEXT   NOT NULL,                       -- latest broadcast tx hash
  status      TEXT   NOT NULL CHECK (status IN ('pending', 'mined', 'failed')),
  attempts    INT    NOT NULL DEFAULT 1,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (chain_id, sender, action_key)
);

-- Boot reload + sweep read pending rows in nonce order; max(nonce) seeds next_nonce.
CREATE INDEX IF NOT EXISTS evm_txs_scope_status_nonce
  ON evm_txs (chain_id, sender, status, nonce);

-- record_tx (write-ahead; re-arms a failed row for the same key):
--   INSERT INTO evm_txs (chain_id, sender, action_key, nonce, to_addr, data, value, gas,
--                        gas_price, hash, status)
--   VALUES ($1, lower($2), $3, $4, $5, $6, $7, $8, $9, $10, 'pending')
--   ON CONFLICT (chain_id, sender, action_key) DO UPDATE SET
--     nonce = $4, to_addr = $5, data = $6, value = $7, gas = $8, gas_price = $9,
--     hash = $10, status = 'pending', attempts = 1, updated_at = now();
--
-- max_tx_nonce counts EVERY status (a mined row whose tx a reorg is replaying still
-- holds its nonce):
--   SELECT MAX(nonce) FROM evm_txs WHERE chain_id = $1 AND sender = lower($2);
