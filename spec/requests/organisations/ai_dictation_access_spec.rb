# frozen_string_literal: true

require 'rails_helper'

# What:  the door behind "Diktieren" on the page of the AI access: who may choose what
#        the microphone button does, and what the page says about it.
# Why:   the choice can name who hears a person's voice, or switch the button off for
#        everybody in the organisation.
# How:   real requests. The rules of the choice and of the write have their own specs.
RSpec.describe 'The choice for dictation', :ci_guard, type: :request do
  include AiAccessSenders

  let(:organisation) do
    create(:organisation, ai_enabled: true, ai_provider: 'anthropic', ai_access_token: "sk-ant-#{'a' * 95}", preferred_chat_model: 'claude-test')
  end
  let(:admin) { ai_access_person(:admin, organisation) }
  let(:path) { organisation_ai_dictation_access_path(organisation) }

  def text(key, **) = I18n.t(key, locale: admin.language_preference, raise: true, **)

  def page = Nokogiri::HTML(response.body)

  def section = page.at_css('#ai_dictation')

  def choices = section.css('input[type=radio][name=choice]')

  def drawn_token = section.at_css('input[name=selection_token]')['value']

  def audit = ActsAsTenant.with_tenant(organisation) { Activity.where(action: AiProtocolActions::DICTATION_ACCESS_CHANGED).to_a }

  describe 'for an admin' do
    before { sign_in admin }

    it 'draws the choice with what the standard means today, and the standard chosen' do
      get organisation_ai_settings_path(organisation)

      expect(response).to have_http_status(:ok)
      expect(section.at_css('h3').text.squish).to eq(text('ai_access.dictation.now.device'))
      expect(choices.map { |input| input['value'] }).to eq(%w[standard device off])
      expect(choices.select { |input| input.key?('checked') }.map { |input| input['value'] }).to eq(%w[standard])
      expect(section.text).to include(text('ai_access.dictation.standard.device_provider', provider: 'Anthropic (Claude)'))
      expect(section.at_css('form')['action']).to eq(path)
    end

    it 'offers a speech access of the platform with its terms, and never by its id' do
      speech = create(:ai_credential, :speech)

      get organisation_ai_settings_path(organisation)

      offer = Dictations::Choice.for(organisation).offers.sole
      expect(choices.map { |input| input['value'] }).to eq(['standard', offer.key, 'device', 'off'])
      label = section.at_css(".ai-access__choice:has(input[value='#{offer.key}'])").text.squish
      expect(label).to include(text('ai_access.dictation.offer.name', recipient: 'Mistral (EU) (api.mistral.ai)'))
      expect(label).to include(text('ai_access.dictation.offer.terms_free', recipient: 'Mistral (EU) (api.mistral.ai)',
                                                                            seat: text('ai_access.eu'), processing: text('ai_access.eu_only')))
      expect(response.body).not_to include(speech.id)
    end

    # Somebody on a package read "Standard" and looked for the service it brings.
    it 'names the service a package brings in the choice itself, and offers nothing beside it' do
      create(:ai_credential, :speech)
      organisation.update!(ai_package: create(:ai_package, :with_tiers, active: true), ai_package_tier_key: 'fast')

      get organisation_ai_settings_path(organisation)

      expect(section.at_css('h3').text.squish).to eq(text('ai_access.dictation.now.service', recipient: 'Mistral (EU) (api.mistral.ai)'))
      expect(choices.map { |input| input['value'] }).to eq(%w[standard device off])
      expect(section.css('.ai-access__choice:has(input[checked]) strong').map { |name| name.text.squish })
        .to eq([text('ai_access.dictation.package.service', recipient: 'Mistral (EU) (api.mistral.ai)')])
      expect(section.text.squish).to include(text('ai_access.dictation.package_hint'))
    end

    it 'says why a package brings no service, and that the browser recognises on the device' do
      create(:ai_credential, :speech, region: 'us', company_domicile: 'non_eu')
      organisation.update!(ai_package: create(:ai_package, :with_tiers, active: true), ai_package_tier_key: 'fast')

      get organisation_ai_settings_path(organisation)

      expect(section.at_css('h3').text.squish).to eq(text('ai_access.dictation.now.device'))
      standard = section.at_css('.ai-access__choice:has(input[value=standard])')
      expect(standard.at_css('strong').text.squish).to eq(text('ai_access.dictation.package.name'))
      expect(standard.at_css('span').text.squish).to eq(text('ai_access.dictation.package.speech_outside_package'))
      expect(section.text).not_to include('Mistral')
    end

    # The pick keeps its place behind the package. On the page the package decides.
    it 'ticks the standard beside a package, and says nothing of the access picked before' do
      create(:ai_credential, :speech)
      organisation.update!(Dictations::Choice.for(organisation).then { |choice| choice.columns_for(choice.offers.sole.key) })
      organisation.update!(ai_package: create(:ai_package, :with_tiers, active: true), ai_package_tier_key: 'fast')

      get organisation_ai_settings_path(organisation)

      expect(choices.select { |input| input.key?('checked') }.map { |input| input['value'] }).to eq(%w[standard])
      expect(section.at_css('#ai_dictation_withdrawn')).to be_nil
      expect(organisation.reload.speech_credential_id).to be_present
    end

    it 'stores the choice of the form it drew, writes the protocol and leads back to the section' do
      create(:ai_credential, :speech)
      get organisation_ai_settings_path(organisation)
      offer = Dictations::Choice.for(organisation).offers.sole

      patch path, params: { choice: offer.key, selection_token: drawn_token }

      expect(response).to redirect_to(organisation_ai_settings_path(organisation, anchor: 'ai_dictation'))
      expect(response).to have_http_status(:see_other)
      expect(flash[:notice]).to eq(text('flash.ai_dictation_access.saved'))
      expect(organisation.reload.speech_credential_id).to eq(offer.credential.id)
      expect(audit.sole).to have_attributes(actor_id: admin.id)

      follow_redirect!
      expect(section.at_css('h3').text.squish).to eq(text('ai_access.dictation.now.service', recipient: 'Mistral (EU) (api.mistral.ai)'))
      expect(choices.find { |input| input.key?('checked') }['value']).to eq(offer.key)
      expect(page.at_css('#ai_areas tr[data-feature=dictation]').css('td').map { |cell| cell.text.squish })
        .to eq(['voxtral-mini-transcribe-realtime-3', 'Mistral (EU) (api.mistral.ai)'])
    end

    it 'switches dictation off and says so on the page and in the table of the areas' do
      get organisation_ai_settings_path(organisation)
      patch path, params: { choice: 'off', selection_token: drawn_token }
      follow_redirect!

      expect(organisation.reload.dictation_way).to eq('off')
      expect(section.at_css('h3').text.squish).to eq(text('ai_access.dictation.now.off'))
      expect(page.at_css('#ai_areas tr[data-feature=dictation] td').text.squish).to eq(text('ai_access.dictation.kinds.off'))
    end

    it 'refuses a form that was drawn in front of other terms, and stores nothing' do
      speech = create(:ai_credential, :speech)
      get organisation_ai_settings_path(organisation)
      token = drawn_token
      key = Dictations::Choice.for(organisation).offers.sole.key
      speech.update_columns(region: 'us')

      patch path, params: { choice: key, selection_token: token }

      expect(response).to redirect_to(organisation_ai_settings_path(organisation, anchor: 'ai_dictation'))
      expect(flash[:alert]).to eq(text('services.actors.save_ai_dictation_access.stale_selection'))
      expect(organisation.reload.speech_credential_id).to be_nil
      expect(audit).to be_empty
    end

    it 'refuses a choice that is none' do
      get organisation_ai_settings_path(organisation)
      patch path, params: { choice: create(:ai_credential, :speech).id, selection_token: drawn_token }

      expect(flash[:alert]).to be_present
      expect(organisation.reload).to have_attributes(dictation_way: nil, speech_credential_id: nil)
    end

    it 'says that the chosen access is offered no more, with no choice ticked' do
      speech = create(:ai_credential, :speech)
      organisation.update!(Dictations::Choice.for(organisation).then { |choice| choice.columns_for(choice.offers.sole.key) })
      speech.update_columns(enabled: false)

      get organisation_ai_settings_path(organisation)

      expect(section.at_css('#ai_dictation_withdrawn').text.squish).to eq(text('ai_access.dictation.withdrawn', recipient: 'Mistral (EU) (api.mistral.ai)'))
      expect(choices.select { |input| input.key?('checked') }).to be_empty
      expect(choices).to all(satisfy { |input| input.key?('required') })
    end

    it 'has the choice also while no access is set up, outside the comparison' do
      organisation.update_columns(ai_access_token: nil, ai_provider: nil, preferred_chat_model: nil)

      get organisation_ai_settings_path(organisation)

      expect(page.at_css('#ai_offers')).to be_present
      expect(page.at_css('#ai_offers #ai_dictation')).to be_nil
      expect(choices.map { |input| input['value'] }).to eq(%w[standard device off])
    end

    it 'stands in the protocol with what it was and what it is' do
      get organisation_ai_settings_path(organisation)
      patch path, params: { choice: 'device', selection_token: drawn_token }

      get organisation_ai_protocol_path(organisation)

      expect(response.body).to include(text('activities.organisation.ai_dictation_access_changed'))
      expect(Nokogiri::HTML(response.body).text.squish).to include(
        text('views.organisations.ai_overview.protocol.access_change', what: text('ai_access.dictation.title'),
                                                                       from: text('ai_access.dictation.kinds.standard'), to: text('ai_access.dictation.kinds.device'))
      )
    end
  end

  # Whoever may open the page may write today. The door asks for the right to write all the same.
  it 'asks for the right to change, not for the right to look' do
    sign_in admin
    token = Actors::SaveAiDictationAccess.selection_token(organisation)
    allow_any_instance_of(AiSettingsPolicy).to receive(:update?).and_return(false)

    patch path, params: { choice: 'off', selection_token: token }

    expect(response).to have_http_status(:redirect)
    expect(organisation.reload.dictation_way).to be_nil
  end

  AiAccessSenders::REFUSED.each do |sender, kind|
    it "stores nothing for #{sender}" do
      token = Actors::SaveAiDictationAccess.selection_token(organisation)
      sign_in(ai_access_person(kind, organisation)) if kind

      patch path, params: { choice: 'off', selection_token: token }

      expect(response).to have_http_status(:redirect)
      expect(response).not_to redirect_to(organisation_ai_settings_path(organisation, anchor: 'ai_dictation'))
      expect(organisation.reload).to have_attributes(dictation_way: nil, speech_credential_id: nil)
      expect(audit).to be_empty
    end
  end
end
