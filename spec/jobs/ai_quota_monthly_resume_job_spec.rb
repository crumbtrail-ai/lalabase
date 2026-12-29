# frozen_string_literal: true

require 'rails_helper'

# S3 KI-Kontingent (decision 5A/D13): the monthly reset catch-up enqueues one
# resume per pending org, oldest first, and skips AI-off orgs.
RSpec.describe AiQuotaMonthlyResumeJob do
  it 'enqueues a resume for each pending, AI-enabled org and skips AI-off ones' do
    enabled = create(:organisation)
    disabled = create(:organisation, :ai_disabled)
    allow(Embeddings::PendingBacklog).to receive(:organisation_ids_oldest_first)
      .and_return([enabled.id, disabled.id])

    expect(AiQuotaResumeJob).to receive(:perform_later).with(enabled)
    expect(AiQuotaResumeJob).not_to receive(:perform_later).with(disabled)

    described_class.new.perform
  end

  # The run that fills such an index leaves no record waiting, so the backlog knows nothing
  # of one the quota has stopped.
  it 'asks an organisation that searches over the platform, once and after the backlog' do
    credential = create(:ai_credential)
    both, searching = Array.new(2) { create(:organisation, embedding_credential: credential, embedding_provider: 'openai') }
    create(:organisation)
    allow(Embeddings::PendingBacklog).to receive(:organisation_ids_oldest_first).and_return([both.id])
    asked = []
    allow(AiQuotaResumeJob).to receive(:perform_later) { |organisation| asked << organisation }

    described_class.new.perform
    expect(asked).to eq([both, searching])
  end

  # Texts of an organisation whose AI is off go nowhere, and a managed index is the operator's.
  it 'asks none that searches over the platform with the AI switched off or under an operator' do
    credential = create(:ai_credential)
    search = { embedding_credential: credential, embedding_provider: 'openai' }
    asking, managed = Array.new(2) { create(:organisation, **search) }
    create(:organisation, :ai_disabled, **search)
    allow(Embeddings::Installation).to receive_messages(installed?: true, managed_ids: [managed.id])
    asked = []
    allow(AiQuotaResumeJob).to receive(:perform_later) { |organisation| asked << organisation }

    described_class.new.perform
    expect(asked).to eq([asking])
  end

  it 'is registered as a recurring task in every non-development environment' do
    config = YAML.load_file(Rails.root.join('config/recurring.yml'))
    %w[production staging].each do |env|
      expect(config.dig(env, 'ai_quota_monthly_resume', 'class')).to eq('AiQuotaMonthlyResumeJob')
    end
  end
end
