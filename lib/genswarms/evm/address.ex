defmodule Genswarms.Evm.Address do
  @moduledoc """
  Ethereum address helpers — pure (keccak + secp256k1 in-BEAM, no network).

  Addresses flow through the chain layer as `0x`-prefixed **checksummed strings**
  (EIP-55). `to_bytes/1` converts one to the 20 raw bytes `ex_abi` wants for an
  `address` argument; `from_private_key/1` derives a signer's address; `eq?/2`
  compares case-insensitively (a log topic recovers lowercase).
  """

  @doc "Derive the checksummed `0x…` address for a raw 32-byte secp256k1 private key."
  def from_private_key(priv) when is_binary(priv) do
    priv |> Genswarms.Evm.Secp256k1.public_key() |> from_public_key()
  end

  @doc "Derive the checksummed `0x…` address for an uncompressed secp256k1 public key."
  def from_public_key(<<4, pub::binary-size(64)>>) do
    pub |> Genswarms.Evm.Keccak.hash_256() |> binary_part(12, 20) |> checksum()
  end

  @doc "Derive the address created by `sender` at `nonce` for a standard CREATE deploy."
  def create_address(sender, nonce) when is_integer(nonce) do
    [to_bytes(sender), nonce]
    |> ExRLP.encode()
    |> Genswarms.Evm.Keccak.hash_256()
    |> binary_part(12, 20)
    |> checksum()
  end

  @doc "20 raw bytes for an `0x…` address string (or pass-through a 20-byte binary)."
  def to_bytes(<<_::binary-size(20)>> = bin), do: bin

  def to_bytes(addr) when is_binary(addr) do
    hex = strip0x(addr)

    if hex40?(hex) and mixed_case?(hex) and not checksum_valid?(addr) do
      raise ArgumentError, "invalid EIP-55 checksum"
    end

    Base.decode16!(hex, case: :mixed)
  end

  @zero_hex String.duplicate("0", 40)

  @doc """
  Validate + canonicalize an address for STORAGE — `{:ok, checksummed}` | `:error`.

  Accepts only a binary of `"0x"` + exactly 40 hex chars whose EIP-55 checksum
  verifies when mixed-case, and rejects the zero address. Use it on any address that
  will later receive funds: a truncated even-length hex string would ABI-encode by
  silently left-padding into a valid-looking address nobody owns, so anything not
  byte-exact fails. Total:
  never raises, any non-conforming input (including non-UTF-8 bytes) is `:error`.
  """
  def normalize("0x" <> hex = addr) when byte_size(hex) == 40 do
    cond do
      not Enum.all?(:binary.bin_to_list(hex), &hex_char?/1) -> :error
      hex == @zero_hex -> :error
      not checksum_valid?(addr) -> :error
      true -> {:ok, checksum(hex)}
    end
  end

  def normalize(_addr), do: :error

  @doc "EIP-55 checksummed `0x…` string from a 20-byte binary or any-case hex string."
  def checksum(<<_::binary-size(20)>> = bin), do: checksum(Base.encode16(bin, case: :lower))

  def checksum(addr) when is_binary(addr) do
    lower = addr |> strip0x() |> String.downcase()
    hash = lower |> Genswarms.Evm.Keccak.hash_256() |> Base.encode16(case: :lower)

    out =
      Enum.zip(String.to_charlist(lower), String.to_charlist(hash))
      |> Enum.map(fn {c, h} ->
        if c in ?a..?f and (h in ?8..?9 or h in ?a..?f), do: c - 32, else: c
      end)

    "0x" <> List.to_string(out)
  end

  @doc "True when an address is unchecksummed or carries a valid EIP-55 checksum."
  def checksum_valid?(addr) when is_binary(addr) do
    hex = strip0x(addr)

    hex40?(hex) and
      (not mixed_case?(hex) or strip0x(checksum(hex)) == hex)
  end

  def checksum_valid?(_addr), do: false

  @doc "Case-insensitive address equality."
  def eq?(a, b), do: down(a) == down(b)

  defp down(a), do: a |> strip0x() |> String.downcase()

  defp hex40?(hex) do
    byte_size(hex) == 40 and Enum.all?(String.to_charlist(hex), &hex_char?/1)
  end

  defp hex_char?(c), do: c in ?0..?9 or c in ?a..?f or c in ?A..?F
  defp mixed_case?(hex), do: String.downcase(hex) != hex and String.upcase(hex) != hex
  defp strip0x("0x" <> h), do: h
  defp strip0x("0X" <> h), do: h
  defp strip0x(h), do: h
end
