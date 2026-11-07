# typed: ignore
# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyKit::RpcSubscriptions::Transport do
  # Stands in for the WebSocket: answers each request with `reply`.
  let(:socket_class) do
    Class.new do
      attr_writer :reply

      def initialize = @handlers = {}
      def on(event, &block) = @handlers[event] = block
      def fire(event, *args) = @handlers.fetch(event).call(*args)
      def close; end

      def send(payload)
        id = JSON.parse(payload)['id']
        message = Struct.new(:type, :data).new(:text, JSON.generate({ 'jsonrpc' => '2.0', 'id' => id }.merge(@reply)))
        Thread.new { fire(:message, message) }
      end
    end
  end
  let(:socket) { socket_class.new }
  let(:transport) { described_class.new(url: 'wss://rpc.example.com') }

  before do
    allow(WebSocket::Client::Simple).to receive(:connect).and_return(socket)
    transport
    socket.fire(:open)
  end

  around { |example| Timeout.timeout(5) { example.run } }

  it 'returns the result of a successful request' do
    socket.reply = { 'result' => 42 }
    expect(transport.request('accountSubscribe')).to eq(42)
  end

  it 'raises RpcError carrying the code, message and data of a JSON-RPC error' do
    socket.reply = { 'error' => { 'code' => -32_602, 'message' => 'Invalid params', 'data' => { 'why' => 'x' } } }

    expect { transport.request('accountSubscribe') }.to raise_error(RubyKit::Rpc::RpcError) { |e|
      expect(e.code).to eq(-32_602)
      expect(e.message).to eq('JSON-RPC error -32602: Invalid params')
      expect(e.data).to eq('why' => 'x')
    }
  end
end
