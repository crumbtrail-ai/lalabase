# frozen_string_literal: true

# The indexes an organisation built with an access of its own, as far as the access leaves
# with them. An index of a package is not touched: it belongs to an access of the
# operator, and the organisation may choose that package again. Two exceptions, both for an
# access of the platform chosen without a package (Organisation#ai_platform_search?): the
# index it fills goes with it (.platform), and an index another account holds under the
# same name makes room for it (.delete).
#
# Entry point: .active, .serving?, .platform, .vectors?, .delete, .discard
module Embeddings
  module OwnSpaces
    module_function

    # The index that answers today, whoever built it.
    def active(organisation)
      id = organisation.active_embedding_space_id
      ActsAsTenant.with_tenant(organisation) { EmbeddingSpace.find_by(id:, organisation_id: organisation.id) } if id
    end

    # Is the index that answers today one of these? Also beside a package: until its own index
    # is complete, or after the operator went back.
    def serving?(organisation)
      space = active(organisation)
      space.present? && space.ai_credential_id.nil?
    end

    # The index of the access of the platform the organisation chose for its search alone.
    def platform(organisation)
      return unless organisation.ai_platform_search?

      ActsAsTenant.with_tenant(organisation) do
        EmbeddingSpace.find_by(organisation_id: organisation.id, ai_credential_id: organisation.embedding_credential_id,
                               **organisation.slice(:embedding_provider, :embedding_model, :embedding_dims))
      end
    end

    # Any vector at all, also one that no index claims (from before the spaces existed).
    def vectors?(organisation)
      ActsAsTenant.with_tenant(organisation) { ContentEmbedding.exists?(organisation_id: organisation.id) }
    end

    # Rows without a credential of the operator: built with an own key, which the row holds
    # a copy of, or left behind by a credential that was deleted. Neither can be asked again.
    #
    # @param new_triple [Hash, nil] the index about to be built. Vectors that carry its
    #   name although no index claims them came from an unknown access and go as well.
    # @param credential_id [String, nil] the access of the platform that builds it. An index
    #   carries one name per model and length, so one of another account gives it up. An own
    #   key takes another length instead (Lalabase::Llm::Factory.own_embedding_check).
    def delete(organisation, new_triple: nil, credential_id: nil)
      ActsAsTenant.with_tenant(organisation) do
        spaces = EmbeddingSpace.where(organisation_id: organisation.id)
        gone = spaces.where(ai_credential_id: nil)
        gone = gone.or(spaces.where(new_triple).where.not(ai_credential_id: credential_id)) if new_triple && credential_id
        gone.find_each { |space| discard(space) }
        next if new_triple.nil? || spaces.exists?(new_triple)

        ContentEmbedding.where(organisation_id: organisation.id, **new_triple).delete_all
      end
    end

    def discard(space)
      ActsAsTenant.with_tenant(space.organisation) do
        space.content_embeddings.delete_all
        space.destroy!
      end
    end
  end
end
