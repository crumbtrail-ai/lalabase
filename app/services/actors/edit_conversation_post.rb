# frozen_string_literal: true

# Corrects the text of a message that was sent a moment ago ("Bearbeiten" at one's own
# message, Organisations::ConversationPostsController#update).
#
# Whoever wrote the message, while they read the conversation
# (ConversationPostPolicy#update?), until ConversationPost::EDIT_WINDOW after they wrote
# it. Nobody else: not whoever started the conversation, not an account admin. All of
# it is asked under the lock of the conversation row, after the message was read again
# inside that conversation, so a participation that ended or a conversation that was
# deleted meanwhile changes nothing. That refusal is :forbidden, which the door answers
# as the 404 of a message that does not exist; a message that is too old is
# :edit_window_over, with a sentence.
#
# The text comes as plain text and is stored like a new message (ConversationWrite#message_html).
# It has to be one: a message without a text is no correction. A text that is the one the
# message has changes nothing, at any time: no mark, no number, no signal.
#
# What moves: the text, its mark (edited_at, edit_number), and the kept translations,
# which go (ConversationPost#correct!). Nothing else: the message keeps its place, its time
# and its files, and nobody is told. No read mark and no archive changes, no inbox row and
# no mail clock is written, and the conversation keeps its place in the lists. It does not
# matter whether anybody else still reads the conversation: the message was sent when
# somebody did. A mail that quoted the message before stays as it went out.
#
# After the commit the open pages hear that something was corrected, by a stamp
# (Conversations::LiveSignal), and ask for it through the read rule.
module Actors
  class EditConversationPost < BaseActor
    include ConversationWrite

    def initialize(post:, params:, current_user:)
      super()
      @post = post
      @conversation = post.conversation
      @params = params.to_h.with_indifferent_access
      @current_user = current_user
      @corrected = false
    end

    # The message, read again under the lock.
    def record
      @post
    end

    def perform
      html = message_html(@params[:body])
      refuse!(:blank_body) if html.blank?

      under_conversation_lock(:show?) { correct(html) }
    rescue ActiveRecord::RecordNotFound => e
      raise unless e.model == Conversation.name

      refuse!(:forbidden)
    end

    private

    def correct(html)
      @post = @conversation.conversation_posts.find_by(id: @post.id) || refuse!(:forbidden)
      refuse!(:forbidden) unless ConversationPostPolicy.new(current_user, @post).update?
      return if html == Posts::PlainTextBody.call(body: @post.plain_text_version.to_s)

      refuse!(:edit_window_over) unless @post.edit_window_open?
      @post.correct!(html)
      @corrected = true
    end

    # The newest post is still the one it was: the signal names it, and the correction.
    def enqueue_jobs
      signal_open_pages(@conversation.last_post_position, edits: @post.edit_number) if @corrected
    end
  end
end
