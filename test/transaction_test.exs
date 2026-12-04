defmodule Genswarms.Evm.TransactionTest do
  use ExUnit.Case, async: true

  alias Genswarms.Evm.{Abi, Address, Keccak, Secp256k1}
  alias Genswarms.Evm.Key.Local
  alias Genswarms.Evm.Transaction, as: Tx

  @anvil_key Base.decode16!(
               "ac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80",
               case: :lower
             )

  # KEYSTONE: the canonical signed transaction published in EIP-155 itself.
  # nonce 9, gasPrice 20 gwei, gas 21000, to 0x3535…35, value 1 ether, no data,
  # chainId 1, private key 0x4646…46.
  @eip155_params %{
    nonce: 9,
    gas_price: 20_000_000_000,
    gas: 21_000,
    to: "0x3535353535353535353535353535353535353535",
    value: 1_000_000_000_000_000_000,
    data: "",
    chain_id: 1
  }
  @eip155_raw "0xf86c098504a817c800825208943535353535353535353535353535353535353535880de0b6b3a76400008025a028ef61340bd939bc2195fe537567866003e1a15d3c71ff63e1590620aa636276a067cbe9d8997f761aecb703304b3800ccf555c9f3dc64214b297fb1966a3b6d83"

  test "EIP-155 canonical signed tx, byte for byte" do
    key = :binary.copy(<<0x46>>, 32)
    {raw, hash} = Tx.sign_legacy(@eip155_params, key)
    assert raw == @eip155_raw

    assert hash ==
             "0x" <>
               Base.encode16(
                 Keccak.hash_256(Base.decode16!(String.slice(raw, 2..-1//1), case: :lower)),
                 case: :lower
               )
  end

  test "signing through a Key backend produces the same bytes as the raw key" do
    key = :binary.copy(<<0x46>>, 32)
    assert {:ok, {@eip155_raw, _hash}} = Tx.sign_legacy_with(@eip155_params, Local.new!(key))
  end

  test "value defaults to zero and is part of the signed preimage" do
    params = Map.delete(@eip155_params, :value)
    assert Tx.legacy_digest(params) == Tx.legacy_digest(Map.put(params, :value, 0))
    refute Tx.legacy_digest(params) == Tx.legacy_digest(@eip155_params)
  end

  test "a contract creation encodes `to` as the empty string" do
    {raw, _} =
      Tx.sign_legacy(%{@eip155_params | to: :create, value: 0, data: <<0x60, 0x01>>}, @anvil_key)

    [_n, _gp, _g, to, _v, data | _] =
      raw |> String.slice(2..-1//1) |> Base.decode16!(case: :lower) |> ExRLP.decode()

    assert to == ""
    assert data == <<0x60, 0x01>>
  end

  test "v = recid + 35 + 2*chainId and the signature recovers the signer" do
    for chain_id <- [31_337, 4_221, 42_161] do
      to = Address.to_bytes("0x3535353535353535353535353535353535353535")
      digest = Keccak.hash_256(ExRLP.encode([1, 1, 21_000, to, 0, "", chain_id, 0, 0]))
      {r, s, recid} = Secp256k1.sign(digest, @anvil_key)
      <<4, pub::binary>> = Secp256k1.recover(digest, r, s, recid)

      assert Address.checksum(binary_part(Keccak.hash_256(pub), 12, 20)) ==
               "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266"

      {raw, _} =
        Tx.sign_legacy(
          %{nonce: 1, gas_price: 1, gas: 21_000, to: to, value: 0, data: "", chain_id: chain_id},
          @anvil_key
        )

      [_, _, _, _, _, _, v, _, _] =
        raw |> String.slice(2..-1//1) |> Base.decode16!(case: :lower) |> ExRLP.decode()

      assert :binary.decode_unsigned(v) == recid + 35 + 2 * chain_id
    end
  end

  test "Transfer topic and ERC-20 selector derive from the signature, not a hand-typed constant" do
    assert Base.encode16(Abi.event_topic0("Transfer(address,address,uint256)"), case: :lower) ==
             "ddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef"

    <<selector::binary-size(4), _::binary>> =
      Abi.encode_call("transfer", [:address, {:uint, 256}], [<<0::160>>, 0])

    assert Base.encode16(selector, case: :lower) == "a9059cbb"
  end
end
