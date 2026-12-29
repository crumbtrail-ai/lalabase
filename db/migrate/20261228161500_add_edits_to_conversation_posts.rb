# frozen_string_literal: true

# A message of a conversation can be corrected by its author for a short while
# (Actors::EditConversationPost). Two columns at the message, one counter at the
# conversation. Purely additive.
#
# * conversation_posts.edited_at: when the text was corrected last; the page says
#   "edited" and shows this moment.
# * conversation_posts.edit_number: which correction of its conversation that was
#   (1, 2, 3 in each conversation), null for a message nobody corrected. An open
#   page asks for the corrections behind the number it has seen
#   (Conversations::Timeline).
# * conversations.last_edit_number: the counter (Conversation.take_edit_number!).
#   Taking a number holds the row's lock until the transaction ends, so numbers
#   are given in the order the corrections commit, as the positions of the posts
#   are. A time could not promise that.
#
# The index holds the corrected messages alone. The counter has a constant default,
# which PostgreSQL stores without rewriting the table.
class AddEditsToConversationPosts < ActiveRecord::Migration[8.1]
  def change
    add_column :conversations, :last_edit_number, :bigint, null: false, default: 0

    change_table :conversation_posts, bulk: true do |t|
      t.datetime :edited_at
      t.bigint :edit_number
      t.check_constraint 'edit_number > 0', name: 'conversation_posts_edit_number_positive'
      t.check_constraint '(edit_number IS NULL) = (edited_at IS NULL)', name: 'conversation_posts_edit_complete'
      t.check_constraint "edit_number IS NULL OR kind = 'message'", name: 'conversation_posts_edit_of_a_message'
    end

    add_index :conversation_posts, %i[conversation_id edit_number], unique: true, where: 'edit_number IS NOT NULL'
  end
end
