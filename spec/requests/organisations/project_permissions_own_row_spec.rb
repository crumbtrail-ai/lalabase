# frozen_string_literal: true

require 'rails_helper'

# What: nobody writes their own row on a project's Team tab, and every route of the tab says so.
# Why:  the tab offers no button in one's own row, and the page about the project rights says
#       that nobody can edit it. The routes hold to the same rule (ProjectPolicy#manage_member?).
# How:  one request per route, sent by the same person for their own row and for the row of a
#       colleague. The second shows that the first was refused for whose row it is.
# Type: Request spec. A route that is added to the controller needs its request in #send_request.
RSpec.describe "One's own row on the Team tab", :ci_guard, type: :request do
  row_routes = %w[create update revoke destroy time_sessions_settings update_time_sessions_settings]

  let(:organisation) { create(:organisation) }
  let(:project) { in_org { create(:project, organisation: organisation) } }
  let(:tab) { organisation_project_project_permissions_path(organisation, project) }
  let(:own_row) { I18n.t('flash.project_permissions.own_row') }

  def in_org(&)
    ActsAsTenant.with_tenant(organisation, &)
  end

  def member_with(role)
    create(:user).tap { |user| in_org { create(:membership, user: user, organisation: organisation, role: role, active: true) } }
  end

  def member(**levels)
    member_with(in_org { create(:role, organisation: organisation) }).tap { |user| put_on_project(user, **levels) }
  end

  def put_on_project(user, **levels)
    in_org do
      create(:project_permission, user: user, project: project, **levels)
      create(:time_session_permission, user: user, project: project)
    end
  end

  def row_of(user)
    in_org { ProjectPermission.find_by(user: user, project: project) }
  end

  # Everything the routes could change about a person on this project.
  def stored_rights(user)
    in_org do
      [ProjectPermission.unscoped, TimeSessionPermission].map do |rows|
        rows.where(user: user, project: project).map { |row| row.attributes.except('updated_at', 'last_accessed_at') }
      end
    end
  end

  def send_request(action, user)
    member_path = ->(name = nil) { url_for([name, organisation, project, row_of(user), { only_path: true }].compact) }
    every_level = ProjectPermission.access_areas.to_h { |area| ["#{area}_access", 'read_write'] }

    case action
    when 'create' then post tab, params: { project_permission: { user_id: user.id, **every_level } }
    when 'update' then patch member_path.call, params: { project_permission: every_level }
    when 'revoke' then delete revoke_organisation_project_project_permissions_path(organisation, project, user_id: user.id)
    when 'destroy' then delete member_path.call
    when 'time_sessions_settings' then get member_path.call(:time_sessions_settings)
    when 'update_time_sessions_settings'
      patch member_path.call(:update_time_sessions_settings), params: { time_session_permission: { can_view_all: '1' } }
    else raise ArgumentError, "no request for #{action}"
    end
  end

  # A colleague in the state in which the route does something.
  def colleague_for(action)
    case action
    when 'create' then member_with(in_org { create(:role, organisation: organisation) })
    when 'destroy' then member
    else member(tickets_access: 'read_only')
    end
  end

  shared_examples 'a manager of the team without a say in their own row' do
    before { sign_in manager }

    row_routes.each do |action|
      it "refuses #{action} for the own row and changes nothing" do
        expect { send_request(action, manager) }.not_to(change { stored_rights(manager) })

        expect(response).to redirect_to(tab)
        expect(flash[:alert]).to eq(own_row)
        expect(flash[:notice]).to be_nil
      end

      it "lets #{action} through for the row of a colleague" do
        send_request(action, colleague_for(action))

        expect(flash[:alert]).to be_nil
        expect(response).to(action == 'time_sessions_settings' ? have_http_status(:ok) : redirect_to(tab))
      end
    end
  end

  context 'with the level "write" in the area Team' do
    let(:manager) { member(members_access: 'read_write', tickets_access: 'read_only') }

    it_behaves_like 'a manager of the team without a say in their own row'
  end

  # An account admin keeps every right, whatever the row says. One rule for everybody all the same.
  context 'with the role of an account admin' do
    let(:manager) { member_with(in_org { create(:admin_role, organisation: organisation) }).tap { |user| put_on_project(user) } }

    it_behaves_like 'a manager of the team without a say in their own row'
  end

  it 'knows every route of the tab that names a person or a row' do
    routed = Rails.application.routes.routes.filter_map do |route|
      route.defaults[:action] if route.defaults[:controller] == 'organisations/project_permissions'
    end

    expect(routed.uniq - %w[index info]).to match_array(row_routes)
  end
end
