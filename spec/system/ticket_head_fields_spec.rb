# frozen_string_literal: true

require 'rails_helper'

# The fields in the head of an open ticket in a real browser (issue #536): somebody who never
# opened a setting sees and changes the status and the due date there, beside the list and on a
# phone, and the dialog "Customize detail view" stores a list of fields only once one was switched.
#
# Who may change what, and what shows in which project:
# spec/requests/organisations/ticket_head_fields_spec.rb. What the two scripts send and measure:
# spec/javascript/controllers/{detail_settings_modal,inline_status}_controller.test.js.
RSpec.describe 'Fields in the ticket head', type: :system do
  let(:organisation) { create(:organisation) }
  let(:user) { create(:user) }
  let(:project) { create(:project, organisation: organisation) }
  let(:values) { { 'status' => 'new', 'priority' => 'high', 'due_date' => '2099-12-31' } }
  let(:ticket) { create(:ticket, project: project, creator: user, title: 'Kopf mit Status', custom_attributes: values) }

  before do
    Prosopite.pause
    ActsAsTenant.current_tenant = organisation
    create(:membership, user: user, organisation: organisation, role: create(:admin_role, organisation: organisation))
    Projects::DefaultAttributeService.new(project).call
    sign_in user
  end

  after do
    ActsAsTenant.current_tenant = nil
    Prosopite.resume
  end

  def head_button(label)
    find(%(#ticket-header button[data-inline-status-target="badge"][title="#{label}"]))
  end

  def open_menu(label)
    head_button(label).click
    find('#ticket-header [data-inline-status-target="menu"]')
  end

  def wait_for_head
    wait_for_stimulus('#ticket-header [data-controller="inline-status"]', 'inline-status')
  end

  # Opens the menus one after the other and says how far each stands out of `area`, in pixels.
  def standing_out_of(area, *labels)
    labels.index_with do |label|
      out = open_menu(label).evaluate_script(<<~JS, area)
        ((menu, area) => Math.max(area.left - menu.left, menu.right - area.right, 0))(
          this.getBoundingClientRect(), document.querySelector(arguments[0]).getBoundingClientRect())
      JS
      head_button(label).click
      expect(page).to have_no_css('#ticket-header [data-inline-status-target="menu"]')
      out
    end
  end

  describe 'beside the list' do
    before do
      page.current_window.resize_to(1280, 900)
      visit organisation_project_tickets_path(organisation, project, ticket_id: ticket.id)
      wait_for_head
    end

    it 'changes the status where it stands, without a setting' do
      open_menu('Status').click_button('In Bearbeitung')

      expect(page).to have_css('#ticket-header button[title="Status"]', text: 'In Bearbeitung')
      expect(ticket.reload.get_custom_attribute('status')).to eq('in_progress')
      expect(ViewConfiguration.count).to eq(0)
    end

    it 'changes the due date where it stands' do
      menu = open_menu('Fälligkeit')
      menu.find('input[type="date"]').set(Date.new(2099, 1, 15))
      menu.click_button('Fertig')

      expect(page).to have_css('#ticket-header .ticket-due-badge', text: '15.01.2099')
      expect(ticket.reload.due_on).to eq(Date.new(2099, 1, 15))
    end

    it 'has one menu open at a time, the one of the people included' do
      open_menu('Status')
      open_menu('Priorität')
      expect(page).to have_css('#ticket-header [data-inline-status-target="menu"]', count: 1)

      find('#ticket-header button[data-inline-assignees-target="badge"]').click
      expect(page).to have_css('#ticket-header [data-inline-assignees-target="menu"]')
      expect(page).to have_no_css('#ticket-header [data-inline-status-target="menu"]')

      open_menu('Status')
      expect(page).to have_no_css('#ticket-header [data-inline-assignees-target="menu"]')
    end

    # A browser shows an empty input for it, and "Fertig" sends what the input holds.
    context 'with a stored due date that is no day' do
      before do
        ticket.update_columns(custom_attributes: values.merge('due_date' => '31.12.2026'))
        visit organisation_project_tickets_path(organisation, project, ticket_id: ticket.id)
        wait_for_head
      end

      it 'keeps it when the menu is closed with "Fertig"' do
        open_menu('Fälligkeit').click_button('Fertig')

        expect(page).to have_no_css('#ticket-header [data-inline-status-target="menu"]')
        expect(head_button('Fälligkeit')).to have_text('31.12.2026')
        expect(ticket.reload.custom_attributes['due_date']).to eq('31.12.2026')
      end
    end

    # The longest of the default status names pushes the due date to the edge of the lane.
    context 'with a status that takes much room' do
      let(:values) { super().merge('status' => 'in_progress') }

      it 'opens every menu inside the lane, which would cut it off' do
        expect(standing_out_of('#ticket-header', 'Status', 'Priorität', 'Fälligkeit').values).to eq([0, 0, 0])
      end
    end

    # The dialog saves by itself after each switch and draws the page again when it closes.
    def in_dialog
      find('#ticket-header button[title="Weitere Aktionen"]').click
      click_button 'Einstellungen …'
      expect(page).to have_css('[data-detail-settings-modal-target="modal"]:not(.hidden)')
      yield find('[data-detail-settings-modal-target="modal"]')
      find('[data-detail-settings-modal-target="modal"] button[data-action="click->detail-settings-modal#close"]', match: :first).click
      expect(page).to have_no_css('[data-detail-settings-modal-target="modal"]:not(.hidden)')
    end

    # The radio itself is hidden, its label is the switch.
    def switch(dialog, name, value)
      dialog.find(%(input[name="#{name}"][value="#{value}"]), visible: :all).find(:xpath, './ancestor::label[1]').click
    end

    def stored(&)
      page.document.synchronize(Capybara.default_max_wait_time, errors: [Capybara::ExpectationNotMet]) do
        config = ViewConfiguration.find_by(user: user, project: project, view_type: 'tickets')
        raise Capybara::ExpectationNotMet, 'the dialog has not saved yet' unless config && yield(config)

        config
      end
    end

    it 'keeps the default through any other setting, and the order of the fields once one is switched' do
      in_dialog do |dialog|
        switch(dialog, 'detail_settings[action_bar]', 'collapsed')
        expect(stored { |config| config.detail_setting('action_bar') == 'collapsed' }.header_columns).to be_nil
      end
      expect(page).to have_css('#ticket-header button[title="Status"]')

      wait_for_head
      in_dialog do |dialog|
        switch(dialog, 'custom_field_display[custom_priority]', 'off')
        expect(stored(&:own_header_columns?).header_columns).to eq(%w[assignees custom_status custom_due_date tags])
      end
      expect(page).to have_no_css('#ticket-header button[title="Priorität"]')
      expect(page).to have_css('#ticket-header button[title="Status"]')
    end
  end

  describe 'on a phone' do
    before do
      page.driver.browser.execute_cdp('Emulation.setDeviceMetricsOverride', width: 390, height: 844, deviceScaleFactor: 1, mobile: true)
      visit organisation_project_tickets_path(organisation, project, viewport: 'mobile', ticket_id: ticket.id)
      expect(page).to have_css('.mobile-ticket-detail')
      wait_for_head
    end

    after { page.driver.browser.execute_cdp('Emulation.clearDeviceMetricsOverride') }

    it 'names the ticket by its number, and every menu opens inside the screen' do
      expect(find_by_id('ticket-header')).to have_text("##{ticket.number}")

      expect(standing_out_of('body', 'Status', 'Priorität', 'Fälligkeit').values).to eq([0, 0, 0])
      expect(page.evaluate_script('document.documentElement.scrollWidth <= window.innerWidth')).to be(true)
    end

    # With smaller letters an iPhone zooms into the page when a finger opens the field.
    it 'opens the due date in letters a phone does not zoom into' do
      expect(open_menu('Fälligkeit').find('input[type="date"]').style('font-size')).to eq('font-size' => '16px')
    end

    # What the issue reported: the comment form changed the status, and nothing on the page said so.
    it 'shows in the head what the comment form did to the status' do
      composer = "#new-post-composer-#{ticket.id}"
      expect(page).to have_css("#{composer} [data-collapse-target='button']:not(.hidden)", wait: 10)
      within(composer) { click_on 'Kommentar' }
      editor = "#{composer} lexxy-editor[name='post[content]'] .lexxy-editor__content"
      expect(page).to have_css("#{editor}:focus", wait: 10)
      find(editor).send_keys('Ist fertig')
      within(composer) do
        click_button I18n.t('views.organisations.posts.form.change_status')
        select 'Erledigt', from: 'ticket_status'
        find("button[type='submit']").click
      end

      expect(page).to have_css('#ticket-header button[title="Status"]', text: 'Erledigt', wait: 10)
      expect(ticket.reload.get_custom_attribute('status')).to eq('resolved')
    end
  end
end
