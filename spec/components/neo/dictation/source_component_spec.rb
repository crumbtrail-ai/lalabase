# frozen_string_literal: true

require 'rails_helper'

# Whose speech recognition listens: the organisation's part of the microphone button,
# invisible. Pinned here: it names its own organisation, the service is named before
# anybody speaks and only where there is one, the key is the one the channel asks for,
# where no service listens the browser is named with the one language it hears, and
# the notice leads to the AI area only whoever may open it.
RSpec.describe Neo::Dictation::SourceComponent, type: :component do
  let(:organisation) { create(:organisation, ai_enabled: true) }
  let(:admin) { member_with(Role::ACCOUNT_ADMIN_TITLE) }
  let(:member) { member_with('Mitarbeit') }
  let(:source) { page.find('[data-neo-dictation-target="source"]', visible: :all) }
  # Read from the markup as it was written: an HTML5 parser keeps what a template
  # holds outside the tree.
  let(:notice) { Capybara.string(rendered_content[%r{<template>(.*)</template>}m, 1]) }

  def member_with(title)
    create(:user).tap do |user|
      ActsAsTenant.with_tenant(organisation) do
        create(:membership, user: user, organisation: organisation, role: create(:role, organisation: organisation, title: title))
      end
    end
  end

  def render_source(user: admin)
    render_inline(described_class.new(organisation: organisation, user: user))
  end

  context 'where somebody can dictate' do
    before { create(:ai_credential, :speech) }

    it 'names its organisation and the service, with the key the channel asks for' do
      render_source
      recipient = Lalabase::Llm::Factory.speech_recipient(organisation)

      expect(source[:hidden]).to be_present
      expect(source['data-organisation']).to eq(organisation.id)
      expect(source['data-available']).to eq('true')
      expect(source['data-way']).to eq('service')
      expect(source['data-language']).to be_nil
      expect(source['data-recipient']).to eq(recipient.key)
      expect(source['data-consent-text']).to eq(I18n.t('components.dictation.consent.text', provider: recipient.label, raise: true))
      expect(source['data-recording-text']).to eq(I18n.t('components.dictation.recording', provider: recipient.label, raise: true))
      expect(recipient.label).to include('Mistral')
      expect(page).to have_no_css('template', visible: :all)
    end
  end

  context 'where no service listens' do
    it 'names the browser, the language it hears and that nothing is sent' do
      render_source

      expect(source['data-available']).to eq('true')
      expect(source['data-way']).to eq('device')
      expect(source['data-language']).to eq('de-DE')
      expect(source['data-recipient']).to eq('device:de-DE')
      expect(source['data-max-seconds']).to eq(Dictations::Session::MAX_SECONDS.to_s)
      expect(source['data-consent-text']).to eq(I18n.t('components.dictation.device.consent', language: 'Deutsch', raise: true))
      expect(source['data-recording-text']).to eq(I18n.t('components.dictation.device.recording', raise: true))
      expect(page).to have_no_css('template', visible: :all)
    end

    it 'asks the browser for the language of the page' do
      I18n.with_locale(:en) { render_source }

      expect(source['data-language']).to eq('en-US')
      expect(source['data-recipient']).to eq('device:en-US')
      expect(source['data-consent-text']).to include('English')
    end

    it 'names the browser too where the organisation chose it beside a service' do
      create(:ai_credential, :speech)
      organisation.update!(dictation_way: 'device')
      render_source

      expect(source['data-way']).to eq('device')
      expect(source['data-recipient']).to eq('device:de-DE')
    end
  end

  context 'where nobody dictates' do
    before { organisation.update!(dictation_way: 'off') }

    it 'names no service and no browser, and says why in the sentence of the registry' do
      render_source

      expect(source['data-available']).to eq('false')
      expect(source['data-way']).to eq('none')
      expect([source['data-recipient'], source['data-language'], source['data-consent-text'], source['data-recording-text']]).to all(be_nil)
      expect(notice).to have_text(I18n.t('components.dictation.unavailable.intro', raise: true))
      expect(notice).to have_text(I18n.t('shared.ai.unavailable.dictation_off', raise: true))
      expect(notice).to have_text(Lalabase::Llm::FeatureRegistry.unavailable_hint(organisation.ai_available_for?(:dictation), organisation))
    end

    it 'leads whoever may open the AI area there, whatever the tenant is, and nobody else' do
      ActsAsTenant.with_tenant(create(:organisation)) { render_source(user: admin) }
      link = notice.find_link(I18n.t('components.dictation.unavailable.link', raise: true))
      expect([link[:href], link[:target]]).to eq(["/org/#{organisation.to_param}/ai", '_blank'])

      render_source(user: member)
      expect(Capybara.string(rendered_content[%r{<template>(.*)</template>}m, 1])).to have_no_css('a')
    end
  end

  it 'hears nothing in the browser while the AI of the organisation is off' do
    organisation.update!(ai_enabled: false)
    render_source

    expect(source['data-available']).to eq('false')
    expect(source['data-way']).to eq('none')
    expect(notice).to have_text(I18n.t('components.dictation.unavailable.intro', raise: true))
  end

  it 'hears nothing in the public demo, the browser included' do
    organisation.update!(dictation_way: 'device')
    allow(Lalabase::Demo).to receive(:enabled?).and_return(true)
    render_source

    expect(source['data-available']).to eq('false')
    expect(source['data-way']).to eq('none')
    expect(source['data-recipient']).to be_nil
  end
end
