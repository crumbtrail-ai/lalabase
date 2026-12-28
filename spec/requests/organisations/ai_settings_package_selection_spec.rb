# frozen_string_literal: true

# The package and tier forms use one write endpoint. A valid submission
# records both the choice and the responsible administrator. A switch
# requiring a rebuild must go through the corresponding cost review.

require 'rails_helper'

RSpec.describe 'Organisations::AiSettings package selection (§7)', type: :request do
  let(:organisation) { create(:organisation) }
  let(:admin) { create(:user) }
  let(:admin_role) { ActsAsTenant.with_tenant(organisation) { create(:admin_role, organisation: organisation) } }

  let!(:admin_membership) do
    ActsAsTenant.with_tenant(organisation) do
      create(:membership, user: admin, organisation: organisation, role: admin_role, active: true)
    end
  end

  # Supply an operator default to catch accidental fallback on deselection.
  let!(:system_embedding_credential) do
    create(:ai_credential, provider: 'openai', active: true, region: 'eu', company_domicile: 'eu')
  end

  def selection(package, tier_key = package&.default_selection_tier&.key)
    Actors::SelectAiPackage.selection_params(organisation, package:, tier_key:)
  end

  def reviewed_selection(package)
    get confirm_package_organisation_ai_settings_path(organisation, ai_package_id: package&.id)
    expect(response).to have_http_status(:ok)
    form = Nokogiri::HTML(response.body).at_css(%(form[action="#{select_package_organisation_ai_settings_path(organisation)}"]))
    form.css('input[type="hidden"]').to_h { |input| [input['name'], input['value']] }
  end

  def publish_package(name:, dims: 1536, model: 'text-embedding-3-small')
    credential = create(:ai_credential, region: 'eu', company_domicile: 'eu')
    package = build(:ai_package, name: name, jurisdiction: 'eu_native', active: true,
                                 embedding_credential: credential,
                                 embedding_model: model, embedding_dims: dims)
    AiPackageTier::KEYS.each_with_index do |key, index|
      package.tiers << build(:ai_package_tier, ai_package: package, key: key,
                                               label: AiPackageTier.default_label(key),
                                               chat_credential: credential, position: index)
    end
    package.save!
    package
  end

  # What the row of one access opens in the comparison. 'own' is the own key.
  def offer(id)
    get providers_organisation_ai_settings_path(organisation)
    expect(response).to have_http_status(:ok)
    Nokogiri::HTML(response.body).at_css("#offer_#{id}")
  end

  describe 'as an org admin' do
    before { sign_in admin }

    it 'records the chosen package together with the switch protocol' do
      package = publish_package(name: 'Europäisch')

      post select_package_organisation_ai_settings_path(organisation),
           params: selection(package)

      expect(response).to redirect_to(
        organisation_ai_settings_path(organisation)
      )
      organisation.reload
      expect(organisation.ai_package_id).to eq(package.id)
      # The form posts the displayed tier.
      expect(organisation.ai_package_tier_key).to eq('fast')
      expect(organisation.ai_package_selected_at).to be_present
      expect(organisation.ai_package_selected_by_id).to eq(admin.id)
    end

    it 'names the package it actually switched to' do
      package = publish_package(name: 'Europäisch')

      post select_package_organisation_ai_settings_path(organisation),
           params: selection(package)

      expect(flash[:notice]).to eq(
        I18n.t('flash.ai_settings.package_selected', package: 'Europäisch')
      )
    end

    it 'clears the package on a blank id — the same write, not a second path' do
      package = publish_package(name: 'Europäisch')
      organisation.update!(ai_package: package, ai_package_tier_key: 'fast')

      post select_package_organisation_ai_settings_path(organisation), params: selection(nil)

      expect(organisation.reload.ai_package_id).to be_nil
      expect(flash[:notice]).to eq(I18n.t('flash.ai_settings.package_cleared'))
    end

    # P4a split the two doors apart for one slice: the Actor already started the
    # migration while the card stayed greyed out, because the consequence dialog
    # that has to precede such a switch did not exist yet. P4b CLOSED that gap —
    # the card is open again, but it opens onto #confirm_package, not onto the
    # write. What the card must never do, in any of the three eras, is post a
    # lane-moving switch from a bare button.
    context 'when the switch would change the vector space' do
      let(:current_package) { publish_package(name: 'Europäisch') }
      let(:other_space_package) { publish_package(name: 'Groß', dims: 3072, model: 'text-embedding-3-large') }

      before do
        organisation.update!(ai_package: current_package, ai_package_tier_key: 'fast')
      end

      it 'routes that card through the consequence dialog instead of posting' do
        # Stated as a precondition so a changed rule fails HERE, loudly, instead
        # of quietly turning the assertions below into a test of nothing.
        expect(other_space_package.embedding_switch_for?(organisation.reload)).to be(true)

        details = offer(other_space_package.id)
        expect(details.text).to include(I18n.t('ai_access.before_switch'))
        expect(details.at_css('a[href*="confirm_package"]')['href'])
          .to eq(confirm_package_organisation_ai_settings_path(organisation, ai_package_id: other_space_package.id))
        # A link to the page of consequences and no form: this is what tells
        # "detour" from "one click away from a metered reindex".
        expect(details.css('form')).to be_empty
      end

      it 'accepts the reviewed switch and starts the migration' do
        post select_package_organisation_ai_settings_path(organisation), params: reviewed_selection(other_space_package)

        expect(organisation.reload.ai_package_id).to eq(other_space_package.id)
        expect(flash[:alert]).to be_blank
        # The space row is what separates "the column changed" from "the search
        # migration actually began" — without it the org would route into a vector
        # space nobody is building. EmbeddingSpace is tenant-scoped and the request
        # has ended, so the read needs its tenant back.
        space = ActsAsTenant.with_tenant(organisation) { EmbeddingSpace.last }
        expect(space.embedding_dims).to eq(3072)
        # NOT 'text-embedding-3-large', although that is what the package declares:
        # OpenAiProvider answers #default_embedding_model from a CONSTANT and
        # ignores the configured name (factory.rb, "KNOWN LIMIT"), so the space is
        # built from the DERIVED triple. Pinned rather than asserted away — this is
        # the same asymmetry that makes an openai package's model rename a no-op
        # while an openai_compatible one moves the lane, and whoever makes the
        # provider honour its configured model has to expect this line to flip.
        expect(space.embedding_model).to eq('text-embedding-3-small')
      end
    end

    # The "Eigene Konfiguration" card is the way BACK, and it moves the lane in
    # exactly the cases the way in does — so it takes the same P4b detour: the
    # dialog first, the write second.
    context 'when DESELECTING would change the vector space' do
      let(:other_space_package) { publish_package(name: 'Groß', dims: 3072, model: 'text-embedding-3-large') }

      before do
        # Placed directly rather than selected through the seam: the card door is
        # what an org would meet, and this sets up the state behind it.
        organisation.update!(ai_package: other_space_package, ai_package_tier_key: 'fast',
                             embedding_provider: 'openai', embedding_access_token: "sk-#{SecureRandom.hex}",
                             embedding_model: 'text-embedding-3-small', embedding_dims: 1536)
      end

      it 'sends the own key to the dialog instead of straight into the write' do
        details = offer('own')
        expect(details.text).to include(I18n.t('ai_access.before_switch'))
        # No ai_package_id on the link: blank means the own access for the dialog
        # exactly as it does for the write (E1-C), so the way back needs no
        # parameter of its own.
        expect(details.at_css('a[href*="confirm_package"]')['href']).to eq(confirm_package_organisation_ai_settings_path(organisation))
        expect(details.css('form')).to be_empty
      end

      it 'accepts the reviewed deselection and migrates to the explicit own search access' do
        post select_package_organisation_ai_settings_path(organisation), params: reviewed_selection(nil)

        expect(organisation.reload.ai_package_id).to be_nil
        expect(flash[:alert]).to be_blank
        # Back onto the org's OWN configuration — the space built here is the
        # custom lane, not the package's, which is what makes this the way back
        # rather than another hop between packages.
        space = ActsAsTenant.with_tenant(organisation) { EmbeddingSpace.last }
        expect(space.embedding_dims).to eq(1536)
        expect(space.ai_credential_id).to be_nil
        expect(space.access_token == organisation.embedding_access_token).to be(true)
      end
    end

    # The counterweight: a same-lane package must still be leaveable, or the guard
    # would be a one-way door rather than a rule about the vector space.
    it 'still offers the way back when the custom lane matches' do
      organisation.update!(ai_package: publish_package(name: 'Europäisch'), ai_package_tier_key: 'fast',
                           embedding_provider: 'openai', embedding_access_token: "sk-#{SecureRandom.hex}",
                           embedding_model: 'text-embedding-3-small', embedding_dims: 1536)

      form = offer('own').at_css("form[action='#{select_package_organisation_ai_settings_path(organisation)}']")
      expect(form.at_css('input[name="ai_package_id"]')['value']).to be_blank
      expect(form.text.squish).to eq(I18n.t('ai_access.use_own'))
    end

    # A choice leads to what is in force now, a refusal back to where somebody chooses.
    describe 'where the answer leads' do
      it 'is the access page after leaving a package, also with nothing stored yet' do
        organisation.update!(ai_package: publish_package(name: 'Europäisch'), ai_package_tier_key: 'fast',
                             ai_access_token: nil)

        post select_package_organisation_ai_settings_path(organisation), params: selection(nil)

        expect(organisation.reload.ai_package_id).to be_nil
        expect(organisation.ai_custom_access_configured?).to be(false)
        expect(response).to redirect_to(organisation_ai_settings_path(organisation))
      end

      it 'is the comparison when the write is refused, which is the access page while nothing is set up' do
        post select_package_organisation_ai_settings_path(organisation), params: { ai_package_id: SecureRandom.uuid }
        expect(flash[:alert]).to be_present
        expect(response).to redirect_to(organisation_ai_settings_path(organisation))

        organisation.update!(ai_package: publish_package(name: 'Europäisch'), ai_package_tier_key: 'fast')
        post select_package_organisation_ai_settings_path(organisation), params: { ai_package_id: SecureRandom.uuid }
        expect(flash[:alert]).to be_present
        expect(response).to redirect_to(providers_organisation_ai_settings_path(organisation))
      end
    end

    # The rung travels on the same seam as the package: a mismatch between the
    # controller's key and the Actor's would not fail, it would silently drop the
    # value and leave every customer on 'fast'.
    it 'forwards the rung the P3 switcher sends' do
      package = publish_package(name: 'Europäisch')

      post select_package_organisation_ai_settings_path(organisation),
           params: selection(package, 'thorough')

      expect(organisation.reload.ai_package_tier_key).to eq('thorough')
    end

    # KI-Pakete P3: ONE action serves both axes, so the ANSWER has to tell them
    # apart. A customer who moved a cost slider must not be told their package —
    # i.e. the jurisdiction their data is processed in — is now a different one
    # (§2: two axes, and only one of them carries legal weight).
    describe 'a pure rung change' do
      let(:package) { publish_package(name: 'Europäisch') }

      before { organisation.update!(ai_package: package, ai_package_tier_key: 'fast') }

      it 'switches the rung and leaves the package alone' do
        post select_package_organisation_ai_settings_path(organisation),
             params: selection(package, 'thorough')

        organisation.reload
        expect(organisation.ai_package_tier_key).to eq('thorough')
        expect(organisation.ai_package_id).to eq(package.id)
      end

      it 'answers with the rung wording, not the package one' do
        post select_package_organisation_ai_settings_path(organisation),
             params: selection(package, 'thorough')

        expect(flash[:notice]).to eq(
          I18n.t('flash.ai_settings.package_tier_selected',
                 tier: AiPackageTier.default_label('thorough'))
        )
        expect(flash[:notice]).not_to include('Europäisch')
      end

      # The other side of the same distinction: an actual package change keeps
      # the package wording. Without this the rung copy could simply have
      # replaced the package copy and both examples would still pass.
      it 'keeps the package wording for a real package change' do
        successor = publish_package(name: 'Zweitpaket')

        post select_package_organisation_ai_settings_path(organisation),
             params: selection(successor, 'thorough')

        expect(flash[:notice]).to eq(
          I18n.t('flash.ai_settings.package_selected', package: 'Zweitpaket')
        )
      end

      it 'rejects a stale tier form when a concurrent write moved the package underneath' do
        competitor = publish_package(name: 'Zweitpaket')
        fields = selection(package, 'thorough')
        Organisation.where(id: organisation.id).update_all(ai_package_id: competitor.id)

        post select_package_organisation_ai_settings_path(organisation), params: fields

        expect(organisation.reload.ai_package_id).to eq(competitor.id)
        expect(flash[:notice]).to be_blank
        expect(flash[:alert]).to eq(
          I18n.t('activerecord.errors.models.organisation.attributes.ai_package.stale_selection')
        )
      end

      # The protocol columns are the audit trail for a cost decision too (§7):
      # who put this org on the expensive rung is the same kind of fact as who
      # chose the jurisdiction.
      it 'stamps the protocol' do
        organisation.update_columns(ai_package_selected_at: nil, ai_package_selected_by_id: nil)

        post select_package_organisation_ai_settings_path(organisation),
             params: selection(package, 'thorough')

        organisation.reload
        expect(organisation.ai_package_selected_by_id).to eq(admin.id)
        expect(organisation.ai_package_selected_at).to be_present
      end
    end

    # A rung outside the ladder is refused by NAME, so the customer hears about
    # the rung rather than about a reindex they never asked for — the Actor's
    # "input first, consequence second" order, seen from the outside.
    it 'refuses an unknown rung without touching the organisation' do
      package = publish_package(name: 'Europäisch')

      post select_package_organisation_ai_settings_path(organisation),
           params: { ai_package_id: package.id, ai_package_tier_key: 'premium' }

      expect(organisation.reload.ai_package_id).to be_nil
      expect(flash[:alert]).to include('premium')
    end

    it 'refuses an unknown package id without touching the organisation' do
      package = publish_package(name: 'Europäisch')
      organisation.update!(ai_package: package, ai_package_tier_key: 'fast')

      post select_package_organisation_ai_settings_path(organisation),
           params: { ai_package_id: SecureRandom.uuid }

      expect(organisation.reload.ai_package_id).to eq(package.id)
      expect(flash[:alert]).to be_present
    end
  end

  describe 'as a plain member' do
    let(:member) { create(:user) }
    let(:member_role) { ActsAsTenant.with_tenant(organisation) { create(:role, organisation: organisation) } }

    let!(:member_membership) do
      ActsAsTenant.with_tenant(organisation) do
        create(:membership, user: member, organisation: organisation, role: member_role, active: true)
      end
    end

    before { sign_in member }

    # Choosing a package moves where the organisation's data is processed — the
    # same right #update carries, and deliberately the same policy method. A
    # member must be turned away BEFORE the Actor runs, so the refusal is not a
    # failed write but no write at all: no protocol stamp either, which is what
    # tells "denied" apart from "attempted and rejected" in an audit.
    it 'cannot switch the package' do
      package = publish_package(name: 'Europäisch')

      post select_package_organisation_ai_settings_path(organisation),
           params: selection(package)

      expect(organisation.reload.ai_package_id).to be_nil
      expect(organisation.ai_package_selected_at).to be_nil
      expect(organisation.ai_package_selected_by_id).to be_nil
      expect(response).not_to have_http_status(:ok)
      expect(flash[:notice]).to be_blank
    end
  end

  describe 'as a non-member' do
    let(:outsider) { create(:user) }

    before { sign_in outsider }

    # The membership-scoped lookup in #set_organisation is what keeps a foreign
    # org from being addressed at all — 404, not 403.
    it 'cannot address the organisation' do
      package = publish_package(name: 'Europäisch')

      post select_package_organisation_ai_settings_path(organisation),
           params: selection(package)

      expect(organisation.reload.ai_package_id).to be_nil
    end
  end
end
