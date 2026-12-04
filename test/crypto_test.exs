# Pure EVM crypto/encoding behavior checks. No RPC, no anvil.
#
#   mix test test/crypto_test.exs
defmodule Genswarms.Evm.CryptoTest do
  use ExUnit.Case, async: true

  alias Genswarms.Evm.{Abi, Address, Secp256k1}
  alias Genswarms.Evm.Keccak

  @curve_order 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141
  @anvil_key Base.decode16!(
               "ac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80",
               case: :lower
             )

  describe "Keccak.hash_256/1" do
    test "matches independent Keccak-256 known-answer vectors" do
      vectors = [
        {"", "c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470"},
        {"abc", "4e03657aea45a94fc7d47ba826c8d667c0d1e6e33a64a036ec44f58fa12d6c45"},
        {"The quick brown fox jumps over the lazy dog",
         "4d741b6f1eb29cb2a9b9911c82f56fa8d73b04959d3d9d222895df6c0b28aa15"},
        {"Transfer(address,address,uint256)",
         "ddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef"}
      ]

      for {input, expected_hex} <- vectors do
        assert Base.encode16(Keccak.hash_256(input), case: :lower) == expected_hex
      end
    end

    # kills M01 — independent PyCryptodome Keccak-256 KATs at the 136-byte rate boundary.
    test "matches independent Keccak-256 KATs on both sides of the rate boundary" do
      vectors = [
        {135, "34367dc248bbd832f4e3e69dfaac2f92638bd0bbd18f2912ba4ef454919cf446"},
        {136, "a6c4d403279fe3e0af03729caada8374b5ca54d8065329a3ebcaeb4b60aa386e"},
        {137, "d869f639c7046b4929fc92a4d988a8b22c55fbadb802c0c66ebcd484f1915f39"}
      ]

      for {length, expected_hex} <- vectors do
        assert Base.encode16(Keccak.hash_256(:binary.copy("a", length)), case: :lower) ==
                 expected_hex
      end
    end
  end

  describe "Evm.Abi" do
    test "encodes ERC20 transfer calldata to the byte-exact selector and words" do
      calldata =
        Abi.encode_call("transfer", [:address, {:uint, 256}], [
          Address.to_bytes("0x3535353535353535353535353535353535353535"),
          1
        ])

      expected =
        Base.decode16!(
          "a9059cbb" <>
            "0000000000000000000000003535353535353535353535353535353535353535" <>
            "0000000000000000000000000000000000000000000000000000000000000001",
          case: :lower
        )

      assert calldata == expected
    end

    test "round-trips static and dynamic constructor return words" do
      types = [:address, {:uint, 256}, :string, :bytes]

      args = [
        Address.to_bytes("0x1111111111111111111111111111111111111111"),
        123_456_789,
        "some terms",
        <<0xDE, 0xAD, 0xBE, 0xEF>>
      ]

      encoded = Abi.encode_constructor(types, args)

      assert Abi.decode_result(types, encoded) == args
    end
  end

  describe "Evm.Address" do
    # kills M03 — a one-byte offset in the pubkey-hash truncation yields a
    # plausible-looking but wrong address; only a known-answer vector sees it.
    test "derives the well-known anvil account-0 address from its private key" do
      assert Address.from_private_key(@anvil_key) ==
               "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266"
    end

    test "checksums EIP-55 specification vectors byte-for-byte" do
      vectors = [
        "0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed",
        "0xfB6916095ca1df60bB79Ce92cE3Ea74c37c5d359",
        "0xdbF03B407c01E7cD3CBea99509d93f8DDDC8C6FB",
        "0xD1220A0cf47c7B9Be7A2E6BA89F429762e7b9aDb"
      ]

      for address <- vectors do
        assert Address.checksum(String.downcase(address)) == address
      end
    end

    test "validates EIP-55 checksums and accepts unchecksummed canonical forms" do
      checksummed = "0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed"
      lower = String.downcase(checksummed)
      upper = String.upcase(checksummed)
      invalid_mixed = "0x5AAeb6053F3E94C9b9A09f33669435E7Ef1BeAed"

      assert Address.checksum_valid?(checksummed)
      assert Address.checksum_valid?(lower)
      assert Address.checksum_valid?(upper)
      refute Address.checksum_valid?(invalid_mixed)
      refute Address.checksum_valid?("0xnot-an-address")
    end

    test "to_bytes rejects invalid mixed-case checksums without changing valid conversions" do
      checksummed = "0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed"
      lower = String.downcase(checksummed)
      upper = String.upcase(checksummed)
      invalid_mixed = "0x5AAeb6053F3E94C9b9A09f33669435E7Ef1BeAed"
      raw = Base.decode16!("5aaeb6053f3e94c9b9a09f33669435e7ef1beaed", case: :lower)

      assert Address.to_bytes(checksummed) == raw
      assert Address.to_bytes(lower) == raw
      assert Address.to_bytes(upper) == raw
      assert Address.to_bytes(raw) == raw

      assert_raise ArgumentError, "invalid EIP-55 checksum", fn ->
        Address.to_bytes(invalid_mixed)
      end
    end

    test "round-trips EIP-55 checksum through raw address bytes" do
      checksummed = "0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed"

      assert checksummed |> Address.to_bytes() |> Address.checksum() == checksummed
    end

    # normalize/1 is the storage gate for any address that will receive funds: ABI
    # encoding would left-pad a
    # TRUNCATED even-length hex string into a valid-looking address nobody owns.
    test "normalize accepts exactly the storable payout-address forms and returns EIP-55" do
      checksummed = "0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed"
      lower = String.downcase(checksummed)
      upper = "0x" <> (checksummed |> String.replace_prefix("0x", "") |> String.upcase())

      assert Address.normalize(lower) == {:ok, checksummed}
      assert Address.normalize(upper) == {:ok, checksummed}
      assert Address.normalize(checksummed) == {:ok, checksummed}
    end

    test "normalize rejects every non-storable payout-address form" do
      # wrong EIP-55 checksum in a mixed-case address
      assert Address.normalize("0x5AAeb6053F3E94C9b9A09f33669435E7Ef1BeAed") == :error
      # TRUNCATED even-length lowercase hex — the killer class
      assert Address.normalize("0x" <> String.duplicate("ab", 19)) == :error
      # zero address
      assert Address.normalize("0x" <> String.duplicate("0", 40)) == :error
      # missing 0x prefix (raw 40-hex), and the strict-lowercase-prefix pin
      assert Address.normalize(String.duplicate("ab", 20)) == :error
      assert Address.normalize("0X" <> String.duplicate("AB", 20)) == :error
      # over-length / garbage / non-UTF-8 bytes / non-binary
      assert Address.normalize("0x" <> String.duplicate("ab", 21)) == :error
      assert Address.normalize("0xzz" <> String.duplicate("ab", 19)) == :error
      assert Address.normalize("not an address") == :error
      assert Address.normalize("0x" <> :binary.copy(<<0xDE>>, 40)) == :error
      assert Address.normalize(nil) == :error
      assert Address.normalize(42) == :error
      # raw 20 bytes are a to_bytes/1 input, not a storable string form
      assert Address.normalize(<<1::160>>) == :error
    end

    # kills M04 — Ethereum CREATE KATs (EIP-1014's deployer at nonce 0, plus geth/cast vectors).
    test "derives the exact Ethereum CREATE address for nonce zero, one, and a larger nonce" do
      sender = "0x6ac7ea33f8831ea9dcc53393aaa88b25a785dbf0"

      assert Address.create_address(sender, 0) == "0xcd234A471b72ba2F1Ccf0A70FCABA648a5eeCD8d"
      assert Address.create_address(sender, 1) == "0x343c43A37D37dfF08AE8C4A11544c718AbB4fCF8"
      assert Address.create_address(sender, 42) == "0x984A261825eC20382617E4708B1f05a3bCFCfa24"
    end
  end

  describe "Evm.Secp256k1" do
    test "rejects wrong-length private keys before signing" do
      digest = Keccak.hash_256("wrong-length-key")

      assert_raise FunctionClauseError, fn ->
        Secp256k1.sign(digest, binary_part(@anvil_key, 0, 31))
      end
    end

    test "rejects private scalars outside the secp256k1 range before signing" do
      digest = Keccak.hash_256("invalid-private-scalar")
      invalid_keys = [<<0::256>>, <<@curve_order::256>>, :binary.copy(<<0xFF>>, 32)]

      for private_key <- invalid_keys do
        assert_raise ArgumentError, "private key scalar out of range [1, n)", fn ->
          Secp256k1.sign(digest, private_key)
        end
      end
    end

    test "rejects invalid private scalars before public key derivation" do
      invalid_keys = [<<0::256>>, <<@curve_order::256>>, :binary.copy(<<0xFF>>, 32)]

      for private_key <- invalid_keys do
        assert_raise ArgumentError, "private key scalar out of range [1, n)", fn ->
          Secp256k1.public_key(private_key)
        end
      end
    end

    test "signing matches the pre-guard RFC-6979 characterization and recovers the signer" do
      digest = Keccak.hash_256("genswarms deterministic signature")
      other_digest = Keccak.hash_256("genswarms deterministic signature changed")

      expected_r =
        Base.decode16!(
          "7fd2b73cacb2c88a3cf147a66cc780cc72c88ff9415516f985835e9a794cdc40",
          case: :lower
        )

      expected_s =
        Base.decode16!(
          "58dced4cc2b6430ed5dc12adde67251e2ec944ec3d679ff4e456ad9be3394445",
          case: :lower
        )

      {r, s, recid} = sig = Secp256k1.sign(digest, @anvil_key)

      # cross-checked against viem `sign` (noble-secp256k1, RFC 6979)
      assert sig == {expected_r, expected_s, 1}
      assert Secp256k1.sign(digest, @anvil_key) == sig
      refute Secp256k1.sign(other_digest, @anvil_key) == sig
      assert Secp256k1.recover(digest, r, s, recid) == Secp256k1.public_key(@anvil_key)
    end

    test "signing emits canonical low-s signatures" do
      {_r, s, _recid} = Secp256k1.sign(Keccak.hash_256("low-s canonical"), @anvil_key)

      assert :binary.decode_unsigned(s) <= div(@curve_order, 2)
    end

    # kills M08 — independent eth_keys RFC-6979 KAT for bits2octets' z == n
    # boundary. The mutant (z > @n vs z >= @n) leaves z unreduced, changing
    # the RFC-6979 HMAC input and therefore k, r, and s.
    test "reduces a digest exactly equal to the curve order before RFC-6979 signing" do
      digest = <<@curve_order::256>>

      expected_r =
        Base.decode16!(
          "b8823364c90ea0d2700d5ad0fe39d16778bc07ce7df4779ff35e4b2660d043cb",
          case: :lower
        )

      expected_s =
        Base.decode16!(
          "74a002439225d1d518f9f1cf3db005f5e143196543fd5146a34bf63f0b810ade",
          case: :lower
        )

      assert Secp256k1.sign(digest, @anvil_key) == {expected_r, expected_s, 0}

      # neighbors of the boundary sign AND recover round-trip fine
      for d <- [@curve_order - 1, @curve_order + 1] do
        {r, s, recid} = Secp256k1.sign(<<d::256>>, @anvil_key)
        assert Secp256k1.recover(<<d::256>>, r, s, recid) == Secp256k1.public_key(@anvil_key)
      end
    end

    # z == n reduces to 0; recover/4 must still treat :inf as identity.
    test "recovers a digest equal to the curve order at the identity boundary" do
      digest = <<@curve_order::256>>
      {r, s, recid} = Secp256k1.sign(digest, @anvil_key)

      assert Secp256k1.recover(digest, r, s, recid) == Secp256k1.public_key(@anvil_key)
    end

    # Crafted so s*R == z*G; no public key exists for this signature.
    test "rejects a signature that recovers the point at infinity" do
      digest = Keccak.hash_256("hostile-inf")
      z = rem(:binary.decode_unsigned(digest), @curve_order)
      k = 12_345
      <<4, r::256, _::256>> = Secp256k1.public_key(<<k::256>>)
      kinv = :binary.decode_unsigned(:crypto.mod_pow(k, @curve_order - 2, @curve_order))
      s = rem(z * kinv, @curve_order)

      assert_raise ArgumentError, ~r/point at infinity/, fn ->
        Secp256k1.recover(digest, <<r::256>>, <<s::256>>, 1)
      end
    end
  end
end
