# frozen_string_literal: true

# One save for the models of the organisation's OWN access: the standard model and,
# per AI area, a model of its own. The twin of Actors::UpdateAiTaskTiers, which does it
# for the tiers of a package.
#
# It changes no recipient: provider, address and key stay as they are, so no key has to
# be typed again. A model is not checked against the list of the provider. The key is
# the organisation's own, and a model its provider refuses is what the check after the
# save reports (Lalabase::Llm::ConnectionCheck asks every model in use once).
module Actors
  class UpdateAiTaskModels < BaseActor
    ERROR_SCOPE = 'services.actors.update_ai_task_models'

    # Binds the form to the access it was drawn for. Another admin may have moved the
    # organisation to another provider since, whose key knows none of these models.
    def self.selection_token(organisation)
      facts = [organisation.id, organisation.ai_package_id, organisation.ai_provider, organisation.ai_api_base,
               organisation.read_attribute_before_type_cast(:ai_access_token),
               organisation.preferred_chat_model, organisation.ai_task_models]
      key = Rails.application.key_generator.generate_key('ai-task-models', 32)
      OpenSSL::HMAC.hexdigest('SHA256', key, facts.to_json)
    end

    # @param params [Hash] :standard_model, :ai_task_models (every area of
    #   AiTaskModels.keys, blank = standard model), :selection_token
    def initialize(organisation:, params:, current_user:)
      super()
      @organisation = organisation
      @params = params.is_a?(Hash) ? params.symbolize_keys : params || {}
      @current_user = current_user
    end

    def record
      @organisation
    end

    def perform
      @organisation.lock!
      verify_selection!
      before = AiConfigurationAudit.snapshot(@organisation)
      @organisation.assign_attributes(preferred_chat_model: submitted_standard, ai_task_models: submitted_models)
      return unless @organisation.changed?

      # The last verdict was about other models.
      @organisation.assign_attributes(ai_connection_status: nil, ai_connection_checked_at: nil)
      @organisation.save!
      AiConfigurationAudit.call(organisation: @organisation, current_user: @current_user,
                                before:, after: AiConfigurationAudit.snapshot(@organisation))
    end

    private

    # A package decides which models run while it is selected.
    def verify_selection!
      reject!(:stale_selection) if @organisation.ai_package&.curated? || !@organisation.ai_custom_access_configured?

      token = @params[:selection_token]
      expected = self.class.selection_token(@organisation)
      reject!(:stale_selection) unless token.is_a?(String) && ActiveSupport::SecurityUtils.secure_compare(expected, token)
    end

    # Every area without a choice of its own depends on it, so it cannot be emptied.
    def submitted_standard
      name = AiTaskModels.clean(@params[:standard_model])
      reject!(:invalid_model) if name.nil?
      reject!(:missing_model) if name.empty?
      name
    end

    def submitted_models
      values = @params[:ai_task_models]
      reject!(:stale_selection) unless values.respond_to?(:keys) && values.keys.map(&:to_s).sort == AiTaskModels.keys.sort

      values.each_pair.to_h.stringify_keys.filter_map do |feature, value|
        name = AiTaskModels.clean(value)
        reject!(:invalid_model) if name.nil?
        [feature, name] unless name.empty?
      end.sort.to_h
    end

    def reject!(code)
      raise ActorError.new(I18n.t("#{ERROR_SCOPE}.#{code}"), code:)
    end
  end
end
