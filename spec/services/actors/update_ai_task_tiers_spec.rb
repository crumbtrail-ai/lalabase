# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Actors::UpdateAiTaskTiers, :ci_guard do
  let(:package) { create(:ai_package, :with_tiers, active: true) }
  let(:organisation) do
    create(:organisation, ai_package: package, ai_package_tier_key: 'thorough',
                          ai_connection_status: Organisation::AI_CONNECTION_OK, ai_connection_checked_at: 5.minutes.ago)
  end
  let(:user) { create(:user, organisation:) }
  let(:original) do
    %w[chat ask_ai_post meeting_summary meeting_analysis glossary_extraction customer_description].index_with('thorough')
  end
  let(:choices) { original.merge('chat' => 'fast', 'meeting_summary' => 'fast') }
  let(:fields) do
    { ai_package_id: package.id, selection_token: described_class.selection_token(organisation), ai_task_tiers: choices }
  end

  before { ActsAsTenant.current_tenant = organisation }
  after { ActsAsTenant.current_tenant = nil }

  def save(params = fields, actor: user)
    described_class.call(organisation:, params:, current_user: actor)
  end

  def audit
    Activity.where(action: AiProtocolActions::TIER_SELECTED)
  end

  it 'inherits the previous shared choice, then saves the entire selection without touching search' do
    expect(AiTaskTiers.for(organisation)).to eq(original)
    expect(Embeddings::ReindexOrganisationJob).not_to receive(:perform_later)
    expect(Lalabase::Llm::Factory).not_to receive(:embedding_switch?)
    expect { expect(save(ActionController::Parameters.new(fields))).to be_success }.not_to change(OutboxEvent, :count)

    expect(organisation.reload).to have_attributes(ai_task_tiers: choices, ai_package_tier_key: 'thorough',
                                                   ai_package_id: package.id, ai_package_selected_by: user,
                                                   ai_connection_status: nil, ai_connection_checked_at: nil)
    expect(organisation.ai_package_selected_at).to be_within(5.seconds).of(Time.current)
    expect(AiTaskTiers.for(organisation)).to eq(choices)
    expect(audit.count).to eq(2)
    expect(audit.pluck(:parameters).pluck('feature')).to match_array(%w[chat meeting_summary])
    audit.each do |entry|
      expect(entry).to have_attributes(actor_id: user.id, secondary_id: package.id, trackable_id: organisation.id)
      expect(entry.parameters).to include('from_tier_key' => 'thorough', 'to_tier_key' => 'fast', 'embedding_lane_moved' => false)
    end
  end

  it 'uses the intended tenant even when the actor runs under a different one' do
    foreign = create(:organisation)
    params = fields
    user
    ActsAsTenant.with_tenant(foreign) do
      expect(save(params)).to be_success
      expect(audit).to be_empty
    end
    expect(audit.count).to eq(2)
  end

  it 'does not stamp or log an unchanged form' do
    expect { expect(save(fields.merge(ai_task_tiers: original))).to be_success }.not_to change(audit, :count)
    expect(organisation.reload).to have_attributes(ai_task_tiers: {}, ai_package_selected_at: nil,
                                                   ai_connection_status: Organisation::AI_CONNECTION_OK)
  end

  it 'keeps the chat check for edits to other tasks' do
    params = fields.merge(ai_task_tiers: original.merge('customer_description' => 'fast')).stringify_keys
    expect(save(params)).to be_success
    expect(organisation.reload).to be_ai_connection_ok
    expect(audit.sole.parameters['feature']).to eq('customer_description')
  end

  it 'commits no choice without the audit trail' do
    expect(save(fields, actor: nil)).not_to be_success
    expect(organisation.reload.ai_task_tiers).to eq({})
    expect(audit).to be_empty
  end

  {
    'a missing map' => ->(_) {},
    'an array' => ->(_) { [] },
    'a scalar' => ->(_) { 'fast' },
    'an incomplete form' => ->(tiers) { tiers.except('chat') },
    'an array tier' => ->(tiers) { tiers.merge('chat' => ['fast']) },
    'a nested tier' => ->(tiers) { tiers.merge('chat' => { 'key' => 'fast' }) },
    'a null tier' => ->(tiers) { tiers.merge('chat' => nil) },
    'an unknown level' => ->(tiers) { tiers.merge('chat' => 'other') }
  }.each do |issue, invalid|
    it "rejects #{issue} atomically" do
      expect(save(fields.merge(ai_task_tiers: invalid.call(choices)))).not_to be_success
      expect(organisation.reload.ai_task_tiers).to eq({})
      expect(audit).to be_empty
    end
  end

  %w[dictation ticket_summary semantic_search repository_indexing new_feature].each do |key|
    it "refuses an extra #{key} choice without saving the other tasks" do
      expect(save(fields.merge(ai_task_tiers: choices.merge(key => 'fast')))).not_to be_success
      expect(organisation.reload.ai_task_tiers).to eq({})
    end
  end

  [nil, '', []].each do |token|
    it "rejects token #{token.inspect}" do
      expect(save(fields.merge(selection_token: token)).code).to eq(:stale_selection)
      expect(organisation.reload.ai_task_tiers).to eq({})
    end
  end

  it 'does not accept a package switching token' do
    token = Actors::SelectAiPackage.selection_params(organisation, package:).fetch(:selection_token)
    expect(save(fields.merge(selection_token: token)).code).to eq(:stale_selection)
    expect(organisation.reload.ai_task_tiers).to eq({})
  end

  it 'refuses a stale tab after an intervening task edit or package change' do
    stale = fields
    newer = choices.merge('chat' => 'thorough')
    expect(save(fields.merge(ai_task_tiers: newer))).to be_success
    expect(save(stale).code).to eq(:stale_selection)
    expect(organisation.reload.ai_task_tiers).to eq(newer)

    fresh = stale.merge(selection_token: described_class.selection_token(organisation))
    other = create(:ai_package, :with_tiers, active: true)
    Organisation.where(id: organisation.id).update_all(ai_package_id: other.id)
    expect(save(fresh).code).to eq(:stale_selection)
    expect(save(fresh.merge(ai_package_id: other.id)).code).to eq(:stale_selection)
    expect(organisation.reload.ai_task_tiers).to eq(newer)
  end

  context 'two administrators submit different edits', :real_transactions do
    it 'checks for stale data after the lock is acquired and keeps the first result' do
      actor = described_class.new(organisation: Organisation.find(organisation.id), current_user: user, params: fields)
      first = original.merge('customer_description' => 'fast')
      waiting = pid = nil
      organisation.with_lock do
        waiting, pid = in_thread(tenant: organisation) { actor.call }
        expect(waiting_statement(pid)).to start_with('SELECT "organisations".')
        expect(save(fields.merge(ai_task_tiers: first))).to be_success
      end

      expect(values_of(waiting).sole.code).to eq(:stale_selection)
      expect(organisation.reload.ai_task_tiers).to eq(first)
      expect(audit.sole.parameters['feature']).to eq('customer_description')
    ensure
      stop([waiting], [pid], nil)
    end
  end

  it 'refuses a form shown before the AI was switched on, or shown to another organisation with the same access' do
    stale = fields
    organisation.update!(ai_enabled: !organisation.ai_enabled?)
    expect(save(stale).code).to eq(:stale_selection)

    twin = create(:organisation, ai_package: package, ai_package_tier_key: 'thorough', ai_enabled: organisation.ai_enabled?)
    expect(AiTaskTiers.signature(twin, package)).to eq(AiTaskTiers.signature(organisation, package))
    expect(save(stale.merge(selection_token: described_class.selection_token(twin))).code).to eq(:stale_selection)
    expect(organisation.reload.ai_task_tiers).to eq({})
  end

  it 'binds each model and its credential, not only the previous shared tier' do
    stale = fields
    tier = package.tier_for('fast')
    tier.update_columns(chat_model: 'new-model')
    expect(save(stale).code).to eq(:stale_selection)
    fresh = stale.merge(selection_token: described_class.selection_token(organisation.reload))
    tier.chat_credential.touch
    expect(save(fresh).code).to eq(:stale_selection)
    expect(organisation.reload.ai_task_tiers).to eq({})
  end

  it 'refuses a withdrawn package or own configuration even with a fresh token' do
    package.update!(active: false)
    expect(save.code).to eq(:package_not_published)
    organisation.update!(ai_package: nil, ai_package_tier_key: nil)
    expect(save(fields.merge(ai_package_id: nil, selection_token: described_class.selection_token(organisation))).code)
      .to eq(:stale_selection)
    expect(organisation.reload.ai_task_tiers).to eq({})
  end

  it 'checks every selected tier but allows a move away from a broken one' do
    package.tier_for('fast').chat_credential.update_columns(enabled: false)
    organisation.reload
    expect(save.code).to eq(:tier_credential_unusable)
    expect(organisation.reload.ai_task_tiers).to eq({})
    organisation.update!(ai_package_tier_key: 'fast')
    params = fields.merge(selection_token: described_class.selection_token(organisation), ai_task_tiers: original)
    expect(save(params)).to be_success
    expect(organisation.reload.ai_task_tiers).to eq(original)
  end
end
