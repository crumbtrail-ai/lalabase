# frozen_string_literal: true

module Organisations
  # "Inhalte finden" of an organisation with its own key: the second provider that turns
  # its texts into something the AI can look things up in, reached with a key of its own
  # or over the platform.
  #
  # It has no page. The form stands on "Zugang" and a refusal draws that page again, so
  # this inherits its loaders, its views and above all its lookup of the organisation,
  # which goes through the membership and sets the tenant the policy asks about.
  class AiSearchAccessesController < AiSettingsController
    before_action :authorize_search_access

    # Asked first, stored afterwards (Lalabase::Llm::SearchAccessCheck has the reason).
    # Nobody else starts this: storing it sends the texts of the organisation there.
    def update
      access = ::Lalabase::Llm::SearchAccessCheck.call(organisation: @organisation, params: search_params)
      result = Actors::SaveAiSearchAccess.call(organisation: @organisation, access:, current_user:)
      return refuse(result.errors.join(' ')) unless result.success?

      redirect_to after_save_path, notice: t("flash.ai_search_access.#{saved_message}"), status: :see_other
    rescue ::Lalabase::Llm::SearchAccessCheck::Refused => e
      refuse(e.message)
    end

    # What filling the index over the platform takes from the quota. A frame of the form,
    # loaded once somebody looks at it.
    def estimate
      @estimate = Embeddings::SwitchEstimate.call(organisation: @organisation)
      @quota = @organisation.ai_quota_ledger
      render layout: false
    end

    def destroy
      result = Actors::RemoveAiSearchAccess.call(organisation: @organisation, current_user:)
      message = result.success? ? { notice: t('flash.ai_search_access.removed') } : { alert: result.errors.join(' ') }
      redirect_to organisation_ai_settings_path(@organisation), **message, status: :see_other
    end

    private

    def authorize_search_access
      authorize @organisation, :update?, policy_class: AiSettingsPolicy
    end

    def search_params
      params.permit(*::Lalabase::Llm::SearchAccessCheck::FIELDS).to_h.symbolize_keys
    end

    # The page as it stood, with the form open and what was typed in it, but never the
    # key. The row is read again: the actor may have assigned what it then refused.
    def refuse(message)
      @search_form = search_params.except(:embedding_access_token)
      @search_problem = message
      @organisation = current_user.organisations.find(@organisation.id)
      @current_organisation = @organisation
      show
      flash.now[:alert] = message if @current_package || !@access_set_up
      render 'organisations/ai_settings/show', status: :unprocessable_content
    end

    # Where the operator has taken charge of the index, the new model is checked and
    # approved on the page made for that.
    def after_save_path
      return organisation_ai_settings_path(@organisation) unless tracked?

      confirm_package_organisation_ai_settings_path(@organisation, ai_package_id: '')
    end

    def saved_message
      return :saved_for_review if tracked?

      @organisation.ai_enabled? ? :saved : :saved_while_off
    end

    def tracked?
      @tracked ||= Embeddings::Installation.tracked?(@organisation.id)
    end
  end
end
