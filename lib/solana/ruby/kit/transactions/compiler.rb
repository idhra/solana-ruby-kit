# typed: strict
# frozen_string_literal: true

require_relative 'transaction'
require_relative '../addresses/address'
require_relative '../transaction_messages/transaction_message'
require_relative '../instructions/roles'
require_relative '../errors'

module Solana::Ruby::Kit
  module Transactions
    # The maximum size of a legacy (and v0) transaction in bytes.
    # Mirrors `LEGACY_TRANSACTION_SIZE_LIMIT` from @solana/transactions.
    LEGACY_TRANSACTION_SIZE_LIMIT = T.let(1232, Integer)

    # The maximum size of a version 1 transaction in bytes.
    # Mirrors `V1_TRANSACTION_SIZE_LIMIT` from @solana/transactions.
    V1_TRANSACTION_SIZE_LIMIT = T.let(4096, Integer)

    # The legacy limit under its original name. Size checks pick the limit by version;
    # see get_transaction_size_limit and get_transaction_message_size_limit.
    TRANSACTION_SIZE_LIMIT = T.let(LEGACY_TRANSACTION_SIZE_LIMIT, Integer)

    # What the version 1 format allows. Mirrors the checks in upstream's v1 `compileTransactionMessage()`.
    V1_MAX_ACCOUNT_ADDRESSES       = T.let(64, Integer)
    V1_MAX_SIGNER_ADDRESSES        = T.let(12, Integer)
    V1_MAX_INSTRUCTIONS            = T.let(64, Integer)
    V1_MAX_ACCOUNTS_IN_INSTRUCTION = T.let(255, Integer)

    # Set on the first byte of a versioned message; the low 7 bits are the version.
    VERSION_FLAG_MASK = T.let(0x80, Integer)

    extend self

    # Returns the maximum wire size in bytes of a transaction, given its version.
    # Mirrors `getTransactionSizeLimit()` from @solana/transactions.
    sig { params(transaction: AnyTransaction).returns(Integer) }
    def get_transaction_size_limit(transaction)
      size_limit_for_version(message_bytes_version(transaction.message_bytes))
    end

    # Returns the maximum wire size in bytes of the transaction a message compiles to.
    # Mirrors `getTransactionMessageSizeLimit()` from @solana/transactions.
    sig { params(message: TransactionMessages::TransactionMessage).returns(Integer) }
    def get_transaction_message_size_limit(message)
      size_limit_for_version(message.version)
    end

    # Returns the wire size in bytes of the transaction a message compiles to,
    # including the signature count and one 64-byte slot per required signer.
    # Mirrors `getTransactionMessageSize()` from @solana/transactions.
    # The message must have a fee payer and a blockhash lifetime set.
    sig { params(message: TransactionMessages::TransactionMessage).returns(Integer) }
    def get_transaction_message_size(message)
      wire_encode_transaction(compile_transaction_message(message)).bytesize
    end

    # ---------------------------------------------------------------------------
    # compile_transaction_message
    # ---------------------------------------------------------------------------
    # Compiles a TransactionMessage into a Transaction ready for signing.
    #
    # Produces the legacy and version 1 formats. A version 0 message is compiled to
    # legacy bytes, since address lookup tables are not supported. Version 2 and
    # above raise TRANSACTION__VERSION_NUMBER_NOT_SUPPORTED. See encode_v1_message
    # for the version 1 layout; the legacy layout is:
    #
    #   [header: 3 bytes]
    #   [compact-u16 account count] [32-byte addresses …]
    #   [recent blockhash: 32 bytes]
    #   [compact-u16 instruction count]
    #   [for each instruction:
    #     [program_id_index: u8]
    #     [compact-u16 account count] [account indices: u8 …]
    #     [compact-u16 data length]  [data bytes]
    #   ]
    #
    # The returned Transaction contains:
    #   - message_bytes  — the serialised message (the bytes that are signed)
    #   - signatures     — an ordered hash of signer_address → nil (unfilled)
    #
    # Use wire_encode_transaction to prepend the signatures section before
    # submitting to the RPC node via sendTransaction.
    sig { params(message: TransactionMessages::TransactionMessage).returns(Transaction) }
    def compile_transaction_message(message)
      version = message.version
      raise_version_not_supported(version) if version.is_a?(Integer) && version >= 2

      Kernel.raise SolanaError.new(:SOLANA_ERROR__TRANSACTION__FEE_PAYER_MISSING) if message.fee_payer.nil?
      fee_payer = T.must(message.fee_payer)

      # ── 1. Collect accounts and merge roles ────────────────────────────────
      # Insertion-ordered hash: address_str → merged AccountRole integer.
      account_roles = T.let({}, T::Hash[String, Integer])

      # Fee payer is always the first writable signer.
      account_roles[fee_payer.value] = Instructions::AccountRole::WRITABLE_SIGNER

      message.instructions.each do |ix|
        # The instruction's program address is a readonly non-signer participant.
        prog = ix.program_address.value
        account_roles[prog] ||= Instructions::AccountRole::READONLY

        (ix.accounts || []).each do |meta|
          addr     = meta.address.value
          existing = account_roles[addr] || Instructions::AccountRole::READONLY
          account_roles[addr] = Instructions::AccountRole.merge(existing, meta.role)
        end
      end

      # ── 2. Partition into the four groups and sort within each ─────────────
      fp = fee_payer.value

      writable_signers    = T.let([], T::Array[String])
      readonly_signers    = T.let([], T::Array[String])
      writable_non_signers = T.let([], T::Array[String])
      readonly_non_signers = T.let([], T::Array[String])

      account_roles.each do |addr, role|
        next if addr == fp  # fee payer is handled separately

        is_signer   = Instructions::AccountRole.signer_role?(role)
        is_writable = Instructions::AccountRole.writable_role?(role)

        if is_signer && is_writable
          writable_signers << addr
        elsif is_signer
          readonly_signers << addr
        elsif is_writable
          writable_non_signers << addr
        else
          readonly_non_signers << addr
        end
      end

      writable_signers.sort!
      readonly_signers.sort!
      writable_non_signers.sort!
      readonly_non_signers.sort!

      # Fee payer first, then writable signers, readonly signers, non-signers.
      ordered = [fp] + writable_signers + readonly_signers +
                writable_non_signers + readonly_non_signers

      # ── 3. Build index lookup ──────────────────────────────────────────────
      account_index = T.let({}, T::Hash[String, Integer])
      ordered.each_with_index { |addr, i| account_index[addr] = i }

      # ── 4. Message header (3 bytes) ────────────────────────────────────────
      num_required_sigs    = 1 + writable_signers.size + readonly_signers.size
      num_readonly_signed  = readonly_signers.size
      num_readonly_unsigned = readonly_non_signers.size

      header = [num_required_sigs, num_readonly_signed, num_readonly_unsigned].pack('CCC').b

      # ── 5. Recent blockhash (32 bytes) ─────────────────────────────────────
      # Mirrors upstream compile-transaction.ts #581:
      #   - BlockhashLifetime → use the blockhash bytes
      #   - DurableNonceLifetime → use the nonce value bytes (stored in the same field)
      #   - No lifetime → 32 zero bytes (placeholder; must be replaced before signing)
      constraint = message.lifetime_constraint
      blockhash_bytes =
        if constraint.is_a?(TransactionMessages::BlockhashLifetimeConstraint)
          Addresses.decode_address(Addresses::Address.new(constraint.blockhash))
        elsif constraint.is_a?(TransactionMessages::DurableNonceLifetimeConstraint)
          Addresses.decode_address(Addresses::Address.new(constraint.nonce))
        else
          ("\x00" * 32).b
        end

      # ── 6. Signatures map (one nil slot per required signer) ───────────────
      signer_addresses = [fp] + writable_signers + readonly_signers
      signatures = T.let({}, T::Hash[String, T.nilable(String)])
      signer_addresses.each { |addr| signatures[addr] = nil }

      if version == TransactionMessages::V1_VERSION
        v1_bytes = encode_v1_message(message, header, blockhash_bytes, account_index, num_required_sigs)
        return Transaction.new(message_bytes: v1_bytes, signatures: signatures)
      end

      # ── 7. Account addresses section ───────────────────────────────────────
      accounts_section = encode_compact_u16(ordered.size)
      ordered.each do |addr_str|
        accounts_section = accounts_section + Addresses.decode_address(Addresses::Address.new(addr_str))
      end

      # ── 8. Instructions section ────────────────────────────────────────────
      ixs_section = encode_compact_u16(message.instructions.size)

      message.instructions.each do |ix|
        prog_idx    = T.must(account_index[ix.program_address.value])
        ix_accounts = ix.accounts || []
        ix_indices  = ix_accounts.map { |m| T.must(account_index[m.address.value]) }
        data_bytes  = (ix.data || '').b

        ixs_section = ixs_section +
                      [prog_idx].pack('C').b +
                      encode_compact_u16(ix_indices.size) +
                      ix_indices.pack('C*').b +
                      encode_compact_u16(data_bytes.bytesize) +
                      data_bytes
      end

      message_bytes = (header + accounts_section + blockhash_bytes + ixs_section).b

      Transaction.new(message_bytes: message_bytes, signatures: signatures)
    end

    # ---------------------------------------------------------------------------
    # wire_encode_transaction
    # ---------------------------------------------------------------------------
    # Encodes a Transaction (signed or partially signed) into the full Solana
    # on-wire format that the RPC node's sendTransaction method expects:
    #
    #   [compact-u16 signature count]
    #   [64-byte signature or 64 zero bytes if nil] × count
    #   [message bytes]
    #
    # A version 1 transaction puts the message first, followed by the signatures with
    # no count: the message header already says how many there are.
    #
    # The result is a binary String; base64-encode it before sending via HTTP.
    sig { params(transaction: AnyTransaction).returns(String) }
    def wire_encode_transaction(transaction)
      sigs    = transaction.signatures
      version = message_bytes_version(transaction.message_bytes)
      raise_version_not_supported(version) if version.is_a?(Integer) && version >= 2

      header  = encode_compact_u16(sigs.size)
      sig_bytes = sigs.values.map { |s| (s || ("\x00" * 64)).b }.join

      if version == TransactionMessages::V1_VERSION
        num_required = transaction.message_bytes.getbyte(1)
        if sigs.size != num_required
          Kernel.raise SolanaError.new(
            SolanaError::CODECS__INVALID_NUMBER_OF_ITEMS,
            { codec_description: 'signatures', expected: num_required, actual: sigs.size }
          )
        end
        return (transaction.message_bytes + sig_bytes).b
      end

      (header + sig_bytes + transaction.message_bytes).b
    end

    # ---------------------------------------------------------------------------
    # Private helpers
    # ---------------------------------------------------------------------------

    # Serialises a version 1 message (SIMD-0385):
    #
    #   [0x81] [header: 3 bytes] [config mask: u32] [lifetime token: 32 bytes]
    #   [instruction count: u8] [account count: u8] [32-byte addresses …]
    #   [config values: u64 priority fee, then u32s, for the fields in the mask]
    #   [per instruction: program_id_index u8, account count u8, data length u16]
    #   [per instruction: account indices u8 …, data bytes]
    #
    # Mirrors the v1 `compileTransactionMessage()` and `getMessageEncoder()` from
    # @solana/transaction-messages.
    sig do
      params(
        message:         TransactionMessages::TransactionMessage,
        header:          String,
        lifetime_bytes:  String,
        account_index:   T::Hash[String, Integer],
        num_signers:     Integer
      ).returns(String)
    end
    def encode_v1_message(message, header, lifetime_bytes, account_index, num_signers)
      instructions = message.instructions
      assert_v1_count(SolanaError::TRANSACTION__TOO_MANY_ACCOUNT_ADDRESSES, account_index.size, V1_MAX_ACCOUNT_ADDRESSES)
      assert_v1_count(SolanaError::TRANSACTION__TOO_MANY_SIGNER_ADDRESSES, num_signers, V1_MAX_SIGNER_ADDRESSES)
      assert_v1_count(SolanaError::TRANSACTION__TOO_MANY_INSTRUCTIONS, instructions.size, V1_MAX_INSTRUCTIONS)
      instructions.each_with_index do |ix, i|
        assert_v1_count(
          SolanaError::TRANSACTION__TOO_MANY_ACCOUNTS_IN_INSTRUCTION,
          (ix.accounts || []).size, V1_MAX_ACCOUNTS_IN_INSTRUCTION, { instruction_index: i }
        )
      end

      config        = message.config || TransactionMessages::V1TransactionConfig.new
      addresses     = account_index.keys.map { |addr| Addresses.decode_address(Addresses::Address.new(addr)) }.join
      config_values = TransactionMessages.get_transaction_config_values(config).map { |v| encode_uint(v.kind, v.value) }.join

      ix_headers = instructions.map do |ix|
        [T.must(account_index[ix.program_address.value]), (ix.accounts || []).size].pack('CC') +
          encode_uint(:u16, (ix.data || '').bytesize)
      end.join
      ix_payloads = instructions.map do |ix|
        (ix.accounts || []).map { |m| T.must(account_index[m.address.value]) }.pack('C*') + (ix.data || '').b
      end.join

      [
        [VERSION_FLAG_MASK | TransactionMessages::V1_VERSION].pack('C'), header,
        encode_uint(:u32, TransactionMessages.get_transaction_config_mask(config)), lifetime_bytes,
        [instructions.size, account_index.size].pack('CC'), addresses, config_values, ix_headers, ix_payloads
      ].map(&:b).join.b
    end
    private_class_method :encode_v1_message

    sig { params(code: Symbol, count: Integer, max: Integer, context: T::Hash[Symbol, T.untyped]).void }
    def assert_v1_count(code, count, max, context = {})
      return if count <= max

      Kernel.raise SolanaError.new(code, { actual_count: count, max_allowed: max, **context })
    end
    private_class_method :assert_v1_count

    # Encodes a little-endian unsigned integer, raising if it does not fit:
    # `Array#pack` would silently truncate it.
    sig { params(kind: Symbol, value: Integer).returns(String) }
    def encode_uint(kind, value)
      bits, directive = { u16: [16, 'v'], u32: [32, 'V'], u64: [64, 'Q<'] }.fetch(kind)
      max = (1 << bits) - 1
      unless value.between?(0, max)
        Kernel.raise SolanaError.new(
          SolanaError::CODECS__NUMBER_OUT_OF_RANGE,
          { codec_description: kind.to_s, min: 0, max: max, value: value }
        )
      end
      [value].pack(directive).b
    end
    private_class_method :encode_uint

    # The version of a compiled message: `:legacy`, or the number in its first byte.
    sig { params(message_bytes: String).returns(T.any(Symbol, Integer)) }
    def message_bytes_version(message_bytes)
      first_byte = message_bytes.getbyte(0).to_i
      return TransactionMessages::LEGACY_VERSION if (first_byte & VERSION_FLAG_MASK).zero?

      first_byte & ~VERSION_FLAG_MASK
    end
    private_class_method :message_bytes_version

    sig { params(version: T.untyped).returns(Integer) }
    def size_limit_for_version(version)
      return LEGACY_TRANSACTION_SIZE_LIMIT unless version.is_a?(Integer) && version >= 1
      return V1_TRANSACTION_SIZE_LIMIT if version == TransactionMessages::V1_VERSION

      raise_version_not_supported(version)
    end
    private_class_method :size_limit_for_version

    sig { params(version: T.untyped).returns(T.noreturn) }
    def raise_version_not_supported(version)
      Kernel.raise SolanaError.new(
        SolanaError::TRANSACTION__VERSION_NUMBER_NOT_SUPPORTED,
        { unsupported_version: version }
      )
    end
    private_class_method :raise_version_not_supported

    # Encodes a non-negative integer using Solana's compact-u16 format.
    #   0–127     → 1 byte
    #   128–16383 → 2 bytes
    #   16384+    → 3 bytes (max value 0x7fff used in practice)
    sig { params(value: Integer).returns(String) }
    def encode_compact_u16(value)
      result    = T.let([], T::Array[Integer])
      remaining = value

      Kernel.loop do
        byte       = remaining & 0x7f
        remaining  = remaining >> 7
        byte      |= 0x80 if remaining > 0
        result << byte
        break if remaining == 0
      end

      result.pack('C*').b
    end
    private_class_method :encode_compact_u16
  end
end
