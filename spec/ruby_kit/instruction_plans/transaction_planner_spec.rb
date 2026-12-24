# typed: ignore
# frozen_string_literal: true

require 'spec_helper'

RSpec.describe RubyKit::InstructionPlans do
  let(:system_program) { RubyKit::Addresses.address('11111111111111111111111111111111') }
  let(:fee_payer_kp) { RbNaCl::SigningKey.generate }
  let(:fee_payer) { RubyKit::Addresses.get_address_from_public_key(fee_payer_kp.verify_key) }
  let(:blockhash_constraint) do
    RubyKit::TransactionMessages::BlockhashLifetimeConstraint.new(
      blockhash: '4PZNQ5MjgFMRSAEKFbMrgCkKAJAV2VEDiJFy1JoqyN3f',
      last_valid_block_height: 9999
    )
  end
  let(:create_transaction_message) do
    -> {
      RubyKit::TransactionMessages.create_transaction_message(version: :legacy)
        .then { |m| RubyKit::TransactionMessages.set_fee_payer(fee_payer, m) }
        .then { |m| RubyKit::TransactionMessages.set_blockhash_lifetime(blockhash_constraint, m) }
    }
  end
  let(:dummy_instruction) do
    RubyKit::Instructions::Instruction.new(
      program_address: system_program,
      accounts:        [],
      data:            ''
    )
  end

  def instructions(count)
    Array.new(count) { dummy_instruction }
  end

  describe '.create_transaction_planner' do
    it 'packs instructions under the default 16-per-transaction cap into a single message' do
      planner = described_class.create_transaction_planner(create_transaction_message: create_transaction_message)
      plan    = planner.call(described_class.sequential_instruction_plan(instructions(16)))

      expect(plan.kind).to eq(:single)
      expect(plan.message.instructions.length).to eq(16)
    end

    it 'splits across transactions once the default 16-per-transaction cap is exceeded' do
      planner = described_class.create_transaction_planner(create_transaction_message: create_transaction_message)
      plan    = planner.call(described_class.sequential_instruction_plan(instructions(17)))

      expect(plan.kind).to eq(:sequential)
      expect(plan.plans.map { |p| p.message.instructions.length }).to eq([16, 1])
    end

    it 'honors a configured max_instructions_per_transaction' do
      planner = described_class.create_transaction_planner(
        create_transaction_message: create_transaction_message,
        max_instructions_per_transaction: 2
      )
      plan = planner.call(described_class.sequential_instruction_plan(instructions(5)))

      expect(plan.kind).to eq(:sequential)
      expect(plan.plans.map { |p| p.message.instructions.length }).to eq([2, 2, 1])
    end

    it 'lets a per-call max_instructions_per_transaction override the config default' do
      planner = described_class.create_transaction_planner(
        create_transaction_message: create_transaction_message,
        max_instructions_per_transaction: 2
      )
      plan = planner.call(
        described_class.sequential_instruction_plan(instructions(3)),
        max_instructions_per_transaction: 3
      )

      expect(plan.kind).to eq(:single)
      expect(plan.message.instructions.length).to eq(3)
    end

    it 'caps a message packer plan at the configured max_instructions_per_transaction' do
      planner = described_class.create_transaction_planner(
        create_transaction_message: create_transaction_message,
        max_instructions_per_transaction: 3
      )
      packer_plan = described_class.get_message_packer_instruction_plan_from_instructions(instructions(7))
      plan        = planner.call(packer_plan)

      expect(plan.kind).to eq(:sequential)
      expect(plan.plans.map { |p| p.message.instructions.length }).to eq([3, 3, 1])
    end

    it 'raises for a zero max_instructions_per_transaction' do
      planner = described_class.create_transaction_planner(
        create_transaction_message: create_transaction_message,
        max_instructions_per_transaction: 0
      )

      expect { planner.call(described_class.sequential_instruction_plan(instructions(1))) }
        .to raise_error(RubyKit::SolanaError) { |e|
          expect(e.code).to eq(RubyKit::SolanaError::INSTRUCTION_PLANS__INVALID_MAX_INSTRUCTIONS_PER_TRANSACTION)
        }
    end

    it 'raises for a max_instructions_per_transaction above the 64-instruction transaction format limit' do
      planner = described_class.create_transaction_planner(
        create_transaction_message: create_transaction_message,
        max_instructions_per_transaction: 65
      )

      expect { planner.call(described_class.sequential_instruction_plan(instructions(1))) }
        .to raise_error(RubyKit::SolanaError) { |e|
          expect(e.code).to eq(RubyKit::SolanaError::INSTRUCTION_PLANS__INVALID_MAX_INSTRUCTIONS_PER_TRANSACTION)
        }
    end
  end

  # The planner used to size messages without their signatures, so plans near the
  # limit compiled to transactions over 1232 bytes.
  describe 'transaction size limit' do
    let(:planner) { described_class.create_transaction_planner(create_transaction_message: create_transaction_message) }

    def data_instruction(bytes)
      RubyKit::Instructions::Instruction.new(program_address: system_program, accounts: [], data: 'x' * bytes)
    end

    def wire_size(message)
      txs = RubyKit::Transactions
      txs.wire_encode_transaction(txs.compile_transaction_message(message)).bytesize
    end

    # Wire bytes left for data once an instruction with a 2-byte data length is added.
    let(:largest_data) do
      with_ix = RubyKit::TransactionMessages.append_instructions(create_transaction_message.call, [data_instruction(200)])
      1232 - wire_size(with_ix) + 200
    end

    it 'accepts an instruction that exactly fills the transaction' do
      plan = planner.call(described_class.single_instruction_plan(data_instruction(largest_data)))
      expect(wire_size(plan.message)).to eq(1232)
    end

    it 'rejects an instruction one byte larger' do
      expect { planner.call(described_class.single_instruction_plan(data_instruction(largest_data + 1))) }
        .to raise_error(RubyKit::SolanaError) { |e|
          expect(e.code).to eq(RubyKit::SolanaError::INSTRUCTION_PLANS__MESSAGE_CANNOT_ACCOMMODATE_PLAN)
        }
    end

    it 'keeps every transaction from a linear message packer within the limit' do
      packer = described_class.get_linear_message_packer_instruction_plan(
        total_length: 3000, get_instruction: ->(_offset, length) { data_instruction(length) }
      )
      messages = planner.call(packer).plans.map(&:message)
      expect(messages.map { |m| wire_size(m) }).to all(be <= 1232)
      expect(messages.sum { |m| m.instructions.sum { |ix| ix.data.bytesize } }).to eq(3000)
    end
  end

  # kit b1d1e47a: inside a sequential plan a message packer may only top up its
  # latest transaction. Before, the parent's candidate stayed on offer, so a
  # small later instruction (I3) could jump ahead of a larger earlier one (I2).
  # Sizes are picked so A + I1 + I3 fits in one 1232-byte transaction while
  # I2 + I3 does not.
  describe 'message packer instruction order' do
    def sized(tag, bytes)
      RubyKit::Instructions::Instruction.new(program_address: system_program, accounts: [], data: tag * bytes)
    end

    let(:planner) { described_class.create_transaction_planner(create_transaction_message: create_transaction_message) }
    let(:ix_a)  { sized('A', 200) }
    let(:ix_1)  { sized('1', 500) }
    let(:ix_2)  { sized('2', 950) }
    let(:ix_3)  { sized('3', 250) }
    let(:packer) { described_class.get_message_packer_instruction_plan_from_instructions([ix_1, ix_2, ix_3]) }

    def tags_per_message(plan)
      plan.plans.map { |p| p.message.instructions.map { |ix| ix.data[0] } }
    end

    it 'keeps instructions in order when packing them from scratch' do
      plan = planner.call(packer)
      expect(plan.kind).to eq(:sequential)
      expect(tags_per_message(plan)).to eq([['1'], ['2'], ['3']])
    end

    it 'does not move packer instructions into an earlier sequential candidate' do
      plan = planner.call(
        described_class.sequential_instruction_plan([described_class.single_instruction_plan(ix_a), packer])
      )
      expect(plan.kind).to eq(:sequential)
      expect(tags_per_message(plan)).to eq([%w[A 1], ['2'], ['3']])
    end

    it 'still fills an earlier candidate when the packer sits in a parallel plan' do
      plan = planner.call(
        described_class.sequential_instruction_plan(
          [described_class.single_instruction_plan(ix_a), described_class.parallel_instruction_plan([packer])]
        )
      )
      expect(plan.kind).to eq(:sequential)
      flat = plan.plans.flat_map { |p| p.kind == :single ? [p] : p.plans }
      expect(flat.map { |p| p.message.instructions.map { |ix| ix.data[0] } }).to eq([%w[A 1 3], ['2']])
    end
  end

  # kit 5be269c6: a custom message packer can refuse a message for a reason of
  # its own by raising MESSAGE_REJECTED_BY_PACKER, and the planner treats that
  # like any other capacity error.
  describe 'custom message packer rejections' do
    def instruction(tag)
      RubyKit::Instructions::Instruction.new(program_address: system_program, accounts: [], data: tag)
    end

    # A packer over +ixs+ that packs one instruction per call, but first asks
    # +reject_reason+ whether to refuse the message it was handed.
    def rejecting_packer_plan(ixs, &reject_reason)
      RubyKit::InstructionPlans::MessagePackerInstructionPlan.new(
        get_message_packer: -> {
          idx = 0
          RubyKit::InstructionPlans::MessagePacker.new(
            done_proc: -> { idx >= ixs.length },
            pack_proc: ->(message, _max_instructions) {
              reason = reject_reason.call(message)
              if reason
                raise RubyKit::SolanaError.new(
                  RubyKit::SolanaError::INSTRUCTION_PLANS__MESSAGE_REJECTED_BY_PACKER, { reason: reason }
                )
              end
              ix = ixs[idx]
              idx += 1
              RubyKit::TransactionMessages.append_instructions(message, [ix])
            }
          )
        }
      )
    end

    let(:reject_non_empty) { ->(message) { 'message is not empty' unless message.instructions.empty? } }
    let(:planner) { described_class.create_transaction_planner(create_transaction_message: create_transaction_message) }

    def data_per_message(plan)
      plan.plans.map { |p| p.message.instructions.map(&:data) }
    end

    it 'opens a new transaction message when a message packer rejects the candidate message' do
      plan = planner.call(
        described_class.sequential_instruction_plan(
          [
            described_class.single_instruction_plan(instruction('A')),
            rejecting_packer_plan([instruction('B'), instruction('C')], &reject_non_empty)
          ]
        )
      )

      expect(plan.kind).to eq(:sequential)
      expect(data_per_message(plan)).to eq([['A'], ['B'], ['C']])
    end

    it 'falls back to a new message when a packer rejects the parent candidate of a non-divisible plan' do
      plan = planner.call(
        described_class.sequential_instruction_plan(
          [
            described_class.single_instruction_plan(instruction('A')),
            described_class.non_divisible_sequential_instruction_plan(
              [rejecting_packer_plan([instruction('B')], &reject_non_empty)]
            )
          ]
        )
      )

      expect(plan.kind).to eq(:sequential)
      expect(data_per_message(plan)).to eq([['A'], ['B']])
    end

    it 'propagates the rejection when a packer rejects even a fresh transaction message' do
      always_rejecting = rejecting_packer_plan([instruction('A')]) { 'this packer rejects every message' }

      expect { planner.call(always_rejecting) }.to raise_error(RubyKit::SolanaError) { |e|
        expect(e.code).to eq(RubyKit::SolanaError::INSTRUCTION_PLANS__MESSAGE_REJECTED_BY_PACKER)
        expect(e.context).to eq(reason: 'this packer rejects every message')
        expect(e.message).to eq('The message packer rejected the provided transaction message: this packer rejects every message.')
      }
    end

    it 'still propagates errors that do not call for a new candidate' do
      boom = RubyKit::InstructionPlans::MessagePackerInstructionPlan.new(
        get_message_packer: -> {
          RubyKit::InstructionPlans::MessagePacker.new(
            done_proc: -> { false },
            pack_proc: ->(_message, _max) { raise RubyKit::SolanaError.new(RubyKit::SolanaError::INVALID_NONCE) }
          )
        }
      )
      plan = described_class.sequential_instruction_plan([described_class.single_instruction_plan(instruction('A')), boom])

      expect { planner.call(plan) }.to raise_error(RubyKit::SolanaError) { |e|
        expect(e.code).to eq(RubyKit::SolanaError::INVALID_NONCE)
      }
    end
  end
end
