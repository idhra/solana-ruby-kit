# typed: strict
# frozen_string_literal: true

require_relative 'has_transport'

module Solana::Ruby::Kit
  module Rpc
    module Api
      # Fetch all accounts owned by a program.
      # Mirrors TypeScript's GetProgramAccountsApi.getProgramAccounts.
      #
      # Returns an Array of { pubkey:, account: AccountInfoWithBase64Data }.
      #
      # +filters+ are sent as given. Each is one of:
      #   { 'dataSize' => 165 }
      #   { 'memcmp' => { 'offset' => 0, 'bytes' => '<base58>' } }      # 'encoding' defaults to base58
      #   { 'memcmp' => { 'offset' => 0, 'bytes' => '<b64>', 'encoding' => 'base64' } }
      #   { 'memcmp' => { 'offset' => 0, 'bytes' => [1, 2, 3] } }        # raw byte values, no 'encoding'
      #   'tokenAccountState'  # only initialized SPL Token / Token-2022 token accounts
      # A raw-bytes filter must be an Array of Integers: a binary String would be
      # sent as a JSON string and read as base58. Use +str.bytes+ to convert.
      module GetProgramAccounts
        extend T::Sig
        extend T::Helpers

        requires_ancestor { HasTransport }

        sig do
          params(
            program_id:       String,
            encoding:         String,
            filters:          T::Array[T.any(String, T::Hash[String, T.untyped])],
            commitment:       T.nilable(Symbol),
            min_context_slot: T.nilable(Integer),
            with_context:     T::Boolean,
            data_slice:       T.nilable(T::Hash[String, Integer]),
            sort_results:     T.nilable(T::Boolean)
          ).returns(T.untyped)
        end
        def get_program_accounts(
          program_id,
          encoding:         'base64',
          filters:          [],
          commitment:       nil,
          min_context_slot: nil,
          with_context:     false,
          data_slice:       nil,
          sort_results:     nil
        )
          config = { 'encoding' => encoding, 'withContext' => with_context }
          config['filters']        = filters        unless filters.empty?
          config['commitment']     = commitment.to_s if commitment
          config['minContextSlot'] = min_context_slot if min_context_slot
          config['dataSlice']      = data_slice if data_slice
          # `false` lets the server skip sorting by pubkey (server default: true).
          config['sortResults']    = sort_results unless sort_results.nil?

          result = transport.request('getProgramAccounts', [program_id, config])

          # withContext wraps result in {context:, value:}
          accounts = with_context ? result['value'] : result

          Kernel.Array(accounts).map do |item|
            account_raw = item['account']
            {
              pubkey:  item['pubkey'],
              account: RpcTypes::AccountInfoWithBase64Data.new(
                executable: account_raw['executable'],
                lamports:   Kernel.Integer(account_raw['lamports']),
                owner:      account_raw['owner'],
                space:      Kernel.Integer(account_raw.fetch('space', 0)),
                rent_epoch: Kernel.Integer(account_raw.fetch('rentEpoch', 0)),
                data:       Kernel.Array(account_raw['data'])
              )
            }
          end
        end
      end
    end
  end
end
