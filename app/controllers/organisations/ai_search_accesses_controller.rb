# frozen_string_literal: true

module Organisations
  # "Inhalte finden" of an organisation: what turns its texts into something the AI can
  # look things up in. With an own key that is a second access, reached with a key of its
  # own or over the platform, and set up here. A package brings it, and then this only says
  # what it does.
  class AiSearchAccessesController < AiSettingsController
    include AiAccessLane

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

    def search_params
      params.permit(*::Lalabase::Llm::SearchAccessCheck::FIELDS).to_h.symbolize_keys
    end

    # A package brings its own access for this.
    def editable?
      super && @current_package.nil?
    end

    # What was typed comes back into the form, but never the key.
    def load_lane
      load_search_access
      return unless editable?

      @search_offers = Embeddings::PlatformOffers.call(organisation: @organisation)
      @search_form = search_params.except(:embedding_access_token) if @problem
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
