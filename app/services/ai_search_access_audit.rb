# frozen_string_literal: true

# The protocol row for the second access of an organisation, the one its content is
# found with. The rules (no notification, the tenant, only when something moved, never
# the key) are AiConfigurationAudit's. Its own verb, because it names another recipient:
# the texts of the organisation go there, not only what somebody asks the assistant.
#
# Entry point: .call
class AiSearchAccessAudit < AiConfigurationAudit
  # What Actors::SaveAiSearchAccess writes and Actors::RemoveAiSearchAccess clears.
  COLUMNS = %i[embedding_provider embedding_access_token embedding_api_base embedding_organization_id
               embedding_model embedding_dims].freeze
  AUDITED = COLUMNS
  TOKEN = :embedding_access_token
  ACTION = AiProtocolActions::SEARCH_ACCESS_CHANGED

  private

  def parameters
    {
      'from_provider' => @before['embedding_provider'],
      'to_provider' => @after['embedding_provider'],
      'from_model' => @before['embedding_model'],
      'to_model' => @after['embedding_model'],
      'from_api_base' => @before['embedding_api_base'],
      'to_api_base' => @after['embedding_api_base'],
      'own_token_present' => @after['embedding_access_token'].present?,
      'token_rotated' => @before['embedding_access_token'] != @after['embedding_access_token']
    }
  end
end
