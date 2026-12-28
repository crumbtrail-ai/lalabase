# frozen_string_literal: true

require 'rails_helper'

# What:  whom the voice of a person goes to (Factory#speech_access, the lane
#        :speech of the registry row :dictation), for every way an organisation
#        can have its AI set up.
# Why:   a voice is the most personal thing this application sends anywhere. It
#        goes to a service the organisation chose, or to the one of the operator
#        where the organisation left that choice to them, and never past a choice:
#        not past an own key, not past what a package promises.
RSpec.describe Lalabase::Llm::Factory, :ci_guard do
  let(:organisation) { create(:organisation, ai_enabled: true) }

  def route
    described_class.for_feature(:dictation, organisation)
  end

  # Gate and routing are asked together: the gate is only worth something while it
  # says what the routing does.
  def reason
    availability = Organisation.find(organisation.id).ai_available_for?(:dictation)
    expect { route }.to raise_error(described_class::MissingCredentialError) unless availability.available?
    expect(described_class.speech_recipient(organisation)).to be_nil unless availability.available?
    availability.reason
  end

  def expect_available
    expect(Organisation.find(organisation.id).ai_available_for?(:dictation)).to be_available
  end

  context 'without a key or a package of its own' do
    it 'has no live speech recognition until the operator sets one up' do
      create(:ai_credential, :active)
      create(:ai_credential, :openai_compatible, :not_metered)

      expect(reason).to eq(:speech_not_set_up)
    end

    it "goes to the operator's speech credential, with its key and its model" do
      credential = create(:ai_credential, :speech)

      expect_available
      expect(route).to have_attributes(protocol: Lalabase::Speech::MistralProtocol, credential: credential, provider_name: 'openai_compatible',
                                       api_key: 'speech-token-1234567890', model: 'voxtral-mini-transcribe-realtime-3')
      expect(route.recipient.label).to eq('Mistral (EU) (api.mistral.ai)')
    end

    it 'takes the oldest enabled one' do
      oldest = create(:ai_credential, :speech, enabled: false, created_at: 3.days.ago)
      older = create(:ai_credential, :speech, created_at: 2.days.ago)
      create(:ai_credential, :speech, created_at: 1.day.ago)

      expect(route.credential).to eq(older)
      oldest.update!(enabled: true)
      expect(route.credential).to eq(oldest)
    end

    it 'passes over a stored credential whose service the code no longer speaks to' do
      gone = create(:ai_credential, :speech, created_at: 2.days.ago)
      gone.update_column(:api_base, 'https://speech.example.com/v1')
      expect(reason).to eq(:speech_not_set_up)

      standing = create(:ai_credential, :speech)
      expect(route.credential).to eq(standing)
    end

    context 'on the system credential of the provider it chose' do
      def openai_speech(**attributes)
        create(:ai_credential, :speech, provider: 'openai', api_base: nil, default_model: 'gpt-live-transcribe',
                                        display_name: 'OpenAI', region: 'us', company_domicile: 'non_eu', **attributes)
      end

      def chats_on(**place)
        organisation.update_columns(ai_provider: 'openai_compatible')
        create(:ai_credential, :openai_compatible, :chat_only, :active, :not_metered, **place)
      end

      it 'never sends the voice out of the EU where its chat stays in it, by seat or by processing' do
        [{ company_domicile: 'eu', region: 'eu' }, { company_domicile: 'eu', region: 'us' },
         { company_domicile: 'non_eu', region: 'eu' }].each do |place|
          Prosopite.pause do
            AiCredential.delete_all
            chats_on(**place)
            openai_speech

            expect(reason).to eq(:speech_outside_choice), place.inspect
          end
        end
      end

      it 'takes the next operator credential that stays where the chat stays' do
        chats_on(company_domicile: 'eu', region: 'eu')
        openai_speech(created_at: 2.days.ago)
        european = create(:ai_credential, :speech, created_at: 1.day.ago)

        expect_available
        expect(route.credential).to eq(european)
      end

      it 'counts a service nobody placed as outside' do
        chats_on(company_domicile: 'eu', region: 'eu')
        create(:ai_credential, :speech, region: nil)

        expect(reason).to eq(:speech_outside_choice)
      end

      it 'reads where Vertex processes from its location, not from its region' do
        organisation.update_columns(ai_provider: 'google')
        vertex = create(:ai_credential, :google, :active, :not_metered, company_domicile: 'non_eu', region: nil)
        openai_speech

        expect(reason).to eq(:speech_outside_choice)

        vertex.update!(additional_config: vertex.additional_config.merge('location' => 'us-central1'))
        expect_available
      end

      it 'keeps nothing a chat outside the EU never promised' do
        chats_on(company_domicile: 'non_eu', region: 'us')
        speech = openai_speech

        expect_available
        expect(route.credential).to eq(speech)
      end
    end

    it 'is closed in the public demo' do
      create(:ai_credential, :speech)
      allow(Lalabase::Demo).to receive(:enabled?).and_return(true)

      expect(reason).to eq(:speech_not_set_up)
    end
  end

  context 'with a key of its own' do
    before { create(:ai_credential, :speech) }

    it 'goes to OpenAI on an OpenAI key, with that key and no credential of the operator' do
      organisation.update!(ai_provider: 'openai', ai_access_token: 'sk-own-key')

      expect_available
      expect(route).to have_attributes(protocol: Lalabase::Speech::OpenAiProtocol, api_key: 'sk-own-key', credential: nil,
                                       model: Lalabase::Speech::OpenAiProtocol::DEFAULT_MODEL, provider_name: 'openai')
    end

    it 'goes to Mistral on a Mistral key' do
      organisation.update!(ai_provider: 'openai_compatible', ai_api_base: 'https://api.mistral.ai/v1', ai_access_token: 'own-key')

      expect(route).to have_attributes(protocol: Lalabase::Speech::MistralProtocol, api_key: 'own-key', credential: nil)
    end

    it "goes nowhere on the key of anybody else, and not to the operator's service either" do
      [{ ai_provider: 'anthropic', ai_api_base: nil },
       { ai_provider: 'openai_compatible', ai_api_base: 'https://llm.example.com/v1' }].each do |own|
        Prosopite.pause do
          organisation.update_columns(**own)
          organisation.update!(ai_access_token: 'own-key')

          expect(reason).to eq(:own_key_without_speech), own.inspect
        end
      end
    end
  end

  context 'on a package' do
    let(:chat) { create(:ai_credential, :openai_compatible, :chat_only, :eu_company, :not_metered) }

    def on_package(jurisdiction: AiPackage::EU_NATIVE)
      embedding = create(:ai_credential, :openai_compatible, :embedding_only, :eu_company, :not_metered)
      package = create(:ai_package, jurisdiction: jurisdiction, embedding_credential: embedding)
      package.tiers.destroy_all
      create(:ai_package_tier, ai_package: package, key: AiPackageTier::DEFAULT_KEY, chat_credential: chat)
      organisation.update_columns(ai_package_id: package.id, ai_package_tier_key: AiPackageTier::DEFAULT_KEY)
      organisation.reload
      package.reload
    end

    it "goes to the operator's service when that keeps what the package says" do
      on_package
      credential = create(:ai_credential, :speech)

      expect_available
      expect(route.credential).to eq(credential)
    end

    it 'goes nowhere when the service sits or works elsewhere, or when nobody recorded where' do
      on_package
      speech = create(:ai_credential, :speech)

      [{ region: 'us' }, { region: nil }, { company_domicile: 'non_eu' }, { company_domicile: nil }].each do |place|
        Prosopite.pause do
          speech.update_columns(region: 'eu', company_domicile: 'eu', **place)
          expect(reason).to eq(:speech_outside_package), place.inspect
        end
      end
    end

    it 'takes the next one that does' do
      on_package
      create(:ai_credential, :speech, region: 'us', created_at: 2.days.ago)
      fitting = create(:ai_credential, :speech, created_at: 1.day.ago)

      expect(route.credential).to eq(fitting)
    end

    it 'leaves a key of the organisation alone, as its chat does' do
      on_package
      organisation.update_columns(ai_provider: 'anthropic')
      organisation.update!(ai_access_token: 'left-over-key')
      credential = create(:ai_credential, :speech)

      expect(route.credential).to eq(credential)
    end
  end

  # What an administrator chose for the microphone button comes before the access
  # (Dictations::Choice).
  context 'with a choice of the organisation for its microphone button' do
    def own_key(provider: 'anthropic')
      organisation.update_columns(ai_provider: provider)
      organisation.update!(ai_access_token: 'own-key')
    end

    def on_device? = described_class.speech_on_device?(Organisation.find(organisation.id))

    it 'hears nobody where it is switched off, whatever service is there' do
      create(:ai_credential, :speech)
      organisation.update!(dictation_way: 'off')

      expect(reason).to eq(:dictation_off)
      expect(on_device?).to be(false)
    end

    it 'leaves it to the browser where the device was chosen, and sends nothing to a service that is there' do
      create(:ai_credential, :speech)
      organisation.update!(dictation_way: 'device')

      expect(reason).to eq(:dictation_on_device)
      expect(on_device?).to be(true)
    end

    it 'goes to the speech credential of the operator that was picked, beside an own key that has none' do
      own_key
      create(:ai_credential, :speech, created_at: 2.days.ago)
      picked = create(:ai_credential, :speech, display_name: 'Voice service', created_at: 1.day.ago)
      expect(reason).to eq(:own_key_without_speech)

      organisation.update!(speech_credential: picked)

      expect_available
      expect(route).to have_attributes(credential: picked, api_key: 'speech-token-1234567890', protocol: Lalabase::Speech::MistralProtocol)
      expect(route.recipient.label).to eq('Voice service (api.mistral.ai)')
      expect(on_device?).to be(false)
    end

    # The pick was made in front of its terms, so it is no quiet way past the chat.
    it 'goes to the picked credential also where it leaves the EU the chat stays in' do
      organisation.update_columns(ai_provider: 'openai_compatible')
      create(:ai_credential, :openai_compatible, :chat_only, :active, :not_metered, company_domicile: 'eu', region: 'eu')
      outside = create(:ai_credential, :speech, region: 'us', company_domicile: 'non_eu')
      expect(reason).to eq(:speech_outside_choice)

      organisation.update!(speech_credential: outside)

      expect(route.credential).to eq(outside)
    end

    it 'goes to nobody else once the picked credential is switched off, and the browser hears' do
      own_key
      picked = create(:ai_credential, :speech)
      create(:ai_credential, :speech)
      organisation.update!(speech_credential: picked)
      picked.update_columns(enabled: false)

      expect(reason).to eq(:speech_choice_unavailable)
      expect(on_device?).to be(true)
    end

    it 'is the standard again once the picked credential is deleted' do
      own_key(provider: 'openai')
      picked = create(:ai_credential, :speech)
      organisation.update!(speech_credential: picked)
      picked.destroy!

      expect(organisation.reload.speech_credential_id).to be_nil
      expect(route).to have_attributes(protocol: Lalabase::Speech::OpenAiProtocol, api_key: 'own-key', credential: nil)
    end

    it 'leaves a pick alone while a package governs, which admits for itself' do
      embedding = create(:ai_credential, :openai_compatible, :embedding_only, :eu_company, :not_metered)
      package = create(:ai_package, jurisdiction: AiPackage::EU_NATIVE, embedding_credential: embedding)
      package.tiers.destroy_all
      create(:ai_package_tier, ai_package: package, key: AiPackageTier::DEFAULT_KEY,
                               chat_credential: create(:ai_credential, :openai_compatible, :chat_only, :eu_company, :not_metered))
      outside = create(:ai_credential, :speech, region: 'us', company_domicile: 'non_eu', created_at: 2.days.ago)
      inside = create(:ai_credential, :speech, created_at: 1.day.ago)
      organisation.update_columns(ai_package_id: package.id, ai_package_tier_key: AiPackageTier::DEFAULT_KEY, speech_credential_id: outside.id)
      organisation.reload

      expect(route.credential).to eq(inside)
    end
  end

  # Where no service listens, the browser may recognise the speech itself.
  describe 'the browser on the device' do
    def on_device?(record = Organisation.find(organisation.id)) = described_class.speech_on_device?(record)

    it 'hears where the operator set up no speech recognition' do
      expect(reason).to eq(:speech_not_set_up)
      expect(on_device?).to be(true)
    end

    it 'hears beside an own key whose provider has no speech recognition' do
      organisation.update_columns(ai_provider: 'anthropic')
      organisation.update!(ai_access_token: 'own-key')
      create(:ai_credential, :speech)

      expect(reason).to eq(:own_key_without_speech)
      expect(on_device?).to be(true)
    end

    it 'does not hear where a service does' do
      create(:ai_credential, :speech)

      expect_available
      expect(on_device?).to be(false)
    end

    it 'hears nothing while the AI of the organisation is off, also where the device was chosen' do
      organisation.update!(ai_enabled: false, dictation_way: 'device')

      expect(on_device?).to be(false)
      expect(described_class.speech_left_to_device?(organisation)).to be(true)
      expect(on_device?(nil)).to be(false)
    end

    it 'hears nothing in the public demo' do
      allow(Lalabase::Demo).to receive(:enabled?).and_return(true)
      organisation.update!(dictation_way: 'device')

      expect(on_device?).to be(false)
    end

    it 'covers every reason for which no service listens, and none that somebody decided' do
      expect(described_class::WITHOUT_SERVICE).to match_array(%i[speech_not_set_up own_key_without_speech speech_outside_package
                                                                 speech_outside_choice speech_choice_unavailable])
      expect(described_class::WITHOUT_SERVICE - Lalabase::Llm::FeatureRegistry::REASONS).to be_empty
    end
  end

  describe 'the gates in front of it' do
    it 'raises for an organisation that has not switched its AI on, before anything else' do
      organisation.update!(ai_enabled: false)

      expect { route }.to raise_error(Lalabase::Llm::AiDisabledError)
      expect(Organisation.find(organisation.id).ai_available_for?(:dictation).reason).to eq(:ai_disabled)
    end

    it "asks the budget for the operator's credential and never for an own key" do
      allow(Lalabase::Llm::QuotaLedger).to receive(:for).and_return(instance_double(Lalabase::Llm::QuotaLedger, hard_exhausted?: true))
      create(:ai_credential, :speech)
      expect { route }.to raise_error(Lalabase::Llm::QuotaExceededError)

      organisation.update!(ai_provider: 'openai', ai_access_token: 'sk-own-key')
      expect(route.credential).to be_nil
    end
  end

  describe 'the recipient named to the person' do
    it 'is another key for another service, another credential or another name' do
      credential = create(:ai_credential, :speech)
      keys = [described_class.speech_recipient(organisation).key]
      credential.update!(display_name: 'Voice service')
      keys << described_class.speech_recipient(organisation).key
      organisation.update!(ai_provider: 'openai', ai_access_token: 'sk-own-key')
      keys << described_class.speech_recipient(organisation).key

      expect(keys.uniq.size).to eq(3)
      expect(route.recipient.key).to eq(keys.last)
    end
  end

  it 'never shows the key of a route' do
    create(:ai_credential, :speech)
    found = route

    expect("#{found} #{found.inspect} #{[found].inspect}").not_to include('speech-token')
  end
end
