# frozen_string_literal: true

# One save for all editable tasks of the current package. This write cannot
# change the package, its embedding access or any in-flight search migration.
module Actors
  class UpdateAiTaskTiers < BaseActor
    def self.selection_token(organisation)
      facts = [organisation.id, organisation.ai_enabled?, organisation.ai_package_id,
               AiTaskTiers.signature(organisation, organisation.ai_package)]
      key = Rails.application.key_generator.generate_key('ai-task-tiers', 32)
      OpenSSL::HMAC.hexdigest('SHA256', key, facts.to_json)
    end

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
      package = current_package!
      verify_selection!
      choices = submitted_tiers(package)
      previous = AiTaskTiers.for(@organisation, default: nil)
      changes = choices.reject { |feature, key| previous[feature] == key }
      return if changes.empty?

      # ConnectionCheck probes chat, so the verdict remains useful when
      # only other tasks have changed.
      @organisation.assign_attributes(ai_connection_status: nil, ai_connection_checked_at: nil) if changes.key?('chat')
      @organisation.update!(ai_task_tiers: choices, ai_package_selected_at: Time.current, ai_package_selected_by: @current_user)
      ActsAsTenant.with_tenant(@organisation) do
        changes.each { |feature, key| log_change(package, feature, previous[feature], key) }
      end
    end

    private

    def current_package!
      id = @organisation.ai_package_id
      reject!(:stale_selection) unless id && id == @params[:ai_package_id]

      package = AiPackage.lock('FOR SHARE').find_by(id:)
      reject!(:package_not_found) unless package
      reject!(:package_not_published) unless package.published?

      # Keep the displayed models stable until the write commits. All package
      # writers acquire the organisation lock first.
      tiers = package.tiers.reorder(:id).lock('FOR SHARE').to_a
      credentials = AiCredential.where(id: tiers.map(&:chat_credential_id)).order(:id).lock('FOR SHARE').index_by(&:id)
      tiers.each { |tier| tier.association(:chat_credential).target = credentials[tier.chat_credential_id] }
      package.association(:tiers).target = tiers
      @organisation.association(:ai_package).target = package
      package
    end

    def verify_selection!
      token = @params[:selection_token]
      expected = self.class.selection_token(@organisation)
      reject!(:stale_selection) unless token.is_a?(String) && ActiveSupport::SecurityUtils.secure_compare(expected, token)
    end

    def submitted_tiers(package)
      values = @params[:ai_task_tiers]
      reject!(:stale_selection) unless values.respond_to?(:keys) && values.keys.map(&:to_s).sort == AiTaskTiers.keys.sort

      choices = values.each_pair.to_h.stringify_keys
      choices.values.uniq.each do |key|
        reject!(:stale_selection) unless key.is_a?(String)
        failure = AiTaskTiers.failure(package, key)
        reject!(failure, key:) if failure
      end
      choices
    end

    def log_change(package, feature, from, to)
      Activity.create!(
        organisation: @organisation, actor: @current_user, trackable: @organisation, secondary: package,
        action: AiProtocolActions::TIER_SELECTED, skip_notifications: true,
        parameters: { 'feature' => feature, 'from_tier_key' => from, 'to_tier_key' => to,
                      'from_package_id' => package.id, 'to_package_id' => package.id, 'embedding_lane_moved' => false }
      )
    end

    def reject!(code, **interpolations)
      raise ActorError.new(I18n.t("#{SelectAiPackage::ERROR_SCOPE}.#{code}", **interpolations), code:)
    end
  end
end
