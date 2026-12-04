defmodule Genswarms.Evm.Transaction do
  @moduledoc """
  Legacy (type-0) EIP-155 transaction encoding and signing. Pure given inputs (no network).

  Steps (every one is a place a subtle bug sends funds to a dead address):

    1. RLP the 9 unsigned fields `[nonce, gasPrice, gas, to, value, data, chainId, 0, 0]`.
       Integers encode minimal big-endian (0 → empty string, NOT a zero byte);
       `to` is 20 raw bytes for a call or the **empty string** for a deploy;
       `data` is raw bytes.
    2. `digest = keccak256(rlp_unsigned)` — the EIP-155 preimage.
    3. `{r, s, recovery_id} = sign_digest(key, digest)` — any `Genswarms.Evm.Key` backend.
    4. `v = recovery_id + 35 + 2*chainId` (EIP-155 — NOT `+27`, which is replayable
       and rejected by real chains even though lenient dev nodes accept it).
    5. RLP `[nonce, gasPrice, gas, to, value, data, v, r, s]` (r, s minimal big-endian)
       → `0x`-hex raw tx. The tx hash is `keccak256(signed_rlp)`.

  `params` is a map with `nonce, gas_price, gas, to, data, chain_id` and optional
  `value` (wei, default 0). `:to` is `:create` (deploy), an `0x…` address string, or 20
  raw bytes.
  """

  alias Genswarms.Evm.{Address, Key, Keccak, Secp256k1}

  @doc "Sign with a raw 32-byte private key. Returns `{raw_hex, tx_hash_hex}`."
  def sign_legacy(params, <<_::binary-size(32)>> = priv) do
    signature = params |> legacy_digest() |> Secp256k1.sign(priv)
    encode_signed_legacy(params, signature)
  end

  @doc "Sign with any `Genswarms.Evm.Key` backend. `{:ok, {raw_hex, hash_hex}}` | `{:error, _}`."
  def sign_legacy_with(params, key) do
    with {:ok, signature} <- Key.sign_digest(key, legacy_digest(params)) do
      {:ok, encode_signed_legacy(params, signature)}
    end
  end

  @doc "Return the 32-byte EIP-155 signing digest for a legacy transaction."
  def legacy_digest(params) do
    %{nonce: nonce, gas_price: gas_price, gas: gas, data: data, chain_id: cid} = params
    to_field = to_field(Map.fetch!(params, :to))
    value = Map.get(params, :value, 0)

    [nonce, gas_price, gas, to_field, value, data, cid, 0, 0]
    |> ExRLP.encode()
    |> Keccak.hash_256()
  end

  @doc "Encode a legacy transaction from a recoverable `{r, s, recovery_id}` signature."
  def encode_signed_legacy(params, {r, s, recovery_id})
      when is_binary(r) and is_binary(s) and recovery_id in 0..1 do
    %{nonce: nonce, gas_price: gas_price, gas: gas, data: data, chain_id: cid} = params
    to_field = to_field(Map.fetch!(params, :to))
    value = Map.get(params, :value, 0)
    v = recovery_id + 35 + 2 * cid

    signed =
      ExRLP.encode([
        nonce,
        gas_price,
        gas,
        to_field,
        value,
        data,
        v,
        :binary.decode_unsigned(r),
        :binary.decode_unsigned(s)
      ])

    {"0x" <> Base.encode16(signed, case: :lower),
     "0x" <> Base.encode16(Keccak.hash_256(signed), case: :lower)}
  end

  def encode_signed_legacy(_params, {r, s, _recovery_id}) when is_binary(r) and is_binary(s) do
    raise ArgumentError, "Ethereum recovery id must be 0 or 1"
  end

  # Empty string for a contract creation; 20 raw bytes for a call.
  defp to_field(:create), do: ""
  defp to_field(<<_::binary-size(20)>> = bin), do: bin
  defp to_field(addr) when is_binary(addr), do: Address.to_bytes(addr)
end
