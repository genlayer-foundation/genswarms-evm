defmodule Genswarms.Evm.Key.Local do
  @moduledoc """
  In-memory raw secp256k1 key. **Development and tests only** — `Genswarms.Evm.Key.load/1`
  refuses it in `:prod`. `inspect/1` shows only the address.
  """

  @behaviour Genswarms.Evm.Key

  alias Genswarms.Evm.{Address, Secp256k1}

  @derive {Inspect, only: [:address]}
  @enforce_keys [:address, :private_key]
  defstruct [:address, :private_key]

  @doc "Build from `0x`-hex, bare hex, or 32 raw bytes. `{:ok, key}` | `{:error, :invalid_private_key}`."
  def new(<<_::binary-size(32)>> = priv) do
    {:ok, %__MODULE__{address: Address.from_private_key(priv), private_key: priv}}
  rescue
    _ -> {:error, :invalid_private_key}
  end

  def new("0x" <> hex), do: new(hex)

  def new(hex) when is_binary(hex) and byte_size(hex) == 64 do
    case Base.decode16(hex, case: :mixed) do
      {:ok, priv} -> new(priv)
      :error -> {:error, :invalid_private_key}
    end
  end

  def new(_), do: {:error, :invalid_private_key}

  @doc "Like `new/1` but raises (tests, scripts)."
  def new!(raw) do
    case new(raw) do
      {:ok, key} -> key
      {:error, reason} -> raise ArgumentError, "invalid local key: #{reason}"
    end
  end

  @impl true
  def address(%__MODULE__{address: address}), do: address

  @impl true
  def sign_digest(%__MODULE__{private_key: priv}, <<_::binary-size(32)>> = digest),
    do: {:ok, Secp256k1.sign(digest, priv)}
end
