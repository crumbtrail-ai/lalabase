# frozen_string_literal: true

require 'rails_helper'

# What:  the door behind "KI-Bereiche" with an own key: the standard model and the model of
#        each area are saved together and asked once.
# Why:   a model decides what every member of the organisation gets, and what is paid for it.
# How:   real requests with the SDK cut at the wire. Twin of ai_task_tiers_spec (a package).
RSpec.describe 'Organisation task models', :chat_wire, :ci_guard, type: :request do
  include AiAccessSenders

  let(:organisation) do
    create(:organisation, ai_provider: 'anthropic', ai_access_token: wire.key('chat'), preferred_chat_model: 'claude-large')
  end
  let(:admin) { ai_access_person(:admin, organisation) }
  let(:path) { update_task_models_organisation_ai_settings_path(organisation) }

  before do
    sign_in admin
  end

  # The form as the page draws it, every select at what is chosen.
  def fields(**areas)
    get organisation_ai_settings_path(organisation)
    form = Nokogiri::HTML(response.body).at_css("form[action='#{path}']")
    chosen = form.css('select[name^=ai_task_models]').to_h do |select|
      [select.ancestors('tr').first['data-feature'], select.at_css('option[selected]')&.[]('value').to_s]
    end
    { selection_token: form.at_css('[name=selection_token]')['value'], standard_model: form.at_css('#standard_model option[selected]')['value'],
      ai_task_models: chosen.merge(areas.stringify_keys) }
  end

  # The models that were asked something. Reading the list for the page is no question.
  def asked = wire.calls.filter_map { |call| call[3] }

  it 'offers the areas that ask a chat model, each at the standard model' do
    expect(fields[:ai_task_models]).to eq(AiTaskModels.keys.index_with(''))
    expect(fields[:standard_model]).to eq('claude-large')
  end

  # The standard moves every area nobody chose a model for, so it must be the standard that is
  # drawn and sent back, never the model of the assistant.
  it 'keeps the standard model when the assistant has one of its own and another area changes' do
    organisation.update!(ai_task_models: { 'chat' => 'claude-small' })
    data = fields(meeting_summary: 'claude-small')
    expect(data[:standard_model]).to eq('claude-large')

    post path, params: data
    expect(organisation.reload).to have_attributes(preferred_chat_model: 'claude-large',
                                                   ai_task_models: { 'chat' => 'claude-small', 'meeting_summary' => 'claude-small' })
  end

  it 'saves the choices, asks every model in use once and says that they work' do
    post path, params: fields(meeting_summary: 'claude-small', ticket_summary: 'claude-small')

    expect(response).to redirect_to(organisation_ai_settings_path(organisation))
    expect(organisation.reload.ai_task_models).to eq('meeting_summary' => 'claude-small', 'ticket_summary' => 'claude-small')
    expect(asked).to eq(%w[claude-large claude-small])
    expect(organisation).to be_ai_connection_ok
  end

  it 'keeps a choice the provider refuses and says so' do
    data = fields(meeting_summary: 'claude-small')
    wire.status = '404 Not Found'
    wire.on_request = ->(_) { { type: 'error', error: { type: 'not_found_error', message: 'model: claude-small' } } }
    post path, params: data
    expect(flash[:alert]).to be_present
    expect(organisation.reload.ai_task_models).to eq('meeting_summary' => 'claude-small')
    expect(organisation).not_to be_ai_connection_ok
  end

  describe 'what is said about a model that does not answer' do
    def said(key, **) = I18n.t("flash.ai_settings.#{key}", locale: admin.language_preference, **)

    before { wire.on_request = ->(call) { raise 'broken' if call.first == 'POST' } }

    it 'names it where several are in use' do
      post path, params: fields(chat: 'claude-small')
      expect(flash[:alert]).to eq("#{said('connection_error')} #{said('connection_model', model: 'claude-small')}")
    end

    it 'names none where a single one is in use' do
      post path, params: fields
      expect(flash[:alert]).to eq(said('connection_error'))
    end
  end

  { 'providers' => :providers_organisation_ai_settings_path, 'configuration' => :organisation_ai_configuration_path,
    'https://example.org/' => :organisation_ai_settings_path }.each do |page, target|
    it "goes on to #{target} when #{page.inspect} was asked for" do
      post path, params: fields(chat: 'claude-small').merge(next: page, host: 'example.org')
      expect(response).to redirect_to(public_send(target, organisation))
      expect(organisation.reload.ai_task_models).to eq('chat' => 'claude-small')
    end
  end

  it 'refuses a stale tab and asks nobody' do
    data = fields(chat: 'claude-small')
    organisation.update!(ai_task_models: { 'meeting_summary' => 'claude-small' })
    post path, params: data
    expect(flash[:alert]).to eq(I18n.t('services.actors.update_ai_task_models.stale_selection', locale: admin.language_preference))
    expect(organisation.reload.ai_task_models).to eq('meeting_summary' => 'claude-small')
    expect(asked).to be_empty
  end

  it 'refuses an area without a choice of its own' do
    post path, params: fields(code_indexing: 'claude-small')
    expect(flash[:alert]).to be_present
    expect(organisation.reload.ai_task_models).to be_empty
  end

  # Whoever may open the page may write today. The door asks for the right to write all the same.
  it 'asks for the right to change, not for the right to look' do
    data = fields(chat: 'claude-small')
    allow_any_instance_of(AiSettingsPolicy).to receive(:update?).and_return(false)
    post path, params: data
    expect(organisation.reload.ai_task_models).to be_empty
    expect(asked).to be_empty
  end

  AiAccessSenders::REFUSED.each do |sender, kind|
    it "saves nothing for #{sender}, even with the signed form" do
      data = fields(chat: 'claude-small')
      sign_out admin
      sign_in(ai_access_person(kind, organisation)) if kind
      post path, params: data
      expect(response).to have_http_status(:redirect)
      expect(response).not_to redirect_to(organisation_ai_settings_path(organisation))
      expect(organisation.reload.ai_task_models).to be_empty
      expect(asked).to be_empty
    end
  end
end
