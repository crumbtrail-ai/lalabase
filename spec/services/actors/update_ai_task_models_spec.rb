# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Actors::UpdateAiTaskModels, :ci_guard do
  let(:organisation) do
    create(:organisation, ai_provider: 'anthropic', ai_access_token: 'sk-ant-example', preferred_chat_model: 'claude-large',
                          ai_task_models: { 'chat' => 'claude-large' },
                          ai_connection_status: Organisation::AI_CONNECTION_OK, ai_connection_checked_at: 5.minutes.ago)
  end
  let(:user) { create(:user) }
  let(:stored) { AiTaskModels.keys.index_with('').merge('chat' => 'claude-large') }
  let(:fields) do
    { selection_token: described_class.selection_token(organisation), standard_model: 'claude-large',
      ai_task_models: stored.merge('meeting_summary' => ' claude-small ', 'ticket_summary' => 'claude-small', 'chat' => '') }
  end

  def save(params = fields, actor: user)
    described_class.call(organisation:, params:, current_user: actor)
  end

  def audit
    ActsAsTenant.with_tenant(organisation) { Activity.where(action: AiConfigurationAudit::ACTION).to_a }
  end

  it 'offers every area that asks a chat model but the repositories' do
    expect(AiTaskModels.keys).to match_array(%w[chat ask_ai_post customer_description meeting_summary meeting_analysis
                                                glossary_extraction document_summary ticket_summary
                                                meeting_participant_detection meeting_ticket_suggestions draft_translation])
  end

  it 'stores the choices, drops the emptied ones and forgets the last verdict' do
    params = ActionController::Parameters.new(fields)
    expect { expect(save(params)).to be_success }.not_to(change { OutboxEvent.unscoped.count })

    expect(organisation.reload).to have_attributes(
      preferred_chat_model: 'claude-large', ai_task_models: { 'meeting_summary' => 'claude-small', 'ticket_summary' => 'claude-small' },
      ai_provider: 'anthropic', ai_access_token: 'sk-ant-example', ai_connection_status: nil, ai_connection_checked_at: nil
    )
    expect(audit.sole).to have_attributes(actor_id: user.id, trackable_id: organisation.id)
    expect(audit.sole.parameters).to include('from_task_models' => { 'chat' => 'claude-large' },
                                             'to_task_models' => organisation.ai_task_models, 'token_rotated' => false)
    expect(audit.sole.parameters.to_json).not_to include('sk-ant-example')
  end

  it 'moves every area without a choice with the standard model' do
    expect(save(fields.merge(standard_model: 'claude-next', ai_task_models: stored))).to be_success
    expect(AiTaskModels.model_for(organisation.reload, :meeting_analysis)).to eq('claude-next')
    expect(AiTaskModels.model_for(organisation, :chat)).to eq('claude-large')
    expect(audit.sole.parameters).to include('from_model' => 'claude-large', 'to_model' => 'claude-next')
  end

  it 'keeps the verdict and writes no entry for an unchanged form' do
    expect(save(fields.merge(ai_task_models: stored))).to be_success
    expect(organisation.reload).to be_ai_connection_ok
    expect(audit).to be_empty
  end

  it 'commits no choice without its entry in the protocol' do
    expect(save(fields, actor: nil)).not_to be_success
    expect(organisation.reload.ai_task_models).to eq('chat' => 'claude-large')
  end

  {
    missing_model: { standard_model: ' ' },
    invalid_model: { standard_model: "claude\nlarge" },
    stale_selection: { selection_token: 'x' }
  }.each do |code, change|
    it "refuses #{change} as #{code} and changes nothing" do
      result = save(fields.merge(change))
      expect(result).to have_attributes(success?: false, code:, errors: [I18n.t("services.actors.update_ai_task_models.#{code}")])
      expect(organisation.reload.ai_task_models).to eq('chat' => 'claude-large')
      expect(audit).to be_empty
    end
  end

  [nil, 'chat', {}, { 'chat' => 'claude-small' }].each do |models|
    it "refuses #{models.inspect} in the place of all areas" do
      expect(save(fields.merge(ai_task_models: models)).code).to eq(:stale_selection)
    end
  end

  it 'refuses an area that has no model of its own' do
    expect(save(fields.merge(ai_task_models: stored.merge('semantic_search' => 'x'))).code).to eq(:stale_selection)
  end

  [['claude'], "a\0b", "\xFF", 'm' * (AiTaskModels::NAME_LIMIT + 1)].each do |value|
    it "refuses #{value.inspect.first(20)} as a model" do
      expect(save(fields.merge(ai_task_models: stored.merge('chat' => value))).code).to eq(:invalid_model)
    end
  end

  it 'takes a name of the full length' do
    expect(save(fields.merge(ai_task_models: stored.merge('chat' => 'm' * AiTaskModels::NAME_LIMIT)))).to be_success
  end

  # A form drawn for one key must not name models for another.
  { ai_access_token: 'sk-ant-other', ai_provider: 'openai', preferred_chat_model: 'claude-other', ai_task_models: {} }.each do |column, value|
    it "refuses a form that was drawn before #{column} changed" do
      params = fields
      Organisation.find(organisation.id).update!(column => value)
      expect(save(params).code).to eq(:stale_selection)
    end
  end

  it 'refuses while a package decides which models run, and without a key' do
    organisation.update!(ai_package: create(:ai_package, :with_tiers), ai_package_tier_key: 'fast')
    expect(save.code).to eq(:stale_selection)
    organisation.update!(ai_package: nil, ai_package_tier_key: nil, ai_access_token: nil)
    expect(save(fields.merge(selection_token: described_class.selection_token(organisation))).code).to eq(:stale_selection)
  end
end
