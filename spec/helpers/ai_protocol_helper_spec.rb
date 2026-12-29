# frozen_string_literal: true

require 'rails_helper'

# What:  what the protocol says moved in an access of the organisation's own: which service,
#        which model, which area.
# Why:   the sentence of the entry names none of it, and it is where an admin looks up who
#        got the texts of the organisation, and since when.
RSpec.describe AiProtocolHelper, type: :helper do
  def changes(action, **parameters)
    entry = ActsAsTenant.with_tenant(build_stubbed(:organisation)) { Activity.new(action:, parameters: parameters.stringify_keys.presence) }
    helper.ai_access_changes(entry)
  end

  def word(key) = I18n.t("ai_access.#{key}")

  let(:configuration) { AiProtocolActions::CONFIGURATION_CHANGED }
  let(:search) { AiProtocolActions::SEARCH_ACCESS_CHANGED }

  it 'names the service by its shown name, and what was empty before or after as empty' do
    openai = AiCredential.provider_display_names['openai']
    expect(changes(search, from_provider: nil, to_provider: 'openai', from_model: nil, to_model: 'embed-3'))
      .to eq([[word('provider'), word('none'), openai], [word('model'), word('none'), 'embed-3']])
    expect(changes(search, from_provider: 'openai', to_provider: nil, from_model: 'embed-3', to_model: ''))
      .to eq([[word('provider'), openai, word('none')], [word('model'), 'embed-3', word('none')]])
  end

  it 'calls the model of the own chat access the standard model, and keeps what did not move out' do
    expect(changes(configuration, from_provider: 'openai', to_provider: 'openai', from_model: 'large', to_model: 'next'))
      .to eq([[word('standard_model'), 'large', 'next']])
  end

  it 'names every area that moved, with the standard model where it has none of its own' do
    expect(changes(configuration, from_task_models: { 'chat' => 'large', 'ticket_summary' => 'small' },
                                  to_task_models: { 'ticket_summary' => 'small', 'meeting_summary' => 'next' }))
      .to eq([[word('tasks.chat'), 'large', word('standard')], [word('tasks.meeting_summary'), word('standard'), 'next']])
  end

  it 'names a service the application does not know any more as it was stored' do
    expect(changes(configuration, from_provider: 'gone', to_provider: 'openai').first.second).to eq('gone')
  end

  # With the provider alone, a change from an own key to the platform would read as none.
  it 'says whose access it is where one side is the platform' do
    openai = AiCredential.provider_display_names['openai']
    expect(changes(search, from_provider: 'openai', to_provider: 'openai', from_platform: false, to_platform: true, to_recipient: 'OpenAI (GPT)'))
      .to eq([[word('finding.form.access'), word('own'), word('finding.form.via_platform')]])
    expect(changes(search, from_provider: 'openai_compatible', to_provider: nil, from_platform: true, to_platform: false, from_recipient: 'Example Search'))
      .to eq([[word('provider'), 'Example Search', word('none')], [word('finding.form.access'), word('finding.form.via_platform'), word('none')]])
    expect(changes(search, from_provider: nil, to_provider: 'openai', from_platform: false, to_platform: false))
      .to eq([[word('provider'), word('none'), openai]])
  end

  describe 'for the microphone button' do
    let(:dictation) { AiProtocolActions::DICTATION_ACCESS_CHANGED }

    it 'says what it did before and what it does now, in the words of the page' do
      expect(changes(dictation, from_kind: 'standard', to_kind: 'device'))
        .to eq([[word('dictation.title'), word('dictation.kinds.standard'), word('dictation.kinds.device')]])
      expect(changes(dictation, from_kind: 'device', to_kind: 'off').first.drop(1))
        .to eq([word('dictation.kinds.device'), word('dictation.kinds.off')])
    end

    it 'names who hears for an access of the platform, as it was called when it was chosen' do
      row = changes(dictation, from_kind: 'platform', from_recipient: 'Voice service', to_kind: 'standard').first
      expect(row.drop(1)).to eq([I18n.t('ai_access.dictation.kinds.platform_at', recipient: 'Voice service'), word('dictation.kinds.standard')])
      expect(changes(dictation, from_kind: 'standard', to_kind: 'platform').first.last).to eq(word('dictation.kinds.platform'))
    end

    it 'draws nothing a row holds as a kind it does not know' do
      expect(changes(dictation, from_kind: '<b>x</b>', to_kind: nil).first.drop(1)).to eq([word('none'), word('none')])
    end

    it 'has every kind in both languages' do
      %i[de en].each do |locale|
        Dictations::Choice::KINDS.each { |kind| expect(I18n.t("ai_access.dictation.kinds.#{kind}", locale:, raise: true)).to be_present }
      end
    end
  end

  it 'adds nothing to an entry about a package, nor to one without details' do
    expect(changes('ai_package_selected', from_provider: 'openai', to_provider: 'anthropic')).to eq([])
    expect(changes(configuration)).to eq([])
  end
end
