# frozen_string_literal: true

# What an organisation chose for its microphone button (Organisations::AiDictationAccessesController):
#
# * dictation_way: nil follows the access of the organisation, and where no service
#   listens the browser recognises on the device. 'device' always recognises there,
#   'off' switches the button off.
# * speech_credential_id: a speech access of the platform, chosen by an organisation
#   without a package. A credential that is deleted takes the choice along, and the
#   organisation is back at nil.
#
# The two are one choice, so only one of them is set.
class AddDictationChoiceToOrganisations < ActiveRecord::Migration[8.1]
  def change
    add_column :organisations, :dictation_way, :string
    add_reference :organisations, :speech_credential, type: :uuid, null: true,
                                                      foreign_key: { to_table: :ai_credentials, on_delete: :nullify }
    add_check_constraint :organisations, "dictation_way IS NULL OR dictation_way IN ('device', 'off')",
                         name: 'organisations_dictation_way_known'
    add_check_constraint :organisations, 'speech_credential_id IS NULL OR dictation_way IS NULL',
                         name: 'organisations_one_dictation_choice'
  end
end
