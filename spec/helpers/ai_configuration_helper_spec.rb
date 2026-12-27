# frozen_string_literal: true

require 'rails_helper'

# What the AI pages say about tasks on different tiers: who receives what before
# the opt-in, what a switch would bring, and which task cannot run.
RSpec.describe AiConfigurationHelper, type: :helper do
  let(:package) { create(:ai_package, :with_tiers) }
  let(:organisation) { create(:organisation, ai_package: package, ai_package_tier_key: 'thorough') }

  def task(key)
    I18n.t("ai_access.tasks.#{key}")
  end

  describe '#ai_activation_recipients' do
    let(:recipients) { { chat: 'First', meeting_summary: 'Second', meeting_analysis: 'Second', utility: 'Second' } }

    def shared(key)
      I18n.t("views.organisations.ai_overview.activation.tasks.#{key}")
    end

    it 'names the single tasks behind each recipient once their tiers differ' do
      organisation.ai_task_tiers = { 'meeting_summary' => 'fast', 'meeting_analysis' => 'fast' }
      expect(helper.ai_activation_recipients(organisation, recipients, regions: {})).to eq(
        ['First', nil] => task(:chat),
        ['Second', nil] => [task(:meeting_summary), task(:meeting_analysis), shared(:utility)].join(', ')
      )
    end

    it 'keeps the short wording while all tasks share one tier' do
      expect(helper.ai_activation_recipients(organisation, { chat: 'First', utility: 'First' }, regions: {}))
        .to eq(['First', nil] => [shared(:chat), shared(:utility)].join(', '))
    end

    it 'keeps two regions of one recipient apart' do
      organisation.ai_task_tiers = { 'meeting_summary' => 'fast' }
      regions = { meeting_summary: 'eu', meeting_analysis: 'us' }
      expect(helper.ai_activation_recipients(organisation, recipients.slice(:meeting_summary, :meeting_analysis), regions:))
        .to eq(%w[Second eu] => task(:meeting_summary), %w[Second us] => task(:meeting_analysis))
    end
  end

  describe '#ai_chat_problem_hint' do
    it 'names the failing tasks while the assistant still answers' do
      hint = helper.ai_chat_problem_hint({ meeting_summary: :missing_tier, customer_description: :unsuitable_access })
      expect(hint).to eq(I18n.t('ai_access.tasks_unavailable', tasks: "#{task(:meeting_summary)}, #{task(:customer_description)}"))
    end

    it 'gives the reason of the chat as soon as the chat fails too' do
      expect(helper.ai_chat_problem_hint({ meeting_summary: :missing_tier, chat: :missing_model }))
        .to eq(I18n.t('shared.ai.unavailable.missing_model'))
    end

    # Their own sentences name a provider, which here can be a free text of old data.
    { unsupported_provider: :missing_provider, no_credential: :no_chat_access }.each do |reason, shown|
      it "words #{reason} without a provider" do
        hint = helper.ai_chat_problem_hint({ chat: reason })
        expect(hint).to eq(I18n.t("shared.ai.unavailable.#{shown}"))
        expect(hint).not_to include('%{')
      end
    end

    it 'has a sentence for every reason a chat can fail for, in both languages' do
      reasons = %i[no_chat_access no_credential unsupported_provider missing_model missing_provider missing_tier
                   unsuitable_access own_vertex]
      I18n.available_locales.product(reasons).each do |locale, reason|
        I18n.with_locale(locale) { expect(helper.ai_chat_problem_hint({ chat: reason })).to be_present.and(satisfy { |text| text.exclude?('%{') }) }
      end
    end
  end

  describe '#ai_task_selection_hint' do
    let(:fast) { { tasks: %w[chat], tier: 'Fast', model: 'model-a', recipient: 'First' } }
    let(:thorough) { { tasks: %w[meeting_summary meeting_analysis], tier: 'Thorough', model: 'model-b', recipient: '<b>Second</b>' } }

    it 'says that a needed tier is missing when there is nothing to list' do
      expect(helper.ai_task_selection_hint([])).to eq(I18n.t('views.organisations.ai_settings.packages.switch.tier_unusable'))
    end

    it 'needs one sentence for one tier' do
      expect(helper.ai_task_selection_hint([fast]))
        .to eq(I18n.t('views.organisations.ai_settings.packages.card.selection_tier', **fast.except(:tasks)))
    end

    it 'lists each tier with its model, its recipient and its tasks, and escapes what an operator typed' do
      hint = helper.ai_task_selection_hint([fast, thorough])
      lines = Capybara.string(hint).all('span').map { |line| line.native.children.map(&:text).compact_blank }
      expect(lines).to eq([['Fast · model-a · First', task(:chat)],
                           ['Thorough · model-b · <b>Second</b>', [task(:meeting_summary), task(:meeting_analysis)].join(', ')]])
      expect(hint).to be_html_safe
    end
  end

  describe '#ai_overview_tier_label' do
    it 'names the one tier in use, the split, or that none is chosen' do
      expect(helper.ai_overview_tier_label(organisation, package)).to eq(package.tier_for('thorough').label)
      organisation.ai_task_tiers = { 'glossary_extraction' => 'fast' }
      expect(helper.ai_overview_tier_label(organisation, package)).to eq(I18n.t('ai_task_summary.per_task'))
      organisation.assign_attributes(ai_task_tiers: {}, ai_package_tier_key: nil)
      expect(helper.ai_overview_tier_label(organisation, package)).to eq(I18n.t('views.organisations.ai_overview.rows.access.no_tier'))
    end
  end

  it 'writes the two short region codes as abbreviations and leaves the rest alone' do
    expect(['eu', 'us', 'europe-west3', 'Frankreich', nil].map { |region| helper.ai_region_name(region) })
      .to eq(['EU', 'US', 'europe-west3', 'Frankreich', nil])
  end
end
