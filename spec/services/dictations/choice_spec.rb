# frozen_string_literal: true

require 'rails_helper'

# What:  the choice an organisation has for its microphone button: what is offered,
#        what is chosen, what a key of the form stores and what is in force.
# Why:   a speech access of the platform names who hears a person's voice. The form
#        shows its terms, and a key that was drawn in front of other terms must name
#        nothing any more.
RSpec.describe Dictations::Choice, :ci_guard do
  let(:organisation) { create(:organisation, ai_enabled: true) }

  def choice = described_class.for(Organisation.find(organisation.id))

  def pick(credential)
    offer = choice.offers.find { |candidate| candidate.credential == credential }
    organisation.update!(choice.columns_for(offer.key))
  end

  def own_key(provider: 'anthropic')
    organisation.update_columns(ai_provider: provider)
    organisation.update!(ai_access_token: 'own-key')
  end

  def on_package
    embedding = create(:ai_credential, :openai_compatible, :embedding_only, :eu_company, :not_metered)
    package = create(:ai_package, jurisdiction: AiPackage::EU_NATIVE, embedding_credential: embedding)
    package.tiers.destroy_all
    create(:ai_package_tier, ai_package: package, key: AiPackageTier::DEFAULT_KEY,
                             chat_credential: create(:ai_credential, :openai_compatible, :chat_only, :eu_company, :not_metered))
    organisation.update_columns(ai_package_id: package.id, ai_package_tier_key: AiPackageTier::DEFAULT_KEY)
  end

  describe 'what can be chosen' do
    it 'is the standard, the device and off where the operator has no speech access' do
      expect(choice.offers).to be_empty
      expect(choice.keys).to eq(%w[standard device off])
    end

    it 'adds every usable speech access of the operator, by a key that is no id' do
      speech = create(:ai_credential, :speech)
      create(:ai_credential, :speech, enabled: false)
      create(:ai_credential, :openai_compatible, :chat_only, :not_metered)

      offer = choice.offers.sole
      expect(offer).to have_attributes(credential: speech, recipient: 'Mistral (EU) (api.mistral.ai)', seat: true, processing: true)
      expect(offer.key).to match(/\A\h{64}\z/)
      expect(choice.keys).to eq(['standard', offer.key, 'device', 'off'])
      expect(choice.keys.join).not_to include(speech.id)
    end

    it 'says of an access where it sits and computes, and unknown where nobody recorded it' do
      create(:ai_credential, :speech, region: 'us', company_domicile: 'non_eu', created_at: 2.days.ago)
      create(:ai_credential, :speech, region: nil, company_domicile: nil, created_at: 1.day.ago)

      expect(choice.offers.map { |offer| [offer.seat, offer.processing] }).to eq([[false, false], [nil, nil]])
    end

    it 'offers no access beside a package' do
      create(:ai_credential, :speech)
      on_package

      expect(choice.offers).to be_empty
      expect(choice.keys).to eq(%w[standard device off])
    end

    # The one rule of Lalabase::Llm::Factory: a package of the kind `custom` governs nothing.
    it 'still offers the accesses beside a package that governs nothing, and calls nobody packaged' do
      speech = create(:ai_credential, :speech)
      on_package
      AiPackage.find(organisation.reload.ai_package_id).update_columns(kind: 'custom')

      expect(choice).not_to be_packaged
      expect(choice.offers.map(&:credential)).to eq([speech])
    end

    # Nothing to pick, but a name to read.
    it 'names the access a package hands on as its standard, whatever is chosen' do
      speech = create(:ai_credential, :speech, included_in_quota: true)
      expect(choice).not_to be_packaged
      on_package
      expect(choice).to be_packaged

      Prosopite.pause do
        [nil, 'device', 'off'].each do |way|
          organisation.update!(dictation_way: way)
          expect(choice.standard_state).to have_attributes(kind: :service, recipient: 'Mistral (EU) (api.mistral.ai)'), way.inspect
          expect(choice.standard_state.offer).to have_attributes(credential: speech, seat: true, processing: true, counted?: true), way.inspect
        end
      end
    end

    it 'says of the standard why nobody hears: no access, or none that keeps what the package says' do
      on_package

      Prosopite.pause do
        expect(choice.standard_state).to have_attributes(kind: :device, offer: nil, reason: :speech_not_set_up)

        create(:ai_credential, :speech, region: 'us')
        expect(choice.standard_state).to have_attributes(kind: :device, offer: nil, reason: :speech_outside_package)
      end
    end

    # Each of these is a sentence of the form.
    it 'names an offer by another key once one of its terms changes' do
      speech = create(:ai_credential, :speech)
      keys = [choice.offers.sole.key]
      Prosopite.pause do
        [{ display_name: 'Voice service' }, { company_domicile: 'non_eu' }, { region: 'us' }, { included_in_quota: !speech.included_in_quota }].each do |change|
          speech.update_columns(**change)
          keys << choice.offers.sole.key
        end
      end

      expect(keys.uniq.size).to eq(5)
    end

    # Without one of these the operator could move the voice behind a name that stays.
    it 'names an offer by another key once another service answers behind the same name, seat and processing' do
      speech = create(:ai_credential, :speech, display_name: 'Voice service', company_domicile: 'eu', region: 'eu')
      before = choice.offers.sole
      speech.update_columns(provider: 'openai', api_base: nil)
      after = choice.offers.sole

      expect(after.credential.speech_service).to eq(Lalabase::Speech::OpenAiProtocol)
      expect(after.key).not_to eq(before.key)
    end

    it 'tells two accesses apart that say the same, and offers the older one first' do
      younger = create(:ai_credential, :speech, created_at: 1.day.ago)
      older = create(:ai_credential, :speech, created_at: 2.days.ago)

      expect(choice.offers.map(&:credential)).to eq([older, younger])
      expect(choice.offers.map(&:key).uniq.size).to eq(2)
      pick(younger)
      expect(choice.chosen.credential).to eq(younger)
    end

    it 'offers no access whose service the code does not speak to' do
      create(:ai_credential, :speech).update_columns(api_base: 'https://voice.example.com/v1')

      expect(choice.offers).to be_empty
    end
  end

  describe 'what is chosen' do
    it 'is the standard for an organisation that chose nothing' do
      expect(choice).to have_attributes(key: 'standard', kind: 'standard', chosen: nil, withdrawn: nil)
    end

    it 'is the device or off by their names' do
      Prosopite.pause do
        %w[device off].each do |way|
          organisation.update!(dictation_way: way)
          expect(choice).to have_attributes(key: way, kind: way)
        end
      end
    end

    it 'is the offer of the access that was picked' do
      speech = create(:ai_credential, :speech)
      pick(speech)

      current = choice
      expect(current).to have_attributes(kind: 'platform', withdrawn: nil, key: current.offers.sole.key)
      expect(current.chosen.credential).to eq(speech)
    end

    it 'is none of the keys once the picked access is switched off, and its name is kept for the page' do
      speech = create(:ai_credential, :speech)
      pick(speech)
      speech.update_columns(enabled: false)

      expect(choice).to have_attributes(key: nil, kind: 'platform', chosen: nil, withdrawn: 'Mistral (EU) (api.mistral.ai)')
    end

    it 'is none of the keys once a term of the picked access changed, though it is still offered' do
      speech = create(:ai_credential, :speech)
      pick(speech)
      speech.update_columns(region: 'us')

      current = choice
      expect(current).to have_attributes(key: nil, kind: 'platform', chosen: nil, withdrawn: 'Mistral (EU) (api.mistral.ai)')
      expect(current.offers.sole.credential).to eq(speech)
      expect(current.state).to have_attributes(kind: :device, reason: :speech_choice_unavailable)
    end

    it 'keeps the stored name of a picked access whose service the code does not speak to any more' do
      speech = create(:ai_credential, :speech, display_name: 'Voice service')
      pick(speech)
      speech.update_columns(api_base: 'https://voice.example.com/v1')

      expect(choice).to have_attributes(key: nil, chosen: nil, withdrawn: 'Voice service')
    end

    it 'rests while a package governs' do
      speech = create(:ai_credential, :speech)
      pick(speech)
      on_package

      expect(choice).to have_attributes(key: 'standard', kind: 'standard', chosen: nil, withdrawn: nil)
    end
  end

  describe 'what a key of the form stores' do
    it 'clears the pick for the standard and names the way for the device and off' do
      create(:ai_credential, :speech)

      expect(choice.columns_for('standard')).to eq(dictation_way: nil, speech_credential_id: nil, speech_terms: nil)
      expect(choice.columns_for('device')).to eq(dictation_way: 'device', speech_credential_id: nil, speech_terms: nil)
      expect(choice.columns_for('off')).to eq(dictation_way: 'off', speech_credential_id: nil, speech_terms: nil)
    end

    it 'names the credential and the terms it was offered under for the key of an offer' do
      speech = create(:ai_credential, :speech)

      current = choice
      key = current.offers.sole.key
      expect(current.columns_for(key)).to eq(dictation_way: nil, speech_credential_id: speech.id, speech_terms: key)
    end

    it 'stores nothing for the id of a credential, a key of other terms, or anything else' do
      speech = create(:ai_credential, :speech)
      before = choice.offers.sole.key
      speech.update_columns(region: 'us')

      current = choice
      [speech.id, before, '', nil, 'platform', ['device'], { 'device' => '1' }, 7].each do |key|
        expect(current.columns_for(key)).to be_nil, key.inspect
      end
    end
  end

  describe 'what is in force' do
    it 'is the service of the access where one hears' do
      create(:ai_credential, :speech)

      expect(choice.state).to have_attributes(kind: :service, recipient: 'Mistral (EU) (api.mistral.ai)', reason: nil,
                                              model: Lalabase::Llm::Factory.for_feature(:dictation, organisation).model,
                                              address: Lalabase::Llm::Factory.speech_recipient(organisation).key)
    end

    it 'is the device where no service hears, with the reason for it' do
      own_key

      expect(choice.state).to have_attributes(kind: :device, recipient: nil, address: nil, model: nil, reason: :own_key_without_speech)
    end

    it 'is off where it was switched off' do
      organisation.update!(dictation_way: 'off')

      expect(choice.state).to have_attributes(kind: :off, reason: :dictation_off)
    end

    # Everybody in the demo is the same person, so nobody hears there, the browser included.
    it 'is nothing in the public demo, whatever was chosen' do
      create(:ai_credential, :speech)
      allow(Lalabase::Demo).to receive(:enabled?).and_return(true)

      Prosopite.pause do
        [nil, 'device', 'off'].each do |way|
          organisation.update!(dictation_way: way)
          expect(choice.state).to have_attributes(kind: :none, recipient: nil, model: nil), way.inspect
          expect(choice.standard_state.kind).to eq(:none)
        end
      end
    end

    it 'does not ask whether the AI is switched on: the page says that elsewhere' do
      organisation.update!(ai_enabled: false)

      expect(choice.state.kind).to eq(:device)
    end

    it 'says what the standard would be beside a choice of its own, and writes nothing for it' do
      own_key(provider: 'openai')
      organisation.update!(dictation_way: 'off')

      # On an own key nothing of the platform stands behind the service, so no terms either.
      expect(choice.standard_state).to have_attributes(kind: :service, recipient: 'OpenAI (GPT)', offer: nil)
      expect(organisation.reload.dictation_way).to eq('off')
      expect(Organisation.count).to eq(1)
    end
  end

  describe 'the terms a form is signed with' do
    delegate :terms, to: :choice

    it 'change with the choice, with an offer and with what the standard means' do
      seen = [terms]
      Prosopite.pause do
        speech = create(:ai_credential, :speech)
        seen << terms
        speech.update_columns(display_name: 'Voice service')
        seen << terms
        organisation.update!(dictation_way: 'device')
        seen << terms
        own_key
        seen << terms
      end

      expect(seen.uniq.size).to eq(5)
    end

    # Beside a package nothing is offered, but the form says of the standard who hears,
    # where that is and whether it counts. The package here promises no place, so the
    # access stays its standard whatever is recorded of it.
    it 'change with every term of the access a package hands on' do
      speech = create(:ai_credential, :speech, included_in_quota: false)
      on_package
      AiPackage.find(organisation.reload.ai_package_id).update_columns(jurisdiction: AiPackage::NON_EU)
      AiCredential.where.not(id: speech.id).update_all(company_domicile: 'non_eu', region: 'us')
      seen = [terms]
      Prosopite.pause do
        [{ included_in_quota: true }, { display_name: 'Voice service' }, { company_domicile: nil }, { region: nil }].each do |change|
          speech.update_columns(**change)
          expect(choice.standard_state.kind).to eq(:service)
          seen << terms
        end
      end

      expect(seen.uniq.size).to eq(5)
    end

    # Two sentences of the form, and nothing else of the state tells them apart.
    it 'change with the reason why nobody hears through a package' do
      on_package
      nobody = terms
      Prosopite.pause { create(:ai_credential, :speech, region: 'us') }

      expect(choice.standard_state).to have_attributes(kind: :device, address: nil, offer: nil)
      expect(terms).not_to eq(nobody)
    end

    # No credential of the operator tells these two apart, only who hears.
    it 'change where an own key is one of another service' do
      own_key(provider: 'openai')
      before = choice
      signed = before.terms
      organisation.update_columns(ai_provider: 'openai_compatible', ai_api_base: 'https://api.mistral.ai/v1')

      expect([before, choice].map { |one| one.standard_state.kind }).to eq(%i[service service])
      expect(terms).not_to eq(signed)
    end

    # The reason is the same word in both, the sentence is not: the browser, or nobody.
    it 'change where the browser does not hear either' do
      on_package
      signed = terms
      allow(Lalabase::Demo).to receive(:enabled?).and_return(true)

      expect(choice.standard_state).to have_attributes(kind: :none, reason: :speech_not_set_up)
      expect(terms).not_to eq(signed)
    end

    it 'are the same for the same state, and belong to one organisation' do
      create(:ai_credential, :speech)

      first = terms
      expect(Prosopite.pause { terms }).to eq(first)
      expect(described_class.for(create(:organisation, ai_enabled: true)).terms).not_to eq(first)
    end
  end
end
