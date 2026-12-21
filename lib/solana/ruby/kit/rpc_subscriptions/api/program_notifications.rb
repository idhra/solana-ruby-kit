# typed: strict
# frozen_string_literal: true

require_relative 'has_transport'

module Solana::Ruby::Kit
  module RpcSubscriptions
    module Api
      # Subscribe to program account change notifications.
      module ProgramNotifications
        extend T::Sig
        extend T::Helpers

        requires_ancestor { HasTransport }

        sig do
          params(
            program_id:  String,
            commitment:  T.nilable(Symbol),
            encoding:    String,
            filters:     T::Array[T.any(String, T::Hash[String, T.untyped])],
            data_slice:  T.nilable(T::Hash[String, Integer])
          ).returns(Subscription)
        end
        def program_subscribe(program_id, commitment: nil, encoding: 'base64', filters: [], data_slice: nil)
          config = { 'encoding' => encoding }
          config['commitment'] = commitment.to_s if commitment
          config['filters']    = filters unless filters.empty?
          # Available for every encoding except `jsonParsed`.
          config['dataSlice']  = data_slice if data_slice

          sub_id = transport.request('programSubscribe', [program_id, config])
          _build_subscription(sub_id, 'programUnsubscribe')
        end
      end
    end
  end
end
