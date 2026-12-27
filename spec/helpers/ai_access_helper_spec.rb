# frozen_string_literal: true

require 'rails_helper'

# The words of the access page. Its script decides the same filter question in
# the browser, so the server's answers are pinned as a table.
RSpec.describe AiAccessHelper, type: :helper do
  def offer(seat, processing)
    instance_double(AiPackage, eu_company?: seat, eu_processing_only?: processing)
  end

  describe '#ai_empty_filter_hint' do
    let(:foreign_seat) { offer(false, true) }
    let(:foreign_processing) { offer(true, false) }
    let(:foreign) { offer(false, false) }

    it 'names the one filter that hides an offer while both are on' do
      expect(helper.ai_empty_filter_hint([foreign, foreign_seat], true, true)).to eq(:hint_provider)
      expect(helper.ai_empty_filter_hint([foreign, foreign_processing], true, true)).to eq(:hint_processing)
      expect(helper.ai_empty_filter_hint([foreign_seat, foreign_processing], true, true)).to eq(:hint_both)
      expect(helper.ai_empty_filter_hint([foreign], true, true)).to eq(:hint_relax_both)
    end

    it 'never names a filter that is off' do
      expect(helper.ai_empty_filter_hint([foreign, foreign_seat], true, false)).to eq(:hint_provider)
      expect(helper.ai_empty_filter_hint([foreign, foreign_processing], false, true)).to eq(:hint_processing)
      expect(helper.ai_empty_filter_hint([], true, true)).to eq(:hint_relax_both)
    end
  end

  it 'names each combination of the two filters' do
    keys = [[true, true], [true, false], [false, true], [false, false]].map { |pair| helper.ai_filter_key(*pair) }
    expect(keys).to eq(%i[both seat processing neither])
  end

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

  it 'opens the pane the address names, else the one that fits the access' do
    { 'tasks' => [true, true], 'details' => [false, false], 'other' => [true, false], nil => [true, false] }.each do |pane, answers|
      controller.params[:pane] = pane
      expect([helper.ai_access_tasks?(true), helper.ai_access_tasks?(false)]).to eq(answers)
    end
  end

  it 'groups every task without a choice of its own' do
    groups = helper.ai_access_fixed_groups.transform_values { |features| features.map(&:key) }
    expect(groups).to match(
      helpers: contain_exactly(:ticket_summary, :document_summary, :meeting_participant_detection,
                               :meeting_ticket_suggestions, :repository_indexing, :draft_translation),
      search: contain_exactly(:content_indexing, :semantic_search), speech: [:dictation]
    )
  end

  describe '#ai_access_fixed_label' do
    let(:package) { create(:ai_package, :with_tiers) }
    let(:organisation) { create(:organisation, ai_package: package, ai_package_tier_key: 'thorough') }

    it 'names the fast tier for helper tasks, a broken one, and the own model without a package' do
      label = ->(plan) { helper.ai_access_fixed_label(organisation, :helpers, plan, true) }
      expect(label.call(package)).to eq(package.tier_for('fast').label)
      package.tier_for('fast').chat_credential.enabled = false
      expect(label.call(package)).to eq(I18n.t('views.organisations.ai_settings.packages.card.tier_unavailable'))
      expect(label.call(nil)).to eq(I18n.t('ai_access.own_model'))
    end

    it 'names the recipient of dictation for the access in force alone' do
      allow(Lalabase::Llm::Factory).to receive(:speech_recipient).and_return(nil)
      label = ->(active) { helper.ai_access_fixed_label(organisation, :speech, package, active) }
      expect(label.call(true)).to eq(I18n.t('ai_access.unavailable'))
      expect(label.call(false)).to eq(I18n.t('ai_access.speech_model'))
      allow(Lalabase::Llm::Factory).to receive(:speech_recipient).with(organisation).and_return(double(label: 'Example Speech'))
      expect(label.call(true)).to eq('Example Speech')
    end
  end
end
