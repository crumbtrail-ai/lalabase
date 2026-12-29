# frozen_string_literal: true

# What: Unit spec for the AI-activation backfill (D2 review decision).
# Type: Service spec — pure revive filter + wiring/delegation contracts.
# Why (philosophy): The revive filter is the decision point that keeps the
#   backfill SAFE: it must revive exactly the two gate-produced states
#   (pending / failed-with-marker) and must NOT retry real failures, whose
#   error message is the admin's only diagnostic. The filter is tested as a
#   pure function on ProjectIndex instances; the enqueue wiring is tested with
#   stubbed collaborators — repo FACTORIES are avoided on purpose, their
#   connect callback (after_create_commit → ProjectIndexerJob) fires at
#   commit-simulation points outside our control and corrupts spy counts.

require 'rails_helper'

RSpec.describe Embeddings::ActivationBackfill do
  let(:organisation) { create(:organisation, code_indexing_enabled: true, embedding_provider: 'openai', embedding_access_token: 'sk-test-embedding-key-1234567') }

  before { ActsAsTenant.current_tenant = organisation }

  after { ActsAsTenant.current_tenant = nil }

  describe '.revivable_index? (the revive decision)' do
    it 'revives a never-run pending index (connect while disabled, job skipped)' do
      expect(described_class.revivable_index?(ProjectIndex.new(status: 'pending'))).to be(true)
    end

    it 'revives an index the AI gate settled (failed + marker message)' do
      index = ProjectIndex.new(status: 'failed',
                               error_message: Lalabase::Indexer::JobSupport::AI_DISABLED_ERROR_MESSAGE)
      expect(described_class.revivable_index?(index)).to be(true)
    end

    it 'does NOT revive a real failure — its message is the admin diagnostic' do
      index = ProjectIndex.new(status: 'failed', error_message: 'clone failed: auth')
      expect(described_class.revivable_index?(index)).to be(false)
    end

    it 'does NOT revive a ready index (nothing to catch up)' do
      expect(described_class.revivable_index?(ProjectIndex.new(status: 'ready'))).to be(false)
    end

    it 'does NOT revive a missing index' do
      expect(described_class.revivable_index?(nil)).to be(false)
    end
  end

  describe '#call (wiring)' do
    let(:reprocessing) { instance_double(EmbeddingReprocessingService, call: { success: true }) }

    before do
      allow(EmbeddingReprocessingService).to receive(:new).with(organisation).and_return(reprocessing)
      allow(ProjectIndexerJob).to receive(:perform_later)
    end

    def stub_repos(*repos)
      relation = instance_double(ActiveRecord::Relation)
      allow(ProjectRepository).to receive(:where).with(organisation: organisation).and_return(relation)
      allow(relation).to receive(:includes).with(:project_index).and_return(relation)
      allow(relation).to receive(:find_each) { |&block| repos.each(&block) }
    end

    it 'delegates the content backfill to EmbeddingReprocessingService (flag-filtered)' do
      stub_repos
      described_class.call(organisation)
      expect(reprocessing).to have_received(:call)
    end

    it 'enqueues the indexer exactly for revivable repos' do
      revivable = instance_double(ProjectRepository, project_index: ProjectIndex.new(status: 'pending'))
      settled = instance_double(ProjectRepository, project_index: ProjectIndex.new(status: 'ready'))
      stub_repos(revivable, settled)

      described_class.call(organisation)

      expect(ProjectIndexerJob).to have_received(:perform_later).with(revivable)
      expect(ProjectIndexerJob).not_to have_received(:perform_later).with(settled)
    end

    # The caller announces the outcome of the activation, and EmbeddingReprocessingService
    # reports its refusals (AI off, quota exhausted, its own rescue) in the RETURN VALUE
    # rather than by raising. While this method dropped that value, a catch-up that
    # enqueued nothing and one that enqueued five hundred were the same event to every
    # caller, and the flash said "activated" over both.
    it 'returns the reprocessing result rather than the repo-revive side effect' do
      allow(reprocessing).to receive(:call).and_return({ success: true, total_jobs: 7 })
      stub_repos

      expect(described_class.call(organisation)).to eq({ success: true, total_jobs: 7 })
    end

    it 'passes a refusal through unchanged, reason included' do
      allow(reprocessing).to receive(:call).and_return({ success: false, total_jobs: 0, error: 'quota exhausted' })
      stub_repos

      expect(described_class.call(organisation)).to include(success: false, error: 'quota exhausted')
    end

    # Ordering, not decoration: the repo revive must still run when the content half
    # refused for a reason independent of the shared access and quota checks.
    it 'still revives repo indexes when the content half refused' do
      allow(reprocessing).to receive(:call).and_return({ success: false, total_jobs: 0, error: 'nope' })
      revivable = instance_double(ProjectRepository, project_index: ProjectIndex.new(status: 'pending'))
      stub_repos(revivable)

      described_class.call(organisation)

      expect(ProjectIndexerJob).to have_received(:perform_later).with(revivable)
    end

    it 'skips repo revival entirely without the chat beta flag (job would no-op anyway)' do
      organisation.update!(code_indexing_enabled: false)

      described_class.call(organisation)

      expect(ProjectRepository).not_to receive(:where)
      expect(ProjectIndexerJob).not_to have_received(:perform_later)
    end
  end

  # KI-Pakete P4b precondition 3. Nothing else gives a newly activated org an
  # active_embedding_space_id — Actors::FlipEmbeddingModel is the only writer of that
  # column, and it only ever runs for an org that already has a staged switch to finish.
  #
  # Without a pointer the org is not broken, it is INCAPABLE: embedding_space_for falls
  # back to the configured triple, so serving and configuration become the same
  # expression, and a later package change moves reads HARD onto the new empty space.
  describe '#call (the vector-space pointer)' do
    let(:target_space) { create(:embedding_space, organisation: organisation) }

    before do
      allow(EmbeddingReprocessingService).to receive(:new)
        .and_return(instance_double(EmbeddingReprocessingService, call: { success: true }))
      organisation.update_column(:active_embedding_space_id, nil)
    end

    it 'points the organisation at its configured space' do
      allow(Embeddings::EnsureSpace).to receive(:call).with(organisation: organisation)
                                                      .and_return(target_space)

      expect { described_class.call(organisation) }
        .to change { organisation.reload.active_embedding_space_id }.from(nil).to(target_space.id)
    end

    # Re-activation after a deactivate. Overwriting here would repoint a serving org at
    # its CONFIGURED space — which during a staged switch is the half-built one, i.e.
    # exactly the hard switch this slice exists to prevent.
    it 'never overwrites a pointer the organisation already has' do
      existing = create(:embedding_space, organisation: organisation, embedding_model: 'held')
      organisation.update_column(:active_embedding_space_id, existing.id)
      expect(Embeddings::EnsureSpace).not_to receive(:call)

      described_class.call(organisation)

      expect(organisation.reload.active_embedding_space_id).to eq(existing.id)
    end

    # Activation is the GDPR opt-in. EnsureSpace resolves a credential and therefore
    # raises — for an org that activates before one is configured, an ordinary order of
    # operations. It must degrade to "no pointer", never to "no activation".
    it 'still activates when the space cannot be resolved, and says so' do
      allow(Embeddings::EnsureSpace).to receive(:call)
        .and_raise(Lalabase::Llm::Factory::MissingCredentialError, 'no credential')
      allow(Rails.logger).to receive(:warn)

      expect { described_class.call(organisation) }.not_to raise_error

      expect(organisation.reload.active_embedding_space_id).to be_nil
      expect(Rails.logger).to have_received(:warn)
        .with(/#{organisation.id}.*WITHOUT a vector-space pointer/)
    end

    # Ordering is load-bearing: the vectors reprocessing enqueues land in the CONFIGURED
    # triple, which is the space the pointer now names. Setting it afterwards would leave
    # a window in which they are written into a space nothing points at.
    it 'sets the pointer BEFORE enqueueing the embedding backfill' do
      allow(Embeddings::EnsureSpace).to receive(:call).and_return(target_space)
      pointer_when_reprocessing_ran = nil
      allow(EmbeddingReprocessingService).to receive(:new) do
        pointer_when_reprocessing_ran = organisation.reload.active_embedding_space_id
        instance_double(EmbeddingReprocessingService, call: { success: true })
      end

      described_class.call(organisation)

      expect(pointer_when_reprocessing_ran).to eq(target_space.id)
    end
  end

  # The records of an organisation can all count as done while its index is empty: the
  # vectors went with the access that was left (Actors::SaveAiSearchAccess).
  describe '#call (the texts of an index that misses some)' do
    let(:space) { create(:embedding_space, organisation: organisation, access_token: organisation.embedding_access_token) }
    let(:reindex) { Embeddings::ReindexOrganisationJob }

    before do
      allow(EmbeddingReprocessingService).to receive(:new).and_return(instance_double(EmbeddingReprocessingService, call: { success: true }))
      allow(Embeddings::EnsureSpace).to receive(:call) { space }
      allow(reindex).to receive(:perform_later).and_return(instance_double(reindex, discarded?: false))
      organisation.update_columns(ai_enabled: true, active_embedding_space_id: nil)
    end

    def missing_text = create(:code_symbol, organisation: organisation)

    it 'fills a new index once' do
      missing_text
      described_class.call(organisation)
      expect(reindex).to have_received(:perform_later).with(organisation).once
    end

    it 'fills the new index of a package as well' do
      organisation.update_columns(ai_package_id: create(:ai_package, :with_tiers, active: true).id)
      missing_text
      described_class.call(organisation)
      expect(organisation).not_to be_ai_own_search_in_use
      expect(reindex).to have_received(:perform_later).with(organisation).once
    end

    # The one that just became the reader's again is not new, and a package is no own access.
    it 'looks for gaps in the index that serves where it is told to' do
      organisation.update_columns(ai_package_id: create(:ai_package, :with_tiers, active: true).id, active_embedding_space_id: space.id)
      missing_text
      described_class.call(organisation)
      expect(reindex).not_to have_received(:perform_later)
      described_class.call(organisation, refill: true)
      expect(reindex).to have_received(:perform_later).with(organisation).once
    end

    it 'leaves an index that was left to the run that compares its texts first' do
      space.update_columns(retired_at: 1.day.ago)
      allow(Embeddings::BackfillOrganisationJob).to receive(:perform_later)
      missing_text
      described_class.call(organisation)
      expect(Embeddings::BackfillOrganisationJob).to have_received(:perform_later).with(organisation).once
      expect(organisation.reload.active_embedding_space_id).to be_nil
      expect(reindex).not_to have_received(:perform_later)
    end

    it 'sends nothing while the AI is switched off' do
      organisation.update_columns(ai_enabled: false, active_embedding_space_id: space.id)
      missing_text
      described_class.call(organisation)
      expect(reindex).not_to have_received(:perform_later)
    end

    it 'starts nothing where every text is in the index' do
      create(:content_embedding, organisation: organisation, embeddable: missing_text)
      described_class.call(organisation)
      expect(reindex).not_to have_received(:perform_later)
    end

    # Through the real queue: Active Job reports a run that the queue dropped as enqueued, so
    # a stub of its answer proves nothing.
    describe 'on the queue' do
      let(:runs) { SolidQueue::Job.where(class_name: reindex.name).order(:scheduled_at) }

      around do |example|
        previous = ActiveJob::Base.queue_adapter
        ActiveJob::Base.queue_adapter = :solid_queue
        example.run
      ensure
        ActiveJob::Base.queue_adapter = previous
      end

      # The queue asks its own tables once per run, which reads as an N+1.
      before do
        Prosopite.pause
        allow(reindex).to receive(:perform_later).and_call_original
      end

      after { Prosopite.resume }

      it 'asks a second time later where a run for the index before holds the one place there is' do
        reindex.perform_later(organisation)
        missing_text
        described_class.call(organisation)

        expect(runs.count).to eq(2)
        expect(runs.last.scheduled_at).to be_within(1.minute).of(described_class::LEFT_RUN_STOPS_WITHIN.from_now)
      end

      it 'asks once where the place is free' do
        missing_text
        described_class.call(organisation)
        expect(runs.sole.scheduled_at).to be_within(1.minute).of(Time.current)
      end
    end

    it 'takes up a run that was cut off when an own access is saved again' do
      organisation.update_column(:active_embedding_space_id, space.id)
      missing_text
      described_class.call(organisation)
      expect(reindex).to have_received(:perform_later)
    end

    # The page reads from this whether a run can still be under way (Embeddings::AccessState).
    # An index the quota stopped is a month old when its next run starts.
    it 'dates the index anew with the run that fills it, and only then' do
      space.update_columns(updated_at: 1.month.ago)
      organisation.update_columns(active_embedding_space_id: space.id)
      expect { described_class.call(organisation) }.not_to(change { space.reload.updated_at })
      missing_text
      described_class.call(organisation)
      expect(space.reload.updated_at).to be_within(1.minute).of(Time.current)
    end

    it 'leaves the index of a package that is already served alone' do
      organisation.update_columns(active_embedding_space_id: space.id, ai_package_id: create(:ai_package, :with_tiers, active: true).id)
      missing_text
      described_class.call(organisation)
      expect(reindex).not_to have_received(:perform_later)
    end
  end
end
