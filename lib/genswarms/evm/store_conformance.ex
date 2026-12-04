defmodule Genswarms.Evm.StoreConformance do
  @moduledoc """
  Executable conformance suite for a host's `Genswarms.Evm.Store`. Run it against the
  REAL store connected to a throwaway database as part of the host's own gates:

      Genswarms.Evm.StoreConformance.run!(MyApp.EvmStore)

  Raises on the first violation with a labelled message; returns `:ok`. Rows are minted
  under a unique chain id and sender, so a dirty database does not confuse it — but it
  writes, so never point it at production.

  Every lookup probes the MISS case next to the hit: a store that answers the same row
  for any key would otherwise pass and silently break dedup.
  """

  def run!(store) do
    u = System.unique_integer([:positive])
    chain_id = 900_000_000 + rem(u, 99_999_999)
    sender = ("0x" <> String.pad_leading(Integer.to_string(u, 16), 40, "a")) |> String.downcase()

    other_sender =
      ("0x" <> String.pad_leading(Integer.to_string(u, 16), 40, "b")) |> String.downcase()

    row = fn key, nonce ->
      %{
        chain_id: chain_id,
        sender: sender,
        action_key: key,
        nonce: nonce,
        to: nil,
        data: "0x6001",
        value: 10_000_000_000_000_000_000,
        gas: 100_000,
        gas_price: 1_000,
        hash: "0x" <> String.duplicate(Integer.to_string(rem(nonce, 10)), 64)
      }
    end

    check!("empty scope has no max nonce", store.max_tx_nonce(chain_id, sender) == nil)
    check!("empty scope has no pending rows", store.load_pending_txs(chain_id, sender) == [])

    check!("record_tx write-ahead returns :ok", store.record_tx(row.("k:a", 5)) == :ok)
    check!("record_tx second key returns :ok", store.record_tx(row.("k:b", 6)) == :ok)

    a = store.get_tx(chain_id, sender, "k:a")
    check!("get_tx hit returns the row", match?(%{nonce: 5, status: "pending", attempts: 1}, a))
    check!("get_tx keeps value above 2^63", a.value == 10_000_000_000_000_000_000)
    check!("get_tx keeps to = nil for creation", a.to == nil)
    check!("get_tx miss on key", store.get_tx(chain_id, sender, "k:missing") == nil)
    check!("get_tx miss on sender", store.get_tx(chain_id, other_sender, "k:a") == nil)
    check!("get_tx miss on chain", store.get_tx(chain_id + 1, sender, "k:a") == nil)

    check!(
      "load_pending_txs returns pending rows in nonce order",
      Enum.map(store.load_pending_txs(chain_id, sender), & &1.action_key) == ["k:a", "k:b"]
    )

    check!("max_tx_nonce", store.max_tx_nonce(chain_id, sender) == 6)
    check!("max_tx_nonce miss on sender", store.max_tx_nonce(chain_id, other_sender) == nil)

    new_hash = "0x" <> String.duplicate("e", 64)
    check!("bump_tx :ok", store.bump_tx(chain_id, sender, "k:a", 1_150, new_hash) == :ok)
    a = store.get_tx(chain_id, sender, "k:a")

    check!(
      "bump_tx updates price, hash, attempts",
      a.gas_price == 1_150 and a.hash == new_hash and a.attempts == 2
    )

    check!("bump_tx keeps nonce", a.nonce == 5)

    check!("mark_tx mined :ok", store.mark_tx(chain_id, sender, "k:b", "mined") == :ok)

    check!(
      "mined row is still readable (dedup tombstone)",
      store.get_tx(chain_id, sender, "k:b").status == "mined"
    )

    check!(
      "load_pending_txs excludes mined",
      Enum.map(store.load_pending_txs(chain_id, sender), & &1.action_key) == ["k:a"]
    )

    check!("max_tx_nonce counts mined rows", store.max_tx_nonce(chain_id, sender) == 6)

    check!("mark_tx failed :ok", store.mark_tx(chain_id, sender, "k:a", "failed") == :ok)
    check!("record_tx re-arms a failed key", store.record_tx(row.("k:a", 7)) == :ok)
    a = store.get_tx(chain_id, sender, "k:a")

    check!(
      "re-armed row is pending at the new nonce, attempts 1",
      a.status == "pending" and a.nonce == 7 and a.attempts == 1
    )

    check!(
      "sender is matched case-insensitively",
      store.get_tx(chain_id, String.upcase(sender) |> String.replace("0X", "0x"), "k:a") != nil
    )

    :ok
  end

  defp check!(label, true) do
    IO.puts("ok   " <> label)
  end

  defp check!(label, _), do: raise("Genswarms.Evm.Store conformance failed: " <> label)
end
