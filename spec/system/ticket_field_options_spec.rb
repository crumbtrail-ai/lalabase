# frozen_string_literal: true

require 'rails_helper'

# What:  The options of a ticket field, edited in the browser: every option keeps what is its own.
# Type:  System spec with headless Chrome. It covers attribute_form_controller, which copies the
#        empty row for a new option and numbers it. What the server makes of the rows is
#        spec/requests/organisations/ticket_attribute_definition_options_spec.rb.
# Why:   All of a row is sent under its number. Until 2026-12-27 a new option got the count of the
#        rows as its number: after a removal that was the number of the last option, and the two
#        shared their functions.
RSpec.describe 'The options of a ticket field in the browser', type: :system do
  before { Prosopite.pause }
  after { Prosopite.resume }

  let(:organisation) { create(:organisation) }
  let(:user) { create(:user) }
  let!(:project) { ActsAsTenant.with_tenant(organisation) { create(:project, organisation: organisation) } }
  let(:status) { project.ticket_attribute_definitions.find_by!(name: 'status') }
  let(:save) { I18n.t('views.organisations.ticket_attribute_definitions.form.update') }

  before do
    ActsAsTenant.with_tenant(organisation) do
      create(:membership, user: user, organisation: organisation, role: create(:admin_role, organisation: organisation), active: true)
      Projects::DefaultAttributeService.new(project).call
    end
    login_as(user, scope: :user)
  end

  def open_form
    visit edit_organisation_project_ticket_attribute_definition_path(organisation, project, status)
    wait_for_stimulus('form[data-controller="attribute-form"]', 'attribute-form')
    expect(page).to have_button(save, disabled: true)
  end

  def row(name)
    find('.option-item') { |item| item.first('input[type="text"]').value == name }
  end

  def add_option(german, english)
    click_button I18n.t('views.organisations.ticket_attribute_definitions.form.add_option')
    fields = all('.option-item').last.all('input[type="text"]')
    fields.first.set(german)
    fields.last.set(english)
  end

  def save_form
    click_button save
    expect(page).to have_current_path(organisation_project_ticket_attribute_definitions_path(organisation, project))
  end

  def options
    status.reload.options['allowed_values']
  end

  it 'gives a new option a number of its own after another one was removed' do
    stored = options.index_by { |option| option['value'] }

    open_form
    find('[data-attribute-form-target="systemFunctionsToggle"]').click
    within(row('In Bearbeitung')) { click_button I18n.t('views.common.remove') }
    add_option('Wartet auf Kunde', 'Waiting for customer')
    # The functions are open for the options that are there, so they are for the new one.
    within(row('Wartet auf Kunde')) { check SystemFunctions::Registry.label_for('highlight_container') }
    save_form

    expect(options).to eq(
      stored.values_at('new', 'resolved', 'closed', 'backlog') +
      [{ 'value' => 'Waiting for customer', 'color' => '#000000', 'system_functions' => ['highlight_container'],
         'labels' => { 'de' => 'Wartet auf Kunde', 'en' => 'Waiting for customer' } }]
    )
  end

  it 'starts again from an empty list' do
    open_form
    options.size.times { first('.option-item').click_button I18n.t('views.common.remove') }
    expect(page).to have_no_css('.option-item')
    add_option('Offen', 'Open')
    save_form

    expect(options.map { |option| [option['value'], option['labels']] }).to eq([['Open', { 'de' => 'Offen', 'en' => 'Open' }]])
  end

  it 'saves the order of the list, with the names and functions where they belong' do
    stored = options.index_by { |option| option['value'] }

    open_form
    # What the drag library does with a row that is dropped: it moves the element.
    page.execute_script(<<~JS, row('Backlog'))
      arguments[0].parentElement.prepend(arguments[0])
      arguments[0].dispatchEvent(new Event('change', { bubbles: true }))
    JS
    save_form

    expect(options).to eq(stored.values_at('backlog', 'new', 'in_progress', 'resolved', 'closed'))
  end

  it 'renames an option, and its ticket shows the new name' do
    ticket = ActsAsTenant.with_tenant(organisation) do
      ViewConfiguration.create!(user: user, project: project, view_type: 'tickets',
                                table_columns: %w[number title], header_columns: %w[custom_status])
      create(:ticket, project: project, creator: user, custom_attributes: { 'status' => 'in_progress' })
    end

    open_form
    row('In Bearbeitung').first('input[type="text"]').set('In Arbeit')
    save_form
    expect(page).to have_text('In Arbeit')

    visit organisation_project_ticket_path(organisation, project, ticket)
    expect(page).to have_css('[data-inline-status-target="badge"]', text: 'In Arbeit')
    expect(ticket.reload.custom_attributes['status']).to eq('in_progress')
  end
end
