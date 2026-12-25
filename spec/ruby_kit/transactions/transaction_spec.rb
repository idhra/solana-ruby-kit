# typed: ignore
# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'transaction size limits' do
  it 'exports the legacy and v1 limits, with TRANSACTION_SIZE_LIMIT as the legacy one' do
    expect(RubyKit::Transactions::LEGACY_TRANSACTION_SIZE_LIMIT).to eq(1232)
    expect(RubyKit::Transactions::V1_TRANSACTION_SIZE_LIMIT).to eq(4096)
    expect(RubyKit::Transactions::TRANSACTION_SIZE_LIMIT).to eq(1232)
  end
end

RSpec.describe RubyKit::Transactions do
  let(:signer)  { RubyKit::Signers.generate_key_pair_signer }
  let(:addr_str) { signer.address.value }

  # Build a minimal transaction with one reserved signer slot.
  let(:message_bytes) { "\x01".b + RbNaCl::Random.random_bytes(63) }
  let(:transaction) do
    RubyKit::Transactions::Transaction.new(
      message_bytes: message_bytes,
      signatures:    { addr_str => nil }   # slot reserved, not yet signed
    )
  end

  # Helpers to build a real compiled transaction for size/sendable tests.
  let(:fee_payer_kp) { RbNaCl::SigningKey.generate }
  let(:fee_payer_addr) { RubyKit::Addresses.get_address_from_public_key(fee_payer_kp.verify_key) }
  let(:blockhash_constraint) do
    RubyKit::TransactionMessages::BlockhashLifetimeConstraint.new(
      blockhash:              '4PZNQ5MjgFMRSAEKFbMrgCkKAJAV2VEDiJFy1JoqyN3f',
      last_valid_block_height: 9999
    )
  end
  let(:compiled_tx) do
    msg = RubyKit::TransactionMessages.create_transaction_message(version: :legacy)
    msg = RubyKit::TransactionMessages.set_fee_payer(fee_payer_addr, msg)
    msg = RubyKit::TransactionMessages.set_blockhash_lifetime(blockhash_constraint, msg)
    RubyKit::Transactions.compile_transaction_message(msg)
  end

  describe '.partially_sign_transaction' do
    it 'fills the signer slot with a valid signature' do
      signed = described_class.partially_sign_transaction(
        [signer.key_pair.signing_key],
        transaction
      )

      sig_bytes = signed.signatures[addr_str]
      expect(sig_bytes).not_to be_nil
      expect(sig_bytes.bytesize).to eq(64)
    end

    it 'raises SolanaError when a key is not an expected signer' do
      other_key = RubyKit::Keys.generate_key_pair.signing_key

      expect do
        described_class.partially_sign_transaction([other_key], transaction)
      end.to raise_error(RubyKit::SolanaError)
    end

    it 'returns the same transaction when signing again with an identical key' do
      signed  = described_class.partially_sign_transaction([signer.key_pair.signing_key], transaction)
      signed2 = described_class.partially_sign_transaction([signer.key_pair.signing_key], signed)

      expect(signed2.signatures[addr_str]).to eq(signed.signatures[addr_str])
    end
  end

  describe '.sign_transaction' do
    it 'returns a FullySignedTransaction when all slots are filled' do
      fully_signed = described_class.sign_transaction(
        [signer.key_pair.signing_key],
        transaction
      )

      expect(fully_signed).to be_a(RubyKit::Transactions::FullySignedTransaction)
      expect(described_class.fully_signed_transaction?(fully_signed)).to be true
    end
  end

  describe '.fully_signed_transaction? / .assert_fully_signed_transaction!' do
    it 'returns false when any slot is nil' do
      expect(described_class.fully_signed_transaction?(transaction)).to be false
    end

    it 'assert raises SolanaError for an unsigned transaction' do
      expect { described_class.assert_fully_signed_transaction!(transaction) }
        .to raise_error(RubyKit::SolanaError)
    end
  end

  # ── compile_transaction_message without lifetime (#581) ────────────────────

  describe '.compile_transaction_message' do
    it 'compiles without a lifetime constraint (uses 32 zero bytes as blockhash)' do
      msg = RubyKit::TransactionMessages.create_transaction_message(version: :legacy)
      msg = RubyKit::TransactionMessages.set_fee_payer(fee_payer_addr, msg)
      # no lifetime set
      tx = described_class.compile_transaction_message(msg)
      expect(tx).to be_a(RubyKit::Transactions::Transaction)
      # The 32-byte blockhash field starts at byte 3 (header) + account section;
      # just verify compilation succeeds and message_bytes is non-empty.
      expect(tx.message_bytes.bytesize).to be > 32
    end

    it 'compiles with a blockhash lifetime as before' do
      expect(compiled_tx).to be_a(RubyKit::Transactions::Transaction)
    end

    # Before, these silently produced a legacy transaction.
    [2, 3].each do |version|
      it "rejects a version #{version} message" do
        msg = RubyKit::TransactionMessages.create_transaction_message(version: version)
        msg = RubyKit::TransactionMessages.set_fee_payer(fee_payer_addr, msg)

        expect { described_class.compile_transaction_message(msg) }.to raise_error(RubyKit::SolanaError) { |e|
          expect(e.code).to eq(RubyKit::SolanaError::TRANSACTION__VERSION_NUMBER_NOT_SUPPORTED)
          expect(e.context).to eq(unsupported_version: version)
        }
      end
    end

    it 'still compiles a version 0 message to legacy bytes' do
      msg = RubyKit::TransactionMessages.create_transaction_message(version: 0)
      msg = RubyKit::TransactionMessages.set_fee_payer(fee_payer_addr, msg)
      expect(described_class.compile_transaction_message(msg).message_bytes.getbyte(0)).to eq(1)
    end
  end

  describe '.get_transaction_message_size' do
    it 'matches the signed wire size, counting a signature per signer' do
      cosigner = RbNaCl::SigningKey.generate
      meta = RubyKit::Instructions::AccountMeta.new(
        address: RubyKit::Addresses.get_address_from_public_key(cosigner.verify_key),
        role:    RubyKit::Instructions::AccountRole::READONLY_SIGNER
      )
      ix = RubyKit::Instructions::Instruction.new(
        program_address: RubyKit::Addresses.address('11111111111111111111111111111111'),
        accounts: [meta], data: 'hi'
      )
      msg = RubyKit::TransactionMessages.create_transaction_message(version: :legacy)
      msg = RubyKit::TransactionMessages.set_fee_payer(fee_payer_addr, msg)
      msg = RubyKit::TransactionMessages.append_instructions(msg, [ix])

      signed = described_class.sign_transaction(
        [fee_payer_kp, cosigner], described_class.compile_transaction_message(msg)
      )
      size = described_class.get_transaction_message_size(msg)
      expect(size).to eq(described_class.wire_encode_transaction(signed).bytesize)
      expect(size).to eq(signed.message_bytes.bytesize + 1 + (2 * 64))
    end
  end

  # ── SendableTransaction helpers (#482) ────────────────────────────────────

  describe '.within_size_limit?' do
    it 'returns true for a small compiled transaction' do
      expect(described_class.within_size_limit?(compiled_tx)).to be true
    end
  end

  describe '.assert_within_size_limit!' do
    it 'does not raise for a small transaction' do
      expect { described_class.assert_within_size_limit!(compiled_tx) }.not_to raise_error
    end
  end

  describe '.sendable_transaction?' do
    it 'returns false when unsigned' do
      expect(described_class.sendable_transaction?(compiled_tx)).to be false
    end

    it 'returns true when fully signed and within size' do
      signed = described_class.partially_sign_transaction([fee_payer_kp], compiled_tx)
      expect(described_class.sendable_transaction?(signed)).to be true
    end
  end

  describe '.assert_sendable_transaction!' do
    it 'raises when unsigned' do
      expect { described_class.assert_sendable_transaction!(compiled_tx) }
        .to raise_error(RubyKit::SolanaError)
    end

    it 'does not raise when fully signed and within size' do
      signed = described_class.partially_sign_transaction([fee_payer_kp], compiled_tx)
      expect { described_class.assert_sendable_transaction!(signed) }.not_to raise_error
    end
  end

  describe '.get_signature_from_transaction' do
    it 'returns a base58 Signature from the fee payer slot' do
      signed = described_class.partially_sign_transaction(
        [signer.key_pair.signing_key],
        transaction
      )

      result = described_class.get_signature_from_transaction(signed)
      expect(result).to be_a(RubyKit::Keys::Signature)
      expect(RubyKit::Keys.signature?(result.value)).to be true
    end

    it 'raises SolanaError when no signature is present' do
      expect { described_class.get_signature_from_transaction(transaction) }
        .to raise_error(RubyKit::SolanaError)
    end
  end
end
