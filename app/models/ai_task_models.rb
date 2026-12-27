# frozen_string_literal: true

# The model each AI area uses on the organisation's OWN access. AiTaskTiers is its twin
# for a curated package: there an area picks a tier of the package, here a model the
# organisation's own key can call.
#
# An area without an entry uses the standard model, organisations.preferred_chat_model.
# Changing the standard therefore moves every area nobody chose a model for.
#
# The choices name models of ONE provider at ONE address. A move to another recipient
# drops them (Actors::SaveAiConfiguration), as it drops the standard model.
module AiTaskModels
  # Repositories are indexed on two lanes in one run and stand under "find content" on
  # the page, where nothing but the search access is chosen. They keep the standard model.
  WITHOUT_CHOICE = %i[repository_indexing].freeze

  # A model name is typed for an endpoint that lists none. The limit is far above any
  # real name and keeps a page of text out of the column.
  NAME_LIMIT = 200

  def self.keys
    @keys ||= areas.excluding(*WITHOUT_CHOICE).map(&:to_s).freeze
  end

  # Every area that asks a chat model, the assistant first.
  def self.areas
    Lalabase::Llm::FeatureRegistry.all.filter_map { |feature| feature.key if feature.lanes.include?(:chat) }
  end

  # @return [String, nil] nil where the standard model answers
  def self.choice_for(organisation, feature)
    return unless keys.include?(feature.to_s)

    choices = organisation.ai_task_models
    choices[feature.to_s].presence if choices.is_a?(Hash)
  end

  # What a request of this area names.
  def self.model_for(organisation, feature)
    choice_for(organisation, feature) || organisation.preferred_chat_model.presence
  end

  def self.for(organisation)
    keys.index_with { |feature| choice_for(organisation, feature) }
  end

  # Every model in use once, each with the first area it serves: what a connection
  # check has to ask to know that all of them answer. The assistant's comes first.
  # @return [Hash{String => Symbol}]
  def self.in_use(organisation)
    areas.each_with_object({}) do |feature, models|
      model = model_for(organisation, feature)
      models[model] ||= feature if model
    end
  end

  # nil for a text that cannot be the name of a model.
  def self.clean(value)
    return unless value.is_a?(String) && value.valid_encoding?

    name = value.strip
    name unless name.length > NAME_LIMIT || name.match?(/[[:cntrl:]]/)
  end
end
