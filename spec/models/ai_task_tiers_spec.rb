# frozen_string_literal: true

require 'rails_helper'

# The tier of a task decides which credential, and so which company, receives its
# data. A stored value that cannot be read must stop the task. It must never fall
# back to a tier that nobody chose.
RSpec.describe AiTaskTiers, :ci_guard do
  let(:package) { create(:ai_package, :with_tiers, active: true) }
  let(:organisation) { create(:organisation, ai_package: package, ai_package_tier_key: 'thorough') }
  let(:tasks) { %w[chat ask_ai_post meeting_summary meeting_analysis glossary_extraction customer_description] }

  def disable(key)
    package.tier_for(key).chat_credential.update_columns(enabled: false)
  end

  # The package as the pages load it.
  def shown
    AiPackage.with_customer_claims.find(package.id)
  end

  describe 'the column' do
    it 'starts empty, so that an organisation keeps the tier it had' do
      expect(create(:organisation).reload.ai_task_tiers).to eq({})
    end

    it 'keeps a complete assignment as it was written' do
      choices = tasks.index_with('fast').merge('chat' => 'thorough')
      organisation.update!(ai_task_tiers: choices)
      expect(organisation.reload.ai_task_tiers).to eq(choices)
    end

    it 'takes no missing value' do
      expect do
        organisation.class.transaction(requires_new: true) { organisation.update_columns(ai_task_tiers: nil) }
      end.to raise_error(ActiveRecord::NotNullViolation)
    end
  end

  describe '.key_for' do
    it 'prefers the choice of the task over the inherited tier, for a name and a symbol alike' do
      organisation.ai_task_tiers = { 'chat' => 'fast' }
      expect(described_class.key_for(organisation, :chat)).to eq('fast')
      expect(described_class.key_for(organisation, 'chat')).to eq('fast')
      expect(described_class.key_for(organisation, :meeting_summary)).to eq('thorough')
    end

    it 'takes the default only when there is nothing to inherit' do
      expect(described_class.key_for(organisation, :chat, default: 'fast')).to eq('thorough')
      ['', nil].each do |blank|
        organisation.ai_package_tier_key = blank
        expect(described_class.key_for(organisation, :chat, default: 'fast')).to eq('fast')
        expect(described_class.key_for(organisation, :chat)).to be_nil
      end
    end

    it 'inherits nothing on own access or on a row that is no curated package' do
      [nil, create(:ai_package, kind: 'custom')].each do |choice|
        organisation.ai_package = choice
        expect(described_class.key_for(organisation, :chat)).to be_nil
      end
    end

    [nil, '', 'retired'].each do |stored|
      it "hands on a stored #{stored.inspect} instead of replacing it" do
        organisation.ai_task_tiers = { 'chat' => stored }
        expect(described_class.key_for(organisation, :chat, default: 'fast')).to eq(stored)
      end
    end

    [[], 'fast', 1].each do |stored|
      it "names no tier for any task when the column holds #{stored.inspect}" do
        organisation.update_columns(ai_task_tiers: stored)
        expect(described_class.for(organisation.reload)).to eq(tasks.index_with(nil))
        expect(Lalabase::Llm::Factory.curated_chat_tier(organisation)).to be_nil
      end
    end
  end

  describe '.for' do
    it 'answers for the six tasks and leaves out a stored key that is none of them' do
      organisation.ai_task_tiers = { 'meeting_analysis' => 'fast', 'ticket_summary' => 'thorough' }
      expect(described_class.for(organisation)).to eq(tasks.index_with('thorough').merge('meeting_analysis' => 'fast'))
    end

    it 'starts a first package with the fast tier unless the caller asks for the bare state' do
      organisation.assign_attributes(ai_package: nil, ai_package_tier_key: 'thorough')
      expect(described_class.for(organisation)).to eq(tasks.index_with('fast'))
      expect(described_class.for(organisation, default: nil)).to eq(tasks.index_with(nil))
    end
  end

  describe '.signature' do
    subject(:signature) { described_class.signature(organisation.reload, AiPackage.find(package.id)) }

    # Each of these changes what a form showed: which tier a task uses, or which
    # model and account stand behind a tier.
    {
      'the time of the last selection' => ->(org, _) { org.update_columns(ai_package_selected_at: Time.current) },
      'the inherited tier' => ->(org, _) { org.update_columns(ai_package_tier_key: 'fast') },
      'the choice of one task' => ->(org, _) { org.update_columns(ai_task_tiers: { 'glossary_extraction' => 'fast' }) },
      'the package' => ->(_, plan) { plan.touch },
      'the row of a tier' => ->(_, plan) { plan.tier_for('fast').touch },
      'the model of a tier' => ->(_, plan) { plan.tier_for('thorough').update_columns(chat_model: 'gpt-next') },
      'the model a tier takes from its credential' => lambda { |_, plan|
        plan.tier_for('thorough').chat_credential.update_columns(default_model: 'gpt-next')
      },
      'the credential of a tier' => ->(_, plan) { plan.tier_for('fast').chat_credential.touch }
    }.each do |fact, change|
      it "changes with #{fact}" do
        before = described_class.signature(organisation.reload, AiPackage.find(package.id))
        change.call(organisation, package)
        expect(signature).not_to eq(before)
      end
    end

    it 'stays the same while nothing changes, whatever order the tiers are read in' do
      before = described_class.signature(organisation.reload, AiPackage.find(package.id))
      package.tier_for('fast').update_columns(position: 9)
      expect(signature).to eq(before)
    end

    it 'can be asked without a package' do
      expect(described_class.signature(organisation, nil).last(2)).to eq([nil, nil])
    end
  end

  describe '.failure' do
    AiPackageTier::KEYS.each do |key|
      it "finds nothing wrong with a working #{key} tier" do
        expect(described_class.failure(package, key)).to be_nil
      end
    end

    it 'tells an unknown key from a tier this package does not carry' do
      package.tier_for('thorough').delete
      expect(described_class.failure(shown, 'premium')).to eq(:unknown_tier)
      expect(described_class.failure(shown, nil)).to eq(:unknown_tier)
      expect(described_class.failure(shown, 'thorough')).to eq(:tier_not_offered)
    end

    it 'tells a missing model from an access that cannot be used' do
      package.tier_for('fast').chat_credential.update_columns(default_model: nil)
      disable('thorough')
      expect(described_class.failure(shown, 'fast')).to eq(:tier_model_missing)
      expect(described_class.failure(shown, 'thorough')).to eq(:tier_credential_unusable)
    end
  end

  describe '.selectable?' do
    before { organisation.update!(ai_task_tiers: tasks.index_with('thorough')) }

    it 'accepts a package whose tiers all work' do
      expect(described_class.selectable?(organisation, shown)).to be(true)
    end

    AiPackageTier::KEYS.each do |key|
      it "refuses it once the #{key} tier fails, the first tier or a chosen one" do
        disable(key)
        expect(described_class.selectable?(organisation, shown)).to be(false)
      end
    end

    it 'does not ask for a tier that no task uses' do
      organisation.update!(ai_task_tiers: tasks.index_with('fast'))
      disable('thorough')
      expect(described_class.selectable?(organisation, shown)).to be(true)
    end
  end

  describe '.selection_summary' do
    before do
      AiPackageTier::KEYS.each do |key|
        package.tier_for(key).update_columns(label: "Tier #{key}", chat_model: "model-#{key}")
        package.tier_for(key).chat_credential.update_columns(display_name: "Account #{key}")
      end
    end

    it 'names tier, model and recipient once for each group of tasks' do
      organisation.ai_task_tiers = tasks.index_with('thorough').merge('meeting_summary' => 'fast')
      expect(described_class.selection_summary(organisation, shown)).to contain_exactly(
        { tasks: match_array(tasks - ['meeting_summary']), tier: 'Tier thorough', model: 'model-thorough',
          recipient: include('Account thorough') },
        { tasks: ['meeting_summary'], tier: 'Tier fast', model: 'model-fast', recipient: include('Account fast') }
      )
    end

    it 'gives no half answer when one of the tiers in use fails' do
      organisation.ai_task_tiers = { 'meeting_summary' => 'fast' }
      disable('fast')
      expect(described_class.selection_summary(organisation, shown)).to eq([])
    end
  end
end
