# frozen_string_literal: true

module Embeddings
  # Runs once when an organisation ACTIVATES the AI opt-in (D2 review
  # decision): everything the pipelines deliberately skipped while AI was off
  # must catch up, or RAG chat and semantic search stay silently incomplete.
  #
  # Four halves by now:
  # 0. The vector-space POINTER (KI-Pakete P4b precondition 3). Nothing gave a newly
  #    activated org an active_embedding_space_id: the column's only writers were
  #    Actors::FlipEmbeddingModel — which only ever runs for an org that already has a
  #    staged switch to finish — and the one-off `embeddings:backfill_spaces` task.
  #    See #ensure_active_space_pointer.
  # 1. Content embeddings — delegates to EmbeddingReprocessingService, which
  #    only enqueues records whose embeddings_creation_flag is still unset.
  #    Cost is proportional to what was actually missed.
  # 2. A space that was just initialised may be empty although the records count as done:
  #    their vectors belonged to an index that was left or deleted
  #    (Actors::SaveAiSearchAccess). See #refill_index.
  # 3. Repo indexes — the indexer settles indexes as failed-with-marker while
  #    AI is off (JobSupport#ai_enabled_or_settle_index!), and connect-created
  #    indexes may still sit at 'pending' if their job never ran. Exactly those
  #    two states are re-enqueued; real failures (other error_message) are NOT
  #    retried here — retrying e.g. an auth failure would just fail again and
  #    hide the actionable error from the admin.
  #
  # Extracted from AiSettingsController#activate so the revive filter is unit-
  # testable without request-level after_commit timing interference.
  class ActivationBackfill
    # How long a run for the index before may take to notice that its access is gone. It
    # asks in front of every request (Lalabase::Llm::Factory).
    LEFT_RUN_STOPS_WITHIN = 5.minutes

    def self.call(organisation, refill: false)
      new(organisation, refill:).call
    end

    # @param refill [Boolean] look for gaps in the index that serves as well. The caller
    #   has just handed it to the reader (Embeddings::BackfillOrganisationJob).
    def initialize(organisation, refill: false)
      @organisation = organisation
      @refill = refill
    end

    # @return [Hash] the EmbeddingReprocessingService result ({success:, total_jobs:, …}).
    #   RETURNED rather than discarded: that service reports its refusals (AI off, quota
    #   exhausted) and its own rescue in the RETURN VALUE, never by raising. Dropping it
    #   here made a catch-up that enqueued nothing indistinguishable from one that enqueued
    #   five hundred, and the caller then announced plain success either way. The repo-index
    #   revive stays a side effect: it has no failure to report that is not already logged.
    def call
      return { success: true, total_jobs: 0, managed: true } if Installation.tracked?(@organisation.id)

      # A resume after the quota comes from a job or the admin area, which have no tenant.
      ActsAsTenant.with_tenant(@organisation) { catch_up }
    end

    # The decision point of the revive half, kept as a PURE class method so the
    # filter can be unit-tested with plain ProjectIndex instances — no repo
    # factories, whose connect callback enqueues jobs and muddies spy counts.
    def self.revivable_index?(index)
      return false if index.nil?
      return true if index.status == 'pending'

      index.status == 'failed' &&
        index.error_message == Lalabase::Indexer::JobSupport::AI_DISABLED_ERROR_MESSAGE
    end

    private

    def catch_up
      # BEFORE the embedding work, so the pointer already names the space those
      # vectors land in (writes go to the CONFIGURED triple, which is exactly what
      # EnsureSpace resolves).
      @organisation.with_lock { ensure_active_space_pointer if @organisation.ai_enabled? }
      result = EmbeddingReprocessingService.new(@organisation).call
      refill_index
      revive_gate_settled_repository_indexes
      result
    end

    # Initialise the reader only for an explicitly selected destination.
    # An existing pointer survives reactivation. Its use still depends on
    # current access, and a missing choice must not prevent chat opt-in.
    def ensure_active_space_pointer
      return if @organisation.active_embedding_space_id.present?

      @new_space = StartServing.first(organisation: @organisation, space: EnsureSpace.call(organisation: @organisation))
      return unless @new_space

      Rails.logger.info("Embeddings::ActivationBackfill: organisation #{@organisation.id} " \
                        "now serves from #{@new_space.label}")
    rescue StandardError => e
      Rails.logger.warn("Embeddings::ActivationBackfill: organisation #{@organisation.id} " \
                        "activated WITHOUT a vector-space pointer (#{e.class}). " \
                        'Staged switches are unavailable until it has one — run ' \
                        "\"embeddings:backfill_spaces[#{@organisation.id}]\" once credentials resolve.")
    end

    # An own access asks again each time it is saved: a run that a provider cut off is
    # taken up by nobody else.
    def refill_index
      space = @new_space || (OwnSpaces.active(@organisation) if @refill || @organisation.ai_own_search_in_use?)
      return unless space && @organisation.ai_enabled? && OrganisationReindexer.gaps?(organisation: @organisation, space: space.triple)

      # Embeddings::AccessState reads from the date whether a run can still be under way. An
      # index that is taken up again (saved once more, or in the month after the quota
      # stopped it) is older than any run.
      space.touch

      # One run per organisation, a second one is dropped. Where a run for the index
      # before holds that place, nobody would ask for this one again.
      return unless ReindexOrganisationJob.perform_later(@organisation).discarded?

      ReindexOrganisationJob.set(wait: LEFT_RUN_STOPS_WITHIN).perform_later(@organisation)
    end

    def revive_gate_settled_repository_indexes
      # Without the operator switch the indexer job would skip anyway — don't enqueue
      # guaranteed no-ops.
      return unless @organisation.code_indexing?
      return if EmbeddingReprocessingService.pause_reason(@organisation)

      ProjectRepository.where(organisation: @organisation).includes(:project_index).find_each do |repo|
        next unless self.class.revivable_index?(repo.project_index)

        ProjectIndexerJob.perform_later(repo)
      end
    end
  end
end
