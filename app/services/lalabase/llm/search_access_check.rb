# frozen_string_literal: true

# The question before an organisation's own access for finding content is stored: does
# exactly what was typed answer, and how long are its vectors? Nothing is written here.
# Actors::SaveAiSearchAccess takes the answer and stores nothing it was not told by it.
#
# An access of the platform (Embeddings::PlatformOffers) is asked the same way. Nothing is
# typed for it: the form names an offer, and only an offer of this moment is asked.
#
# Checked first and saved afterwards, unlike the access for chat (save, then probe):
# storing this one starts sending the texts of the whole organisation there, and only a
# vector tells the length its index needs.
#
# The network is asked outside any transaction. Everything that decides where the key
# travels is therefore judged in front of it: https, a public host, and the key typed
# again when it is to go somewhere else than the stored one (a kept key at a new address
# would hand it to whoever owns that address; the page never shows it).
module Lalabase
  module Llm
    class SearchAccessCheck
      ERROR_SCOPE = 'services.actors.save_ai_search_access'
      PROVIDERS = [AiCredential::PROVIDER_OPENAI, AiCredential::PROVIDER_OPENAI_COMPATIBLE].freeze
      FIELDS = %i[embedding_provider embedding_offer embedding_access_token embedding_api_base embedding_model].freeze
      LOOKUP_TIMEOUT = 3
      TEXT_LIMIT = 500

      # What was asked and answered, ready to be stored. `stored` names the columns the
      # judgement was made against, so a write after another admin's is refused.
      Access = Data.define(:columns, :stored) do
        def judged_against?(organisation)
          stored == SearchAccessCheck.stored(organisation)
        end
      end

      # A refusal the form can show. `detail` holds the provider's own words, only from
      # an endpoint nobody typed (ConnectionCheck has the reason).
      class Refused < StandardError
        attr_reader :code

        def initialize(code:, **)
          @code = code
          super(I18n.t("#{ERROR_SCOPE}.#{code}", **))
        end
      end

      # The columns as they stand in the row, the key as ciphertext.
      def self.stored(organisation)
        AiSearchAccessAudit.snapshot(organisation, removing: true)
      end

      # @param params [Hash] FIELDS as typed, a blank key keeps the stored one
      # @return [Access]
      # @raise [Refused]
      def self.call(**kwargs)
        new(**kwargs).call
      end

      def initialize(organisation:, params:)
        @organisation = organisation
        @params = params.to_h.symbolize_keys
      end

      def call
        stored = self.class.stored(@organisation)
        return Access.new(columns: platform_columns, stored:) if typed(:embedding_offer)

        @provider = AiCredential.normalize_provider(typed(:embedding_provider))
        refuse!(:unknown_provider) unless PROVIDERS.include?(@provider)
        read_fields
        judge_address
        @key = typed(:embedding_access_token) || kept_key
        judge_key
        Access.new(columns: columns(ask), stored:)
      end

      private

      def typed(field)
        value = @params[field]
        return if value.nil?

        # In front of every question about the text: bytes that are none raise there.
        refuse!(:unreadable) unless value.is_a?(String) && value.valid_encoding? && value.length <= TEXT_LIMIT && !value.match?(/[[:cntrl:]]/)
        value.strip.presence
      end

      # Both choices of the form have to agree. Without its script the offers stand open
      # beside a provider they do not belong to.
      def platform_columns
        offer = ::Embeddings::PlatformOffers.call(organisation: @organisation).find { |open| open.key == typed(:embedding_offer) }
        refuse!(:offer_gone) unless offer && offer.choice == typed(:embedding_provider)
        ask_platform(offer)
        offer.columns.merge(embedding_access_token: nil, embedding_api_base: nil, embedding_organization_id: nil)
      end

      # The page never repeats what an access of the operator answered: the words can name
      # its account.
      def ask_platform(offer)
        model, dims = offer.triple.values_at(:embedding_model, :embedding_dims)
        length = Factory.platform_embedding_check(@organisation, credential: offer.credential, model:, dims:)
        refuse!(:offer_silent) unless length == dims
      rescue Refused
        raise
      rescue StandardError => e
        Rails.logger.error("[SearchAccessCheck] organisation #{@organisation.id}, credential #{offer.credential.id}: #{Provider.error_kind(e)}")
        refuse!(:offer_silent)
      end

      # OpenAI has one address and one model here, so nothing typed for the other
      # provider is taken along.
      def read_fields
        return if native?

        @api_base = typed(:embedding_api_base)
        @model = typed(:embedding_model)
        refuse!(:incomplete) if @api_base.nil? || @model.nil?
      end

      def native? = @provider == AiCredential::PROVIDER_OPENAI

      def judge_address
        return if native?

        uri = URI.parse(@api_base)
        refuse!(:api_base_not_https) unless OwnChatAccess.https_endpoint?(uri) && !uri.query && !uri.fragment
        refuse!(:api_base_not_public) unless PublicAddress.public?(uri.hostname, timeout: LOOKUP_TIMEOUT)
      rescue URI::InvalidURIError
        refuse!(:api_base_not_https)
      end

      # The stored key goes to the address it was stored for and nowhere else.
      def kept_key
        refuse!(:missing_key) if @organisation.embedding_access_token.blank?
        refuse!(:token_reentry_required) unless same_recipient?
        @organisation.embedding_access_token
      rescue ActiveRecord::Encryption::Errors::Decryption
        refuse!(:missing_key)
      end

      # An access of the platform is another account, also at the same provider.
      def same_recipient?
        !@organisation.ai_platform_search? &&
          AiCredential.normalize_provider(@organisation.embedding_provider) == @provider &&
          @organisation.embedding_api_base.presence == @api_base
      end

      # The index in use stays where neither the recipient nor the model moved.
      def same_index?
        same_recipient? && (native? || @organisation.embedding_model == @model)
      end

      def judge_key
        refuse!(:unusable_key) if native? && !(@key.length > 20 && @key.start_with?('sk-', 'org-'))
      end

      def ask
        dims = stored_length if same_index?
        length = Factory.own_embedding_check(@organisation, provider_name: @provider, api_key: @key, api_base: @api_base,
                                                            organization_id: organization_id, model: @model, dims:)
        refuse!(:unsupported_length, length: length.to_i) unless Organisation::SUPPORTED_DIMS.include?(length)
        length
      rescue Factory::MissingCredentialError => e
        refuse!(e.reason == :conflict ? :conflict : :not_reachable)
      rescue Refused
        raise
      rescue StandardError => e
        # The words of an endpoint somebody typed say which ports it reaches, so they
        # stay in neither the page nor the log.
        Rails.logger.error("[SearchAccessCheck] organisation #{@organisation.id}: #{Provider.error_kind(e)}")
        refuse_failure!(e)
      end

      def stored_length = @organisation.embedding_dims || Provider::DEFAULT_EMBEDDING_DIMS

      def refuse_failure!(error)
        return refuse!(:not_reachable) if !native? || error.is_a?(Provider::AuthTransportError)

        case ConnectionCheck::REASONS.find { |klass, _| error.is_a?(klass) }&.last
        when :key_rejected then refuse!(:key_rejected)
        when :rate_limited then refuse!(:rate_limited)
        when :refused then refuse!(:refused, detail: error.message.to_s.squish.truncate(ConnectionCheck::DETAIL_LIMIT))
        else refuse!(:not_reachable)
        end
      end

      def organization_id
        @organisation.embedding_organization_id if same_recipient?
      end

      # An unset length and an unset model stay unset: written out they would read as a
      # change of the index that exists.
      def columns(length)
        kept = same_index? && length == stored_length
        columns = { embedding_credential_id: nil,
                    embedding_provider: @provider, embedding_api_base: @api_base, embedding_organization_id: organization_id,
                    embedding_model: kept ? @organisation.embedding_model : @model,
                    embedding_dims: kept ? @organisation.embedding_dims : length }
        # A kept key is not written again: its new ciphertext would read as a rotation.
        typed(:embedding_access_token) ? columns.merge(embedding_access_token: @key) : columns
      end

      def refuse!(code, **)
        raise Refused.new(code:, **)
      end
    end
  end
end
