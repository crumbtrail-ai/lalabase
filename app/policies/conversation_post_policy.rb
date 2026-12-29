# frozen_string_literal: true

# Who may correct a message of a conversation. No rule of its own, like
# ConversationPolicy: whoever reads the conversation (Conversation.visible_to),
# and of them only the person who wrote the message
# (ConversationPost#correctable_by?). Not whoever started the conversation, not an
# admin of the account, and not the author once they read the conversation no
# more.
#
# How long a message may be corrected is not asked here. A no of this policy is
# answered like a message that does not exist; an author who is too late is told
# so, with a sentence (Actors::EditConversationPost).
#
# spec/architecture/conversation_visibility_guard_spec.rb reads this file for
# the terms that must not stand in the rule.
class ConversationPostPolicy < ApplicationPolicy
  def update?
    record.conversation.visible_to?(user) && record.correctable_by?(user)
  end
end
