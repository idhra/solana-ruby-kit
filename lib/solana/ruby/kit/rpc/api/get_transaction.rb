# typed: strict
# frozen_string_literal: true

require_relative 'has_transport'

module Solana::Ruby::Kit
  module Rpc
    module Api
      # Fetch a confirmed transaction.
      # Mirrors TypeScript's GetTransactionApi.getTransaction.
      # Returns the raw JSON hash (nil if not found / not yet confirmed).
      module GetTransaction
        extend T::Sig
        extend T::Helpers

        requires_ancestor { HasTransport }

        sig do
          params(
            signature:                          String,
            encoding:                           String,
            commitment:                         T.nilable(Symbol),
            max_supported_transaction_version:  T.nilable(Integer),
            instruction_data_encoding:          T.nilable(String)
          ).returns(T.nilable(T::Hash[String, T.untyped]))
        end
        def get_transaction(
          signature,
          encoding:                          'json',
          commitment:                        nil,
          max_supported_transaction_version: nil,
          instruction_data_encoding:         nil
        )
          config = { 'encoding' => encoding }
          config['commitment'] = commitment.to_s if commitment
          config['maxSupportedTransactionVersion'] = max_supported_transaction_version if max_supported_transaction_version
          # 'base58' (server default) or 'base64'. For `json` / `jsonParsed` only:
          # raw instruction data then arrives as a `[data, 'base64']` tuple, which
          # TransactionIntrospection decodes. Ignored for binary encodings.
          config['instructionDataEncoding'] = instruction_data_encoding if instruction_data_encoding

          transport.request('getTransaction', [signature, config])
        end
      end
    end
  end
end
