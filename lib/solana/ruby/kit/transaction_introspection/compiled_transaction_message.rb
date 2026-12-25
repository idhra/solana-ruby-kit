# typed: strict
# frozen_string_literal: true

require_relative '../addresses/address'
require_relative '../errors'
require_relative '../transaction_messages/transaction_message'
require_relative '../transaction_messages/v1_transaction_config'

module Solana::Ruby::Kit
  module TransactionIntrospection
    extend T::Sig

    # The signer/readonly account counts from a compiled transaction message.
    # Mirrors the `header` field of TypeScript's `CompiledTransactionMessage`.
    class CompiledTransactionMessageHeader < T::Struct
      const :num_signer_accounts,               Integer
      const :num_readonly_signer_accounts,      Integer
      const :num_readonly_non_signer_accounts,  Integer
    end

    # A single instruction inside a compiled transaction message, with account
    # indices and data still unresolved (see GetInstructions for resolution).
    class CompiledInstruction < T::Struct
      const :program_address_index, Integer
      const :account_indices,       T::Array[Integer]
      const :data,                  String  # binary; may be empty
    end

    # A decoded transaction message: the account roles, static account list,
    # instructions, and lifetime token (recent blockhash or durable nonce value).
    #
    # Mirrors TypeScript's `CompiledTransactionMessage & CompiledTransactionMessageWithLifetime`.
    # Ruby normalizes legacy/v0/v1 instruction representations into a single
    # `instructions` array (TypeScript keeps v1's headers/payloads split) since
    # nothing downstream needs the raw per-version shape.
    class CompiledTransactionMessage < T::Struct
      const :version,         T.untyped  # :legacy or Integer (0 or 1)
      const :header,          CompiledTransactionMessageHeader
      const :static_accounts, T::Array[Addresses::Address]
      const :instructions,    T::Array[CompiledInstruction]
      const :lifetime_token,  String  # base58-encoded blockhash or nonce value
      # Version 1 only; see TransactionMessages.decompile_transaction_config.
      const :config_mask,     Integer, default: 0
      const :config_values,   T::Array[TransactionMessages::CompiledTransactionConfigValue], default: []
    end

    extend self

    # Decodes legacy, v0 or v1 compiled transaction message bytes (the
    # `message_bytes` of a `Transactions::Transaction`) into a
    # CompiledTransactionMessage.
    #
    # Raises SolanaError::TRANSACTION__VERSION_NUMBER_NOT_SUPPORTED
    # for any version this decoder cannot handle.
    #
    # Mirrors `getCompiledTransactionMessageDecoder()` from @solana/transaction-messages.
    sig { params(message_bytes: String).returns(CompiledTransactionMessage) }
    def decode_compiled_transaction_message(message_bytes)
      bytes  = message_bytes.b
      offset = 0

      first_byte = bytes.getbyte(0).to_i
      if (first_byte & 0x80) != 0
        version = first_byte & 0x7f
        return decode_v1_message(bytes) if version == TransactionMessages::V1_VERSION

        unless version == 0
          Kernel.raise SolanaError.new(
            SolanaError::TRANSACTION__VERSION_NUMBER_NOT_SUPPORTED,
            { unsupported_version: version }
          )
        end
        offset += 1
      else
        version = :legacy
      end

      num_signer_accounts, offset              = read_byte(bytes, offset)
      num_readonly_signer_accounts, offset     = read_byte(bytes, offset)
      num_readonly_non_signer_accounts, offset = read_byte(bytes, offset)

      num_accounts, offset = decode_compact_u16(bytes, offset)
      static_accounts = T.let([], T::Array[Addresses::Address])
      num_accounts.times do
        static_accounts << Addresses.address(Addresses.encode_address(read_bytes(bytes, offset, 32)))
        offset += 32
      end

      lifetime_token = Addresses.encode_address(read_bytes(bytes, offset, 32))
      offset += 32

      num_instructions, offset = decode_compact_u16(bytes, offset)
      instructions = T.let([], T::Array[CompiledInstruction])
      num_instructions.times do
        program_address_index, offset = read_byte(bytes, offset)

        num_ix_accounts, offset = decode_compact_u16(bytes, offset)
        account_indices = T.let([], T::Array[Integer])
        num_ix_accounts.times do
          index, offset = read_byte(bytes, offset)
          account_indices << index
        end

        data_length, offset = decode_compact_u16(bytes, offset)
        data = read_bytes(bytes, offset, data_length)
        offset += data_length

        instructions << CompiledInstruction.new(
          program_address_index: program_address_index,
          account_indices:       account_indices,
          data:                  data
        )
      end

      CompiledTransactionMessage.new(
        version:         version,
        header:          CompiledTransactionMessageHeader.new(
          num_signer_accounts:              num_signer_accounts,
          num_readonly_signer_accounts:     num_readonly_signer_accounts,
          num_readonly_non_signer_accounts: num_readonly_non_signer_accounts
        ),
        static_accounts: static_accounts,
        instructions:    instructions,
        lifetime_token:  lifetime_token
      )
    end

    # ── Private helpers ────────────────────────────────────────────────────────

    # Decodes the layout documented on `Transactions.encode_v1_message`.
    # Mirrors the v1 `getMessageDecoder()` from @solana/transaction-messages.
    sig { params(bytes: String).returns(CompiledTransactionMessage) }
    def decode_v1_message(bytes)
      num_signers, num_readonly_signers, num_readonly_non_signers = read_bytes(bytes, 1, 3).unpack('C3')
      config_mask    = T.cast(read_bytes(bytes, 4, 4).unpack1('V'), Integer)
      lifetime_token = Addresses.encode_address(read_bytes(bytes, 8, 32))
      num_instructions, offset = read_byte(bytes, 40)
      num_accounts, offset     = read_byte(bytes, offset)

      static_accounts = T.let([], T::Array[Addresses::Address])
      num_accounts.times do
        static_accounts << Addresses.address(Addresses.encode_address(read_bytes(bytes, offset, 32)))
        offset += 32
      end

      config_values, offset = read_config_values(bytes, offset, config_mask)

      ix_headers = T.let([], T::Array[T::Array[Integer]])
      num_instructions.times do
        ix_headers << T.unsafe(read_bytes(bytes, offset, 4).unpack('CCv'))
        offset += 4
      end

      instructions = T.let([], T::Array[CompiledInstruction])
      ix_headers.each do |program_address_index, num_ix_accounts, data_length|
        account_indices = read_bytes(bytes, offset, T.must(num_ix_accounts)).bytes
        offset += T.must(num_ix_accounts)
        data = read_bytes(bytes, offset, T.must(data_length))
        offset += T.must(data_length)
        instructions << CompiledInstruction.new(
          program_address_index: T.must(program_address_index), account_indices: account_indices, data: data
        )
      end

      CompiledTransactionMessage.new(
        version:         TransactionMessages::V1_VERSION,
        header:          CompiledTransactionMessageHeader.new(
          num_signer_accounts:              T.unsafe(num_signers),
          num_readonly_signer_accounts:     T.unsafe(num_readonly_signers),
          num_readonly_non_signer_accounts: T.unsafe(num_readonly_non_signers)
        ),
        static_accounts: static_accounts,
        instructions:    instructions,
        lifetime_token:  lifetime_token,
        config_mask:     config_mask,
        config_values:   config_values
      )
    end
    private_class_method :decode_v1_message

    # Reads the values flagged by +mask+, in the order of its bits.
    sig do
      params(bytes: String, offset: Integer, mask: Integer)
        .returns([T::Array[TransactionMessages::CompiledTransactionConfigValue], Integer])
    end
    def read_config_values(bytes, offset, mask)
      TransactionMessages.assert_no_unknown_transaction_config_mask_bits(mask)
      kinds = [
        (:u64 if TransactionMessages.transaction_config_mask_has_priority_fee?(mask)),
        (:u32 if TransactionMessages.transaction_config_mask_has_compute_unit_limit?(mask)),
        (:u32 if TransactionMessages.transaction_config_mask_has_loaded_accounts_data_size_limit?(mask)),
        (:u32 if TransactionMessages.transaction_config_mask_has_heap_size?(mask))
      ].compact

      values = kinds.map do |kind|
        length, directive = kind == :u64 ? [8, 'Q<'] : [4, 'V']
        value = T.cast(read_bytes(bytes, offset, length).unpack1(directive), Integer)
        offset += length
        TransactionMessages::CompiledTransactionConfigValue.new(kind: kind, value: value)
      end
      [values, offset]
    end
    private_class_method :read_config_values

    sig { params(bytes: String, offset: Integer, length: Integer).returns(String) }
    def read_bytes(bytes, offset, length)
      slice = bytes[offset, length]
      if slice.nil? || slice.bytesize != length
        Kernel.raise SolanaError.new(
          SolanaError::TRANSACTION_INTROSPECTION__MALFORMED_COMPILED_MESSAGE,
          { needed_bytes: offset + length }
        )
      end
      slice.b
    end
    private_class_method :read_bytes

    sig { params(bytes: String, offset: Integer).returns([Integer, Integer]) }
    def read_byte(bytes, offset)
      byte = bytes.getbyte(offset)
      if byte.nil?
        Kernel.raise SolanaError.new(
          SolanaError::TRANSACTION_INTROSPECTION__MALFORMED_COMPILED_MESSAGE,
          { needed_bytes: offset + 1 }
        )
      end
      [byte, offset + 1]
    end
    private_class_method :read_byte

    # Reads a Solana compact-u16 from +bytes+ starting at +offset+.
    # Returns [decoded_integer, next_offset].
    sig { params(bytes: String, offset: Integer).returns([Integer, Integer]) }
    def decode_compact_u16(bytes, offset)
      value = 0
      (0...3).each do |i|
        byte, offset = read_byte(bytes, offset)
        value |= (byte & 0x7f) << (i * 7)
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
