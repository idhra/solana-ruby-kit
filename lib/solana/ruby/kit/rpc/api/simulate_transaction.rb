# typed: strict
# frozen_string_literal: true

require_relative 'has_transport'

module Solana::Ruby::Kit
  module Rpc
    module Api
      # Simulate a transaction without broadcasting it.
      # Mirrors TypeScript's SimulateTransactionApi.simulateTransaction.
      # Returns an RpcContextualValue whose value is the simulation result hash.
      #
      # +inner_instructions_encoding+ is `'json'` (compiled form) or `'jsonParsed'`, and has
      # no effect unless +inner_instructions+ is true. Servers older than Agave 4.5 ignore
      # it and always return `'jsonParsed'`, so callers must handle either shape.
      module SimulateTransaction
        extend T::Sig
        extend T::Helpers

        requires_ancestor { HasTransport }

        sig do
          params(
            encoded_transaction: String,
            encoding:            String,
            commitment:          T.nilable(Symbol),
            sig_verify:          T::Boolean,
            replace_recent_blockhash: T::Boolean,
            accounts:            T.nilable(T::Hash[String, T.untyped]),
            min_context_slot:    T.nilable(Integer),
            inner_instructions:  T::Boolean,
            inner_instructions_encoding: T.nilable(String)
          ).returns(RpcTypes::RpcContextualValue)
        end
        def simulate_transaction(
          encoded_transaction,
          encoding:                 'base64',
          commitment:               nil,
          sig_verify:               false,
          replace_recent_blockhash: false,
          accounts:                 nil,
          min_context_slot:         nil,
          inner_instructions:       false,
          inner_instructions_encoding: nil
        )
          config = {
            'encoding'              => encoding,
            'sigVerify'             => sig_verify,
            'replaceRecentBlockhash' => replace_recent_blockhash
          }
          config['commitment'] = commitment.to_s if commitment
          config['accounts']   = accounts if accounts
          config['minContextSlot']            = min_context_slot if min_context_slot
          config['innerInstructions']         = true if inner_instructions
          config['innerInstructionsEncoding'] = inner_instructions_encoding if inner_instructions_encoding

          result = transport.request('simulateTransaction', [encoded_transaction, config])
          slot   = Kernel.Integer(result['context']['slot'])

          RpcTypes::RpcContextualValue.new(slot: slot, value: result['value'])
        end
      end
    end
  end
end
