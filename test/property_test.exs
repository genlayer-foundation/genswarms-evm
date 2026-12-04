# Property-based laws over the pure EVM toolkit — no RPC, no anvil.
#
#   mix test test/property_test.exs
#
# Complements the example-based KAT/vector tests in crypto_test.exs:
# those pin known answers; these pin ALGEBRAIC LAWS (round-trips, invariants,
# determinism, rejection) over generated inputs. Expensive secp256k1 properties
# carry explicit low max_runs so the whole file stays CI-affordable on 2 cores.
defmodule Genswarms.Evm.PropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  import Bitwise

  alias Genswarms.Evm.{Abi, Address, Secp256k1}
  alias Genswarms.Evm.Transaction, as: Tx
  alias Genswarms.Evm.Keccak

  @n 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141
  @two_256 0x10000000000000000000000000000000000000000000000000000000000000000

  # ── generators ────────────────────────────────────────────────────────────────

  # In-range private scalars, boundary- and leading-zero-heavy: 1 and n-1 are the
  # curve-order edges; small scalars force <<0,0,…,k>> keys (leading zero bytes).
  defp in_range_scalar do
    StreamData.frequency([
      {1, StreamData.constant(1)},
      {1, StreamData.constant(@n - 1)},
      {2, StreamData.integer(1..0xFFFF)},
      {6,
       StreamData.map(StreamData.binary(length: 32), fn b ->
         b |> :binary.decode_unsigned() |> Integer.mod(@n - 1) |> Kernel.+(1)
       end)}
    ])
  end

  # Scalars outside [1, n): 0, n itself, and uniform draws from [n, 2^256).
  defp out_of_range_scalar do
    StreamData.frequency([
      {1, StreamData.constant(0)},
      {1, StreamData.constant(@n)},
      {3,
       StreamData.map(StreamData.binary(length: 32), fn b ->
         @n + Integer.mod(:binary.decode_unsigned(b), @two_256 - @n)
       end)}
    ])
  end

  # Nested RLP trees of raw binaries (RLP is untyped: decode always yields
  # binaries/lists, so binary leaves are the exact round-trippable domain).
  defp rlp_tree do
    StreamData.tree(
      StreamData.binary(max_length: 70),
      &StreamData.list_of(&1, max_length: 4)
    )
  end

  # A validly checksummed address with one alphabetic hex char case-flipped,
  # constrained so the flipped form is still mixed-case (an all-one-case result
  # is accepted by design as an unchecksummed address — and digits carry no
  # case, so only letters can flip).
  defp case_flipped_checksummed_address do
    gen all(
          bytes <- StreamData.binary(length: 20),
          hex = String.replace_prefix(Address.checksum(bytes), "0x", ""),
          positions = letter_positions(hex),
          positions != [],
          idx <- StreamData.member_of(positions),
          flipped = flip_case_at(hex, idx),
          mixed_case?(flipped)
        ) do
      "0x" <> flipped
    end
  end

  defp letter_positions(hex) do
    for {c, i} <- Enum.with_index(String.to_charlist(hex)),
        c in ?a..?f or c in ?A..?F,
        do: i
  end

  defp flip_case_at(hex, idx) do
    chars = String.to_charlist(hex)
    c = Enum.at(chars, idx)
    flipped = if c in ?a..?f, do: c - 32, else: c + 32
    chars |> List.replace_at(idx, flipped) |> List.to_string()
  end

  defp mixed_case?(hex), do: String.downcase(hex) != hex and String.upcase(hex) != hex

  # RLP integer fields decode as minimal big-endian binaries (0 → "").
  defp rlp_int(<<>>), do: 0
  defp rlp_int(bin), do: :binary.decode_unsigned(bin)

  # ── RLP (ExRLP — the money-path dependency Tx.sign_legacy trusts) ─────────────

  describe "RLP laws" do
    property "law: decode(encode(tree)) == tree for nested binary trees" do
      check all(tree <- rlp_tree(), max_runs: 150) do
        assert tree |> ExRLP.encode() |> ExRLP.decode() == tree
      end
    end

    property "law: a short binary encodes as itself (single byte < 0x80) or 0x80+len prefix" do
      check all(bin <- StreamData.binary(max_length: 55), max_runs: 200) do
        expected =
          case bin do
            <<b>> when b < 0x80 -> bin
            _ -> <<0x80 + byte_size(bin)>> <> bin
          end

        assert ExRLP.encode(bin) == expected
      end
    end
  end

  # ── EIP-55 addresses ──────────────────────────────────────────────────────────

  describe "EIP-55 laws" do
    property "law: checksum/1 output always validates and to_bytes/1 round-trips the raw bytes" do
      check all(bytes <- StreamData.binary(length: 20), max_runs: 100) do
        checksummed = Address.checksum(bytes)

        assert String.starts_with?(checksummed, "0x")
        assert byte_size(checksummed) == 42
        assert Address.checksum_valid?(checksummed)
        assert Address.to_bytes(checksummed) == bytes
      end
    end

    property "law: all-lowercase and all-uppercase forms of a checksummed address are accepted" do
      check all(bytes <- StreamData.binary(length: 20), max_runs: 100) do
        checksummed = Address.checksum(bytes)
        lower = String.downcase(checksummed)
        upper = "0x" <> (checksummed |> String.replace_prefix("0x", "") |> String.upcase())

        assert Address.checksum_valid?(lower)
        assert Address.checksum_valid?(upper)
        assert Address.to_bytes(lower) == bytes
        assert Address.to_bytes(upper) == bytes
        assert Address.eq?(lower, upper)
      end
    end

    property "law: flipping one letter's case in a checksummed address invalidates it and to_bytes raises" do
      check all(addr <- case_flipped_checksummed_address(), max_runs: 100) do
        refute Address.checksum_valid?(addr)

        assert_raise ArgumentError, "invalid EIP-55 checksum", fn ->
          Address.to_bytes(addr)
        end
      end
    end
  end

  # ── secp256k1 (bounded runs: recover is pure-Elixir point math) ───────────────

  describe "secp256k1 laws" do
    property "law: recover(digest, sign(digest, priv)) yields priv's public key" do
      check all(
              d <- in_range_scalar(),
              digest <- StreamData.binary(length: 32),
              max_runs: 20
            ) do
        priv = <<d::256>>
        {r, s, recid} = Secp256k1.sign(digest, priv)

        assert Secp256k1.recover(digest, r, s, recid) == Secp256k1.public_key(priv)
      end
    end

    property "law: RFC-6979 signing is deterministic — same (key, digest) → identical signature" do
      check all(
              d <- in_range_scalar(),
              digest <- StreamData.binary(length: 32),
              max_runs: 25
            ) do
        priv = <<d::256>>

        assert Secp256k1.sign(digest, priv) == Secp256k1.sign(digest, priv)
      end
    end

    property "law: signatures are always canonical low-s (0 < s <= n/2) with 32-byte r and s" do
      check all(
              d <- in_range_scalar(),
              digest <- StreamData.binary(length: 32),
              max_runs: 25
            ) do
        {r, s, recid} = Secp256k1.sign(digest, <<d::256>>)

        assert byte_size(r) == 32
        assert byte_size(s) == 32
        assert recid in 0..3
        s_int = :binary.decode_unsigned(s)
        assert s_int > 0
        assert s_int <= div(@n, 2)
      end
    end

    property "law: scalars outside [1, n) are rejected by both sign and public_key" do
      check all(
              d <- out_of_range_scalar(),
              digest <- StreamData.binary(length: 32),
              max_runs: 50
            ) do
        priv = <<d::256>>

        assert_raise ArgumentError, "private key scalar out of range [1, n)", fn ->
          Secp256k1.sign(digest, priv)
        end

        assert_raise ArgumentError, "private key scalar out of range [1, n)", fn ->
          Secp256k1.public_key(priv)
        end
      end
    end
  end

  # ── ABI (ex_abi wrapper — calldata for the money path) ────────────────────────

  describe "ABI laws" do
    property "law: decode_result inverts encode_constructor over address/uint256/string/bytes" do
      types = [:address, {:uint, 256}, :string, :bytes]

      check all(
              addr <- StreamData.binary(length: 20),
              amount <- StreamData.integer(0..(@two_256 - 1)),
              text <- StreamData.string(:printable, max_length: 80),
              blob <- StreamData.binary(max_length: 80),
              max_runs: 100
            ) do
        args = [addr, amount, text, blob]

        assert types |> Abi.encode_constructor(args) |> then(&Abi.decode_result(types, &1)) ==
                 args
      end
    end

    property "law: encodings are 32-byte word aligned; a call is a selector-width prefix + words" do
      types = [:address, {:uint, 256}, :bytes]

      check all(
              addr <- StreamData.binary(length: 20),
              amount <- StreamData.integer(0..(@two_256 - 1)),
              blob <- StreamData.binary(max_length: 100),
              max_runs: 100
            ) do
        args = [addr, amount, blob]

        assert rem(byte_size(Abi.encode_constructor(types, args)), 32) == 0
        assert rem(byte_size(Abi.encode_call("transfer", types, args)), 32) == 4
      end
    end

    property "law: an address argument encodes as 12 zero bytes + the 20 address bytes" do
      check all(addr <- StreamData.binary(length: 20), max_runs: 100) do
        assert Abi.encode_constructor([:address], [addr]) == <<0::96, addr::binary>>
      end
    end

    property "law: uint values outside [0, 2^bits) are rejected by the encoder" do
      check all(
              bits <- StreamData.member_of([8, 16, 32, 64, 128, 256]),
              excess <- StreamData.integer(0..0xFFFF),
              max_runs: 50
            ) do
        over = (1 <<< bits) + excess

        # exception TYPES probed against ex_abi 0.8.3 — an upgrade changing the
        # raise class trips here; the pinned LAW is rejection-on-overflow itself
        assert_raise RuntimeError, fn ->
          Abi.encode_constructor([{:uint, bits}], [over])
        end

        assert_raise ArgumentError, fn ->
          Abi.encode_constructor([{:uint, bits}], [-1 - excess])
        end
      end
    end
  end

  # ── CREATE address derivation ────────────────────────────────────────────────

  describe "CREATE address laws" do
    property "law: create_address is deterministic, EIP-55 checksummed, and nonce-sensitive" do
      check all(
              sender <- StreamData.binary(length: 20),
              nonce <- StreamData.integer(0..1_000_000),
              max_runs: 50
            ) do
        created = Address.create_address(sender, nonce)

        assert created == Address.create_address(sender, nonce)
        assert Address.checksum_valid?(created)
        assert byte_size(Address.to_bytes(created)) == 20
        refute Address.eq?(created, Address.create_address(sender, nonce + 1))
      end
    end
  end

  # ── EIP-155 legacy tx signing (the money path; bounded: sign + recover) ───────

  describe "EIP-155 tx laws" do
    property "law: signed RLP carries the exact unsigned fields, EIP-155 v, and recovers the signer" do
      check all(
              d <- in_range_scalar(),
              nonce <- StreamData.integer(0..1_000_000),
              gas_price <- StreamData.integer(0..1_000_000_000_000),
              gas <- StreamData.integer(21_000..30_000_000),
              value <- StreamData.integer(0..(@two_256 - 1)),
              data <- StreamData.binary(max_length: 68),
              to <-
                StreamData.one_of([StreamData.constant(:create), StreamData.binary(length: 20)]),
              chain_id <- StreamData.member_of([1, 8453, 84_532, 31_337]),
              max_runs: 15
            ) do
        priv = <<d::256>>

        params = %{
          nonce: nonce,
          gas_price: gas_price,
          gas: gas,
          to: to,
          value: value,
          data: data,
          chain_id: chain_id
        }

        {raw_hex, tx_hash_hex} = Tx.sign_legacy(params, priv)

        "0x" <> hex = raw_hex
        signed = Base.decode16!(hex, case: :lower)
        assert [n_b, gp_b, g_b, to_b, v_b, data_b, v_sig, r_b, s_b] = ExRLP.decode(signed)

        # The signed payload embeds the unsigned fields verbatim (minimal
        # big-endian integers; :create is the empty `to`).
        assert rlp_int(n_b) == nonce
        assert rlp_int(gp_b) == gas_price
        assert rlp_int(g_b) == gas
        assert to_b == if(to == :create, do: "", else: to)
        assert rlp_int(v_b) == value
        assert data_b == data

        # EIP-155: v = recid + 35 + 2*chain_id, never the replayable +27 form.
        recid = rlp_int(v_sig) - 35 - 2 * chain_id
        assert recid in 0..1

        # The signature over the EIP-155 preimage recovers the signer's key.
        unsigned =
          ExRLP.encode([nonce, gas_price, gas, to_b, value, data, chain_id, 0, 0])

        digest = Keccak.hash_256(unsigned)
        assert Secp256k1.recover(digest, r_b, s_b, recid) == Secp256k1.public_key(priv)

        # The reported hash is keccak256 of the signed RLP.
        assert tx_hash_hex == "0x" <> Base.encode16(Keccak.hash_256(signed), case: :lower)
      end
    end
  end
end
