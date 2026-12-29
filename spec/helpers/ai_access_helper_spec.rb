# frozen_string_literal: true

require 'rails_helper'

# The words of the access page: what each area is told to use and who gets its data.
RSpec.describe AiAccessHelper, type: :helper do
  it 'keeps an unknown location apart from one outside the EU' do
    expect([true, false, nil].map { |value| helper.ai_axis_label(value) })
      .to eq(%w[eu other unknown].map { |key| I18n.t("ai_access.#{key}") })
    expect { helper.ai_axis_label('eu') }.to raise_error(KeyError)
  end

  it 'shows the stated region and falls back to what the credentials say' do
    { 'eu' => 'EU', 'Frankreich' => 'Frankreich', '' => I18n.t('ai_access.unknown'), nil => I18n.t('ai_access.unknown') }
      .each do |region, words|
      package = instance_double(AiPackage, processing_region: region, processing_axis: nil)
      expect(helper.ai_access_region(package)).to eq(words)
    end
  end

  describe '#ai_access_problem' do
    let(:failed) { build(:organisation, ai_connection_status: Organisation::AI_CONNECTION_FAILED) }
    let(:last_check) { I18n.t('views.organisations.ai_settings.packages.custom.access_failed') }

    it 'names a task that cannot run before the verdict of the last check' do
      expect(helper.ai_access_problem(failed, { chat: :missing_tier })).to eq(I18n.t('shared.ai.unavailable.missing_tier'))
      expect(helper.ai_access_problem(failed, {})).to eq(last_check)
    end

    it 'names nothing for an access that passed its check or was never checked' do
      [Organisation::AI_CONNECTION_OK, nil].each do |status|
        failed.ai_connection_status = status
        expect(helper.ai_access_problem(failed, {})).to be_nil
      end
    end
  end

  # An area that stands in no group is missing from the page without anybody noticing,
  # and with it the answer to who gets its data.
  it 'shows every feature of the registry in exactly one group, under a name of its own' do
    shown = described_class::AREA_GROUPS.values.flatten
    expect(shown).to match_array(Lalabase::Llm::FeatureRegistry.all.map(&:key))
    %i[de en].each do |locale|
      names = shown.map { |feature| I18n.t!("ai_access.tasks.#{feature}", locale:) }
      expect(names.uniq).to eq(names)
      described_class::AREA_GROUPS.each_key { |group| expect(I18n.t!("ai_access.groups.#{group}", locale:)).to be_present }
    end
  end

  describe '#ai_access_title' do
    let(:key) { "sk-ant-#{'a' * 95}" }

    it 'is the name of the package, whatever own key rests beside it' do
      own = build(:organisation, ai_provider: 'anthropic', ai_access_token: key)
      expect(helper.ai_access_title(own, build(:ai_package, name: 'Paket A'))).to eq('Paket A')
    end

    it 'says that no key for the chat is stored where only the search has an access' do
      expect(helper.ai_access_title(build(:organisation, ai_provider: 'anthropic', ai_access_token: nil), nil)).to eq(I18n.t('ai_access.no_chat_key'))
    end

    # The name of the provider alone would not say who gets the content.
    it 'names the host of a service somebody typed' do
      own = build(:organisation, ai_provider: 'openai_compatible', ai_access_token: key, ai_api_base: 'https://ki.example.com/v1', preferred_chat_model: 'm-1')
      expect(helper.ai_access_title(own, nil))
        .to eq(I18n.t('ai_access.own_at', provider: "#{AiCredential.provider_display_names['openai_compatible']} (ki.example.com)"))
    end
  end

  describe '#ai_access_destination' do
    let(:organisation) { build(:organisation, ai_provider: 'anthropic', ai_access_token: "sk-ant-#{'a' * 95}", preferred_chat_model: 'claude-opus-5-6') }

    it 'says where the company of a native provider sits, and nothing about a service somebody typed' do
      expect(helper.ai_access_destination(organisation, nil)).to eq(I18n.t('ai_access.goes_to_outside', recipient: 'Anthropic (Claude)'))
      organisation.assign_attributes(ai_provider: 'openai_compatible', ai_api_base: 'https://ki.example.com/v1')
      expect(helper.ai_access_destination(organisation, nil)).to eq(I18n.t('ai_access.goes_to', recipient: "#{AiCredential.provider_display_names['openai_compatible']} (ki.example.com)"))
    end

    it 'names the provider of a key without a model, but no recipient: nobody gets anything yet' do
      organisation.preferred_chat_model = nil
      expect(helper.ai_access_title(organisation, nil)).to eq(I18n.t('ai_access.own_at', provider: 'Anthropic (Claude)'))
      expect(helper.ai_access_destination(organisation, nil)).to be_nil
    end

    it 'names every recipient of a package once, with the seat only where all of them are classified' do
      package = create(:ai_package, :with_tiers)
      recipient = Lalabase::Llm::Factory.credential_recipient_label(package.referenced_credentials.first)
      { true => :goes_to_eu, false => :goes_to_outside, nil => :goes_to }.each do |seat, key|
        allow(package).to receive(:company_axis).and_return(seat)
        expect(helper.ai_access_destination(organisation, package)).to eq(I18n.t("ai_access.#{key}", recipient:))
      end
    end
  end

  describe '#ai_area_model_options' do
    def catalogue(*models) = instance_double(Lalabase::Llm::ModelCatalogue::Result, models: models.map { |id, label| double(id:, label:) })

    it 'puts the standard first and names a model alone where the name is unambiguous' do
      options = helper.ai_area_model_options(catalogue(%w[m-1 One], %w[m-2 Two], %w[m-2b Two]), nil)
      expect(options).to eq([[I18n.t('ai_access.standard'), ''], %w[One m-1], ['Two (m-2)', 'm-2'], ['Two (m-2b)', 'm-2b']])
    end

    it 'keeps a chosen model the list does not name, and says so' do
      options = helper.ai_area_model_options(catalogue(%w[m-1 One]), 'gone', blank: nil)
      expect(options).to eq([[I18n.t('views.organisations.ai_overview.configuration.model_not_listed_option', model: 'gone'), 'gone'], %w[One m-1]])
    end
  end

  describe '#ai_area_tier_options' do
    let(:package) { create(:ai_package, :with_tiers) }
    let(:options) { ->(chosen) { helper.ai_area_tier_options(package, chosen) } }

    it 'offers the tiers that work with the recipient of each' do
      expect(options.call('fast').map(&:second)).to eq(AiPackageTier::KEYS)
      expect(options.call('fast').map { |option| option.third.dig(:data, :recipient) })
        .to eq(AiPackageTier::KEYS.map { |key| Lalabase::Llm::Factory.tier_recipient_label(package.tier_for(key)) })
    end

    # Empty and required: the browser asks for a choice before it sends the form.
    it 'keeps a stored tier that does not work any more readable, but not as a choice' do
      package.tier_for('fast').chat_credential.enabled = false
      expect(options.call('fast').first.first(2)).to eq([I18n.t('ai_access.tier_gone', tier: package.tier_for('fast').label), ''])
      expect(options.call('fast').drop(1).map(&:second)).to eq(AiPackageTier::KEYS - ['fast'])
      expect(options.call(nil).first.first(2)).to eq([I18n.t('ai_access.tier_prompt'), ''])
    end

    it 'names such a tier as the package does, and by its usual name once it is gone' do
      package.tier_for('fast').label = 'Blitz'
      package.tier_for('fast').chat_credential.enabled = false
      expect(options.call('fast').first.first).to eq(I18n.t('ai_access.tier_gone', tier: 'Blitz'))

      package.tiers.delete(package.tier_for('fast'))
      expect(options.call('fast').first.first).to eq(I18n.t('ai_access.tier_gone', tier: AiPackageTier.default_label('fast')))
    end
  end

  it 'says that a package finds content only with a model and an access that can be used for it' do
    package = build(:ai_package)
    expect(helper.ai_offer_finds_content?(package)).to be(true)
    package.embedding_credential.enabled = false
    expect(helper.ai_offer_finds_content?(package)).to be(false)
    expect(helper.ai_offer_finds_content?(build(:ai_package, embedding_credential: nil))).to be(false)
    expect(helper.ai_offer_finds_content?(build(:ai_package, embedding_model: nil))).to be(false)
  end

  describe '#ai_finding_title' do
    def title(state, package: nil, recipient: 'Example Search', own: false, platform: false)
      helper.ai_finding_title(Embeddings::AccessState::Result.new(state:, recipient:, own:, platform:), package:)
    end

    it 'tells an access nobody set up from a package that brings none' do
      expect(title(:missing)).to eq(I18n.t('ai_access.finding.missing_title'))
      expect(title(:missing, package: build(:ai_package))).to eq(I18n.t('ai_access.finding.not_in_package'))
    end

    it 'names no recipient for an access that cannot be used' do
      expect(title(:broken, own: true)).to eq(I18n.t('ai_access.finding.broken_title'))
    end

    it 'says for every other state whose access it is and who gets the texts' do
      (Embeddings::AccessState::STATES - %i[missing broken]).each do |state|
        expect(title(state)).to eq(I18n.t('ai_access.finding.in_package', provider: 'Example Search'))
        expect(title(state, own: true)).to eq(I18n.t('ai_access.own_at', provider: 'Example Search'))
        expect(title(state, own: true, recipient: nil)).to eq(I18n.t('ai_access.own'))
        expect(title(state, own: true, platform: true)).to eq(I18n.t('ai_access.finding.via_platform', provider: 'Example Search'))
      end
    end

    # The lane builds the key from the state (ai_search_accesses/show), and the review of
    # the operator words its own.
    it 'has one sentence in both languages for every state' do
      %i[de en].each do |locale|
        expect(I18n.t!('ai_access.finding.states', locale:, fallback: false).keys).to match_array(Embeddings::AccessState::STATES - %i[reviewed])
      end
    end
  end

  # The head of the lane and the access in force share this line.
  describe '#ai_finding_line' do
    def line(state, recipient: 'Example Search')
      helper.ai_finding_line(Embeddings::AccessState::Result.new(state:, recipient:, own: true, platform: false), package: nil)
    end

    it 'warns in front of a state somebody has to look at, and only there' do
      warned = Embeddings::AccessState::STATES.select { |state| line(state).include?('bi-exclamation-triangle') }
      expect(warned).to eq(%i[missing broken])
      expect(line(:missing)).to end_with(I18n.t('ai_access.finding.missing_title'))
      expect(line(:ready)).to eq(I18n.t('ai_access.own_at', provider: 'Example Search'))
    end

    it 'escapes the name of a provider' do
      expect(line(:ready, recipient: '<b>Search</b>')).to include('&lt;b&gt;Search')
    end
  end

  # The lane is closed until somebody opens it. What keeps the AI from finding everything has
  # to be said on the page itself.
  describe '#ai_finding_note' do
    def note(state, overview: nil)
      access = Embeddings::AccessState::Result.new(state:, recipient: 'Example Search', own: true, platform: false)
      helper.ai_finding_note(access, package: nil, overview:)
    end

    # A closed way has a reason, an open one has none.
    def review(state, search: nil, indexing: nil, gap: false)
      ways = { search:, indexing: }.transform_values { |reason| Embeddings::Lifecycle::Review::Way.new(stamp: nil, package_id: nil, reason:, recipient: nil) }
      note(:reviewed, overview: instance_double(Embeddings::Lifecycle::Review::Overview, state:, gap:, **ways))
    end

    def words(*keys) = keys.map { |key| helper.embedding_review_text(key) }.join(' ')

    it 'says what is missing, broken, stands still or has gaps, and nothing about the rest' do
      notes = (Embeddings::AccessState::STATES - [:reviewed]).index_with { |state| note(state) }
      expect(notes.compact.transform_values { |line| Nokogiri::HTML.fragment(line).text }).to eq(
        missing: I18n.t('ai_access.finding.missing_title'), broken: I18n.t('ai_access.finding.broken_title'),
        paused: I18n.t('ai_access.finding.states.paused'), partial: I18n.t('ai_access.finding.states.partial')
      )
    end

    it 'names the closed way of a review with its reason: the search first, then the preparing, then a gap' do
      expect(review(:current, search: :quota, indexing: :permission, gap: true)).to eq(words('search_closed', 'reasons.quota'))
      expect(review(:current, indexing: :permission, gap: true)).to eq(words('indexing_closed', 'reasons.permission'))
      expect(review(:current, gap: true)).to eq(words('gap'))
      expect(review(:current)).to be_nil
    end

    # Before the first own index the standard one can go on answering.
    it 'goes by what is closed as well where no index was put into service yet' do
      expect(review(:setup, search: :setup, indexing: :setup)).to eq(words('search_closed', 'reasons.setup'))
      expect(review(:setup, search: :quota)).to eq(words('search_closed', 'reasons.quota'))
      expect(review(:setup, gap: true)).to eq(words('gap'))
      expect(review(:setup)).to be_nil
    end

    # The notice above the page speaks of the search and of the gap, not of new contents.
    it 'leaves the other states to their notice, but for contents that are not prepared' do
      %i[unavailable changed approved building ready paused].each do |state|
        expect(review(state, search: :access, gap: true)).to be_nil
        expect(review(state, search: :access, indexing: :gap)).to eq(words('indexing_closed', 'reasons.gap'))
      end
      expect(review(:unclear, search: :access, indexing: :access)).to be_nil
    end

    it 'does not say a second time that the AI is switched off' do
      expect(review(:current, search: :ai_disabled, indexing: :ai_disabled, gap: true)).to be_nil
      expect(review(:changed, search: :ai_disabled, indexing: :ai_disabled)).to be_nil
    end
  end

  # What the form of "Inhalte finden" opens with, and what a refusal draws again.
  describe '#ai_finding_choice' do
    let(:organisation) { build(:organisation) }

    def offer(name, native: true)
      credential = build_stubbed(:ai_credential, *(native ? [] : [:openai_compatible]), display_name: name)
      Embeddings::PlatformOffers::Offer.new(credential:, recipient: name,
                                            triple: { embedding_provider: credential.provider, embedding_model: 'example', embedding_dims: 1024 })
    end

    let(:openai) { offer('OpenAI') }
    let(:mistral) { offer('Mistral', native: false) }

    def choice(offers, typed = nil) = helper.ai_finding_choice(organisation, offers, typed)

    it 'puts OpenAI over the platform first, then another provider of it, then an own key' do
      expect(choice([mistral, openai])).to eq(['openai', openai])
      expect(choice([mistral])).to eq([mistral.key, mistral])
      expect(choice([])).to eq(['openai', nil])
    end

    it 'opens with what is stored' do
      organisation.assign_attributes(embedding_provider: 'openai', embedding_access_token: 'sk-own')
      allow(organisation).to receive(:ai_own_search_stored?).and_return(true)
      expect(choice([openai])).to eq(['openai', nil])
      organisation.embedding_provider = 'openai_compatible'
      expect(choice([openai])).to eq(['openai_compatible', nil])
      organisation.embedding_credential_id = mistral.credential.id
      expect(choice([openai, mistral])).to eq([mistral.key, mistral])
    end

    it 'keeps what was typed over what is stored' do
      organisation.embedding_credential_id = openai.credential.id
      expect(choice([openai, mistral], { embedding_provider: 'openai_compatible' })).to eq(['openai_compatible', nil])
      expect(choice([openai, mistral], { embedding_provider: 'openai', embedding_offer: '' })).to eq(['openai', nil])
      expect(choice([openai, mistral], { embedding_provider: mistral.key, embedding_offer: mistral.key })).to eq([mistral.key, mistral])
    end

    it 'takes an offer that is gone for no choice' do
      expect(choice([mistral, openai], { embedding_provider: 'openai', embedding_offer: 'gone' })).to eq(['openai', openai])
    end
  end

  describe '#ai_fixed_areas' do
    let(:package) { create(:ai_package, :with_tiers) }
    let(:organisation) { create(:organisation, ai_package: package, ai_package_tier_key: 'thorough') }
    let(:areas) { helper.ai_fixed_areas(organisation, package) }

    # As the page does it (AiSettingsController#load_access).
    before { ActsAsTenant.with_tenant(organisation) { organisation.embedding_spaces.load } }

    it 'names the fast tier of the package for the areas that help on the side, and says when it is broken' do
      fast = package.tier_for('fast')
      expect(areas[:ticket_summary]).to have_attributes(state: :set, recipient: Lalabase::Llm::Factory.tier_recipient_label(fast))
      expect(areas[:ticket_summary].model).to start_with(fast.label)

      fast.chat_credential.enabled = false
      expect(helper.ai_fixed_areas(organisation, package)[:ticket_summary]).to have_attributes(state: :unavailable, recipient: nil)
    end

    # Repositories are described by a chat model and made findable by the search access.
    it 'names both recipients of an indexed repository, and one that does both once' do
      allow(Lalabase::Llm::Factory).to receive(:activation_recipients).and_return(indexing: 'Example Search', search: 'Example Search')
      chat = Lalabase::Llm::Factory.tier_recipient_label(package.utility_tier)
      expect(helper.ai_fixed_areas(organisation, package)[:repository_indexing].recipient).to eq(['Example Search', chat].to_sentence)

      allow(Lalabase::Llm::Factory).to receive(:activation_recipients).and_return(indexing: chat, search: chat)
      expect(helper.ai_fixed_areas(organisation, package)[:repository_indexing].recipient).to eq(chat)
    end

    it 'keeps "not set up" apart from "not available" for an own key without a search access' do
      organisation.update!(ai_package: nil, ai_package_tier_key: nil, ai_provider: 'anthropic', ai_access_token: "sk-ant-#{'a' * 95}")
      own = helper.ai_fixed_areas(organisation, nil)
      expect(own.values_at(:content_indexing, :semantic_search, :repository_indexing).map(&:state)).to all(eq(:missing))
      # No service hears with a key of Anthropic, so the browser does, on the device.
      expect(own[:dictation]).to have_attributes(state: :set, model: I18n.t('ai_access.dictation.area.device', raise: true),
                                                 recipient: I18n.t('ai_access.dictation.area.nobody', raise: true))
    end

    # Texts can be made findable without a chat model, a repository cannot.
    it 'does not offer repositories where a search access stands alone' do
      organisation.update!(ai_package: nil, ai_package_tier_key: nil, embedding_provider: 'openai', embedding_access_token: "sk-own-#{'x' * 24}")
      alone = helper.ai_fixed_areas(organisation, nil)
      expect(alone[:content_indexing]).to have_attributes(state: :set, recipient: 'OpenAI (GPT)')
      expect(alone[:repository_indexing]).to have_attributes(state: :unavailable, recipient: nil, model: nil)
    end

    it 'claims nothing about a search the review could not read' do
      overview = instance_double(Embeddings::Lifecycle::Review::Overview, state: :unclear, indexing: nil, search: nil)
      allow(helper).to receive(:ai_current_recipients).and_return([{}, nil])
      expect(helper.ai_fixed_areas(organisation, package, overview:).values_at(:content_indexing, :semantic_search).map(&:state)).to all(eq(:unknown))
    end

    it 'names who listens and the model, the one of the access or the usual one of its protocol' do
      organisation.update!(ai_package: nil, ai_package_tier_key: nil)
      speech = create(:ai_credential, :speech, default_model: 'listens-1')
      expect(helper.ai_fixed_areas(organisation, nil)[:dictation])
        .to have_attributes(state: :set, model: 'listens-1', recipient: Lalabase::Llm::Factory.speech_recipient(organisation).label)

      speech.update_columns(default_model: '')
      expect(helper.ai_fixed_areas(organisation, nil)[:dictation].model).to eq(Lalabase::Speech::MistralProtocol.default_model).and be_present
    end
  end

  # The form is what an administrator decides by: who hears, where that is, what it costs.
  describe 'the words of "Diktieren"' do
    let(:organisation) { create(:organisation, ai_enabled: true) }
    let(:service) { 'Mistral (EU) (api.mistral.ai)' }

    def words(key, **) = I18n.t("ai_access.dictation.#{key}", raise: true, **)

    def choice = Dictations::Choice.for(Organisation.find(organisation.id))

    # @return [Hash] the hint of each choice by its name
    def hints = helper.ai_dictation_options(organisation, choice).to_h { |_, name, hint| [name, hint] }

    def standard_hint = hints.fetch(words('kinds.standard'))

    it 'offers what the choice offers, each by its key, in its order' do
      create(:ai_credential, :speech)
      options = helper.ai_dictation_options(organisation, choice)

      expect(options.map(&:first)).to eq(choice.keys)
      expect(options.map(&:second)).to eq([words('kinds.standard'), words('offer.name', recipient: service), words('kinds.device'), words('kinds.off')])
    end

    it 'says of an access where it sits and computes, and whether what is spoken counts' do
      speech = create(:ai_credential, :speech, included_in_quota: true)
      name = words('offer.name', recipient: service)
      in_eu = { recipient: service, seat: I18n.t('ai_access.eu'), processing: I18n.t('ai_access.eu_only') }

      Prosopite.pause do
        expect(hints.fetch(name)).to eq(words('offer.terms', **in_eu))
        speech.update_columns(included_in_quota: false)
        expect(hints.fetch(name)).to eq(words('offer.terms_free', **in_eu))
        speech.update_columns(company_domicile: 'non_eu', region: nil)
        expect(hints.fetch(name)).to eq(words('offer.terms_free', recipient: service, seat: I18n.t('ai_access.other'), processing: I18n.t('ai_access.unknown')))
      end
    end

    it 'says what the standard means today: the service, the browser and why, or nobody' do
      Prosopite.pause do
        expect(standard_hint).to eq(words('standard.device'))

        create(:ai_credential, :speech)
        expect(standard_hint).to eq(words('standard.service', recipient: service))

        organisation.update!(ai_provider: 'anthropic', ai_access_token: "sk-ant-#{'a' * 95}")
        expect(standard_hint).to eq(words('standard.device_provider', provider: 'Anthropic (Claude)'))

        allow(Lalabase::Demo).to receive(:enabled?).and_return(true)
        expect(standard_hint).to eq(words('standard.none'))
      end
    end

    # "Standard" alone left somebody on a package looking for the service it brings.
    describe 'with a package' do
      let(:organisation) { create(:organisation, ai_enabled: true, ai_package: create(:ai_package, :with_tiers), ai_package_tier_key: 'fast') }

      def standard = helper.ai_dictation_options(organisation, choice).first

      it 'names who hears through it, where that is, and whether what is spoken counts' do
        speech = create(:ai_credential, :speech, included_in_quota: true)
        in_eu = { recipient: service, seat: I18n.t('ai_access.eu'), processing: I18n.t('ai_access.eu_only') }

        Prosopite.pause do
          expect(standard).to eq(['standard', words('package.service', recipient: service), words('package.terms', **in_eu)])
          speech.update_columns(included_in_quota: false)
          expect(standard.last).to eq(words('package.terms_free', **in_eu))
        end
      end

      # A package that promises no place in the EU takes a service anywhere. The hint says
      # where that service is and never that it keeps a promise nobody made.
      it 'says where the service itself is beside a package that promises no place' do
        organisation.ai_package.update_columns(jurisdiction: AiPackage::NON_EU)
        speech = create(:ai_credential, :speech, company_domicile: 'non_eu', region: 'us', included_in_quota: false)
        outside = I18n.t('ai_access.other')

        Prosopite.pause do
          expect(standard.last).to eq(words('package.terms_free', recipient: service, seat: outside, processing: outside))
          expect(standard.last).to include(outside)
          speech.update_columns(company_domicile: nil, region: nil)
          expect(standard.last).to include(I18n.t('ai_access.unknown'))
        end
      end

      # The contract details of a package are free text, and nothing compares them with the
      # service that hears.
      it 'promises nothing about training or retention, in both languages' do
        texts = %i[de en].product(%w[terms terms_free]).map do |locale, key|
          I18n.t("ai_access.dictation.package.#{key}", locale:, recipient: service, seat: 'EU', processing: 'EU')
        end

        expect(texts.grep(/training|speicherdauer|retention/i)).to be_empty
      end

      # The key of the sentence is the reason itself, so a new one needs its sentence. The
      # rest are reasons of a choice, of an own key and of a chat credential, which an
      # organisation on a package has none of.
      it 'has a sentence for every reason that leaves somebody on a package to the browser' do
        elsewhere = %i[dictation_on_device own_key_without_speech speech_outside_choice speech_choice_unavailable]
        reasons = Lalabase::Llm::Factory::LEFT_TO_DEVICE - elsewhere

        expect(reasons).to contain_exactly(:speech_not_set_up, :speech_outside_package)
        expect(reasons.map { |reason| words("package.#{reason}") }.uniq.size).to eq(2)
      end

      it 'says why nobody hears: no access at all, or none that keeps what the package says' do
        Prosopite.pause do
          expect(standard).to eq(['standard', words('package.name'), words('package.speech_not_set_up')])

          create(:ai_credential, :speech, region: 'us')
          expect(standard).to eq(['standard', words('package.name'), words('package.speech_outside_package')])

          # There the browser hears nobody either.
          allow(Lalabase::Demo).to receive(:enabled?).and_return(true)
          expect(standard).to eq(['standard', words('package.name'), words('standard.none')])
        end
      end
    end

    it 'says in the table of the areas that it is switched off, and that it is not to be had in the demo' do
      dictation = -> { helper.ai_fixed_areas(organisation, nil)[:dictation] }
      organisation.update!(dictation_way: 'off')
      expect(dictation.call).to have_attributes(state: :set, model: words('kinds.off'), recipient: nil)

      allow(Lalabase::Demo).to receive(:enabled?).and_return(true)
      expect(dictation.call).to have_attributes(state: :unavailable, model: nil, recipient: nil)
    end
  end
end
