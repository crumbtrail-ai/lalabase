# frozen_string_literal: true

require 'rails_helper'
require_relative 'operations_support'

RSpec.describe Embeddings::Lifecycle, 'automatic build recovery', :ci_guard, :chat_wire, :real_transactions do
  include_context 'verified operations'
  include ActiveSupport::Testing::TimeHelpers

  before do |example|
    first_activation
    if example.metadata[:relocation]
      @notes = %w[one two].map { |text| note_text(text) }.sort_by(&:fragmentable_id)
    else
      @source = create(:project_capability, project:, description: 'only once')
      create(:project_capability, project:, description: 'second input') if example.metadata[:two_inputs]
    end
    @order = transition(:start, customer_order)
    @payload = messages_for_job.sole
    clear_enqueued_jobs
    allow(described_class::Release).to receive(:installed?).and_return(true)
    allow(described_class::Release).to receive(:call).and_return(true)
  end

  def watch
    next_operation
    Embeddings::SwitchWatcherJob.perform_now
  end

  def deliver
    next_operation
    described_class::OperationsJob.new.perform(@payload)
  end

  it 'redelivers an unopened envelope after the deployment reopens, never a finished attempt' do
    allow(described_class::Release).to receive(:call).and_return(false)
    deliver
    travel 20.minutes
    watch
    expect(messages_for_job).to be_empty
    allow(described_class::Release).to receive(:call).and_return(true)
    watch
    watch
    expect(messages_for_job).to eq([@payload])
    perform_build
    clear_enqueued_jobs
    travel 1.hour
    watch
    deliver
    expect(messages_for_job).to be_empty
    expect(wire.calls.size).to eq(1)
    expect(live.resolve.order).to have_attributes(id: @order.id, state: 'building', attempt: 1)
    expect(live.resolve.reader.generation_id).not_to eq(@order.target_generation_id)
  end

  it 'waits a full grace period after the start before it redelivers' do
    travel described_class::BuildAttempt::GRACE - 1.minute
    watch
    expect(messages_for_job).to be_empty
    # travel drops the microseconds of the start; one second covers them.
    travel 1.minute + 1.second
    watch
    expect(messages_for_job).to eq([@payload])
  end

  it 'recovers a lost enqueue once and rejects the recovered envelope on pause' do
    watch
    expect(messages_for_job).to be_empty
    travel 20.minutes
    watch
    expect(messages_for_job).to eq([@payload])
    transition(:pause, @order, reason: 'operator')
    perform_build
    clear_enqueued_jobs
    travel 2.hours
    watch
    expect(messages_for_job).to be_empty
    expect(wire.calls).to be_empty
  end

  it 'requires an explicit resume after the watcher encounters an exhausted quota' do
    org.update_columns(ai_quota_credits_override: 0, ai_quota_buffer_override: 0)
    travel 20.minutes
    watch
    org.update_columns(ai_quota_credits_override: 20)
    travel 1.month
    watch
    expect(messages_for_job).to be_empty
    deliver
    expect(live.resolve.order).to have_attributes(state: 'paused', reason: 'quota', attempt: 1)
    expect(wire.calls).to be_empty
    expect(org.ai_usages).to be_empty
    transition(:resume, live.resolve.order)
    expect(messages_for_job.sole['attempt']).to eq(2)
    perform_build
    expect(wire.calls.size).to eq(1)
  end

  it 'records an uncertain enqueue separately from a later successful delivery' do
    allow(described_class::OperationsJob).to receive(:perform_later).and_return(false)
    travel 20.minutes
    watch
    expect(messages_for_job).to be_empty
    allow(described_class::OperationsJob).to receive(:perform_later).and_call_original
    travel 20.minutes
    watch
    expect(messages_for_job).to eq([@payload])
    journal = SystemSetting.where("key LIKE 'embedding_operations:event:%'").pluck(:value).map { |value| JSON.parse(value) }
    events = journal.select { |entry| entry['action'] == 'redeliver' && entry.dig('actual', 'id') == @order.id }
    expect(events.pluck('result')).to contain_exactly('requested', 'uncertain', 'requested', 'ok')
    expect(wire.calls).to be_empty
  end

  it 'hands a redelivery to the queue only once the watcher has let go of the build lock' do
    worker = nil
    allow(described_class::OperationsJob).to receive(:perform_later).and_wrap_original do |original, *arguments|
      original.call(*arguments).tap do
        # A worker that takes the message at once, on its own connection.
        worker, = in_thread(:worker) { described_class::OperationsJob.new.perform(*arguments) }
        Timeout.timeout(10) { worker.join }
      end
    end
    travel 20.minutes
    watch
    worker.value
    expect(wire.calls.size).to eq(1)
    expect(stored(@order.target_generation_id, type: 'ProjectCapability').size).to eq(1)
  ensure
    stop([worker], [], nil)
  end

  it 'leaves an attempt refused before any dispatch to the watcher, still building' do
    allow(described_class::Build).to receive(:new).and_raise(described_class::Refused.new(:closed))
    deliver
    expect(live.resolve.order).to have_attributes(state: 'building', attempt: 1)
    allow(described_class::Build).to receive(:new).and_call_original
    travel 20.minutes
    watch
    expect(messages_for_job).to eq([@payload])
    perform_build
    expect(wire.calls.size).to eq(1)
  end

  it 'reclaims the attempt if the worker died before reserving anything' do
    allow(described_class::Build).to receive(:new).and_raise(IOError)
    expect { deliver }.to raise_error(IOError)
    allow(described_class::Build).to receive(:new).and_call_original
    travel 20.minutes
    watch
    expect(messages_for_job).to eq([@payload])
    perform_build
    deliver
    expect(wire.calls.size).to eq(1)
  end

  it 'never competes with a live worker, and parks a lost response for manual settlement' do
    allow(described_class::Register).to receive(:record).and_wrap_original do |original, **args|
      original.call(**args).tap { raise IOError if args[:action] == :settle && current_run == :worker }
    end
    described_class::OperationsJob.build(@order)
    expect do
      observe_during_transfer do
        travel 20.minutes
        clear_enqueued_jobs
        watch
        expect(live.resolve.order.state).to eq('building')
        expect(messages_for_job).to be_empty
      end
    end.to raise_error(IOError)
    travel 20.minutes
    watch
    interrupted = live.resolve.order
    expect(interrupted).to have_attributes(state: 'paused', reason: 'interrupted')
    expect(interrupted.inflight_batch).to be_present
    expect(messages_for_job).to be_empty
    expect(wire.calls.size).to eq(1)
    transition(:settle, interrupted, batch_id: interrupted.inflight_batch.fetch('id'), tokens: 3)
    expect(org.ai_usages.pluck(:tokens_used)).to eq([3])
  end

  def crash_after_charge
    allow(described_class::Register).to receive(:record).and_wrap_original do |original, **args|
      original.call(**args).tap do
        ActiveRecord.after_all_transactions_commit { raise IOError } if args[:action] == :settle && wire.calls.size == 1
      end
    end
  end

  [true, false].each do |changed|
    it "finishes the budget check after a crash on the last charge (source changed: #{changed})" do
      if changed
        endpoint do
          participant = described_class::Participant.new(authority: verified)
          Embeddings::SourceChanges.with(participant) { @source.update!(description: 'new') }
          0
        end
      end
      crash_after_charge
      expect { deliver }.to raise_error(IOError)
      expect(live.resolve.order).to have_attributes(state: 'building', reserved_units: 1, limit_units: 1)
      clear_enqueued_jobs
      travel 20.minutes
      watch
      receipt = [described_class::Register::PREFIX, 'attempt', org.id, @order.id, @order.attempt].join(':')
      expect(SystemSetting.find_by!(key: receipt).value).to eq('finished')
      travel 20.minutes
      watch
      if changed
        expect(live.resolve.order).to have_attributes(state: 'paused', reason: 'budget')
      else
        expect(hand_over(live.resolve.order).state).to eq('completed')
      end
      expect(messages_for_job).to be_empty
      expect(wire.calls.size).to eq(1)
      expect(org.ai_usages.pluck(:credits_used)).to eq([1])
    end
  end

  it 'keeps delivered vectors and billing across a crash between batches', :two_inputs do
    allow(described_class::Shipment).to receive(:room).and_return(1)
    crash_after_charge
    expect { deliver }.to raise_error(IOError)
    expect(stored(@order.target_generation_id, type: 'ProjectCapability').size).to eq(1)
    travel 20.minutes
    watch
    expect(messages_for_job).to eq([@payload])
    perform_build
    expect(stored(@order.target_generation_id, type: 'ProjectCapability').size).to eq(2)
    expect(wire.calls.size).to eq(2)
    expect(org.ai_usages.pluck(:tokens_used)).to eq([3, 3])
  end

  it 'skips a paid input moved during transport even if the original envelope arrives before the replacement', :relocation do
    destination = create(:project, organisation: org)
    allow(described_class::Shipment).to receive(:room).and_return(1)
    sent = endpoint do
      Note.where(id: @notes.first.fragmentable_id).update_all(project_id: destination.id) if wire.calls.size == 1
      0
    end
    crash_after_charge
    expect { deliver }.to raise_error(IOError)
    expect(stored(@order.target_generation_id)).to be_empty
    expect(org.ai_usages.count).to eq(1)
    clear_enqueued_jobs
    travel 20.minutes
    watch
    expect(messages_for_job).to eq([@payload])
    deliver
    perform_build
    expect(sent.flatten).to eq(@notes.map(&:plain_text_content))
    expect(stored(@order.target_generation_id).keys).to eq([@notes.last.id])
    expect(org.ai_usages.count).to eq(2)
  end

  it 'leaves old receipts without a verified checkpoint for the operator' do
    key = [described_class::Register::PREFIX, 'attempt', org.id, @order.id, @order.attempt].join(':')
    SystemSetting.create!(key:, value: 'started')
    travel 1.hour
    watch
    deliver
    expect(messages_for_job).to be_empty
    expect(wire.calls).to be_empty
  end

  it 'does not dispatch on a revoked access or after cancellation' do
    credential.update_column(:region, 'us')
    travel 20.minutes
    watch
    expect(messages_for_job).to be_empty
    transition(:abort, @order, reason: 'operator')
    travel 20.minutes
    watch
    expect(messages_for_job).to be_empty
    expect(wire.calls).to be_empty
  end
end
