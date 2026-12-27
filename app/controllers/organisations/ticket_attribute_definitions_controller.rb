# frozen_string_literal: true

module Organisations
  class TicketAttributeDefinitionsController < Organisations::BaseController
    include ProjectController

    # What the box of the form posts for the `required` flag: "true" ticked, "false" from the
    # hidden field before it. Anything else is left for the model's shape check to refuse.
    REQUIRED_BOX = { 'true' => true, 'false' => false }.freeze

    skip_before_action :authorize_project_access!
    before_action :set_attribute_definition, only: %i[edit update destroy toggle_active merge_option execute_merge]
    before_action :authorize_manage_attributes!

    # Attributes are authorized via Project (authorize), not via policy_scope
    skip_after_action :verify_policy_scoped, only: [:index]

    def index
      @active_attributes = @project.ticket_attribute_definitions.where(active: true).ordered
      @inactive_attributes = @project.ticket_attribute_definitions.where(active: false).ordered
    end

    def new
      @attribute_definition = @project.ticket_attribute_definitions.build
      load_all_attributes
    end

    def create
      @attribute_definition = @project.ticket_attribute_definitions.build(attribute_definition_params)

      if @attribute_definition.save
        redirect_to organisation_project_ticket_attribute_definitions_path(@current_organisation, @project),
                    notice: t('flash.ticket_attribute_definitions.created')
      else
        load_all_attributes
        render :new, status: :unprocessable_entity
      end
    end

    def edit
      load_option_usage_counts
      load_all_attributes
    end

    def update
      if @attribute_definition.update(attribute_definition_params)
        redirect_to organisation_project_ticket_attribute_definitions_path(@current_organisation, @project),
                    notice: t('flash.ticket_attribute_definitions.updated')
      else
        load_option_usage_counts
        load_all_attributes
        render :edit, status: :unprocessable_entity
      end
    end

    def destroy
      @attribute_definition.destroy

      redirect_to organisation_project_ticket_attribute_definitions_path(@current_organisation, @project),
                  notice: t('flash.ticket_attribute_definitions.deleted')
    end

    def sort
      ids = params[:ids]
      return head :bad_request unless ids.is_a?(Array)

      Actors::SortTicketAttributeDefinitions.call(project: @project, ordered_ids: ids, current_user: current_user)

      head :ok
    end

    def merge_option
      @source_value = params[:source_value]

      values = @attribute_definition.allowed_values.map { |v| v['value'] }
      unless values.include?(@source_value)
        redirect_to organisation_project_ticket_attribute_definitions_path(@current_organisation, @project),
                    alert: t('flash.ticket_attribute_definitions.option_not_found')
        return
      end

      @source_option = @attribute_definition.allowed_values.find { |v| v['value'] == @source_value }
      @target_options = @attribute_definition.allowed_values.reject { |v| v['value'] == @source_value }
      @affected_count = count_affected_tickets(@source_value)
    end

    def execute_merge
      source_value = params[:source_value]
      target_value = params[:target_value]
      # Read before the merge, which removes the source option and its name with it.
      names = { source: @attribute_definition.display_value(source_value),
                target: @attribute_definition.display_value(target_value) }

      # .new(...).call so we can read #updated_count for the flash after the call
      # (the actor exposes the count without touching the Result contract).
      actor = Actors::MergeTicketAttributeOption.new(
        attribute_definition: @attribute_definition,
        source_value: source_value,
        target_value: target_value,
        current_user: current_user
      )
      result = actor.call

      if result.success?
        redirect_to organisation_project_ticket_attribute_definitions_path(@current_organisation, @project),
                    notice: t('flash.ticket_attribute_definitions.options_merged', **names, count: actor.updated_count, tickets: 'Ticket'.pluralize(actor.updated_count, I18n.locale))
      else
        redirect_to organisation_project_ticket_attribute_definitions_path(@current_organisation, @project),
                    alert: result.errors.first
      end
    end

    def toggle_active
      @attribute_definition.update!(active: !@attribute_definition.active?)
      redirect_to organisation_project_ticket_attribute_definitions_path(@current_organisation, @project),
                  notice: @attribute_definition.active? ? t('flash.ticket_attribute_definitions.activated') : t('flash.ticket_attribute_definitions.deactivated')
    end

    private

    def set_attribute_definition
      @attribute_definition = @project.ticket_attribute_definitions.find(params[:id])
    end

    # The list beside the form, for the form itself and for a refused save that renders it again.
    def load_all_attributes
      @all_attributes = @project.ticket_attribute_definitions.ordered
    end

    def load_option_usage_counts
      return unless %w[select multiselect].include?(@attribute_definition.field_type)

      attr_name = @attribute_definition.name
      @option_usage_counts = @project.tickets
                                     .where('custom_attributes ? :key', key: attr_name)
                                     .group(Arel.sql("custom_attributes->>'#{ActiveRecord::Base.connection.quote_string(attr_name)}'"))
                                     .count
    end

    def attribute_definition_params
      permitted = params.require(:ticket_attribute_definition).permit(
        :field_type, :section, :width, :position, :active,
        labels: {}, validation_rules: {}, visibility_rules: {},
        option_rows: [:value, :color, { labels: I18n.available_locales, system_functions: [] }],
        options: [], option_colors: [], option_system_functions: {}
      )

      if permitted.key?(:validation_rules)
        permitted[:validation_rules] = merged_validation_rules(permitted[:validation_rules],
                                                               permitted[:field_type] || @attribute_definition&.field_type)
      end

      option_rows = sent_option_rows(permitted)

      if %w[select multiselect].include?(permitted[:field_type])
        permitted[:options] = TicketAttributeDefinition::OptionRows.merge(option_rows, stored_select_options)
      elsif permitted[:field_type] == 'date'
        # Deadline marker: only overwrite options when the checkbox is actually submitted, so
        # editing a date field without the checkbox present cannot silently drop the marker.
        if params[:ticket_attribute_definition].key?(:deadline)
          marked = ActiveModel::Type::Boolean.new.cast(params.dig(:ticket_attribute_definition, :deadline)) == true
          permitted[:options] = marked ? { TicketAttributeDefinition::DEADLINE_OPTION_KEY => true } : {}
        end
      else
        permitted[:options] = {}
      end

      permitted
    end

    # The options the form sent, taken out of the permitted params: one record per row, in the
    # order of the list (_option_row.html.erb). A form opened before the rows had that shape
    # (2026-12-27) sends lists instead, paired by position, with the key of an option as its only
    # text; the functions are { "0" => ["is_new"], ... }.
    def sent_option_rows(permitted)
      rows = permitted.delete(:option_rows)
      keys = permitted.delete(:options) || []
      colors = permitted.delete(:option_colors) || []
      functions = permitted.delete(:option_system_functions) || {}
      return (rows.respond_to?(:values) ? rows.values : rows).map(&:to_h) if rows

      keys.each_with_index.map do |key, index|
        { 'value' => key, 'color' => colors[index], 'system_functions' => functions[index.to_s] }
      end
    end

    # During an update the record still holds what is stored. A field of another type has other
    # options (the deadline marker of a date), which no select takes over.
    def stored_select_options
      return {} unless %w[select multiselect].include?(@attribute_definition&.field_type)

      @attribute_definition.options || {}
    end

    # The form renders `required`, `min_length` and `max_length`, and shows a conditional
    # requirement with a box that removes it (TicketAttributeDefinition#required_condition).
    # The column holds more (the number keys of other field types, keys no reader looks at),
    # so a save replaces only what the form posted and keeps the stored rules in their saved
    # shape (RuleShape.readable). A stored rule of another shape is left out: the box showed
    # what the field asked of the tickets (TicketAttributeDefinition#requirement), and the
    # saved box asks the same.
    # * The box is stored as a boolean, so a flag an earlier form stored as text (:pending)
    #   takes effect with the save the form announced. A form without the box's hidden false
    #   (loaded before it existed) posts nothing for an unticked box: false as well.
    # * A checkbox field is never required (TicketAttributeDefinition#required_for?): false.
    # * The number inputs post texts; a number text is stored as its number.
    def merged_validation_rules(posted, field_type)
      posted = posted.to_h
      posted['required'] = REQUIRED_BOX.fetch(posted.fetch('required', 'false'), posted['required'])
      posted['required'] = false if field_type == 'checkbox'
      TicketAttributeDefinition::RuleShape::NUMBER_KEYS.each do |key|
        posted[key] = TicketAttributeDefinition::RuleShape.normalized_number(posted[key]) if posted.key?(key)
      end
      stored = @attribute_definition&.persisted? ? @attribute_definition.readable_validation_rules.deep_dup : {}
      stored.delete('required_if') if params.dig(:ticket_attribute_definition, :remove_required_if) == '1'

      stored.merge(posted)
    end

    def count_affected_tickets(value)
      attr_name = @attribute_definition.name
      case @attribute_definition.field_type
      when 'select'
        @project.tickets.where('custom_attributes @> ?', { attr_name => value }.to_json).count
      when 'multiselect'
        @project.tickets.where('custom_attributes @> ?', { attr_name => [value] }.to_json).count
      else
        0
      end
    end

    def authorize_manage_attributes!
      authorize @project, :manage?, policy_class: TicketAttributeDefinitionPolicy
    end
  end
end
