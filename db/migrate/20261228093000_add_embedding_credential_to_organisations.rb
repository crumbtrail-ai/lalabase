# frozen_string_literal: true

class AddEmbeddingCredentialToOrganisations < ActiveRecord::Migration[8.1]
  def change
    # The search of an organisation without a package can run through a credential of the
    # platform instead of a key of its own. One or the other: with both, nobody could say who
    # gets the texts and who pays for them.
    add_reference :organisations, :embedding_credential, type: :uuid, null: true, foreign_key: { to_table: :ai_credentials }
    add_check_constraint :organisations, 'embedding_credential_id IS NULL OR embedding_access_token IS NULL',
                         name: 'organisations_one_search_access'
  end
end
