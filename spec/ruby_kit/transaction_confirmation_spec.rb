# typed: ignore
# frozen_string_literal: true

require 'spec_helper'
require 'webmock/rspec'

RSpec.describe RubyKit::TransactionConfirmation do
  ENDPOINT2 = 'https://api.devnet.solana.com'
  let(:rpc)  { RubyKit::Rpc::Client.new(ENDPOINT2) }
  let(:sig)  { '5KtPn3DXXzHkb7VAVHZGwXJQqww39ASnkLqcZ5einu8D' }

  def stub_signature_status(status_payload)
    stub_request(:post, ENDPOINT2)
      .with(body: hash_including('method' => 'getSignatureStatuses'))
      .to_return(
        status:  200,
        body:    JSON.generate({
          'jsonrpc' => '2.0', 'id' => 1,
          'result'  => {
            'context' => { 'slot' => 100 },
            'value'   => [status_payload]
          }
        }),
        headers: { 'Content-Type' => 'application/json' }
      )
  end

  describe '.wait_for_confirmation' do
    it 'returns the status when already confirmed' do
      stub_signature_status({
        'slot'               => 50,
        'confirmations'      => 10,
        'err'                => nil,
        'confirmationStatus' => 'confirmed'
      })

      status = described_class.wait_for_confirmation(rpc, sig, commitment: :confirmed, timeout_secs: 5)
      expect(status).not_to be_nil
    end

    it 'raises Timeout::Error if deadline exceeded with nil status' do
      stub_request(:post, ENDPOINT2)
        .with(body: hash_including('method' => 'getSignatureStatuses'))
        .to_return(
          status:  200,
          body:    JSON.generate({ 'jsonrpc' => '2.0', 'id' => 1,
                                   'result'  => { 'context' => { 'slot' => 1 }, 'value' => [nil] } }),
          headers: { 'Content-Type' => 'application/json' }
        )

      expect do
        described_class.wait_for_confirmation(rpc, sig, commitment: :confirmed, timeout_secs: 1, poll_interval: 0.1)
      end.to raise_error(Timeout::Error)
    end

    it 'raises SolanaError when transaction failed' do
      stub_signature_status({
        'slot'               => 50,
        'confirmations'      => 0,
        'err'                => { 'InstructionError' => [0, 'Custom'] },
        'confirmationStatus' => 'confirmed'
      })

      expect do
        described_class.wait_for_confirmation(rpc, sig, commitment: :confirmed, timeout_secs: 5)
      end.to raise_error(RubyKit::SolanaError)
    end
  end

  # kit c9090a8e: a transaction that lands in the last block its blockhash is
  # valid for can be seen as expired before its status shows. The block height
  # check must look the signature up before reporting expiry, or a documented
  # retry would send the transaction twice.
  describe '.wait_for_blockheight_lifetime' do
    def status(confirmation, err: nil)
      RubyKit::Rpc::Api::SignatureStatus.new(slot: 50, confirmations: 0, err: err, confirmation_status: confirmation)
    end

    def statuses(*values)
      values.map { |v| RubyKit::RpcTypes::RpcContextualValue.new(slot: 100, value: [v]) }
    end

    def wait
      described_class.wait_for_blockheight_lifetime(rpc, sig, last_valid_block_height: 10, poll_interval: 0.0)
    end

    it 'returns the status when the transaction landed in the last valid block' do
      allow(rpc).to receive(:get_block_height).and_return(11)
      allow(rpc).to receive(:get_signature_statuses).and_return(*statuses(status(:confirmed)))
      expect(wait.confirmation_status).to eq(:confirmed)
    end

    it 'raises the transaction error when the landed transaction failed' do
      allow(rpc).to receive(:get_block_height).and_return(11)
      allow(rpc).to receive(:get_signature_statuses)
        .and_return(*statuses(status(:confirmed, err: { 'InstructionError' => [0, 'Custom'] })))
      expect { wait }.to raise_error(RubyKit::SolanaError)
    end

    it 'keeps polling a landed transaction below the requested commitment' do
      allow(rpc).to receive(:get_block_height).and_return(11)
      allow(rpc).to receive(:get_signature_statuses)
        .and_return(*statuses(status(:processed), status(:processed), status(:confirmed)))
      expect(wait.confirmation_status).to eq(:confirmed)
      # Once it is known to have landed, the expired block height is not re-checked.
      expect(rpc).to have_received(:get_block_height).once
    end

    it 'reports expiry when the transaction never landed' do
      allow(rpc).to receive(:get_block_height).and_return(11)
      allow(rpc).to receive(:get_signature_statuses).and_return(*statuses(nil))
      expect { wait }.to raise_error(Timeout::Error, /lifetime expired/)
    end

    it 'reports expiry when the status lookup fails' do
      allow(rpc).to receive(:get_block_height).and_return(11)
      allow(rpc).to receive(:get_signature_statuses).and_raise(RubyKit::Rpc::RpcError.new(-32_000, 'boom'))
      expect { wait }.to raise_error(Timeout::Error, /lifetime expired/)
    end
  end
end
