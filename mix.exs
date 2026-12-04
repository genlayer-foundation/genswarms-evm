defmodule GenswarmsEvm.MixProject do
  use Mix.Project

  @version "0.1.0"

  def project do
    [
      app: :genswarms_evm,
      version: @version,
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      source_url: "https://github.com/genlayer-foundation/genswarms-evm",
      description:
        "EVM toolkit for genswarms swarms: JSON-RPC with ordered failover, " <>
          "legacy EIP-155 signing, pluggable signer backends (local key / AWS KMS), " <>
          "a nonce-authority signer with a durable action-key tx ledger, and finality policy",
      package: package(),
      deps: deps()
    ]
  end

  def application do
    [extra_applications: [:logger, :crypto, :public_key]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # genswarms is a peer dependency supplied by the host app; this package does not
  # call engine modules, so it does not declare it. curl is a runtime tool dependency.
  # ex_aws / ex_aws_kms / hackney are needed only for the AWS KMS signer backend.
  defp deps do
    [
      {:jason, "~> 1.4"},
      {:ex_abi, "~> 0.8"},
      {:ex_rlp, "~> 0.6"},
      {:ex_aws, "~> 2.6", optional: true},
      {:ex_aws_kms, "~> 2.6", optional: true},
      {:hackney, "~> 1.25", optional: true},
      {:stream_data, "~> 1.1", only: :test}
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => "https://github.com/genlayer-foundation/genswarms-evm"}
    ]
  end
end
