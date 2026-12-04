defmodule Genswarms.Evm.Store.Memory do
  @moduledoc """
  In-memory `Genswarms.Evm.Store` (a named Agent). It survives a **signer** restart but
  not a **node** restart, so a crash-and-reboot can re-broadcast an action at a fresh
  nonce. Development and tests only: `Genswarms.Evm.Signer` refuses it in `:prod` unless
  started with `allow_ephemeral: true`.

  Start it in the host's supervision tree (`{Genswarms.Evm.Store.Memory, []}`) or call
  `ensure_started/0`.
  """

  @behaviour Genswarms.Evm.Store

  use Agent

  @name __MODULE__

  def start_link(_opts \\ []), do: Agent.start_link(fn -> %{} end, name: @name)

  @doc "Start unlinked if not running (scripts, tests)."
  def ensure_started do
    case Agent.start(fn -> %{} end, name: @name) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end
  end

  @doc "Drop every row (tests)."
  def reset, do: Agent.update(@name, fn _ -> %{} end)

  @doc "All rows (tests, introspection)."
  def all, do: Agent.get(@name, &Map.values/1)

  @impl true
  def record_tx(row) do
    row = normalize(row)
    key = {row.chain_id, row.sender, row.action_key}

    Agent.update(@name, fn state ->
      Map.put(state, key, Map.merge(row, %{status: "pending", attempts: 1}))
    end)
  end

  @impl true
  def get_tx(chain_id, sender, action_key),
    do: Agent.get(@name, &Map.get(&1, {chain_id, down(sender), action_key}))

  @impl true
  def bump_tx(chain_id, sender, action_key, gas_price, hash) do
    update(chain_id, sender, action_key, fn row ->
      %{row | gas_price: gas_price, hash: hash, attempts: row.attempts + 1}
    end)
  end

  @impl true
  def mark_tx(chain_id, sender, action_key, status) when status in ["mined", "failed", "pending"],
    do: update(chain_id, sender, action_key, &%{&1 | status: status})

  @impl true
  def load_pending_txs(chain_id, sender) do
    sender = down(sender)

    Agent.get(@name, fn state ->
      state
      |> Map.values()
      |> Enum.filter(
        &(&1.chain_id == chain_id and &1.sender == sender and &1.status == "pending")
      )
      |> Enum.sort_by(& &1.nonce)
    end)
  end

  @impl true
  def max_tx_nonce(chain_id, sender) do
    sender = down(sender)

    Agent.get(@name, fn state ->
      state
      |> Map.values()
      |> Enum.filter(&(&1.chain_id == chain_id and &1.sender == sender))
      |> Enum.map(& &1.nonce)
      |> Enum.max(fn -> nil end)
    end)
  end

  defp update(chain_id, sender, action_key, fun) do
    key = {chain_id, down(sender), action_key}

    Agent.update(@name, fn state ->
      case Map.fetch(state, key) do
        {:ok, row} -> Map.put(state, key, fun.(row))
        :error -> state
      end
    end)
  end

  defp normalize(row) do
    %{
      chain_id: Map.fetch!(row, :chain_id),
      sender: down(Map.fetch!(row, :sender)),
      action_key: Map.fetch!(row, :action_key),
      nonce: Map.fetch!(row, :nonce),
      to: Map.get(row, :to),
      data: Map.get(row, :data, "0x"),
      value: Map.get(row, :value, 0),
      gas: Map.fetch!(row, :gas),
      gas_price: Map.fetch!(row, :gas_price),
      hash: Map.fetch!(row, :hash),
      status: "pending",
      attempts: 1
    }
  end

  defp down(addr) when is_binary(addr), do: String.downcase(addr)
end
