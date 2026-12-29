# frozen_string_literal: true

# What an organisation with its own key can choose for "Inhalte finden" without a second
# key: the accesses of the platform a published package already searches with. There is no
# switch for it. Publishing a package offers its search, withdrawing it ends the offer.
#
# The access an organisation has chosen stays its own when no package names it any more:
# it is always the first of the list, as long as it can be used.
#
# Entry point: .call
module Embeddings
  class PlatformOffers
    Factory = Lalabase::Llm::Factory

    # `key` names an offer in a form. It is a digest of everything the form said about it
    # (who gets the texts, where that is, whether it counts towards the quota), so a choice
    # made in front of other terms names nothing any more, and no id of a credential reaches
    # a page.
    Offer = Data.define(:credential, :triple, :recipient) do
      def key = Digest::SHA256.hexdigest([credential.id, triple, recipient, seat, processing, counted?].to_json)

      def counted? = credential.included_in_quota?

      # The value of "Anbieter" this offer stands under: OpenAI has an own key beside it,
      # every other provider of the platform stands for itself.
      def choice = native? ? AiCredential::PROVIDER_OPENAI : key

      def native? = credential.provider == AiCredential::PROVIDER_OPENAI

      def columns = { embedding_credential_id: credential.id, **triple }

      def chosen_by?(organisation) = credential.id == organisation.embedding_credential_id

      # Whether the provider sits in the EU and computes there alone: true, false, or nil
      # where the operator recorded nothing. Answered by the rule of the comparison, for a
      # package of this one access.
      def seat = alone.company_axis

      def processing = alone.processing_axis

      private

      def alone = AiPackage.new(embedding_credential: credential)
    end

    def self.call(**kwargs)
      new(**kwargs).call
    end

    def initialize(organisation:)
      @organisation = organisation
    end

    # @return [Array<Offer>] one per recipient, the chosen one first
    def call
      [chosen, *published].compact.uniq(&:recipient)
    end

    private

    def chosen
      return unless @organisation.ai_platform_search?

      # A bare copy: whether an index of this organisation is in the way is not the question.
      copy = Organisation.new(@organisation.slice(:embedding_provider, :embedding_model, :embedding_dims))
      copy.embedding_credential = @organisation.embedding_credential
      offer(copy.embedding_credential, copy, nil)
    end

    # Where the operator has taken charge of the indexes, a first search over the platform
    # is a package's: the review there compares packages.
    def published
      return [] if Installation.installed?

      AiPackage.published.ordered.includes(:embedding_credential).map do |package|
        offer(package.embedding_credential, Organisation.new, package)
      end
    end

    def offer(credential, organisation, package)
      triple = Factory.embedding_triple_for(organisation, package:)
      recipient = Factory.embedding_recipient_label(organisation, package:)
      Offer.new(credential:, triple:, recipient:) if recipient
    rescue Factory::MissingCredentialError
      nil
    end
  end
end
