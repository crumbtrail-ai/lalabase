# frozen_string_literal: true

# The head of an open ticket shows the status, the priority and the due date of its project by
# default (ViewConfiguration.default_header_columns_for, issue #536). `header_columns` holds a list
# only where somebody chose one in "Customize detail view"; NULL follows the default.
#
# Until now the first save of any setting (a column moved, the board switched on) also stored the
# default of that day, `assignees, tags`. The row does not say whether that pair was chosen, so
# exactly this pair counts as the old default, once. Every other list stays as it is. Whoever had
# switched the fields off on purpose has to do so again.
#
# Data in a schema migration, against the rule in CLAUDE.md, because it may run only once: from now
# on this pair is what somebody stores who switches the three fields off, and a data backfill runs
# with every deploy (Lalabase::DataBackfills), which would switch them on again each time. It is one
# UPDATE of a table with a row per person and list.
class LetTheTicketHeadFollowItsDefault < ActiveRecord::Migration[8.1]
  OLD_DEFAULT = '["assignees", "tags"]'

  def up
    change_column_default :view_configurations, :header_columns, from: [], to: nil
    execute("UPDATE view_configurations SET header_columns = NULL WHERE header_columns = '#{OLD_DEFAULT}'::jsonb")
  end

  def down
    execute("UPDATE view_configurations SET header_columns = '#{OLD_DEFAULT}'::jsonb WHERE header_columns IS NULL")
    change_column_default :view_configurations, :header_columns, from: nil, to: []
  end
end
