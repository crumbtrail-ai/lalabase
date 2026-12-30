# frozen_string_literal: true

# app/services/actors/add_project_member.rb
#
# Puts one person on one project: "Hinzufügen" and "Explizit setzen" on the Team
# tab, and the demo seeds. The counterpart of Actors::RevokeProjectMember: what
# ends with the membership there begins with it here.
#
#   the row      an archived row of this person comes back (the unique index
#                counts archived rows too), otherwise there is a new one. The
#                levels the caller sends apply. Where it sends none, a row that
#                comes back keeps the ones it had: "Hinzufügen" names a person
#                only, "Explizit setzen" sends the level of every area.
#   time rights  the standard, one's own time. Only a stored row counts
#                (TimeSessionPermission.backed_by_project_access), so without this
#                step a new member records nothing until somebody saves their
#                time rights. Always the standard, never what was stored before.
#
# A person whose role takes no seat (Membership.in_seatless_role: a guest, a
# customer) starts WITHOUT time rights: whether somebody from outside records time
# is a decision of its own, made behind the gear on the Team tab.
module Actors
  class AddProjectMember < BaseActor
    # levels: { tickets_access: 'read_only', ... }, any of ProjectPermission.access_areas
    def initialize(project:, user:, current_user:, levels: {})
      super()
      @project = project
      @user = user
      @current_user = current_user
      @levels = levels
      @permission = nil
      @restored = false
    end

    def record
      @permission
    end

    # Did a row from an earlier time on the project come back? For the caller's words.
    def restored?
      @restored
    end

    def perform
      place_on_project
      start_time_rights
      Projects::DefaultSmartFolderService.new(project).create_my_tasks_for(user)
      track
    end

    private

    attr_reader :project, :user, :levels

    # One save for everything: ProjectPermission#revived? reads the last one.
    def place_on_project
      archived = ProjectPermission.archived_for(project: project, user: user)
      @restored = archived.present?
      @permission = archived || project.project_permissions.new(user: user)
      @permission.assign_attributes(levels)
      @permission.deleted_at = nil
      @permission.save!
    end

    # Clears first: a row from before the time rights ended with the membership
    # (27 September 2026) may still be there, and it would count again now.
    def start_time_rights
      @permission.drop_time_session_permission
      @permission.grant_standard_time_rights unless guest?
    end

    def guest?
      Membership.in_seatless_role(project.organisation_id).exists?(user_id: user.id)
    end

    def track
      user.track_project_access_grant(project, granted_by: current_user)
      project.track_member_added(user, @permission.levels)
    end
  end
end
