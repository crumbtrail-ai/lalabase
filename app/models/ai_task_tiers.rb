# frozen_string_literal: true

# Preferences are saved as tier keys, never as models or credentials. A move
# to another package can therefore keep the choices and use its own models.
module AiTaskTiers
  def self.keys
    Lalabase::Llm::FeatureRegistry.configurable_keys.map(&:to_s)
  end

  # Only an absent task inherits the old organisation-wide choice. A malformed
  # stored value must fail the same check as an invalid package tier.
  def self.key_for(organisation, feature, default: nil)
    choices = organisation.ai_task_tiers
    return unless choices.is_a?(Hash)

    choices.fetch(feature.to_s) do
      # A leftover baseline on own access is not a package preference.
      inherited = organisation.ai_package_tier_key if organisation.ai_package&.curated?
      inherited.presence || default
    end
  end

  def self.for(organisation, default: AiPackageTier::DEFAULT_KEY)
    keys.index_with { |feature| key_for(organisation, feature, default:) }
  end

  # A signed preview covers every model the form offers. Operators can change
  # a credential or a tier without updating the package row itself.
  def self.signature(organisation, package)
    ActiveRecord::Associations::Preloader.new(records: [package], associations: { tiers: :chat_credential }).call if package
    tiers = package&.tiers&.sort_by(&:key)&.map do |tier|
      [tier.key, tier.cache_key_with_version, tier.effective_chat_model, tier.chat_credential&.cache_key_with_version]
    end
    [organisation.ai_package_selected_at&.iso8601(6), organisation.ai_package_tier_key,
     self.for(organisation, default: nil), package&.cache_key_with_version, tiers]
  end

  # New packages must support the initial tier as well as any saved choices.
  def self.selectable?(organisation, package)
    requested = [AiPackageTier::DEFAULT_KEY, *self.for(organisation).values].uniq
    requested.all? { |key| failure(package, key).nil? }
  end

  def self.failure(package, key)
    return :unknown_tier unless AiPackageTier::KEYS.include?(key)

    tier = package.tier_for(key)
    return :tier_not_offered unless tier

    failure = tier.chat_failure
    return :tier_model_missing if failure == :missing_model

    :tier_credential_unusable if failure
  end

  # Capture the labels, models and public recipients in the same snapshot
  # as the choice. Group by tier, even if both tiers use the same provider.
  def self.selection_summary(organisation, package)
    groups = self.for(organisation).group_by { |_, key| key }
    groups.map do |key, assignments|
      tier = package.tier_for(key)
      return [] unless tier&.usable_for_chat?

      { tasks: assignments.map(&:first), tier: tier.label, model: tier.effective_chat_model,
        recipient: Lalabase::Llm::Factory.tier_recipient_label(tier) }
    end
  end
end
