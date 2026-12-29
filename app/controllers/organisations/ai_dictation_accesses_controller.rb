# frozen_string_literal: true

module Organisations
  # "Diktieren" of an organisation: who hears the microphone button, or that nobody does
  # (Dictations::Choice).
  #
  # It has no page. The form stands on "Zugang", so this inherits the lookup of the
  # organisation from there, which goes through the membership and sets the tenant the
  # policy asks about.
  class AiDictationAccessesController < AiSettingsController
    before_action :authorize_dictation_access

    def update
      result = Actors::SaveAiDictationAccess.call(organisation: @organisation, params: dictation_params, current_user:)
      message = result.success? ? { notice: t('flash.ai_dictation_access.saved') } : { alert: result.errors.join(' ') }
      redirect_to organisation_ai_settings_path(@organisation, anchor: 'ai_dictation'), **message, status: :see_other
    end

    private

    def authorize_dictation_access
      authorize @organisation, :update?, policy_class: AiSettingsPolicy
    end

    def dictation_params
      params.permit(:choice, :selection_token).to_h.symbolize_keys
    end
  end
end
