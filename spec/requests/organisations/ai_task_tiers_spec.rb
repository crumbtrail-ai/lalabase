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
        .merge('ai_task_tiers' => form.css('input[type=radio][checked]').to_h do |input|
          [input.ancestors('tr').first['data-feature'], input['value']]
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

  it 'rejects a non-admin even with the signed form' do
    data = fields
    user = create(:user)
    ActsAsTenant.with_tenant(organisation) do
      create(:membership, organisation:, user:, role: create(:role, organisation:), active: true)
    end
    sign_in user
    data['ai_task_tiers']['chat'] = 'fast'
    post path, params: data
    expect(organisation.reload.ai_task_tiers).to be_empty
    expect(response).not_to have_http_status(:ok)
  end
end
