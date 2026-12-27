# frozen_string_literal: true

class TicketAttributeDefinition
  # The options of a select field as the rows of its form, and what a save of the form makes of
  # them. A row holds the key the tickets store (hidden), the name in every language, the colour
  # and the system functions of one option.
  #
  # * The key of an option never changes. Tickets, saved filters and tokens name the option by
  #   it; a new name is a new label. An option that is added gets its name as its key.
  # * A row finds its stored option by the key, wherever it stands in the list, and changes only
  #   what the person changed. The rest stays as it is stored: the level, a label in a language
  #   the form does not ask for, a label or a colour the option never had.
  #
  # Until 2026-12-27 the form showed the key as the name and a save built every option anew from
  # it: the key became the name in every language (#526), and the functions were paired by
  # position, so an option that was removed or moved handed them to the next.
  #
  # Entry point: .row, .merge, .key_of
  module OptionRows
    Row = Data.define(:key, :names, :color, :system_functions)

    # The row of an option that is added.
    EMPTY = Row.new(key: '', names: {}.freeze, color: OPTION_COLOR_FALLBACK, system_functions: [].freeze)

    # What the form shows for a stored option: its names as the readers show them (an option
    # without a label is shown by its key), and black for one without a colour.
    def self.row(option)
      names = I18n.available_locales.to_h do |locale|
        [locale.to_s, TicketAttributeDefinition.option_name(option, locale).to_s]
      end

      Row.new(key: key_of(option), names: names,
              color: TicketAttributeDefinition.safe_option_color(option['color'], OPTION_COLOR_FALLBACK),
              system_functions: Array(option['system_functions']).map(&:to_s))
    end

    # The options column after a save: the sent rows in their order, each on top of the stored
    # option it names. A sent row is a hash of `value` (the key), `labels` (language => name),
    # `color` and `system_functions`; what it leaves out stays as it is, but for the functions:
    # a form sends no box that is not ticked. A row that names no stored option is a new one:
    # * without a key it was added in the form (without a name it is an empty row, left out);
    # * with a key its option was removed while the form was open. It is added again under that
    #   key, so its tickets have it back.
    # No new option gets the key of a stored one, not even of one removed in this save: the
    # tickets of that one still hold it and would turn up under the new option.
    def self.merge(sent_rows, options)
      stored = Array(options['allowed_values'])
      keys = stored.map { |option| key_of(option).downcase }
      merged = sent_rows.zip(stored_of(sent_rows, stored.dup)).filter_map do |sent, option|
        option ? changed(option, sent) : added(sent, keys)
      end

      merged.any? ? options.merge('allowed_values' => merged) : options.except('allowed_values')
    end

    # The stored option of every row, nil for a new one: the option of its key, and for a row
    # without a key a removed one that has its names.
    def self.stored_of(sent_rows, left)
      by_key = sent_rows.map do |sent|
        key = sent['value'].to_s
        take(left) { |option| key_of(option) == key } if key.present?
      end
      held = by_key.compact.map { |option| key_of(option).downcase }

      sent_rows.zip(by_key).map do |sent, option|
        option || (put_back(names_in(sent, {}), left, held) if sent['value'].blank?)
      end
    end

    # An option removed and added again: the removed one that has the name in every language, but
    # for blanks. Not under a key another option holds by now (two could be stored under one key).
    def self.put_back(names, removed, held)
      return if names.values.all?(&:blank?)

      option = take(removed) do |candidate|
        held.exclude?(key_of(candidate).downcase) && names_in({ 'labels' => row(candidate).names }, {}) == names
      end
      held << key_of(option).downcase if option
      option
    end

    # The first option the block is true for, taken out: two options stored under one key (the form
    # allowed that once) are found one after the other.
    def self.take(options, &)
      index = options.index(&)
      options.delete_at(index) if index
    end

    def self.changed(option, sent)
      shown = row(option)
      changed = option.merge('value' => option['value'].presence || shown.key)
      names = names_in(sent, shown.names)
      changed['labels'] = TicketAttributeDefinition.option_labels(option).merge(names) unless names == shown.names
      color = picked_color(option, sent)
      changed['color'] = color if color
      functions = functions_in(sent)
      return changed if functions.sort == shown.system_functions.sort

      functions.any? ? changed.merge('system_functions' => functions) : changed.except('system_functions')
    end

    # An added option gets its English name as its key, as a field does (#generate_name_from_label).
    # A row without any names comes from a form that sent the key as the only text of an option.
    def self.added(sent, keys)
      key = sent['value'].to_s.presence
      names = sent['labels'] ? names_in(sent, {}) : TicketAttributeDefinition.same_label(key)
      return if names.values.all?(&:blank?)

      changed({ 'value' => free_key(key || names['en'], keys), 'labels' => names, 'color' => OPTION_COLOR_FALLBACK }, sent)
    end

    # The key of a stored option as the form sends it, a text. An option without a key (older and
    # hand-made definitions) is named by its label.
    def self.key_of(option)
      (option['value'].presence || TicketAttributeDefinition.option_labels(option)[I18n.default_locale.to_s]).to_s
    end

    # The names of a row in every language. One left empty takes the name of the other language:
    # the readers show a label as it is stored, an empty one as nothing. A name that is the
    # shown one is no change, whatever its blanks.
    def self.names_in(sent, shown)
      typed = sent['labels'].to_h
      names = I18n.available_locales.map(&:to_s).index_with do |language|
        name = typed.fetch(language, shown[language]).to_s
        name == shown[language] ? name : name.strip
      end
      given = names.values.find(&:present?).to_s

      names.transform_values { |name| name.presence || given }
    end

    # The colour a row asks for, nil when that is no change: an option without a colour is black in
    # the form, and a browser sends a colour in lower case, whatever is stored. The form sends a
    # hex value (<input type="color">). Anything else comes from a request made by hand and is
    # replaced without a word. The model validates the same format; this keeps the form from
    # failing on it.
    def self.picked_color(option, sent)
      stored = (option['color'].presence || OPTION_COLOR_FALLBACK).to_s
      color = TicketAttributeDefinition.safe_option_color(sent.fetch('color', stored).to_s.strip)
      return OPTION_COLOR_FALLBACK unless color

      color unless color.casecmp?(stored)
    end

    def self.functions_in(sent)
      Array.wrap(sent['system_functions']).map(&:to_s).reject(&:blank?).uniq
    end

    # A key no other option has, with a number behind it when it is taken. Compared without
    # regard to case, as the status functions are looked up (.status_functions_by_project).
    def self.free_key(name, taken)
      key = name
      number = 1
      key = "#{name}_#{number += 1}" while taken.include?(key.downcase)
      taken << key.downcase
      key
    end

    private_class_method :stored_of, :put_back, :take, :changed, :added, :names_in, :picked_color, :functions_in, :free_key
  end
end
