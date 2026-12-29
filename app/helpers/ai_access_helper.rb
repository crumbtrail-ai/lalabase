# frozen_string_literal: true

# The pages of the AI access: what is in force ("Zugang"), what else there is ("Anderen
# Zugang wählen"), and the table of the AI areas with the model and the recipient of each.
module AiAccessHelper
  # The order of the table. Every feature of the registry stands in exactly one group
  # (guard: spec/helpers/ai_access_helper_spec.rb).
  AREA_GROUPS = {
    answers: %i[chat ask_ai_post draft_translation],
    meetings: %i[meeting_summary meeting_analysis meeting_participant_detection meeting_ticket_suggestions],
    records: %i[ticket_summary document_summary glossary_extraction customer_description],
    finding: %i[content_indexing semantic_search repository_indexing],
    speech: %i[dictation]
  }.freeze

  # An area without a choice on the page. state: :set, :missing (nobody is set up for
  # it yet), :unavailable (this access does not offer it), :unknown (could not be read).
  Area = Data.define(:state, :model, :recipient)

  # What the two native providers are. The seat of a service somebody typed is not known.
  OWN_PROVIDERS_OUTSIDE_EU = [AiCredential::PROVIDER_OPENAI, AiCredential::PROVIDER_ANTHROPIC].freeze

  # Use the same three-state classification as the filters. An unclassified
  # supplier is not proof of a processing location outside the EU.
  def ai_axis_label(value)
    key = { true => :eu, false => :other, nil => :unknown }.fetch(value)
    t("ai_access.#{key}")
  end

  def ai_processing_label(value)
    value ? t('ai_access.eu_only') : ai_axis_label(value)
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

  def ai_access_title(organisation, package)
    return package.name if package
    return t('ai_access.no_chat_key') unless organisation.ai_custom_access_configured?

    provider = ai_own_provider_name(organisation)
    provider ? t('ai_access.own_at', provider:) : t('ai_access.own')
  end

  # Whose key it is. A key without a model has a provider, but nobody gets anything yet.
  def ai_own_provider_name(organisation)
    Lalabase::Llm::Factory.own_chat_recipient_label(organisation) ||
      AiCredential.provider_display_names[AiCredential.normalize_provider(organisation.ai_provider)]
  end

  # Who gets the content, and where that company sits, as far as it is known.
  def ai_access_destination(organisation, package)
    if package
      recipients = package.referenced_credentials.map { |credential| Lalabase::Llm::Factory.credential_recipient_label(credential) }
      seat = package.company_axis
    else
      recipients = [Lalabase::Llm::Factory.own_chat_recipient_label(organisation)]
      seat = false if OWN_PROVIDERS_OUTSIDE_EU.include?(AiCredential.normalize_provider(organisation.ai_provider))
    end
    return if recipients.compact.empty?

    key = { true => :goes_to_eu, false => :goes_to_outside, nil => :goes_to }.fetch(seat)
    t("ai_access.#{key}", recipient: recipients.compact.uniq.to_sentence)
  end

  def ai_last_check(organisation)
    return t('ai_access.check_never') if organisation.ai_connection_never_tested?

    date = l(organisation.ai_connection_checked_at, format: :long)
    t(organisation.ai_connection_ok? ? 'ai_access.check_ok' : 'ai_access.check_failed', date:)
  end

  # Every area that has no choice on the page, by its key.
  def ai_fixed_areas(organisation, package, overview: nil)
    search = ai_search_areas(organisation, package, overview)
    ai_chat_areas(organisation, package).merge(search, dictation: ai_dictation_area(organisation))
  end

  # The models of the own access for one select: by their name alone where that is
  # unambiguous. `blank` is what no model of its own means there.
  def ai_area_model_options(catalogue, chosen, blank: t('ai_access.standard'))
    names = catalogue.models.map(&:label).tally
    options = catalogue.models.map { |model| [names[model.label] == 1 ? model.label : ai_model_name(model), model.id] }
    options.unshift([t('views.organisations.ai_overview.configuration.model_not_listed_option', model: chosen), chosen]) if chosen.present? && options.none? { |_, id| id == chosen }
    options.unshift([blank, '']) if blank
    options
  end

  # The tiers a package offers for an area. A stored tier that does not work any more
  # stays readable but cannot be sent again: its option is empty and the field required.
  def ai_area_tier_options(package, chosen)
    options = AiPackageTier::KEYS.filter_map do |key|
      tier = package.tier_for(key)
      next unless tier&.usable_for_chat?

      [[tier.label, tier.effective_chat_model].join(' · '), key, { data: { recipient: Lalabase::Llm::Factory.tier_recipient_label(tier) } }]
    end
    return options if options.any? { |_, key, _| key == chosen }

    name = package.tier_for(chosen)&.label || AiPackageTier.default_label(chosen) if chosen
    options.unshift([name ? t('ai_access.tier_gone', tier: name) : t('ai_access.tier_prompt'), '', { data: { recipient: '–' } }])
  end

  def ai_offer_finds_content?(package)
    package.embedding_model.present? && package.embedding_credential&.usable_for?(:embedding) || false
  end

  # "Inhalte finden" in one sentence, by where it stands (Embeddings::AccessState).
  def ai_finding_title(access, package:)
    case access.state
    when :missing then t(package ? 'ai_access.finding.not_in_package' : 'ai_access.finding.missing_title')
    when :broken then t('ai_access.finding.broken_title')
    else
      return t('ai_access.finding.in_package', provider: access.recipient) unless access.own

      return t('ai_access.finding.via_platform', provider: access.recipient) if access.platform && access.recipient

      access.recipient ? t('ai_access.own_at', provider: access.recipient) : t('ai_access.own')
    end
  end

  # The same as a line of its own, with a warning in front where somebody has to look at it.
  def ai_finding_line(access, package:)
    icon = tag.i(class: 'bi bi-exclamation-triangle mr-1 text-amber-800', aria: { hidden: true }) if access.attention?
    safe_join([icon, ai_finding_title(access, package:)])
  end

  # What keeps the AI from finding everything, for the access in force: the lane says it as
  # well, and nobody sees that while it is closed. nil where nothing does.
  def ai_finding_note(access, package:, overview:)
    return ai_finding_line(access, package:) if access.attention?
    return t("ai_access.finding.states.#{access.state}") if access.incomplete?

    ai_finding_review_note(overview) if access.state == :reviewed
  end

  # The link of "Inhalte finden" in the table: the lane with what a package does, or with
  # the form of an access of its own.
  def ai_finding_link(organisation, package:, **)
    word, name = if package then %w[finding.show finding.show_long]
                 elsif organisation.ai_own_search_stored? then %w[edit finding.edit_long]
                 else %w[finding.set_up finding.set_up_long]
                 end
    ai_lane_link(word, name, organisation_ai_search_access_path(organisation), **)
  end

  def ai_dictation_link(organisation, **)
    ai_lane_link('edit', 'dictation.edit_long', organisation_ai_dictation_access_path(organisation), **)
  end

  # What the form of "Inhalte finden" opens with: a provider, and the offer of the platform
  # it is reached over, or nil for an own key. Typed goes before stored, and an offer that
  # is gone counts as no choice.
  #
  # @param typed [Hash, nil] what a refused form was sent with
  def ai_finding_choice(organisation, offers, typed)
    chosen = offers.find do |offer|
      typed ? [offer.choice, offer.key] == typed.values_at(:embedding_provider, :embedding_offer) : offer.chosen_by?(organisation)
    end
    return [chosen.choice, chosen] if chosen

    own_key = typed ? typed[:embedding_offer].blank? : organisation.ai_own_search_key_stored?
    if own_key
      name = AiCredential.normalize_provider(typed ? typed[:embedding_provider] : organisation.embedding_provider)
      return [name == AiCredential::PROVIDER_OPENAI_COMPATIBLE ? name : AiCredential::PROVIDER_OPENAI, nil]
    end

    # The way without a second key comes first.
    first = offers.find(&:native?) || offers.first
    [first&.choice || AiCredential::PROVIDER_OPENAI, first]
  end

  # The name alone where only one account of OpenAI is on offer.
  def ai_offer_name(offer, at_openai)
    offer.native? && at_openai.one? ? 'OpenAI' : offer.recipient
  end

  def ai_offer_way(offer, at_openai)
    way = t('ai_access.finding.form.via_platform')
    at_openai.one? ? way : "#{way} (#{offer.recipient})"
  end

  def ai_offer_terms(offer)
    t(offer.counted? ? 'ai_access.finding.form.platform_terms' : 'ai_access.finding.form.platform_terms_free')
  end

  # The legal side of it in the words of the comparison.
  def ai_offer_place(offer)
    t('ai_access.place', seat: ai_axis_label(offer.seat), processing: ai_processing_label(offer.processing))
  end

  # What goes with the access: the key, and the search data unless the operator has taken
  # charge of them.
  def ai_finding_remove_question(organisation, managed:)
    key = managed ? 'remove_confirm' : 'remove_confirm_data'
    t("ai_access.finding.form.#{key}#{'_platform' if organisation.ai_platform_search?}")
  end

  # "Diktieren" in one sentence: who hears now.
  def ai_dictation_title(state)
    t("ai_access.dictation.now.#{state.kind}", recipient: state.recipient)
  end

  # A chosen speech access that hears nobody any more (Dictations::Choice#withdrawn).
  def ai_dictation_withdrawn_line(recipient)
    safe_join([tag.i(class: 'bi bi-exclamation-triangle mr-1', aria: { hidden: true }), t('ai_access.dictation.withdrawn', recipient:)])
  end

  # Everything that can be chosen, in the order of the page: the key of the form, the
  # name and what follows from it (Dictations::Choice#keys).
  def ai_dictation_options(organisation, choice)
    offers = choice.offers.map { |offer| [offer.key, t('ai_access.dictation.offer.name', recipient: offer.recipient), ai_dictation_offer_hint(offer)] }
    [[Dictations::Choice::STANDARD, *ai_dictation_standard_words(organisation, choice)],
     *offers,
     [Dictations::Choice::DEVICE, t('ai_access.dictation.kinds.device'), t('ai_access.dictation.device_hint')],
     [Dictations::Choice::OFF, t('ai_access.dictation.kinds.off'), t('ai_access.dictation.off_hint')]]
  end

  private

  # The same in the words of a review: the first way that is closed, else a gap. By what is
  # closed, not by the step the review names: that one asks to close the gap first, also
  # while the search rests. Beside the other states stands a notice above the page, which
  # speaks of the search and of the gap, and a line there says that the AI is off.
  def ai_finding_review_note(overview)
    return if overview.state == :unclear

    unnoticed = %i[current setup].include?(overview.state)
    ways = { search: (overview.search if unnoticed), indexing: overview.indexing }.compact
    task, way = ways.find { |_, candidate| candidate.reason }
    return (embedding_review_text('gap') if unnoticed && overview.gap) unless way

    embedding_review_closed(task, way, named: []) unless way.reason == :ai_disabled
  end

  # A link of the table that opens the lane beside it (organisations/shared/_management_split).
  def ai_lane_link(word, name, path, **)
    link_to t("ai_access.#{word}"), path, class: 'ai-access__action', aria: { label: t("ai_access.#{name}") }, data: { turbo_frame: 'management_lane' }, **
  end

  # The standard, name and hint: what the access of the organisation decides today.
  def ai_dictation_standard_words(organisation, choice)
    state = choice.standard_state
    return ai_dictation_package_words(state) if choice.packaged?

    [t('ai_access.dictation.kinds.standard'), ai_dictation_standard_hint(organisation, state)]
  end

  # With a package: who hears through it, or why nobody does. The hint says where that
  # service itself sits and computes, and promises nothing about its contract: the place
  # and the contract details typed for a package (processing_region, provider_note)
  # describe its own services, and AiPackage#admits? compares neither of the two.
  def ai_dictation_package_words(state)
    name = t('ai_access.dictation.package.name')
    case state.kind
    when :service
      [t('ai_access.dictation.package.service', recipient: state.recipient), ai_dictation_offer_hint(state.offer, scope: 'package')]
    when :device then [name, t("ai_access.dictation.package.#{state.reason}")]
    else [name, t('ai_access.dictation.standard.none')]
    end
  end

  # Without one: what "Standard" means today, for the access the organisation has.
  def ai_dictation_standard_hint(organisation, state)
    case state.kind
    when :service then t('ai_access.dictation.standard.service', recipient: state.recipient)
    when :device
      provider = ai_own_provider_name(organisation) if state.reason == :own_key_without_speech
      provider ? t('ai_access.dictation.standard.device_provider', provider:) : t('ai_access.dictation.standard.device')
    else t('ai_access.dictation.standard.none')
    end
  end

  # The terms of a speech access of the platform, in the words of the comparison: as an
  # offer of its own, or as the one a package hands on.
  def ai_dictation_offer_hint(offer, scope: 'offer')
    t("ai_access.dictation.#{scope}.#{offer.counted? ? 'terms' : 'terms_free'}",
      recipient: offer.recipient, seat: ai_axis_label(offer.seat), processing: ai_processing_label(offer.processing))
  end

  # The areas that ask a chat model, where the page offers no choice: the helpers of a
  # package, a package that is offered no more, an own access that cannot be used.
  def ai_chat_areas(organisation, package)
    (AiTaskModels.areas - AREA_GROUPS[:finding]).index_with do |key|
      next Area.new(state: :unavailable, model: nil, recipient: nil) unless package

      helper = Lalabase::Llm::FeatureRegistry.fetch(key).utility?
      tier = helper ? package.utility_tier : package.tier_for(AiTaskTiers.key_for(organisation, key))
      recipient = Lalabase::Llm::Factory.tier_recipient_label(tier)
      Area.new(state: recipient ? :set : :unavailable, model: tier && [tier.label, tier.effective_chat_model].compact_blank.join(' · '), recipient:)
    end
  end

  # Who gets the texts and who the questions. While an index is rebuilt these can be
  # two recipients, and the review names both by itself.
  def ai_search_areas(organisation, package, overview)
    recipients, = ai_current_recipients(organisation, overview)
    texts, questions = { indexing: :configured, search: :active }.map do |task, space|
      way = overview&.public_send(task)
      next Area.new(state: ai_missing_search(organisation, space, overview), model: nil, recipient: nil) unless recipients[task]

      Area.new(state: :set, model: way ? way.stamp&.model : ai_search_model(organisation, space), recipient: recipients[task])
    end
    { content_indexing: texts, semantic_search: questions, repository_indexing: ai_repository_area(organisation, package, texts) }
  end

  # Repositories are read by two models in one run: one describes the code, the other
  # makes it findable.
  def ai_repository_area(organisation, package, texts)
    return texts unless texts.state == :set

    factory = Lalabase::Llm::Factory
    describes = package ? factory.tier_recipient_label(package.utility_tier) : factory.own_chat_recipient_label(organisation)
    return Area.new(state: :unavailable, model: nil, recipient: nil) unless describes

    texts.with(recipient: [texts.recipient, describes].uniq.to_sentence)
  end

  def ai_missing_search(organisation, space, overview)
    # An unreadable state is no proof that nobody gets anything.
    return :unknown if overview&.state == :unclear

    Lalabase::Llm::Factory.embedding_failure(organisation, space:) == :not_configured ? :missing : :unavailable
  end

  def ai_search_model(organisation, space)
    Lalabase::Llm::Factory.embedding_space_for(organisation, space:)[:embedding_model]
  rescue Lalabase::Llm::Provider::Error
    nil
  end

  # The row of the microphone button: the model of the service that hears, or that the
  # browser recognises on the device, or that the organisation switched it off.
  def ai_dictation_area(organisation)
    state = Dictations::Choice.for(organisation).state
    case state.kind
    when :service then Area.new(state: :set, model: state.model, recipient: state.recipient)
    when :device then Area.new(state: :set, model: t('ai_access.dictation.area.device'), recipient: t('ai_access.dictation.area.nobody'))
    when :off then Area.new(state: :set, model: t('ai_access.dictation.kinds.off'), recipient: nil)
    else Area.new(state: :unavailable, model: nil, recipient: nil)
    end
  end
end
