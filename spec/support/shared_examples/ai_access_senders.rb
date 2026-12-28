# frozen_string_literal: true

# Who else can send a request to a door of the AI access. The signed token of a form proves
# what was shown, never who sends it, so each door is asked for all of them
# (ai_task_tiers_spec, ai_task_models_spec, ai_search_access_spec).
module AiAccessSenders
  # Description => the kind #ai_access_person takes; nil is nobody at all.
  REFUSED = { 'a member without admin rights' => :member, 'an admin of another organisation' => :foreign_admin,
              'an admin who was deactivated' => :former_admin, 'somebody who is not signed in' => nil }.freeze

  # @param kind [Symbol] :admin or one of REFUSED
  def ai_access_person(kind, organisation)
    home = kind == :foreign_admin ? create(:organisation) : organisation
    create(:user).tap do |user|
      ActsAsTenant.with_tenant(home) do
        role = kind == :member ? create(:role, organisation: home) : Role.find_or_create_account_admin(home)
        create(:membership, organisation: home, user:, role:, active: kind != :former_admin)
      end
    end
  end
end
