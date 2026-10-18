# typed: ignore
# frozen_string_literal: true

require 'spec_helper'
require 'webmock/rspec'

RSpec.describe 'RPC transport retries' do
  endpoint = 'https://api.devnet.solana.com'

  let(:sleeps)  { [] }
  let(:sleeper) { ->(seconds) { sleeps << seconds } }
  let(:policy)  { RubyKit::Rpc::RetryPolicy.new }
  let(:transport) do
    RubyKit::Rpc::Transport.new(url: endpoint, retry_policy: policy, sleeper: sleeper)
  end

  def ok(result)
    { status: 200, body: JSON.generate({ 'jsonrpc' => '2.0', 'id' => 1, 'result' => result }) }
  end

  it 'retries a connect error until the request succeeds' do
    stub = stub_request(:post, endpoint)
      .to_raise(Errno::ENETUNREACH).times(2)
      .then.to_return(ok(42))

    expect(transport.request('getSlot')).to eq(42)
    expect(stub).to have_been_requested.times(3)
    expect(sleeps.length).to eq(2)
  end

  it 'does not retry requestAirdrop after an in-flight error' do
    stub = stub_request(:post, endpoint).to_raise(Errno::ECONNRESET)

    expect { transport.request('requestAirdrop', ['addr', 1]) }.to raise_error(Errno::ECONNRESET)
    expect(stub).to have_been_requested.once
    expect(sleeps).to be_empty
  end

  it 'retries requestAirdrop after a connect error' do
    stub = stub_request(:post, endpoint)
      .to_raise(Errno::ENETUNREACH)
      .then.to_return(ok('sig'))

    expect(transport.request('requestAirdrop', ['addr', 1])).to eq('sig')
    expect(stub).to have_been_requested.twice
  end

  it 'retries an idempotent method after a read timeout' do
    stub = stub_request(:post, endpoint)
      .to_raise(Net::ReadTimeout)
      .then.to_return(ok({ 'context' => { 'slot' => 1 }, 'value' => 5 }))

    expect(transport.request('getBalance', ['addr'])['value']).to eq(5)
    expect(stub).to have_been_requested.twice
  end

  it 'waits for the Retry-After header on HTTP 429' do
    stub_request(:post, endpoint)
      .to_return(status: 429, body: 'slow down', headers: { 'Retry-After' => '2' })
      .then.to_return(ok(1))

    expect(transport.request('getSlot')).to eq(1)
    expect(sleeps).to eq([2.0])
  end

  it 'caps Retry-After at max_delay' do
    stub_request(:post, endpoint)
      .to_return(status: 503, headers: { 'Retry-After' => '120' })
      .then.to_return(ok(1))

    transport.request('getSlot')
    expect(sleeps).to eq([8.0])
  end

  it 'does not retry requestAirdrop on HTTP 503' do
    stub = stub_request(:post, endpoint).to_return(status: 503)

    expect { transport.request('requestAirdrop', ['addr', 1]) }
      .to raise_error(RubyKit::Rpc::HttpTransportError, /503/)
    expect(stub).to have_been_requested.once
  end

  it 'does not retry a non-retryable HTTP status' do
    stub = stub_request(:post, endpoint).to_return(status: 400)

    expect { transport.request('getSlot') }.to raise_error(RubyKit::Rpc::HttpTransportError, /400/)
    expect(stub).to have_been_requested.once
  end

  it 're-raises the original error once max_attempts is exhausted' do
    stub = stub_request(:post, endpoint).to_raise(Errno::ECONNREFUSED)

    expect { transport.request('getSlot') }.to raise_error(Errno::ECONNREFUSED)
    expect(stub).to have_been_requested.times(5)
    expect(sleeps.length).to eq(4)
  end

  it 'sends the same payload and JSON-RPC id on every attempt' do
    bodies = []
    stub_request(:post, endpoint)
      .with { |req| bodies << req.body }
      .to_raise(Errno::ENETUNREACH).times(2)
      .then.to_return(ok(1))

    transport.request('sendTransaction', ['base64tx', { 'encoding' => 'base64' }])

    expect(bodies.length).to eq(3)
    expect(bodies.uniq.length).to eq(1)
    expect(JSON.parse(bodies.first)['id']).to eq(1)
  end

  it 'resets the connection after a socket error and opens a fresh one per attempt' do
    stub_request(:post, endpoint)
      .to_raise(Errno::ECONNRESET).times(2)
      .then.to_return(ok(1))

    expect(transport).to receive(:reset_connection).twice.and_call_original
    expect(Net::HTTP).to receive(:new).exactly(3).times.and_call_original

    transport.request('getSlot')
  end

  context 'with RetryPolicy.none' do
    let(:policy) { RubyKit::Rpc::RetryPolicy.none }

    it 'does not retry' do
      stub = stub_request(:post, endpoint).to_raise(Errno::ENETUNREACH)

      expect { transport.request('getSlot') }.to raise_error(Errno::ENETUNREACH)
      expect(stub).to have_been_requested.once
      expect(sleeps).to be_empty
    end
  end

  it 'does not retry a JSON-RPC error response' do
    stub = stub_request(:post, endpoint).to_return(
      status: 200,
      body:   JSON.generate({ 'jsonrpc' => '2.0', 'id' => 1,
                              'error' => { 'code' => -32_005, 'message' => 'Node is behind' } })
    )

    expect { transport.request('getSlot') }.to raise_error(RubyKit::Rpc::RpcError, /Node is behind/)
    expect(stub).to have_been_requested.once
  end

  context 'with an on_retry callback' do
    let(:events) { [] }
    let(:policy) do
      RubyKit::Rpc::RetryPolicy.new(on_retry: ->(method, attempt, error, wait) { events << [method, attempt, error.class, wait] })
    end

    it 'reports each retry before sleeping' do
      stub_request(:post, endpoint)
        .to_raise(SocketError).times(2)
        .then.to_return(ok(1))

      transport.request('getSlot')

      expect(events.map { |e| e[0..2] }).to eq([['getSlot', 1, SocketError], ['getSlot', 2, SocketError]])
      expect(events.map(&:last)).to eq(sleeps)
    end
  end

  it 'retries through the Client by default' do
    client = RubyKit::Rpc::Client.new(endpoint, sleeper: sleeper)
    stub_request(:post, endpoint).to_raise(Errno::EHOSTUNREACH).then.to_return(ok(7))

    expect(client.get_slot).to eq(7)
  end

  describe RubyKit::Rpc::RetryPolicy do
    # A real Random (the sig rejects doubles) that always draws `value`.
    def fixed_random(value)
      Class.new(Random) { define_method(:rand) { |*| value } }.new
    end

    it 'uses full-jitter exponential backoff capped at max_delay' do
      p = described_class.new(base_delay: 0.25, max_delay: 8.0, random: fixed_random(1.0))

      expect((1..7).map { |n| p.delay(n) }).to eq([0.25, 0.5, 1.0, 2.0, 4.0, 8.0, 8.0])
    end

    it 'scales the backoff by the random draw' do
      p = described_class.new(random: fixed_random(0.5))
      expect(p.delay(3)).to eq(0.5)
    end

    it 'accepts an HTTP-date Retry-After' do
      p = described_class.new
      expect(p.delay(1, retry_after: (Time.now + 3).httpdate)).to be_within(1.1).of(3.0)
    end

    it 'falls back to backoff for an unparseable Retry-After' do
      p = described_class.new(random: fixed_random(1.0))
      expect(p.delay(1, retry_after: 'soon')).to eq(0.25)
    end

    it 'rejects max_attempts below 1' do
      expect { described_class.new(max_attempts: 0) }.to raise_error(ArgumentError)
    end
  end
end
