# frozen_string_literal: true

module Embeddings
  # Fills the index of an organisation that has just set up its own access for finding
  # content (Actors::SaveAiSearchAccess). The activation of the AI runs the same backfill
  # inside its request; this one follows a request that has already waited for a provider.
  class BackfillOrganisationJob < ApplicationJob
    queue_as :default

    # One after the other, never dropped: the second one is about the access that was
    # stored while the first one ran.
    limits_concurrency to: 1, key: ->(organisation) { organisation }, duration: 10.minutes, on_conflict: :block

    def perform(organisation)
      return unless organisation.ai_enabled?
      return if Installation.tracked?(organisation.id)

      # Also hands a rotated key to the index that stays.
      EnsureSpace.call(organisation:)
      ActivationBackfill.call(organisation)
    rescue Lalabase::Llm::Factory::MissingCredentialError
      Rails.logger.info("BackfillOrganisationJob: organisation #{organisation.id} has no usable access")
    end
  end
end
