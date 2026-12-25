# typed: strict
# frozen_string_literal: true

require 'base64'
require 'rbnacl'
require_relative 'addresses/address'
require_relative 'keys/signatures'
require_relative 'transactions/transaction'
require_relative 'transaction_messages/transaction_message'
require_relative 'errors'

module Solana::Ruby::Kit
  # Server-side Ruby port of the @solana/wallet-standard signTransaction interface.
  #
  # When a browser wallet (Phantom, Backpack, Solflare, …) calls
  #   wallet.features['solana:signTransaction'].signTransaction(transaction)
  # the signed transaction is returned as serialised wire bytes.  Rails receives
  # those bytes (typically base64-encoded in a JSON request body) and uses this
  # module to:
  #
  #   1. Decode the wire bytes back into a +Transactions::Transaction+ struct.
  #   2. Verify every present Ed25519 signature against the message bytes.
  #   3. Confirm that a specific wallet address (or all required addresses) signed.
  #   4. Optionally broadcast the verified transaction via +Rpc+.
  #
  # Solana addresses ARE Ed25519 public keys (32-byte base58), so signature
  # verification requires no external key lookup — the verify key is derived
  # directly from the signer's address string.
  #
  # Typical Rails controller usage:
  #
  #   wire_bytes = Base64.strict_decode64(params[:signed_transaction])
  #   tx = Solana::Ruby::Kit::WalletStandard.verify_signed_transaction!(wire_bytes)
  #   Solana::Ruby::Kit::Transactions.assert_fully_signed_transaction!(tx)
  #   # tx is now safe to inspect or forward to the RPC node
  #
  # Mirrors @solana/wallet-standard (anza-xyz/kit) and @wallet-standard/features.
  module WalletStandard
    extend T::Sig

    # ── Wallet Standard feature identifiers ──────────────────────────────────
    # String constants that identify which signing capabilities a browser wallet
    # supports.  Client-side JavaScript reads wallet.features to detect these;
    # the constants are documented here so Rails code can reference them by name
    # when building feature-negotiation metadata for the frontend.

    # The wallet can sign transactions without broadcasting them.
    SIGN_TRANSACTION          = T.let('solana:signTransaction',        String)
    # The wallet can sign and broadcast in a single round-trip.
    SIGN_AND_SEND_TRANSACTION = T.let('solana:signAndSendTransaction', String)
    # The wallet can sign arbitrary off-chain messages.
    SIGN_MESSAGE              = T.let('solana:signMessage',            String)
    # Base Wallet Standard lifecycle features.
    CONNECT                   = T.let('standard:connect',              String)
    DISCONNECT                = T.let('standard:disconnect',           String)
    EVENTS                    = T.let('standard:events',               String)

    # Where a version 1 message's account addresses start: version (1), header (3),
    # config mask (4), lifetime token (32), instruction count (1), account count (1).
    V1_STATIC_ACCOUNTS_OFFSET = T.let(42, Integer)

    extend self

    # ── Wire-format decoder ───────────────────────────────────────────────────

    # Decodes a Solana wire-encoded transaction into a +Transactions::Transaction+.
    #
    # Accepts the binary output of a wallet's +signTransaction+ call.  Binary
    # (ASCII_8BIT) strings are used as-is; any other encoding is treated as
    # standard base64 and decoded automatically.
    #
    # Solana wire format (legacy; v0 versioned transactions add a one-byte
    # version prefix to the message section):
    #
    #   [compact-u16]       num_signatures
    #   [64 bytes × n]      signature slots (all-zero slot means unfilled)
    #   [message bytes …]
    #
    # A version 1 transaction is the message bytes followed by the signature
    # slots; the message header says how many there are.
    #
    # The returned Transaction carries:
    #   +message_bytes+  — raw bytes that were (or will be) signed
    #   +signatures+     — ordered Hash of signer_address → raw_sig_bytes or nil
    #
    # Raises +SolanaError::WALLET_STANDARD__INVALID_WIRE_FORMAT+ for malformed input, and
    # +SolanaError::TRANSACTION__VERSION_NUMBER_NOT_SUPPORTED+ for version 2 and above.
    #
    # Mirrors +getTransactionDecoder()+ from @solana/transactions.
    sig { params(wire_bytes: String).returns(Transactions::Transaction) }
    def decode_wire_transaction(wire_bytes)
      bytes = coerce_to_binary(wire_bytes)

      # A signature count is at most 19, so a first byte with the high bit set is
      # the version byte of a transaction that puts its message first.
      first_byte = bytes.getbyte(0).to_i
      if (first_byte & 0x80).zero?
        message_bytes, raw_sigs = split_signatures_first(bytes)
        signer_addrs = legacy_or_v0_signer_addresses(message_bytes)
      else
        assert_message_first_version(first_byte & 0x7f)
        message_bytes, raw_sigs = split_message_first(bytes)
        signer_addrs = v1_signer_addresses(message_bytes)
      end

      # Every signer has a slot (all-zero when unsigned), so the counts must agree.
      if signer_addrs.length != raw_sigs.length
        Kernel.raise SolanaError.new(
          SolanaError::WALLET_STANDARD__INVALID_WIRE_FORMAT,
          reason: "message requires #{signer_addrs.length} signatures but #{raw_sigs.length} were provided"
        )
      end
      signatures = T.let({}, T::Hash[String, T.nilable(String)])
      signer_addrs.each_with_index do |addr, i|
        # A duplicate signer would overwrite its earlier occurrence's signature.
        if signatures.key?(addr)
          Kernel.raise SolanaError.new(
            SolanaError::WALLET_STANDARD__INVALID_WIRE_FORMAT,
            reason: "duplicate signer address #{addr}"
          )
        end
        signatures[addr] = raw_sigs[i]
      end

      Transactions::Transaction.new(message_bytes: message_bytes, signatures: signatures)
    end

    # ── Signature verification ────────────────────────────────────────────────

    # Verifies every filled (non-nil) signature in +transaction.signatures+.
    #
    # For each signed slot the signer's Ed25519 public key is reconstructed
    # directly from their address (Solana addresses are base58-encoded 32-byte
    # Ed25519 public keys), so no external key lookup is required.
    #
    # Raises +SolanaError::WALLET_STANDARD__SIGNATURE_VERIFICATION_FAILED+ if
    # any signature does not verify.  Nil (unfilled) slots are skipped silently;
    # use +Transactions.assert_fully_signed_transaction!+ to enforce that all
    # required signers have signed.
    sig { params(transaction: Transactions::AnyTransaction).void }
    def verify_transaction_signatures!(transaction)
      transaction.signatures.each do |addr_str, sig_raw|
        next if sig_raw.nil?

        verify_key = RbNaCl::VerifyKey.new(Addresses.decode_address(Addresses::Address.new(addr_str)))
        sig_bytes  = Keys::SignatureBytes.new(sig_raw)

        unless Keys.verify_signature(verify_key, sig_bytes, transaction.message_bytes)
          Kernel.raise SolanaError.new(
            SolanaError::WALLET_STANDARD__SIGNATURE_VERIFICATION_FAILED,
            address: addr_str
          )
        end
      end
    end

    # Convenience method for Rails controllers: decode wire bytes received from a
    # browser wallet and verify all present signatures in one call.
    #
    # Returns the decoded +Transaction+ on success.
    # Raises +SolanaError+ for malformed wire bytes or any invalid signature.
    # Does NOT require the transaction to be fully signed; follow up with
    # +Transactions.assert_fully_signed_transaction!+ when broadcasting.
    #
    # Accepts binary or base64-encoded input (see +decode_wire_transaction+).
    sig { params(wire_bytes: String).returns(Transactions::Transaction) }
    def verify_signed_transaction!(wire_bytes)
      tx = decode_wire_transaction(wire_bytes)
      verify_transaction_signatures!(tx)
      tx
    end

    # Returns +true+ if +address+ has provided a cryptographically valid
    # signature for +transaction+; +false+ if the slot is absent, nil, or the
    # signature does not verify against +transaction.message_bytes+.
    sig { params(transaction: Transactions::AnyTransaction, address: Addresses::Address).returns(T::Boolean) }
    def signed_by?(transaction, address)
      sig_raw = transaction.signatures[address.value]
      return false if sig_raw.nil?

      verify_key = RbNaCl::VerifyKey.new(Addresses.decode_address(address))
      sig_bytes  = Keys::SignatureBytes.new(sig_raw)
      Keys.verify_signature(verify_key, sig_bytes, transaction.message_bytes)
    end

    # ── Private helpers ───────────────────────────────────────────────────────

    # Forces +input+ to a binary (ASCII_8BIT) String.
    # ASCII_8BIT input is returned as-is; anything else is treated as base64.
    sig { params(input: String).returns(String) }
    def coerce_to_binary(input)
      return input.b if input.encoding == ::Encoding::ASCII_8BIT

      stripped = input.strip
      begin
        Base64.strict_decode64(stripped).b
      rescue ArgumentError
        Base64.decode64(stripped).b
      end
    end
    private_class_method :coerce_to_binary

    sig { params(reason: String).returns(T.noreturn) }
    def raise_invalid_wire_format(reason)
      Kernel.raise SolanaError.new(SolanaError::WALLET_STANDARD__INVALID_WIRE_FORMAT, reason: reason)
    end
    private_class_method :raise_invalid_wire_format

    sig { params(version: Integer).void }
    def assert_message_first_version(version)
      return if version == TransactionMessages::V1_VERSION

      raise_invalid_wire_format('version 0 transactions must start with their signatures') if version.zero?
      Kernel.raise SolanaError.new(
        SolanaError::TRANSACTION__VERSION_NUMBER_NOT_SUPPORTED,
        { unsupported_version: version }
      )
    end
    private_class_method :assert_message_first_version

    # Splits a legacy or v0 transaction into its message and signature slots.
    sig { params(bytes: String).returns([String, T::Array[T.nilable(String)]]) }
    def split_signatures_first(bytes)
      sig_count, offset = decode_compact_u16(bytes, 0)
      raise_invalid_wire_format("signature count #{sig_count} exceeds the maximum of 19") if sig_count > 19

      raw_sigs = read_signature_slots(bytes, offset, sig_count)
      message  = bytes[(offset + (sig_count * 64))..]
      raise_invalid_wire_format('message section is missing') if message.nil? || message.empty?

      [message.b, raw_sigs]
    end
    private_class_method :split_signatures_first

    # Splits a version 1 transaction into its message and signature slots. The
    # message is everything before the slots, so its length needs no parsing.
    sig { params(bytes: String).returns([String, T::Array[T.nilable(String)]]) }
    def split_message_first(bytes)
      sig_count      = bytes.getbyte(1).to_i
      message_length = bytes.bytesize - (sig_count * 64)
      if message_length < V1_STATIC_ACCOUNTS_OFFSET
        raise_invalid_wire_format("too short for a version 1 message with #{sig_count} signatures")
      end

      [T.must(bytes[0, message_length]).b, read_signature_slots(bytes, message_length, sig_count)]
    end
    private_class_method :split_message_first

    # Reads +count+ 64-byte slots; all-zero means the slot is unfilled.
    sig { params(bytes: String, offset: Integer, count: Integer).returns(T::Array[T.nilable(String)]) }
    def read_signature_slots(bytes, offset, count)
      zero64 = ("\x00" * 64).b
      Array.new(count) do |i|
        slot = bytes[offset + (i * 64), 64]
        raise_invalid_wire_format('truncated signature slot') if slot.nil? || slot.bytesize != 64

        slot.b == zero64 ? nil : slot.b
      end
    end
    private_class_method :read_signature_slots

    # Legacy messages start with the header, whose first byte is the number of
    # required signatures; v0 messages put a version byte before it.
    sig { params(message_bytes: String).returns(T::Array[String]) }
    def legacy_or_v0_signer_addresses(message_bytes)
      first_byte = message_bytes.getbyte(0).to_i
      header_pos = 0
      if (first_byte & 0x80) != 0
        version = first_byte & 0x7f
        raise_invalid_wire_format("version #{version} transactions must start with their message") unless version.zero?
        header_pos = 1
      end

      num_required = message_bytes.getbyte(header_pos).to_i
      num_accounts, accounts_pos = decode_compact_u16(message_bytes, header_pos + 3)
      read_signer_addresses(message_bytes, accounts_pos, num_accounts, num_required)
    end
    private_class_method :legacy_or_v0_signer_addresses

    sig { params(message_bytes: String).returns(T::Array[String]) }
    def v1_signer_addresses(message_bytes)
      num_required = message_bytes.getbyte(1).to_i
      num_accounts = message_bytes.getbyte(V1_STATIC_ACCOUNTS_OFFSET - 1).to_i
      read_signer_addresses(message_bytes, V1_STATIC_ACCOUNTS_OFFSET, num_accounts, num_required)
    end
    private_class_method :v1_signer_addresses

    # The signers are the first +num_required+ accounts in the account table, and
    # line up with the signature slots.
    sig do
      params(message_bytes: String, offset: Integer, num_accounts: Integer, num_required: Integer)
        .returns(T::Array[String])
    end
    def read_signer_addresses(message_bytes, offset, num_accounts, num_required)
      if offset + (num_accounts * 32) > message_bytes.bytesize
        raise_invalid_wire_format('account table truncated')
      end
      # Without this check we would silently return fewer signers than required.
      if num_required > num_accounts
        raise_invalid_wire_format(
          "header requires #{num_required} signatures but the message has only #{num_accounts} addresses"
        )
      end

      Array.new(num_required) do |i|
        Addresses.encode_address(T.must(message_bytes[offset + (i * 32), 32]).b)
      end
    end
    private_class_method :read_signer_addresses

    # Reads a Solana compact-u16 from +bytes+ starting at +offset+.
    # Returns +[decoded_integer, next_offset]+.
    sig { params(bytes: String, offset: Integer).returns([Integer, Integer]) }
    def decode_compact_u16(bytes, offset)
      value = 0
      (0...3).each do |i|
        byte = bytes.getbyte(offset)
        if byte.nil?
          Kernel.raise SolanaError.new(
            SolanaError::WALLET_STANDARD__INVALID_WIRE_FORMAT,
            reason: 'compact-u16 read past end of buffer'
          )
        end
        offset += 1
        value  |= (byte & 0x7f) << (i * 7)
        next unless (byte & 0x80).zero?

        Codecs::Numbers.assert_short_u16_is_minimal(i, byte, value)
        Codecs::Numbers.assert_short_u16_in_range(value)
        return [value, offset]
      end
      Codecs::Numbers.raise_short_u16_too_long
    end
    private_class_method :decode_compact_u16
  end
end
