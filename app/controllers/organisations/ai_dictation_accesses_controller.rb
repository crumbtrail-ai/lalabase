# frozen_string_literal: true

module Organisations
  # "Diktieren" of an organisation: who hears the microphone button, or that nobody does
  # (Dictations::Choice).
  #
  # While no access is set up the form stands on "Zugang" itself, below the comparison.
  class AiDictationAccessesController < AiSettingsController
    include AiAccessLane

    def update
      result = Actors::SaveAiDictationAccess.call(organisation: @organisation, params: dictation_params, current_user:)
      return refuse(result.errors.join(' ')) unless result.success?

      redirect_to access_page, notice: t('flash.ai_dictation_access.saved'), status: :see_other
    end

    private

    def dictation_params
      params.permit(:choice, :selection_token).to_h.symbolize_keys
    end

    def access_page
      organisation_ai_settings_path(@organisation, anchor: 'ai_dictation')
    end

    def load_lane
      @choice = Dictations::Choice.for(@organisation)
    end
  end
end
