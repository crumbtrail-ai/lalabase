# frozen_string_literal: true

# Hands the reader of an organisation without one the index of its configured access. An
# index that was left and is chosen again (the same package after a time with an own key)
# still holds its vectors, and only those of an unchanged text may answer again. The rest
# is filled by the run that follows (Embeddings::ActivationBackfill with refill).
#
# Until 28 December 2026 such an index got the pointer and kept its mark as left. The
# reader refuses a left index, so "Inhalte finden" stayed broken whatever was chosen next.
#
# ⚠️ Compares every vector of the index with its text: call it from a job.
#
# Entry point: .call
module Embeddings
  class StartServing
    def self.call(**kwargs)
      new(**kwargs).call
    end

    # @param space [EmbeddingSpace] of the configured access (Embeddings::EnsureSpace)
    def initialize(organisation:, space:)
      @organisation = organisation
      @space = space
    end

    # @return [Boolean] does the index answer now
    def call
      ActsAsTenant.with_tenant(@organisation) do
        OrganisationReindexer.index_current_texts(organisation: @organisation, space: @space) if @space.retired_at
        @organisation.with_lock('FOR NO KEY UPDATE') { serve if theirs? }
      end
      @organisation.active_embedding_space_id == @space.id
    end

    private

    # Asked again under the lock: comparing the texts can take a while.
    def theirs?
      return false unless @organisation.ai_enabled? && [nil, @space.id].include?(@organisation.active_embedding_space_id)

      Lalabase::Llm::Factory.embedding_space_for(@organisation, space: :configured) == @space.triple
    rescue Lalabase::Llm::Factory::MissingCredentialError
      false
    end

    # A pointer move, not a state change of the organisation: no validations, no callbacks.
    def serve
      EmbeddingSpace.where(id: @space.id, organisation_id: @organisation.id).update_all(retired_at: nil)
      @organisation.update_columns(active_embedding_space_id: @space.id)
    end
  end
end
