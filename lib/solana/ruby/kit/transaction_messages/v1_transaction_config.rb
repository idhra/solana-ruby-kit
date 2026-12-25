# typed: strict
# frozen_string_literal: true

require_relative '../errors'

module Solana::Ruby::Kit
  module TransactionMessages
    extend T::Sig

    # Set in a config mask when a priority fee is present. Both bits must match:
    # a mask with only one of them set is invalid.
    TRANSACTION_CONFIG_PRIORITY_FEE_LAMPORTS_BIT_MASK = T.let(0b11, Integer)
    TRANSACTION_CONFIG_COMPUTE_UNIT_LIMIT_BIT_MASK = T.let(0b100, Integer)
    TRANSACTION_CONFIG_LOADED_ACCOUNTS_DATA_SIZE_LIMIT_BIT_MASK = T.let(0b1000, Integer)
    TRANSACTION_CONFIG_HEAP_SIZE_BIT_MASK = T.let(0b10000, Integer)

    # The resource limits and priority fee of a version 1 transaction message.
    # A nil field is absent from the config; 0 is a set value.
    #
    # Mirrors `V1TransactionConfig` from @solana/transaction-messages.
    class V1TransactionConfig < T::Struct
      const :compute_unit_limit,              T.nilable(Integer)
      const :heap_size,                       T.nilable(Integer)
      const :loaded_accounts_data_size_limit, T.nilable(Integer)
      const :priority_fee_lamports,           T.nilable(Integer)
    end

    # A single entry of a compiled message's `config_values`, tagged with the
    # width it is encoded with: `:u64` for the priority fee, `:u32` otherwise.
    #
    # Mirrors `CompiledTransactionConfigValue` (`kind` is a Symbol here, where
    # upstream uses the strings `'u32'` / `'u64'`).
    class CompiledTransactionConfigValue < T::Struct
      const :kind,  Symbol
      const :value, Integer
    end

    extend self

    # Returns true if the mask flags a priority fee. Raises
    # TRANSACTION__INVALID_CONFIG_MASK_PRIORITY_FEE_BITS if only one of its two bits is set.
    # Mirrors `transactionConfigMaskHasPriorityFee()`.
    sig { params(mask: Integer).returns(T::Boolean) }
    def transaction_config_mask_has_priority_fee?(mask)
      bits = mask & TRANSACTION_CONFIG_PRIORITY_FEE_LAMPORTS_BIT_MASK
      if [0b01, 0b10].include?(bits)
        Kernel.raise SolanaError.new(SolanaError::TRANSACTION__INVALID_CONFIG_MASK_PRIORITY_FEE_BITS, { mask: mask })
      end

      bits == TRANSACTION_CONFIG_PRIORITY_FEE_LAMPORTS_BIT_MASK
    end

    # Mirrors `transactionConfigMaskHasComputeUnitLimit()`.
    sig { params(mask: Integer).returns(T::Boolean) }
    def transaction_config_mask_has_compute_unit_limit?(mask)
      (mask & TRANSACTION_CONFIG_COMPUTE_UNIT_LIMIT_BIT_MASK) != 0
    end

    # Mirrors `transactionConfigMaskHasLoadedAccountsDataSizeLimit()`.
    sig { params(mask: Integer).returns(T::Boolean) }
    def transaction_config_mask_has_loaded_accounts_data_size_limit?(mask)
      (mask & TRANSACTION_CONFIG_LOADED_ACCOUNTS_DATA_SIZE_LIMIT_BIT_MASK) != 0
    end

    # Mirrors `transactionConfigMaskHasHeapSize()`.
    sig { params(mask: Integer).returns(T::Boolean) }
    def transaction_config_mask_has_heap_size?(mask)
      (mask & TRANSACTION_CONFIG_HEAP_SIZE_BIT_MASK) != 0
    end

    # Raises TRANSACTION__INVALID_CONFIG_MASK_UNKNOWN_BITS if the mask sets a bit no
    # field is assigned to. Such a bit may stand for a value of unknown width, so
    # nothing after the config could be decoded reliably.
    #
    # Upstream has this check on an unmerged branch (`reject-unknown-config-mask-bits`).
    sig { params(mask: Integer).void }
    def assert_no_unknown_transaction_config_mask_bits(mask)
      known = TRANSACTION_CONFIG_PRIORITY_FEE_LAMPORTS_BIT_MASK |
              TRANSACTION_CONFIG_COMPUTE_UNIT_LIMIT_BIT_MASK |
              TRANSACTION_CONFIG_LOADED_ACCOUNTS_DATA_SIZE_LIMIT_BIT_MASK |
              TRANSACTION_CONFIG_HEAP_SIZE_BIT_MASK
      return if (mask & ~known).zero?

      Kernel.raise SolanaError.new(SolanaError::TRANSACTION__INVALID_CONFIG_MASK_UNKNOWN_BITS, { mask: mask })
    end

    # Computes the `config_mask` of a compiled version 1 message.
    # Mirrors `getTransactionConfigMask()`.
    sig { params(config: V1TransactionConfig).returns(Integer) }
    def get_transaction_config_mask(config)
      mask = 0
      mask |= TRANSACTION_CONFIG_PRIORITY_FEE_LAMPORTS_BIT_MASK unless config.priority_fee_lamports.nil?
      mask |= TRANSACTION_CONFIG_COMPUTE_UNIT_LIMIT_BIT_MASK unless config.compute_unit_limit.nil?
      mask |= TRANSACTION_CONFIG_LOADED_ACCOUNTS_DATA_SIZE_LIMIT_BIT_MASK unless config.loaded_accounts_data_size_limit.nil?
      mask |= TRANSACTION_CONFIG_HEAP_SIZE_BIT_MASK unless config.heap_size.nil?
      mask
    end

    # Computes the `config_values` of a compiled version 1 message: the set
    # fields, in the order their bits appear in the mask.
    # Mirrors `getTransactionConfigValues()`.
    sig { params(config: V1TransactionConfig).returns(T::Array[CompiledTransactionConfigValue]) }
    def get_transaction_config_values(config)
      [
        [:u64, config.priority_fee_lamports],
        [:u32, config.compute_unit_limit],
        [:u32, config.loaded_accounts_data_size_limit],
        [:u32, config.heap_size]
      ].filter_map do |kind, value|
        value.nil? ? nil : CompiledTransactionConfigValue.new(kind: kind, value: value)
      end
    end

    # Decodes a compiled message's `config_mask` and `config_values` back into a
    # V1TransactionConfig holding only the fields present in the mask.
    #
    # Raises TRANSACTION__INVALID_CONFIG_MASK_PRIORITY_FEE_BITS if only one of the
    # priority fee bits is set, and TRANSACTION__INVALID_CONFIG_VALUE_KIND if a
    # value's kind does not match its field.
    #
    # Mirrors `decompileTransactionConfig()`.
    sig do
      params(config_mask: Integer, config_values: T::Array[CompiledTransactionConfigValue])
        .returns(V1TransactionConfig)
    end
    def decompile_transaction_config(config_mask, config_values)
      fields = [
        [:priority_fee_lamports, :u64, transaction_config_mask_has_priority_fee?(config_mask)],
        [:compute_unit_limit, :u32, transaction_config_mask_has_compute_unit_limit?(config_mask)],
        [:loaded_accounts_data_size_limit, :u32, transaction_config_mask_has_loaded_accounts_data_size_limit?(config_mask)],
        [:heap_size, :u32, transaction_config_mask_has_heap_size?(config_mask)]
      ]

      present = fields.select { |_name, _kind, set| set }
      config = present.each_with_index.to_h do |(name, kind, _set), index|
        value = T.must(config_values[index])
        unless value.kind == kind
          Kernel.raise SolanaError.new(
            SolanaError::TRANSACTION__INVALID_CONFIG_VALUE_KIND,
            { actual_kind: value.kind, config_name: name, expected_kind: kind }
          )
        end

        [name, value.value]
      end

      V1TransactionConfig.new(**T.unsafe(config))
    end
  end
end
