# frozen_string_literal: true

# The indexes an organisation built with an access of its own, as far as the access leaves
# with them. An index of a package is never touched: it belongs to an access of the
# operator, and the organisation may choose that package again.
#
# Entry point: .active, .serving?, .vectors?, .delete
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

    # Any vector at all, also one that no index claims (from before the spaces existed).
    def vectors?(organisation)
      ActsAsTenant.with_tenant(organisation) { ContentEmbedding.exists?(organisation_id: organisation.id) }
    end

    # Rows without a credential of the operator: built with an own key, which the row holds
    # a copy of, or left behind by a credential that was deleted. Neither can be asked again.
    #
    # @param new_triple [Hash, nil] the index about to be built. Vectors that carry its
    #   name although no index claims them came from an unknown access and go as well.
    def delete(organisation, new_triple: nil)
      ActsAsTenant.with_tenant(organisation) do
        spaces = EmbeddingSpace.where(organisation_id: organisation.id)
        spaces.where(ai_credential_id: nil).find_each do |space|
          space.content_embeddings.delete_all
          space.destroy!
        end
        next if new_triple.nil? || spaces.exists?(new_triple)

        ContentEmbedding.where(organisation_id: organisation.id, **new_triple).delete_all
      end
    end
  end
end
