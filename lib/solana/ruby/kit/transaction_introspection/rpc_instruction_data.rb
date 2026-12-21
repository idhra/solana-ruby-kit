# typed: strict
# frozen_string_literal: true

require 'base64'
require_relative '../encoding/base58'

module Solana::Ruby::Kit
  module TransactionIntrospection
    extend T::Sig

    extend self

    # Decodes the raw `data` of an instruction in a `json` / `jsonParsed`
    # RPC response into binary bytes, or +nil+ when there is none.
    #
    # By default the RPC sends `data` as a base58 String. Requesting
    # `instruction_data_encoding: 'base64'` (getTransaction / getBlock, on
    # servers that support it) sends a `[data, 'base64']` tuple instead.
    sig { params(raw: T.untyped).returns(T.nilable(String)) }
    def decode_rpc_instruction_data(raw)
      text, encoding = raw.is_a?(Array) ? raw : [raw, 'base58']
      return nil if text.nil? || text.empty?

      case encoding
      when 'base58' then Encoding::Base58.decode(text)
      when 'base64' then Base64.strict_decode64(text).b
      else Kernel.raise ArgumentError, "unsupported instruction data encoding: #{encoding.inspect}"
      end
    end
  end
end
