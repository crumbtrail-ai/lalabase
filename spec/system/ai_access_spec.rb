# frozen_string_literal: true

require 'rails_helper'

# What:  the pages of the AI access in a browser: the table of the areas with its save bar
#        and the question before unsaved choices are left, the lane beside it that sets up
#        "Inhalte finden" and "Diktieren", and the comparison with its filter.
# Why:   request specs read the markup. What a click does to it (a row that cannot be
#        opened, a draft that survives a question, a table that can still be read beside
#        the lane) only a browser shows.
RSpec.describe 'The AI access in a browser', :ci_guard, type: :system do
  let(:organisation) { create(:organisation, name: 'Feldstudio', ai_enabled: true) }
  let(:admin) { create(:user, language_preference: 'de') }
  let(:current) { publish('OpenAI', :non_eu) }
  let(:alternative) { publish('Mistral AI', :eu_native) }
  let(:foreign) { publish('Vertex AI', :eu_region_foreign_provider) }
  let(:path) { organisation_ai_settings_path(organisation) }
  let(:comparison) { providers_organisation_ai_settings_path(organisation) }

  def publish(name, jurisdiction)
    seat, region = AiPackage::JURISDICTION_MATRIX.key(jurisdiction.to_s)
    credential = create(:ai_credential, company_domicile: seat ? 'eu' : 'non_eu', region: region ? 'eu' : 'us')
    package = build(:ai_package, name:, jurisdiction: jurisdiction.to_s, processing_region: region ? 'eu' : 'us',
                                 embedding_credential: credential, active: true)
    AiPackageTier::KEYS.each_with_index do |key, index|
      package.tiers << build(:ai_package_tier, ai_package: package, key:, chat_credential: credential,
                                               chat_model: "example-#{key}", position: index, label: AiPackageTier.default_label(key))
    end
    package.save!
    package
  end

  before do
    driven_by :selenium_chrome_headless_full
    ActsAsTenant.with_tenant(organisation) do
      create(:membership, organisation:, user: admin, role: create(:admin_role, organisation:), active: true)
    end
    sign_in admin
  end

  def text(key, **) = I18n.t("ai_access.#{key}", **)

  def check_width
    expect(page.evaluate_script('document.documentElement.scrollWidth <= window.innerWidth')).to be(true)
  end

  def phone(width: 360, height: 820)
    page.driver.browser.execute_cdp('Emulation.setDeviceMetricsOverride', width:, height:, deviceScaleFactor: 1, mobile: true)
    yield
  ensure
    page.driver.browser.execute_cdp('Emulation.clearDeviceMetricsOverride')
  end

  def row(package) = find("[data-offer='#{package.id}']")
  def details(package) = "#offer_#{package.id}"

  def expect_no_bar
    expect(page).to have_no_css('.ai-access__save')
  end

  describe 'the areas of a package' do
    before { organisation.update!(ai_package: current, ai_package_tier_key: 'thorough') }

    it 'counts what differs from the stored choice, takes it back and saves it' do
      page.current_window.resize_to(1440, 1050)
      visit path
      wait_for_stimulus('#ai_access', 'ai-access')
      expect(page).to have_css('#ai_areas select', count: 6)
      expect(page).to have_css('#ai_areas [data-feature]', count: 15)
      expect_no_bar
      check_width

      select 'Schnell & günstig · example-fast', from: 'area_chat'
      expect(page).to have_css('.ai-access__save [role=status]', text: text('changes.one'))
      expect(page).to have_css('[data-area-dot]', count: 1)
      select 'Schnell & günstig · example-fast', from: 'area_meeting_analysis'
      expect(page).to have_css('.ai-access__save [role=status]', text: '2 Änderungen')
      # Back to what is stored is no change.
      select 'Gründlich · example-thorough', from: 'area_meeting_analysis'
      expect(page).to have_css('.ai-access__save [role=status]', text: text('changes.one'))

      click_button text('discard')
      expect_no_bar
      expect(page).to have_no_css('[data-area-dot]')
      expect(find('#area_chat').value).to eq('thorough')

      select 'Schnell & günstig · example-fast', from: 'area_chat'
      click_button text('save')
      expect(page).to have_text(text('saved'))
      expect(organisation.reload.ai_task_tiers).to include('chat' => 'fast', 'meeting_analysis' => 'thorough')
      expect(find('#area_chat').value).to eq('fast')
      expect_no_bar
    end

    it 'asks before an unsaved choice is left, and "back" keeps it' do
      visit path
      wait_for_stimulus('#ai_access', 'ai-access')
      select 'Schnell & günstig · example-fast', from: 'area_meeting_summary'
      click_link text('change')
      expect(page).to have_css('dialog[open] li', text: 'Gründlich · example-thorough → Schnell & günstig · example-fast')
      click_button text('pending_return')
      expect(page).to have_no_css('dialog[open]')
      expect(find('#area_meeting_summary').value).to eq('fast')
      expect(page).to have_current_path(path)
      expect(organisation.reload.ai_task_tiers).to be_empty
    end

    { save: 'fast', discard: nil }.each do |decision, stored|
      it "can #{decision} the choice and go on to the comparison" do
        visit path
        wait_for_stimulus('#ai_access', 'ai-access')
        select 'Schnell & günstig · example-fast', from: 'area_meeting_summary'
        click_link text('change')
        click_button text(decision == :save ? 'save_continue' : 'drop_continue')
        expect(page).to have_css('#ai_offers')
        expect(page).to have_current_path(comparison)
        expect(organisation.reload.ai_task_tiers['meeting_summary']).to eq(stored)
        expect(organisation.ai_package_id).to eq(current.id)
      end
    end

    it 'gives a button that writes a click of its own once the choice is dropped' do
      allow(Lalabase::Llm::ConnectionCheck).to receive(:call)
      visit path
      wait_for_stimulus('#ai_access', 'ai-access')
      select 'Schnell & günstig · example-fast', from: 'area_chat'
      click_button text('check_now')
      expect(page).to have_css('dialog[open]')
      expect(page).to have_no_button(text('save_continue'))
      click_button text('drop_continue')
      expect(page).to have_no_css('dialog[open]')
      expect_no_bar
      expect(page.evaluate_script('document.activeElement.textContent.trim()')).to eq(text('check_now'))
      expect(Lalabase::Llm::ConnectionCheck).not_to have_received(:call)
    end

    it 'asks for a replacement in every area whose tier is gone' do
      disabled = create(:ai_credential, enabled: false)
      current.tier_for('thorough').update_columns(chat_credential_id: disabled.id)
      visit path
      wait_for_stimulus('#ai_access', 'ai-access')
      gone = text('tier_gone', tier: 'Gründlich')
      expect(page).to have_select('area_chat', selected: gone)
      select 'Schnell & günstig · example-fast', from: 'area_chat'
      click_button text('save')
      expect(page).to have_css('#ai_areas select:invalid:focus')
      expect(organisation.reload.ai_task_tiers).to be_empty

      AiTaskTiers.keys.without('chat').each { |area| select 'Schnell & günstig · example-fast', from: "area_#{area}" }
      click_button text('save')
      expect(page).to have_text(text('saved'))
      expect(organisation.reload.ai_task_tiers.values).to eq(['fast'] * 6)
    end

    it 'shows every area on a phone and keeps the save bar above the bottom bar' do
      phone do
        visit path
        wait_for_stimulus('#ai_access', 'ai-access')
        expect(page).to have_css('#ai_areas [data-feature]', count: 15)
        check_width
        select 'Schnell & günstig · example-fast', from: 'area_chat'
        check_width
        covered = page.evaluate_script(<<~JS)
          (() => {
            const box = document.querySelector('.ai-access__save button[type=submit]').getBoundingClientRect()
            return !document.elementFromPoint(box.x + box.width / 2, box.y + box.height / 2)?.closest('.ai-access__save')
          })()
        JS
        expect(covered).to be(false)
        click_button text('save')
        expect(page).to have_text(text('saved'))
        expect(organisation.reload.ai_task_tiers['chat']).to eq('fast')
      end
    end
  end

  describe 'the models of an own key' do
    before do
      organisation.update!(ai_provider: 'anthropic', ai_access_token: "sk-ant-#{'a' * 95}", preferred_chat_model: 'claude-opus-5-5')
      stub_ai_model_list(['claude-opus-5-5', 'Claude Opus 5.5'], ['claude-haiku-4-5', 'Claude Haiku 4.5'])
      allow(Lalabase::Llm::ConnectionCheck).to receive(:call)
        .and_return(Lalabase::Llm::ConnectionCheck::Result.new(outcome: :ok, provider_name: 'anthropic'))
    end

    it 'takes one model for everything and another one for a single area' do
      visit path
      wait_for_stimulus('#ai_access', 'ai-access')
      expect(page).to have_select('standard_model', selected: 'Claude Opus 5.5')
      expect(page).to have_select('area_meeting_summary', selected: text('standard'))
      select 'Claude Haiku 4.5', from: 'area_meeting_summary'
      click_button text('save_and_check')
      expect(page).to have_text(I18n.t('flash.ai_settings.connection_success', provider: 'Anthropic (Claude)'))
      expect(organisation.reload).to have_attributes(preferred_chat_model: 'claude-opus-5-5',
                                                     ai_task_models: { 'meeting_summary' => 'claude-haiku-4-5' })

      # The areas without a choice of their own follow the standard model.
      select 'Claude Haiku 4.5', from: 'standard_model'
      select text('standard'), from: 'area_meeting_summary'
      expect(page).to have_css('.ai-access__save [role=status]', text: '2 Änderungen')
      click_button text('save_and_check')
      expect(page).to have_select('standard_model', selected: 'Claude Haiku 4.5')
      expect_no_bar
      expect(organisation.reload).to have_attributes(preferred_chat_model: 'claude-haiku-4-5', ai_task_models: {})
    end
  end

  # "Inhalte finden" and "Diktieren" are set up beside the table, where their rows stand
  # (management_lane_controller.js).
  describe 'the lane beside the table' do
    let(:lane) { '.management-lane' }
    let(:question) { I18n.t('views.organisations.shared.management_lane.discard', name: text('finding.title')) }

    before do
      organisation.update!(ai_provider: 'anthropic', ai_access_token: "sk-ant-#{'a' * 95}", preferred_chat_model: 'claude-opus-5-5')
      stub_ai_model_list(['claude-opus-5-5', 'Claude Opus 5.5'], ['claude-haiku-4-5', 'Claude Haiku 4.5'])
      allow(Lalabase::Llm::Factory).to receive(:own_embedding_check).and_return(1536)
    end

    def visit_access
      visit path
      wait_for_stimulus('.management-split', 'management-lane')
    end

    def open_finding = within('#ai_finding') { click_link text('finding.set_up') }
    def open_dictation = within('#ai_dictation') { click_link text('edit') }

    # The rows with a surface of their own. A head has no name here and would be a nil.
    def tinted
      page.evaluate_script(<<~JS)
        [...document.querySelectorAll('#ai_areas tr')]
          .filter(row => getComputedStyle(row).backgroundColor !== 'rgba(0, 0, 0, 0)').map(row => row.dataset.feature)
      JS
    end

    def focused = page.evaluate_script('document.activeElement.id')

    def box(selector)
      page.evaluate_script("(box => [box.left, box.top, box.width, box.height].map(Math.round))(document.querySelector('#{selector}').getBoundingClientRect())")
    end

    it 'opens from the head of a group, says which rows it is about and gives the focus back' do
      visit_access
      expect(tinted).to be_empty

      open_finding
      expect(page).to have_css("#{lane}:focus h2", text: text('finding.title'))
      expect(tinted).to eq(%w[content_indexing semantic_search repository_indexing])

      open_dictation
      expect(page).to have_css("#{lane}:focus h2", text: text('dictation.title'))
      expect(tinted).to eq(%w[dictation])

      find(lane).send_keys(:escape)
      expect(page).to have_no_css(lane)
      expect(tinted).to be_empty
      expect(focused).to eq('ai_dictation_link')

      # The same link again closes what it opened.
      open_finding
      expect(page).to have_css("#{lane}:focus h2", text: text('finding.title'))
      open_finding
      expect(page).to have_no_css(lane)
      expect(focused).to eq('ai_finding_link')
    end

    it 'asks before a typed key is thrown away, and stores what answered' do
      visit_access
      open_finding
      expect(page).to have_no_field('embedding_api_base')
      expect(page).to have_css('.ai-access__flow dt', text: 'OpenAI')

      select text('finding.form.compatible'), from: 'embedding_provider'
      expect(page).to have_field('embedding_api_base').and have_field('embedding_model')
      expect(page).to have_no_css('.ai-access__flow dt', text: 'OpenAI')
      fill_in 'embedding_access_token', with: 'sk-typed-and-left'
      dismiss_confirm(question) { click_link text('cancel') }
      expect(find_field('embedding_access_token').value).to eq('sk-typed-and-left')
      accept_confirm(question) { click_link text('cancel') }
      expect(page).to have_no_css(lane)

      # The access in force opens the same lane, which starts from what is stored.
      within('[data-current-access]') { click_link text('finding.set_up') }
      expect(find_field('embedding_access_token').value).to eq('')
      expect(page).to have_select('embedding_provider', selected: 'OpenAI')
      expect(page).to have_no_field('embedding_api_base')
      fill_in 'embedding_access_token', with: 'sk-search-key-0000000000000000'
      click_button text('finding.form.submit')

      expect(page).to have_text(I18n.t('flash.ai_search_access.saved'))
      expect(page).to have_no_css(lane)
      expect(page).to have_css('#ai_finding [data-feature=semantic_search]', text: 'OpenAI (GPT)')
      expect(page).to have_no_css('[data-current-access]', text: text('finding.title'))
      expect(page.html).not_to include('sk-search-key')
      expect(organisation.reload).to have_attributes(embedding_provider: 'openai', embedding_dims: 1536,
                                                     embedding_access_token: 'sk-search-key-0000000000000000')
    end

    it 'stays open with the reason where the access was refused' do
      allow(Lalabase::Llm::Factory).to receive(:own_embedding_check).and_raise(Lalabase::Llm::Provider::AuthError.new('no'))
      visit_access
      open_finding
      fill_in 'embedding_access_token', with: 'sk-search-key-0000000000000000'
      click_button text('finding.form.submit')

      expect(page).to have_css("#{lane} [role=alert]:focus", text: I18n.t('services.actors.save_ai_search_access.key_rejected'))
      expect(find_field('embedding_access_token').value).to eq('')
      expect(tinted).to eq(%w[content_indexing semantic_search repository_indexing])
      expect(organisation.reload.embedding_access_token).to be_nil
    end

    it 'opens beside unsaved models, and neither side loses what the other one sends' do
      visit_access
      select 'Claude Haiku 4.5', from: 'area_chat'
      open_finding
      fill_in 'embedding_access_token', with: 'sk-search-key-0000000000000000'
      expect(find('#area_chat').value).to eq('claude-haiku-4-5')

      # Both saves draw the page again, so each asks about the other side.
      dismiss_confirm(question) { click_button text('save_and_check') }
      expect(find('#area_chat').value).to eq('claude-haiku-4-5')
      click_button text('finding.form.submit')
      expect(page).to have_css('dialog[open] li', text: 'Claude Haiku 4.5')
      click_button text('pending_return')
      expect(find_field('embedding_access_token').value).to eq('sk-search-key-0000000000000000')
      expect(organisation.reload).to have_attributes(embedding_access_token: nil, ai_task_models: {})

      click_button text('finding.form.submit')
      click_button text('drop_continue')
      click_button text('finding.form.submit')
      expect(page).to have_text(I18n.t('flash.ai_search_access.saved'))
      expect(organisation.reload).to have_attributes(embedding_access_token: 'sk-search-key-0000000000000000', ai_task_models: {})
    end

    it 'stores who hears, and the row says it' do
      visit_access
      open_dictation
      expect(page).to have_checked_field('choice', with: 'standard')
      choose 'choice', option: 'off'
      click_button text('dictation.save')

      expect(page).to have_text(I18n.t('flash.ai_dictation_access.saved'))
      expect(page).to have_no_css(lane)
      expect(page).to have_css('#ai_dictation [data-feature=dictation]', text: text('dictation.kinds.off'))
      expect(organisation.reload.dictation_way).to eq('off')
    end

    it 'says what a package does, with nothing to fill in' do
      organisation.update!(ai_package: current, ai_package_tier_key: 'thorough')
      visit_access
      within('#ai_finding') { click_link text('finding.show') }

      expect(page).to have_css("#{lane} .ai-access__examples li", count: 4)
      expect(page).to have_no_css("#{lane} form")
      click_link I18n.t('views.common.close')
      expect(page).to have_no_css(lane)
      expect(focused).to eq('ai_finding_link')
    end

    # The lane takes its room from the table. That keeps its columns as long as they can be
    # read, then it becomes the list of the phone, and what was clicked stays where it was.
    { 1440 => true, 1230 => true, 1100 => false }.each do |width, columns|
      it "leaves a table that can be read at #{width} pixels" do
        page.current_window.resize_to(width, 900)
        visit_access
        page.scroll_to(find('#ai_finding_link'), align: :center)
        before = box('#ai_finding_link')[1]
        open_finding
        expect(page).to have_css('#ai_finding_form')
        wait_until_still(lane)

        expect(box('#ai_areas thead')[2] > 1).to be(columns)
        expect(box('#ai_finding_link')[1]).to be_within(2).of(before)
        expect(page.evaluate_script(<<~JS)).to be(true)
          [...document.querySelectorAll('#ai_areas tbody :is(th, td)')].every(cell => cell.scrollWidth <= cell.clientWidth + 1)
        JS
        check_width
      end
    end

    it 'covers the page on a phone, and the question about unsaved models covers the lane' do
      phone(width: 390, height: 844) do
        visit_access
        select 'Claude Haiku 4.5', from: 'area_chat'
        open_dictation
        wait_until_still(lane)
        expect(box(lane)).to eq([0, 0, 390, 844])
        check_width

        choose 'choice', option: 'off'
        click_button text('dictation.save')
        click_button text('pending_return')
        click_link I18n.t('buttons.back_to_list')
        expect(page).to have_no_css(lane)
        expect(focused).to eq('ai_dictation_link')
        expect(box('#ai_dictation_link')[1]).to be_between(0, 844)
        expect(find('#area_chat').value).to eq('claude-haiku-4-5')
        expect(organisation.reload.dictation_way).to be_nil
      end
    end
  end

  # OpenAI over the platform beside an own key there (Embeddings::PlatformOffers).
  describe 'setting up "Inhalte finden" over the platform' do
    let(:search) { create(:ai_credential, region: 'eu') }

    before do
      create(:ai_package, :offering_search, embedding_credential: search)
      organisation.update!(ai_provider: 'anthropic', ai_access_token: "sk-ant-#{'a' * 95}", preferred_chat_model: 'claude-opus-5-5')
      stub_ai_model_list(['claude-opus-5-5', 'Claude Opus 5.5'])
      allow(Lalabase::Llm::Factory).to receive_messages(platform_embedding_check: 1536, own_embedding_check: 1024)
    end

    def open_form
      visit path
      wait_for_stimulus('.management-split', 'management-lane')
      within('#ai_finding') { click_link text('finding.set_up') }
    end

    def expect_recipient(key) = expect(page).to(have_css('.ai-access__flow dt', text: text("finding.form.#{key}", provider: 'OpenAI')))

    it 'needs no key, names the recipient and the credits, and follows every choice' do
      open_form
      expect(page).to have_checked_field(text('finding.form.via_platform'))
      expect(page).to have_no_field('embedding_access_token')
      expect_recipient('flow_platform')
      # Counted once somebody looks at it, and the lane is longer than the window.
      page.scroll_to(find('#ai_finding_usage'), align: :center)
      expect(page).to have_css('#ai_finding_estimate', text: text('finding.form.usage_nothing'))

      choose text('own')
      expect(page).to have_field('embedding_access_token').and have_no_css('#ai_finding_usage')
      expect_recipient('flow_own')

      select text('finding.form.compatible'), from: 'embedding_provider'
      expect(page).to have_no_field(text('finding.form.via_platform')).and have_field('embedding_api_base')
      select 'OpenAI', from: 'embedding_provider'
      expect(page).to have_checked_field(text('own')).and have_no_field('embedding_api_base')

      choose text('finding.form.via_platform')
      expect_recipient('flow_platform')
      click_button text('finding.form.submit')
      expect(page).to have_text(I18n.t('flash.ai_search_access.saved'))
      expect(organisation.reload).to have_attributes(embedding_credential_id: search.id, embedding_access_token: nil)

      within('#ai_finding') { click_link text('edit') }
      expect(page).to have_css('.management-lane__head', text: text('finding.via_platform', provider: 'OpenAI (GPT)'))
    end

    it 'starts from what is stored again after "Abbrechen"' do
      open_form
      choose text('own')
      fill_in 'embedding_access_token', with: 'sk-typed-and-left'
      accept_confirm { click_link text('cancel') }
      within('#ai_finding') { click_link text('finding.set_up') }
      expect(page).to have_checked_field(text('finding.form.via_platform'))
      expect(page).to have_no_field('embedding_access_token')
      expect_recipient('flow_platform')
    end

    it 'fits on a phone' do
      phone do
        open_form
        expect(page).to have_checked_field(text('finding.form.via_platform'))
        check_width
        choose text('own')
        check_width
      end
    end
  end

  describe 'the comparison' do
    before do
      organisation.update!(ai_package: current, ai_package_tier_key: 'thorough')
      alternative
      publish('IONOS', :eu_native)
      foreign
    end

    it 'switches off the rows that do not match and opens the others in place' do
      page.current_window.resize_to(1120, 900)
      visit comparison
      wait_for_stimulus('.ai-access__offers-frame', 'ai-offers')
      expect(page).to have_css('[data-offer]', count: 5)
      expect(page).to have_css('[data-offer][data-filtered=true]', count: 2)
      expect(page).to have_text(text('greyed'))
      check_width

      # The whole row is switched off, not only its link.
      row(foreign).click
      expect(page).to have_no_css(details(foreign))
      expect(page).to have_no_css('[aria-expanded=true][aria-controls^=offer_]')

      row(alternative).click
      expect(page).to have_css("#{details(alternative)} [data-offer-action]")
      expect(page).to have_current_path(/preview=#{alternative.id}/)

      uncheck text('seat_check')
      expect(page).to have_css('[data-offer][data-filtered=true]', count: 1)
      expect(page).to have_css(details(alternative))
      click_link foreign.name
      expect(page).to have_css("#{details(foreign)} [data-offer-action]")
      expect(page).to have_no_css(details(alternative))

      page.refresh
      expect(page).to have_css("#{details(foreign)} [data-offer-action]")
      expect(page).to have_unchecked_field(text('seat_check'))
      wait_for_stimulus('.ai-access__offers-frame', 'ai-offers')

      # A row the filter switches off closes.
      check text('seat_check')
      expect(page).to have_css("[data-offer='#{foreign.id}'][data-filtered=true]")
      expect(page).to have_no_css(details(foreign))
      uncheck text('seat_check')
      uncheck text('processing_check')
      expect(page).to have_no_css('[data-filtered=true]')
      expect(page).to have_no_text(text('greyed'))
      expect(row(current)).to have_text(text('is_current'))
      expect(organisation.reload.ai_package_id).to eq(current.id)
    end

    it 'opens a row with the keyboard and closes it again' do
      visit comparison
      wait_for_stimulus('.ai-access__offers-frame', 'ai-offers')
      find_link(alternative.name).send_keys(:enter)
      expect(page).to have_css(details(alternative))
      find_link(alternative.name).send_keys(:enter)
      expect(page).to have_no_css(details(alternative))
      expect(page).to have_no_current_path(/preview=/)
    end

    it 'fits on a phone, closed and open' do
      phone do
        visit comparison
        wait_for_stimulus('.ai-access__offers-frame', 'ai-offers')
        expect(page).to have_css('[data-offer]', count: 5)
        check_width
        click_link alternative.name
        expect(page).to have_css("#{details(alternative)} [data-offer-action]")
        check_width
      end
    end
  end

  it 'starts with the comparison while nothing is set up' do
    organisation.update!(ai_enabled: false)
    alternative
    visit path
    wait_for_stimulus('.ai-access__offers-frame', 'ai-offers')
    expect(page).to have_text(text('choose_lead'))
    expect(page).to have_no_css('#ai_access')
    click_link alternative.name
    # The first index is filled as well, so the choice is confirmed on its own page.
    within(details(alternative)) { click_link text('choose_with_check', name: alternative.name) }
    click_button I18n.t('views.organisations.ai_settings.packages.switch.confirm_button')
    expect(page).to have_css('[data-current-access=package]', text: alternative.name)
    expect(organisation.reload.ai_package_id).to eq(alternative.id)
  end
end
