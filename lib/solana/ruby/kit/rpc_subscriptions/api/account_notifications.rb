# typed: strict
# frozen_string_literal: true

require_relative 'has_transport'

module Solana::Ruby::Kit
  module RpcSubscriptions
    module Api
      # Subscribe to account change notifications.
      # Mirrors TypeScript's AccountNotificationsApi.accountSubscribe.
      module AccountNotifications
        extend T::Sig
        extend T::Helpers

        requires_ancestor { HasTransport }

        sig do
          params(
            pubkey:     String,
            commitment: T.nilable(Symbol),
            encoding:   String,
            data_slice: T.nilable(T::Hash[String, Integer])
          ).returns(Subscription)
        end
        def account_subscribe(pubkey, commitment: nil, encoding: 'base64', data_slice: nil)
          config = { 'encoding' => encoding }
          config['commitment'] = commitment.to_s if commitment
          # Available for every encoding except `jsonParsed`.
          config['dataSlice']  = data_slice if data_slice

          sub_id = transport.request('accountSubscribe', [pubkey, config])
          _build_subscription(sub_id, 'accountUnsubscribe')
        end
      end
    end
  end
end
