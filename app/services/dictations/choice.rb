# frozen_string_literal: true

# What an organisation chose for its microphone button, what it can choose, and
# what follows from it. The page of the AI access draws its choices from here, and
# Actors::SaveAiDictationAccess stores one of them.
#
#   standard  nothing chosen: the access of the organisation decides who hears
#             (Lalabase::Llm::Factory#speech_access), and where no service
#             listens, the browser recognises on the device
#   <offer>   a speech access of the platform, picked in front of its terms; only
#             without a package, which decides for itself what keeps its promise
#   device    always the browser, on the device: nothing is sent
#   off       the button says that dictation is switched off
#
# Entry point: for
module Dictations
  class Choice
    Factory = ::Lalabase::Llm::Factory

    STANDARD = 'standard'
    PLATFORM = 'platform'
    DEVICE = 'device'
    OFF = 'off'
    # What organisations.dictation_way holds; standard and a platform access leave it empty.
    WAYS = [DEVICE, OFF].freeze
    # The four kinds of a choice, as the protocol names them.
    KINDS = [STANDARD, PLATFORM, DEVICE, OFF].freeze

    # A speech access of the platform. `key` names it in a form: a digest of everything
    # the form says about it (who hears, where that is, whether it counts towards the
    # quota), so a choice made in front of other terms names nothing any more, and no id
    # of a credential reaches a page. A pick keeps the key it was made with
    # (organisations.speech_terms) and holds while the access still has it.
    Offer = Data.define(:credential, :recipient) do
      # @return [Offer, nil] nil for a credential that cannot be offered
      def self.of(credential)
        recipient = Factory.speech_offer_label(credential) if credential.usable_for?(:speech)
        new(credential:, recipient:) if recipient
      end

      # Built from what is stored, never from `recipient`: that can be a phrase in the
      # language of whoever reads it, and the key outlives the page.
      def key = Digest::SHA256.hexdigest([credential.id, credential.provider, credential.display_name.presence, host, seat, processing, counted?].to_json)

      def counted? = credential.included_in_quota?

      # Whether the provider sits in the EU and computes there alone: true, false, or nil
      # where the operator recorded nothing. Answered by the rule of the comparison of the
      # accesses, for a package of this one credential.
      def seat = alone.company_axis

      def processing = alone.processing_axis

      private

      def host = URI.parse(credential.speech_service::ADDRESS).host

      def alone = ::AiPackage.new(embedding_credential: credential)
    end

    # What is in force for the organisation, whether or not its AI is switched on.
    #   kind       :service, :device, :off or :none
    #   recipient  the label of the service that hears (kind :service)
    #   address    the key of that service (ChatRecipient#key)
    #   model      the model of that service
    #   reason     why no service hears, a reason of FeatureRegistry::REASONS
    State = Data.define(:kind, :recipient, :address, :model, :reason) do
      def initialize(kind:, recipient: nil, address: nil, model: nil, reason: nil) = super
    end

    def self.for(organisation)
      new(organisation:)
    end

    def initialize(organisation:)
      @organisation = organisation
    end

    # The choice in the words of a form.
    # @return [String, nil] one of #keys; nil where the chosen access is offered no more,
    #   or no more under the terms it was chosen under
    def key
      return @organisation.dictation_way if @organisation.dictation_way.present?
      return STANDARD unless picked?

      chosen&.key
    end

    # @return [String] one of KINDS
    def kind
      return @organisation.dictation_way if @organisation.dictation_way.present?

      picked? ? PLATFORM : STANDARD
    end

    # Everything that can be chosen now, in the order of the page.
    def keys
      [STANDARD, *offers.map(&:key), DEVICE, OFF]
    end

    # What a key of a form stores.
    # @return [Hash, nil] the three columns; nil for a key that names nothing (any more)
    def columns_for(key)
      nothing = { dictation_way: nil, speech_credential_id: nil, speech_terms: nil }
      return nothing if key == STANDARD
      return nothing.merge(dictation_way: key) if WAYS.include?(key)

      offer = offers.find { |candidate| candidate.key == key } if key.is_a?(String)
      nothing.merge(speech_credential_id: offer.credential.id, speech_terms: offer.key) if offer
    end

    # The speech accesses of the platform. A package brings its own rule for which of
    # them keeps what it says about the data (AiPackage#admits?), so there is no
    # picking beside one.
    # @return [Array<Offer>]
    def offers
      @offers ||= packaged? ? [] : ::AiCredential.for_speech.filter_map { |credential| Offer.of(credential) }
    end

    # The speech access a package hands on as its standard. There is nothing to pick, but
    # the page names who hears and says whether it counts towards the quota.
    # @return [Offer, nil] nil without a package, and while no access keeps what it says
    def package_offer
      credential = standard_access.credential if packaged?
      Offer.of(credential) if credential
    end

    # The offer that is chosen.
    # @return [Offer, nil]
    def chosen
      offers.find { |offer| offer.key == @organisation.speech_terms } if picked?
    end

    # The name of an access that was picked and is offered no more, or under other terms,
    # so the page can still say what stands there.
    # @return [String, nil]
    def withdrawn
      return unless picked? && chosen.nil?

      credential = ::AiCredential.find_by(id: @organisation.speech_credential_id)
      credential && (Factory.speech_offer_label(credential) || credential.display_name)
    end

    # @return [State]
    def state
      @state ||= state_of(Factory.speech_access(@organisation))
    end

    # What `standard` means today: the state the organisation would be in without a
    # choice of its own.
    # @return [State]
    def standard_state
      @standard_state ||= state_of(standard_access)
    end

    # Does a package decide who hears?
    def packaged?
      @organisation.ai_package&.curated? || false
    end

    # Everything a form of this choice was drawn from. Signed into the form, so a save
    # in front of another access, other offers or another meaning of `standard` is refused.
    def terms
      standard = standard_state
      [@organisation.id, key, keys, standard.kind, standard.address, standard.reason, package_offer&.key]
    end

    private

    def standard_access
      @standard_access ||= Factory.standard_speech_access(@organisation)
    end

    def state_of(access)
      reason = access.refusal
      return State.new(kind: :off, reason:) if reason == :dictation_off
      return State.new(kind: Factory.speech_left_to_device?(reason) ? :device : :none, reason:) if reason

      recipient = Factory.speech_recipient_of(access)
      State.new(kind: :service, recipient: recipient.label, address: recipient.key, model: access.model)
    end

    # A pick only counts where there is something to pick from.
    def picked?
      @organisation.speech_credential_id.present? && !packaged?
    end
  end
end
