# frozen_string_literal: true

require 'rails_helper'

# The ONE owner of "put this person on this project", the counterpart of
# Actors::RevokeProjectMember. The buttons of the Team tab are asked in
# spec/requests/organisations/project_permissions_add_spec.rb.
RSpec.describe Actors::AddProjectMember, :ci_guard, type: :service do
  let(:organisation) { create(:organisation) }

  before { ActsAsTenant.current_tenant = organisation }
  after  { ActsAsTenant.current_tenant = nil }

  let(:project) { create(:project, organisation: organisation) }
  let(:manager) { member_in(create(:admin_role, organisation: organisation)) }
  let(:person) { member_in(create(:role, organisation: organisation, title: 'mitarbeit')) }
  let(:guest) { member_in(create(:role, organisation: organisation, title: 'kunde', billable: false)) }

  def member_in(role)
    create(:user).tap { |user| create(:membership, user: user, organisation: organisation, role: role, active: true) }
  end

  def add(user, **levels)
    described_class.call(project: project, user: user, current_user: manager, levels: levels)
  end

  # Was on the project with these levels, and is not any more.
  def left_with(user, **levels)
    create(:project_permission, user: user, project: project, **levels).update!(deleted_at: 1.day.ago)
  end

  def row_of(user)
    ProjectPermission.find_by(user: user, project: project)
  end

  # What the policies read: only a row behind a live membership counts.
  def time_rights_of(user)
    TimeSessionPermission.backed_by_project_access.find_by(user: user, project: project)
                         &.attributes&.select { |name, granted| name.start_with?('can_') && granted }&.keys
  end

  let(:own_time) { %w[can_create_own can_view_own can_edit_own can_delete_own] }

  describe 'the row' do
    it 'puts a person on the project with the levels it is given' do
      result = add(person, tickets_access: 'read_write', notes_access: 'read_only')

      expect(result).to be_success
      expect(result.resource).to eq(row_of(person))
      expect(row_of(person).levels.reject { |_column, level| level == 'no_access' })
        .to eq(tickets_access: 'read_write', notes_access: 'read_only')
    end

    it 'brings the row of an earlier time back instead of writing a second one' do
      left_with(person, notes_access: 'read_write')
      actor = described_class.new(project: project, user: person, current_user: manager)

      expect(actor.call).to be_success
      expect(actor).to be_restored
      expect(ProjectPermission.unscoped.where(user: person, project: project).count).to eq(1)
      expect(row_of(person).notes_access).to eq('read_write')
    end

    it 'does not call a new row restored' do
      actor = described_class.new(project: project, user: person, current_user: manager)
      actor.call

      expect(actor).not_to be_restored
    end

    it 'takes the levels it is given over the earlier ones, area by area' do
      left_with(person, tickets_access: 'no_access', notes_access: 'read_write', documents_access: 'read_only')
      add(person, tickets_access: 'read_only', notes_access: 'no_access')

      expect(row_of(person)).to have_attributes(tickets_access: 'read_only', notes_access: 'no_access',
                                                documents_access: 'read_only')
    end

    it 'refuses somebody who is on the project already and leaves their rights alone' do
      create(:project_permission, user: person, project: project, tickets_access: 'read_only')
      create(:time_session_permission, user: person, project: project, can_view_all: true)

      result = add(person, tickets_access: 'read_write')

      expect(result).not_to be_success
      expect(result.code).to eq(:validation_failed)
      expect(row_of(person).tickets_access).to eq('read_only')
      expect(time_rights_of(person)).to match_array(own_time + %w[can_view_all])
    end
  end

  # What the actor counts on: the database holds one row for a person and a project, archived
  # rows included, also when two people press the button at once and both validations pass.
  describe 'the database behind it' do
    it 'refuses a second row for the project, beside an archived one too' do
      left_with(person)
      second = ProjectPermission.new(user: person, project: project)

      expect { second.save!(validate: false) }.to raise_error(ActiveRecord::RecordNotUnique)
    end

    it 'refuses a second row of time rights' do
      add(person)
      second = TimeSessionPermission.new(user: person, project: project)

      expect { second.save!(validate: false) }.to raise_error(ActiveRecord::RecordNotUnique)
    end
  end

  describe 'the time rights' do
    it 'starts a member with their own time' do
      add(person)

      expect(time_rights_of(person)).to match_array(own_time)
    end

    it 'starts a member without a role the same way, nobody calls them a guest' do
      person.memberships.find_by!(organisation: organisation).update_columns(role_id: nil)
      add(person)

      expect(time_rights_of(person)).to match_array(own_time)
    end

    it 'starts a guest without any' do
      add(guest, tickets_access: 'read_only')

      expect(time_rights_of(guest)).to be_nil
    end

    # Nothing but the project's organisation decides who is a guest.
    it 'does not ask the roles of another organisation' do
      elsewhere = create(:organisation)
      role = ActsAsTenant.with_tenant(elsewhere) { create(:role, organisation: elsewhere, title: 'kunde', billable: false) }
      create(:membership, user: person, organisation: elsewhere, role: role, active: true)
      add(person)

      expect(time_rights_of(person)).to match_array(own_time)
    end

    # Rows from before the time rights ended with the membership (27 September 2026).
    it 'clears what is left from an earlier time, for a member and for a guest' do
      [person, guest].each do |user|
        create(:time_session_permission, user: user, project: project, can_view_all: true, project_member: false)
      end
      add(person)
      add(guest)

      expect(time_rights_of(person)).to match_array(own_time)
      expect(TimeSessionPermission.where(user: guest)).to be_empty
    end
  end

  it 'leaves the time rights of everybody else and of every other project alone' do
    colleague = member_in(create(:role, organisation: organisation, title: 'team'))
    other_project = create(:project, organisation: organisation)
    kept = [create(:time_session_permission, user: colleague, project: project, can_view_all: true),
            create(:time_session_permission, user: person, project: other_project, can_view_all: true)]
    add(person)

    expect(TimeSessionPermission.where(id: kept.map(&:id)).pluck(:can_view_all)).to eq([true, true])
  end

  describe 'what else begins with the membership' do
    it 'names the person, their levels and who added them in the activities' do
      expect { add(person, tickets_access: 'read_write') }.to change(UserActivity, :count).by(1)

      granted = UserActivity.order(:created_at).last
      expect(granted).to have_attributes(user_id: person.id, action: 'project_access_granted', trackable_id: project.id)
      expect(granted.metadata).to include('granted_by_id' => manager.id)

      added = Activity.where(trackable: project).order(:created_at).last
      expect(added).to have_attributes(action: 'member_added', secondary_id: person.id, actor_id: manager.id)
      expect(added.parameters).to include('tickets_access' => 'read_write', 'notes_access' => 'no_access')
    end

    it 'gives the person their folder of assigned tickets, once' do
      add(person)
      row_of(person).update!(deleted_at: Time.current)
      add(person)

      expect(project.smart_folders.where(user: person).count).to eq(1)
    end

    it 'lets the person follow the project again when they come back' do
      left_with(person)
      NotificationSubscription.where(user: person).delete_all
      add(person)

      expect(NotificationSubscription.where(user: person, subscribable: project)).to exist
    end
  end

  it 'writes everything or nothing' do
    left_with(person, notes_access: 'read_write')
    folders = instance_double(Projects::DefaultSmartFolderService)
    allow(Projects::DefaultSmartFolderService).to receive(:new).and_return(folders)
    allow(folders).to receive(:create_my_tasks_for).and_raise(ActiveRecord::RecordInvalid.new(SmartFolder.new))

    expect(add(person)).not_to be_success
    expect(row_of(person)).to be_nil
    expect(TimeSessionPermission.where(user: person)).to be_empty
    expect(UserActivity.where(user: person, action: 'project_access_granted')).to be_empty
  end
end
