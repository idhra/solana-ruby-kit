# typed: ignore
# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyKit::Keys do
  let(:key_pair)   { RubyKit::Keys.generate_key_pair }
  let(:message)    { RbNaCl::Random.random_bytes(64) }

  describe '.sign_bytes' do
    it 'returns a SignatureBytes of exactly 64 bytes' do
      sig = described_class.sign_bytes(key_pair.signing_key, message)

      expect(sig).to be_a(RubyKit::Keys::SignatureBytes)
      expect(sig.bytesize).to eq(64)
    end

    it 'produces different signatures for different messages' do
      s1 = described_class.sign_bytes(key_pair.signing_key, 'message_a')
      s2 = described_class.sign_bytes(key_pair.signing_key, 'message_b')

      expect(s1.value).not_to eq(s2.value)
    end
  end

  describe '.verify_signature' do
    it 'returns true for a valid signature' do
      sig = described_class.sign_bytes(key_pair.signing_key, message)
      expect(described_class.verify_signature(key_pair.verify_key, sig, message)).to be true
    end

    it 'returns false when the message has been tampered with' do
      sig     = described_class.sign_bytes(key_pair.signing_key, message)
      tampered = message[0..-2] + (message[-1].ord ^ 0xff).chr

      expect(described_class.verify_signature(key_pair.verify_key, sig, tampered)).to be false
    end

    it 'returns false when verified against the wrong public key' do
      sig      = described_class.sign_bytes(key_pair.signing_key, message)
      other_kp = RubyKit::Keys.generate_key_pair

      expect(described_class.verify_signature(other_kp.verify_key, sig, message)).to be false
    end

    it 'raises when supplied a signing key instead of a verify key' do
      sig = described_class.sign_bytes(key_pair.signing_key, message)
      expect { described_class.verify_signature(key_pair.signing_key, sig, message) }.to raise_error(RubyKit::SolanaError) { |e|
        expect(e.code).to eq(RubyKit::SolanaError::KEYS__VERIFICATION_REQUIRES_EXTRACTABLE_PUBLIC_KEY)
      }
    end

    it 'returns false without consulting RbNaCl when R is of small order' do
      # `R` = the identity point, `S = 0`
      sig = RubyKit::Keys::SignatureBytes.new(("\x01" + ("\x00" * 63)).b)
      expect(key_pair.verify_key).not_to receive(:verify)
      expect(described_class.verify_signature(key_pair.verify_key, sig, message)).to be false
    end

    it 'returns false for a forged signature for a public key of small order' do
      # The identity point; `[S]B = R + [k]A` holds for any message when `R = [S]B`.
      small_order_key = RbNaCl::VerifyKey.new(("\x01" + ("\x00" * 31)).b)
      # `R = B` (the base point), `S = 1`
      forged = ("\x58" + ("\x66" * 31) + "\x01" + ("\x00" * 31)).b
      expect(small_order_key).not_to receive(:verify)
      result = described_class.verify_signature(small_order_key, RubyKit::Keys::SignatureBytes.new(forged), message)
      expect(result).to be false
    end
  end

  describe RubyKit::Keys::SmallOrder do
    [
      # The canonical encodings of the 8 small-order points.
      '0100000000000000000000000000000000000000000000000000000000000000',
      'ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f',
      '0000000000000000000000000000000000000000000000000000000000000000',
      '0000000000000000000000000000000000000000000000000000000000000080',
      '26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc05',
      '26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc85',
      'c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac037a',
      'c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac03fa',
      # Non-canonical encodings of small-order points.
      '0100000000000000000000000000000000000000000000000000000000000080', # Identity, x sign bit set
      'ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff', # Order 2, x sign bit set
      'edffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f', # y = p
      'edffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff', # y = p, x sign bit set
      'eeffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f', # y = p + 1
      'eeffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff'  # y = p + 1, x sign bit set
    ].each do |hex|
      it "returns true for #{hex}" do
        expect(described_class.small_order_point_encoding?([hex].pack('H*'))).to be true
      end
    end

    [
      '5866666666666666666666666666666666666666666666666666666666666666', # The base point
      '1d0e93864dcc815fc3f286180911d00a3fd206de31a1c94287cb43f05fc9f2b5'  # An ordinary public key
    ].each do |hex|
      it "returns false for #{hex}" do
        expect(described_class.small_order_point_encoding?([hex].pack('H*'))).to be false
      end
    end

    it 'returns false for inputs that are not 32 bytes long' do
      expect(described_class.small_order_point_encoding?("\x00".b * 31)).to be false
      expect(described_class.small_order_point_encoding?("\x00".b * 33)).to be false
    end
  end

  describe '.signature? / .assert_signature! / .signature' do
    let(:valid_sig_bytes) { described_class.sign_bytes(key_pair.signing_key, message) }
    let(:valid_sig_str)   { described_class.encode_signature(valid_sig_bytes).value }

    it 'signature? returns true for a valid base58-encoded signature string' do
      expect(described_class.signature?(valid_sig_str)).to be true
    end

    it 'signature? returns false for a string that is too short' do
      expect(described_class.signature?('abc')).to be false
    end

    it 'assert_signature! does not raise for a valid signature string' do
      expect { described_class.assert_signature!(valid_sig_str) }.not_to raise_error
    end

    it 'assert_signature! raises SolanaError for an invalid string' do
      expect { described_class.assert_signature!('too_short') }
        .to raise_error(RubyKit::SolanaError)
    end

    it 'signature() returns a Signature value object' do
      sig = described_class.signature(valid_sig_str)
      expect(sig).to be_a(RubyKit::Keys::Signature)
      expect(sig.value).to eq(valid_sig_str)
    end
  end

  describe '.signature_bytes? / .assert_signature_bytes! / .signature_bytes' do
    let(:raw_64) { described_class.sign_bytes(key_pair.signing_key, message).value }

    it 'signature_bytes? returns true for exactly 64 bytes' do
      expect(described_class.signature_bytes?(raw_64)).to be true
    end

    it 'signature_bytes? returns false for 63 bytes' do
      expect(described_class.signature_bytes?(raw_64[0..62])).to be false
    end

    it 'signature_bytes() wraps raw bytes in a SignatureBytes object' do
      sb = described_class.signature_bytes(raw_64)
      expect(sb).to be_a(RubyKit::Keys::SignatureBytes)
    end

    it 'assert_signature_bytes! raises for wrong length' do
      expect { described_class.assert_signature_bytes!('short') }
        .to raise_error(RubyKit::SolanaError)
    end
  end

  describe 'encode / decode round-trip' do
    it 'encodes SignatureBytes to base58 and decodes back to the same bytes' do
      sig_bytes = described_class.sign_bytes(key_pair.signing_key, message)
      encoded   = described_class.encode_signature(sig_bytes)
      decoded   = described_class.decode_signature(encoded)

      expect(decoded.value).to eq(sig_bytes.value)
    end
  end
end
