# frozen_string_literal: true

# Takes the organisation's own access for finding content away again: the key, what was
# stored with it, and every vector it computed. The vectors go too, because nobody
# can ask that index any more, and the copy of the key beside it goes with them.
#
# With an access of the platform it is the same promise without a key: the index it filled
# goes, whichever package filled it before. Beside a package only the choice goes, because
# the index may be the one that package reads.
#
# Like Actors::RemoveAiConfiguration this works on a row that no longer validates and with
# a key that cannot be decrypted: a revocation must not depend on either.
module Actors
  class RemoveAiSearchAccess < BaseActor
    def initialize(organisation:, current_user:)
      super()
      @organisation = organisation
      @current_user = current_user
    end

    def record
      @organisation
    end

    def perform
      # As in Actors::SaveAiSearchAccess: the delete below must not hold up other inserts.
      @organisation.lock!('FOR NO KEY UPDATE')
      previous = AiSearchAccessAudit.snapshot(@organisation, removing: true)
      cleared = AiSearchAccessAudit::COLUMNS.index_with(nil).merge(updated_at: Time.current)
      # Where the operator has taken charge of the index its generations stay his. Without
      # the key nothing reads or fills them.
      tracked = Embeddings::Installation.tracked?(@organisation.id)
      platform = Embeddings::OwnSpaces.platform(@organisation) unless tracked || @organisation.ai_package&.curated?
      cleared[:active_embedding_space_id] = nil if !tracked && answers?(platform)
      raise ActiveRecord::StaleObjectError.new(@organisation, 'update') unless @organisation.update_columns(cleared)

      Embeddings::OwnSpaces.delete(@organisation) unless tracked
      Embeddings::OwnSpaces.discard(platform) if platform
      AiSearchAccessAudit.call(organisation: @organisation, current_user: @current_user, before: previous,
                               after: AiSearchAccessAudit.snapshot(@organisation, removing: true))
    end

    private

    # Is the index that answers today one of those that go?
    def answers?(platform)
      Embeddings::OwnSpaces.serving?(@organisation) || (platform.present? && platform.id == @organisation.active_embedding_space_id)
    end
  end
end
