# frozen_string_literal: true

# What: GET /ai_settings, two things about the access in force: the progress notice
#   for a switch already underway (KI-Pakete P4c, plan E1), and that the page shows the
#   package in force whatever the catalogue would offer (E5).
# Type: Request spec.
# Why (philosophy): P4b opened the card doors, so from the first customer switch on
#   this page is the only place that says what a paid, hours-long re-embedding is
#   doing. These examples assert the STATEMENTS, not the markup — that a paused run
#   says paused, that a pointer-less org is not told its content stays findable when
#   it does not, and that an org sitting on a hidden or withdrawn package can still
#   see and (where allowed) operate it.
# Contract: the notice appears only while a switch is pending and names the state;
#   the page names the package in force and offers its tiers whether or not a filter
#   would show it; and a withdrawn package offers no tier, because
#   Actors::SelectAiPackage refuses every write on it.

require 'rails_helper'

RSpec.describe 'Organisations::AiSettings switch progress and the package in force (P4c)', type: :request do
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

  # Same derivation as the P4b dialog spec: the jurisdiction is validated against the
  # pair the CREDENTIALS produce, so a package that should be hidden by the strict
  # default filter has to be given credentials that actually place it outside the EU.
  def publish_package(name:, jurisdiction: 'eu_native')
    domicile_eu, region_eu = AiPackage::JURISDICTION_MATRIX.key(jurisdiction) || [false, false]
    credential = create(:ai_credential, region: region_eu ? 'eu' : 'us',
                                        company_domicile: domicile_eu ? 'eu' : 'non_eu')
    package = build(:ai_package, name: name, jurisdiction: jurisdiction, active: true,
                                 embedding_credential: credential,
                                 embedding_model: 'text-embedding-3-small', embedding_dims: 1536)
    AiPackageTier::KEYS.each_with_index do |key, index|
      package.tiers << build(:ai_package_tier, ai_package: package, key: key,
                                               label: AiPackageTier.default_label(key),
                                               chat_credential: credential, position: index)
    end
    package.save!
    package
  end

  def progress_t(key)
    I18n.t("views.organisations.ai_settings.packages.progress.#{key}")
  end

  def withdrawn_title
    I18n.t('views.organisations.ai_settings.packages.outside_grid.withdrawn_title')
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

  describe 'the package in force' do
    let(:doc) { Nokogiri::HTML(response.body) }
    let(:areas) { doc.css('#ai_areas select') }

    context 'when it does not meet the filters' do
      let!(:package) { publish_package(name: 'Weltweit', jurisdiction: 'non_eu') }

      before { organisation.update!(ai_package: package, ai_package_tier_key: 'fast') }

      it 'is named with its tiers on the access page' do
        get organisation_ai_settings_path(organisation)
        expect(doc.at_css('[data-current-access="package"] h3').text.squish).to eq('Weltweit')
        expect(areas.size).to eq(6)
        expect(areas.flat_map { |area| area.css('option').pluck('value') }.uniq).to match_array(AiPackageTier::KEYS)
        expect(response.body).not_to include(withdrawn_title)
      end

      it 'is greyed in the comparison like any other package, and still marked as current' do
        get providers_organisation_ai_settings_path(organisation)
        row = doc.at_css("[data-offer='#{package.id}']")
        expect(row['data-filtered']).to eq('true')
        expect(row.at_css('.ai-access__tag').text).to eq(I18n.t('ai_access.is_current'))
      end
    end

    context 'when the operator has withdrawn it' do
      let!(:package) { publish_package(name: 'Eingestellt') }

      before do
        organisation.update_column(:ai_package_id, package.id)
        package.update_column(:active, false)
      end

      # Actors::SelectAiPackage#resolve_package answers :package_not_published on
      # EVERY write, tier changes included, so a select here would offer choices
      # whose only outcome is a flash error.
      it 'is named with the way out, and offers no tier' do
        get organisation_ai_settings_path(organisation)

        current = doc.at_css('[data-current-access="package"]')
        expect(current.text.squish).to include('Eingestellt', withdrawn_title, I18n.t('ai_access.withdrawn_hint'))
        expect(current.at_css("a[href='#{providers_organisation_ai_settings_path(organisation)}']")).to be_present
        expect(areas).to be_empty
        expect(response.body).not_to include('ai_task_tiers[')

        # The catalogue does not offer it any more. The own key is always there.
        get providers_organisation_ai_settings_path(organisation)
        expect(Nokogiri::HTML(response.body).css('[data-offer]').pluck('data-offer')).to eq(%w[own])
      end
    end

    # The guard against the notice appearing where it must not.
    it 'says nothing extra about a published package' do
      package = publish_package(name: 'Europa')
      organisation.update_column(:ai_package_id, package.id)

      get organisation_ai_settings_path(organisation)

      expect(response.body).not_to include(withdrawn_title)
      expect(doc.at_css('[data-current-access="package"] h3').text.squish).to eq('Europa')
    end
  end
end
