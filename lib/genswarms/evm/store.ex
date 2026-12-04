defmodule Genswarms.Evm.Store do
  @moduledoc """
  The durable tx-ledger seam for `Genswarms.Evm.Signer`. The **host owns the schema**
  (reference: `priv/reference_schema.sql`) and implements this behaviour over its own
  database; prove an implementation with `Genswarms.Evm.StoreConformance.run!/1`.

  One row per logical on-chain transaction, keyed by `(chain_id, sender, action_key)`.
  `action_key` is the caller's stable id for one logical step (e.g. `"job-7:deploy"`).
  Scoping by chain and sender means a database shared across chains or wallets can never
  let one signer's rows poison another's nonce selection or dedup.

  Row map (every callback that returns rows returns this shape):

      %{chain_id: pos_integer, sender: lowercase "0x…", action_key: String.t,
        nonce: non_neg_integer, to: "0x…" | nil (nil = contract creation),
        data: "0x…", value: non_neg_integer (wei), gas: pos_integer,
        gas_price: non_neg_integer (wei, current — possibly bumped),
        hash: "0x…" (latest broadcast), status: "pending" | "mined" | "failed",
        attempts: pos_integer}

  Semantics the signer relies on (the conformance suite checks each):

    * `record_tx/1` is a **write-ahead**: the signer calls it before broadcasting and
      refuses to broadcast unless it returns `:ok`. On conflict with an existing
      `failed` row for the same key it re-arms that row (new nonce/hash, `pending`,
      attempts 1). The signer never calls it while a `pending`/`mined` row exists.
    * `get_tx/3` returns rows of **any** status. A `mined` row is a permanent dedup
      tombstone: a re-submitted action key returns the original hash, even after a reorg
      removed the tx (the reorg also reverted the nonce, so the original raw tx is the
      correct recovery, not a fresh-nonce copy).
    * `load_pending_txs/2` returns only `pending` rows, in nonce order.
    * `max_tx_nonce/2` counts rows of **any** status (the next nonce must clear a mined
      row whose tx a reorg is still replaying).
    * Lookups are exact on all three key parts: a miss must return `nil`/`[]`.
  """

  @type row :: %{
          chain_id: pos_integer(),
          sender: String.t(),
          action_key: String.t(),
          nonce: non_neg_integer(),
          to: String.t() | nil,
          data: String.t(),
          value: non_neg_integer(),
          gas: pos_integer(),
          gas_price: non_neg_integer(),
          hash: String.t(),
          status: String.t(),
          attempts: pos_integer()
        }

  @callback record_tx(row :: map()) :: :ok | {:error, term()}
  @callback get_tx(chain_id :: pos_integer(), sender :: String.t(), action_key :: String.t()) ::
              row() | nil
  @callback bump_tx(
              chain_id :: pos_integer(),
              sender :: String.t(),
              action_key :: String.t(),
              gas_price :: non_neg_integer(),
              hash :: String.t()
            ) :: :ok | {:error, term()}
  @callback mark_tx(
              chain_id :: pos_integer(),
              sender :: String.t(),
              action_key :: String.t(),
              status :: String.t()
            ) :: :ok | {:error, term()}
  @callback load_pending_txs(chain_id :: pos_integer(), sender :: String.t()) :: [row()]
  @callback max_tx_nonce(chain_id :: pos_integer(), sender :: String.t()) ::
              non_neg_integer() | nil
end
