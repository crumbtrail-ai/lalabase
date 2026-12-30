# frozen_string_literal: true

# The page behind "Informationen zu Projektrechten" at the end of a project's Team tab
# (organisations/project_permissions/info). It explains that tab, so it says what stands there.
#
# Its texts type no name of the interface: they carry a placeholder, and the name comes from the
# key the interface takes it from. A renamed button is renamed here as well. Until 30 December
# 2026 the names were typed, and the page went on explaining levels, a mark and an icon the tab
# had lost. Guard: spec/requests/organisations/project_permissions_info_spec.rb.
module ProjectRightsInfoHelper
  PROJECT_RIGHTS_SCOPE = 'views.organisations.project_permissions'

  # The contents, in the order the sections stand in on the page.
  PROJECT_RIGHTS_SECTIONS = %w[overview access_levels areas time_sessions removing who_can_change faq].freeze

  PROJECT_RIGHTS_SOURCES = %w[admin role project].freeze

  PROJECT_RIGHTS_QUESTIONS = %w[lock source access_overview every_area_closed role_change copying recorded_time].freeze

  # The rights for time tracking, grouped as their settings group them. The words are the ones
  # those settings use for the current rights (models.time_session_permission.labels).
  PROJECT_RIGHTS_FOR_TIME = {
    'own' => %w[create_own view_own edit_own delete_own],
    'all' => %w[view_all edit_all delete_all]
  }.freeze

  # A text of the page. Every text may use every name below.
  def project_rights_info(key)
    t("#{PROJECT_RIGHTS_SCOPE}.info.#{key}", **project_rights_names)
  end

  def project_rights_info_section(key, &)
    tag.section(id: key.dasherize, class: 'mb-12') do
      safe_join([tag.h2(project_rights_info("sections.#{key}"), class: 'text-2xl font-bold mb-4'), capture(&)])
    end
  end

  private

  def project_rights_names
    @project_rights_names ||= {
      no_access: 'levels.no_access', read_only: 'levels.read_only', read_write: 'levels.read_write',
      team: 'areas.members', chats: 'areas.chats', time: 'areas.time_sessions',
      time_settings: 'time.settings', standard: 'time.standard', save: 'time_sessions_settings.save_permissions',
      add_member: 'index.add_member', make_explicit: 'member_row.make_explicit', remove: 'member_row.remove',
      unblock: 'member_row.unblock', blocked: 'member_row.blocked',
      source_admin: 'member_row.source_admin', source_direct: 'member_row.source_direct'
    }.transform_values { |key| t("#{PROJECT_RIGHTS_SCOPE}.#{key}") }.merge(
      source_role: t("#{PROJECT_RIGHTS_SCOPE}.member_row.source_role", role: '…'),
      access_overview: t('views.organisations.access_matrix.index.title'),
      management: t('navigation.management'), members: t('settings.members'),
      delete_tickets: permission_name('tickets', 'delete_tickets')
    )
  end
end
