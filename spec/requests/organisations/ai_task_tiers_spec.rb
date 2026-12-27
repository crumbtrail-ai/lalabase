# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Organisation task tiers', :ci_guard, type: :request do
  let(:package) { create(:ai_package, :with_tiers, active: true) }
  let(:organisation) { create(:organisation, ai_package: package, ai_package_tier_key: 'thorough') }
  let(:admin) { create(:user) }
  let(:path) { update_task_tiers_organisation_ai_settings_path(organisation) }

  before do
    ActsAsTenant.with_tenant(organisation) do
      create(:membership, organisation:, user: admin, role: create(:admin_role, organisation:), active: true)
    end
    sign_in admin
  end

  def fields
    get organisation_ai_settings_path(organisation)
    form = Nokogiri::HTML(response.body).at_css("form[action='#{path}']")
    form.css('input[type=hidden]').to_h { |input| [input['name'], input['value']] }
        .merge('ai_task_tiers' => form.css('select').to_h do |select|
          [select.ancestors('tr').first['data-feature'], select.at_css('option[selected]')['value']]
        end)
  end

  it 'saves the six displayed choices together and identifies the changed task in the protocol' do
    data = fields
    expect(data['ai_task_tiers'].keys).to contain_exactly('chat', 'ask_ai_post', 'meeting_summary', 'meeting_analysis',
                                                          'customer_description', 'glossary_extraction')
    expect(data['ai_task_tiers'].values.uniq).to eq(['thorough'])
    data['ai_task_tiers']['meeting_analysis'] = 'fast'
    post path, params: data
    expect(response).to have_http_status(:see_other)
    expect(organisation.reload.ai_task_tiers).to eq(data['ai_task_tiers'])
    expect(organisation.ai_package_id).to eq(package.id)
    expect(fields['ai_task_tiers']).to eq(data['ai_task_tiers'])
    get organisation_ai_protocol_path(organisation)
    expect(response.body).to include(I18n.t('ai_access.tasks.meeting_analysis'))
  end

  # "Speichern und weiter": the page somebody was on the way to, by its name and never
  # by an address.
  { 'providers' => :providers_organisation_ai_settings_path, 'configuration' => :organisation_ai_configuration_path,
    '' => :organisation_ai_settings_path, 'https://example.org/' => :organisation_ai_settings_path }.each do |page, target|
    it "goes on to #{target} when #{page.inspect} was asked for" do
      data = fields
      data['ai_task_tiers']['chat'] = 'fast'
      post path, params: data.merge(next: page, host: 'example.org')
      expect(response).to redirect_to(public_send(target, organisation))
      expect(flash[:notice]).to eq(I18n.t('ai_access.saved', locale: admin.language_preference))
    end
  end

  %i[helper incomplete scalar].each do |kind|
    it "refuses a #{kind} assignment" do
      data = fields
      correct = data['ai_task_tiers'].merge('chat' => 'fast')
      bad = { helper: correct.merge('ticket_summary' => 'thorough'), incomplete: correct.except('customer_description'), scalar: 'fast' }
      post path, params: data.merge('ai_task_tiers' => bad.fetch(kind))
      expect(flash[:alert]).to be_present
      expect(organisation.reload.ai_task_tiers).to be_empty
    end
  end

  it 'refuses a stale tab' do
    data = fields
    organisation.update!(ai_task_tiers: { 'chat' => 'fast' })
    post path, params: data
    expect(flash[:alert]).to be_present
    expect(organisation.reload.ai_task_tiers).to eq('chat' => 'fast')
  end

  # The signed form proves what was shown, never who sends it.
  { 'a member without admin rights' => :member, 'an admin of another organisation' => :foreign_admin,
    'an admin who was deactivated' => :former_admin, 'somebody who is not signed in' => nil }.each do |sender, kind|
    it "saves nothing for #{sender}, even with the signed form" do
      data = fields
      data['ai_task_tiers']['chat'] = 'fast'
      sign_out admin
      sign_in(person(kind)) if kind
      post path, params: data
      expect(response).to have_http_status(:redirect)
      expect(response).not_to redirect_to(organisation_ai_settings_path(organisation))
      expect(organisation.reload.ai_task_tiers).to be_empty
      expect(ActsAsTenant.without_tenant { Activity.where(action: AiProtocolActions::TIER_SELECTED) }).to be_empty
    end
  end

  def person(kind)
    home = kind == :foreign_admin ? create(:organisation) : organisation
    create(:user).tap do |user|
      ActsAsTenant.with_tenant(home) do
        role = case kind
               when :member then create(:role, organisation: home)
               when :foreign_admin then create(:admin_role, organisation: home)
               when :former_admin then admin.memberships.sole.role
               end
        create(:membership, organisation: home, user:, role:, active: kind != :former_admin)
      end
    end
  end
end
