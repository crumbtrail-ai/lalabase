# frozen_string_literal: true

# A start authorizes exactly one pass. Redelivery is possible before dispatch
# or after an atomic vector and charge commit. Never repeat an open request.
# Entry point: recover, schedule, claim, shipping, checkpoint, finish
module Embeddings
  class Lifecycle
    class BuildAttempt
      # Allow a full watcher interval for normal queue delivery.
      GRACE = 15.minutes

      def self.recover
        Store.each_build do |row|
          next if row.approval.fetch('scope') == 'activate'

          new(order: row.receipt).recover(row.approved_at)
        rescue Refused => e
          Rails.logger.info("Embedding build recovery skipped (#{e.reason})")
        rescue StandardError => e
          Rails.logger.error("Embedding build recovery failed (#{e.class})")
        end
      end

      def initialize(order:)
        @order = order
        @org = order.organisation_id
        @place = Place.for(order)
        name = [@org, order.id, order.attempt].join(':')
        @intent = "queue:#{name}"
        @position = "position:#{name}"
        @key = "#{Register::PREFIX}:attempt:#{name}"
      end

      # In the start transaction, before the queue is contacted.
      def schedule
        Register.write(@intent, Time.current.iso8601(6))
      end

      def claim
        result = SystemSetting.insert({ key: @key, value: 'working' }, unique_by: :key, returning: %w[id])
        result.rows.any? || change('queued', 'working')
      end

      def shipping = change('working', 'shipping')
      def position = Register.read(@position)

      # A paid input may already have moved, leaving no vector to indicate
      # progress. Commit the last settled position with usage and stock.
      def checkpoint(position)
        Register.write(@position, position)
        change('shipping', 'working')
      end

      def finish
        change(%w[working shipping], 'finished')
      end

      # The session lock outlives each request. Losing it is not evidence that
      # the provider received nothing. A stranded reservation needs settlement.
      def recover(approved_at)
        return unless due?(approved_at)

        authority = Authority::Verified.new(organisation_id: @org, worker: @place)
        lifecycle = Lifecycle.new(organisation_id: @org, authority:)
        redeliver = false
        Build.alone(@org) do
          next unless due?(approved_at) && Release.call

          current = lifecycle.resolve
          next unless current.order == @order

          state = marker&.value
          if @order.inflight_batch || state == 'shipping'
            lifecycle.interrupt(@place, :interrupted)
          elsif current.build.reason == :quota
            # A missing envelope must not turn a quota stop into a
            # deferred start on next month's balance.
            lifecycle.interrupt(@place, :quota)
          elsif current.build.reason == :budget && state == 'working'
            # The worker may have died after its final charge but before
            # deciding whether the stock still allows a manual handover.
            lifecycle.interrupt(@place, :budget) unless Build.covered?(lifecycle, @order)
            finish
          elsif current.build.reason.nil? && Place.of(current.build) == @place
            redeliver = requeue
          end
        end
        # The worker claims under the same lock and does not wait for it.
        # Sent while the lock is held, a quick worker leaves it as busy.
        deliver if redeliver
      end

      private

      def marker
        SystemSetting.find_by(key: @key)
      end

      def due?(approved_at)
        ApplicationRecord.uncached do
          receipt = marker
          # Old "started" markers lack a checkpoint. Only reconcile an
          # outstanding batch, never infer that an old pass needs a replay.
          return false if receipt && !%w[working shipping queued].include?(receipt.value) && !@order.inflight_batch

          queued_at = Register.read(@intent) unless receipt
          (receipt&.updated_at || (Time.iso8601(queued_at) if queued_at) || approved_at) <= GRACE.ago
        end
      end

      def requeue
        ApplicationRecord.transaction do
          SystemSetting.upsert({ key: @key, value: 'queued', updated_at: Time.current }, unique_by: :key)
          record_delivery(:requested)
        end
        true
      end

      def deliver
        OperationsJob.build(@order)
      rescue StandardError
        # The queue may already hold the message. Keep the same attempt.
        record_delivery(:uncertain)
        raise
      else
        record_delivery(:ok)
      end

      def record_delivery(result)
        Register.record(action: :redeliver, organisation_id: @org, actor_id: nil, result:, actual: @order)
      end

      def change(from, to)
        SystemSetting.where(key: @key, value: from).update_all(value: to, updated_at: Time.current) == 1
      end
    end
  end
end
