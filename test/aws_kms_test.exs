defmodule Genswarms.Evm.AwsKmsTest do
  use ExUnit.Case, async: true

  alias Genswarms.Evm.{Address, Key, Secp256k1}
  alias Genswarms.Evm.Key.{AwsKms, Local}
  alias Genswarms.Evm.Transaction, as: Tx

  @key_arn "arn:aws:kms:eu-west-1:123456789012:key/mrk-1234567890abcdef"
  @region "eu-west-1"
  @public_key Base.decode16!(
                "0479be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798" <>
                  "483ada7726a3c4655da4fbfc0e1108a8fd17b448a68554199c47d08ffb10d4b8",
                case: :lower
              )
  @spki Base.decode16!(
          "3056301006072a8648ce3d020106052b8104000a034200" <>
            "0479be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798" <>
            "483ada7726a3c4655da4fbfc0e1108a8fd17b448a68554199c47d08ffb10d4b8",
          case: :lower
        )
  @address "0x7E5F4552091A69125d5DfCb7b8C2659029395Bdf"
  @digest Base.decode16!("229ac0963953d2e465136942c0f6d38013da85f7fc14d5f4a2962887dc7731b9",
            case: :lower
          )
  @signature_der Base.decode16!(
                   "3045022100879e6e16bac43cd1b7ebee637ccc86d25959e92c3d93b50f54cec2058a8ba17a" <>
                     "02207af09e0ec3ae0787577ee94125bd6e2fd6fbfe85f0b2cc5c3b82b0f09dff7624",
                   case: :lower
                 )
  @curve_order 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141

  test "opens an approved secp256k1 signing key from its full KMS response" do
    parent = self()

    assert {:ok, key} =
             AwsKms.open(
               key_id: @key_arn,
               region: @region,
               expected_address: @address,
               request: fn request, region ->
                 send(parent, {:request, request, region})
                 {:ok, public_key_response()}
               end
             )

    assert_receive {:request, {:get_public_key, @key_arn}, @region}
    assert Key.address(key) == @address
    assert Address.from_public_key(@public_key) == @address

    rendered = inspect(key)
    assert rendered =~ @address
    refute rendered =~ @key_arn
    refute rendered =~ @region
  end

  test "rejects wrong KMS metadata and returned-key drift" do
    for mutation <- [
          %{"KeySpec" => "ECC_NIST_P256"},
          %{"KeyUsage" => "ENCRYPT_DECRYPT"},
          %{"SigningAlgorithms" => ["RSASSA_PSS_SHA_256"]},
          %{"KeyId" => "arn:aws:kms:eu-west-1:123456789012:key/mrk-other"}
        ] do
      assert {:error, :invalid_kms_key} =
               open_with_response(Map.merge(public_key_response(), mutation))
    end
  end

  test "rejects a KMS public key that differs from the approved manifest identity" do
    assert {:error, :signer_identity_mismatch} =
             AwsKms.open(
               key_id: @key_arn,
               region: @region,
               expected_address: "0x2B5AD5c4795c026514f8317c7a215E218DcCD6cF",
               request: fn _, _ -> {:ok, public_key_response()} end
             )
  end

  test "converts a DER KMS signature into recoverable low-s Ethereum fields" do
    assert {:ok, key} = open_signing_key(@signature_der)
    assert {:ok, {r, s, recovery_id}} = Key.sign_digest(key, @digest)
    assert recovery_id == 0
    assert byte_size(r) == 32
    assert byte_size(s) == 32
    assert Secp256k1.recover(@digest, r, s, recovery_id) == @public_key
  end

  test "normalizes a high-s KMS signature before finding its recovery id" do
    {:"ECDSA-Sig-Value", r, low_s} =
      :public_key.der_decode(:"ECDSA-Sig-Value", @signature_der)

    high_der =
      :public_key.der_encode(:"ECDSA-Sig-Value", {:"ECDSA-Sig-Value", r, @curve_order - low_s})

    assert {:ok, key} = open_signing_key(high_der)
    assert {:ok, {r_bytes, s_bytes, recovery_id}} = Key.sign_digest(key, @digest)
    assert :binary.decode_unsigned(s_bytes) <= div(@curve_order, 2)
    assert Secp256k1.recover(@digest, r_bytes, s_bytes, recovery_id) == @public_key
  end

  test "collapses malformed signatures and AWS failures to a sanitized error" do
    for response <- [
          {:ok, %{"Signature" => Base.encode64(<<1, 2, 3>>)}},
          {:error, :secret_payload}
        ] do
      assert {:ok, key} = open_signing_key(response)
      assert {:error, :signing_unavailable} = Key.sign_digest(key, @digest)
    end
  end

  test "rejects a signature that is recoverable only with non-Ethereum id 2" do
    r = 1
    s = 1
    public_key = Secp256k1.recover(@digest, <<r::256>>, <<s::256>>, 2)
    address = Address.from_public_key(public_key)
    spki_prefix = Base.decode16!("3056301006072a8648ce3d020106052b8104000a034200", case: :lower)

    der =
      :public_key.der_encode(:"ECDSA-Sig-Value", {:"ECDSA-Sig-Value", r, s})

    assert {:ok, key} =
             AwsKms.open(
               key_id: @key_arn,
               region: @region,
               expected_address: address,
               request: fn
                 {:get_public_key, @key_arn}, @region ->
                   {:ok,
                    public_key_response()
                    |> Map.put("PublicKey", Base.encode64(spki_prefix <> public_key))}

                 {:sign_digest, @key_arn, @digest}, @region ->
                   {:ok,
                    %{
                      "KeyId" => @key_arn,
                      "SigningAlgorithm" => "ECDSA_SHA_256",
                      "Signature" => Base.encode64(der)
                    }}
               end
             )

    assert {:error, :signing_unavailable} = Key.sign_digest(key, @digest)
  end

  test "raw signing and split legacy encoding preserve the existing transaction bytes" do
    raw_key = <<1::256>>

    params = %{
      nonce: 7,
      gas_price: 1_000_000_000,
      gas: 21_000,
      to: "0x1111111111111111111111111111111111111111",
      value: 123,
      data: <<>>,
      chain_id: 42_161
    }

    digest = Tx.legacy_digest(params)
    assert {:ok, signature} = Key.sign_digest(Local.new!(raw_key), digest)
    assert Tx.encode_signed_legacy(params, signature) == Tx.sign_legacy(params, raw_key)
    assert Key.address(Local.new!(raw_key)) == @address
  end

  test "legacy transaction encoding rejects non-Ethereum recovery ids" do
    params = %{
      nonce: 0,
      gas_price: 1,
      gas: 21_000,
      to: "0x1111111111111111111111111111111111111111",
      value: 0,
      data: <<>>,
      chain_id: 42_161
    }

    for recovery_id <- 2..3 do
      assert_raise ArgumentError, ~r/recovery id must be 0 or 1/, fn ->
        Tx.encode_signed_legacy(params, {<<1::256>>, <<1::256>>, recovery_id})
      end
    end
  end

  defp open_with_response(response) do
    AwsKms.open(
      key_id: @key_arn,
      region: @region,
      expected_address: @address,
      request: fn _, _ -> {:ok, response} end
    )
  end

  defp open_signing_key(sign_response) do
    AwsKms.open(
      key_id: @key_arn,
      region: @region,
      expected_address: @address,
      request: fn
        {:get_public_key, @key_arn}, @region ->
          {:ok, public_key_response()}

        {:sign_digest, @key_arn, @digest}, @region ->
          case sign_response do
            der when is_binary(der) ->
              {:ok,
               %{
                 "KeyId" => @key_arn,
                 "SigningAlgorithm" => "ECDSA_SHA_256",
                 "Signature" => Base.encode64(der)
               }}

            response ->
              response
          end
      end
    )
  end

  defp public_key_response do
    %{
      "KeyId" => @key_arn,
      "KeySpec" => "ECC_SECG_P256K1",
      "KeyUsage" => "SIGN_VERIFY",
      "SigningAlgorithms" => ["ECDSA_SHA_256"],
      "PublicKey" => Base.encode64(@spki)
    }
  end
end
