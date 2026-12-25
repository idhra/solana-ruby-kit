# typed: ignore
# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'version 1 transactions' do
  let(:msgs) { RubyKit::TransactionMessages }
  let(:txs)  { RubyKit::Transactions }
  let(:payer_key) { RbNaCl::SigningKey.generate }
  let(:payer)     { RubyKit::Addresses.get_address_from_public_key(payer_key.verify_key) }
  let(:message)   { v1_message(payer) }

  # The address whose 32 bytes are all +byte+.
  def addr(byte) = RubyKit::Addresses::Address.new(RubyKit::Addresses.encode_address(byte.chr.b * 32))

  def random_addr = RubyKit::Addresses::Address.new(RubyKit::Addresses.encode_address(RbNaCl::Random.random_bytes(32)))

  def v1_message(fee_payer, version: 1)
    msgs.set_fee_payer(fee_payer, msgs.create_transaction_message(version: version))
  end

  def instruction(accounts: nil, data: nil, program: addr(5))
    metas = accounts&.map { |a, role| RubyKit::Instructions::AccountMeta.new(address: a, role: role) }
    RubyKit::Instructions::Instruction.new(program_address: program, accounts: metas, data: data)
  end

  def config(**fields) = RubyKit::TransactionMessages::V1TransactionConfig.new(**fields)

  def raise_code(code, **context)
    raise_error(RubyKit::SolanaError) { |e|
      expect(e.code).to eq(code)
      expect(e.context).to include(context)
    }
  end

  describe 'compiling' do
    # Bytes produced by @solana/kit 8.7.0 for the same message.
    it 'matches the bytes @solana/kit compiles' do
      expected = <<~HEX.delete("\n")
      810201011700000009090909090909090909090909090909090909090909090909090909090909090204010101010101
      010101010101010101010101010101010101010101010101010102020202020202020202020202020202020202020202
      020202020202020202020303030303030303030303030303030303030303030303030303030303030303050505050505
      05050505050505050505050505050505050505050505050505058813000000000000e093040000000100030202000300
      00000102dead
      HEX
      msg = v1_message(addr(1))
      msg = msgs.set_blockhash_lifetime(
        msgs::BlockhashLifetimeConstraint.new(blockhash: addr(9).value, last_valid_block_height: 1), msg
      )
      roles = RubyKit::Instructions::AccountRole
      msg = msgs.append_instructions(
        msg,
        [
          instruction(accounts: [[addr(2), roles::READONLY_SIGNER], [addr(3), roles::WRITABLE]], data: "\xDE\xAD".b),
          instruction
        ]
      )
      msg = msgs.set_transaction_message_config(
        config(compute_unit_limit: 300_000, priority_fee_lamports: 5_000, heap_size: 65_536), msg
      )

      tx = txs.compile_transaction_message(msg)
      expect(tx.message_bytes.unpack1('H*')).to eq(expected)
      expect(tx.signatures).to eq(addr(1).value => nil, addr(2).value => nil)
    end

    it 'writes 32 zero bytes when there is no lifetime' do
      expect(txs.compile_transaction_message(message).message_bytes[8, 32]).to eq("\0".b * 32)
    end

    it 'rejects more than 64 accounts' do
      msg = msgs.append_instructions(message, [instruction(accounts: Array.new(63) { [random_addr, 0] })])
      expect { txs.compile_transaction_message(msg) }
        .to raise_code(RubyKit::SolanaError::TRANSACTION__TOO_MANY_ACCOUNT_ADDRESSES, actual_count: 65, max_allowed: 64)
    end

    it 'rejects more than 12 signers' do
      signer = RubyKit::Instructions::AccountRole::READONLY_SIGNER
      msg = msgs.append_instructions(message, [instruction(accounts: Array.new(12) { [random_addr, signer] })])
      expect { txs.compile_transaction_message(msg) }
        .to raise_code(RubyKit::SolanaError::TRANSACTION__TOO_MANY_SIGNER_ADDRESSES, actual_count: 13, max_allowed: 12)
    end

    it 'rejects more than 64 instructions' do
      msg = msgs.append_instructions(message, Array.new(65) { instruction })
      expect { txs.compile_transaction_message(msg) }
        .to raise_code(RubyKit::SolanaError::TRANSACTION__TOO_MANY_INSTRUCTIONS, actual_count: 65, max_allowed: 64)
    end

    it 'rejects more than 255 accounts in one instruction' do
      msg = msgs.append_instructions(message, [instruction, instruction(accounts: Array.new(256) { [addr(3), 0] })])
      expect { txs.compile_transaction_message(msg) }.to raise_code(
        RubyKit::SolanaError::TRANSACTION__TOO_MANY_ACCOUNTS_IN_INSTRUCTION,
        actual_count: 256, instruction_index: 1, max_allowed: 255
      )
    end

    it 'raises rather than truncating values that do not fit their field' do
      out_of_range = RubyKit::SolanaError::CODECS__NUMBER_OUT_OF_RANGE
      too_long = msgs.append_instructions(message, [instruction(data: 'x' * 65_536)])
      expect { txs.compile_transaction_message(too_long) }.to raise_code(out_of_range, codec_description: 'u16')

      big_fee = msgs.set_transaction_message_config(config(priority_fee_lamports: 2**64), message)
      expect { txs.compile_transaction_message(big_fee) }.to raise_code(out_of_range, codec_description: 'u64')
    end
  end

  describe 'wire encoding' do
    it 'puts the message first and the signatures last, with no count' do
      signed = txs.sign_transaction([payer_key], txs.compile_transaction_message(message))
      wire   = txs.wire_encode_transaction(signed)
      expect(wire).to eq(signed.message_bytes + signed.signatures[payer.value])
      expect(wire.bytesize).to eq(txs.get_transaction_message_size(message))
    end

    it 'rejects a signature count that differs from the header' do
      tx = txs::Transaction.new(message_bytes: txs.compile_transaction_message(message).message_bytes, signatures: {})
      expect { txs.wire_encode_transaction(tx) }
        .to raise_code(RubyKit::SolanaError::CODECS__INVALID_NUMBER_OF_ITEMS, expected: 1, actual: 0)
    end

    it 'rejects version 2 message bytes' do
      tx = txs::Transaction.new(message_bytes: "\x82\x01".b, signatures: { payer.value => nil })
      expect { txs.wire_encode_transaction(tx) }
        .to raise_code(RubyKit::SolanaError::TRANSACTION__VERSION_NUMBER_NOT_SUPPORTED, unsupported_version: 2)
    end
  end

  describe 'decoding' do
    let(:cosigner_key) { RbNaCl::SigningKey.generate }
    let(:cosigner)     { RubyKit::Addresses.get_address_from_public_key(cosigner_key.verify_key) }
    let(:full_message) do
      roles = RubyKit::Instructions::AccountRole
      msg = msgs.set_blockhash_lifetime(
        msgs::BlockhashLifetimeConstraint.new(blockhash: addr(9).value, last_valid_block_height: 1), message
      )
      msg = msgs.append_instructions(
        msg,
        [instruction(accounts: [[cosigner, roles::READONLY_SIGNER], [addr(3), roles::WRITABLE]], data: 'x' * 300), instruction]
      )
      msgs.set_transaction_message_config(
        config(compute_unit_limit: 300_000, priority_fee_lamports: (2**64) - 1, heap_size: 65_536,
               loaded_accounts_data_size_limit: 0), msg
      )
    end
    let(:compiled) { txs.compile_transaction_message(full_message) }
    let(:wire)     { txs.wire_encode_transaction(txs.sign_transaction([payer_key, cosigner_key], compiled)) }
    let(:wallet)   { RubyKit::WalletStandard }
    let(:invalid)  { RubyKit::SolanaError::WALLET_STANDARD__INVALID_WIRE_FORMAT }

    def decode_message(bytes) = RubyKit::TransactionIntrospection.decode_compiled_transaction_message(bytes)

    it 'verifies a transaction returned by a wallet' do
      tx = wallet.verify_signed_transaction!(Base64.strict_encode64(wire))
      expect(tx.message_bytes).to eq(compiled.message_bytes)
      expect(tx.signatures.keys).to eq([payer.value, cosigner.value])
      expect(wallet.signed_by?(tx, cosigner)).to be true
      expect(txs.wire_encode_transaction(tx)).to eq(wire)
    end

    it 'leaves unsigned slots nil and rejects a tampered message' do
      partial = txs.partially_sign_transaction([payer_key], compiled)
      tx = wallet.verify_signed_transaction!(txs.wire_encode_transaction(partial))
      expect(tx.signatures[cosigner.value]).to be_nil

      tampered = wire.dup.tap { |w| w.setbyte(10, w.getbyte(10) ^ 1) }
      expect { wallet.verify_signed_transaction!(tampered) }
        .to raise_code(RubyKit::SolanaError::WALLET_STANDARD__SIGNATURE_VERIFICATION_FAILED)
    end

    it 'rejects malformed transactions' do
      expect { wallet.decode_wire_transaction("\x81".b) }.to raise_code(invalid)
      expect { wallet.decode_wire_transaction(wire[0, 100]) }.to raise_code(invalid)

      no_accounts = wire.dup.tap { |w| w.setbyte(41, 0) }
      expect { wallet.decode_wire_transaction(no_accounts) }
        .to raise_code(invalid, reason: 'header requires 2 signatures but the message has only 0 addresses')

      duplicate = wire.dup.tap { |w| w[74, 32] = w[42, 32] }
      expect { wallet.decode_wire_transaction(duplicate) }.to raise_code(invalid, reason: /duplicate signer/)
    end

    it 'recovers the whole message from a getTransaction response' do
      %w[base64 base58].each do |encoding|
        data = encoding == 'base64' ? Base64.strict_encode64(wire) : RubyKit::Encoding::Base58.encode(wire)
        ti = RubyKit::TransactionIntrospection
        decoded = ti.decode_transaction_from_rpc_response({ 'transaction' => [data, encoding], 'version' => 1 }).compiled_message

        expect(decoded.version).to eq(1)
        expect(decoded.lifetime_token).to eq(addr(9).value)
        expect(msgs.decompile_transaction_config(decoded.config_mask, decoded.config_values).serialize)
          .to eq(full_message.config.serialize)
        resolved = ti.get_instructions_from_compiled_transaction_message(decoded)
        expect(resolved.map { |ix| [ix.program_address, ix.data.to_s, (ix.accounts || []).map { |a| [a.address, a.role] }] })
          .to eq(full_message.instructions.map { |ix| [ix.program_address, ix.data.to_s, (ix.accounts || []).map { |a| [a.address, a.role] }] })
      end
    end

    it 'rejects a message cut short anywhere' do
      bytes = compiled.message_bytes
      (1...bytes.bytesize).each do |length|
        expect { decode_message(bytes[0, length]) }
          .to raise_code(RubyKit::SolanaError::TRANSACTION_INTROSPECTION__MALFORMED_COMPILED_MESSAGE)
      end
    end

    it 'rejects config mask bits it does not know, or half a priority fee' do
      unknown = compiled.message_bytes.dup.tap { |b| b.setbyte(4, 0b111111) }
      expect { decode_message(unknown) }
        .to raise_code(RubyKit::SolanaError::TRANSACTION__INVALID_CONFIG_MASK_UNKNOWN_BITS, mask: 0b111111)
      half = compiled.message_bytes.dup.tap { |b| b.setbyte(4, 0b01) }
      expect { decode_message(half) }
        .to raise_code(RubyKit::SolanaError::TRANSACTION__INVALID_CONFIG_MASK_PRIORITY_FEE_BITS)
    end
  end

  describe 'size limits' do
    it 'depend on the message version' do
      limits = [:legacy, 0, 1].map { |v| txs.get_transaction_message_size_limit(v1_message(payer, version: v)) }
      expect(limits).to eq([1232, 1232, 4096])
      expect { txs.get_transaction_message_size_limit(v1_message(payer, version: 2)) }
        .to raise_code(RubyKit::SolanaError::TRANSACTION__VERSION_NUMBER_NOT_SUPPORTED, unsupported_version: 2)
    end

    it 'allow a version 1 transaction of exactly 4096 bytes' do
      overhead = txs.get_transaction_message_size(msgs.append_instructions(message, [instruction(data: '')]))
      fits, over = [0, 1].map do |extra|
        msg = msgs.append_instructions(message, [instruction(data: 'x' * (4096 - overhead + extra))])
        txs.sign_transaction([payer_key], txs.compile_transaction_message(msg))
      end

      expect(txs.get_transaction_size_limit(fits)).to eq(4096)
      expect(txs.sendable_transaction?(fits)).to be true
      expect(txs.within_size_limit?(over)).to be false
      expect { txs.assert_within_size_limit!(over) }
        .to raise_code(RubyKit::SolanaError::TRANSACTIONS__EXCEEDS_SIZE_LIMIT, actual_size: 4097, limit: 4096)
    end

    it 'let the planner fill version 1 transactions' do
      plans   = RubyKit::InstructionPlans
      packer  = plans.get_linear_message_packer_instruction_plan(
        total_length: 6000, get_instruction: ->(_offset, length) { instruction(data: 'x' * length) }
      )
      planner = plans.create_transaction_planner(create_transaction_message: -> { message })
      sizes   = planner.call(packer).plans.map { |p| txs.get_transaction_message_size(p.message) }
      expect(sizes.size).to eq(2)
      expect(sizes.first).to be_between(4090, 4096)
    end

    it 'let the planner start a new transaction at the account limit' do
      ixs     = Array.new(3) { instruction(accounts: Array.new(30) { [random_addr, 0] }) }
      plans   = RubyKit::InstructionPlans
      planner = plans.create_transaction_planner(create_transaction_message: -> { message })
      result  = planner.call(plans.sequential_instruction_plan(ixs))
      expect(result.plans.map { |p| p.message.instructions.size }).to eq([2, 1])
    end
  end

  describe 'config' do
    it 'is merged, and survives every other change to the message' do
      msg = msgs.set_transaction_message_config(config(priority_fee_lamports: 0), message)
      msg = msgs.set_transaction_message_compute_unit_limit(200_000, msg)
      msg = msgs.set_transaction_message_loaded_accounts_data_size_limit(64_000, msg)
      msg = msgs.set_fee_payer(addr(7), msg)
      msg = msgs.append_instructions(msg, [instruction])
      msg = msgs.prepend_instructions(msg, [instruction])
      msg = msgs.set_blockhash_lifetime(
        msgs::BlockhashLifetimeConstraint.new(blockhash: addr(9).value, last_valid_block_height: 1), msg
      )
      msg = msgs.set_durable_nonce_lifetime(
        msgs::DurableNonceLifetimeConstraint.new(nonce: addr(9).value, nonce_account_address: addr(8)), msg
      )

      expect(msg.config.priority_fee_lamports).to eq(0)
      expect(msgs.get_transaction_message_compute_unit_limit(msg)).to eq(200_000)
      expect(msgs.get_transaction_message_loaded_accounts_data_size_limit(msg)).to eq(64_000)
      expect(msg.instructions.size).to eq(2) # no compute budget instructions
    end

    it 'returns the same message when nothing changes' do
      expect(msgs.set_transaction_message_config(config, message)).to equal(message)
      msg = msgs.set_transaction_message_compute_unit_limit(1, message)
      expect(msgs.set_transaction_message_compute_unit_limit(1, msg)).to equal(msg)
    end

    it 'validates the compute unit limit and heap size' do
      expect { msgs.set_transaction_message_config(config(compute_unit_limit: 1_400_001), message) }
        .to raise_code(RubyKit::SolanaError::TRANSACTION__COMPUTE_UNIT_LIMIT_OUT_OF_RANGE)
      expect { msgs.set_transaction_message_config(config(heap_size: 1), message) }
        .to raise_code(RubyKit::SolanaError::TRANSACTION__INVALID_HEAP_SIZE)
    end

    it 'is rejected on a legacy message, which cannot encode it' do
      expect { msgs.set_transaction_message_config(config(heap_size: 65_536), v1_message(payer, version: :legacy)) }
        .to raise_code(RubyKit::SolanaError::TRANSACTION__VERSION_NUMBER_NOT_SUPPORTED, unsupported_version: :legacy)
    end

    it 'receives estimated resource limits' do
      sent = nil
      rpc  = double('rpc')
      allow(rpc).to receive(:simulate_transaction) do |encoded, **|
        sent = Base64.strict_decode64(encoded)
        double('ctx', value: { 'err' => nil, 'unitsConsumed' => 700, 'loadedAccountsDataSize' => 900 })
      end
      est    = RubyKit::ResourceLimitEstimation
      result = est.estimate_and_set_resource_limits_factory(est.estimate_resource_limits_factory(rpc: rpc)).call(message)

      expect(sent.getbyte(0)).to eq(0x81)
      expect(result.config.compute_unit_limit).to eq(700)
      expect(result.config.loaded_accounts_data_size_limit).to eq(900)
      expect(result.instructions).to be_empty
    end
  end
end
