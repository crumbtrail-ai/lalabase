class AddLastCommentedAtToTickets < ActiveRecord::Migration[8.1]
  def up
    add_column :tickets, :last_commented_at, :datetime
    execute <<~SQL.squish
      UPDATE tickets SET last_commented_at = latest.at
      FROM (SELECT ticket_id, MAX(created_at) AS at FROM posts WHERE is_private = FALSE GROUP BY ticket_id) latest
      WHERE latest.ticket_id = tickets.id
    SQL
    add_index :tickets, %i[project_id last_commented_at], name: 'index_tickets_on_project_last_commented'
  end

  def down
    remove_index :tickets, name: 'index_tickets_on_project_last_commented'
    remove_column :tickets, :last_commented_at
  end
end
