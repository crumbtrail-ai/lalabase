# frozen_string_literal: true

class AddAiTaskTiersToOrganisations < ActiveRecord::Migration[8.1]
  def change
    # Until a task is configured it inherits the organisation's existing tier.
    add_column :organisations, :ai_task_tiers, :jsonb, null: false, default: {}
  end
end
