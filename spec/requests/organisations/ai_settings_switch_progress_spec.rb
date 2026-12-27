# frozen_string_literal: true

# What: GET /ai_settings, the progress notice for a switch already underway (KI-Pakete
#   P4c, plan E1).
# Type: Request spec.
# Why (philosophy): P4b opened the card doors, so from the first customer switch on
#   this page is the only place that says what a paid, hours-long re-embedding is
#   doing. These examples assert the STATEMENTS, not the markup: that a paused run
#   says paused, and that a pointer-less org is not told its content stays findable when
#   it does not.
# Contract: the notice appears only while a switch is pending and names the state. What
#   the page says about the package in force stands in ai_settings_packages_spec.

require 'rails_helper'

RSpec.describe 'Organisations::AiSettings switch progress (P4c)', type: :request do
  let(:organisation) { create(:organisation) }
  let(:admin) { create(:user) }
  let(:admin_role) { ActsAsTenant.with_tenant(organisation) { create(:admin_role, organisation: organisation) } }

  let!(:admin_membership) do
    ActsAsTenant.with_tenant(organisation) do
      create(:membership, user: admin, organisation: organisation, role: admin_role, active: true)
    end
  end

  # The org's own lane. Without a resolvable one the switch guard fails closed and
  # the catalogue renders every card as blocked — see the P4b dialog spec.
  let!(:system_credential) do
    create(:ai_credential, provider: 'openai', active: true, enabled: true)
  end

  def progress_t(key)
    I18n.t("views.organisations.ai_settings.packages.progress.#{key}")
  end

  # A staged switch underway: the org stands on a package searching through the
  # system credential, its pointer on another triple, and the package choice names
  # that source and this destination (a pointer alone is no switch).
  def point_at_other_space
    package = create(:ai_package, jurisdiction: 'self_hosted', embedding_credential: system_credential,
                                  embedding_model: 'text-embedding-3-small', embedding_dims: 1536)
    ActsAsTenant.with_tenant(organisation) do
      space = create(:embedding_space, organisation: organisation, ai_credential_id: system_credential.id,
                                       embedding_model: 'text-embedding-3-large', embedding_dims: 3072)
      organisation.update!(ai_package: package, active_embedding_space: space)
      parameters = Lalabase::Llm::Factory.embedding_transition_parameters(organisation, package: package)
      create(:activity, trackable: organisation, organisation: organisation,
                        action: AiProtocolActions::PACKAGE_SELECTED,
                        parameters: parameters.merge(embedding_lane_moved: true, to_package_id: package.id))
    end
  end

  def corpus
    ActsAsTenant.with_tenant(organisation) do
      create(:code_symbol, organisation: organisation, signature: 'a' * 40)
    end
  end

  before { sign_in admin }

  describe 'the progress notice' do
    it 'is absent for an organisation with no switch underway' do
      space = ActsAsTenant.with_tenant(organisation) { create(:embedding_space, organisation: organisation) }
      organisation.update_column(:active_embedding_space_id, space.id)

      get organisation_ai_settings_path(organisation)

      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include('data-switch-progress')
    end

    it 'names the running rebuild and promises only what the old index can keep' do
      corpus
      point_at_other_space

      get organisation_ai_settings_path(organisation)

      expect(response.body).to include('data-switch-progress="building"')
      expect(response.body).to include(progress_t('building_title'))
      expect(response.body).to include(
        I18n.t('views.organisations.ai_settings.packages.progress.building_body',
               remaining: 1, total: 1, percent: 0)
      )
      # Every state that reaches the notice has a resolved pointer, so the old space
      # keeps serving and this sentence is true throughout.
      expect(response.body).to include(progress_t('search_kept'))
    end

    # The correction of P4c's own blocker 1. An org with no pointer has reads and
    # writes on the SAME space — its search works perfectly — so the notice must not
    # appear at all. It did, for every such org, with a warning triangle and a "please
    # contact your administrator". With the production pointer count at zero that
    # would have been every organisation on the platform after the next deploy.
    it 'stays silent for an organisation with no pointer instead of warning it' do
      corpus

      get organisation_ai_settings_path(organisation)

      expect(response).to have_http_status(:ok)
      expect(organisation.reload.active_embedding_space_id).to be_nil
      expect(response.body).not_to include('data-switch-progress')
    end

    # A frozen number with no explanation is the failure mode here: the customer
    # reloads, nothing moves, and nothing on the page says the run is waiting for
    # next month's budget rather than being slow.
    it 'says a metered run is paused rather than showing a stalled bar' do
      corpus
      point_at_other_space
      system_credential.update!(included_in_quota: true)
      organisation.update!(ai_quota_credits_override: 0, ai_quota_buffer_override: 0)

      get organisation_ai_settings_path(organisation)

      expect(response.body).to include('data-switch-progress="paused"')
      expect(response.body).to include(progress_t('paused_title'))
      expect(response.body).not_to include(progress_t('building_title'))
    end
  end
end
