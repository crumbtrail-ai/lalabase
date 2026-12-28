# frozen_string_literal: true

# The terms a speech access of the platform was picked under: the key of its offer
# (Dictations::Choice::Offer#key), a digest of who hears, the seat of the provider,
# where it processes and whether it counts against the quota.
#
# speech_credential_id alone kept a pick in force after the operator had changed any of
# them. Empty beside every other choice. A deleted credential empties speech_credential_id
# and leaves this column as it is; nothing reads it without the credential.
class AddSpeechTermsToOrganisations < ActiveRecord::Migration[8.1]
  def change
    add_column :organisations, :speech_terms, :string
  end
end
