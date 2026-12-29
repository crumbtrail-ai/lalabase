# frozen_string_literal: true

# What: the customer-facing pages of the AI access (doc/ki_pakete_plan.md §7 + §7.1):
#   the comparison of all accesses with its two independent filters, the access in
#   force, and the table that says which model works where and who gets the data.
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
# Contract: all published packages stay in catalogue order. A package that does not
#   match the filter is greyed as a whole row and does not open. The own key is never
#   filtered. The access in force has its own page, whatever the filters say; a
#   withdrawn package is read-only there.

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

  # The comparison: the start page while no access is set up, a page of its own after that.
  def get_offers(**params)
    get providers_organisation_ai_settings_path(organisation, **params)
    follow_redirect! if response.redirect?
  end

  def page = Nokogiri::HTML(response.body)

  def offers = page.at_css('#ai_offers')

  def offer_row(id) = offers.at_css("tr[data-offer='#{id}']")

  # What opens below the row of an access.
  def details(id) = offers.at_css("[id='offer_#{id}']")

  def open_offers
    offers.css('tr[data-offer]').select { |row| row.at_css('a')['aria-expanded'] == 'true' }.pluck('data-offer')
  end

  def current_access = page.at_css('[data-current-access]')

  def area(feature) = page.at_css("#ai_areas tr[data-feature='#{feature}']")

  def cells(feature) = area(feature).css('td').map { |cell| cell.text.squish }

  def use_own_key(**more)
    organisation.update!(ai_provider: 'anthropic', ai_access_token: 'own-test', preferred_chat_model: 'chosen-model', **more)
  end

  describe 'the comparison' do
    it 'renders published packages only, in catalogue order, and the own key below them' do
      eu_native_package(name: 'Zweitrangig', position: 2)
      eu_native_package(name: 'Erstrangig', position: 1)
      eu_native_package(name: 'Entwurf', position: 0, active: false)

      get_offers

      expect(response).to have_http_status(:ok)
      expect(offers.css('tr[data-offer] a').map { |link| link.text.strip }).to eq(['Erstrangig', 'Zweitrangig', I18n.t!('ai_access.own')])
      expect(response.body).not_to include('translation missing')
    end

    it 'states the facts of a package below its row' do
      package = eu_native_package
      package.update!(processing_region: 'Frankreich',
                      description: 'Verarbeitung in Frankreich durch Mistral AI, ein französisches Unternehmen.',
                      provider_note: 'Keine Trainingsnutzung, Aufbewahrung 30 Tage.')

      get_offers

      expect(details(package.id).text.squish).to include('Verarbeitung in Frankreich durch Mistral AI', 'Keine Trainingsnutzung')
      package.tiers.each do |tier|
        expect(details(package.id).at_css('[data-offer-tiers]').text).to include(tier.label, tier.effective_chat_model)
      end
    end

    it 'offers a button that posts to the package seam' do
      package = eu_native_package
      choose_same_search_access(package)

      get_offers

      form = details(package.id).at_css('[data-offer-action] form')
      expect(form['action']).to eq(select_package_organisation_ai_settings_path(organisation))
      expect(form.at_css('input[name=ai_package_id]')['value']).to eq(package.id)
      expect(form.at_css('input[name="ai_package_tier_key"]')['value']).to eq('fast')
      expect(form.at_css('button').text.squish).to eq(I18n.t!('ai_access.choose_offer', name: package.name))
      tier = package.tier_for('fast')
      expect(details(package.id).text.squish).to include(I18n.t('views.organisations.ai_settings.packages.card.selection_tier',
                                                                tier: tier.label, model: tier.effective_chat_model,
                                                                recipient: 'OpenAI (GPT)'))
    end

    it 'says of each access whether it finds content' do
      with = eu_native_package(name: 'Mit', position: 1)
      without = eu_native_package(name: 'Ohne', position: 2)
      without.embedding_credential.update_columns(enabled: false)

      get_offers

      finding = [with.id, without.id, 'own'].map { |id| offer_row(id).css('td')[2].text.squish }
      expect(finding).to eq(%w[included not_included by_yourself].map { |key| I18n.t!("ai_access.finding.#{key}") })
    end

    it 'opens the row the address names, and none for an access that is not in the table' do
      package = eu_native_package
      draft = eu_native_package(name: 'Nicht veröffentlicht', active: false)

      get_offers(preview: package.id)
      expect(open_offers).to eq([package.id])
      expect(details(package.id).key?('hidden')).to be(false)
      expect(details('own').key?('hidden')).to be(true)

      get_offers(preview: 'own')
      expect(open_offers).to eq(['own'])

      get_offers(preview: draft.id)
      expect(open_offers).to be_empty
      expect(offer_row(draft.id)).to be_nil
    end
  end

  describe 'the two filters (§7.1)' do
    let!(:packages) do
      [
        eu_native_package(position: 1), eu_region_foreign_provider_package(position: 2),
        eu_provider_foreign_region_package(position: 3), non_eu_package(position: 4)
      ]
    end

    # Rows are never removed or re-ordered. One that does not match is off: greyed as a
    # whole, its link without an address, its details closed whatever the address says.
    [
      ['strict defaults', {}, [1]],
      ['all providers', { provider_scope: 'any' }, [1, 2]],
      ['all processing regions', { processing_scope: 'any' }, [1, 3]],
      ['both relaxed', { provider_scope: 'any', processing_scope: 'any' }, [1, 2, 3, 4]],
      ['unrecognised values', { provider_scope: 'ANY', processing_scope: 'yes-please' }, [1]]
    ].each do |description, params, matching|
      it "keeps all four rows and switches off those that do not match with #{description}" do
        get_offers(preview: packages.last.id, **params)

        rows = offers.css('tr[data-offer]')
        expect(rows.pluck('data-offer')).to eq([*packages.map(&:id), 'own'])
        %i[provider_scope processing_scope].each do |scope|
          expect(offers.at_css("input[type=checkbox][name='#{scope}']").key?('checked')).to eq(params[scope] != 'any')
        end
        packages.each_with_index do |package, index|
          filtered = matching.exclude?(index + 1)
          link = offer_row(package.id).at_css('a')
          expect(offer_row(package.id)['data-filtered']).to eq(filtered.to_s)
          expect([link.key?('href'), link['aria-disabled'], offer_row(package.id).at_css('[data-no-match]').key?('hidden')])
            .to eq([!filtered, filtered ? 'true' : nil, !filtered])
        end
        expect(open_offers).to eq(matching.include?(4) ? [packages.last.id] : [])
        expect(details(packages.last.id).key?('hidden')).to be(matching.exclude?(4))
        expect(offers.at_css('[data-ai-offers-target=legend]').key?('hidden')).to be(params.values == %w[any any])
      end
    end

    it 'never filters the own key' do
      get_offers

      expect(offer_row('own')['data-filtered']).to eq('false')
      expect(offer_row('own').attributes.keys).not_to include('data-seat', 'data-processing')
      expect(offer_row('own').at_css('a')['href']).to be_present
    end

    it 'gives the in-place filters the same seat and processing values as the visible columns' do
      get_offers

      rows = packages.map { |package| offer_row(package.id) }
      expect(rows.map { |row| [row['data-seat'], row['data-processing']] }).to eq(
        [%w[true true], %w[false true], %w[true false], %w[false false]]
      )
      eu, only, other = %w[eu eu_only other].map { |key| I18n.t!("ai_access.#{key}") }
      expect(rows.map { |row| row.css('td').first(2).map(&:text) }).to eq([[eu, only], [other, only], [eu, other], [other, other]])
    end

    it 'keeps the other axis in the address of a row' do
      get_offers(processing_scope: 'any')

      query = Rack::Utils.parse_query(URI.parse(offer_row(packages.first.id).at_css('a')['href']).query)
      expect(query).to eq('processing_scope' => 'any', 'preview' => packages.first.id)
    end

    it 'labels unstated axes as unknown and requires deliberate relaxation of both filters' do
      offer = packages.first
      offer.embedding_credential.update_columns(company_domicile: nil, region: nil)

      get_offers(preview: offer.id)

      row = offer_row(offer.id)
      expect(row.css('td').first(2).map(&:text)).to eq([I18n.t('ai_access.unknown')] * 2)
      expect([row['data-seat'], row['data-processing'], row['data-filtered']]).to eq(%w[false false true])

      get_offers(preview: offer.id, processing_scope: 'any', provider_scope: 'any')

      expect(offer_row(offer.id)['data-filtered']).to eq('false')
      expect(open_offers).to eq([offer.id])
    end
  end

  it 'says nothing is published when the catalogue really is empty, and still offers the own key' do
    get_offers

    expect(offers.text).to include(I18n.t!('views.organisations.ai_settings.packages.empty.hint_none'))
    expect(offers.css('input[type=checkbox]')).to be_empty
    expect(offers.css('tr[data-offer]').pluck('data-offer')).to eq(['own'])
  end

  describe 'the honest rung labels (§3)' do
    it 'renders the ③ rung with its own label instead of erasing the EU firm seat' do
      eu_provider_foreign_region_package(name: 'Drittland-Region')

      get_offers(processing_scope: 'any')

      expect(response.body).to include(rendered(I18n.t('views.organisations.ai_settings.packages.jurisdictions.eu_provider_foreign_region')))
      expect(response.body).to include(rendered(I18n.t('views.organisations.ai_settings.packages.jurisdiction_notes.eu_provider_foreign_region')))
      expect(response.body).not_to include('translation missing')
    end

    it 'shows no restricting addendum on the one rung that triggers no transfer' do
      eu_native_package

      get_offers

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

      get_offers(provider_scope: 'any')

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

      get_offers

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

  describe 'the access in force' do
    let(:package) { eu_native_package(name: 'Europäisch') }

    def use_package(**more)
      organisation.update!(ai_package: package, ai_package_tier_key: 'fast', **more)
    end

    it 'names the package, who gets the content and the way to another access' do
      package.update!(processing_region: 'Frankreich', description: 'Chat und Suche werden in Frankreich verarbeitet.')
      use_package

      get organisation_ai_settings_path(organisation)

      expect(current_access['data-current-access']).to eq('package')
      expect(current_access.at_css('h3').text).to eq(package.name)
      expect(current_access.text.squish).to include(I18n.t!('ai_access.goes_to_eu', recipient: 'OpenAI (GPT)'), 'Frankreich')
      expect(current_access.at_css("a[href='#{providers_organisation_ai_settings_path(organisation)}']").text.squish)
        .to eq(I18n.t!('ai_access.change'))
      expect(page.at_css('#ai_offers')).to be_nil
    end

    it 'names the own key, its provider and the way to change it, never the key' do
      use_own_key

      get organisation_ai_settings_path(organisation)

      expect(current_access['data-current-access']).to eq('own')
      expect(current_access.at_css('h3').text).to eq(I18n.t!('ai_access.own_at', provider: 'Anthropic (Claude)'))
      expect(current_access.text.squish).to include(I18n.t!('ai_access.goes_to_outside', recipient: 'Anthropic (Claude)'),
                                                    I18n.t!('ai_access.key_stored'), I18n.t!('ai_access.check_never'))
      expect(current_access.at_css("a[href='#{organisation_ai_configuration_path(organisation)}']")).to be_present
      expect(response.body).not_to include('own-test')
    end

    it 'says nothing about the seat of a service somebody typed' do
      use_own_key(ai_provider: 'openai_compatible', ai_api_base: 'https://ki.example.com/v1')

      get organisation_ai_settings_path(organisation)

      expect(current_access.text.squish).to include('ki.example.com')
      expect(current_access.text).not_to include('EU')
    end

    it 'starts with the comparison while nothing is set up' do
      package
      organisation.update!(ai_package: nil, ai_access_token: nil)

      get organisation_ai_settings_path(organisation)

      expect(page.at_css('#ai_offers h2').text).to eq(I18n.t!('ai_access.choose'))
      expect(current_access).to be_nil
      expect(offers.text).not_to include(I18n.t!('ai_access.is_current'))

      get providers_organisation_ai_settings_path(organisation, preview: package.id)
      expect(response).to redirect_to(organisation_ai_settings_path(organisation, preview: package.id))
    end

    it 'marks the access in force in the comparison and offers no redundant button there' do
      use_package
      get_offers(preview: package.id)

      expect(offers.css('.ai-access__tag').map { |tag| tag.ancestors('tr').first['data-offer'] }).to eq([package.id])
      expect(details(package.id).at_css('[data-offer-action]').text.squish).to eq(I18n.t!('ai_access.is_active'))

      organisation.update!(ai_package: nil, ai_package_tier_key: nil)
      use_own_key
      get_offers(preview: 'own')

      expect(offers.css('.ai-access__tag').map { |tag| tag.ancestors('tr').first['data-offer'] }).to eq(['own'])
      expect(details('own').at_css('[data-offer-action]').text.squish).to eq(I18n.t!('ai_access.is_active'))
    end

    # The way back to the own key must not depend on the filters: an organisation on a
    # third-country package sees every package greyed under the strict default.
    it 'leads back to the stored own key whatever the filters say, and to the form without one' do
      use_own_key(ai_package: non_eu_package, ai_package_tier_key: 'fast')
      get_offers(preview: 'own')

      action = details('own').at_css('[data-offer-action]')
      expect(action.css('a, button').map { |way| way.text.squish })
        .to include(I18n.t!('ai_access.use_own')).or include(I18n.t!('ai_access.switch_to_own'))

      organisation.update!(ai_access_token: nil)
      get_offers(preview: 'own')

      way = details('own').at_css('[data-offer-action] a')
      expect([way['href'], way.text.squish]).to eq([organisation_ai_configuration_path(organisation), I18n.t!('ai_access.enter_key')])
    end

    it 'still names a withdrawn package but no longer offers changes to it' do
      use_package
      package.update!(active: false)

      get organisation_ai_settings_path(organisation)

      expect(current_access.at_css('h3').text).to eq(package.name)
      expect(current_access.text).to include(I18n.t!('views.organisations.ai_settings.packages.outside_grid.withdrawn_title'),
                                             I18n.t!('ai_access.withdrawn_hint'))
      expect(current_access.at_css("a[href='#{providers_organisation_ai_settings_path(organisation)}']")).to be_present
      expect(page.css('#ai_areas select, #ai_areas input, #ai_areas form')).to be_empty
      expect(cells(:chat)).to eq(["#{package.tier_for('fast').label} · #{package.tier_for('fast').effective_chat_model}", 'OpenAI (GPT)'])
      get_offers
      expect(offer_row(package.id)).to be_nil
    end

    it 'keeps the package in force editable when it does not match the filters' do
      chosen = non_eu_package
      organisation.update!(ai_package: chosen, ai_package_tier_key: 'fast')

      get organisation_ai_settings_path(organisation)

      expect(area(:chat).css('select option').pluck('value')).to match_array(AiPackageTier::KEYS)
      expect(current_access.text).not_to include(I18n.t!('views.organisations.ai_settings.packages.outside_grid.withdrawn_title'))

      get_offers
      expect(offer_row(chosen.id)['data-filtered']).to eq('true')
      expect(offer_row(chosen.id).at_css('.ai-access__tag').text).to eq(I18n.t!('ai_access.is_current'))
    end

    it 'names a broken access instead of confirming it' do
      use_package
      get organisation_ai_settings_path(organisation)
      expect(page.at_css('[data-access-problem]')).to be_nil

      package.tier_for('fast').chat_credential.update_columns(enabled: false)
      get organisation_ai_settings_path(organisation)
      expect(page.at_css('[data-access-problem]').text.strip).to eq(I18n.t('shared.ai.unavailable.unsuitable_access'))
    end

    it 'names a missing model of the own access' do
      organisation.update!(ai_provider: 'anthropic', ai_access_token: 'own-test')

      get organisation_ai_settings_path(organisation)

      expect(page.at_css('[data-access-problem]').text.strip).to eq(I18n.t('shared.ai.unavailable.missing_model'))
    end

    it 'does not confirm the current access after a failed connection check' do
      use_package(ai_connection_status: Organisation::AI_CONNECTION_FAILED, ai_connection_checked_at: Time.zone.local(2026, 12, 24, 9))

      get organisation_ai_settings_path(organisation)

      expect(page.at_css('[data-access-problem]').text.strip)
        .to eq(I18n.t('views.organisations.ai_settings.packages.custom.access_failed'))
      expect(current_access.at_css('.bi-check-lg')).to be_nil
      expect(current_access.text.squish).to include(I18n.t!('ai_access.check_failed', date: '').strip)
    end
  end

  describe 'the areas' do
    let(:package) { eu_native_package(name: 'Europäisch') }

    it 'lists each registered area once, by its name' do
      organisation.update!(ai_package: package, ai_package_tier_key: 'fast')

      get organisation_ai_settings_path(organisation)

      rows = page.css('#ai_areas tr[data-feature]')
      expect(rows.pluck('data-feature')).to match_array(Lalabase::Llm::FeatureRegistry.keys.map(&:to_s))
      rows.each { |row| expect(row.at_css('th').text).to include(I18n.t!("ai_access.tasks.#{row['data-feature']}")) }
    end

    # The page tells an administrator who gets the data. A word for the kind of
    # model ("search model") left open whether a second provider reads the texts.
    describe 'on the own access' do
      before do
        use_own_key
        stub_ai_model_list(%w[chosen-model], ['small-model', 'Small Model'])
      end

      it 'offers every chat area the standard and the models of the key' do
        organisation.update!(ai_task_models: { 'meeting_summary' => 'small-model' })

        get organisation_ai_settings_path(organisation)

        form = page.at_css('#ai_areas form')
        expect([form['action'], form['method']]).to eq([update_task_models_organisation_ai_settings_path(organisation), 'post'])
        expect(form.at_css('input[name=selection_token]')['value']).to be_present
        fields = form.css('select[name^=ai_task_models]')
        expect(fields.map { |field| field['name'][/\[(.+)\]/, 1] }).to match_array(AiTaskModels.keys)
        expect(fields.map { |field| field.css('option').map { |option| [option.text, option['value']] } }.uniq)
          .to eq([[[I18n.t!('ai_access.standard'), ''], %w[chosen-model chosen-model], ['Small Model', 'small-model']]])
        chosen = fields.to_h { |field| [field['name'][/\[(.+)\]/, 1], field.at_css('option[selected]')&.[]('value')] }
        expect(chosen.compact_blank).to eq('meeting_summary' => 'small-model')
        expect(form.at_css('#standard_model option[selected]')['value']).to eq('chosen-model')
        expect(area(:chat).at_css('[data-recipient]').text).to eq('Anthropic (Claude)')
      end

      it 'keeps a stored model the provider does not list any more, and says so' do
        organisation.update!(ai_task_models: { 'chat' => 'gone-model' })

        get organisation_ai_settings_path(organisation)

        option = area(:chat).at_css('option[selected]')
        expect([option['value'], option.text])
          .to eq(['gone-model', I18n.t!('views.organisations.ai_overview.configuration.model_not_listed_option', model: 'gone-model')])
      end

      it 'says when the provider does not name its models, and keeps the choices readable' do
        stub_ai_model_list(StandardError.new('no list'))
        organisation.update!(ai_task_models: { 'chat' => 'small-model' })

        get organisation_ai_settings_path(organisation)

        expect(page.at_css('#ai_model_list_unavailable')).to be_present
        expect(area(:chat).at_css('option[selected]')['value']).to eq('small-model')
      end

      it 'takes the name of a model as text for a service without a list' do
        stub_ai_model_list
        use_own_key(ai_provider: 'openai_compatible', ai_api_base: 'https://ki.example.com/v1', ai_task_models: { 'chat' => 'small-model' })

        get organisation_ai_settings_path(organisation)

        expect(area(:chat).at_css('input[type=text]')['value']).to eq('small-model')
        expect(area(:meeting_summary).at_css('input[type=text]')['placeholder']).to eq(I18n.t!('ai_access.standard'))
      end

      it 'says that nobody finds content yet, without naming another provider' do
        get organisation_ai_settings_path(organisation)

        missing = I18n.t!('ai_access.not_set_up')
        %i[content_indexing semantic_search repository_indexing].each do |feature|
          expect(area(feature)['data-area-state']).to eq('missing')
          expect(cells(feature).first).to eq(missing)
          expect(area(feature).at_css('.bi-exclamation-triangle')).to be_present
        end
        expect(current_access.at_css("a[href='#{organisation_ai_search_access_path(organisation)}']").text).to eq(I18n.t!('ai_access.finding.set_up'))
        expect(page.css('#ai_areas [data-recipient]').map(&:text).join).not_to include('OpenAI')
      end

      it 'names the provider of the own search access' do
        organisation.update!(embedding_provider: 'openai', embedding_access_token: 'sk-own-search-example-key')

        get organisation_ai_settings_path(organisation)

        recipient = AiCredential.provider_display_names.fetch('openai')
        expect([cells(:content_indexing), cells(:semantic_search)]).to all(match([be_present, recipient]))
        expect(cells(:repository_indexing).last).to include(recipient, 'Anthropic (Claude)')
        # Nothing to look at, so it stands in the table alone.
        expect(current_access.css("a[href='#{organisation_ai_search_access_path(organisation)}']")).to be_empty
      end

      it 'keeps a search access that cannot be used apart from one that was never set up' do
        organisation.update!(embedding_provider: 'openai', embedding_access_token: 'sk-own-search-example-key')
        organisation.update_columns(embedding_provider: 'anthropic')

        get organisation_ai_settings_path(organisation)

        expect(cells(:semantic_search).first).to eq(I18n.t('ai_access.unavailable'))
        expect(area(:semantic_search).at_css('.bi-x-lg')).to be_present
        expect(current_access.text.squish).to include(I18n.t!('ai_access.finding.broken_title'))
      end

      it 'asks for the standard model while none is chosen' do
        organisation.update!(preferred_chat_model: nil)

        get organisation_ai_settings_path(organisation)

        field = page.at_css('#standard_model')
        expect(field.at_css('option')['value']).to eq('')
        expect(field.key?('required')).to be(true)
      end

      it 'names both recipients while the search still asks the one before' do
        labels = { chat: 'Anthropic', search: 'Search before', indexing: 'Search after' }
        allow(Lalabase::Llm::Factory).to receive(:activation_recipients).and_return(labels)

        get organisation_ai_settings_path(organisation)

        expect([cells(:semantic_search).last, cells(:content_indexing).last]).to eq(['Search before', 'Search after'])
        expect(cells(:repository_indexing).last).to include('Search after')
        expect(cells(:repository_indexing).last).not_to include('Search before')
      end

      it 'says that the browser dictates, because Anthropic offers no dictation' do
        get organisation_ai_settings_path(organisation)

        expect(cells(:dictation)).to eq([I18n.t!('ai_access.dictation.area.device'), I18n.t!('ai_access.dictation.area.nobody')])
      end
    end

    it 'posts only the six editable choices of a package, with the package and the selection token' do
      organisation.update!(ai_package: package, ai_package_tier_key: 'fast', ai_task_tiers: { 'meeting_analysis' => 'thorough' })

      get organisation_ai_settings_path(organisation)

      form = page.at_css('#ai_areas form')
      expect([form['action'], form['method']]).to eq([update_task_tiers_organisation_ai_settings_path(organisation), 'post'])
      expect(form.at_css('input[name=ai_package_id]')['value']).to eq(package.id)
      expect(form.at_css('input[name=selection_token]')['value']).to be_present
      expect(form.css('[name=ai_package_tier_key], #standard_model')).to be_empty
      editable = %w[chat ask_ai_post customer_description meeting_summary meeting_analysis glossary_extraction]
      fields = form.css('select')
      expect(fields.pluck('name')).to match_array(editable.map { |key| "ai_task_tiers[#{key}]" })
      expect(fields.map { |field| field.css('option').pluck('value') }.uniq).to eq([%w[fast thorough]])
      expect(fields.map { |field| field.css('option').map(&:text) }.uniq)
        .to eq([%w[fast thorough].map { |key| package.tier_for(key) }.map { |tier| "#{tier.label} · #{tier.effective_chat_model}" }])
      expect(fields.to_h { |field| [field['name'][/\[(.+)\]/, 1], field.at_css('option[selected]')['value']] })
        .to eq(editable.index_with { |key| key == 'meeting_analysis' ? 'thorough' : 'fast' })
    end

    it 'names the fast tier of the package for the areas without a choice' do
      organisation.update!(ai_package: package, ai_package_tier_key: 'thorough')

      get organisation_ai_settings_path(organisation)

      tier = package.tier_for('fast')
      %i[meeting_participant_detection meeting_ticket_suggestions ticket_summary document_summary draft_translation].each do |feature|
        expect(cells(feature)).to eq(["#{tier.label} · #{tier.effective_chat_model}", 'OpenAI (GPT)'])
      end
      recipient = Lalabase::Llm::Factory.embedding_recipient_label(organisation, package:)
      # The model that is asked, which for the standard way is not the one typed at the package.
      model = Lalabase::Llm::OpenAiProvider::DEFAULT_EMBEDDING_MODEL
      expect([cells(:content_indexing), cells(:semantic_search)]).to all(eq([model, recipient]))
    end

    # Always there and always at the same place, also where a package leaves nothing to set
    # up: what it does is said behind it.
    it 'opens "Inhalte finden" and "Diktieren" from the head of their group' do
      ways = lambda do
        get organisation_ai_settings_path(organisation)
        page.css('#ai_areas .ai-access__group a').map { |way| [way['href'], way.text, way['aria-label'], way['data-turbo-frame']] }
      end
      finding = organisation_ai_search_access_path(organisation)
      dictation = organisation_ai_dictation_access_path(organisation)
      way = ->(path, word, name) { [path, I18n.t!("ai_access.#{word}"), I18n.t!("ai_access.#{name}"), 'management_lane'] }
      speech = way.call(dictation, 'edit', 'dictation.edit_long')

      use_own_key
      expect(ways.call).to eq([way.call(finding, 'finding.set_up', 'finding.set_up_long'), speech])

      organisation.update!(embedding_provider: 'openai', embedding_access_token: 'sk-own-search-example-key')
      expect(ways.call).to eq([way.call(finding, 'edit', 'finding.edit_long'), speech])

      organisation.update!(ai_package: package, ai_package_tier_key: 'fast')
      expect(ways.call).to eq([way.call(finding, 'finding.show', 'finding.show_long'), speech])
    end

    # Counted for the page that shows it. A lane that opens beside it does not count again.
    it 'says above the table how far the switch to a package is' do
      progress = Embeddings::SwitchProgress::Result.new(state: :building, remaining: 5, total: 10)
      expect(Embeddings::SwitchProgress).to receive(:call).once.and_return(progress)
      organisation.update!(ai_package: package, ai_package_tier_key: 'fast')

      get organisation_ai_settings_path(organisation)
      expect(page.at_css('.management-split__main [data-switch-progress]')['data-switch-progress']).to eq('building')
      get organisation_ai_search_access_path(organisation), headers: { 'Turbo-Frame' => 'management_lane' }
      expect(response).to have_http_status(:ok)
    end

    it 'explains the missing fast tier without naming thorough for helper areas' do
      package.tiers.find_by(key: 'fast').destroy!
      organisation.update!(ai_package: package, ai_package_tier_key: 'thorough')

      get organisation_ai_settings_path(organisation)

      expect(cells(:ticket_summary)).to eq([I18n.t!('ai_access.unavailable'), '–'])
      expect(area(:chat).at_css('option[selected]').text).to include(AiPackageTier.default_label('thorough'))
    end

    it 'asks for a tier when the stored choice is missing' do
      organisation.update!(ai_package: package, ai_package_tier_key: nil)

      get organisation_ai_settings_path(organisation)

      field = area(:chat).at_css('select')
      expect([field.at_css('option')['value'], field.at_css('option').text]).to eq(['', I18n.t!('ai_access.tier_prompt')])
      expect(field.key?('required')).to be(true)
      expect(page.at_css('[data-access-problem]').text).to include(I18n.t('shared.ai.unavailable.missing_tier'))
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

        it 'does not offer the unavailable tier in any area' do
          get organisation_ai_settings_path(organisation)

          expect(page.css('#ai_areas option').pluck('value').tally).to eq('fast' => 6)
        end

        it 'confirms the current access only while no area uses the unavailable tier' do
          get organisation_ai_settings_path(organisation)
          expect(page.at_css('[data-access-problem]')).to be_nil

          organisation.update!(ai_task_tiers: { meeting_analysis: 'thorough' })
          get organisation_ai_settings_path(organisation)
          expect(page.at_css('[data-access-problem]')).to be_present
        end

        it 'names the areas that fail instead of blaming the chat that still works' do
          organisation.update!(ai_task_tiers: { meeting_summary: 'thorough', meeting_analysis: 'thorough' })
          get organisation_ai_settings_path(organisation)

          names = %w[meeting_summary meeting_analysis].map { |key| I18n.t("ai_access.tasks.#{key}") }
          expect(page.at_css('[data-access-problem]').text.strip).to eq(I18n.t!('ai_access.tasks_unavailable', tasks: names.join(', ')))
        end

        it 'keeps the reason of the chat while the chat itself is what fails' do
          organisation.update!(ai_task_tiers: { chat: 'thorough' })
          get organisation_ai_settings_path(organisation)
          expect(page.at_css('[data-access-problem]').text.strip).to eq(I18n.t('shared.ai.unavailable.unsuitable_access'))
        end

        # Counter-probe: the same rung IS offered while its credential is enabled,
        # so the assertion above is about the credential and not about the rung.
        it 'offers the same tier again once the credential is enabled' do
          thorough_credential.update_columns(enabled: true)

          get organisation_ai_settings_path(organisation)

          expect(page.css('#ai_areas option').pluck('value').tally).to eq('fast' => 6, 'thorough' => 6)
        end
      end

      # The rung the org RUNS on, broken: the one every chat message uses.
      context 'and the disabled one IS the active rung' do
        before do
          organisation.update!(ai_package: package, ai_package_tier_key: 'thorough')
          thorough_credential.update_columns(enabled: false)
        end

        it 'names the tier that is gone and cannot send it again' do
          get organisation_ai_settings_path(organisation)

          field = area(:chat).at_css('select')
          expect(field.css('option').map { |option| [option['value'], option.text] })
            .to eq([['', I18n.t!('ai_access.tier_gone', tier: AiPackageTier.default_label('thorough'))],
                    ['fast', "#{package.tier_for('fast').label} · #{package.tier_for('fast').effective_chat_model}"]])
          expect(field.key?('required')).to be(true)
          expect(page.at_css('[data-access-problem]')).to be_present
        end

        it 'says nothing about a defect once the credential works again' do
          thorough_credential.update_columns(enabled: true)

          get organisation_ai_settings_path(organisation)

          expect(area(:chat).at_css('option[selected]')['value']).to eq('thorough')
          expect(page.at_css('[data-access-problem]')).to be_nil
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

        it 'says the helper areas are unavailable instead of promising them' do
          get organisation_ai_settings_path(organisation)

          expect(cells(:ticket_summary)).to eq([I18n.t!('ai_access.unavailable'), '–'])
          expect(area(:chat).at_css('option[selected]')['value']).to eq('thorough')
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

          expect(cells(:ticket_summary).first).to include(AiPackageTier.default_label('fast'))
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

      get_offers

      expect(response.body).to include(
        rendered(I18n.t('views.organisations.ai_settings.packages.card.selection_blocked'))
      )
      expect(response.body).not_to include(%(value="#{package.id}"))
    end

    # Counter-probe: the same package IS offered while the credential works, so
    # the example above is about the credential and not about the package.
    it 'offers the package again once the credential is enabled' do
      package

      get_offers

      expect(response.body).to include(%(value="#{package.id}"))
      expect(response.body).not_to include(
        rendered(I18n.t('views.organisations.ai_settings.packages.card.selection_blocked'))
      )
    end

    it 'withholds a switch if even one saved task would lose its tier on the new package' do
      organisation.update!(ai_task_tiers: { 'meeting_summary' => 'thorough' })
      package.tiers.find_by!(key: 'thorough').destroy!

      get_offers(preview: package.id)

      action = details(package.id).at_css('[data-offer-action]')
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

      get_offers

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

      get_offers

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
    it 'sends the choice through the guided switch, never straight into the write' do
      eu_native_package(name: 'Europäisch')
      system_embedding_credential.update_columns(enabled: false)

      get_offers

      expect(response).to have_http_status(:ok)
      expect(response.body).to include(rendered(I18n.t!('ai_access.before_switch')))
      expect(offers.css('form[method=post]')).to be_empty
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

    get_offers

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
      details(package.id)&.text.to_s
    end

    # The class list of the training badge of THIS card. The existing guard only checks
    # that every value HAS a style, not that it has the right one.
    # Green and red swapped would stay green that way, and on a compliance surface
    # people read the colour before the text.
    def training_badge_classes(package, value)
      label = I18n.t("views.organisations.ai_settings.packages.training_usages.#{value}")
      spans = details(package.id).css('span')
      spans.find { |span| span.text.strip == label }&.[]('class').to_s
    end

    it 'shows the green claim and NO warning where the provider excludes training' do
      package = eu_native_package
      assess(package.embedding_credential, training: AiCredentialContract::TRAINING_EXCLUDED,
                                           retention: AiCredentialContract::RETENTION_NONE)

      get_offers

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

      get_offers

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

      get_offers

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

      get_offers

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

      get_offers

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

      get_offers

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

      get_offers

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

      get_offers

      expect(response.body).to include('Eigener Server')
      AiCredentialContract::TRAINING_USAGES.each do |value|
        expect(response.body).not_to include(training_label(value))
      end
    end

    it 'states plainly where nothing is stored' do
      package = eu_native_package
      assess(package.embedding_credential, training: AiCredentialContract::TRAINING_EXCLUDED,
                                           retention: AiCredentialContract::RETENTION_NONE)

      get_offers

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

      get_offers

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

      get_offers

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

      get_offers

      expect(response).not_to have_http_status(:ok)
      expect(response.body).not_to include('Europäisch')
    end
  end
end
