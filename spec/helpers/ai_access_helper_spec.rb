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
      expect(own[:dictation]).to have_attributes(state: :unavailable, recipient: I18n.t('ai_access.no_dictation', provider: 'Anthropic (Claude)'))
    end
  end
end
