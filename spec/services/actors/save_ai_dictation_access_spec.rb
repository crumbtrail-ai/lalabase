# frozen_string_literal: true

require 'rails_helper'

# What:  storing what an organisation chose for its microphone button.
# Why:   the choice can name who hears a person's voice. It is stored only in front of
#        the terms the form showed, and every change stands in the AI protocol.
RSpec.describe Actors::SaveAiDictationAccess, :ci_guard do
  let(:organisation) { create(:organisation, ai_enabled: true, ai_provider: 'anthropic', ai_access_token: 'own-key') }
  let(:user) { create(:user) }

  def token = described_class.selection_token(Organisation.find(organisation.id))

  def choice = Dictations::Choice.for(Organisation.find(organisation.id))

  def save(key, selection_token: token, actor: user)
    described_class.call(organisation: Organisation.find(organisation.id), params: { choice: key, selection_token: }, current_user: actor)
  end

  def audit
    ActsAsTenant.with_tenant(organisation) { Activity.where(action: AiProtocolActions::DICTATION_ACCESS_CHANGED).order(:created_at).to_a }
  end

  it 'stores the device and off, and the standard again, each with a row in the protocol' do
    expect(save('device')).to be_success
    expect(organisation.reload).to have_attributes(dictation_way: 'device', speech_credential_id: nil)
    expect(save('off')).to be_success
    expect(organisation.reload.dictation_way).to eq('off')
    expect(save('standard')).to be_success
    expect(organisation.reload).to have_attributes(dictation_way: nil, speech_credential_id: nil)

    expect(audit.map { |row| row.parameters.values_at('from_kind', 'to_kind') }).to eq([%w[standard device], %w[device off], %w[off standard]])
    expect(audit).to all(have_attributes(actor_id: user.id, trackable_id: organisation.id, organisation_id: organisation.id))
  end

  it 'stores a speech access of the platform by the key of its offer, and names the recipient in the protocol' do
    speech = create(:ai_credential, :speech)

    expect(save(choice.offers.sole.key)).to be_success

    expect(organisation.reload).to have_attributes(dictation_way: nil, speech_credential_id: speech.id)
    expect(audit.sole.parameters).to include('from_kind' => 'standard', 'to_kind' => 'platform', 'from_recipient' => nil,
                                             'to_recipient' => 'Mistral (EU) (api.mistral.ai)', 'to_provider' => 'openai_compatible',
                                             'to_credential_id' => speech.id)
    expect(audit.sole.parameters.to_json).not_to include('speech-token')
  end

  it 'replaces a way by an access and an access by a way, never both' do
    speech = create(:ai_credential, :speech)
    save('device')
    save(choice.offers.sole.key)
    expect(organisation.reload).to have_attributes(dictation_way: nil, speech_credential_id: speech.id)

    save('off')
    expect(organisation.reload).to have_attributes(dictation_way: 'off', speech_credential_id: nil)
  end

  it 'writes no row and no notification where nothing moved' do
    expect { expect(save('standard')).to be_success }.not_to(change { ActsAsTenant.without_tenant { Activity.count } })

    save('device')
    expect { save('device') }.not_to(change { audit.size })
    expect(ActsAsTenant.without_tenant { Notification.count }).to eq(0)
  end

  # The page ticks the standard while a package governs, and the pick rests behind it.
  it 'leaves the pick that rests behind a package where the form is saved as it was drawn' do
    speech = create(:ai_credential, :speech)
    save(choice.offers.sole.key)
    package = create(:ai_package, :with_tiers)
    organisation.reload.update_columns(ai_package_id: package.id, ai_package_tier_key: 'fast')

    # The example reads the tiers of the package once per save.
    Prosopite.pause do
      expect(choice.key).to eq('standard')
      expect { expect(save('standard')).to be_success }.not_to(change { audit.size })
      expect(organisation.reload.speech_credential_id).to eq(speech.id)

      save('off')
    end
    expect(organisation.reload).to have_attributes(dictation_way: 'off', speech_credential_id: nil, speech_terms: nil)
    # The pick was in force for nobody, so the protocol names nobody it was taken from.
    expect(audit.last.parameters).to include('from_kind' => 'standard', 'from_recipient' => nil, 'from_credential_id' => nil, 'to_kind' => 'off')
  end

  it 'names in the protocol who heard until then, also where that access is offered no more' do
    speech = create(:ai_credential, :speech)

    Prosopite.pause do
      save(choice.offers.sole.key)
      speech.update_columns(enabled: false)
      save('device')
    end

    expect(audit.last.parameters).to include('from_kind' => 'platform', 'from_recipient' => 'Mistral (EU) (api.mistral.ai)',
                                             'from_credential_id' => speech.id, 'to_kind' => 'device', 'to_recipient' => nil, 'to_credential_id' => nil)
  end

  it 'takes the same access again once its terms changed, with a row in the protocol' do
    speech = create(:ai_credential, :speech)

    Prosopite.pause do
      save(choice.offers.sole.key)
      speech.update_columns(region: 'us')
      expect(choice.key).to be_nil

      expect { expect(save(choice.offers.sole.key)).to be_success }.to change { audit.size }.by(1)
      expect(choice.key).to eq(choice.offers.sole.key)
    end
  end

  describe 'what it refuses' do
    def expect_refused(result, code)
      expect(result).not_to be_success
      expect(result.code).to eq(code)
      expect(organisation.reload).to have_attributes(dictation_way: nil, speech_credential_id: nil)
      expect(audit).to be_empty
    end

    it 'refuses a choice that is none: the id of a credential, an unknown word, nothing' do
      speech = create(:ai_credential, :speech)

      Prosopite.pause do
        [speech.id, 'platform', '', nil, ['device']].each { |key| expect_refused(save(key), :unknown_choice) }
      end
    end

    it 'refuses a form without its token, or with the token of another form' do
      other = described_class.selection_token(create(:organisation, ai_enabled: true))

      Prosopite.pause do
        [nil, '', 'x' * 64, other, ['device']].each { |given| expect_refused(save('device', selection_token: given), :stale_selection) }
      end
    end

    it 'refuses the offer that was drawn before its terms changed' do
      speech = create(:ai_credential, :speech)
      drawn = token
      key = choice.offers.sole.key
      speech.update_columns(region: 'us', company_domicile: 'non_eu')

      expect_refused(save(key, selection_token: drawn), :stale_selection)
      expect_refused(save(key), :unknown_choice)
    end

    it 'refuses a form drawn before the access changed, because the standard means something else now' do
      drawn = token
      organisation.update_columns(ai_provider: 'openai')

      expect_refused(save('standard', selection_token: drawn), :stale_selection)
    end

    # The form named who hears through the package, where that is and whether it counts.
    it 'refuses a form drawn before the service of a package had other terms' do
      speech = create(:ai_credential, :speech, included_in_quota: false)
      package = create(:ai_package, :with_tiers)
      organisation.reload.update_columns(ai_package_id: package.id, ai_package_tier_key: 'fast')

      Prosopite.pause do
        drawn = token
        speech.update_columns(included_in_quota: true)
        expect_refused(save('standard', selection_token: drawn), :stale_selection)
        expect(save('standard')).to be_success

        drawn = token
        speech.update_columns(display_name: 'Voice service')
        expect_refused(save('device', selection_token: drawn), :stale_selection)
      end
    end

    # The request read the organisation, and another administrator saved in between.
    it 'asks again under the lock, not the organisation as the request read it' do
      drawn = token
      read_before = Organisation.find(organisation.id)
      Prosopite.pause { save('off') }

      result = described_class.call(organisation: read_before, params: { choice: 'device', selection_token: drawn }, current_user: user)

      expect(result.code).to eq(:stale_selection)
      expect(organisation.reload.dictation_way).to eq('off')
      expect(audit.size).to eq(1)
    end

    it 'refuses an offer that was withdrawn since, also with a fresh token' do
      speech = create(:ai_credential, :speech)
      key = choice.offers.sole.key
      speech.update_columns(enabled: false)

      expect_refused(save(key), :unknown_choice)
    end

    it 'says the refusal in the language of the request' do
      expect(I18n.with_locale(:en) { save('nothing') }.errors).to eq([I18n.t('services.actors.save_ai_dictation_access.unknown_choice', locale: :en, raise: true)])
      expect(I18n.with_locale(:de) { save('device', selection_token: nil) }.errors)
        .to eq([I18n.t('services.actors.save_ai_dictation_access.stale_selection', locale: :de, raise: true)])
    end
  end
end
