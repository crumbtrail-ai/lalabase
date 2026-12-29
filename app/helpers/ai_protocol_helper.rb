# frozen_string_literal: true

# View helper for the AI protocol page (doc/ki_bereich_navigation_plan.md S5).
module AiProtocolHelper
  # Overrides for Activity#message that turn the stored tier KEYS into the labels the
  # rest of the app shows.
  #
  # The asymmetry is in the writer: Actors::SelectAiPackage#choice_parameters stores the
  # two packages as LABELS ('from_package'/'to_package') but the two tiers as KEYS. The
  # sentence therefore read 'Leistungsstufe von "fast" auf "thorough" gewechselt', while
  # the settings page calls the same rungs "Schnell & günstig" and "Gründlich".
  #
  # Repaired here rather than at the writer on purpose: entries written before today
  # already exist and cannot be rewritten, and Activity#message merges its options OVER
  # the stored parameters, so one call fixes old and new rows alike.
  #
  # Resolution order, narrowest first: the rung as this package actually names it (an
  # operator may have renamed it), then the shipped default, then the raw key — which is
  # still an honest answer for a package that has since been deleted.
  #
  # @return [Hash] empty for every entry that carries no tier keys, so the caller can
  #   splat it unconditionally.
  def tier_labels(entry)
    parameters = entry.parameters || {}
    %w[from_tier_key to_tier_key].each_with_object({}) do |field, overrides|
      key = parameters[field]
      next unless parameters.key?(field)

      overrides[field.to_sym] = if key.present?
                                  tier_label_for(entry.secondary, key)
                                else
                                  t('views.organisations.ai_overview.rows.access.no_tier')
                                end
    end
  end

  # What moved in an access of the organisation's own: who serves it, the standard model
  # and the model of each area. The sentence of the entry names none of them.
  #
  # @return [Array<Array(String, String, String)>] what, from, to
  def ai_access_changes(entry)
    parameters = entry.parameters || {}
    return ai_dictation_changes(parameters) if entry.action == AiProtocolActions::DICTATION_ACCESS_CHANGED
    return [] unless [AiProtocolActions::CONFIGURATION_CHANGED, AiProtocolActions::SEARCH_ACCESS_CHANGED].include?(entry.action)

    rows = [[t('ai_access.provider'), *ai_changed_providers(parameters)],
            [t('ai_access.finding.form.access'), *%w[from to].map { |side| ai_changed_access(parameters, side) }],
            [t(entry.action == AiProtocolActions::SEARCH_ACCESS_CHANGED ? 'ai_access.model' : 'ai_access.standard_model'),
             parameters['from_model'], parameters['to_model']]]
    rows.map! { |what, from, to| [what, from.presence || t('ai_access.none'), to.presence || t('ai_access.none')] }
    (rows + ai_area_model_changes(parameters)).reject { |_, from, to| from == to }
  end

  private

  # An access of the platform goes by the name the page shows for it.
  def ai_changed_providers(parameters)
    %w[from to].map do |side|
      name = parameters["#{side}_provider"]
      parameters["#{side}_recipient"].presence || AiCredential.provider_display_names.fetch(name, name)
    end
  end

  # Whose key it is, only where one side of the change is the platform's: an entry from
  # before, and one of the chat access, was always about an own key.
  def ai_changed_access(parameters, side)
    return unless parameters['from_platform'] || parameters['to_platform']
    return t('ai_access.finding.form.via_platform') if parameters["#{side}_platform"]

    t('ai_access.own') if parameters["#{side}_provider"].present?
  end

  # What the microphone button did before and what it does now, in the words of the
  # page of the access.
  def ai_dictation_changes(parameters)
    from, to = %w[from to].map do |side|
      kind = parameters["#{side}_kind"]
      recipient = parameters["#{side}_recipient"].presence if kind == Dictations::Choice::PLATFORM
      next t('ai_access.dictation.kinds.platform_at', recipient:) if recipient

      Dictations::Choice::KINDS.include?(kind) ? t("ai_access.dictation.kinds.#{kind}") : t('ai_access.none')
    end
    [[t('ai_access.dictation.title'), from, to]]
  end

  # An area without a model of its own uses the standard one.
  def ai_area_model_changes(parameters)
    before, after = %w[from_task_models to_task_models].map { |field| parameters[field].is_a?(Hash) ? parameters[field] : {} }
    (AiTaskModels.keys & (before.keys | after.keys)).map do |feature|
      [t("ai_access.tasks.#{feature}"), before[feature] || t('ai_access.standard'), after[feature] || t('ai_access.standard')]
    end
  end

  def tier_label_for(package, key)
    package_label = package.respond_to?(:tier_for) ? package.tier_for(key)&.label : nil
    package_label.presence || AiPackageTier.default_label(key) || key
  end
end
