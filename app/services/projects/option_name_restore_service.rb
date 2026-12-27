# frozen_string_literal: true

# Gives the options every project starts with (status and priority) their names back where a
# save of the field form had written the key over them: "new" in every language becomes "Neu"
# and "New" again (#526, fixed on 2026-12-27). The names are the ones a new project gets
# (DefaultAttributeService.labels).
#
#   - only an option that is named by its key in every language: a name somebody typed stays
#   - an option the project added stays: its key is the name somebody typed for it
#   - nothing else changes, neither at the option nor at the field
#   - each field is updated under a row lock; one that cannot be saved is logged and left out
#
# Run by hand (rake tickets:restore_option_names) and never on a deploy: nothing tells a
# replaced name from one somebody chose to be like the key.
module Projects
  class OptionNameRestoreService
    FIELDS = %w[status priority].freeze

    Result = Struct.new(:options, :fields, :failed, :dry_run, keyword_init: true)

    def self.call(dry_run: false)
      new(dry_run: dry_run).call
    end

    def initialize(dry_run:)
      @dry_run = dry_run
    end

    def call
      result = Result.new(options: 0, fields: 0, failed: 0, dry_run: @dry_run)

      ActsAsTenant.without_tenant do
        TicketAttributeDefinition.where(name: FIELDS, field_type: 'select').find_each do |definition|
          restored = restore(definition)
          result.options += restored
          result.fields += 1 if restored.positive?
        rescue ActiveRecord::RecordInvalid => e
          result.failed += 1
          Rails.logger.warn("[OptionNameRestore] definition #{definition.id} (project #{definition.project_id}): #{e.message}")
        end
      end

      result
    end

    private

    # How many options of the field get their names back.
    def restore(definition)
      names = default_names.fetch(definition.name)

      definition.with_lock do
        replaced = definition.allowed_values.select { |option| names.key?(option['value']) && named_by_key?(option) }
        if replaced.any? && !@dry_run
          restored = definition.allowed_values.map do |option|
            replaced.include?(option) ? option.merge('labels' => option['labels'].merge(names[option['value']])) : option
          end
          definition.update!(options: definition.options.merge('allowed_values' => restored))
        end
        replaced.size
      end
    end

    def named_by_key?(option)
      option['labels'].is_a?(Hash) &&
        I18n.available_locales.all? { |locale| option['labels'][locale.to_s] == option['value'] }
    end

    # Field => key => names, read from the locale files: a key that is not in there is not a
    # default option.
    def default_names
      @default_names ||= FIELDS.index_with do |field|
        I18n.t("services.default_attributes.#{field}_options").to_h do |key, _name|
          [key.to_s, DefaultAttributeService.labels("#{field}_options.#{key}")]
        end
      end
    end
  end
end
