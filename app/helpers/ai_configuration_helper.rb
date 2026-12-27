# frozen_string_literal: true

# Display of the organisation's AI settings.
module AiConfigurationHelper
  # Distinct processing regions must stay visible even for the same recipient.
  def ai_activation_recipients(organisation, recipients, regions: nil)
    regions ||= Lalabase::Llm::Factory.activation_regions(organisation)
    features = Lalabase::Llm::Factory.activation_chat_features(organisation)
    recipients.group_by { |task, label| [label, regions[task]] }.transform_values do |pairs|
      pairs.map do |task, _|
        if features.many? && features.include?(task)
          t("ai_access.tasks.#{task}")
        else
          t("views.organisations.ai_overview.activation.tasks.#{task}")
        end
      end.join(', ')
    end
  end

  def ai_processing_location(region)
    return t('views.organisations.ai_settings.search.location_unknown') if region.blank?

    t('views.organisations.ai_settings.search.location', region: ai_region_name(region))
  end

  # The two short codes read as abbreviations, a provider's region name stays as it is.
  def ai_region_name(region)
    %w[eu us].include?(region) ? region.upcase : region
  end

  # `space: :configured` with a `package:` judges the destination a selection would write to.
  def ai_search_problem(organisation, space: :active, package: :current)
    reason = Lalabase::Llm::Factory.embedding_failure(organisation, space:, package:)
    return unless reason

    state = reason == :not_configured ? :not_configured : :unavailable
    t("views.organisations.ai_settings.search.#{state}")
  end

  # A prompt prevents the browser from submitting the first listed model
  # implicitly. A saved choice stays selected even if the list is unavailable.
  def ai_model_options(catalogue)
    outside = catalogue.chosen_outside_list
    options = []
    options << [t('views.organisations.ai_overview.configuration.model_prompt'), ''] if catalogue.chosen.blank?
    options << [t('views.organisations.ai_overview.configuration.model_not_listed_option', model: outside), outside] if outside
    options + catalogue.models.map { |model| [ai_model_name(model), model.id] }
  end

  # A model as a person reads it, with the name a request sends where the two differ.
  def ai_model_name(model)
    model.label == model.id ? model.id : "#{model.label} (#{model.id})"
  end

  def ai_current_model_line(catalogue)
    return t('shared.ai.unavailable.missing_model') if catalogue.chosen.blank?

    listed = catalogue.models.find { |model| model.id == catalogue.chosen }
    t('views.organisations.ai_overview.configuration.current_model', model: listed ? ai_model_name(listed) : catalogue.chosen)
  end

  # The reasons speak about the chat. While the assistant still answers, name
  # the tasks that fail instead of blaming the chat.
  def ai_chat_problem_hint(problems)
    names = problems.keys.map { |task| t("ai_access.tasks.#{task}") }
    return t('ai_access.tasks_unavailable', tasks: names.join(', ')) unless problems.key?(:chat)

    reason = problems[:chat]
    # A legacy provider identifier is free text. Never reflect it in the page.
    reason = :missing_provider if reason == :unsupported_provider
    reason = :no_chat_access if reason == :no_credential
    t("shared.ai.unavailable.#{reason}")
  end

  def ai_package_selection_hint(organisation, package)
    ai_chat_selection_hint(tiers: AiTaskTiers.selection_summary(organisation, package))
  end

  # A rejected selection returns to the pane that contained the form.
  # The mode is only for navigation and never part of the choice itself.
  def ai_package_selection_fields(organisation, package:, mode:)
    Actors::SelectAiPackage.selection_params(organisation, package:).merge(package_mode: mode).compact
  end

  def ai_deselection_hint(organisation)
    ai_chat_selection_hint(recipient: Lalabase::Llm::Factory.own_chat_recipient_label(organisation))
  end

  def ai_chat_selection_hint(recipient: nil, tiers: nil)
    return ai_task_selection_hint(tiers) if tiers
    return t('views.organisations.ai_settings.packages.custom.after_without_chat') if recipient.blank?

    t('views.organisations.ai_settings.packages.custom.after_with_chat', recipient: recipient)
  end

  def ai_task_selection_hint(tiers)
    return t('views.organisations.ai_settings.packages.switch.tier_unusable') if tiers.empty?
    return t('views.organisations.ai_settings.packages.card.selection_tier', **tiers.first.except(:tasks)) if tiers.one?

    groups = tiers.map do |group|
      names = group.fetch(:tasks).map { |key| t("ai_access.tasks.#{key}") }
      tag.span(class: 'block break-words') do
        safe_join([tag.strong(group.values_at(:tier, :model, :recipient).join(' · ')), tag.br, names.join(', ')])
      end
    end
    safe_join(groups)
  end

  def ai_overview_tier_label(organisation, package)
    tiers = AiTaskTiers.for(organisation, default: nil).values.uniq
    return t('ai_task_summary.per_task') if tiers.many?

    package.tier_for(tiers.first)&.label.presence || t('views.organisations.ai_overview.rows.access.no_tier')
  end
end
