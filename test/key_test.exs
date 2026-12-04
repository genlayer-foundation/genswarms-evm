defmodule Genswarms.Evm.KeyTest do
  use ExUnit.Case, async: true

  alias Genswarms.Evm.Key
  alias Genswarms.Evm.Key.Local

  @anvil_hex "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80"
  @anvil_addr "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266"

  defp kms_ok(parent) do
    fn opts ->
      send(parent, {:kms_open, opts})
      {:ok, %Local{address: opts[:expected_address], private_key: <<1::256>>}}
    end
  end

  describe "dev mode" do
    test "unset backend loads the local key" do
      assert {:ok, key} = Key.load(mode: :dev, env: %{"EVM_PRIVATE_KEY" => @anvil_hex})
      assert Key.address(key) == @anvil_addr
    end

    test "a custom prefix reads its own variables" do
      env = %{"GENLAYER_PRIVATE_KEY" => @anvil_hex, "EVM_PRIVATE_KEY" => "junk"}
      assert {:ok, key} = Key.load(mode: :dev, prefix: "GENLAYER", env: env)
      assert Key.address(key) == @anvil_addr
    end

    test "an expected address that does not match the key is refused" do
      env = %{"EVM_PRIVATE_KEY" => @anvil_hex, "EVM_ADDRESS" => "0x" <> String.duplicate("1", 40)}
      assert {:error, :signer_identity_mismatch} = Key.load(mode: :dev, env: env)
    end

    test "missing or malformed raw key" do
      assert {:error, :private_key_required} = Key.load(mode: :dev, env: %{})

      assert {:error, :invalid_private_key} =
               Key.load(mode: :dev, env: %{"EVM_PRIVATE_KEY" => "0x1234"})

      assert {:error, :invalid_private_key} =
               Key.load(
                 mode: :dev,
                 env: %{"EVM_PRIVATE_KEY" => "0x" <> String.duplicate("0", 64)}
               )
    end

    test "KMS can be selected in dev (staging)" do
      env = %{
        "EVM_SIGNER" => "aws_kms",
        "EVM_KMS_KEY_ID" => "key-1",
        "EVM_KMS_REGION" => "eu-west-1",
        "EVM_ADDRESS" => @anvil_addr
      }

      assert {:ok, _} = Key.load(mode: :dev, env: env, kms_open: kms_ok(self()))
      assert_received {:kms_open, opts}
      assert opts[:key_id] == "key-1" and opts[:region] == "eu-west-1"
    end
  end

  describe "prod mode fails closed" do
    test "refuses the local backend" do
      env = %{"EVM_SIGNER" => "local", "EVM_PRIVATE_KEY" => @anvil_hex}
      assert {:error, :raw_key_forbidden_in_prod} = Key.load(mode: :prod, env: env)
    end

    test "refuses to start when a raw key sits next to a KMS config" do
      env = %{
        "EVM_SIGNER" => "aws_kms",
        "EVM_PRIVATE_KEY" => @anvil_hex,
        "EVM_KMS_KEY_ID" => "key-1",
        "EVM_KMS_REGION" => "eu-west-1",
        "EVM_ADDRESS" => @anvil_addr
      }

      assert {:error, :raw_key_forbidden_in_prod} =
               Key.load(mode: :prod, env: env, kms_open: kms_ok(self()))

      refute_received {:kms_open, _}
    end

    test "requires an explicit backend" do
      assert {:error, :signer_backend_required} = Key.load(mode: :prod, env: %{})
    end

    test "KMS needs key id, region and the expected address" do
      base = %{
        "EVM_SIGNER" => "aws_kms",
        "EVM_KMS_KEY_ID" => "k",
        "EVM_KMS_REGION" => "r",
        "EVM_ADDRESS" => @anvil_addr
      }

      for drop <- ["EVM_KMS_KEY_ID", "EVM_KMS_REGION", "EVM_ADDRESS"] do
        assert {:error, :kms_config_incomplete} =
                 Key.load(mode: :prod, env: Map.delete(base, drop), kms_open: kms_ok(self()))
      end

      assert {:ok, _} = Key.load(mode: :prod, env: base, kms_open: kms_ok(self()))
    end

    test "unknown backend names are rejected" do
      assert {:error, :invalid_signer_backend} =
               Key.load(mode: :prod, env: %{"EVM_SIGNER" => "raw"})
    end
  end

  test "inspect never shows key material" do
    key = Local.new!(@anvil_hex)
    rendered = inspect(key)
    assert rendered =~ @anvil_addr
    refute rendered =~ "ac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80"
    refute rendered =~ "private_key"
  end

  test "error reasons never carry the raw key" do
    {:error, reason} =
      Key.load(mode: :prod, env: %{"EVM_SIGNER" => "local", "EVM_PRIVATE_KEY" => @anvil_hex})

    refute inspect(reason) =~ "ac0974"
  end
end
