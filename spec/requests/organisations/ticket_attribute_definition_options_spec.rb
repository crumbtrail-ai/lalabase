# frozen_string_literal: true

require 'rails_helper'

# What:  A save of the field form changes of an option what the person changed, and nothing else.
# Type:  Request spec. It sends the fields of the rendered form the way a browser does: in the
#        order of the page, without unticked boxes and without the <template>. What a person does
#        in the form (type, remove, drag, add) is done to that page before it is sent.
#        The script of the form: spec/system/ticket_field_options_spec.rb.
# Why:   Until 2026-12-27 the form showed the key of an option as its name, and every save wrote
#        the key over the option's names in every language (#526). The system functions were
#        paired with the options by position, so removing or moving one option gave its
#        functions to the next.
RSpec.describe 'Ticket field options: what a save of the field form keeps', :ci_guard, type: :request do
  let(:organisation) { create(:organisation) }
  let(:admin) { ActsAsTenant.with_tenant(organisation) { create(:user, language_preference: 'de') } }
  let(:project) { ActsAsTenant.with_tenant(organisation) { create(:project, organisation: organisation) } }
  let(:status) { project.ticket_attribute_definitions.find_by!(name: 'status') }
  let(:priority) { project.ticket_attribute_definitions.find_by!(name: 'priority') }

  before do
    ActsAsTenant.with_tenant(organisation) do
      create(:membership, user: admin, organisation: organisation, role: create(:admin_role, organisation: organisation))
      Projects::DefaultAttributeService.new(project).call
    end
    sign_in admin
  end

  def edit_path(field)
    edit_organisation_project_ticket_attribute_definition_path(organisation, project, field)
  end

  def open_form(field)
    get edit_path(field)
    expect(response).to have_http_status(:ok)
    read_page
  end

  def read_page
    @form = Nokogiri::HTML(response.body).at_css('form[data-controller="attribute-form"]')
  end

  def rows
    @form.css('[data-attribute-form-target="optionsList"] > .option-item')
  end

  def input(row, field)
    row.at_css(%(input[name$="[#{field}]"]))
  end

  def row_of(key)
    rows.find { |row| input(row, 'value')['value'] == key }
  end

  def rename(key, names)
    names.each { |language, name| input(row_of(key), "labels][#{language}")['value'] = name }
  end

  def box(key, function)
    row_of(key).at_css(%(input[type="checkbox"][value="#{function}"]))
  end

  # What the button "add option" does: a copy of the template under a number no row has.
  def add_option(names)
    number = rows.map { |row| row['data-option-index'].to_i }.max.to_i + 1
    markup = @form.at_css('template[data-attribute-form-target="optionTemplate"]').inner_html
    @form.at_css('[data-attribute-form-target="optionsList"]').add_child(markup.gsub('__INDEX__', number.to_s))
    names.each { |language, name| input(rows.last, "labels][#{language}")['value'] = name }
    rows.last
  end

  # The controls a browser sends, as pairs of name and value.
  def pairs
    controls = @form.css('input, select').reject { |control| control.ancestors('template').any? || control['name'].blank? }
    controls.reject! { |control| control['type'] == 'checkbox' && !control['checked'] }
    controls.map { |control| [control['name'], (control.at_css('option[selected]') || control)['value'].to_s] }
  end

  def save(field)
    send_pairs(field, pairs)
  end

  def send_pairs(field, sent)
    post organisation_project_ticket_attribute_definition_path(organisation, project, field),
         params: URI.encode_www_form(sent), headers: { 'CONTENT_TYPE' => 'application/x-www-form-urlencoded' }
  end

  def options_of(field)
    field.reload.options['allowed_values']
  end

  def option(field, key)
    options_of(field).find { |option| option['value'] == key }
  end

  def errors
    Nokogiri::HTML(response.body).css('form .text-red-700 li').map { |item| item.text.squish }
  end

  def select_field(options, type: 'select')
    ActsAsTenant.with_tenant(organisation) do
      create(:ticket_attribute_definition, project: project, name: 'kind', field_type: type, options: options)
    end
  end

  describe 'an unchanged save' do
    %w[de en].product(%w[status priority]).each do |language, name|
      it "leaves the options of the #{name} field as they were for a reader of #{language}" do
        admin.update!(language_preference: language)
        field = public_send(name)
        before = field.options.deep_dup

        open_form(field)
        save(field)

        expect(response).to redirect_to(organisation_project_ticket_attribute_definitions_path(organisation, project))
        expect(field.reload.options).to eq(before)
      end
    end

    it 'leaves a multiselect field as it was' do
      field = select_field({ 'allowed_values' => [
                             { 'value' => 'web', 'labels' => { 'de' => 'Webseite', 'en' => 'Website' }, 'color' => '#3B82F6' },
                             { 'value' => 'app', 'labels' => { 'de' => 'Anwendung', 'en' => 'App' }, 'color' => '#22C55E' }
                           ] }, type: 'multiselect')
      before = field.options.deep_dup

      open_form(field)
      save(field)

      expect(field.reload.options).to eq(before)
    end

    # An import stores options without a colour, and older definitions lack labels; the form
    # shows black and the key for them, which is no change.
    it 'leaves what an option lacks, and what the form does not show' do
      field = select_field({ 'allowed_values' => [
                             { 'value' => 'bare' },
                             { 'value' => 'german only', 'labels' => { 'de' => 'Nur Deutsch' } },
                             { 'value' => 'more', 'labels' => { 'de' => 'Mehr', 'en' => 'More', 'fr' => 'Plus' }, 'system_functions' => [] },
                             { 'value' => ' blanks ', 'labels' => { 'de' => ' Rand ', 'en' => ' Edge ' } },
                             { 'value' => 'twice', 'labels' => { 'de' => 'Erste', 'en' => 'First' } },
                             { 'value' => 'twice', 'labels' => { 'de' => 'Zweite', 'en' => 'Second', 'fr' => 'Deux' } }
                           ], 'placeholders' => { 'de' => 'Bitte wählen' } })
      before = field.options.deep_dup

      open_form(field)
      save(field)

      expect(field.reload.options).to eq(before)
    end

    # A ticket names its option by the key, so an option without one could not be chosen.
    it 'stores the name of an option without a key as its key' do
      labels = { 'de' => 'Ohne', 'en' => 'Without' }
      field = select_field({ 'allowed_values' => [{ 'labels' => labels }] })

      open_form(field)
      save(field)

      expect(options_of(field)).to eq([{ 'value' => 'Ohne', 'labels' => labels }])
    end

    # <input type="color"> sends its value in lower case, whatever the page wrote.
    it 'takes a colour back in the case a browser sends it in' do
      before = status.options.deep_dup

      open_form(status)
      rows.each { |row| input(row, 'color')['value'] = input(row, 'color')['value'].downcase }
      save(status)

      expect(status.reload.options).to eq(before)
    end

    # The form lists the functions in an order of its own, which is no change of the stored one.
    %w[is_closed highlight_container].permutation.each do |functions|
      it "leaves the functions of an option in the order they are stored in: #{functions.join(', ')}" do
        field = select_field({ 'allowed_values' => [
                               { 'value' => 'a', 'labels' => { 'de' => 'A', 'en' => 'A' }, 'system_functions' => functions }
                             ] })
        open_form(field)
        save(field)

        expect(option(field, 'a')['system_functions']).to eq(functions)
      end
    end

    it 'leaves the options when another setting changes' do
      before = status.options.deep_dup

      open_form(status)
      save_with_width = pairs.map { |name, value| name.end_with?('[width]') ? [name, 'full'] : [name, value] }
      send_pairs(status, save_with_width)

      expect(status.reload.width).to eq('full')
      expect(status.options).to eq(before)
    end
  end

  describe 'the form' do
    it 'shows the name of every option in every language and no key' do
      open_form(status)

      shown = rows.map { |row| row.css('input[type="text"]').map { |control| control['value'] } }
      expect(shown).to eq([%w[Neu New], ['In Bearbeitung', 'In Progress'], %w[Erledigt Resolved],
                           %w[Geschlossen Closed], %w[Backlog Backlog]])
      expect(rows.map { |row| [input(row, 'value')['type'], input(row, 'value')['value']] })
        .to eq([%w[hidden new], %w[hidden in_progress], %w[hidden resolved], %w[hidden closed], %w[hidden backlog]])
    end

    it 'says which language a name is for' do
      open_form(status)

      expect(rows.first.css('input[type="text"]').map { |control| control['aria-label'] })
        .to eq(['Name der Option (Deutsch)', 'Name der Option (Englisch)'])
    end

    it 'offers to merge an option only while there is another one' do
      open_form(select_field({ 'allowed_values' => [{ 'value' => 'a' }] }))
      expect(rows.first.css('a[href*="merge_option"]')).to be_empty

      open_form(status)
      expect(rows.css('a[href*="merge_option"]').size).to eq(5)
    end

    it 'shows the key as the name of an option that has none' do
      open_form(select_field({ 'allowed_values' => [{ 'value' => 'bare' }] }))

      expect(rows.first.css('input[type="text"]').map { |control| control['value'] }).to eq(%w[bare bare])
    end
  end

  describe 'a new name' do
    it 'changes what people read and leaves the key, so the tickets keep their option' do
      ticket = ActsAsTenant.with_tenant(organisation) do
        create(:ticket, project: project, creator: admin, custom_attributes: { 'status' => 'in_progress' })
      end
      others = options_of(status).reject { |option| option['value'] == 'in_progress' }

      open_form(status)
      rename('in_progress', 'de' => 'In Arbeit', 'en' => 'Doing')
      save(status)

      expect(response).to have_http_status(:redirect)
      expect(option(status, 'in_progress')).to include('labels' => { 'de' => 'In Arbeit', 'en' => 'Doing' },
                                                       'system_functions' => ['is_in_progress'], 'color' => '#F59E0B')
      expect(options_of(status).reject { |option| option['value'] == 'in_progress' }).to eq(others)
      expect(ticket.reload.custom_attributes['status']).to eq('in_progress')
      expect(status.display_value(ticket.custom_attributes['status'], :de)).to eq('In Arbeit')
      expect(ticket).to be_valid
    end

    it 'in one language leaves the other one' do
      open_form(status)
      rename('new', 'de' => ' Eingang ')
      save(status)

      expect(option(status, 'new')['labels']).to eq('de' => 'Eingang', 'en' => 'New')
    end

    it 'leaves the name in a language the form does not ask for' do
      field = select_field({ 'allowed_values' => [
                             { 'value' => 'more', 'labels' => { 'de' => 'Mehr', 'en' => 'More', 'fr' => 'Plus' } }
                           ] })
      open_form(field)
      rename('more', 'de' => 'Weitere')
      save(field)

      expect(option(field, 'more')['labels']).to eq('de' => 'Weitere', 'en' => 'More', 'fr' => 'Plus')
    end

    # The levels of the signal bars are stored at the option. With the key as the name, a new
    # name was a new option without a level, and the save was refused.
    it 'keeps the level of a priority' do
      open_form(priority)
      rename('high', 'de' => 'Wichtig', 'en' => 'Important')
      save(priority)

      expect(response).to have_http_status(:redirect)
      expect(option(priority, 'high')).to include('labels' => { 'de' => 'Wichtig', 'en' => 'Important' }, 'level' => 3)
    end

    it 'left empty in one language is the name of the other one' do
      open_form(status)
      rename('new', 'de' => 'Eingang', 'en' => ' ')
      save(status)

      expect(option(status, 'new')['labels']).to eq('de' => 'Eingang', 'en' => 'Eingang')
    end

    it 'is refused when it is empty in every language, and nothing is stored' do
      before = status.options.deep_dup

      open_form(status)
      rename('new', 'de' => '', 'en' => ' ')
      rename('closed', 'de' => 'Zu')
      save(status)

      expect(response).to have_http_status(:unprocessable_content)
      expect(errors).to eq(['Jede Option braucht einen Namen in mindestens einer Sprache.'])
      expect(status.reload.options).to eq(before)

      read_page
      expect(row_of('new').css('input[type="text"]').map { |control| control['value'].to_s }).to eq(['', ''])
      expect(input(row_of('closed'), 'labels][de')['value']).to eq('Zu')
    end
  end

  describe 'adding an option' do
    it 'names it in every language and leaves the others as they were' do
      before = options_of(status)

      open_form(status)
      input(add_option('de' => 'Wartet auf Kunde'), 'color')['value'] = '#a855f7'
      save(status)

      expect(options_of(status)).to eq(before + [{ 'value' => 'Wartet auf Kunde', 'color' => '#a855f7',
                                                   'labels' => { 'de' => 'Wartet auf Kunde', 'en' => 'Wartet auf Kunde' } }])
    end

    it 'takes a name per language, and its functions' do
      open_form(status)
      add_option('de' => 'Abgenommen', 'en' => 'Accepted').at_css('input[value="is_completed"]')['checked'] = 'checked'
      save(status)

      expect(options_of(status).last).to include('value' => 'Accepted', 'system_functions' => ['is_completed'],
                                                 'labels' => { 'de' => 'Abgenommen', 'en' => 'Accepted' })
    end

    # The form shows no key, so nobody sees that one is taken. Two options under one key are one
    # option to a ticket, and the status functions are looked up without regard to case.
    it 'gives it a key of its own when another option holds the one of its name' do
      open_form(status)
      rename('new', 'de' => 'Eingang', 'en' => 'Inbox')
      add_option('de' => 'Neu', 'en' => 'New')
      add_option('de' => 'Ganz neu', 'en' => 'New')
      save(status)

      expect(options_of(status).map { |option| option['value'] })
        .to eq(%w[new in_progress resolved closed backlog New_2 New_3])
      expect(options_of(status).last['labels']).to eq('de' => 'Ganz neu', 'en' => 'New')
    end

    # Tickets still hold the key of an option that goes. They must not turn up under another one.
    { 'renamed in both languages' => { 'de' => 'Gesperrt', 'en' => 'Blocked' },
      'renamed in one language' => { 'de' => 'Gesperrt', 'en' => 'Wartet' } }.each do |state, names|
      it "gives it a key of its own when an option #{state} and removed beside it holds the one of its name" do
        field = select_field({ 'allowed_values' => [{ 'value' => 'Wartet', 'labels' => names }] })
        open_form(field)
        row_of('Wartet').remove
        add_option('de' => 'Wartet')
        save(field)

        expect(options_of(field).map { |option| [option['value'], option['labels']] })
          .to eq([['Wartet_2', { 'de' => 'Wartet', 'en' => 'Wartet' }]])
      end
    end

    # With what the form does not ask for, here the level. Colour and functions are those of the new row.
    it 'puts a removed option back when it is added again under its names' do
      kept = option(priority, 'low')
      removed = option(priority, 'high')
      open_form(priority)
      row_of('high').remove
      add_option(removed['labels'])
      save(priority)

      expect(option(priority, 'low')).to eq(kept)
      expect(options_of(priority).last).to eq(removed.merge('color' => '#000000').except('system_functions'))
    end

    it 'puts a removed option back under a key with a number' do
      names = { 'de' => 'Neu', 'en' => 'New' }
      field = select_field({ 'allowed_values' => [{ 'value' => 'New', 'labels' => { 'de' => 'Eingang', 'en' => 'Inbox' } },
                                                  { 'value' => 'New_2', 'labels' => names }] })
      open_form(field)
      row_of('New_2').remove
      add_option(names)
      add_option(names)
      save(field)

      expect(options_of(field).map { |option| option['value'] }).to eq(%w[New New_2 New_3])
    end

    # The form before 2026-12-27 kept the blanks somebody typed.
    [{ 'de' => 'Wartet ', 'en' => 'Waiting' }, { 'de' => '', 'en' => 'Waiting' }].each do |names|
      it "puts a removed option back that is stored as #{names.inspect}" do
        field = select_field({ 'allowed_values' => [{ 'value' => 'Waiting', 'labels' => names }] })
        open_form(field)
        row_of('Waiting').remove
        add_option(names)
        save(field)

        expect(options_of(field).map { |option| option['value'] }).to eq(%w[Waiting])
        expect(options_of(field).first['labels'].values).to all(be_present)
      end
    end

    it 'puts no removed option back under a key another option holds' do
      twice = [%w[Neu New], %w[neu Fresh], %w[Neu Recent]].map { |key, name| { 'value' => key, 'labels' => { 'de' => name, 'en' => name } } }
      field = select_field({ 'allowed_values' => twice })
      open_form(field)
      rows.to_a.last(2).each(&:remove)
      %w[Fresh Recent].each { |name| add_option('de' => name, 'en' => name) }
      save(field)

      expect(options_of(field).map { |option| option['value'] }).to eq(%w[Neu Fresh Recent])
    end

    it 'puts one of two removed options back that shared a key' do
      twice = %w[First Second].map { |name| { 'value' => 'twice', 'labels' => { 'de' => name, 'en' => name } } }
      field = select_field({ 'allowed_values' => twice })
      open_form(field)
      rows.each(&:remove)
      %w[First Second].each { |name| add_option('de' => name, 'en' => name) }
      save(field)

      expect(options_of(field).map { |option| option['value'] }).to eq(%w[twice Second])
    end

    it 'does not put a removed option without a name back for a row left empty' do
      field = select_field({ 'allowed_values' => [{ 'value' => 'a', 'labels' => { 'de' => 'A', 'en' => 'A' } }] })
      nameless = { 'value' => '_', 'labels' => { 'de' => '', 'en' => '' } }
      field.update_column(:options, { 'allowed_values' => options_of(field) + [nameless] })
      open_form(field)
      row_of('_').remove
      add_option({})
      save(field)

      expect(options_of(field).map { |option| option['value'] }).to eq(%w[a])
    end

    it 'ignores a row left empty' do
      before = status.options.deep_dup

      open_form(status)
      add_option('de' => '', 'en' => ' ')
      save(status)

      expect(response).to have_http_status(:redirect)
      expect(status.reload.options).to eq(before)
    end

    # A date field holds the deadline marker in the same column.
    it 'takes over nothing from a field that had another type' do
      due_date = project.ticket_attribute_definitions.find_by!(name: 'due_date')

      open_form(due_date)
      rows.first.css('input[type="text"]').first['value'] = 'Bald'
      send_pairs(due_date, pairs.map { |name, value| [name, name.end_with?('[field_type]') ? 'select' : value] })

      expect(due_date.reload).to have_attributes(field_type: 'select', options: { 'allowed_values' => [
                                                   { 'value' => 'Bald', 'labels' => { 'de' => 'Bald', 'en' => 'Bald' }, 'color' => '#000000' }
                                                 ] })
    end

    it 'creates a field with its options' do
      get new_organisation_project_ticket_attribute_definition_path(organisation, project)
      read_page
      expect(rows.size).to eq(1)
      rows.first.css('input[type="text"]').first['value'] = 'Klein'
      add_option('de' => 'Groß', 'en' => 'Large')
      typed = { '[field_type]' => 'select', '[labels][de]' => 'Größe', '[labels][en]' => 'Size' }
      sent = pairs.map { |name, value| [name, typed.fetch(name.delete_prefix('ticket_attribute_definition'), value)] }
      post organisation_project_ticket_attribute_definitions_path(organisation, project),
           params: URI.encode_www_form(sent), headers: { 'CONTENT_TYPE' => 'application/x-www-form-urlencoded' }

      expect(response).to have_http_status(:redirect)
      expect(options_of(project.ticket_attribute_definitions.find_by!(name: 'size')))
        .to eq([{ 'value' => 'Klein', 'labels' => { 'de' => 'Klein', 'en' => 'Klein' }, 'color' => '#000000' },
                { 'value' => 'Large', 'labels' => { 'de' => 'Groß', 'en' => 'Large' }, 'color' => '#000000' }])
    end
  end

  describe 'removing, moving and recolouring an option' do
    it 'removes one and leaves the others, their names and functions included' do
      remaining = options_of(status).reject { |option| option['value'] == 'in_progress' }

      open_form(status)
      row_of('in_progress').remove
      save(status)

      expect(options_of(status)).to eq(remaining)
    end

    it 'removes them all' do
      open_form(status)
      rows.each(&:remove)
      save(status)

      expect(status.reload.options).to eq({})
    end

    it 'moves one and leaves all as they were' do
      before = options_of(status)

      open_form(status)
      rows.first.add_previous_sibling(row_of('resolved'))
      save(status)

      expect(options_of(status)).to eq(before.values_at(2, 0, 1, 3, 4))
    end

    it 'recolours one and leaves the others' do
      before = options_of(status)

      open_form(status)
      input(row_of('resolved'), 'color')['value'] = '#111111'
      save(status)

      expect(options_of(status)).to eq(before.map { |option| option['value'] == 'resolved' ? option.merge('color' => '#111111') : option })
    end

    it 'ticks and clears a function of one and leaves the others' do
      before = options_of(status)

      open_form(status)
      box('closed', 'highlight_container')['checked'] = 'checked'
      box('new', 'is_new').remove_attribute('checked')
      save(status)

      expect(option(status, 'closed')['system_functions']).to eq(%w[is_closed highlight_container])
      expect(option(status, 'new')).to eq(before.first.except('system_functions'))
      expect(options_of(status)[1..2]).to eq(before[1..2])
    end

    it 'removes, renames, moves and adds in one save' do
      stored = options_of(status).index_by { |option| option['value'] }

      open_form(status)
      row_of('in_progress').remove
      rename('resolved', 'de' => 'Fertig', 'en' => 'Done')
      rows.first.add_previous_sibling(row_of('backlog'))
      add_option('de' => 'Wartet', 'en' => 'Waiting')
      save(status)

      expect(options_of(status)).to eq(
        [stored['backlog'], stored['new'],
         stored['resolved'].merge('labels' => { 'de' => 'Fertig', 'en' => 'Done' }), stored['closed'],
         { 'value' => 'Waiting', 'labels' => { 'de' => 'Wartet', 'en' => 'Waiting' }, 'color' => '#000000' }]
      )
    end
  end

  describe 'a refused save' do
    # Backlog and done contradict each other on one option: the model refuses the save.
    before do
      ActsAsTenant.with_tenant(organisation) do
        create(:ticket, project: project, creator: admin, custom_attributes: { 'status' => 'backlog' })
      end
      open_form(status)
      rename('backlog', 'de' => 'Ideen', 'en' => 'Ideas')
      box('backlog', 'is_closed')['checked'] = 'checked'
      add_option('de' => 'Wartet', 'en' => 'Waiting').at_css('input[value="highlight_container"]')['checked'] = 'checked'
      save(status)
      read_page
    end

    it 'names the option as the form does' do
      expect(response).to have_http_status(:unprocessable_content)
      expect(errors.join).to include("Option 'Ideen' kann nicht gleichzeitig Backlog und erledigt/geschlossen sein")
    end

    it 'shows what was typed, the added option without a key and without the way to merge it' do
      expect(rows.size).to eq(6)
      expect(row_of('backlog').css('input[type="text"]').map { |control| control['value'] }).to eq(%w[Ideen Ideas])
      expect(row_of('backlog').css('a[href*="merge_option"]').size).to eq(1)

      added = rows.last
      expect(input(added, 'value')['value'].to_s).to eq('')
      expect(added.css('input[type="text"]').map { |control| control['value'] }).to eq(%w[Wartet Waiting])
      expect(added.css('a')).to be_empty
    end

    it 'counts the tickets of a stored option, and none for the added one' do
      counts = rows.map { |row| row.at_css('.sf-meta-line')&.text.to_s[/\d+ Tickets?/] }

      expect(counts).to eq(['0 Tickets', '0 Tickets', '0 Tickets', '0 Tickets', '1 Ticket', nil])
      expect(rows.last.at_css('.sf-meta-functions')).to be_present
    end

    it 'saves once it is corrected, the added option under the name it has by then' do
      box('backlog', 'is_closed').remove_attribute('checked')
      input(rows.last, 'labels][en')['value'] = 'On hold'
      save(status)

      expect(response).to have_http_status(:redirect)
      expect(option(status, 'backlog')['labels']).to eq('de' => 'Ideen', 'en' => 'Ideas')
      expect(options_of(status).last).to include('value' => 'On hold', 'labels' => { 'de' => 'Wartet', 'en' => 'On hold' })
    end
  end

  describe 'merging an option into another' do
    it 'names both as the form does' do
      get merge_option_organisation_project_ticket_attribute_definition_path(organisation, project, status, source_value: 'in_progress')

      question = Nokogiri::HTML(response.body).at_css('main')
      expect(question.css('select[name="target_value"] option').drop(1).map { |target| [target['value'], target.text] })
        .to eq([%w[new Neu], %w[resolved Erledigt], %w[closed Geschlossen], %w[backlog Backlog]])
      expect(question.text).to include('In Bearbeitung')
      expect(question.text).not_to include('in_progress')

      patch execute_merge_organisation_project_ticket_attribute_definition_path(organisation, project, status),
            params: { source_value: 'in_progress', target_value: 'resolved' }

      expect(flash[:notice]).to start_with('Option "In Bearbeitung" wurde in "Erledigt" zusammengeführt.')
      expect(options_of(status).pluck('value')).to eq(%w[new resolved closed backlog])
    end
  end

  describe 'an option somebody removed while the form was open' do
    it 'is added again under its key, so its tickets have it back' do
      open_form(status)
      status.update!(options: { 'allowed_values' => options_of(status).reject { |option| option['value'] == 'resolved' } })
      save(status)

      expect(options_of(status).map { |option| option['value'] }).to eq(%w[new in_progress resolved closed backlog])
      expect(option(status, 'resolved')).to include('labels' => { 'de' => 'Erledigt', 'en' => 'Resolved' },
                                                    'system_functions' => ['is_completed'])
    end

    # The row still names the first key. Under the other one its tickets would not have it back.
    it 'is added again under its key also when another option has its names by now' do
      names = { 'de' => 'A', 'en' => 'A' }
      field = select_field({ 'allowed_values' => [{ 'value' => 'a', 'labels' => names }] })
      open_form(field)
      field.update!(options: { 'allowed_values' => [{ 'value' => 'b', 'labels' => names }] })
      save(field)

      expect(options_of(field).map { |option| option['value'] }).to eq(%w[a])
    end
  end

  # The form as it was until 2026-12-27: three lists, paired by position, the key as the only text
  # of an option. A page opened before an update still sends it.
  describe 'a form opened before the options had rows of their own' do
    def send_lists(options, colors: [], functions: {})
      patch organisation_project_ticket_attribute_definition_path(organisation, project, status),
            params: { ticket_attribute_definition: { field_type: 'select', width: 'half', options: options,
                                                     option_colors: colors, option_system_functions: functions } }
    end

    let(:functions) do
      { '0' => ['is_new'], '1' => ['is_in_progress'], '2' => ['is_completed'], '3' => ['is_closed'], '4' => ['is_backlog'] }
    end

    it 'keeps the names of the options it sends back' do
      before = status.options.deep_dup

      send_lists(before['allowed_values'].pluck('value'), colors: before['allowed_values'].pluck('color'), functions: functions)

      expect(response).to have_http_status(:redirect)
      expect(status.reload.options).to eq(before)
    end

    it 'adds a text that is no key as an option of that name' do
      before = options_of(status)

      send_lists(before.pluck('value') + ['', 'Wartet'], colors: before.pluck('color') + %w[#000000 #a855f7], functions: functions)

      expect(options_of(status)).to eq(before + [{ 'value' => 'Wartet', 'labels' => { 'de' => 'Wartet', 'en' => 'Wartet' },
                                                   'color' => '#a855f7' }])
    end

    # The form sends a list; a text in its place once raised (500).
    it 'takes a single function sent as a text, and ignores functions of no option' do
      send_lists(%w[new closed], functions: { '1' => 'highlight_container', '7' => ['is_new'] })

      expect(response).to have_http_status(:redirect)
      expect(options_of(status).map { |option| option.values_at('value', 'system_functions') })
        .to eq([['new', nil], ['closed', ['highlight_container']]])
    end
  end

  describe 'a request no form sends' do
    def send_rows(sent)
      patch organisation_project_ticket_attribute_definition_path(organisation, project, status),
            params: { ticket_attribute_definition: { field_type: 'select', option_rows: sent } }
    end

    # What is no row is left out, like a row somebody removed.
    {
      'the rows as a text' => 'x',
      'the rows as a list of texts' => %w[x y],
      'a row as a text' => { '0' => 'x' },
      'rows under words' => { 'first' => { 'value' => 'new' } }
    }.each do |name, sent|
      it "finds no option in #{name}" do
        send_rows(sent)

        expect(response).to have_http_status(:redirect)
        expect(status.reload.options).to eq({})
      end
    end

    # What is no name is none, so the option keeps the ones it has.
    {
      'names as a text' => { 'labels' => 'x' },
      'names of names' => { 'labels' => { 'de' => { 'x' => 'y' }, 'en' => ['z'] } },
      'functions as a text' => { 'system_functions' => 'is_new' }
    }.each do |name, sent|
      it "keeps the names of an option sent with #{name}" do
        stored = option(status, 'new')

        send_rows('0' => sent.merge('value' => 'new'))

        expect(response).to have_http_status(:redirect)
        expect(options_of(status)).to eq([stored.except('system_functions')])
      end
    end

    it 'takes a row whose key is no text for an added one' do
      send_rows('0' => { 'value' => ['new'], 'labels' => { 'de' => 'Eingang' } })

      expect(options_of(status)).to eq([{ 'value' => 'Eingang', 'labels' => { 'de' => 'Eingang', 'en' => 'Eingang' },
                                          'color' => '#000000' }])
    end

    it 'stores a function once, and an empty one not at all' do
      send_rows('0' => { 'value' => 'closed', 'system_functions' => ['', 'is_closed', 'is_closed', 'highlight_container'] })

      expect(option(status, 'closed')['system_functions']).to eq(%w[is_closed highlight_container])
    end

    it 'takes the rows as a list too, and leaves what a row does not name' do
      before = options_of(status)

      patch organisation_project_ticket_attribute_definition_path(organisation, project, status),
            params: { ticket_attribute_definition: { field_type: 'select', option_rows: [
              { value: 'closed', labels: { en: 'Shut' }, system_functions: ['is_closed'] },
              { value: 'new', system_functions: ['is_new'] }
            ] } }.to_json, headers: { 'CONTENT_TYPE' => 'application/json' }

      expect(options_of(status)).to eq([before[3].merge('labels' => { 'de' => 'Geschlossen', 'en' => 'Shut' }), before[0]])
    end
  end
end
