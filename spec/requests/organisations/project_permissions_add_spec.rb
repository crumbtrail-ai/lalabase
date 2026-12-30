# frozen_string_literal: true

require 'rails_helper'

# What: what a person has once they are put on a project with the buttons of the Team tab,
#       "Hinzufügen" and "Explizit setzen".
# Why:  Until 30 December 2026 the tab said "Standard" for the time tracking of a new member who
#       could record nothing before somebody saved their time rights once. And "Explizit setzen"
#       after "Sperre aufheben" brought the block back and reported a success.
# How:  Each example sends the form the tab draws, not parameters of its own, and compares what
#       the tab says with what the rules allow.
# Type: Request spec.
RSpec.describe 'Putting a person on a project', :ci_guard, type: :request do
  let(:organisation) { create(:organisation) }
  let(:project) { in_org { create(:project, organisation: organisation) } }
  let(:tab) { organisation_project_project_permissions_path(organisation, project) }
  let(:plain_role) { in_org { create(:role, organisation: organisation, title: 'mitarbeit') } }
  let(:reader_role) do
    in_org do
      create(:role, organisation: organisation, title: 'liest_tickets').tap do |role|
        create(:project_read_permission, role: role, area: 'tickets')
      end
    end
  end
  let(:guest_role) { in_org { create(:role, organisation: organisation, title: 'kunde', billable: false) } }

  before { sign_in member_with(in_org { create(:admin_role, organisation: organisation) }, name: 'Ada') }

  def in_org(&)
    ActsAsTenant.with_tenant(organisation, &)
  end

  def member_with(role, name: 'Rolf')
    create(:user, first_name: name, last_name: 'Testperson').tap do |user|
      in_org { create(:membership, user: user, organisation: organisation, role: role, active: true) }
    end
  end

  def words(key)
    I18n.t("views.organisations.project_permissions.#{key}")
  end

  # The table row of a person, or their line among the people who can be added.
  def line_of(person)
    get tab
    Nokogiri::HTML(response.body).css('tr, li').find { |line| line.text.include?(person.full_name) }
  end

  # Presses a button of that line: sends its form as the page drew it.
  def press(button, person)
    form = line_of(person).css('form').find { |candidate| candidate.text.include?(words(button)) }
    raise "no button #{words(button)} for #{person.full_name}" unless form

    post form['action'], params: form.css('input[type="hidden"]').to_h { |field| [field['name'], field['value']] }
    follow_redirect!
    expect(response).to have_http_status(:ok)
  end

  def time_cell(person)
    line_of(person).css('td').find { |cell| cell.text.include?(words('areas.time_sessions')) }.text
  end

  def records_time?(person)
    in_org { TimeSessionPolicy.new(User.find(person.id), TimeSession.new(project: project, creator: person)).create? }
  end

  def sees_time(person)
    in_org { TimeSessions::ViewingScope.call(user: User.find(person.id), project: project).tier }
  end

  def reads?(person, area)
    in_org { AccessCheck::ProjectAccessService.new(User.find(person.id), Project.find(project.id)).can?(:read, area) }
  end

  describe 'the time rights' do
    it 'lets a new member record their own time at once and see nobody else\'s' do
      person = member_with(plain_role)
      press('index.add', person)

      expect(records_time?(person)).to be(true)
      expect(sees_time(person)).to eq(:own)
      expect(time_cell(person)).to include(words('time.standard'))
    end

    it 'gives the same to somebody who was on the project through their role alone' do
      person = member_with(reader_role)
      expect(records_time?(person)).to be(false)
      press('member_row.make_explicit', person)

      expect(records_time?(person)).to be(true)
      expect(time_cell(person)).to include(words('time.standard'))
    end

    it 'starts over with the standard when somebody comes back, not with the wider rights of before' do
      person = member_with(plain_role)
      in_org { create(:time_session_permission, user: person, project: project, can_view_all: true) }
      press('member_row.remove', person)
      expect(sees_time(person)).to eq(:none)
      press('index.add', person)

      expect(sees_time(person)).to eq(:own)
      expect(records_time?(person)).to be(true)
    end

    # A row from before the time rights ended with the membership (27 September 2026).
    it 'does not bring back time rights that were left over' do
      person = member_with(plain_role)
      in_org { create(:time_session_permission, user: person, project: project, can_view_all: true, project_member: false) }
      press('index.add', person)

      expect(sees_time(person)).to eq(:own)
    end

    it 'gives a guest none, and the tab says so' do
      person = member_with(guest_role)
      press('index.add', person)

      expect(records_time?(person)).to be(false)
      expect(sees_time(person)).to eq(:none)
      expect(time_cell(person)).to include(words('levels.no_access'))
      expect(time_cell(person)).not_to include(words('time.standard'))
    end

    it 'lets a guest record time once somebody saves the rights behind the gear' do
      person = member_with(guest_role)
      press('index.add', person)
      permission = in_org { ProjectPermission.find_by!(user: person, project: project) }
      patch update_time_sessions_settings_organisation_project_project_permission_path(organisation, project, permission),
            params: { time_session_permission: { can_create_own: '1' } }

      expect(records_time?(person)).to be(true)
      expect(time_cell(person)).to include(words('time.standard'))
    end
  end

  describe 'the tab for a member whose time rights were never saved' do
    let(:person) { member_with(plain_role) }
    let!(:permission) { in_org { create(:project_permission, user: person, project: project, tickets_access: 'read_write') } }
    let(:settings) do
      get time_sessions_settings_organisation_project_project_permission_path(organisation, project, permission)
      Nokogiri::HTML(response.body).at_css('form.neo-form')
    end

    it 'says "Kein Zugriff", because the person can record nothing' do
      expect(records_time?(person)).to be(false)
      expect(time_cell(person)).to include(words('levels.no_access'))
    end

    it 'offers the standard behind the gear and says that nothing is saved yet' do
      ticked = settings.css('input[type="checkbox"][checked]').map { |box| box['name'][/can_\w+/] }

      expect(ticked).to match_array(%w[can_create_own can_view_own can_edit_own can_delete_own])
      expect(settings.text).to include(words('time_sessions_settings.not_saved'))
    end

    it 'names the rights in force once they are saved' do
      in_org { create(:time_session_permission, user: person, project: project, can_view_all: true) }

      expect(settings.text).to include(I18n.t('models.time_session_permission.labels.view_all'))
      expect(settings.text).not_to include(words('time_sessions_settings.not_saved'))
    end

    it 'says "Kein Zugriff" where every right was taken away' do
      in_org { create(:time_session_permission, :no_access, user: person, project: project) }

      expect(settings.css('.bg-yellow-50').text).to include(words('levels.no_access'))
    end
  end

  describe 'a write that does not go through' do
    def add(person)
      post tab, params: { project_permission: { user_id: person.id } }
    end

    # Two people look at the same tab, and both press the button.
    it 'draws the tab as it stands when the person is on the project already' do
      person = member_with(plain_role)
      in_org { create(:time_session_permission, user: person, project: project, can_view_all: true) }
      add(person)

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include(person.full_name)
      expect(sees_time(person)).to eq(:all)
    end

    # As in production: an unexpected error comes back with its own text, which is not for the page.
    it 'says that nothing was saved, and nothing is' do
      original = Rails.application.config.x.actors.reraise_unexpected
      Rails.application.config.x.actors.reraise_unexpected = false
      allow(Projects::DefaultSmartFolderService).to receive(:new).and_raise('words from the inside')
      person = member_with(plain_role)
      add(person)

      expect(response).to redirect_to(tab)
      expect(flash[:alert]).to eq(I18n.t('flash.project_permissions.update_failed'))
      expect(in_org { ProjectPermission.where(user: person, project: project) }).to be_empty
    ensure
      Rails.application.config.x.actors.reraise_unexpected = original
    end
  end

  describe 'the levels' do
    it 'keeps what the role allows when rights are set after a block was lifted' do
      person = member_with(reader_role)
      press('member_row.remove', person)
      expect(line_of(person).text).to include(words('member_row.blocked'))
      press('member_row.unblock', person)
      press('member_row.make_explicit', person)

      expect(reads?(person, :tickets)).to be(true)
      expect(line_of(person).text).not_to include(words('member_row.blocked'))
      expect(line_of(person).text).to include(words('member_row.source_direct'))
    end

    it 'keeps what the role allows, not the levels from an earlier time on the project' do
      person = member_with(reader_role)
      in_org do
        create(:project_permission, user: person, project: project, notes_access: 'read_write')
          .update!(deleted_at: 1.day.ago)
      end
      press('member_row.make_explicit', person)

      expect(reads?(person, :tickets)).to be(true)
      expect(reads?(person, :notes)).to be(false)
    end

    it 'gives somebody who is added again the levels they had' do
      person = member_with(plain_role)
      in_org { create(:project_permission, user: person, project: project, notes_access: 'read_write') }
      press('member_row.remove', person)
      expect(reads?(person, :notes)).to be(false)
      press('index.add', person)

      expect(reads?(person, :notes)).to be(true)
    end

    it 'gives a new member no level at all' do
      person = member_with(plain_role)
      press('index.add', person)

      expect(in_org { ProjectPermission.find_by!(user: person, project: project) }.grants_nothing?).to be(true)
    end
  end
end
