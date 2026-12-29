# frozen_string_literal: true

# Where "Inhalte finden" stands on the page of the AI access: whether the content of the
# organisation can be found by meaning, who reads the texts for it, whether the
# organisation set that access up itself, and whether it is one of the platform.
#
# Entry point: .call
module Embeddings
  class AccessState
    # missing   nobody is set up for it
    # broken    somebody is, and that access cannot be used
    # waiting   set up, and filled once the AI is switched on
    # paused    set up, and nothing is read at the moment (the quota)
    # working   texts are being read
    # partial   some texts failed
    # ready     everything the pipeline was given is done
    # reviewed  the operator's review of the index says it instead (its own notice)
    STATES = %i[missing broken waiting paused working partial ready reviewed].freeze

    Result = Data.define(:state, :recipient, :own, :platform) do
      def missing? = state == :missing

      # Somebody has something to do before the AI can look things up.
      def attention? = missing? || state == :broken

      # It runs and does not find everything: new texts are not read, or some failed.
      def incomplete? = %i[paused partial].include?(state)
    end

    def self.call(**kwargs)
      new(**kwargs).call
    end

    # @param overview [Embeddings::Lifecycle::Review::Overview, nil] the review, where
    #   the operator has taken charge of the index
    def initialize(organisation:, overview: nil)
      @organisation = organisation
      @overview = overview
    end

    def call
      own = @organisation.ai_own_search_in_use?
      Result.new(state:, recipient: Lalabase::Llm::Factory.embedding_recipient_label(@organisation, package: :current),
                 own:, platform: own && @organisation.ai_platform_search?)
    end

    private

    # Writing and reading can have two recipients while an index is rebuilt, and either
    # can be the one that is broken.
    def state
      failure = Lalabase::Llm::Factory.embedding_failure(@organisation)
      return :missing if failure == :not_configured
      return :reviewed if @overview
      return :broken if failure || Lalabase::Llm::Factory.embedding_failure(@organisation, space: :active)
      return :waiting unless @organisation.ai_enabled?

      by_progress(IndexHealth.call(organisation: @organisation))
    end

    # Work that is left comes first: a failed text is counted from the start of a build.
    def by_progress(health)
      return :paused if health.paused?
      return :working if health.pending.positive?

      gaps = gaps_of_own_index
      return :paused if gaps == :paused
      return :working if gaps == :filling

      gaps || health.failed.positive? ? :partial : :ready
    end

    # The index of a new own access is filled by one run over everything
    # (ActivationBackfill), and no record waits for that. Saving the access starts it again.
    def gaps_of_own_index
      return unless @organisation.ai_own_search_in_use?

      space = OwnSpaces.active(@organisation)
      triple = space ? space.triple : Lalabase::Llm::Factory.embedding_space_for(@organisation, space: :configured)
      return unless OrganisationReindexer.gaps?(organisation: @organisation, space: triple)

      # An access of the platform counts towards the quota. The run stops there, and the
      # next month takes it up again (AiQuotaMonthlyResumeJob).
      return :paused if EmbeddingReprocessingService.pause_reason(@organisation) == :quota

      # A gap older than the longest run has no run any more.
      (space || @organisation).updated_at.after?(ReindexOrganisationJob::LONGEST_RUN.ago) ? :filling : :left
    end
  end
end
