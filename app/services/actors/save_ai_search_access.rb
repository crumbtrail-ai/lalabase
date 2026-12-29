# frozen_string_literal: true

# Stores the organisation's own access for finding content ("Inhalte finden"), the one
# customer-facing writer of the embedding_* columns, and starts the index for it. That is
# an own key or an access of the platform (Embeddings::PlatformOffers), never both.
#
# It takes what Lalabase::Llm::SearchAccessCheck was answered and nothing else: an access
# nobody has asked is never stored, because storing it sends the texts of the whole
# organisation there.
#
# ⚠️ A new recipient starts with an empty index, never with a staged switch. A switch
# keeps the old reader until the new index is complete; here the old reader is gone with
# the key that was replaced. So the pointer is cleared, vectors no access answers for any
# more are deleted, and Embeddings::BackfillOrganisationJob fills the new index. Until
# then the search runs over the full text.
module Actors
  class SaveAiSearchAccess < BaseActor
    ERROR_SCOPE = Lalabase::Llm::SearchAccessCheck::ERROR_SCOPE

    Factory = ::Lalabase::Llm::Factory

    # @param access [Lalabase::Llm::SearchAccessCheck::Access]
    def initialize(organisation:, access:, current_user:)
      super()
      @organisation = organisation
      @access = access
      @current_user = current_user
    end

    def record
      @organisation
    end

    def perform
      # Every vector of the index before is deleted below. A plain FOR UPDATE would hold up
      # each new row that names this organisation until then.
      @organisation.lock!('FOR NO KEY UPDATE')
      # A package brings its own access for the search. This one would lie idle beside it.
      reject!(:package_governs) if @organisation.ai_package&.curated?
      raise ActiveRecord::StaleObjectError.new(@organisation, 'update') unless @access.judged_against?(@organisation)

      reject!(:offer_gone) unless still_offered?

      previous = AiSearchAccessAudit.snapshot(@organisation, removing: true)
      # Rails compares a new value with the one before. A key that cannot be decrypted any more
      # would raise there and could never be replaced, so the row lets go of it first.
      @organisation.update_columns(embedding_access_token: nil) if @access.columns.key?(:embedding_access_token)
      @organisation.assign_attributes(@access.columns)
      renew_index(previous) unless tracked?
      @organisation.save!
      reject!(:conflict) if !tracked? && Factory.embedding_failure(@organisation)

      after = AiSearchAccessAudit.snapshot(@organisation, removing: true)
      after['embedding_access_token'] = previous['embedding_access_token'] unless @access.columns.key?(:embedding_access_token)
      AiSearchAccessAudit.call(organisation: @organisation, current_user: @current_user, before: previous, after:)
    end

    def enqueue_jobs
      return if tracked? || !@organisation.ai_enabled?

      enqueue_after_commit do
        Embeddings::RetireSpaceJob.perform_later(@organisation.id, @left_space.id) if @left_space
        Embeddings::BackfillOrganisationJob.perform_later(@organisation)
      end
    end

    private

    # The provider was asked in front of the lock, and its answer can take seconds. An access
    # the operator withdrew or switched off meanwhile must not be stored any more.
    def still_offered?
      return true unless @access.columns[:embedding_credential_id]

      ::Embeddings::PlatformOffers.call(organisation: @organisation).any? { |offer| offer.columns <= @access.columns }
    end

    # Where the operator has taken charge of the index, a change of the model is checked
    # and approved on the page made for it. Only the access is stored here.
    def tracked?
      return @tracked if defined?(@tracked)

      @tracked = Embeddings::Installation.tracked?(@organisation.id)
    end

    # The index of the package that was just left can be the very one this access of the
    # platform would build: same account, same model, same length. It stays, and what an own
    # key filled before that package goes as it does with a new index.
    def renew_index(previous)
      if @organisation.ai_platform_search? && Factory.restores_active_access?(@organisation, package: nil)
        Embeddings::OwnSpaces.delete(@organisation)
      elsif new_index?(previous)
        start_anew
      end
    end

    # A rotated key at the same recipient keeps its index.
    def new_index?(previous)
      moved = previous.except('embedding_access_token') != AiSearchAccessAudit.snapshot(@organisation).except('embedding_access_token')
      moved || Factory.embedding_failure(@organisation, space: :active).present?
    end

    def start_anew
      # The rule of Actors::SelectAiPackage.before_cutover: on such an installation a
      # second standard build is the operator's to start.
      reject!(:operator_required) if Embeddings::Installation.installed? && index_exists?

      active = Embeddings::OwnSpaces.active(@organisation)
      # The index of a package stays for the day the package is chosen again, marked as
      # left, so that a return compares its vectors with the texts of that day.
      @left_space = active if active&.ai_credential_id
      @left_space&.update_columns(retired_at: Time.current)
      @organisation.active_embedding_space_id = nil
      Embeddings::OwnSpaces.delete(@organisation, new_triple: triple, credential_id: @organisation.embedding_credential_id)
    end

    def index_exists?
      @organisation.active_embedding_space_id.present? || Embeddings::OwnSpaces.vectors?(@organisation)
    end

    def triple
      { embedding_provider: @organisation.embedding_provider,
        embedding_model: @organisation.embedding_model || Lalabase::Llm::OpenAiProvider::DEFAULT_EMBEDDING_MODEL,
        embedding_dims: @organisation.embedding_dims || Lalabase::Llm::Provider::DEFAULT_EMBEDDING_DIMS }
    end

    def reject!(code)
      raise ActorError.new(I18n.t("#{ERROR_SCOPE}.#{code}"), code:)
    end
  end
end
