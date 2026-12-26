# frozen_string_literal: true

# A message authorizes no operation by itself. Only a safe checkpoint
# permits the watcher to redeliver the same attempt after worker loss.
# Entry point: perform
module Embeddings
  class Lifecycle
    class OperationsJob < WorkJob
      def perform(payload)
        message = Message.parse(payload)
        # Keep local processing alive. An ordinary writer must still pass
        # its own release and access checks before any transmission.
        return super unless message.work == 'build'
        return leave(:closed) unless release.call

        @place = message.place
        org = message.organisation_id
        lifecycle = Lifecycle.new(organisation_id: org, authority: authority(org))
        # Claim and finish on the same session that Build locks for dispatch.
        # A duplicate cannot pause a live worker or overtake a recovery.
        Claims.alone(name: ['build', org]) do
          decision = lifecycle.resolve
          order = decision.order
          return leave(:stale) unless order&.state == 'building' && Place.for(order) == @place
          return leave(:activation_only) if decision.order_scope == 'activate'

          if order.inflight_batch
            lifecycle.interrupt(@place, :interrupted)
            return leave(:duplicate)
          end

          attempt = BuildAttempt.new(order:)
          return leave(:duplicate) unless attempt.claim

          super.tap { attempt.finish }
        end
      rescue Refused => e
        # WorkJob retries only the unsent part of an ordinary change.
        # Only the watcher may recover lost work from a safe checkpoint.
        raise if e.is_a?(Deferred) && message.work != 'build'

        leave(e.reason)
      end

      private

      def release = Release

      def authority(organisation_id)
        Authority::Verified.new(organisation_id:, release:, worker: @place)
      end
    end
  end
end
