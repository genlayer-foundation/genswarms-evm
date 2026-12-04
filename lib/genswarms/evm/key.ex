defmodule Genswarms.Evm.Key do
  @moduledoc """
  Pluggable secp256k1 signer backends. A key signs exactly one 32-byte digest at a time
  and reports its address; it never exposes private material (`inspect/1` shows only the
  address).

  Backends shipped here:

    * `Genswarms.Evm.Key.Local` — a raw private key held in memory. **Development and
      tests only.**
    * `Genswarms.Evm.Key.AwsKms` — an AWS KMS `ECC_SECG_P256K1` key. The key never leaves
      KMS; its public identity is checked against an expected address before it may sign.

  A third backend implements this behaviour and is passed as a struct to
  `Genswarms.Evm.Signer` / `Genswarms.Evm.Transaction.sign_legacy_with/2`.

  ## Fail-closed loading

  `load/2` builds a key from environment variables under a prefix (default `EVM`):

  | Variable | Meaning |
  |---|---|
  | `<P>_SIGNER` | `local` or `aws_kms`. Unset means `local` in `:dev`; required in `:prod` |
  | `<P>_PRIVATE_KEY` | raw hex key, `local` backend only |
  | `<P>_ADDRESS` | expected signer address. Required for `aws_kms`; checked when set for `local` |
  | `<P>_KMS_KEY_ID` | KMS key id or ARN |
  | `<P>_KMS_REGION` | KMS region |

  In `mode: :prod` the loader **refuses** the `local` backend and refuses to start if
  `<P>_PRIVATE_KEY` is set at all, even next to a KMS config, so a raw key can never sit
  beside a production signer. Error values never contain key material or KMS ids.
  """

  @callback address(key :: struct()) :: String.t()
  @callback sign_digest(key :: struct(), digest :: <<_::256>>) ::
              {:ok, {r :: binary, s :: binary, recovery_id :: 0..1}} | {:error, term()}

  alias Genswarms.Evm.Key.{AwsKms, Local}

  @doc "Checksummed address of any backend key."
  def address(%mod{} = key), do: mod.address(key)

  @doc "Sign one 32-byte digest with any backend key."
  def sign_digest(%mod{} = key, <<_::binary-size(32)>> = digest), do: mod.sign_digest(key, digest)

  @doc """
  Load a key from `env` (default `System.get_env()`).

  Options: `:mode` (`:dev` | `:prod`, required), `:prefix` (default `"EVM"`), `:env`,
  `:kms_open` (test seam, default `&AwsKms.open/1`).
  Returns `{:ok, key}` | `{:error, reason}` where `reason` is an atom.
  """
  def load(opts) when is_list(opts) do
    mode = Keyword.fetch!(opts, :mode)
    prefix = Keyword.get(opts, :prefix, "EVM")
    env = Keyword.get(opts, :env, System.get_env())
    kms_open = Keyword.get(opts, :kms_open, &AwsKms.open/1)
    get = fn name -> trimmed(env["#{prefix}_#{name}"]) end

    backend =
      case get.("SIGNER") do
        nil -> if mode == :prod, do: :missing, else: :local
        "local" -> :local
        "aws_kms" -> :aws_kms
        _ -> :invalid
      end

    cond do
      mode not in [:dev, :prod] -> {:error, :invalid_mode}
      backend == :invalid -> {:error, :invalid_signer_backend}
      backend == :missing -> {:error, :signer_backend_required}
      mode == :prod and get.("PRIVATE_KEY") != nil -> {:error, :raw_key_forbidden_in_prod}
      mode == :prod and backend == :local -> {:error, :raw_key_forbidden_in_prod}
      backend == :local -> load_local(get)
      backend == :aws_kms -> load_kms(get, kms_open)
    end
  end

  defp load_local(get) do
    with raw when is_binary(raw) <- get.("PRIVATE_KEY") || {:error, :private_key_required},
         {:ok, key} <- Local.new(raw) do
      case get.("ADDRESS") do
        nil ->
          {:ok, key}

        expected ->
          if Genswarms.Evm.Address.eq?(expected, key.address),
            do: {:ok, key},
            else: {:error, :signer_identity_mismatch}
      end
    end
  end

  defp load_kms(get, kms_open) do
    with key_id when is_binary(key_id) <- get.("KMS_KEY_ID") || {:error, :kms_config_incomplete},
         region when is_binary(region) <- get.("KMS_REGION") || {:error, :kms_config_incomplete},
         expected when is_binary(expected) <- get.("ADDRESS") || {:error, :kms_config_incomplete} do
      kms_open.(key_id: key_id, region: region, expected_address: expected)
    end
  end

  defp trimmed(nil), do: nil

  defp trimmed(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      v -> v
    end
  end
end
