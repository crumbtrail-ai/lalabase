# frozen_string_literal: true

require 'rails_helper'

# What: The page behind "Informationen zu Projektrechten", at the end of a project's Team tab,
#       says what the tab shows and what the rights do.
# Why:  Until 30 December 2026 it said that a right on the project always beats the role, that a
#       person without any level leaves the table and that no overview of all projects exists,
#       and it explained a mark and an icon the tab no longer had. Its examples asked for the
#       status alone.
# How:  The first part reads the page in both languages against the names the Team tab uses. The
#       second part pins what the application does behind the sentences.
#       ⚠️ Not everything pinned there is wanted. Red in the second part does not say that a
#       change is wrong, it says that a sentence of the page has become untrue: correct it in
#       views.organisations.project_permissions.info, in both languages, with the change.
# Type: Request spec.
RSpec.describe 'The page about the project rights', :ci_guard, type: :request do
  let(:organisation) { create(:organisation) }
  let(:project) { in_org { create(:project, organisation: organisation, name: 'Relaunch', description: 'Neue Website') } }
  let(:role) { in_org { create(:role, organisation: organisation, title: 'mitarbeit') } }
  let(:admin) { member_with(in_org { create(:admin_role, organisation: organisation) }) }
  let(:person) { member_with(role) }

  def in_org(&)
    ActsAsTenant.with_tenant(organisation, &)
  end

  def member_with(role)
    create(:user).tap { |user| in_org { create(:membership, user: user, organisation: organisation, role: role, active: true) } }
  end

  describe 'names what the Team tab names' do
    let(:areas) { ProjectPermission.access_areas }
    let(:levels) { Organisations::Team::AccessCellComponent::LEVELS }
    let(:page) { Nokogiri::HTML(response.body) }

    def words(node)
      node.text.squish
    end

    # Every text of the page in one language, as { "faq.lock.answer" => "…" }.
    def texts(locale, tree = I18n.t('views.organisations.project_permissions.info', locale: locale), trail = [])
      tree.each_with_object({}) do |(key, value), found|
        path = [*trail, key]
        value.is_a?(Hash) ? found.merge!(texts(locale, value, path)) : found[path.join('.')] = value
      end
    end

    # What the buttons, marks and columns of the tab are called, read from the tab itself: one
    # person with rights on the project, one through the role, one blocked, one who can be added.
    def names_on_the_tab(locale)
      reading = in_org { create(:role, organisation: organisation, title: 'lesend') }
      in_org { create(:permission, role: reading, category: 'projects', action: 'read_access_tickets_all_projects', allowed: true) }
      direct = member_with(role)
      via_role = member_with(reading)
      grant = in_org { create(:project_permission, user: direct, project: project, tickets_access: 'read_only') }
      in_org { create(:time_session_permission, user: direct, project: project) }
      in_org { create(:project_permission, user: member_with(reading), project: project) }
      member_with(role)

      settings = time_sessions_settings_organisation_project_project_permission_path(organisation, project, grant)
      tab = opened(organisation_project_project_permissions_path(organisation, project), locale)
      row_of = ->(user) { tab.css('tbody tr').find { |row| row.to_s.include?(user.id) } }

      { time_settings: tab.at_css("a[href='#{settings}']")['title'],
        add_member: words(tab.at_css('[data-controller="member-picker"] summary')).delete_suffix(' (1)') }
        .merge(levels_and_columns(tab), marks_and_buttons(tab), sources(tab, row_of.call(direct), row_of.call(via_role)))
    end

    def opened(path, locale)
      get path, params: { locale: locale }
      Nokogiri::HTML(response.body)
    end

    def levels_and_columns(tab)
      legend = tab.css('details').find { |details| details.at_css('.bi-lock-fill') }
      pills = legend.css('.bi + span:not(.sr-only)').map { |pill| words(pill) }
      columns = [:person, *areas, :time, :actions].zip(tab.css('th').map { |head| words(head) }).to_h

      levels.map(&:to_sym).zip(pills).to_h.merge(team: columns[:members], **columns.slice(:chats, :time))
    end

    def marks_and_buttons(tab)
      buttons = { make_explicit: 'pencil-square', remove: 'trash', unblock: 'unlock' }
      buttons.transform_values { |icon| tab.at_css("button[title] .bi-#{icon}").parent['title'] }
             .merge(blocked: words(tab.at_css('tbody .bi-slash-circle').parent))
    end

    def sources(tab, direct, via_role)
      admin = tab.css('tbody tr').find { |row| row.css('button').empty? }
      line = ->(row) { words(row.at_css('td > div:last-child')) }

      { source_admin: line.call(admin), source_direct: line.call(direct),
        source_role: line.call(via_role).sub('lesend', '…'), standard: words(direct.at_css('.bi-clock').parent) }
    end

    # These four stand on other pages, so any words count for them here.
    def elsewhere
      %i[access_overview management members delete_tickets]
    end

    def filled(text, names)
      Regexp.new(Regexp.escape(text).gsub(/%\\\{(\w+)\\\}/) do
        name = Regexp.last_match(1).to_sym
        elsewhere.include?(name) ? '.+?' : Regexp.escape(names.fetch(name))
      end)
    end

    { de: '„', en: '“' }.each do |locale, opening_quote|
      context "when read in #{locale}" do
        let(:tab) { ->(key) { I18n.t("views.organisations.project_permissions.#{key}", locale: locale) } }

        before do
          sign_in admin
          get info_organisation_project_project_permissions_path(organisation, project, locale: locale)
        end

        it 'leads from the contents to every section, under the words of its heading' do
          links = page.css('nav a[href^="#"]').map { |link| [link['href'].delete_prefix('#'), words(link)] }
          sections = page.css('section[id]').map { |section| [section['id'], words(section.at_css('h2'))] }

          expect(links).to eq(sections)
          expect(sections.map(&:first))
            .to eq(%w[overview access-levels areas time-sessions removing who-can-change faq])
        end

        it 'explains every area of the tab, in the order of its columns' do
          expect(page.css('#areas h3').map { |heading| words(heading) })
            .to eq(areas.map { |area| tab.call("areas.#{area}") })
        end

        it 'explains the levels with the words of the tab' do
          expect(page.css('#access-levels dt').map { |term| words(term) })
            .to eq(levels.map { |level| tab.call("levels.#{level}") })
        end

        it 'lists every right for time tracking' do
          rights = TimeSessionPermission.column_names.grep(/\Acan_/).map { |column| column.delete_prefix('can_') }

          expect(page.css('#time-sessions li').map { |item| words(item) })
            .to match_array(rights.map { |right| I18n.t("models.time_session_permission.labels.#{right}", locale: locale) })
        end

        it 'knows the overview of all projects' do
          expect(words(page.at_css('#faq')))
            .to include(I18n.t('views.organisations.access_matrix.index.title', locale: locale))
        end

        it 'shows every text, with the names the tab shows' do
          shown = words(page)
          names = names_on_the_tab(locale)

          missing = texts(locale).reject { |_key, text| shown.match?(filled(text, names)) }
          expect(missing).to be_empty
        end

        # Read in the source: a missing name stands escaped inside its sentence, not as an element,
        # and one that comes through I18n itself is the bare "Translation missing: ...".
        it 'misses no text and no name' do
          expect(response.body).not_to match(/translation[ _]missing/i)
        end
      end

      # A name of the interface that is typed into a text stays when the button changes.
      # That is how this page came to explain "(modifiziert)" for months.
      it "quotes no name of the interface that is typed by hand in #{locale}" do
        typed = texts(locale).select { |_key, text| text.match?(/#{opening_quote}(?!%\{)/) || text.include?('"') }

        expect(typed).to be_empty
      end
    end
  end

  describe 'says what the application does' do
    def grant(**levels)
      in_org { create(:project_permission, user: person, project: project, **levels) }
    end

    def role_right(action, category: 'projects')
      in_org { create(:permission, role: role, category: category, action: action, allowed: true) }
    end

    def may?(action, area)
      in_org { AccessCheck::ProjectAccessService.new(User.find(person.id), project).can?(action, area) }
    end

    def may_delete(*models)
      user = User.find(person.id)
      in_org do
        models.map { |model| Pundit.policy!(user, model.new(project: project, organisation: organisation)).destroy? }
      end
    end

    def books_time?
      in_org { TimeSessionPolicy.new(User.find(person.id), TimeSession.new(project: project, creator: person)).create? }
    end

    def row_on_the_tab
      in_org do
        AccessCheck::ProjectTeamMembers.new(project: Project.find(project.id), current_user: admin)
                                       .on_roster.find { |member| member.user == person }
      end
    end

    def offered_to?(viewer)
      sign_in viewer
      get organisation_project_project_permissions_path(organisation, project)
      expect(response).to have_http_status(:ok)
      Nokogiri::HTML(response.body).css(%([data-controller="member-picker"] input[value="#{person.id}"])).any?
    end

    # The assistant answers from the code of the repositories the scope returns
    # (Lalabase::Tools::Scope#code_project_ids).
    def may_repositories
      user = User.find(person.id)
      in_org do
        policy = ProjectRepositoryPolicy.new(user, project)
        { see: policy.index?, ask: Pundit.policy_scope!(user, ProjectRepository).exists?,
          connect: policy.create?, disconnect: policy.destroy? }
      end
    end

    def add_person
      post organisation_project_project_permissions_path(organisation, project),
           params: { project_permission: { user_id: person.id } }
    end

    def save_time_rights
      permission = in_org { ProjectPermission.find_by!(user: person, project: project) }
      patch update_time_sessions_settings_organisation_project_project_permission_path(organisation, project, permission),
            params: { time_session_permission: { can_create_own: '1' } }
    end

    def remove_person
      delete revoke_organisation_project_project_permissions_path(organisation, project, user_id: person.id)
    end

    # overview.rule, overview.example
    it 'lets the higher right of role and project apply, and "no access" on the project before the role' do
      role_right('write_access_tickets_all_projects')
      permission = grant(tickets_access: 'read_only')
      expect(may?(:write, :tickets)).to be(true)

      permission.update!(tickets_access: 'no_access')
      expect(may?(:read, :tickets)).to be(false)
    end

    # access_levels.read_write
    it 'lets "write" delete notes, files and meetings, and a ticket only with the right of the role' do
      grant(tickets_access: 'read_write', notes_access: 'read_write', documents_access: 'read_write',
            meetings_access: 'read_write')
      expect(may_delete(Note, Document, Meeting, Ticket)).to eq([true, true, true, false])

      role_right('delete_tickets', category: 'tickets')
      expect(may_delete(Ticket)).to eq([true])
    end

    # areas.chats, areas.documentation
    it 'opens the repositories with "write" on the documentation, whatever the chats say' do
      in_org { create(:project_repository, project: project) }
      permission = grant(documentation_access: 'read_only')
      expect(may_repositories.values).to all(be(false))

      permission.update!(documentation_access: 'read_write')
      expect(may_repositories.values).to all(be(true))

      permission.update!(documentation_access: 'no_access', chats_access: 'read_only')
      expect(may_repositories).to eq(see: true, ask: true, connect: false, disconnect: false)

      permission.update!(chats_access: 'read_write')
      expect(may_repositories.values).to all(be(true))
    end

    # time_sessions.new_members
    it 'lets a new member record time at once' do
      sign_in admin
      add_person

      expect(row_on_the_tab.time.status).to eq(:standard)
      expect(books_time?).to be(true)
    end

    # time_sessions.new_members
    it 'lets a guest record time only after somebody gave them the right' do
      in_org { role.update!(billable: false) }
      sign_in admin
      add_person
      expect(row_on_the_tab.time.status).to eq(:none)
      expect(books_time?).to be(false)

      save_time_rights
      expect(books_time?).to be(true)
    end

    # time_sessions.intro. The role editor offers this right, and it has no effect:
    # spec/policies/project_policy_spec.rb names the mismatch behind it.
    it 'gives nobody a right for time tracking through the role' do
      role_right('write_access_time_tracking_all_projects')

      expect(books_time?).to be(false)
    end

    # removing.plain_text
    it 'gives a person who is added again the earlier levels, and the time rights of a new member' do
      grant(tickets_access: 'read_write', notes_access: 'read_only')
      in_org { create(:time_session_permission, user: person, project: project, can_view_all: true) }
      sign_in admin
      remove_person
      expect(row_on_the_tab).to be_nil
      expect(books_time?).to be(false)

      add_person
      expect(may?(:write, :tickets)).to be(true)
      expect(may?(:read, :notes)).to be(true)
      expect(row_on_the_tab.time.status).to eq(:standard)
    end

    # removing.plain_text. Whom a manager may see: ProjectAccessService.users_visible_to.
    it 'offers a removed person to an account admin, and to a manager only through another project' do
      manager = member_with(in_org { create(:role, organisation: organisation, title: 'leitung') })
      other = in_org { create(:project, organisation: organisation) }
      in_org do
        create(:project_permission, user: manager, project: project, members_access: 'read_write', tickets_access: 'read_only')
        create(:project_permission, user: manager, project: other, tickets_access: 'read_only')
      end
      grant(tickets_access: 'read_only')
      sign_in admin
      remove_person
      expect(offered_to?(admin)).to be(true)

      shared = in_org { create(:project_permission, user: person, project: other, notes_access: 'read_write') }
      expect(offered_to?(manager)).to be(false)
      shared.update!(tickets_access: 'read_only')
      expect(offered_to?(manager)).to be(true)
    end

    # removing.blocked_text. ProjectPolicy#show? lets a role pass that has a right to read all
    # projects, and not one that only has rights to write, though these include reading.
    # app/controllers/concerns/projects_listing.rb notes the first as an open point.
    { 'read_access_tickets_all_projects' => true, 'write_access_tickets_all_projects' => false }.each do |action, shown|
      it "#{shown ? 'still shows' : 'does not show'} the project to a person blocked against #{action}" do
        role_right(action)
        sign_in admin
        remove_person
        expect(row_on_the_tab).to be_blocked

        sign_in person
        get organisation_project_path(organisation, project)
        expect(response).to have_http_status(shown ? :ok : :found)
        follow_redirect! unless shown
        expect(response).to have_http_status(:ok)
        expect(['Relaunch', 'Neue Website'].map { |text| response.body.include?(text) }).to all(be(shown))
      end
    end

    # removing.blocked_text
    it 'gives back what the role allows once a block is lifted, and none of the earlier levels' do
      role_right('read_access_tickets_all_projects')
      permission = grant(tickets_access: 'read_write', notes_access: 'read_write')
      sign_in admin
      remove_person
      expect(may?(:read, :tickets)).to be(false)

      delete organisation_project_project_permission_path(organisation, project, permission)
      expect(may?(:read, :tickets)).to be(true)
      expect(may?(:write, :tickets)).to be(false)
      expect(may?(:read, :notes)).to be(false)
    end

    # removing.blocked_text. Closing every area by hand keeps the time rights, lifting the block
    # that made ends them.
    it 'ends the time rights that were left once a block is lifted' do
      role_right('read_access_tickets_all_projects')
      permission = grant
      in_org { create(:time_session_permission, user: person, project: project) }
      expect(books_time?).to be(true)

      sign_in admin
      delete organisation_project_project_permission_path(organisation, project, permission)
      expect(may?(:read, :tickets)).to be(true)
      expect(books_time?).to be(false)
      expect(TimeSessionPermission.where(user: person, project: project)).to be_empty
    end

    # faq.every_area_closed
    it 'keeps a person without any level in the table, with the time rights' do
      grant
      in_org { create(:time_session_permission, user: person, project: project) }

      expect(row_on_the_tab.cells.values.map(&:level).uniq).to eq(['no_access'])
      expect(books_time?).to be(true)
    end

    # faq.every_area_closed
    it 'offers no "remove" once every area is closed against a right of the role, but the time rights' do
      role_right('read_access_tickets_all_projects')
      permission = grant(tickets_access: 'read_only')
      in_org { create(:time_session_permission, user: person, project: project) }
      sign_in admin
      remove = %(form[action="#{revoke_organisation_project_project_permissions_path(organisation, project, user_id: person.id)}"])
      gear = %(a[href="#{time_sessions_settings_organisation_project_project_permission_path(organisation, project, permission)}"])

      get organisation_project_project_permissions_path(organisation, project)
      expect(Nokogiri::HTML(response.body).css(remove, gear).size).to eq(2)

      permission.update!(tickets_access: 'no_access')
      get organisation_project_project_permissions_path(organisation, project)
      tab = Nokogiri::HTML(response.body)
      expect(tab.css(remove)).to be_empty
      expect(tab.css(gear)).to be_one
      expect(books_time?).to be(true)

      patch update_time_sessions_settings_organisation_project_project_permission_path(organisation, project, permission),
            params: { time_session_permission: { can_create_own: '0' } }
      expect(books_time?).to be(false)
      expect(row_on_the_tab).to be_blocked
    end

    # faq.every_area_closed. Only a right that opens an area counts.
    it 'blocks nobody whose role opens no area' do
      role_right('delete_tickets', category: 'tickets')
      grant
      expect(row_on_the_tab).not_to be_blocked

      sign_in admin
      remove_person
      expect(row_on_the_tab).to be_nil
    end

    # faq.role_change
    it 'applies the rights of a new role at once and keeps the rights on the project' do
      permission = grant(notes_access: 'read_only', tickets_access: 'no_access')
      writing = in_org { create(:role, organisation: organisation, title: 'schreibend') }
      in_org do
        %w[tickets notes].each do |area|
          create(:permission, role: writing, category: 'projects', action: "write_access_#{area}_all_projects", allowed: true)
        end
        person.memberships.find_by!(organisation: organisation).update!(role: writing)
      end

      expect(may?(:write, :notes)).to be(true)
      expect(may?(:read, :tickets)).to be(false)
      expect(permission.reload).to have_attributes(notes_access: 'read_only', tickets_access: 'no_access')
    end

    # faq.recorded_time
    it 'keeps the recorded time of a person who is removed' do
      grant(tickets_access: 'read_only')
      recorded = in_org { create(:time_session, project: project, creator: person) }
      sign_in admin
      remove_person

      expect(row_on_the_tab).to be_nil
      expect(in_org { TimeSession.exists?(id: recorded.id, creator_id: person.id, project_id: project.id) }).to be(true)
    end
  end
end
