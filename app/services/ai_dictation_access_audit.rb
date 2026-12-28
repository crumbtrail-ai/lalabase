# frozen_string_literal: true

# The protocol row for the choice an organisation made for its microphone button
# (Dictations::Choice). The rules (no notification, the tenant, only when something
# moved) are AiConfigurationAudit's. Its own verb, because the choice can name another
# recipient: the voice of a person goes there.
#
# Entry point: .call
class AiDictationAccessAudit < AiConfigurationAudit
  # What Actors::SaveAiDictationAccess writes.
  COLUMNS = %i[dictation_way speech_credential_id].freeze
  AUDITED = COLUMNS
  ACTION = AiProtocolActions::DICTATION_ACCESS_CHANGED

  # The choice as the page named it at that moment: its kind and, for an access of the
  # platform, who hears. A credential can be renamed or deleted later, the row cannot.
  def self.snapshot(organisation, choice: Dictations::Choice.for(organisation))
    offer = choice.chosen
    { 'kind' => choice.kind, 'recipient' => offer&.recipient || choice.withdrawn,
      'provider' => offer&.credential&.provider, 'credential_id' => (organisation.speech_credential_id if choice.kind == Dictations::Choice::PLATFORM) }
  end

  private

  def parameters
    {
      'from_kind' => @before['kind'],
      'to_kind' => @after['kind'],
      'from_recipient' => @before['recipient'],
      'to_recipient' => @after['recipient'],
      'from_provider' => @before['provider'],
      'to_provider' => @after['provider'],
      'from_credential_id' => @before['credential_id'],
      'to_credential_id' => @after['credential_id']
    }
  end
end
