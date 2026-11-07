# typed: ignore
# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'RubyKit::SolanaError.simulation_error?' do
  subject(:guard) { RubyKit::SolanaError.method(:simulation_error?) }

  %i[
    TRANSACTIONS__SEND_TRANSACTION_PREFLIGHT_FAILURE
    TRANSACTION__FAILED_WHEN_SIMULATING_TO_ESTIMATE_COMPUTE_LIMIT
    TRANSACTION__FAILED_WHEN_SIMULATING_TO_ESTIMATE_RESOURCE_LIMITS
  ].each do |name|
    it "is true for #{name}" do
      expect(guard.call(RubyKit::SolanaError.new(RubyKit::SolanaError.const_get(name), { logs: [], message: 'x' }))).to be true
    end
  end

  it 'is true for the RpcError a failed sendTransaction preflight raises' do
    expect(guard.call(RubyKit::Rpc::RpcError.new(-32_002, 'preflight', { 'logs' => [] }))).to be true
  end

  it 'is false for other RpcErrors' do
    expect(guard.call(RubyKit::Rpc::RpcError.new(-32_601, 'method not found'))).to be false
  end

  it 'is false for other SolanaErrors' do
    expect(guard.call(RubyKit::SolanaError.new(RubyKit::SolanaError::TRANSACTION__FAILED_TO_ESTIMATE_COMPUTE_LIMIT))).to be false
  end

  it 'is false for anything else' do
    [StandardError.new('x'), nil, 'error'].each { |value| expect(guard.call(value)).to be false }
  end
end
