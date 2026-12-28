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
    # of a credential reaches a page.
    Offer = Data.define(:credential, :recipient) do
      def key = Digest::SHA256.hexdigest([credential.id, recipient, seat, processing, counted?].to_json)

      def counted? = credential.included_in_quota?

      # Whether the provider sits in the EU and computes there alone: true, false, or nil
      # where the operator recorded nothing. Answered by the rule of the comparison of the
      # accesses, for a package of this one credential.
      def seat = alone.company_axis

      def processing = alone.processing_axis

      private

      def alone = ::AiPackage.new(embedding_credential: credential)
    end

    # What is in force for the organisation, whether or not its AI is switched on.
    #   kind       :service, :device or :none
    #   recipient  the label of the service that hears (kind :service)
    #   address    the key of that service (ChatRecipient#key)
    #   reason     why no service hears, a reason of FeatureRegistry::REASONS
    #   provider   the routing key that reason is about
    State = Data.define(:kind, :recipient, :address, :reason, :provider)

    def self.for(organisation)
      new(organisation:)
    end

    def initialize(organisation:)
      @organisation = organisation
    end

    # The choice in the words of a form.
    # @return [String, nil] one of #keys; nil where the chosen access is offered no more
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
    # @return [Hash, nil] the two columns; nil for a key that names nothing (any more)
    def columns_for(key)
      return { dictation_way: nil, speech_credential_id: nil } if key == STANDARD
      return { dictation_way: key, speech_credential_id: nil } if WAYS.include?(key)

      offer = offers.find { |candidate| candidate.key == key } if key.is_a?(String)
      { dictation_way: nil, speech_credential_id: offer.credential.id } if offer
    end

    # The speech accesses of the platform. A package brings its own rule for which of
    # them keeps what it says about the data (AiPackage#admits?), so there is no
    # picking beside one.
    # @return [Array<Offer>]
    def offers
      @offers ||= packaged? ? [] : usable_credentials.filter_map { |credential| offer(credential) }
    end

    # The offer that is chosen.
    # @return [Offer, nil]
    def chosen
      offers.find { |offer| offer.credential.id == @organisation.speech_credential_id } if picked?
    end

    # The name of an access that was picked and is offered no more, so the page can
    # still say what stands there.
    # @return [String, nil]
    def withdrawn
      return unless picked? && chosen.nil?

      credential = ::AiCredential.find_by(id: @organisation.speech_credential_id)
      credential && (Factory.speech_offer_label(credential) || credential.display_name)
    end

    # @return [State]
    def state
      @state ||= read_state
    end

    # What `standard` means today: the state the organisation would be in without a
    # choice of its own.
    # @return [State]
    def standard_state
      @standard_state ||= if @organisation.dictation_way.blank? && @organisation.speech_credential_id.nil?
                            state
                          else
                            bare = @organisation.dup
                            bare.assign_attributes(dictation_way: nil, speech_credential_id: nil)
                            self.class.new(organisation: bare).state
                          end
    end

    # Everything a form of this choice was drawn from. Signed into the form, so a save
    # in front of another access, other offers or another meaning of `standard` is refused.
    def terms
      standard = standard_state
      [@organisation.id, key, keys, standard.kind, standard.address, standard.reason]
    end

    private

    def read_state
      access = Factory.speech_access(@organisation)
      unless access.refusal
        recipient = Factory.speech_recipient(@organisation)
        return State.new(kind: :service, recipient: recipient.label, address: recipient.key, reason: nil, provider: nil)
      end

      kind = Factory.speech_left_to_device?(@organisation) ? :device : :none
      State.new(kind: kind, recipient: nil, address: nil, reason: access.refusal, provider: access.provider_name)
    end

    # A pick only counts where there is something to pick from.
    def picked?
      @organisation.speech_credential_id.present? && !packaged?
    end

    def packaged?
      @organisation.ai_package&.curated? || false
    end

    def usable_credentials
      ::AiCredential.for_speech.select { |credential| credential.usable_for?(:speech) }
    end

    def offer(credential)
      recipient = Factory.speech_offer_label(credential)
      Offer.new(credential:, recipient:) if recipient
    end
  end
end
