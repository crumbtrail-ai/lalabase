# frozen_string_literal: true

# What: the customer-facing KI-Paket catalogue on the org AI settings page
#   (doc/ki_pakete_plan.md §7 + §7.1) — the provider table, the two independent
#   filters and the task assignments for the active access.
# Type: Request spec.
# Why (philosophy): the catalogue is a COMPLIANCE surface, not decoration. Three
#   properties have to hold or the page misleads:
#   1. The strictest filter combination is the DEFAULT, so widening the legal
#      space is always a deliberate act — never the state a customer lands in.
#   2. Every rung except ① carries its restricting addendum, because ② ③ ④ are
#      exactly the fields that trigger Kapitel V (§3.1). A rung whose note went
#      missing would silently read as harmless.
#   3. An empty result explains WHICH relaxation would help — otherwise the
#      strict default looks like a defect and the customer widens both filters
#      blindly.
# Contract: all published alternatives stay in catalogue order. The filters
#   gate switching, never inspection. Active access stays pinned and editable
#   even when outside the filters; unpublished access is read-only.

require 'rails_helper'

RSpec.describe 'Organisations::AiSettings package catalogue (§7/§7.1)', type: :request do
  let(:organisation) { create(:organisation) }
  let(:admin) { create(:user) }
  let(:admin_role) { ActsAsTenant.with_tenant(organisation) { create(:admin_role, organisation: organisation) } }

  let!(:admin_membership) do
    ActsAsTenant.with_tenant(organisation) do
      create(:membership, user: admin, organisation: organisation, role: admin_role, active: true)
    end
  end

  # This operator default is never the organisation's implicit choice.
  let!(:system_embedding_credential) do
    create(:ai_credential, provider: 'openai', active: true, region: 'eu', company_domicile: 'eu')
  end

  before { sign_in admin }

  # Body assertions compare against the ESCAPED form throughout. Without it an
  # assertion silently depends on whether its string happens to contain "&" or a
  # quote — "Schnell & günstig" renders as "Schnell &amp; günstig" and the naive
  # match fails for a reason that has nothing to do with the behaviour tested.
  def rendered(text)
    CGI.escapeHTML(text)
  end

  # The four fields of the §3 matrix, expressed the way the model derives them:
  # company_domicile (who) × region (where). Both credentials of a package point
  # at the same pair, so a card sits in exactly one field.
  def publish_package(name:, jurisdiction:, domicile:, region:, position: 0, dims: 1536, active: true)
    credential = create(:ai_credential, region: region, company_domicile: domicile)
    package = build(:ai_package, name: name, jurisdiction: jurisdiction, position: position,
                                 embedding_credential: credential, embedding_dims: dims, active: active)
    AiPackageTier::KEYS.each_with_index do |key, index|
      package.tiers << build(:ai_package_tier, ai_package: package, key: key,
                                               label: AiPackageTier.default_label(key),
                                               chat_credential: credential, position: index)
    end
    package.save!
    package
  end

  def choose_same_search_access(package)
    previous = eu_native_package(name: 'Bisheriges Paket')
    previous.update!(embedding_credential: package.embedding_credential, embedding_model: package.embedding_model,
                     embedding_dims: package.embedding_dims)
    organisation.update!(ai_package: previous, ai_package_tier_key: 'fast')
  end

  def eu_native_package(name: 'Europäisch', **attrs)
    publish_package(name: name, jurisdiction: 'eu_native', domicile: 'eu', region: 'eu', **attrs)
  end

  def eu_region_foreign_provider_package(name: 'EU-Region, US-Konzern', **attrs)
    publish_package(name: name, jurisdiction: 'eu_region_foreign_provider',
                    domicile: 'non_eu', region: 'eu', **attrs)
  end

  def eu_provider_foreign_region_package(name: 'EU-Firma, US-Server', **attrs)
    publish_package(name: name, jurisdiction: 'eu_provider_foreign_region',
                    domicile: 'eu', region: 'us', **attrs)
  end

  def non_eu_package(name: 'Weltweit', **attrs)
    publish_package(name: name, jurisdiction: 'non_eu', domicile: 'non_eu', region: 'us', **attrs)
  end

  def catalogue
    Nokogiri::HTML(response.body).at_css('#ai_packages')
  end

  def panel(package)
    catalogue.at_css("[data-access-panel='#{package.id}']")
  end

  def open_panel_ids
    catalogue.css('[data-access-panel]:not([hidden])').map { |node| node['data-access-panel'] }
  end

  describe 'the provider table' do
    it 'renders published packages only, in catalogue order' do
      eu_native_package(name: 'Zweitrangig', position: 2)
      eu_native_package(name: 'Erstrangig', position: 1)
      eu_native_package(name: 'Entwurf', position: 0, active: false)

      get organisation_ai_settings_path(organisation)

      expect(response).to have_http_status(:ok)
      expect(catalogue.css('tr[data-offer] a').map { |link| link.text.strip }).to eq(%w[Erstrangig Zweitrangig])
      expect(catalogue.css('[data-package-card] h3').map(&:text)).to contain_exactly('Erstrangig', 'Zweitrangig')
      expect(response.body).not_to include('translation missing')
    end

    it 'states the package facts a card is supposed to carry' do
      package = eu_native_package
      package.update!(processing_region: 'Frankreich',
                      description: 'Verarbeitung in Frankreich durch Mistral AI, ein französisches Unternehmen.',
                      provider_note: 'Keine Trainingsnutzung, Aufbewahrung 30 Tage.')

      get organisation_ai_settings_path(organisation)

      expect(response.body).to include('Verarbeitung in Frankreich durch Mistral AI')
      expect(response.body).to include('Frankreich')
      expect(response.body).to include('Keine Trainingsnutzung')
      # Tiers are named informatively in P2 (the switcher is P3).
      expect(response.body).to include(rendered(AiPackageTier.default_label('fast')))
      expect(response.body).to include(rendered(AiPackageTier.default_label('thorough')))
    end

    it 'offers a select button that posts to the package seam' do
      package = eu_native_package
      choose_same_search_access(package)

      get organisation_ai_settings_path(organisation)

      expect(response.body).to include(select_package_organisation_ai_settings_path(organisation))
      expect(response.body).to include(package.id)
      card = Nokogiri::HTML(response.body).at_css("[data-package-card='#{package.id}']")
      expect(card.at_css('form input[name="ai_package_tier_key"]')['value']).to eq('fast')
      tier = package.tier_for('fast')
      expect(card.text.squish).to include(I18n.t('views.organisations.ai_settings.packages.card.selection_tier',
                                                 tier: tier.label, model: tier.effective_chat_model,
                                                 recipient: 'OpenAI (GPT)'))
      expect(response.body).to include(rendered(I18n.t('views.organisations.ai_settings.packages.card.select_button')))
    end
  end

  describe 'the two filters (§7.1)' do
    let!(:offers) do
      [
        eu_native_package(position: 1), eu_region_foreign_provider_package(position: 2),
        eu_provider_foreign_region_package(position: 3), non_eu_package(position: 4)
      ]
    end

    # Rows are never removed or re-ordered. A non-match can be inspected but
    # must explain why it does not offer a switch under the current filters.
    [
      ['strict defaults', {}, [1]],
      ['all providers', { provider_scope: 'any' }, [1, 2]],
      ['all processing regions', { processing_scope: 'any' }, [1, 3]],
      ['both relaxed', { provider_scope: 'any', processing_scope: 'any' }, [1, 2, 3, 4]],
      ['unrecognised values', { provider_scope: 'ANY', processing_scope: 'yes-please' }, [1]]
    ].each do |description, params, matching|
      it "keeps all four rows and restricts switching with #{description}" do
        get organisation_ai_settings_path(organisation, **params)

        page = catalogue
        rows = page.css('tr[data-offer]')
        expect(rows.map { |row| row['data-offer'] }).to eq(offers.map(&:id))
        expect(page.at_css('[data-matched]').text.strip).to eq(I18n.t('ai_access.count', count: matching.size, total: 4))
        %i[provider_scope processing_scope].each do |scope|
          control = page.at_css("[data-filter] input[type=checkbox][name='#{scope}']")
          expect(control.key?('checked')).to eq(params[scope] != 'any')
        end
        rows.each_with_index do |row, index|
          filtered = matching.exclude?(index + 1)
          expect(row['data-filtered']).to eq(filtered.to_s)
          expect(row.key?('hidden')).to be(false)
          expect(row.at_css('a[data-access-choice]').text.strip).to eq(offers[index].name)
          details = page.at_css("[data-access-panel='#{offers[index].id}']")
          expect(details.at_css('[data-exclusion]').key?('hidden')).to eq(!filtered)
          expect(details.at_css('[data-offer-action]').key?('hidden')).to eq(filtered)
        end
      end
    end

    it 'gives the in-place filters the same seat and processing values as the visible columns' do
      get organisation_ai_settings_path(organisation)

      rows = catalogue.css('tr[data-offer]')
      expect(rows.map { |row| [row['data-seat'], row['data-processing']] }).to eq(
        [%w[true true], %w[false true], %w[true false], %w[false false]]
      )
      eu = I18n.t('ai_access.eu')
      other = I18n.t('ai_access.other')
      expect(rows.map { |row| row.css('td')[1..2].map(&:text) }).to eq([[eu, eu], [other, eu], [eu, other], [other, other]])
    end

    it 'keeps the filtered preview, the other axis and the task tab available for direct links' do
      offer = offers.last
      get organisation_ai_settings_path(organisation, preview: offer.id, processing_scope: 'any')

      expect(open_panel_ids).to eq([offer.id])
      expect(catalogue.at_css('[data-filter] input[name=preview]')['value']).to eq(offer.id)
      current = catalogue.at_css('tr[data-filtered=true] a[aria-current=true]')
      expect(current['data-access-choice']).to eq(offer.id)
      reason = panel(offer).at_css("[id='#{current['aria-describedby']}']")
      expect(reason.text.strip).to eq(I18n.t('ai_access.reason.seat'))
      expect(panel(offer).at_css('[data-offer-action]').key?('hidden')).to be(true)

      tab = panel(offer).at_css('[data-pane=tasks]')
      expect(Rack::Utils.parse_query(URI.parse(tab['href']).query)).to include(
        'provider_scope' => 'eu', 'processing_scope' => 'any', 'preview' => offer.id, 'pane' => 'tasks'
      )
      get tab['href']
      expect(open_panel_ids).to eq([offer.id])
      expect(panel(offer).at_css('[data-contents=tasks]:not([hidden])')).to be_present
      expect(panel(offer).at_css('[data-offer-action]').key?('hidden')).to be(true)
    end

    it 'labels unstated axes as unknown and requires deliberate relaxation of both filters' do
      offer = offers.first
      offer.embedding_credential.update_columns(company_domicile: nil, region: nil)

      get organisation_ai_settings_path(organisation, preview: offer.id)

      row = catalogue.at_css("tr[data-offer='#{offer.id}']")
      expect(row.css('td')[1..2].map(&:text)).to eq([I18n.t('ai_access.unknown')] * 2)
      expect([row['data-seat'], row['data-processing']]).to eq(%w[false false])
      expect(row['data-filtered']).to eq('true')
      expect(panel(offer).at_css('[data-exclusion]').text).to include(I18n.t('ai_access.reason.both'))
      expect(panel(offer).at_css('[data-offer-action]').key?('hidden')).to be(true)

      get organisation_ai_settings_path(organisation, preview: offer.id, processing_scope: 'any', provider_scope: 'any')

      expect(catalogue.at_css("tr[data-offer='#{offer.id}']")['data-filtered']).to eq('false')
      expect(panel(offer).at_css('[data-offer-action]').key?('hidden')).to be(false)
    end
  end

  describe 'the empty state (§7.1)' do
    def empty_hint(key)
      I18n.t("views.organisations.ai_settings.packages.empty.#{key}")
    end

    # The same hints occur in Stimulus data for live filtering. Check the
    # actual text visible on first render, not the serialised translations.
    [
      [:hint_provider, %i[eu_region_foreign_provider_package]],
      [:hint_processing, %i[eu_provider_foreign_region_package]],
      [:hint_both, %i[eu_region_foreign_provider_package eu_provider_foreign_region_package]],
      [:hint_relax_both, %i[non_eu_package]]
    ].each do |hint, packages|
      it "identifies the useful relaxation (#{hint}) and still shows the providers" do
        packages.each { |factory| public_send(factory) }

        get organisation_ai_settings_path(organisation)

        empty = catalogue.at_css('[data-no-matches]:not([hidden])')
        expect(empty.text.squish).to include(empty_hint(:title), empty_hint(hint))
        expect(catalogue.css('tr[data-filtered=true]').size).to eq(packages.size)
        expect(catalogue.text).not_to include(empty_hint(:hint_none))
      end
    end

    it 'says nothing is published when the catalogue really is empty' do
      get organisation_ai_settings_path(organisation)

      expect(catalogue.text).to include(empty_hint(:hint_none))
      expect(catalogue.css('[data-no-matches], [data-filter]')).to be_empty
    end
  end

  describe 'the honest rung labels (§3)' do
    it 'renders the ③ rung with its own label instead of erasing the EU firm seat' do
      eu_provider_foreign_region_package(name: 'Drittland-Region')

      get organisation_ai_settings_path(organisation, processing_scope: 'any')

      expect(response.body).to include(rendered(I18n.t('views.organisations.ai_settings.packages.jurisdictions.eu_provider_foreign_region')))
      expect(response.body).to include(rendered(I18n.t('views.organisations.ai_settings.packages.jurisdiction_notes.eu_provider_foreign_region')))
      expect(response.body).not_to include('translation missing')
    end

    it 'shows no restricting addendum on the one rung that triggers no transfer' do
      eu_native_package

      get organisation_ai_settings_path(organisation)

      AiPackage::JURISDICTIONS.each do |rung|
        note = I18n.t("views.organisations.ai_settings.packages.jurisdiction_notes.#{rung}", default: nil)
        expect(response.body).not_to include(note) if note.present?
      end
    end

    # THE reason the card prefers the derived rung over the stored claim, and the
    # only case in which the two can legally differ: the claim is validated once,
    # at save time, while the facts live on credential rows somebody else
    # maintains. Correcting a company seat has to move the customer-facing badge
    # WITHOUT anyone re-saving the package — otherwise the catalogue keeps
    # promising ① while the AVV facts say ②.
    #
    # Also the guard against reading `package.jurisdiction` again: with the
    # consistency validation in place, a fresh package can never contradict its
    # credentials, so this drifted row is the one shape that tells the two
    # readings apart.
    it 'shows the rung the credentials say today, not the one stored at save time' do
      package = eu_native_package(name: 'Verschobener Sitz')
      package.embedding_credential.update_columns(company_domicile: 'non_eu')

      get organisation_ai_settings_path(organisation, provider_scope: 'any')

      expect(response.body).to include(rendered(I18n.t('views.organisations.ai_settings.packages.jurisdictions.eu_region_foreign_provider')))
      expect(response.body).to include(rendered(I18n.t('views.organisations.ai_settings.packages.jurisdiction_notes.eu_region_foreign_provider')))
      expect(response.body).not_to include(rendered(I18n.t('views.organisations.ai_settings.packages.jurisdictions.eu_native')))
    end

    # BUG (adversarial review 2026-08-02): the card prefers the derived rung
    # UNCONDITIONALLY, and #derived_jurisdiction answers the §3 MATRIX question —
    # which self_hosted is explicitly exempt from (§3.2: a third axis, not a fifth
    # field; the model's consistency validation skips it for exactly that reason).
    #
    # A self-hosted package on credentials recorded as EU/EU therefore renders as
    # ① „Europäisch", and with it loses the one sentence that answers the question
    # self-hosting is about — who the processor is. The note exists in both
    # locales and reaches nobody.
    it 'keeps the self-hosted claim on the card instead of relabelling it as a matrix rung' do
      publish_package(name: 'Eigenbetrieb', jurisdiction: 'self_hosted', domicile: 'eu', region: 'eu')

      get organisation_ai_settings_path(organisation)

      expect(response.body).to include(rendered(I18n.t('views.organisations.ai_settings.packages.jurisdiction_notes.self_hosted')))
    end

    # The addendum is data (a locale key), not a branch in the view — so the
    # thing that can rot is a MISSING key, and it rots silently into "looks
    # harmless". This is the guard for that.
    it 'carries an addendum for every rung except eu_native, in DE and EN' do
      %i[de en].each do |locale|
        AiPackage::JURISDICTIONS.each do |rung|
          note = I18n.t("views.organisations.ai_settings.packages.jurisdiction_notes.#{rung}",
                        locale: locale, default: nil, fallback: false)
          label = I18n.t("views.organisations.ai_settings.packages.jurisdictions.#{rung}",
                         locale: locale, fallback: false)

          expect(label.to_s.downcase).not_to include('translation missing'),
                                             "missing #{locale} label for rung #{rung}"
          if rung == AiPackage::EU_NATIVE
            expect(note).to be_nil, "eu_native must carry no restricting addendum (#{locale})"
          else
            expect(note).to be_present, "missing #{locale} addendum for rung #{rung}"
          end
        end
      end
    end
  end

  describe 'the pinned access' do
    it 'names the selected package and region, moving its explanatory text to the details pane' do
      package = eu_native_package(name: 'Europäisch')
      package.update!(processing_region: 'Frankreich', description: 'Chat und Suche werden in Frankreich von Mistral AI verarbeitet.')
      organisation.update!(ai_package: package, ai_package_tier_key: 'fast')

      get organisation_ai_settings_path(organisation)

      current = catalogue.at_css('#ai_package_chooser [data-chooser-chip=packages]')
      expect(current.text.squish).to include(package.name, 'Frankreich')
      expect(current.text).not_to include(package.description)
      expect(panel(package).at_css('[data-contents=details]').text).to include(package.description)
    end

    it 'pins the custom access while own credentials are in force' do
      organisation.update!(ai_package: nil, ai_provider: 'anthropic', ai_access_token: 'own-test', preferred_chat_model: 'chosen-model')

      get organisation_ai_settings_path(organisation)

      expect(catalogue.css('[data-access-choice=custom]').size).to eq(1)
      expect(catalogue.at_css('[data-chooser-chip=custom]').text).to include(I18n.t('ai_access.own'))
      expect(catalogue.at_css('#ai_access_panel').text).to include(I18n.t('views.organisations.ai_settings.packages.current_label_custom'))
    end

    it 'states the absence of an access when neither a package nor credentials are stored' do
      organisation.update!(ai_package: nil, ai_access_token: nil)

      get organisation_ai_settings_path(organisation)

      expect(catalogue.text).to include(I18n.t('views.organisations.ai_settings.packages.none_configured_title'))
      expect(catalogue.text).not_to include(I18n.t('views.organisations.ai_settings.packages.current_label_custom'))
      expect(catalogue.css('[data-chooser-chip]')).to be_empty
    end

    it 'still names a withdrawn package but no longer offers changes to it' do
      package = eu_native_package(name: 'Zurückgezogen')
      organisation.update!(ai_package: package, ai_package_tier_key: 'fast')
      package.update!(active: false)

      get organisation_ai_settings_path(organisation)

      expect(catalogue.at_css('[data-chooser-chip=packages]').text).to include(package.name)
      expect(open_panel_ids).to eq([package.id])
      expect(panel(package).text).to include(I18n.t('views.organisations.ai_settings.packages.outside_grid.withdrawn_title'))
      expect(panel(package).css('input[type=radio], [data-tier-switch], [data-offer-action]')).to be_empty
      expect(catalogue.css('tr[data-offer]')).to be_empty
    end

    it 'keeps the active package editable above the filtered alternatives and out of their count' do
      package = non_eu_package
      other = eu_native_package
      organisation.update!(ai_package: package, ai_package_tier_key: 'fast')

      get organisation_ai_settings_path(organisation)

      expect(catalogue.at_css('[data-chooser-chip=packages]')['data-access-choice']).to eq(package.id)
      expect(catalogue.css('tr[data-offer]').map { |row| row['data-offer'] }).to eq([other.id])
      expect(catalogue.at_css('[data-matched]').text.strip).to eq(I18n.t('ai_access.count', count: 1, total: 1))
      expect(open_panel_ids).to eq([package.id])
      expect(panel(package)['data-filtered']).to eq('false')
      expect(panel(package).at_css('[data-tier-switch]')).to be_present
    end
  end

  describe 'the "Eigene Konfiguration" pane' do
    # The way back out must not depend on the filters: an org on a third-country
    # package looks at an empty grid under the strict default, and that is exactly
    # the moment it needs the deselect action.
    it 'offers the way back out even when no curated package passes the filters' do
      organisation.update!(ai_package: non_eu_package)

      get organisation_ai_settings_path(organisation, package_mode: 'custom')

      expect(response.body).to include(rendered(I18n.t('views.organisations.ai_settings.packages.custom.select_button')))
    end

    it 'is marked as the current choice — and offers no redundant button — while it is set up and in force' do
      organisation.update!(ai_package: nil, ai_provider: 'anthropic', ai_access_token: 'own-test', preferred_chat_model: 'chosen-model')

      get organisation_ai_settings_path(organisation, package_mode: 'custom')

      expect(open_panel_ids).to eq(['custom'])
      expect(catalogue.at_css('[data-chooser-chip=custom][aria-current=true]')).to be_present
      expect(response.body).not_to include(rendered(I18n.t('views.organisations.ai_settings.packages.custom.select_button')))
    end

    # Z3 (D7) inside the pane. The badge went by the blank package id alone, so a fresh
    # organisation read "Gewählt" over an empty access. What it needs instead is to be
    # told that nothing is stored and that nothing will work until it is.
    it 'states the absence rather than "Gewählt" when nothing is stored' do
      organisation.update!(ai_package: nil, ai_access_token: nil)

      get organisation_ai_settings_path(organisation, package_mode: 'custom')

      expect(response.body).to include(rendered(I18n.t('views.organisations.ai_settings.packages.custom.not_configured')))
      expect(response.body).to include(rendered(I18n.t('views.organisations.ai_settings.packages.custom.not_ready_hint')))
      expect(open_panel_ids).to eq(['custom'])
      expect(catalogue.at_css('[data-chooser-chip]')).to be_nil
    end

    # The line D7 draws explicitly: no new bar on the way back. Z3 is an honest report,
    # not a lock — an org that lands there through the deselect button keeps every door
    # it had, it is only told what its state actually is.
    it 'keeps the way back clickable for an org on a package with no credentials' do
      organisation.update!(ai_package: non_eu_package, ai_access_token: nil)

      get organisation_ai_settings_path(organisation, package_mode: 'custom')

      expect(response.body).to include(rendered(I18n.t('views.organisations.ai_settings.packages.custom.select_button')))
      # …and NOT the Z3 warning, which belongs to the state where this way is in force.
      expect(response.body).not_to include(rendered(I18n.t('views.organisations.ai_settings.packages.custom.not_ready_hint')))
    end
  end

  describe 'the chooser and detail panel' do
    let!(:package) { eu_native_package(name: 'Feld eins') }

    it 'opens the package preview explicitly even when custom access is in force' do
      organisation.update!(ai_provider: 'anthropic', ai_access_token: 'own-test', preferred_chat_model: 'chosen-model')

      get organisation_ai_settings_path(organisation, package_mode: 'packages')

      expect(open_panel_ids).to eq([package.id])
      expect(panel(package).at_css('[data-contents=details]:not([hidden])')).to be_present
      expect(catalogue.at_css('[data-chooser-chip=custom]')).to be_present
      expect(catalogue.at_css('[data-access-panel=custom][hidden]')).to be_present
    end

    it 'retains the current marker and mobile return path when previewing own credentials' do
      organisation.update!(ai_package: package, ai_package_tier_key: 'fast')

      get organisation_ai_settings_path(organisation, package_mode: 'custom')

      expect(open_panel_ids).to eq(['custom'])
      expect(catalogue.at_css('[data-access-panel=custom] #ai_package_custom')).to be_present
      expect(catalogue.at_css('[data-access-choice=custom][aria-current=true]')).to be_present
      expect(catalogue.css('[data-chooser-chip]').map { |node| node['data-access-choice'] }).to eq([package.id])
      expect(catalogue.at_css('#ai_access_panel [data-action="ai-access#back"]')['href']).to eq(organisation_ai_settings_path(organisation))
      label = I18n.t('views.organisations.ai_settings.packages.current_label_package', name: package.name)
      expect(catalogue.at_css('#ai_access_panel').text).to include(label)
      expect(organisation.reload.ai_package).to eq(package)
    end

    it 'ignores unknown modes and unpublished preview IDs' do
      draft = eu_native_package(name: 'Nicht veröffentlicht', active: false)

      get organisation_ai_settings_path(organisation, package_mode: 'both-please', preview: draft.id)

      expect(open_panel_ids).to eq([package.id])
      expect(panel(draft)).to be_nil
    end

    it 'opens the active package on its tasks by default' do
      organisation.update!(ai_package: package, ai_package_tier_key: 'fast')

      get organisation_ai_settings_path(organisation)

      expect(open_panel_ids).to eq([package.id])
      expect(panel(package).at_css('[data-contents=tasks]:not([hidden])')).to be_present
      expect(panel(package).at_css('[data-contents=details][hidden]')).to be_present
    end

    it 'opens the custom way by default for an organisation running its own credentials' do
      organisation.update!(ai_provider: 'anthropic', ai_access_token: 'own-test', preferred_chat_model: 'chosen-model')

      get organisation_ai_settings_path(organisation)

      expect(open_panel_ids).to eq(['custom'])
      expect(catalogue.at_css('[data-access-panel=custom] [data-contents=details]:not([hidden])')).to be_present
    end

    it 'opens the first matching package without marking it as active on a first visit' do
      non_eu_package(position: -1)
      organisation.update!(ai_package: nil, ai_access_token: nil)

      get organisation_ai_settings_path(organisation)

      expect(open_panel_ids).to eq([package.id])
      expect(catalogue.css('[data-chooser-chip]')).to be_empty
      expect(catalogue.at_css('[data-access-choice=custom]')).to be_present
    end
  end

  describe 'the task table' do
    let(:package) { eu_native_package(name: 'Europäisch') }

    it 'previews saved choices on another package without making them editable' do
      other = eu_native_package(name: 'Zweitpaket', position: 5)
      organisation.update!(ai_package: package, ai_package_tier_key: 'fast', ai_task_tiers: { 'chat' => 'thorough' })

      get organisation_ai_settings_path(organisation, preview: other.id, pane: 'tasks')

      expect(open_panel_ids).to eq([other.id])
      expect(catalogue.css('[data-tier-switch]').map { |node| node['data-tier-switch'] }).to eq([package.id])
      expect(panel(other).css('input[type=radio]')).to be_empty
      expect(panel(other).at_css('tr[data-feature=chat] td:last-child').text).to include(other.tier_for('thorough').label)
      expect(panel(other).at_css('tr[data-feature=meeting_analysis] td').text).to include(other.tier_for('fast').label)
    end

    it 'displays the own model without per-task package options for custom access' do
      package
      organisation.update!(ai_provider: 'anthropic', ai_access_token: 'own-test', preferred_chat_model: 'chosen-model')

      get organisation_ai_settings_path(organisation, pane: 'tasks')

      custom = catalogue.at_css('[data-access-panel=custom]:not([hidden])')
      expect(custom.at_css('[data-feature=chat] td').text).to eq('chosen-model')
      expect(catalogue.css('[data-tier-switch], input[type=radio]')).to be_empty
      expect(panel(package).css('[data-tier-option]').size).to eq(2)
    end

    it 'lists each registered task once and posts only the six editable choices with the active package and selection token' do
      organisation.update!(ai_package: package, ai_package_tier_key: 'fast', ai_task_tiers: { 'meeting_analysis' => 'thorough' })

      get organisation_ai_settings_path(organisation)

      tasks = panel(package).at_css('[data-contents=tasks]')
      rows = tasks.css('tr[data-feature]')
      expect(rows.map { |row| row['data-feature'] }).to match_array(Lalabase::Llm::FeatureRegistry.keys.map(&:to_s))
      rows.each do |row|
        expect(row.at_css('th').text).to include(I18n.t!("ai_access.tasks.#{row['data-feature']}"))
      end
      form = tasks.at_css('form[data-tier-switch]')
      expect(form['action']).to eq(update_task_tiers_organisation_ai_settings_path(organisation))
      expect(form['method']).to eq('post')
      expect(form.at_css('input[name=ai_package_id]')['value']).to eq(package.id)
      expect(form.at_css('input[name=selection_token]')['value']).to be_present
      expect(form.css('input[name=ai_package_tier_key]')).to be_empty
      editable = %w[chat ask_ai_post customer_description meeting_summary meeting_analysis glossary_extraction]
      expect(form.css('tr[data-feature]').map { |row| row['data-feature'] }).to match_array(editable)
      editable.each do |key|
        inputs = form.css("tr[data-feature='#{key}'] input[type=radio][name='ai_task_tiers[#{key}]']:not([disabled])")
        expect(inputs.map { |input| input['value'] }).to contain_exactly('fast', 'thorough')
        selected = inputs.select { |input| input.key?('checked') }
        expect(selected.map { |input| input['value'] }).to eq([key == 'meeting_analysis' ? 'thorough' : 'fast'])
      end
      package.tiers.each do |tier|
        expect(form.at_css("[data-tier-option='#{tier.key}']").text).to include(tier.label, tier.effective_chat_model)
      end
    end

    it 'names the fixed helpers including their fast tier and separates search and dictation' do
      organisation.update!(ai_package: package, ai_package_tier_key: 'thorough')

      get organisation_ai_settings_path(organisation)

      tasks = panel(package)
      helpers = tasks.css('[data-fixed=helpers] tr')
      expect(helpers.map { |row| row['data-feature'] }).to match_array(
        %w[meeting_participant_detection meeting_ticket_suggestions ticket_summary document_summary draft_translation repository_indexing]
      )
      helpers.each { |row| expect(row.at_css('td').text).to include(package.tier_for('fast').label) }
      expect(tasks.at_css('[data-feature=repository_indexing] td').text).to include(I18n.t('ai_access.search_model'))
      search = tasks.css('[data-fixed=search] tr')
      expect(search.map { |row| row['data-feature'] }).to contain_exactly('content_indexing', 'semantic_search')
      expect(tasks.at_css('[data-fixed=speech] tr')['data-feature']).to eq('dictation')
      expect(tasks.css('[data-fixed] input')).to be_empty
    end

    it 'explains the missing fast tier without naming thorough for helper tasks' do
      package.tiers.find_by(key: 'fast').destroy!
      organisation.update!(ai_package: package, ai_package_tier_key: 'thorough')

      get organisation_ai_settings_path(organisation)

      helpers = panel(package).at_css('[data-fixed=helpers]')
      expect(helpers.text).to include(I18n.t('shared.ai.unavailable.missing_utility_tier'))
      expect(helpers.text).not_to include(AiPackageTier.default_label('thorough'))
    end

    it 'marks no tier as selected when the stored choice is missing' do
      organisation.update!(ai_package: package, ai_package_tier_key: nil)

      get organisation_ai_settings_path(organisation)

      expect(panel(package).css('input[type=radio][checked]')).to be_empty
      expect(panel(package).text).to include(I18n.t('shared.ai.unavailable.missing_tier'))
    end

    # On a phone the chooser stands alone, so the panel cannot be the only
    # place that names the problem.
    it 'names a broken current access in the chooser instead of confirming it' do
      organisation.update!(ai_package: package, ai_package_tier_key: 'fast')
      get organisation_ai_settings_path(organisation)
      chooser = catalogue.at_css('#ai_package_chooser')
      expect(chooser.at_css('.bi-check-circle-fill')).to be_present
      expect(chooser.at_css('[data-access-problem]')).to be_nil

      package.tier_for('fast').chat_credential.update_columns(enabled: false)
      get organisation_ai_settings_path(organisation)
      chooser = catalogue.at_css('#ai_package_chooser')
      expect(chooser.at_css('.bi-check-circle-fill')).to be_nil
      expect(chooser.at_css('[data-access-problem]').text.strip).to eq(I18n.t('shared.ai.unavailable.unsuitable_access'))
    end

    it 'names a missing model of the own access in the chooser' do
      organisation.update!(ai_provider: 'anthropic', ai_access_token: 'own-test')
      get organisation_ai_settings_path(organisation)
      chooser = catalogue.at_css('#ai_package_chooser')
      expect(chooser.at_css('.bi-check-circle-fill')).to be_nil
      expect(chooser.at_css('[data-access-problem]').text.strip).to eq(I18n.t('shared.ai.unavailable.missing_model'))
    end

    it 'does not confirm the current access after a failed connection check' do
      organisation.update!(ai_package: package, ai_package_tier_key: 'fast',
                           ai_connection_status: Organisation::AI_CONNECTION_FAILED, ai_connection_checked_at: Time.current)
      get organisation_ai_settings_path(organisation)
      chooser = catalogue.at_css('#ai_package_chooser')
      expect(chooser.at_css('.bi-check-circle-fill')).to be_nil
      expect(chooser.at_css('[data-access-problem]').text.strip)
        .to eq(I18n.t('views.organisations.ai_settings.packages.custom.access_failed'))
    end

    # Both contexts below need to break ONE rung, so they cannot use
    # publish_package: that helper points the embedding slot and both rungs at a
    # single credential row, and disabling it would break every rung at once (plus
    # the embedding lane). Measured, not feared — with the shared row the examples
    # passed even with the branch under test removed.
    context 'with rungs on separate credentials' do
      let(:fast_credential) { create(:ai_credential, region: 'eu', company_domicile: 'eu') }
      let(:thorough_credential) { create(:ai_credential, region: 'eu', company_domicile: 'eu') }

      let(:package) do
        embedding = create(:ai_credential, region: 'eu', company_domicile: 'eu')
        package = build(:ai_package, name: 'Europäisch', jurisdiction: 'eu_native', active: true,
                                     embedding_credential: embedding,
                                     embedding_model: 'text-embedding-3-small', embedding_dims: 1536)
        package.tiers << build(:ai_package_tier, ai_package: package, key: 'fast',
                                                 label: AiPackageTier.default_label('fast'),
                                                 chat_credential: fast_credential, position: 0)
        package.tiers << build(:ai_package_tier, ai_package: package, key: 'thorough',
                                                 label: AiPackageTier.default_label('thorough'),
                                                 chat_credential: thorough_credential, position: 1)
        package.save!
        package
      end

      # A rung whose credential an operator disabled: shown, but not offered. The
      # Actor refuses the same switch (:tier_credential_unusable), so a button here
      # would only ever produce an error message.
      context 'and the disabled one is NOT the active rung' do
        before do
          organisation.update!(ai_package: package, ai_package_tier_key: 'fast')
          thorough_credential.update_columns(enabled: false)
        end

        it 'disables the unavailable choice in every task row' do
          get organisation_ai_settings_path(organisation)

          expect(response.body).to include('data-tier-disabled="true"')
          expect(response.body).to include(
            rendered(I18n.t('views.organisations.ai_settings.packages.card.tier_unavailable'))
          )
          expect(panel(package).css('input[type=radio][value=thorough][disabled]').size).to eq(6)
          expect(panel(package).css('input[type=radio][value=fast]:not([disabled])').size).to eq(6)
        end

        it 'confirms the current access only while no task uses the unavailable tier' do
          get organisation_ai_settings_path(organisation)
          expect(catalogue.at_css('#ai_package_chooser .bi-check-circle-fill')).to be_present

          organisation.update!(ai_task_tiers: { meeting_analysis: 'thorough' })
          get organisation_ai_settings_path(organisation)
          expect(catalogue.at_css('#ai_package_chooser .bi-check-circle-fill')).to be_nil
        end

        it 'names the tasks that fail instead of blaming the chat that still works' do
          organisation.update!(ai_task_tiers: { meeting_summary: 'thorough', meeting_analysis: 'thorough' })
          get organisation_ai_settings_path(organisation)

          names = %w[meeting_summary meeting_analysis].map { |key| I18n.t("ai_access.tasks.#{key}") }
          sentence = I18n.t!('ai_access.tasks_unavailable', tasks: names.join(', '))
          expect(catalogue.at_css('[data-access-problem]').text.strip).to eq(sentence)
          expect(panel(package).text).to include(sentence)
          expect(catalogue.text).not_to include(I18n.t('shared.ai.unavailable.unsuitable_access'))
        end

        it 'keeps the reason of the chat while the chat itself is what fails' do
          organisation.update!(ai_task_tiers: { chat: 'thorough' })
          get organisation_ai_settings_path(organisation)
          expect(catalogue.at_css('[data-access-problem]').text.strip).to eq(I18n.t('shared.ai.unavailable.unsuitable_access'))
        end

        # Counter-probe: the same rung IS offered while its credential is enabled,
        # so the assertion above is about the credential and not about the rung.
        it 'offers the same rung again once the credential is enabled' do
          thorough_credential.update_columns(enabled: true)

          get organisation_ai_settings_path(organisation)

          expect(panel(package).css('input[type=radio][value=thorough]:not([disabled])').size).to eq(6)
          expect(response.body).not_to include('data-tier-disabled="true"')
        end
      end

      # The rung the org RUNS on, broken. Branching on "is it the active one?"
      # alone painted exactly this case as healthy — on the one rung where it
      # matters most, because it is the rung every chat message uses.
      context 'and the disabled one IS the active rung' do
        before do
          organisation.update!(ai_package: package, ai_package_tier_key: 'thorough')
          thorough_credential.update_columns(enabled: false)
        end

        it 'keeps the chosen marking and shows the defect as well' do
          get organisation_ai_settings_path(organisation)

          # Both, not either: "chosen" is the true state of the column, and the
          # broken credential is the true state of the routing. The healthy fast
          # rung is what makes this observable — it renders neither marker.
          expect(panel(package).css('input[type=radio][value=thorough][checked][disabled]').size).to eq(6)
          expect(panel(package).at_css('[data-tier-option=thorough][data-tier-disabled=true]')).to be_present
          expect(response.body).to include(
            rendered(I18n.t('views.organisations.ai_settings.packages.card.tier_unavailable'))
          )
        end

        it 'says nothing about a defect once the credential works again' do
          thorough_credential.update_columns(enabled: true)

          get organisation_ai_settings_path(organisation)

          expect(response.body).to include('data-tier-active="true"')
          expect(response.body).not_to include('data-tier-disabled="true"')
          expect(response.body).not_to include(
            rendered(I18n.t('views.organisations.ai_settings.packages.card.tier_unavailable'))
          )
        end
      end

      # The state the §2.1 hint could lie in, and the reason it asks about
      # usability at all (review of #410): the org sits on 'Gründlich' — so its
      # CHAT keeps working, and nothing else on the page looks wrong — while the
      # rung the helper paths actually route on is dead. The unguarded
      # sentence said "helper tasks always run on Schnell" three lines under a
      # chip reading "Zugangsdaten deaktiviert".
      context 'and the broken rung is the UTILITY one the helper paths route on' do
        before do
          organisation.update!(ai_package: package, ai_package_tier_key: 'thorough')
          fast_credential.update_columns(enabled: false)
        end

        it 'says the helper tasks are unavailable instead of promising them' do
          get organisation_ai_settings_path(organisation)

          expect(response.body).to include(
            rendered(I18n.t('views.organisations.ai_settings.packages.card.tier_utility_unavailable',
                            tier: AiPackageTier.default_label('fast')))
          )
          expect(panel(package).at_css('[data-fixed=helpers] tr[data-feature=ticket_summary] td').text)
            .to eq(I18n.t('views.organisations.ai_settings.packages.card.tier_unavailable'))
        end

        # The gate agrees with the screen — otherwise the warning would be
        # cosmetic. Asked of the registry row itself, which is what
        # Factory.for_feature routes on.
        it 'matches what the feature gate answers for a utility path' do
          expect(organisation.reload.ai_available_for?(:ticket_summary).available?).to be(false)
        end

        it 'shows the actual tier for each helper once the utility rung works again' do
          fast_credential.update_columns(enabled: true)

          get organisation_ai_settings_path(organisation)

          labels = panel(package).css('[data-fixed=helpers] tr td').map(&:text)
          expect(labels.size).to eq(6)
          expect(labels).to all(include(AiPackageTier.default_label('fast')))
          expect(response.body).not_to include(
            rendered(I18n.t('views.organisations.ai_settings.packages.card.tier_utility_unavailable',
                            tier: AiPackageTier.default_label('fast')))
          )
        end
      end
    end
  end

  # NEU-1: the card's own "Door 1 of 2". A package whose DEFAULT rung has no
  # usable credential cannot be selected — the Actor answers
  # :tier_credential_unusable — so offering the button would produce nothing but
  # an error message.
  describe 'a package whose default rung cannot be used (P3)' do
    before { choose_same_search_access(package) }

    # Its OWN chat credential per rung, unlike publish_package above, which points
    # embedding slot and both rungs at ONE row. That shortcut is fine for the
    # jurisdiction examples but not here: disabling the shared row would take the
    # EMBEDDING slot down with it, the card would fail closed on the vector-space
    # branch instead, and this block would silently test the wrong refusal.
    let(:chat_credential) { create(:ai_credential, region: 'eu', company_domicile: 'eu') }

    let(:package) do
      embedding = create(:ai_credential, region: 'eu', company_domicile: 'eu')
      package = build(:ai_package, name: 'Europäisch', jurisdiction: 'eu_native', active: true,
                                   embedding_credential: embedding,
                                   embedding_model: 'text-embedding-3-small', embedding_dims: 1536)
      AiPackageTier::KEYS.each_with_index do |key, index|
        package.tiers << build(:ai_package_tier, ai_package: package, key: key,
                                                 label: AiPackageTier.default_label(key),
                                                 chat_credential: chat_credential, position: index)
      end
      package.save!
      package
    end

    it 'explains the refusal instead of offering the button' do
      package
      chat_credential.update_columns(enabled: false)

      get organisation_ai_settings_path(organisation)

      expect(response.body).to include(
        rendered(I18n.t('views.organisations.ai_settings.packages.card.selection_blocked'))
      )
      expect(response.body).not_to include(%(value="#{package.id}"))
    end

    # Counter-probe: the same package IS offered while the credential works, so
    # the example above is about the credential and not about the package.
    it 'offers the package again once the credential is enabled' do
      package

      get organisation_ai_settings_path(organisation)

      expect(response.body).to include(%(value="#{package.id}"))
      expect(response.body).not_to include(
        rendered(I18n.t('views.organisations.ai_settings.packages.card.selection_blocked'))
      )
    end

    it 'withholds a switch if even one saved task would lose its tier on the new package' do
      organisation.update!(ai_task_tiers: { 'meeting_summary' => 'thorough' })
      package.tiers.find_by!(key: 'thorough').destroy!

      get organisation_ai_settings_path(organisation, preview: package.id)

      action = panel(package).at_css('[data-offer-action]:not([hidden])')
      expect(action.text).to include(I18n.t('views.organisations.ai_settings.packages.card.selection_blocked'))
      expect(action.css('form, a[href]')).to be_empty
      expect(action.at_css('button[disabled]')).to be_present
    end

    it 'agrees with the Actor on the displayed initial tier' do
      package
      chat_credential.update_columns(enabled: false)

      result = Actors::SelectAiPackage.call(organisation: organisation, current_user: admin,
                                            params: { ai_package_id: package.id, ai_package_tier_key: 'fast' })

      expect(result.code).to eq(:tier_credential_unusable)
      expect(package.reload).to be_selection_tier_unusable
    end

    # Both doors judge usable_for?(:chat), not enabled? alone — pinned on the
    # purpose axis, where the credential stays enabled and an enabled?-only card
    # would keep offering a selection the Actor then refuses.
    it 'withholds the button when the credential stopped serving the chat lane' do
      package
      chat_credential.update_columns(purpose: 'embedding')

      get organisation_ai_settings_path(organisation)

      expect(response.body).not_to include(%(value="#{package.id}"))
      expect(
        Actors::SelectAiPackage.call(organisation: organisation, current_user: admin,
                                     params: { ai_package_id: package.id, ai_package_tier_key: 'fast' }).code
      ).to eq(:tier_credential_unusable)
    end

    # Drift, not a state the form can produce: the ladder validation keeps a
    # published package complete, so the rung is removed after the fact.
    it 'withholds the button when the default rung is missing entirely' do
      package.tiers.find_by(key: 'fast').destroy!
      package.tiers.reload

      get organisation_ai_settings_path(organisation)

      expect(response.body).to include(
        rendered(I18n.t('views.organisations.ai_settings.packages.card.selection_blocked'))
      )
      expect(response.body).not_to include(%(value="#{package.id}"))

      result = Actors::SelectAiPackage.call(organisation: organisation, current_user: admin,
                                            params: { ai_package_id: package.id, ai_package_tier_key: 'fast' })
      expect(result.code).to eq(:tier_not_offered)
      expect(package.utility_tier).to be_nil
    end
  end

  describe 'when the organisation has no resolvable vector space at all' do
    # A first explicit choice starts a rebuild and needs a review.
    it 'sends the card through the guided switch, never straight into the write' do
      eu_native_package(name: 'Europäisch')
      system_embedding_credential.update_columns(enabled: false)

      get organisation_ai_settings_path(organisation)

      expect(response).to have_http_status(:ok)
      expect(response.body).to include(rendered(I18n.t('views.organisations.ai_settings.packages.card.switch_notice')))
      expect(response.body).not_to include(rendered(I18n.t('views.organisations.ai_settings.packages.card.select_button')))
    end
  end

  # BUG (adversarial review 2026-08-02): AiPackage.published carries no `kind`
  # filter, so a `custom` row with active: true — the seeds row §7b.1 explicitly
  # foresees ("a physical 'custom' row … would come from db/seeds") — enters the
  # customer catalogue as a card. Three things then go wrong at once, in
  # increasing order of severity:
  #
  #   * it passes both strict filters (AiPackage#axis_of folds an empty credential
  #     list to true — see the pending example in ai_package_spec),
  #   * its select button posts an id Actors::SelectAiPackage refuses with
  #     :package_not_curated, so the card can never be chosen, and
  #   * rendering it RAISES: the card asks #embedding_switch_for?, which reaches
  #     Factory#curated_embedding_resolution with a nil credential (see the
  #     pending example in factory_spec) and dies on #enabled? for nil.
  #
  # The last one is what makes this more than cosmetic: one seeded row takes the
  # AI settings page of EVERY organisation down with a 500.
  it 'does not offer — or crash on — a published custom row' do
    AiPackage.create!(kind: 'custom', name: 'Eigene Konfiguration (Katalogzeile)', active: true)

    get organisation_ai_settings_path(organisation)

    expect(response).to have_http_status(:ok)
    expect(response.body).not_to include('Eigene Konfiguration (Katalogzeile)')
  end

  # T5 (doc/ki_vertragsdaten_plan.md §5, D3/D4/E1). The second and third statement
  # of the card: WHAT happens to the content, not only WHERE it is processed.
  # Both derived, never stored: a copy drifts away from the truth the moment a
  # provider changes its terms.
  describe 'the training and retention claims (T5)' do
    def assess(credential, training:, retention: AiCredentialContract::RETENTION_UNSPECIFIED, days: nil)
      create(:ai_credential_contract, ai_credential: credential, training_usage: training,
                                      retention_policy: retention, retention_days: days)
    end

    def training_label(value)
      rendered(I18n.t("views.organisations.ai_settings.packages.training_usages.#{value}"))
    end

    def training_note(value)
      rendered(I18n.t("views.organisations.ai_settings.packages.training_notes.#{value}"))
    end

    # The text of EXACTLY this card. Page-wide checks on `response.body`
    # hit something else too easily: the layout embeds an i18n JS payload
    # that contains, among other things, a raw `%{count}`. A naive assertion
    # "no %{count} in the body" is therefore permanently red, without the card
    # doing anything wrong. With a second package on the page, the same
    # blur between the cards would be added.
    def card_text(package)
      node = Nokogiri::HTML(response.body).at_css("[data-package-card='#{package.id}']")
      node&.text.to_s
    end

    # The class list of the training badge of THIS card. The existing guard only checks
    # that every value HAS a style, not that it has the right one.
    # Green and red swapped would stay green that way, and on a compliance surface
    # people read the colour before the text.
    def training_badge_classes(package, value)
      label = I18n.t("views.organisations.ai_settings.packages.training_usages.#{value}")
      spans = Nokogiri::HTML(response.body).css("[data-package-card='#{package.id}'] span")
      spans.find { |span| span.text.strip == label }&.[]('class').to_s
    end

    it 'shows the green claim and NO warning where the provider excludes training' do
      package = eu_native_package
      assess(package.embedding_credential, training: AiCredentialContract::TRAINING_EXCLUDED,
                                           retention: AiCredentialContract::RETENTION_NONE)

      get organisation_ai_settings_path(organisation)

      expect(response.body).to include(training_label(AiCredentialContract::TRAINING_EXCLUDED))
      # `excluded` is the harmless value: a warning sentence for it would be a
      # warning about the good news.
      expect(response.body).not_to include(training_note(AiCredentialContract::TRAINING_USED))
      expect(response.body).not_to include(training_note(AiCredentialContract::TRAINING_UNSPECIFIED))
      expect(response.body).not_to include('translation missing')
    end

    it 'names the training explicitly where the provider does train' do
      package = eu_native_package
      assess(package.embedding_credential, training: AiCredentialContract::TRAINING_USED)

      get organisation_ai_settings_path(organisation)

      expect(response.body).to include(training_label(AiCredentialContract::TRAINING_USED))
      expect(response.body).to include(training_note(AiCredentialContract::TRAINING_USED))
    end

    # The colour is the statement that is read first, and it was bound to its
    # value nowhere. The existing guard checks that every value HAS a
    # style; swapping green and red stayed green that way, and the card
    # showed „Training durch den Anbieter" in reassuring green.
    #
    # The colour names stand here DELIBERATELY as literals and not as a reference to
    # TRAINING_USAGE_BADGE_STYLES. Checking against the constant would be circular:
    # if you swap its values, expectation and reality move together,
    # and the spec stays green (measured, it happened exactly like that). At this
    # point the spec IS the specification: green means excluded, red means
    # trained, grey means unchecked.
    it 'paints each training answer in the colour that belongs to it' do
      calm = eu_native_package(name: 'Ruhig', position: 0)
      alarming = eu_native_package(name: 'Alarmierend', position: 1)
      unchecked = eu_native_package(name: 'Ungeprüft', position: 2)
      assess(calm.embedding_credential, training: AiCredentialContract::TRAINING_EXCLUDED)
      assess(alarming.embedding_credential, training: AiCredentialContract::TRAINING_USED)

      get organisation_ai_settings_path(organisation)

      excluded = training_badge_classes(calm, AiCredentialContract::TRAINING_EXCLUDED)
      used = training_badge_classes(alarming, AiCredentialContract::TRAINING_USED)
      unspecified = training_badge_classes(unchecked, AiCredentialContract::TRAINING_UNSPECIFIED)

      expect(excluded).to include('green')
      expect(excluded).not_to include('red')
      expect(used).to include('red')
      expect(used).not_to include('green')
      expect(unspecified).to include('gray')
      expect(unspecified).not_to include('green')
    end

    # Leaving out the grey state would be the worst option (D4): a
    # missing statement reads as an all-clear. Here without any recorded version,
    # the most common way into this state.
    it 'says so where nobody assessed the provider at all' do
      eu_native_package

      get organisation_ai_settings_path(organisation)

      expect(response.body).to include(training_label(AiCredentialContract::TRAINING_UNSPECIFIED))
      expect(response.body).to include(training_note(AiCredentialContract::TRAINING_UNSPECIFIED))
      # The third statement must also spell out the grey state. Without this
      # line only `none` and `limited` were pinned: a value-specific
      # suppression of `unspecified` would have gone unnoticed, and it is exactly
      # the unchecked state that must not stay silent.
      expect(response.body)
        .to include(rendered(I18n.t('views.organisations.ai_settings.packages.retention_notes.unspecified')))
    end

    # „Befristet" without a number is not a statement that can be written down. Before
    # the fix this state slid into a locale lookup WITHOUT `count`,
    # and a pluralised entry then returns the raw hash, which
    # `present?` takes as present. The card showed `{:one=>…, :other=>…}`.
    it 'falls back to "not assured" when a limited retention carries no number' do
      package = eu_native_package
      contract = assess(package.embedding_credential, training: AiCredentialContract::TRAINING_EXCLUDED,
                                                      retention: AiCredentialContract::RETENTION_LIMITED,
                                                      days: 30)
      # The validation requires the number for `limited`: the state is only reachable
      # by going around it, so it is also produced that way here.
      contract.update_column(:retention_days, nil)

      get organisation_ai_settings_path(organisation)

      expect(card_text(package))
        .to include(I18n.t('views.organisations.ai_settings.packages.retention_notes.unspecified'))
      # The actual failure before the fix: the raw locale hash as text.
      expect(card_text(package)).not_to include(':one=>')
    end

    # nil means „self_hosted, so no badge" on the card. An unknown
    # value returned exactly this nil through `SEVERITY.find`, so a non-self_hosted
    # card would have carried NO training statement AT ALL, and a missing
    # statement reads as an all-clear (D4).
    it 'still warns when a credential carries a value nobody knows' do
      package = eu_native_package
      contract = assess(package.embedding_credential, training: AiCredentialContract::TRAINING_EXCLUDED)
      contract.update_column(:training_usage, 'voellig_unbekannt')

      get organisation_ai_settings_path(organisation)

      expect(response.body).to include(training_label(AiCredentialContract::TRAINING_UNSPECIFIED))
      expect(response.body).to include(training_note(AiCredentialContract::TRAINING_UNSPECIFIED))
      expect(response.body).not_to include(training_label(AiCredentialContract::TRAINING_EXCLUDED))
    end

    # D3: a package is only as good as its weakest credential. Chat and
    # search sit on DIFFERENT credentials here, only one of them trains.
    it 'takes the strictest answer when the credentials disagree' do
      trainer = create(:ai_credential, region: 'eu', company_domicile: 'eu')
      package = eu_native_package
      package.tiers.first.update!(chat_credential: trainer)
      assess(package.embedding_credential, training: AiCredentialContract::TRAINING_EXCLUDED)
      assess(trainer, training: AiCredentialContract::TRAINING_USED)

      get organisation_ai_settings_path(organisation)

      expect(response.body).to include(training_label(AiCredentialContract::TRAINING_USED))
      expect(response.body).not_to include(training_label(AiCredentialContract::TRAINING_EXCLUDED))
    end

    # Without this test the exception would be the first to silently disappear
    # in a refactoring (§7 acceptance criterion, literally). For a
    # self-operated package the question DOES NOT APPLY, it is not open: a
    # grey badge there would be a warning about nobody.
    it 'shows no training badge at all on a self-hosted package' do
      publish_package(name: 'Eigener Server', jurisdiction: AiPackage::SELF_HOSTED,
                      domicile: 'eu', region: 'eu')

      get organisation_ai_settings_path(organisation)

      expect(response.body).to include('Eigener Server')
      AiCredentialContract::TRAINING_USAGES.each do |value|
        expect(response.body).not_to include(training_label(value))
      end
    end

    it 'states plainly where nothing is stored' do
      package = eu_native_package
      assess(package.embedding_credential, training: AiCredentialContract::TRAINING_EXCLUDED,
                                           retention: AiCredentialContract::RETENTION_NONE)

      get organisation_ai_settings_path(organisation)

      expect(response.body)
        .to include(rendered(I18n.t('views.organisations.ai_settings.packages.retention_notes.none')))
    end

    # The HIGHEST number of days wins: naming the smaller one would be the prettier
    # and therefore false statement. Two credentials with unequal periods.
    it 'names the longest storage period of the involved credentials' do
      slow = create(:ai_credential, region: 'eu', company_domicile: 'eu')
      package = eu_native_package
      package.tiers.first.update!(chat_credential: slow)
      assess(package.embedding_credential, training: AiCredentialContract::TRAINING_EXCLUDED,
                                           retention: AiCredentialContract::RETENTION_LIMITED, days: 7)
      assess(slow, training: AiCredentialContract::TRAINING_EXCLUDED,
                   retention: AiCredentialContract::RETENTION_LIMITED, days: 30)

      get organisation_ai_settings_path(organisation)

      expect(response.body)
        .to include(rendered(I18n.t('views.organisations.ai_settings.packages.retention_notes.limited', count: 30)))
      expect(response.body)
        .not_to include(rendered(I18n.t('views.organisations.ai_settings.packages.retention_notes.limited', count: 7)))
    end

    # Completeness as a data guard, not as a branch in the template: a newly
    # added value without a note would otherwise fall into the harmless-looking state.
    # `I18n.backend.translations.dig` instead of `I18n.exists?`, because the en→de fallback
    # reports every missing English translation as present.
    describe 'completeness of the claim vocabulary' do
      def entry(locale, *path)
        I18n.backend.translations.dig(locale, :views, :organisations, :ai_settings, :packages, *path)
      end

      %i[de en].each do |locale|
        it "has a label for every training value in #{locale}" do
          AiCredentialContract::TRAINING_USAGES.each do |value|
            expect(entry(locale, :training_usages, value.to_sym)).to be_present,
                                                                     "#{locale}: training_usages.#{value} fehlt"
          end
        end

        it "has a warning for every training value but the harmless one in #{locale}" do
          (AiCredentialContract::TRAINING_USAGES - [AiCredentialContract::TRAINING_EXCLUDED]).each do |value|
            expect(entry(locale, :training_notes, value.to_sym)).to be_present,
                                                                    "#{locale}: training_notes.#{value} fehlt"
          end
        end

        # Here the good value ALSO carries a sentence: retention has no
        # badge of its own, without a sentence it would stay invisible. Hence ALL values.
        it "has a sentence for every retention value in #{locale}" do
          AiCredentialContract::RETENTION_POLICIES.each do |value|
            expect(entry(locale, :retention_notes, value.to_sym)).to be_present,
                                                                     "#{locale}: retention_notes.#{value} fehlt"
          end
        end
      end

      it 'pairs every training value with a badge style' do
        expect(AiPackage::TRAINING_USAGE_BADGE_STYLES.keys)
          .to match_array(AiCredentialContract::TRAINING_USAGES)
      end
    end

    # The derivation runs package → credentials → recorded version. `contract_on`
    # only filters in memory when the association is loaded: without
    # `with_customer_claims` every card is one query per credential. Prosopite
    # scans globally here (spec/support/prosopite.rb), so the test only needs
    # enough cards for an N+1 to show up as a pattern at all.
    it 'reads the claims of many cards without a query per card' do
      3.times do |index|
        package = eu_native_package(name: "Paket #{index}", position: index)
        assess(package.embedding_credential, training: AiCredentialContract::TRAINING_EXCLUDED,
                                             retention: AiCredentialContract::RETENTION_LIMITED, days: 30)
      end

      get organisation_ai_settings_path(organisation)

      expect(response).to have_http_status(:ok)
      expect(response.body).to include(training_label(AiCredentialContract::TRAINING_EXCLUDED))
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

    # The catalogue names credentials, endpoints and jurisdictions — the same
    # operator-level information the rest of this page is admin-only for. It is
    # the POLICY that keeps it out of a member's hands, not the absence of a link.
    it 'never reaches the catalogue at all' do
      eu_native_package(name: 'Europäisch')
      sign_in member

      get organisation_ai_settings_path(organisation)

      expect(response).not_to have_http_status(:ok)
      expect(response.body).not_to include('Europäisch')
    end
  end
end
