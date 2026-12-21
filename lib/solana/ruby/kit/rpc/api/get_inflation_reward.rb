# typed: strict
# frozen_string_literal: true

require_relative 'has_transport'

module Solana::Ruby::Kit
  module Rpc
    module Api
      # Struct for a single entry in the getInflationReward response.
      # nil entries indicate the address was not found or had no reward.
      InflationReward = T.let(
        Struct.new(
          :amount,         # Integer (Lamports) — reward credited
          :commission,     # Integer, nilable — vote account commission at reward time;
                           #   null once the vote account reports commission through
                           #   getVoteAccounts' inflationRewardsCommissionBps instead
          :effective_slot, # Integer — slot in which rewards were delivered
          :epoch,          # Integer — epoch for which reward occurred
          :post_balance,   # Integer (Lamports) — post-reward account balance
          :commission_bps, # Integer, nilable — vote account commission in basis points when
                           #   the reward was credited (SIMD-0291); nil when the RPC omits it
          :block_reward_amount, # Integer (Lamports), nilable — block revenue (SIMD-0123) part
                                #   of +amount+; inflation alone is amount - block_reward_amount.
                                #   nil when not enabled in the epoch or on nodes before Agave 4.5
          keyword_init: true
        ),
        T.untyped
      )

      # Returns the inflation/staking reward for a list of addresses for an epoch.
      # Mirrors TypeScript's GetInflationRewardApi.getInflationReward.
      module GetInflationReward
        extend T::Sig
        extend T::Helpers

        requires_ancestor { HasTransport }

        sig do
          params(
            addresses:        T::Array[T.untyped],
            commitment:       T.nilable(Symbol),
            epoch:            T.nilable(Integer),
            min_context_slot: T.nilable(Integer)
          ).returns(T::Array[T.untyped])
        end
        def get_inflation_reward(addresses, commitment: nil, epoch: nil, min_context_slot: nil)
          addr_strings = addresses.map { |a| a.respond_to?(:value) ? a.value : a.to_s }
          config = {}
          config['commitment']      = commitment.to_s if commitment
          config['epoch']           = epoch           if epoch
          config['minContextSlot']  = min_context_slot if min_context_slot

          params = config.empty? ? [addr_strings] : [addr_strings, config]
          raw_list = transport.request('getInflationReward', params)

          raw_list.map do |entry|
            next nil if entry.nil?

            InflationReward.new(
              amount:         Kernel.Integer(entry['amount']),
              commission:     entry['commission'] ? Kernel.Integer(entry['commission']) : nil,
              effective_slot: Kernel.Integer(entry['effectiveSlot']),
              epoch:          Kernel.Integer(entry['epoch']),
              post_balance:   Kernel.Integer(entry['postBalance']),
              commission_bps: entry['commissionBps'].nil? ? nil : Kernel.Integer(entry['commissionBps']),
              block_reward_amount: entry['blockRewardAmount'].nil? ? nil : Kernel.Integer(entry['blockRewardAmount'])
            )
          end
        end
      end
    end
  end
end
