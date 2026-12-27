# frozen_string_literal: true

module AiAccessHelper
  def ai_empty_filter_hint(items, seat, processing)
    provider_helps = seat && items.any? { |package| !processing || package.eu_processing_only? }
    processing_helps = processing && items.any? { |package| !seat || package.eu_company? }
    return :hint_both if provider_helps && processing_helps
    return :hint_provider if provider_helps
    return :hint_processing if processing_helps

    :hint_relax_both
  end

  def ai_filter_key(seat, processing)
    return :both if seat && processing
    return :seat if seat
    return :processing if processing

    :neither
  end

  # Use the same three-state classification as the filters. An unclassified
  # supplier is not proof of a processing location outside the EU.
  def ai_axis_label(value)
    key = { true => :eu, false => :other, nil => :unknown }.fetch(value)
    t("ai_access.#{key}")
  end

  def ai_access_region(package)
    region = package.processing_region
    region.blank? ? ai_axis_label(package.processing_axis) : ai_region_name(region)
  end

  # What keeps the current access from being shown as working: a task it
  # cannot serve, or the verdict of the last connection check.
  def ai_access_problem(organisation, problems)
    return ai_chat_problem_hint(problems) if problems.any?

    t('views.organisations.ai_settings.packages.custom.access_failed') if organisation.ai_connection_failed?
  end

  def ai_access_tasks?(active)
    return params[:pane] == 'tasks' if params[:pane].in?(%w[tasks details])

    active
  end

  def ai_access_fixed_groups
    configurable = Lalabase::Llm::FeatureRegistry.configurable_keys
    fixed = Lalabase::Llm::FeatureRegistry.all.reject { |feature| configurable.include?(feature.key) }
    fixed.group_by do |feature|
      if feature.utility?
        :helpers
      elsif feature.lanes.include?(:embedding)
        :search
      else
        :speech
      end
    end
  end

  def ai_access_fixed_label(organisation, group, package, active)
    case group
    when :helpers
      return t('ai_access.own_model') unless package
      return t('views.organisations.ai_settings.packages.card.tier_unavailable') unless package.utility_tier&.usable_for_chat?

      package.utility_tier.label
    when :search
      t('ai_access.search_model')
    when :speech
      return t('ai_access.speech_model') unless active

      Lalabase::Llm::Factory.speech_recipient(organisation)&.label || t('ai_access.unavailable')
    end
  end
end
