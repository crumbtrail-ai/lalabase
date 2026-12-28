# frozen_string_literal: true

class AddAiTaskModelsToOrganisations < ActiveRecord::Migration[8.1]
  def change
    # The models of the organisation's own access per AI area. An area without an
    # entry uses the standard model (preferred_chat_model).
    add_column :organisations, :ai_task_models, :jsonb, null: false, default: {}
  end
end
