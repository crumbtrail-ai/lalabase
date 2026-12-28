# frozen_string_literal: true

require 'rails_helper'

RSpec.describe AiQuotaResumeJob, :ci_guard do
  it 'runs the activation backfill for an AI-enabled org' do
    org = create(:organisation)
    expect(Embeddings::ActivationBackfill).to receive(:call).with(org)
    described_class.new.perform(org)
  end

  it 'does nothing for an AI-disabled org (nothing to resume)' do
    org = create(:organisation, :ai_disabled)
    expect(Embeddings::ActivationBackfill).not_to receive(:call)
    described_class.new.perform(org)
  end

  # The monthly job and the admin area ask for it, and neither has an organisation as tenant.
  describe 'without a tenant' do
    around { |example| with_test_queue_adapter { ActsAsTenant.with_tenant(nil) { example.run } } }

    let(:organisation) do
      create(:organisation, code_indexing_enabled: true, embedding_credential: create(:ai_credential, region: 'eu'),
                            embedding_provider: 'openai', embedding_model: 'text-embedding-3-small', embedding_dims: 1536)
    end

    def in_organisation(&) = ActsAsTenant.with_tenant(organisation, &)

    before do
      in_organisation do
        organisation.update!(active_embedding_space_id: Embeddings::EnsureSpace.call(organisation:).id)
        create(:code_symbol, organisation:)
      end
    end

    it 'takes up the index the quota stopped, and dates it anew' do
      in_organisation { EmbeddingSpace.update_all(updated_at: 1.month.ago) }
      expect { described_class.perform_now(organisation) }.to have_enqueued_job(Embeddings::ReindexOrganisationJob).with(organisation).once
      expect(in_organisation { EmbeddingSpace.sole.updated_at }).to be_within(1.minute).of(Time.current)
    end

    it 'revives a repository that waits' do
      repository = in_organisation do
        create(:project_index, project_repository: create(:project_repository, project: create(:project, organisation:))).project_repository
      end
      asked = []
      allow(ProjectIndexerJob).to receive(:perform_later) { |waiting| asked << waiting }
      described_class.perform_now(organisation)
      expect(asked).to include(repository)
    end
  end

  it 'tolerates a nil organisation' do
    expect { described_class.new.perform(nil) }.not_to raise_error
  end
end
