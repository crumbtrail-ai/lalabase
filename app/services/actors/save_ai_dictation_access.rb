# frozen_string_literal: true

# Stores what an organisation chose for its microphone button: the standard, a speech
# access of the platform, the browser on the device, or off (Dictations::Choice).
#
# It changes no key and asks no provider. A choice of the platform names who hears a
# person's voice from then on, so the form is bound to what it showed: the offers with
# their terms and what the standard means today. Under the lock of the organisation the
# same is signed again; another token means that something of it has changed since.
module Actors
  class SaveAiDictationAccess < BaseActor
    include SignedSelection

    ERROR_SCOPE = 'services.actors.save_ai_dictation_access'

    # @param choice [Dictations::Choice] the one a page has drawn from already
    def self.selection_token(organisation, choice: ::Dictations::Choice.for(organisation))
      SignedSelection.sign('ai-dictation-access', choice.terms)
    end

    # @param params [Hash] :choice (a key of Dictations::Choice#keys), :selection_token
    def initialize(organisation:, params:, current_user:)
      super()
      @organisation = organisation
      @params = params.is_a?(Hash) ? params.symbolize_keys : {}
      @current_user = current_user
    end

    def record
      @organisation
    end

    def perform
      @organisation.lock!
      choice = ::Dictations::Choice.for(@organisation)
      reject!(:stale_selection) unless signed_like?(self.class.selection_token(@organisation, choice:), @params[:selection_token])

      columns = choice.columns_for(@params[:choice])
      reject!(:unknown_choice) unless columns
      # Saved as it was drawn. Asked of the key, not of the columns: while a package governs,
      # the page ticks the standard and the pick rests in its columns.
      return if @params[:choice] == choice.key

      before = AiDictationAccessAudit.snapshot(@organisation, choice:)
      @organisation.update!(columns)
      AiDictationAccessAudit.call(organisation: @organisation, current_user: @current_user,
                                  before:, after: AiDictationAccessAudit.snapshot(@organisation))
    end

    private

    def reject!(code)
      raise ActorError.new(I18n.t("#{ERROR_SCOPE}.#{code}"), code:)
    end
  end
end
