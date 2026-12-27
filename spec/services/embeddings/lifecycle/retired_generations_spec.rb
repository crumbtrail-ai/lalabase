# frozen_string_literal: true

require 'rails_helper'
require_relative 'operations_support'

RSpec.describe Embeddings::Lifecycle, 'retired generations', :ci_guard, :chat_wire, :real_transactions do
  include_context 'verified operations'
  include ActiveSupport::Testing::TimeHelpers

  let(:other) { publish('another') }
  let(:setting) { 'LALABASE_EMBEDDING_RETENTION_DAYS' }

  def configure_days(value)
    ENV[setting] = value
  end

  def change_to(destination)
    transition(:start, customer_order(destination))
    perform_build
    hand_over(live.resolve.order)
  end

  def preview
    run_action(:retention).fetch(:generations).find { |entry| entry[:generation_id] == @retired }
  end

  def rows(id = @retired)
    stored(id, type: 'ProjectCapability').size
  end

  around do |example|
    previous = ENV[setting]
    example.run
  ensure
    configure_days(previous)
  end

  before do
    configure_days(nil)
    first_activation
    @retired = live.resolve.reader.generation_id
    item = create(:project_capability, project:, description: 'keep until expiry')
    described_class::Writer.call(organisation_id: org.id, authority: verified, type: 'ProjectCapability', ids: [item.id])
    clear_enqueued_jobs
    travel 20.days
    change_to(other)
    @current = live.resolve.reader.generation_id
    wire.calls.clear
  end

  it 'starts the clock when superseded, defaults to off and refuses invalid durations' do
    [nil, '0', '-1', '1d', '3.2', '05', ' 5', '1000000000'].each do |days|
      configure_days(days)
      expect(preview).to include(reason: :disabled)
      expect(preview).not_to have_key(:confirmation)
    end
    configure_days('5')
    expect(preview).to include(reason: :recent, rows: 1)
    travel 6.days
    expect(preview).to include(eligible: true)
    expect(rows).to eq(1)
  end

  it 'counts the retention period to the microsecond from the retirement' do
    configure_days('999999999')
    expect(preview).to include(reason: :recent)
    configure_days('5')
    retired = Time.iso8601(preview.fetch(:retired_at))
    travel_to(retired + 5.days - 1.second, with_usec: true)
    expect(preview).to include(reason: :recent)
    travel_to(retired + 5.days, with_usec: true)
    expect(preview).to include(eligible: true)
  end

  it 'removes only previewed vectors, keeps the audit history and requires a fresh build on return' do
    configure_days('1')
    travel 2.days
    report = run_action(:retention)
    legacy = create(:content_embedding, organisation: org, embeddable: ProjectCapability.find_by!(project:),
                                        embedding_provider: credential.provider, embedding_model: package.embedding_model, embedding_dims: package.embedding_dims)
    expect(report[:generations]).to include(include(generation_id: @current, reason: :protected))
    confirmation = preview.fetch(:confirmation)
    expect(run_action(:prune, confirmation:)).to include(generation_id: @retired, removed: 1)
    expect([rows, rows(@current)]).to eq([0, 1])
    expect(legacy.reload).to be_persisted
    expect(live.resolve.reader.generation_id).to eq(@current)
    refused(:stale) { run_action(:prune, confirmation:) }
    expect(preview).to include(reason: :empty, eligible: false, rows: 0)
    expect(customer_order(package).target_generation_id).not_to eq(@retired)
    expect(wire.calls).to be_empty
  end

  it 'protects a return as soon as it is approved, including a paused build' do
    configure_days('1')
    travel 2.days
    confirmation = preview.fetch(:confirmation)
    order = customer_order(package)
    expect(order.target_generation_id).to eq(@retired)
    refused(:stale) { run_action(:prune, confirmation:) }
    transition(:pause, transition(:start, order), reason: 'operator')
    expect(preview).to include(reason: :protected)
    expect(rows).to eq(1)
  end

  it 'uses the latest retirement when a generation has served twice' do
    configure_days('1')
    travel 2.days
    change_to(package)
    expect(preview).to include(reason: :protected)
    change_to(other)
    expect(preview).to include(reason: :recent)
    expect(wire.calls).to be_empty
  end

  it 'binds each confirmation to the tenant, administrator, release and retention rule' do
    configure_days('1')
    travel 2.days
    confirmation = preview.fetch(:confirmation)
    refused(:invalid_offer) { run_action(:prune, confirmation:, operator_id: create(:beuser).id) }
    refused(:invalid_offer) { run_action(:prune, confirmation:, organisation_id: create(:organisation).id) }
    configure_days('2')
    refused(:stale) { run_action(:prune, confirmation:) }
    configure_days('1')
    refused(:closed) { operations.call(action: :prune, **identity, confirmation:, release: -> { false }) }
    expect(rows).to eq(1)
  end
end
