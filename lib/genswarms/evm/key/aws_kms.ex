defmodule Genswarms.Evm.Key.AwsKms do
  @moduledoc """
  AWS KMS `ECC_SECG_P256K1` digest signer (production backend).

  `open/1` fetches the KMS public key, checks the key spec, usage and algorithm, derives
  the address and refuses to return a key whose address differs from `expected_address`.
  `sign_digest/2` asks KMS to sign a 32-byte digest, low-s normalizes the DER signature
  and recovers the Ethereum recovery id against the pinned public key.

  Needs the optional deps `ex_aws`, `ex_aws_kms` and `hackney` (credentials come from the
  standard ExAws chain). The `:request` option replaces the AWS call (tests, other SDKs).
  `inspect/1` shows only the address; errors are atoms that carry no key id.
  """

  @behaviour Genswarms.Evm.Key

  alias Genswarms.Evm.{Address, Secp256k1}

  @curve_order 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141
  @ec_public_key_oid {1, 2, 840, 10_045, 2, 1}
  @secp256k1_oid {1, 3, 132, 0, 10}

  @derive {Inspect, only: [:address]}
  defstruct [:key_id, :region, :address, :public_key, :request]

  @doc "Fetch and validate the KMS public identity before it may sign."
  def open(opts) when is_list(opts) do
    key_id = Keyword.fetch!(opts, :key_id)
    region = Keyword.fetch!(opts, :region)
    expected = Keyword.fetch!(opts, :expected_address)
    request = Keyword.get(opts, :request, &request/2)

    with true <- nonempty?(key_id) and nonempty?(region),
         {:ok, response} <- request.({:get_public_key, key_id}, region),
         :ok <- validate_metadata(response, key_id),
         {:ok, public_key} <- decode_public_key(response["PublicKey"]),
         address = Address.from_public_key(public_key),
         true <- Address.eq?(address, expected) do
      {:ok,
       %__MODULE__{
         key_id: key_id,
         region: region,
         address: address,
         public_key: public_key,
         request: request
       }}
    else
      false -> {:error, :signer_identity_mismatch}
      {:error, :invalid_kms_key} = error -> error
      _ -> {:error, :kms_unavailable}
    end
  rescue
    _ -> {:error, :invalid_kms_key}
  catch
    _, _ -> {:error, :kms_unavailable}
  end

  @impl true
  def address(%__MODULE__{address: address}), do: address

  @doc "Ask KMS to sign a digest and recover the Ethereum recovery id."
  @impl true
  def sign_digest(%__MODULE__{} = key, <<_::binary-size(32)>> = digest) do
    with {:ok, response} <-
           key.request.({:sign_digest, key.key_id, digest}, key.region),
         :ok <- validate_signature_metadata(response, key.key_id),
         {:ok, der} <- decode_blob(response["Signature"]),
         {:ok, {r, s}} <- decode_signature(der),
         {:ok, signature} <- recover_signature(digest, r, s, key.public_key) do
      {:ok, signature}
    else
      _ -> {:error, :signing_unavailable}
    end
  rescue
    _ -> {:error, :signing_unavailable}
  catch
    _, _ -> {:error, :signing_unavailable}
  end

  defp validate_metadata(response, key_id) do
    if response["KeyId"] == key_id and response["KeySpec"] == "ECC_SECG_P256K1" and
         response["KeyUsage"] == "SIGN_VERIFY" and
         "ECDSA_SHA_256" in (response["SigningAlgorithms"] || []),
       do: :ok,
       else: {:error, :invalid_kms_key}
  end

  defp validate_signature_metadata(response, key_id) do
    if response["KeyId"] == key_id and response["SigningAlgorithm"] == "ECDSA_SHA_256",
      do: :ok,
      else: {:error, :invalid_kms_signature}
  end

  defp decode_public_key(blob) do
    with {:ok, der} <- decode_blob(blob),
         {:SubjectPublicKeyInfo, {:AlgorithmIdentifier, @ec_public_key_oid, parameters},
          <<4, _::binary-size(64)>> = public_key} <-
           :public_key.der_decode(:SubjectPublicKeyInfo, der),
         true <- secp256k1_parameters?(parameters) do
      {:ok, public_key}
    else
      _ -> {:error, :invalid_kms_key}
    end
  rescue
    _ -> {:error, :invalid_kms_key}
  end

  defp secp256k1_parameters?({:namedCurve, @secp256k1_oid}), do: true

  defp secp256k1_parameters?(der) when is_binary(der),
    do: :public_key.der_decode(:EcpkParameters, der) == {:namedCurve, @secp256k1_oid}

  defp secp256k1_parameters?(_), do: false

  defp decode_signature(der) do
    case :public_key.der_decode(:"ECDSA-Sig-Value", der) do
      {:"ECDSA-Sig-Value", r, s}
      when r > 0 and r < @curve_order and s > 0 and s < @curve_order ->
        {:ok, {r, min(s, @curve_order - s)}}

      _ ->
        {:error, :invalid_kms_signature}
    end
  rescue
    _ -> {:error, :invalid_kms_signature}
  end

  defp recover_signature(digest, r, s, expected_public_key) do
    r = <<r::256>>
    s = <<s::256>>

    case Enum.find(0..1, &recovers?(&1, digest, r, s, expected_public_key)) do
      nil -> {:error, :invalid_kms_signature}
      recovery_id -> {:ok, {r, s, recovery_id}}
    end
  end

  defp recovers?(recovery_id, digest, r, s, expected_public_key) do
    Secp256k1.recover(digest, r, s, recovery_id) == expected_public_key
  rescue
    _ -> false
  end

  defp decode_blob(<<48, _::binary>> = der), do: {:ok, der}
  defp decode_blob(blob) when is_binary(blob), do: Base.decode64(blob)
  defp decode_blob(_), do: :error

  # Called through apply/3 so this module compiles without the optional AWS deps.
  defp request({:get_public_key, key_id}, region) do
    op = apply(ExAws.KMS, :get_public_key, [key_id])
    apply(ExAws, :request, [op, [region: region]])
  end

  defp request({:sign_digest, key_id, digest}, region) do
    op =
      apply(ExAws.KMS, :sign, [
        Base.encode64(digest),
        key_id,
        "ECDSA_SHA_256",
        [message_type: "DIGEST"]
      ])

    apply(ExAws, :request, [op, [region: region]])
  end

  defp nonempty?(value), do: is_binary(value) and String.trim(value) != ""
end
