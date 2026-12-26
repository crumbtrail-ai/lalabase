# frozen_string_literal: true

# Local, opt-in cleanup of a previously active generation. Keep the history
# and the original index. A preview is for one exact period and stock only.
# Entry point: preview, prune
module Embeddings
  class Lifecycle
    class RetiredGenerations
      def initialize(store:)
        @store = store
        @org_id = store.org.id
        duration = ENV['LALABASE_EMBEDDING_RETENTION_DAYS']
        @days = duration.to_i if duration&.match?(/\A[1-9][0-9]{0,8}\z/)
        @history = store.history.select(:id, :state, :finished_at, :target_generation_id, :superseded_by_id,
                                        :from_activation_id, :inflight_batch).index_by(&:id)
        @orders = @history.values.group_by(&:target_generation_id)
      end

      def preview
        counts = Vector.where(organisation_id: @org_id).group(:generation_id).count
        { days: @days, generations: @orders.keys.sort.map { |id| candidate(id, counts.fetch(id, 0)) } }
      end

      def prune(actor_id:, entry:, removed:)
        id = entry.fetch(:generation_id)
        @store.authorize_actor!('operator', actor_id)
        @store.authority.authorize!(Retention::Disposal.new(@org_id, id), action: :prune, store: @store)
        vectors = Vector.of(organisation_id: @org_id, generation_id: id)
        current = candidate(id, vectors.count)
        raise Refused, :stale unless current[:eligible] && current.merge(rows: current[:rows] + removed) == entry

        count = vectors.order(:embeddable_type, :embeddable_id).limit(Retention::SLICE).delete_all
        raise Refused, :conflict if count.zero?

        Register.record(action: :prune, organisation_id: @org_id, actor_id:, result: :ok, generation_id: id, removed: count, days: @days)
        count
      end

      private

      def candidate(id, rows)
        retired = retirement(id)
        reason = if !retired then :protected
                 elsif !@days then :disabled
                 elsif rows.zero? then :empty
                 elsif retired > @days.days.ago then :recent
                 end
        { generation_id: id, days: @days, retired_at: retired&.utc&.iso8601(6), rows:, eligible: !reason, reason: }
      end

      # A generation may have served more than once. Count from the last
      # successor taking over, or a more recent cancelled return to it.
      def retirement(id)
        orders = @orders.fetch(id, [])
        return unless @store.active && orders.any? { |row| row.state == 'completed' }

        dates = orders.map { |row| ended_at(row) }
        dates.max if dates.all?
      end

      def ended_at(row)
        return if row.inflight_batch || !row.finished_at
        return row.finished_at if row.state == 'aborted'
        return unless row.state == 'completed'

        successor = @history[row.superseded_by_id]
        successor.finished_at if successor&.state == 'completed' && successor.from_activation_id == row.id
      end
    end
  end
end
