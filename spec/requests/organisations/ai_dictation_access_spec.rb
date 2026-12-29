# frozen_string_literal: true

require 'rails_helper'

# What:  the lane of "Diktieren" and the door behind its form: who may look and choose what
#        the microphone button does, and what the lane and the page say about it.
# Why:   the choice can name who hears a person's voice, or switch the button off for
#        everybody in the organisation.
# How:   real requests. The rules of the choice and of the write have their own specs.
RSpec.describe 'The choice for dictation', :ci_guard, type: :request do
  include AiAccessSenders
  include ManagementLaneHelpers

  let(:organisation) do
    create(:organisation, ai_enabled: true, ai_provider: 'anthropic', ai_access_token: "sk-ant-#{'a' * 95}", preferred_chat_model: 'claude-test')
  end
  let(:admin) { ai_access_person(:admin, organisation) }
  let(:path) { organisation_ai_dictation_access_path(organisation) }

  def text(key, **) = I18n.t(key, locale: admin.language_preference, raise: true, **)

  def page = Nokogiri::HTML(response.body)

  def lane = management_lane(path)

  def lead(drawn) = drawn.at_css('.management-lane__head p').text.squish

  def choices(drawn) = drawn.css('input[type=radio][name=choice]').map { |input| input['value'] }

  def chosen(drawn) = drawn.css('input[type=radio][name=choice][checked]').map { |input| input['value'] }

  def drawn_token = lane.at_css('input[name=selection_token]')['value']

  def without_an_access = organisation.update_columns(ai_access_token: nil, ai_provider: nil, preferred_chat_model: nil)

  def audit = ActsAsTenant.with_tenant(organisation) { Activity.where(action: AiProtocolActions::DICTATION_ACCESS_CHANGED).to_a }

  describe 'for an admin' do
    before { sign_in admin }

    it 'draws the choice with what the standard means today, and the standard chosen' do
      drawn = lane

      expect(response).to have_http_status(:ok)
      expect(drawn['data-row-link']).to eq('ai_dictation_link')
      expect(lead(drawn)).to eq(text('ai_access.dictation.now.device'))
      expect(choices(drawn)).to eq(%w[standard device off])
      expect(chosen(drawn)).to eq(%w[standard])
      expect(drawn.text).to include(text('ai_access.dictation.standard.device_provider', provider: 'Anthropic (Claude)'))
      expect(drawn.at_css("form[action='#{path}'] [name=lane]")).to be_present

      get organisation_ai_settings_path(organisation)
      expect(page.at_css("a#ai_dictation_link[href='#{path}'][data-turbo-frame=management_lane]")).to be_present
      expect(page.css('main [name=choice]')).to be_empty
    end

    it 'is a page of its own for whoever opens the address, with nothing of the lane' do
      get path

      expect(response).to have_http_status(:ok)
      expect(choices(page.at_css('main'))).to eq(%w[standard device off])
      expect(page.css('.management-lane, [name=lane], [data-action*=management-lane]')).to be_empty
    end

    it 'offers a speech access of the platform with its terms, and never by its id' do
      speech = create(:ai_credential, :speech)
      drawn = lane

      offer = Dictations::Choice.for(organisation).offers.sole
      expect(choices(drawn)).to eq(['standard', offer.key, 'device', 'off'])
      label = drawn.at_css(".ai-access__choice:has(input[value='#{offer.key}'])").text.squish
      expect(label).to include(text('ai_access.dictation.offer.name', recipient: 'Mistral (EU) (api.mistral.ai)'))
      expect(label).to include(text('ai_access.dictation.offer.terms_free', recipient: 'Mistral (EU) (api.mistral.ai)',
                                                                            seat: text('ai_access.eu'), processing: text('ai_access.eu_only')))
      expect(response.body).not_to include(speech.id)
    end

    # Somebody on a package read "Standard" and looked for the service it brings.
    it 'names the service a package brings in the choice itself, and offers nothing beside it' do
      create(:ai_credential, :speech)
      organisation.update!(ai_package: create(:ai_package, :with_tiers, active: true), ai_package_tier_key: 'fast')
      drawn = lane

      expect(lead(drawn)).to eq(text('ai_access.dictation.now.service', recipient: 'Mistral (EU) (api.mistral.ai)'))
      expect(choices(drawn)).to eq(%w[standard device off])
      expect(drawn.css('.ai-access__choice:has(input[checked]) strong').map { |name| name.text.squish })
        .to eq([text('ai_access.dictation.package.service', recipient: 'Mistral (EU) (api.mistral.ai)')])
      expect(drawn.text.squish).to include(text('ai_access.dictation.package_hint'))
    end

    it 'says why a package brings no service, and that the browser recognises on the device' do
      create(:ai_credential, :speech, region: 'us', company_domicile: 'non_eu')
      organisation.update!(ai_package: create(:ai_package, :with_tiers, active: true), ai_package_tier_key: 'fast')
      drawn = lane

      expect(lead(drawn)).to eq(text('ai_access.dictation.now.device'))
      standard = drawn.at_css('.ai-access__choice:has(input[value=standard])')
      expect(standard.at_css('strong').text.squish).to eq(text('ai_access.dictation.package.name'))
      expect(standard.at_css('span').text.squish).to eq(text('ai_access.dictation.package.speech_outside_package'))
      expect(drawn.text).not_to include('Mistral')
    end

    # The pick keeps its place behind the package. In the lane the package decides.
    it 'ticks the standard beside a package, and says nothing of the access picked before' do
      create(:ai_credential, :speech)
      organisation.update!(Dictations::Choice.for(organisation).then { |choice| choice.columns_for(choice.offers.sole.key) })
      organisation.update!(ai_package: create(:ai_package, :with_tiers, active: true), ai_package_tier_key: 'fast')

      drawn = lane

      expect(chosen(drawn)).to eq(%w[standard])
      expect(drawn.at_css('#ai_dictation_withdrawn')).to be_nil
      expect(organisation.reload.speech_credential_id).to be_present
    end

    it 'stores the choice of the form it drew, writes the protocol and leads back to the page' do
      create(:ai_credential, :speech)
      offer = Dictations::Choice.for(organisation).offers.sole

      patch path, params: { choice: offer.key, selection_token: drawn_token, lane: 1 }

      expect(response).to redirect_to(organisation_ai_settings_path(organisation, anchor: 'ai_dictation'))
      expect(response).to have_http_status(:see_other)
      expect(flash[:notice]).to eq(text('flash.ai_dictation_access.saved'))
      expect(organisation.reload.speech_credential_id).to eq(offer.credential.id)
      expect(audit.sole).to have_attributes(actor_id: admin.id)

      follow_redirect!
      expect(page.at_css('#ai_dictation tr[data-feature=dictation]').css('td').map { |cell| cell.text.squish })
        .to eq(['voxtral-mini-transcribe-realtime-3', 'Mistral (EU) (api.mistral.ai)'])
      drawn = lane
      expect(lead(drawn)).to eq(text('ai_access.dictation.now.service', recipient: 'Mistral (EU) (api.mistral.ai)'))
      expect(chosen(drawn)).to eq([offer.key])
    end

    it 'switches dictation off and says so in the table of the areas and in the lane' do
      patch path, params: { choice: 'off', selection_token: drawn_token }
      follow_redirect!

      expect(organisation.reload.dictation_way).to eq('off')
      expect(page.at_css('#ai_areas tr[data-feature=dictation] td').text.squish).to eq(text('ai_access.dictation.kinds.off'))
      expect(lead(lane)).to eq(text('ai_access.dictation.now.off'))
    end

    it 'refuses a form that was drawn in front of other terms, and stores nothing' do
      speech = create(:ai_credential, :speech)
      token = drawn_token
      key = Dictations::Choice.for(organisation).offers.sole.key
      speech.update_columns(region: 'us')

      patch path, params: { choice: key, selection_token: token, lane: 1 }

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.media_type).to eq(Mime[:turbo_stream].to_s)
      drawn = page.at_css('turbo-stream[action=update][target=management_lane] .management-lane')
      expect(drawn.at_css('#ai_dictation_problem').text.strip).to eq(text('services.actors.save_ai_dictation_access.stale_selection'))
      expect(organisation.reload.speech_credential_id).to be_nil
      expect(audit).to be_empty

      # What it draws are the terms of today, and those can be chosen.
      offer = drawn.css('.ai-access__choice')[1]
      expect(offer.text).to include(text('ai_access.other'))
      patch path, params: { choice: offer.at_css('input')['value'], selection_token: drawn.at_css('[name=selection_token]')['value'], lane: 1 }
      expect(organisation.reload.speech_credential_id).to eq(speech.id)
    end

    it 'refuses a choice that is none, on the page of its own as well' do
      patch path, params: { choice: create(:ai_credential, :speech).id, selection_token: drawn_token }

      expect(response).to have_http_status(:unprocessable_content)
      expect(page.at_css('main #ai_dictation_problem').text.strip).to be_present
      expect(organisation.reload).to have_attributes(dictation_way: nil, speech_credential_id: nil)
    end

    it 'says that the chosen access is offered no more, with no choice ticked' do
      speech = create(:ai_credential, :speech)
      organisation.update!(Dictations::Choice.for(organisation).then { |choice| choice.columns_for(choice.offers.sole.key) })
      speech.update_columns(enabled: false)
      drawn = lane

      withdrawn = text('ai_access.dictation.withdrawn', recipient: 'Mistral (EU) (api.mistral.ai)')
      expect(drawn.at_css('#ai_dictation_withdrawn').text.squish).to eq(withdrawn)
      expect(chosen(drawn)).to be_empty
      expect(drawn.css('input[name=choice]')).to all(satisfy { |input| input.key?('required') })

      # Closed, the lane tells nobody. So the access in force says it, with the way there.
      get organisation_ai_settings_path(organisation)
      row = page.at_css("[data-current-access] .ai-access__rows > div:has(a[href='#{path}'])")
      expect(row.at_css('dd').text.squish).to eq(withdrawn)
    end

    describe 'while no access is set up' do
      before { without_an_access }

      it 'stands on the page itself, outside the comparison' do
        get organisation_ai_settings_path(organisation)

        expect(page.at_css('#ai_offers')).to be_present
        expect(page.at_css('#ai_offers #ai_dictation')).to be_nil
        box = page.at_css('#ai_dictation')
        expect(choices(box)).to eq(%w[standard device off])
        expect(box.css('[name=lane]')).to be_empty

        patch path, params: { choice: 'off', selection_token: box.at_css('[name=selection_token]')['value'] }
        expect(response).to redirect_to(organisation_ai_settings_path(organisation, anchor: 'ai_dictation'))
        expect(organisation.reload.dictation_way).to eq('off')
      end

      it 'leads there from the address of the lane, also with a refusal' do
        get path
        expect(response).to redirect_to(organisation_ai_settings_path(organisation, anchor: 'ai_dictation'))

        patch path, params: { choice: 'off', selection_token: 'stale' }
        expect(response).to redirect_to(organisation_ai_settings_path(organisation, anchor: 'ai_dictation'))
        expect(response).to have_http_status(:see_other)
        expect(flash[:alert]).to eq(text('services.actors.save_ai_dictation_access.stale_selection'))
        expect(organisation.reload.dictation_way).to be_nil
      end
    end

    it 'stands in the protocol with what it was and what it is' do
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
    expect(lane).to be_present

    patch path, params: { choice: 'off', selection_token: token }

    expect(response).to have_http_status(:redirect)
    expect(organisation.reload.dictation_way).to be_nil
  end

  AiAccessSenders::REFUSED.each do |sender, kind|
    it "shows nothing to #{sender}" do
      sign_in(ai_access_person(kind, organisation)) if kind
      expect(lane).to be_nil
      expect(response).to have_http_status(:redirect)
      expect(response).not_to redirect_to(organisation_ai_settings_path(organisation, anchor: 'ai_dictation'))
    end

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
