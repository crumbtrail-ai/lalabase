# frozen_string_literal: true

# Only the holder of this exact outstanding batch can commit its usage.
# PostgreSQL keeps reservations monotone, including unused headroom.
# Entry point: reserve, finish
module Embeddings
  class Lifecycle
    class Settlement
      BillingSource = Data.define(:provider_name, :billing_credential)

      def initialize(store:, row:)
        @store = store
        @row = row
        @target = store.generation(row)
        @org = store.org
      end

      def reserve(count, largest:)
        raise Refused, :invalid_reservation unless count.is_a?(Integer) && count.between?(1, Shipment.room(@target))

        id = @target.recipient.fetch('credential_id')
        proof = @store.attestation(id) || raise(Refused, :unknown)
        credential = @store.package(@row.approval.fetch('package_id')).embedding_credential
        tariff = Tariff.new(credential:, operator: operator?, tokens_per_input: proof.fetch('tokens_per_input'))
        raise Refused, :price_changed unless tariff.agreed_basis(@row.approval) == @row.approval.fetch('price_basis')

        # Require both a provider guarantee and a conservative local
        # input screen. A new or edited source may have outgrown the plan.
        raise Refused, :unbounded unless largest.is_a?(Integer) && largest.between?(1, proof.fetch('tokens_per_input'))

        amount = tariff.reservation(count)
        # Store already checked the live monthly gate. The conservative
        # reservation limits this order. Only actual usage consumes quota.
        reference = SecureRandom.uuid
        Register.write("request:#{reference}", { rate: credential.embedding_cost_per_1m_cents, counted: credential.included_in_quota?,
                                                 monthly: tariff.monthly?(@row.approval), credit_terms: tariff.credit_terms,
                                                 reserved_at: Time.current.iso8601(6), count:, bound: count * proof.fetch('tokens_per_input') })
        [amount, reference]
      end

      def finish(tokens:, actor_id:, manual: false)
        batch = @row.inflight_batch || raise(Refused, :wrong_batch)
        details = Register.read("request:#{batch.fetch('reference')}") || raise(Refused, :wrong_batch)
        raise Refused, :invalid_usage unless tokens.is_a?(Integer) && tokens.between?(0, details.fetch('bound'))

        amount = charge(tokens, details)
        raise Refused, :invalid_usage if amount > batch.fetch('units')

        previous = @row.receipt
        @row.update!(inflight_batch: nil)
        @store.audit(:settle, actor_id, previous, @row.receipt, manual:, tokens:, amount:, unit: @row.approval.fetch('unit'))
        if @row.state == 'building'
          if !operator? && amount.positive? && details.fetch('counted') && Lalabase::Llm::QuotaLedger.for(@org).hard_exhausted?
            pause(actor_id, 'quota')
          elsif manual
            pause(actor_id, 'interrupted')
          end
        end
        @row.receipt
      end

      private

      def pause(actor_id, reason)
        previous = @row.receipt
        @row.update!(state: 'paused', reason:)
        @store.audit(:pause, actor_id, previous, @row.receipt, reason:)
      end

      def operator? = @row.approver_kind == 'operator'

      def charge(tokens, details)
        return 0 if tokens.zero?
        return (tokens * details.fetch('rate')).ceildiv(100) if operator?

        # Deleting an access nullifies its prior usage rows. A late reply
        # has the same attribution, with the original cost and credits.
        credential = AiCredential.lock('FOR KEY SHARE').find_by(id: @target.recipient.fetch('credential_id'))
        provider = BillingSource.new(@target.provider, credential)
        # The order lock serializes changes to this counter. The usage,
        # counter and settlement all commit or roll back together.
        reserved_at = Time.iso8601(details.fetch('reserved_at'))
        key = "tokens:#{@org.id}:#{@row.id}:#{reserved_at.strftime('%Y-%m')}"
        # A reservation predating the monthly tariff has no such flag.
        monthly = details.fetch('monthly', false)
        previous = monthly ? (Register.read(key) || 0) : 0
        billing = Lalabase::Llm::UsageTracking::EmbeddingRate.new(details.fetch('rate'), details.fetch('counted'),
                                                                  details.fetch('credit_terms').symbolize_keys, previous)
        usage = Lalabase::Llm::UsageTracking.record_embedding(organisation: @org, provider:, total_tokens: tokens,
                                                              action: Tariff::INDEXING, model: @target.model, fragment_count: details.fetch('count'),
                                                              reserved_rate: billing)
        raise Refused, :booking_failed unless usage&.persisted?

        # A late reconciliation belongs to the month whose quota admitted
        # the request. Correct the existing row before this transaction commits.
        Register.write(key, previous + tokens) if monthly
        usage.update!(used_at: reserved_at) unless usage.used_at.all_month.cover?(reserved_at)
        usage.credits_used
      end
    end
  end
end
