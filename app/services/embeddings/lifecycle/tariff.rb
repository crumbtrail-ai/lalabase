# frozen_string_literal: true

# A quote for a single pass within one billing month. Reservations cover
# physical requests independently, even if a build crosses a month boundary.
# Entry point: quote, units, measure
module Embeddings
  class Lifecycle
    class Tariff
      REGISTRY = Lalabase::Llm::ActionRegistry
      INDEXING = REGISTRY::DOCUMENT_INDEXING
      attr_reader :unit, :basis, :credit_terms

      def initialize(credential:, operator:, tokens_per_input:)
        @credential = credential
        @unit = operator ? 'micro_eur' : 'credits'
        @bound = tokens_per_input
        @rate = credential&.embedding_cost_per_1m_cents
        return unless @rate.is_a?(Integer) && (@rate.positive? || (@rate.zero? && !credential.included_in_quota?))

        @credit_terms = REGISTRY::ACTIONS.fetch(INDEXING)
        @request_basis = basis_for('request-v1')
        @basis = operator ? @request_basis : basis_for('order-month-v2')
      end

      # A confirmed order keeps the previous per-request rounding only
      # while every other price term still matches. New offers always use
      # the current tariff, including at the point of confirmation.
      def agreed_basis(approval)
        approval.fetch('price_basis') == @request_basis ? @request_basis : basis
      end

      def monthly?(approval)
        unit == 'credits' && basis.present? && approval.fetch('price_basis') == basis
      end

      def basis_for(version)
        terms = [version, unit, @rate, @credential.included_in_quota?, credit_terms, @bound]
        Digest::SHA256.hexdigest(terms.to_json)[0, 32].unpack('A8A4A4A4A12').join('-')
      end
      private :basis_for

      def self.credits(tokens) = REGISTRY.token_credits(tokens, **REGISTRY::ACTIONS.fetch(INDEXING))

      def units(tokens)
        raise Refused, :unpriced unless basis

        return self.class.credits(tokens) if unit == 'credits'

        (tokens * @rate).ceildiv(100)
      end

      def reservation(count)
        raise Refused, :unpriced unless basis
        raise Refused, :unbounded unless @bound

        units(count * @bound)
      end

      def quote(measurement, limit:)
        raise Refused, :unpriced unless basis
        raise Refused, :unbounded unless @bound && !measurement[:reasons].include?(:input_exceeds_bound)
        raise Refused, :unverified if measurement[:incomplete]

        limit ||= measurement.fetch(:upper) if unit == 'credits'
        raise Refused, :budget unless limit.is_a?(Integer) && limit >= measurement.fetch(:estimate)

        Authority::Price.new(unit, measurement.fetch(:estimate), limit, basis)
      end

      # A return excludes matching vectors in its approved target. For an upper
      # bound use a separate request per input, even when batches are possible.
      def measure(organisation:, target:, restore: nil)
        sources = Preflight::Sources.new(organisation:, target:, cuts: StreamingCuts.new, require_full_scan: true)
        @requests = Requests.new(target, aggregate: unit == 'credits') { |tokens| units(tokens) } if basis
        @records = @tokens = 0
        @incomplete = @oversize = false
        @gaps = Hash.new(0)
        existing = Vector.where(organisation_id: organisation.id, generation_id: restore).readonly if restore
        sources.each_batch do |batch|
          retained = Set.new if existing
          batch.group_by(&:type).each do |type, entries|
            held = existing&.where(embeddable_type: type, embeddable_id: entries.map(&:id))&.pluck(:embeddable_id, :source_hash).to_h
            entries.each do |input|
              if input.status == :ready && held[input.id] == input.source_hash
                retained << [type, input.id]
              else
                count(input)
              end
            end
          end
          yield batch, retained if block_given?
        end
        estimate = @requests&.total
        @oversize ||= @requests&.oversize
        reasons = sources.findings.keys & Census::UNRESOLVED_FINDINGS
        @incomplete ||= sources.owners.values.any? { |counts| counts.keys.intersect?(Census::UNRESOLVED) }
        reasons << :incomplete_sources if @incomplete
        reasons << :input_exceeds_bound if @oversize
        { records: @records, gaps: @gaps, tokens: @tokens, estimate:, unit:, upper: (@records * reservation(1) if basis && @bound && reasons.empty?),
          incomplete: reasons.any?, reasons: }
      end

      # While streaming an installation, retain no previous owner's cuts.
      class StreamingCuts < Preflight::Cuts
        def of(text)
          cut(text)
        end

        def compare(_owner, _expected)
          yield
        end
      end

      private

      def count(input)
        @incomplete ||= Census::UNRESOLVED.include?(input.status)
        return unless input.status == :ready

        @oversize ||= @bound && input.bytes > @bound
        @gaps[input.type] += 1
        @records += 1
        @tokens += input.characters.ceildiv(SwitchEstimate::CHARS_PER_TOKEN)
        @requests&.add(input)
      end

      # Check physical request sizes in either case. Customer credits
      # round once per order and month. Operator costs round per request.
      class Requests
        attr_reader :oversize

        def initialize(target, aggregate: false, &price)
          @aggregate = aggregate
          @provider = target.provider
          @room = Shipment.room(target) if ADAPTERS.include?(@provider)
          @price = price
          @total = 0
          @group = []
        end

        def add(input)
          return unless @room && !@oversize

          flush if @type != input.type || @group.size == @room
          @type = input.type
          @group << [input.bytes, input.characters.ceildiv(SwitchEstimate::CHARS_PER_TOKEN)]
        end

        def total
          flush
          return unless @room && !@oversize

          @aggregate && @total.positive? ? @price.call(@total) : @total
        end

        private

        # Build takes a fixed number of inputs. Shipment then splits each
        # group by bytes. A byte split does not enlarge the original group.
        def flush
          return if @group.empty?

          RequestBatch.split(@group, provider: @provider, &:first).each do |request|
            tokens = request.sum(&:last)
            @total += @aggregate ? tokens : @price.call(tokens)
          end
        rescue RequestBatch::InputTooLarge
          @oversize = true
        ensure
          @group.clear
        end
      end
    end
  end
end
