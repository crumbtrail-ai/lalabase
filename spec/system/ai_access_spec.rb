# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Comparing AI providers and saving task tiers', :ci_guard, type: :system do
  let(:organisation) { create(:organisation, name: 'Feldstudio', ai_enabled: true) }
  let(:admin) { create(:user, language_preference: 'de') }
  let(:current) { publish('OpenAI', :non_eu) }
  let(:alternative) { publish('Mistral AI', :eu_native) }
  let(:foreign) { publish('Vertex AI', :eu_region_foreign_provider) }
  let(:path) { organisation_ai_settings_path(organisation) }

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
    organisation.update!(ai_package: current, ai_package_tier_key: 'thorough')
    alternative
    publish('IONOS', :eu_native)
    foreign
    publish('OVHcloud', :eu_provider_foreign_region)
    sign_in admin
  end

  def preview(package)
    find("[data-access-choice='#{package.id}']").click
    expect(page).to have_css("[data-access-panel='#{package.id}'] h3", text: package.name)
  end

  def selected(feature, key)
    "[data-feature='#{feature}'] input[value='#{key}']"
  end

  def check_width
    expect(page.evaluate_script('document.documentElement.scrollWidth <= window.innerWidth')).to be(true)
  end

  it 'keeps every row, previews excluded providers and preserves edits when comparing' do
    page.current_window.resize_to(1440, 1050)
    visit path
    expect(page).to have_css('[data-offer]', count: 4)
    expect(page).to have_css('[data-filtered=true][data-offer]', count: 2)
    expect(page).to have_css('[data-tier-switch] input', count: 12)
    expect(page).to have_no_css('[data-save-actions]')
    check_width
    find(selected('chat', 'fast')).click
    preview(foreign)
    expect(page).to have_css('[data-exclusion]', text: 'Firmensitz')
    expect(page).to have_no_css('[data-offer-action]')
    click_button 'Filter ändern'
    find('#provider_scope').click
    click_button 'Fertig'
    expect(page).to have_css('[data-offer]', count: 4)
    expect(page).to have_css('[data-offer][data-filtered=true]', count: 1)
    expect(page).to have_css('[data-offer-action]')
    preview(alternative)
    find('[data-pane=tasks]').click
    expect(page).to have_text(I18n.t('ai_access.pending_hint'))
    expect(page).to have_no_css('[data-tier-switch]')
    find('[data-contents=tasks] [data-pane=details]').click
    find('[data-offer-action] :is(button,a)').click
    expect(page).to have_css('dialog[open]', text: 'Gründlich → Schnell & günstig')
    click_button 'Zurück'
    preview(current)
    find('[data-pane=tasks]').click
    expect(page).to have_css("#{selected('chat', 'fast')}:checked")
    click_button 'Änderungen speichern'
    expect(page).to have_text(I18n.t('ai_access.saved'))
    expect(organisation.reload.ai_task_tiers['chat']).to eq('fast')
    expect(organisation.ai_task_tiers['meeting_analysis']).to eq('thorough')
    visit path
    expect(page).to have_css("#{selected('chat', 'fast')}:checked")
    expect(page).to have_no_css('[data-save-actions]')
  end

  it 'keeps the selected alternative open after changing filters and reloading' do
    page.current_window.resize_to(1120, 900)
    visit path
    preview(foreign)
    click_button 'Filter ändern'
    find('#provider_scope').click
    find('#provider_scope').send_keys(:escape)
    expect(page).to have_no_css('[data-filter][open]')
    expect(page).to have_css('[data-offer-action]')
    page.refresh
    expect(page).to have_css("[data-access-panel='#{foreign.id}'] [data-offer-action]")
    find('[data-filter] summary').click
    find('#provider_scope').click
    expect(page).to have_css('[data-exclusion]', text: 'Firmensitz')
    expect(page).to have_no_css('[data-offer-action]')
    find('#provider_scope').send_keys(:escape)
    expect(page).to have_css('[data-chooser-chip=packages]', text: current.name)
    check_width
  end

  %w[save discard].each do |decision|
    it "can #{decision} pending edits and continue comparing without silently changing package" do
      page.current_window.resize_to(1360, 980)
      visit path
      find(selected('meeting_summary', 'fast')).click
      preview(alternative)
      find('[data-offer-action] :is(button,a)').click
      expect(page).to have_css('dialog[open]')
      if decision == 'save'
        click_button 'Speichern und weiter'
        expect(page).to have_text(I18n.t('ai_access.saved'))
        expect(page).to have_css("[data-access-panel='#{alternative.id}']")
        expect(organisation.reload.ai_task_tiers['meeting_summary']).to eq('fast')
      else
        click_button 'Verwerfen und weiter'
        expect(page).to have_no_css('dialog[open]')
        expect(page).to have_no_css('[data-pending]')
        expect(page).to have_css("[data-access-panel='#{alternative.id}'] [data-offer-action] button:focus")
        preview(current)
        expect(page).to have_css("#{selected('meeting_summary', 'thorough')}:checked")
        expect(page).to have_no_css('[data-save-actions]')
        expect(organisation.reload.ai_task_tiers).to be_empty
      end
      expect(organisation.ai_package_id).to eq(current.id)
    end
  end

  it 'requires a replacement for every task on a retired model before saving' do
    page.current_window.resize_to(1360, 980)
    disabled = create(:ai_credential, enabled: false)
    current.tier_for('thorough').update_columns(chat_credential_id: disabled.id)
    visit path
    expect(page).to have_css('[data-repair]')
    expect(page).to have_css('[data-tier-switch] input:checked:disabled', count: 6)
    find(selected('chat', 'fast')).click
    click_button 'Änderungen speichern'
    expect(page).to have_css('[data-tier-switch] input:invalid:focus')
    expect(organisation.reload.ai_task_tiers).to be_empty
    all('[data-tier-switch] input:enabled:not(:checked)', count: 5).each(&:click)
    expect(page).to have_no_css('[data-repair]')
    click_button 'Änderungen speichern'
    expect(page).to have_text(I18n.t('ai_access.saved'))
    expect(organisation.reload.ai_task_tiers.values).to eq(['fast'] * 6)
  end

  it 'keeps all 15 features readable on a phone and returns to the selected provider' do
    page.driver.browser.execute_cdp('Emulation.setDeviceMetricsOverride', width: 360, height: 820, deviceScaleFactor: 1, mobile: true)
    visit path
    expect(page).to have_css('[data-offer]', count: 4)
    check_width
    preview(current)
    check_width
    all('details[data-fixed] summary', count: 3).each(&:click)
    expect(page).to have_css('[data-feature]', count: 15)
    expect(page).to have_no_css('[data-fixed] input')
    check_width
    find('.ai-access__mobile a').click
    preview(alternative)
    expect(page).to have_css('.ai-access__mobile', text: current.name)
    check_width
  ensure
    page.driver.browser.execute_cdp('Emulation.clearDeviceMetricsOverride')
  end
end
