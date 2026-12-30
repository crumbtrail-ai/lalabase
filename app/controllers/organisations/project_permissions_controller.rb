# frozen_string_literal: true

class Organisations::ProjectPermissionsController < Organisations::BaseController
  include ProjectController

  skip_before_action :authorize_project_access!
  before_action :authorize_project_permissions
  # Every action but the two that show the tab is about one person.
  before_action :load_member, :authorize_member, except: %i[index info]

  # ProjectPermissions are authorized via the project (authorize @project),
  # therefore no separate policy scope is necessary
  skip_after_action :verify_policy_scoped, only: [:index]
  skip_after_action :verify_authorized

  def index
    load_members
  end

  # "Hinzufügen" names a person only, "Explizit setzen" sends the level of every
  # area as well. What begins with the membership is Actors::AddProjectMember's.
  def create
    actor = Actors::AddProjectMember.new(project: @project, user: @member, current_user: current_user,
                                         levels: project_permission_params.except(:user_id))
    result = actor.call

    if result.success?
      warn_if_guest_ceiling_exceeded(@member)
      redirect_to permissions_index_path,
                  notice: t("flash.project_permissions.#{actor.restored? ? 'restored' : 'created'}")
    elsif result.code == :validation_failed
      load_members
      render :index, status: :unprocessable_content
    else
      redirect_to permissions_index_path, alert: t('flash.project_permissions.update_failed')
    end
  end

  def update
    # Access levels only: the row's user is fixed once it exists. ProjectPermission
    # is not tenant-bound, so a user_id here could hand the row to anyone.
    if @project_permission.update(project_permission_params.except(:user_id))
      track_permission_changes(@project_permission)
      redirect_to permissions_index_path, notice: t('flash.project_permissions.updated')
    else
      # Inline radios can only submit valid enum values, so a validation failure here is
      # near-impossible; fall back to the list with an alert rather than a dead edit page.
      redirect_to permissions_index_path, alert: t('flash.project_permissions.update_failed')
    end
  end

  # "Take this person off the project." The mechanism (drop the grant, or block it
  # because a role right would take over) belongs to the actor, NOT here and not
  # to the view: picking it in the caller is exactly how the button came to report
  # success while changing nothing.
  #
  # Keyed by user_id, because a member who is on the project through their role
  # alone has no permission row to address.
  #
  # No warn_if_guest_ceiling_exceeded call here (unlike #create): revoking
  # project access can only shrink a user's guest project count, never create a
  # new Guest-Ceiling violation.
  def revoke
    actor = Actors::RevokeProjectMember.new(project: @project, user: @member, current_user: current_user)
    result = actor.call

    if result.success?
      redirect_to permissions_index_path,
                  notice: t("flash.project_permissions.#{actor.mechanism == :block ? 'blocked' : 'deleted'}")
    else
      redirect_to permissions_index_path, alert: result.errors.first
    end
  end

  # Drops the explicit grant and nothing else, and ONLY when that grant gives
  # nothing. A row that gives nothing can never be the removal path: dropping it
  # can only hand back what the role allows. A row that gives something, dropped
  # here, is exactly the bug this controller was fixed for, because the role right
  # takes over on the next render while the flash reports success. Who leaves a
  # project and how is Actors::RevokeProjectMember's call, reached via #revoke.
  #
  # In practice this is the "lift the block" path: the only caller is the
  # MemberRowComponent's unblock button.
  def destroy
    return refuse_destroy unless @project_permission.grants_nothing?

    # Only a role right behind the row makes this a block being lifted; without
    # one the person simply had a grant that gave nothing and now has no row.
    lifting_a_block = AccessCheck::RoleProjectRightsService
                      .grants_any_project_right?(@member, current_organisation)

    @project_permission.update!(deleted_at: Time.current)

    # The trail has to match the direction of travel: lifting a block HANDS ACCESS
    # BACK, so recording a revoke there would read as the opposite of what happened.
    if lifting_a_block
      @member.track_project_access_grant(@project, granted_by: current_user)
      @project.track_member_added(@member, @project_permission.levels)
    else
      @member.track_project_access_revoke(@project, revoked_by: current_user)
      @project.track_member_removed(@member)
    end

    redirect_to permissions_index_path,
                notice: t("flash.project_permissions.#{lifting_a_block ? 'block_lifted' : 'deleted'}")
  end

  def time_sessions_settings
    load_time_session_context
  end

  def update_time_sessions_settings
    load_time_session_context

    if @time_permission.update(time_permission_params)
      redirect_to permissions_index_path, notice: t('flash.project_permissions.time_sessions_updated')
    else
      render :time_sessions_settings
    end
  end

  def info
    @organisation = current_organisation
  end

  private

  # #destroy's refusal. Private on purpose: a public method on a controller is an
  # action, and this is a branch of #destroy, not an endpoint of its own.
  def refuse_destroy
    redirect_to permissions_index_path, alert: t('flash.project_permissions.use_revoke_instead')
  end

  # Resolves the project's effective roster (members + add-candidates with provenance)
  # and partitions it. The candidate-set + resolver logic lives in ProjectTeamMembers so
  # this page and the dashboard "TEAM" widget can never drift on who counts as a member.
  # Shared by #index and #create's failure render.
  def load_members
    team = AccessCheck::ProjectTeamMembers.new(project: @project, current_user: current_user)
    # #on_roster owns "who belongs in the table" (access holders plus blocked
    # members, because a block that becomes invisible can never be lifted). #all is
    # memoised, so both reads resolve the roster once.
    @members = team.on_roster
    @candidates = team.all - @members
    @can_manage_members = ProjectPolicy.new(current_user, @project).area_access?(:members, :write)
  end

  def authorize_project_permissions
    policy = ProjectPolicy.new(current_user, @project)

    if action_name == 'index'
      unless policy.area_access?(:members, :read)
        flash[:alert] = t('flash.project_permissions.no_view_permission')
        redirect_to organisation_project_path(current_organisation, @project)
      end
    elsif action_name == 'info'
      unless policy.show?
        flash[:alert] = t('flash.project_permissions.no_view_permission')
        redirect_to organisation_project_path(current_organisation, @project)
      end
    else
      unless policy.area_access?(:members, :write)
        flash[:alert] = t('flash.project_permissions.no_manage_permission')
        redirect_to organisation_project_path(current_organisation, @project)
      end
    end
  end

  # The person a request is about, and their row where the address names one.
  #
  # Org-scoped by id: adding an org member to a project is a members:write
  # action, not a data leak. R3's fix is the grid *display* scoping (assignable_users),
  # which stops enumerating foreign-project identities. Whether non-admins may add *any*
  # org member vs. only visible ones is a separate product decision.
  def load_member
    case action_name
    when 'create' then @member = current_organisation.users.find(project_permission_params[:user_id])
    when 'revoke' then @member = current_organisation.users.find(params[:user_id])
    else
      @project_permission = @project.project_permissions.find(params[:id])
      @member = @project_permission.user
    end
  end

  # Nobody changes their own row, an account admin included. The tab shows no
  # button there, and the actions hold to the same rule.
  def authorize_member
    return if ProjectPolicy.new(current_user, @project).manage_member?(@member)

    redirect_to permissions_index_path, alert: t('flash.project_permissions.own_row')
  end

  def track_permission_changes(permission)
    changes = permission.previous_changes.slice(
      'tickets_access', 'notes_access', 'documents_access', 'chats_access', 'documentation_access',
      'meetings_access'
    )
    return if changes.empty?

    @project.track_permission_changed(permission.user, changes.symbolize_keys)
  end

  def load_time_session_context
    @user = @member
    @time_permission = @member.time_session_permission_for(@project)
    @organisation = current_organisation
  end

  def permissions_index_path
    organisation_project_project_permissions_path(current_organisation, @project)
  end

  def project_permission_params
    params.require(:project_permission).permit(
      :user_id,
      :tickets_access,
      :notes_access,
      :chats_access,
      :documents_access,
      :members_access,
      :documentation_access,
      :meetings_access
    )
  end

  def time_permission_params
    params.require(:time_session_permission).permit(
      :can_create_own, :can_view_own, :can_edit_own, :can_delete_own,
      :can_view_all, :can_edit_all, :can_delete_all
    )
  end
end
