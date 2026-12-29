defmodule Genswarms.Evm.SpentNonce do
  @moduledoc """
  Which transaction used a wallet's nonce?

  A missing receipt does not prove a transaction was never mined: the hash may be an
  earlier gas bump nobody remembers, or the endpoint may lag. The signer must know before
  it gives an action a new nonce, or the action could run twice. The chain has the answer:
  exactly one transaction holds each nonce. `find/4` locates the block where the sender's
  transaction count passed `nonce` and reads the transaction from it.

  Needs `eth_getTransactionCount` at past blocks. It searches back from the head in
  doubling steps, so a recent nonce needs only recent state. An endpoint that cannot
  answer (pruned state, rate limit, lag) gives `{:error, reason}`, never a guess.
  """

  alias Genswarms.Evm.Rpc

  @type holder :: %{hash: String.t(), block: non_neg_integer(), tx: map()}

  @doc "`:unspent` | `{:ok, holder}` | `{:error, reason}`. Never raises."
  @spec find(module(), term(), String.t(), non_neg_integer()) ::
          :unspent | {:ok, holder()} | {:error, term()}
  def find(rpc_mod, rpc, sender, nonce) do
    head = rpc_mod.block_number(rpc)
    spent? = fn block -> rpc_mod.nonce_at(rpc, sender, block) > nonce end

    if spent?.(head) do
      {low, high} = bracket(spent?, head, 1)
      block = bisect(spent?, low, high)

      rpc_mod.block_with_txs(rpc, block)
      |> Map.fetch!("transactions")
      |> Enum.find(&holds?(&1, sender, nonce))
      |> case do
        %{"hash" => "0x" <> _ = hash} = tx -> {:ok, %{hash: hash, block: block, tx: tx}}
        _ -> {:error, {:holder_not_found, block}}
      end
    else
      :unspent
    end
  rescue
    e -> {:error, {:lookup_failed, Exception.message(e)}}
  end

  # `high` is spent. Returns {unspent block (-1 before genesis), spent block}.
  defp bracket(_spent?, 0, _step), do: {-1, 0}

  defp bracket(spent?, high, step) do
    low = max(high - step, 0)
    if spent?.(low), do: bracket(spent?, low, step * 2), else: {low, high}
  end

  defp bisect(_spent?, low, high) when high - low <= 1, do: high

  defp bisect(spent?, low, high) do
    mid = div(low + high, 2)
    if spent?.(mid), do: bisect(spent?, low, mid), else: bisect(spent?, mid, high)
  end

  defp holds?(%{"from" => from, "nonce" => n}, sender, nonce),
    do: String.downcase(from) == String.downcase(sender) and Rpc.hex_to_int(n) == nonce

  defp holds?(_tx, _sender, _nonce), do: false
end
