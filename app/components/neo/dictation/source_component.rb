# frozen_string_literal: true

module Neo
  module Dictation
    # Whose speech recognition listens: the part of the microphone button that belongs
    # to the ORGANISATION. Invisible; neo_dictation_controller.js reads it.
    #
    # * which organisation it is;
    # * whether it has live speech recognition (the registry row DictationChannel asks
    #   as well) and, if not, the notice the button opens instead: what the button is,
    #   why it does not work here, and the way to the AI area for who may open it;
    # * if it has: the service by name, in the sentences the person reads before and
    #   while they speak, and the key of that service. The page sends the key back when
    #   a dictation starts, so nobody is heard by a service the page had not named;
    # * where no service listens and the browser may recognise the speech itself
    #   (Lalabase::Llm::Factory#speech_left_to_device?): that way, the one language it hears
    #   (the language of the page) and the sentences that say that nothing is sent.
    #
    # Rendered inside the form the button stands in; where the form has a choice of the
    # organisation, in the part that follows it (see Neo::Translate::SourceComponent).
    class SourceComponent < ViewComponent::Base
      FEATURE = :dictation
      # The language a browser is asked to recognise, by the language of the page. It
      # hears one language and does not guess it.
      LANGUAGES = { de: 'de-DE', en: 'en-US' }.freeze

      def initialize(organisation:, user:)
        super()
        @organisation = organisation
        @user = user
      end

      attr_reader :organisation

      def availability
        @availability ||= organisation.ai_available_for?(FEATURE)
      end

      delegate :available?, to: :availability

      # :service (a service of the organisation hears), :device (the browser
      # recognises on the device) or :none (a click says why not).
      def way
        @way ||= if recipient
                   :service
                 elsif ::Lalabase::Llm::Factory.speech_left_to_device?(availability.reason)
                   :device
                 else
                   :none
                 end
      end

      def source_data
        data = { neo_dictation_target: 'source', organisation: organisation.id, available: (way != :none).to_s, way: way }
        case way
        when :service
          data.merge(recipient: recipient.key,
                     consent_text: t('components.dictation.consent.text', provider: recipient.label),
                     recording_text: t('components.dictation.recording', provider: recipient.label))
        when :device then data.merge(device_data)
        else data
        end
      end

      # The key the page remembers its yes under names the language too: somebody who
      # said yes to one hears of the other.
      def device_data
        { recipient: "device:#{language}", language: language, max_seconds: ::Dictations::Session::MAX_SECONDS,
          consent_text: t('components.dictation.device.consent', language: ::Translations::Languages.label(I18n.locale)),
          recording_text: t('components.dictation.device.recording') }
      end

      def language
        LANGUAGES.fetch(I18n.locale.to_sym) { LANGUAGES.fetch(I18n.default_locale.to_sym) }
      end

      def recipient
        return unless available?

        @recipient ||= ::Lalabase::Llm::Factory.speech_recipient(organisation)
      end

      # The policy reads the organisation from the tenant, and above the organisations
      # there is none.
      def ai_area_reachable?
        ActsAsTenant.with_tenant(organisation) { AiOverviewPolicy.new(@user, organisation).show? }
      end
    end
  end
end
