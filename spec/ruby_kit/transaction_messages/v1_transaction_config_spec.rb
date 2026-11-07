# typed: ignore
# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'v1 transaction config' do
  let(:mod) { RubyKit::TransactionMessages }
  let(:u64_max) { (2**64) - 1 }
  let(:u32_max) { (2**32) - 1 }

  def value(kind, val) = mod::CompiledTransactionConfigValue.new(kind: kind, value: val)

  def fields(config)
    {
      compute_unit_limit:              config.compute_unit_limit,
      heap_size:                       config.heap_size,
      loaded_accounts_data_size_limit: config.loaded_accounts_data_size_limit,
      priority_fee_lamports:           config.priority_fee_lamports
    }.compact
  end

  describe '.get_transaction_config_mask / .get_transaction_config_values' do
    it 'flags only the set fields and orders values by mask bit' do
      config = mod::V1TransactionConfig.new(heap_size: 256_000, priority_fee_lamports: 5_000)
      expect(mod.get_transaction_config_mask(config)).to eq(0b10011)
      expect(mod.get_transaction_config_values(config).map { |v| [v.kind, v.value] })
        .to eq([[:u64, 5_000], [:u32, 256_000]])
    end

    it 'treats zero as a set value' do
      config = mod::V1TransactionConfig.new(compute_unit_limit: 0, priority_fee_lamports: 0)
      expect(mod.get_transaction_config_mask(config)).to eq(0b111)
      expect(mod.get_transaction_config_values(config).map(&:value)).to eq([0, 0])
    end

    it 'returns an empty mask and values for an empty config' do
      config = mod::V1TransactionConfig.new
      expect(mod.get_transaction_config_mask(config)).to eq(0)
      expect(mod.get_transaction_config_values(config)).to eq([])
    end
  end

  describe '.decompile_transaction_config' do
    {
      'priority fee only'               => [0b11, [[:u64, 5_000]], { priority_fee_lamports: 5_000 }],
      'compute unit limit only'         => [0b100, [[:u32, 300_000]], { compute_unit_limit: 300_000 }],
      'loaded accounts data size only'  => [0b1000, [[:u32, 64_000]], { loaded_accounts_data_size_limit: 64_000 }],
      'heap size only'                  => [0b10000, [[:u32, 256_000]], { heap_size: 256_000 }],
      'non-contiguous values'           => [0b10011, [[:u64, 5_000], [:u32, 256_000]],
                                            { heap_size: 256_000, priority_fee_lamports: 5_000 }],
      'all u32 values without a fee'    => [0b11100, [[:u32, 300_000], [:u32, 64_000], [:u32, 256_000]],
                                            { compute_unit_limit: 300_000, heap_size: 256_000, loaded_accounts_data_size_limit: 64_000 }],
      'all values, zero valued'         => [0b11111, [[:u64, 0], [:u32, 0], [:u32, 0], [:u32, 0]],
                                            { compute_unit_limit: 0, heap_size: 0, loaded_accounts_data_size_limit: 0, priority_fee_lamports: 0 }],
      'an empty mask'                   => [0, [], {}]
    }.each do |name, (mask, values, expected)|
      it "decompiles #{name}" do
        config = mod.decompile_transaction_config(mask, values.map { |k, v| value(k, v) })
        expect(fields(config)).to eq(expected)
      end
    end

    it 'handles maximum u64 and u32 values' do
      config = mod.decompile_transaction_config(0b111, [value(:u64, u64_max), value(:u32, u32_max)])
      expect(fields(config)).to eq(priority_fee_lamports: u64_max, compute_unit_limit: u32_max)
    end

    {
      priority_fee_lamports:           [0b11, :u32, :u64],
      compute_unit_limit:              [0b100, :u64, :u32],
      loaded_accounts_data_size_limit: [0b1000, :u64, :u32],
      heap_size:                       [0b10000, :u64, :u32]
    }.each do |name, (mask, actual, expected)|
      it "raises when #{name} has the wrong kind" do
        expect { mod.decompile_transaction_config(mask, [value(actual, 1)]) }.to raise_error(RubyKit::SolanaError) { |e|
          expect(e.code).to eq(RubyKit::SolanaError::TRANSACTION__INVALID_CONFIG_VALUE_KIND)
          expect(e.context).to eq(actual_kind: actual, config_name: name, expected_kind: expected)
        }
      end
    end

    it 'raises on the first mismatch when several values are present' do
      expect { mod.decompile_transaction_config(0b111, [value(:u32, 1), value(:u32, 2)]) }
        .to raise_error(RubyKit::SolanaError) { |e| expect(e.context[:config_name]).to eq(:priority_fee_lamports) }
    end

    [0b01, 0b10].each do |mask|
      it "raises when only one priority fee bit is set (#{mask})" do
        expect { mod.decompile_transaction_config(mask, []) }.to raise_error(RubyKit::SolanaError) { |e|
          expect(e.code).to eq(RubyKit::SolanaError::TRANSACTION__INVALID_CONFIG_MASK_PRIORITY_FEE_BITS)
          expect(e.context).to eq(mask: mask)
        }
      end
    end

    it 'round-trips a config through its compiled form' do
      config = mod::V1TransactionConfig.new(compute_unit_limit: 1, heap_size: 2, loaded_accounts_data_size_limit: 3, priority_fee_lamports: 4)
      compiled = mod.decompile_transaction_config(mod.get_transaction_config_mask(config), mod.get_transaction_config_values(config))
      expect(fields(compiled)).to eq(fields(config))
    end
  end
end
