# frozen_string_literal: true

# The posts of one conversation for one reader, a page at a time, in the order
# of the conversation: the position of a post (ConversationPost.in_order), the
# same order a post is written in and a read is booked by
# (Actors::MarkConversationRead). A page is cut by a position, never by a page
# number and never by a time: a post that arrives while somebody pages moves no
# page boundary, and posts of one instant stand on a page once, in one order.
#
# Three reads, each a page of at most `limit` posts, oldest first:
#   * no cursor: the newest posts (what opening a conversation shows);
#   * before: the posts just before that position (older ones);
#   * after: the posts just behind that position (what came since).
# The cursors are positions the reader was shown (Page#first_position,
# #last_position); 0 is "before the first post". Anything else is refused
# (InvalidCursor), as are both cursors at once.
#
# What was CORRECTED since (Actors::EditConversationPost) is asked for beside
# `after`: a page that shows the posts up to that position names the last
# correction it knows (edits:, 0 for none), and Page#corrected brings the posts
# among them that were corrected behind it, in the order of the corrections, at
# most `limit`. Page#edits is the number the page goes on from, for every page,
# the first one included. It is the conversation's own number as the caller read
# it, so before any post was read here: a correction that commits meanwhile has
# a higher number and comes with the next question, at worst a second time. A
# page never goes on from a number whose posts it was not handed. A corrected
# post behind `after` comes with the posts, as it stands.
#
# Who reads is the rule of the conversation: the posts come through
# ConversationPost.visible_to, so somebody who does not read the conversation
# gets an empty page. Whoever reads a conversation reads all of its posts,
# also those written while their membership was not active. The author and the
# text of each post are loaded with the page, and with `files: true` its files
# (ConversationPost.with_files): for a page that shows them. Without it nothing
# of them is read.
#
# Runs under the tenant of the conversation's organisation.
#
# Entry point: call
module Conversations
  class Timeline
    DEFAULT_LIMIT = 30
    MAX_LIMIT = 100
    # The largest position the column holds.
    MAX_POSITION = (2**63) - 1

    class InvalidCursor < ArgumentError; end

    # items: the posts of the page, oldest first (not named `posts`: that word
    # belongs to the comments of a ticket and their guard). older / newer:
    # whether posts stand beyond this page on that side. An `after` page does
    # not ask what lies before it (older is nil), the newest page has nothing
    # behind it. corrected: the posts corrected since `edits:`, empty for a page
    # that did not ask; more_corrected: whether others stand behind them; edits:
    # the number to ask from next; asked_edits: the one this page was asked with,
    # nil for a page that did not ask.
    Page = Struct.new(:items, :older, :newer, :corrected, :more_corrected, :edits, :asked_edits, keyword_init: true) do
      def audience_changed?
        items.any? { |post| ConversationPost::SystemEvents::AUDIENCE.include?(post.system_event) }
      end

      # A message is among the posts: it took the conversation out of the archive
      # of everybody who did not mute it, so an answer draws the reader's own
      # state again (_own_state_updates).
      def message_arrived?
        items.any?(&:message?)
      end

      def first_position = items.first&.position
      def last_position = items.last&.position
      def older? = older.present?
      def newer? = newer.present?
      def more_corrected? = more_corrected.present?

      # Whether the caller goes on from another number than it asked with.
      def edits_moved? = !asked_edits.nil? && edits > asked_edits
    end

    def self.call(conversation:, user:, before: nil, after: nil, limit: nil, files: false, edits: nil)
      new(conversation: conversation, user: user, before: before, after: after, limit: limit, files: files, edits: edits).call
    end

    def initialize(conversation:, user:, before: nil, after: nil, limit: nil, files: false, edits: nil)
      @conversation = conversation
      @user = user
      @files = files
      @before = cursor(before)
      @after = cursor(after)
      @edits = cursor(edits, 'the number of a correction')
      raise InvalidCursor, 'before and after exclude each other' if @before && @after
      raise InvalidCursor, 'corrections are asked for up to a position' if @edits && !@after

      @limit = limit.to_i.positive? ? [limit.to_i, MAX_LIMIT].min : DEFAULT_LIMIT
      @last_edit = conversation.last_edit_number
    end

    def call
      @after ? page_after : page_before
    end

    private

    # One more than the page holds says whether posts stand beyond it.
    def page_after
      posts = readable.after_position(@after).in_order.limit(@limit + 1).to_a
      Page.new(items: posts.first(@limit), older: nil, newer: posts.size > @limit, **corrections)
    end

    def page_before
      scope = @before ? readable.before_position(@before) : readable
      posts = scope.reorder(position: :desc).limit(@limit + 1).to_a
      Page.new(items: posts.first(@limit).reverse, older: posts.size > @limit, newer: !@before.nil?, **corrections)
    end

    def corrections
      return { corrected: [], edits: @last_edit } unless @edits
      return { corrected: [], edits: @edits, asked_edits: @edits } if @edits >= @last_edit # nothing behind it: no read

      posts = readable.corrected_since(@edits, up_to: @after).limit(@limit + 1).to_a
      page = posts.first(@limit)
      more = posts.size > @limit
      { corrected: page, more_corrected: more, asked_edits: @edits,
        # Never past the number read before the posts.
        edits: more ? [page.last.edit_number, @last_edit].min : @last_edit }
    end

    def readable
      posts = ConversationPost.visible_to(@user).where(conversation_id: @conversation.id)
                              .with_rich_text_content.includes(:subject_user, :second_user, user: { avatar_attachment: :blob })
      @files ? posts.with_files : posts
    end

    # nil for none; a whole number from 0 on, as a number or as digits. The refusal
    # says what was expected: the token API answers with this sentence.
    def cursor(value, expected = 'the position of a post')
      return nil if value.nil? || (value.respond_to?(:empty?) && value.empty?)

      position = value.is_a?(Integer) ? value : Integer(value.to_s, 10, exception: false)
      return position if position && value.to_s.match?(/\A\d+\z/) && position <= MAX_POSITION

      raise InvalidCursor, "a cursor is #{expected}"
    end
  end
end
