# frozen_string_literal: true

require 'rails_helper'

# The fields in the head of an open ticket (issue #536). Nobody has to switch anything on: the
# status stands in every head of a project that has one, the priority and the due date where
# they are set. A list somebody chose in "Customize detail view" is left as it is.
#
# The rules of the list itself are in spec/models/view_configuration_spec.rb; here is what a
# person sees, and who may change it.
RSpec.describe 'Fields in the ticket head', :ci_guard, type: :request do
  let(:organisation) { create(:organisation) }
  let(:writer) { create(:user) }
  let(:reader) { create(:user) }
  let(:project) { create(:project, organisation: organisation) }
  let(:values) { { 'status' => 'new', 'priority' => 'high', 'due_date' => '2099-12-31' } }
  let(:ticket) { create(:ticket, project: project, creator: writer, custom_attributes: values) }
  let(:endpoint) { update_kanban_attribute_organisation_project_ticket_path(organisation, project, ticket) }
  let(:stream_headers) { { 'Accept' => 'text/vnd.turbo-stream.html' } }

  before do
    ActsAsTenant.current_tenant = organisation
    create(:membership, user: writer, organisation: organisation, role: create(:admin_role, organisation: organisation))
    create(:membership, user: reader, organisation: organisation, role: create(:role, organisation: organisation))
    create(:project_permission, user: reader, project: project, tickets_access: 'read_only')
  end

  # The three fields every new project gets.
  def provision_fields
    Projects::DefaultAttributeService.new(project).call
  end

  def field(name)
    project.ticket_attribute_definitions.find_by!(name: name)
  end

  def open_ticket(as:, **params)
    sign_in as
    get organisation_project_tickets_path(organisation, project), params: { ticket_id: ticket.id, **params }
    expect(response).to have_http_status(:ok)
  end

  def head
    Nokogiri::HTML(response.body).at_css('#ticket_display_frame #ticket-header')
  end

  # One field of the head, control or text, found by the name a pointer reads.
  def head_field(label)
    head.at_css(%([title="#{label}"]))
  end

  # The control of a field: the form names the field, the button beside it shows the value.
  def control(name)
    head.at_css(%([data-controller="inline-status"]:has(input[name="attribute_name"][value="#{name}"])))
  end

  def pill(name)
    control(name)&.at_css('button[data-inline-status-target="badge"]')
  end

  def menu_values(name)
    control(name).css('[data-inline-status-target="menu"] button').pluck('data-value')
  end

  def due_badge
    head.at_css('.ticket-due-badge')
  end

  # The head a change streams back, drawn into every open display of this ticket.
  def streamed_head
    Nokogiri::HTML.fragment(response.body).css('turbo-stream').find { |stream| stream['targets'].to_s.include?('#ticket-header') }
  end

  def streamed_pill(label)
    streamed_head.at_css(%(button[data-inline-status-target="badge"][title="#{label}"])).text.squish
  end

  describe 'somebody who never changed a setting' do
    before { provision_fields }

    it 'finds the status, the priority and the due date in the head, and can change them there' do
      open_ticket(as: writer)

      expect(pill('status').text.squish).to eq('Neu')
      expect(pill('priority').text.squish).to eq('Hoch')
      expect(pill('due_date').text.squish).to eq('31.12.2099')
      expect(control('due_date').at_css('input[type="date"][name="value"]')['value']).to eq('2099-12-31')
      expect(ViewConfiguration.count).to eq(0)
    end

    it 'finds the same in the head of a phone, with the number of the ticket' do
      open_ticket(as: writer, viewport: 'mobile')

      expect(response.body).to include('mobile-ticket-detail')
      expect(pill('status').text.squish).to eq('Neu')
      expect(pill('priority').text.squish).to eq('Hoch')
      expect(due_badge).to be_present
      number = head.xpath(".//*[normalize-space(text())='##{ticket.number}']").first
      expect(number).to be_present
      expect(number.ancestors.push(number).flat_map { |node| node['class'].to_s.split }).not_to include('hidden')
    end

    it 'reads them as text with read access alone' do
      open_ticket(as: reader)

      expect(head.css('[data-controller="inline-status"]')).to be_empty
      expect(head.css('form').pluck('action')).not_to include(endpoint)
      expect(head_field('Status').text.squish).to eq('Neu')
      expect(head_field('Priorität').text.squish).to eq('Hoch')
      expect(due_badge.text.squish).to eq('31.12.2099')
    end

    it 'cannot change the status with read access alone' do
      sign_in reader
      patch endpoint, params: { attribute_name: 'status', value: 'in_progress' }, headers: stream_headers

      expect(response).not_to have_http_status(:ok)
      expect(ticket.reload.get_custom_attribute('status')).to eq('new')
    end

    it 'gets the changed status back in the head' do
      sign_in writer
      patch endpoint, params: { attribute_name: 'status', value: 'in_progress' }, headers: stream_headers

      expect(response).to have_http_status(:ok)
      expect(streamed_pill('Status')).to eq('In Bearbeitung')
    end

    it 'gets the changed due date back in the head' do
      sign_in writer
      patch endpoint, params: { attribute_name: 'due_date', value: '2099-01-15' }, headers: stream_headers

      expect(response).to have_http_status(:ok)
      expect(ticket.reload.due_on).to eq(Date.new(2099, 1, 15))
      expect(streamed_head.at_css('.ticket-due-badge').text.squish).to eq('15.01.2099')
    end

    # The comment form changes the status as well. Until the head named it, nothing on the page did.
    it 'sees in the head what the comment form did to the status' do
      sign_in writer
      post organisation_project_ticket_posts_path(organisation, project, ticket),
           params: { post: { content: '<p>Erledigt.</p>' }, ticket_status: 'resolved' }, headers: stream_headers

      expect(response).to have_http_status(:ok)
      expect(ticket.reload.get_custom_attribute('status')).to eq('resolved')
      expect(streamed_pill('Status')).to eq('Erledigt')
    end

    # Rows from before the values were checked. Until the default named these fields, only
    # somebody who had switched them on met such a value.
    it 'shows a stored value nobody can read as it is' do
      ticket.update_columns(custom_attributes: { 'status' => ['new'], 'priority' => 3, 'due_date' => 'bald' })

      [writer, reader].each do |person|
        open_ticket(as: person)
        expect(head.text).to include('bald')
      end
    end

    # Past 128 characters Date.parse raises another error than for a short text, and it reads the
    # name of a weekday as a day of this week.
    ['Montag', 'sobald der Kunde zusagt, ' * 10].each do |stored|
      it "shows a stored text of #{stored.length} characters in the place of a date as it is" do
        ticket.update_columns(custom_attributes: values.merge('due_date' => stored))

        [writer, reader].each do |person|
          open_ticket(as: person)
          expect(head_field('Fälligkeit').text.squish).to eq(stored.squish)
        end
      end
    end

    # A browser empties a date input that holds no day. The input says so itself, so "Fertig" can
    # tell an untouched one (inline_status_controller).
    it 'hands the input of a date only a day' do
      ticket.update_columns(custom_attributes: values.merge('due_date' => '31.12.2026'))

      open_ticket(as: writer)

      expect(pill('due_date').text.squish).to eq('31.12.2026')
      expect(control('due_date').at_css('input[type="date"]')['value']).to be_nil
    end

    context 'with a ticket that has nothing set' do
      let(:values) { {} }

      before { ticket.update_columns(custom_attributes: {}) }

      it 'says that there is no status, and leaves the empty priority and due date out' do
        open_ticket(as: writer)

        expect(pill('status').text.squish).to eq('Kein Status')
        expect(control('priority')).to be_nil
        expect(due_badge).to be_nil
      end

      it 'says so to a reader as well' do
        open_ticket(as: reader)

        expect(head_field('Status').text.squish).to eq('Kein Status')
        expect(head_field('Priorität')).to be_nil
        expect(due_badge).to be_nil
      end
    end
  end

  describe 'a project with fields of its own' do
    def select_field(name, label, options)
      create(:ticket_attribute_definition, project: project, name: name, field_type: 'select',
                                           labels: { 'de' => label, 'en' => label },
                                           options: { 'allowed_values' => options })
    end

    it 'looks as before without the three fields' do
      select_field('area', 'Bereich', [{ 'value' => 'shop', 'labels' => { 'de' => 'Shop' } }])
      ticket.update_columns(custom_attributes: { 'area' => 'shop' })

      open_ticket(as: writer)

      expect(head.css('[data-controller="inline-status"]')).to be_empty
      expect(head_field('Bereich')).to be_nil
      expect(due_badge).to be_nil
    end

    # Found by what its options mean, as the list and the board find it, never by its name.
    it 'shows its status under whatever name it has' do
      select_field('phase', 'Phase', [{ 'value' => 'draft', 'labels' => { 'de' => 'Entwurf' },
                                        'system_functions' => [SystemFunctions::Registry::IS_OPEN] }])
      ticket.update_columns(custom_attributes: {})

      open_ticket(as: writer)

      expect(pill('phase')['title']).to eq('Phase')
      expect(pill('phase').text.squish).to eq('Kein Status')
    end

    # Any date field can be marked as the deadline of its project.
    it 'shows the date marked as its deadline under whatever name it has' do
      create(:ticket_attribute_definition, project: project, name: 'delivery', field_type: 'date',
                                           labels: { 'de' => 'Abgabe' }, options: { 'deadline' => true })
      ticket.update_columns(custom_attributes: { 'delivery' => '2099-03-04' })

      open_ticket(as: reader)

      expect(head_field('Abgabe').text.squish).to eq('04.03.2099')
      expect(head_field('Abgabe').at_css('.bi-calendar-event')).to be_present
    end
  end

  # The form of the ticket offers a field with a condition only where the condition holds.
  describe 'a field the project shows under a condition' do
    before do
      provision_fields
      condition = { 'attribute_equals' => { 'attribute' => 'status', 'value' => 'in_progress' } }
      field('priority').update!(visibility_rules: condition)
      field('due_date').update!(visibility_rules: condition)
    end

    it 'is left out where the condition does not hold, for everybody' do
      [writer, reader].each do |person|
        open_ticket(as: person)

        expect(head_field('Status')).to be_present
        expect(head_field('Priorität')).to be_nil
        expect(due_badge).to be_nil
      end
    end

    it 'comes with the status that meets the condition' do
      sign_in writer
      patch endpoint, params: { attribute_name: 'status', value: 'in_progress' }, headers: stream_headers

      expect(streamed_pill('Priorität')).to eq('Hoch')
      expect(streamed_head.at_css('.ticket-due-badge')).to be_present
    end
  end

  describe 'a list somebody chose' do
    before { provision_fields }

    def choose(*columns, **settings)
      create(:view_configuration, organisation: organisation, user: writer, project: project,
                                  header_columns: columns, detail_settings: settings.stringify_keys)
    end

    it 'shows what was chosen and nothing else' do
      choose('assignees', 'custom_priority')

      open_ticket(as: writer)

      expect(control('status')).to be_nil
      expect(due_badge).to be_nil
      expect(pill('priority').text.squish).to eq('Hoch')
    end

    it 'keeps the place of a chosen field that is empty, so it can be set there' do
      choose('assignees', 'custom_priority')
      ticket.update_columns(custom_attributes: { 'status' => 'new' })

      open_ticket(as: writer)

      expect(pill('priority').text.squish).to eq('–')
    end

    # A list outlives the fields it names.
    it 'shows the value of a chosen field the project has switched off, as text for everybody' do
      choose('custom_priority')
      field('priority').update!(active: false)

      open_ticket(as: writer)

      expect(control('priority')).to be_nil
      expect(head_field('Priority').text.squish).to eq('high')
    end

    # The dialog wrote "off" for every field that was not in the old default. The row that got the
    # new default back still carries it.
    it 'shows a field of the default in colour where the dialog had written "off"' do
      choose(custom_field_display: { 'custom_status' => 'off' }).update_columns(header_columns: nil)

      open_ticket(as: writer)

      expect(pill('status')['class']).to include('rounded-full')
      expect(pill('status')['class']).to include(TicketColorMap::SYSTEM_FUNCTION_BADGE_COLORS.fetch('is_new'))
      checked = head.css('input[name="custom_field_display[custom_status]"][checked]')
      expect(checked.pluck('value')).to eq(%w[colored])
    end
  end

  # "– Keine –" in the menu of a field: the form sends an empty value for it.
  describe 'taking a value away' do
    before do
      provision_fields
      sign_in writer
    end

    it 'clears a field that may be empty' do
      patch endpoint, params: { attribute_name: 'priority', value: '' }, headers: stream_headers

      expect(response).to have_http_status(:ok)
      expect(ticket.reload.get_custom_attribute('priority')).to be_nil
    end

    it 'clears the due date with an empty input' do
      patch endpoint, params: { attribute_name: 'due_date', value: '' }, headers: stream_headers

      expect(response).to have_http_status(:ok)
      expect(ticket.reload.due_on).to be_nil
      expect(streamed_head.at_css('.ticket-due-badge')).to be_nil
    end

    it 'does not clear a field the project requires' do
      patch endpoint, params: { attribute_name: 'status', value: '' }, headers: stream_headers

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body['code']).to eq('required')
      expect(ticket.reload.get_custom_attribute('status')).to eq('new')
    end

    # The browser refuses an empty required input, a page that was open before the rule does not.
    it 'does not clear a due date the project requires' do
      field('due_date').update!(validation_rules: { 'required' => true })

      patch endpoint, params: { attribute_name: 'due_date', value: '' }, headers: stream_headers

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body['code']).to eq('required')
      expect(ticket.reload.get_custom_attribute('due_date')).to eq('2099-12-31')
    end

    # Only an empty value is a clear. A blank one is a value the project does not know.
    it 'takes nothing away for a value of blanks' do
      patch endpoint, params: { attribute_name: 'priority', value: ' ' }, headers: stream_headers

      expect(response).to have_http_status(:unprocessable_content)
      expect(ticket.reload.get_custom_attribute('priority')).to eq('high')
    end

    it 'offers it only where it works' do
      open_ticket(as: writer)

      expect(menu_values('priority')).to start_with('')
      expect(menu_values('status')).to eq(field('status').ordered_value_keys)
    end

    # The form of a date asks its controller first (an untouched input is not sent), and the
    # browser keeps a required one from being emptied and a year from getting five digits.
    it 'wires the input of a date to its controller, and requires it where the project does' do
      date_input = -> { control('due_date').at_css('input[type="date"]') }

      open_ticket(as: writer)
      expect(control('due_date').at_css('form')['data-action']).to eq('submit->inline-status#submitDate')
      expect(control('priority').at_css('form')['data-action']).to be_nil
      expect(date_input.call['data-inline-status-target']).to eq('dateField')
      expect(date_input.call['max']).to eq('9999-12-31')
      expect(date_input.call['required']).to be_nil

      field('due_date').update!(validation_rules: { 'required' => true })
      open_ticket(as: writer)
      expect(date_input.call['required']).to be_present
    end
  end
end
