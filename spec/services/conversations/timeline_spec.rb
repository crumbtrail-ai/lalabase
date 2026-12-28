# frozen_string_literal: true

require 'rails_helper'

# What:  the pages of a conversation's posts (Conversations::Timeline): in the
#        order of the conversation, cut by a position, each post on one page.
# Why:   the order of a conversation is the position its counter hands out
#        (Conversation.take_post_position!), and every reader uses it: the
#        writer, the pages, the read mark. A page cut by a time or a page number
#        would lose or repeat a post at its boundary when two posts share an
#        instant, when a clock runs behind, or when a post arrives while
#        somebody pages.
RSpec.describe Conversations::Timeline, :ci_guard, type: :service do
  include ActiveSupport::Testing::TimeHelpers

  let(:organisation) { create(:organisation, name: 'Nord GmbH') }
  let(:author) { member }
  let(:reader) { member }
  let(:outsider) { member }
  let(:conversation) { create(:conversation, creator: author, title: 'Budget Nord GmbH') }
  let(:instant) { Time.zone.local(2026, 11, 30, 9, 0, 0) }

  before do
    Prosopite.pause
    ActsAsTenant.current_tenant = organisation
    [author, reader].each { |user| create(:conversation_participant, conversation: conversation, user: user) }
    Prosopite.resume
  end

  after do
    travel_back
    ActsAsTenant.current_tenant = nil
  end

  def member
    create(:user).tap do |user|
      create(:membership, user: user, organisation: organisation, role: create(:role, organisation: organisation))
    end
  end

  # Setup: posts written one after the other, each at the time given.
  def write(count, at: instant, as: author)
    Prosopite.pause do
      Array.new(count) do |index|
        travel_to(at.respond_to?(:call) ? at.call(index) : at)
        result = Actors::PostToConversation.call(conversation: conversation, params: { body: "Stand #{index + 1}" },
                                                 current_user: as)
        raise "post failed: #{result.errors.inspect}" unless result.success?

        result.resource
      end
    end
  end

  def page(as: reader, **cursor)
    described_class.call(conversation: conversation, user: as, **cursor)
  end

  def positions(page) = page.items.map(&:position)

  describe 'the order' do
    it 'is the position, for posts of one instant' do
      posts = write(4)
      expect(posts.map(&:created_at).uniq).to eq([instant])

      expect(page.items.map(&:id)).to eq(posts.map(&:id))
      expect(positions(page)).to eq([1, 2, 3, 4])
    end

    it 'is the position, where each post is stamped earlier than the one before' do
      posts = write(4, at: ->(index) { instant - index.minutes })
      expect(posts.map(&:created_at)).to eq(posts.map(&:created_at).sort.reverse)

      expect(page.items.map(&:id)).to eq(posts.map(&:id))
    end
  end

  describe 'page boundaries' do
    # Seven posts of one instant, three to a page: each post on exactly one page.
    it 'puts every post of one instant on exactly one page' do
      posts = write(7)

      newest = page(limit: 3)
      middle = page(limit: 3, before: newest.first_position)
      oldest = page(limit: 3, before: middle.first_position)

      expect([oldest, middle, newest].map { |each| positions(each) }).to eq([[1], [2, 3, 4], [5, 6, 7]])
      expect([oldest, middle, newest].flat_map { |each| each.items.map(&:id) }).to eq(posts.map(&:id))
      expect([newest.older?, middle.older?, oldest.older?]).to eq([true, true, false])
      expect([newest.newer?, middle.newer?, oldest.newer?]).to eq([false, true, true])
    end

    it 'says there is nothing older when the last page is exactly full' do
      write(6)

      newest = page(limit: 3)
      oldest = page(limit: 3, before: newest.first_position)

      expect(positions(oldest)).to eq([1, 2, 3])
      expect(oldest.older?).to be false
      expect(page(limit: 3, before: oldest.first_position).items).to eq([])
    end

    it 'keeps the older pages where they were when a post arrives while somebody pages' do
      write(7)
      newest = page(limit: 3)

      arrived = write(2, at: instant - 1.hour).map(&:position)
      middle = page(limit: 3, before: newest.first_position)

      expect(arrived).to eq([8, 9])
      expect(positions(middle)).to eq([2, 3, 4])
    end

    it 'reads what came since a position, oldest first, and says whether more stands behind it' do
      write(7)

      expect(positions(page(after: 5))).to eq([6, 7])
      expect(page(after: 5).newer?).to be false
      first = page(after: 2, limit: 2)
      expect(positions(first)).to eq([3, 4])
      expect(first.newer?).to be true
      expect(positions(page(after: first.last_position, limit: 10))).to eq([5, 6, 7])
      expect(page(after: 7).items).to eq([])
      expect(positions(page(after: 0, limit: 2))).to eq([1, 2])
    end

    it 'takes thirty posts by default and at most a hundred' do
      write(32)

      expect(page.items.size).to eq(described_class::DEFAULT_LIMIT)
      expect(positions(page).first).to eq(3)
      expect(page(limit: 0).items.size).to eq(described_class::DEFAULT_LIMIT)
      expect(described_class.new(conversation: conversation, user: reader, limit: 5000).instance_variable_get(:@limit))
        .to eq(described_class::MAX_LIMIT)
    end
  end

  describe 'who reads' do
    it 'gives a participant the posts and somebody else an empty page' do
      write(3)

      expect(positions(page(as: reader))).to eq([1, 2, 3])
      expect(page(as: outsider).items).to eq([])
      expect(page(as: outsider, after: 0).items).to eq([])
    end

    it 'gives nothing after the participation ended' do
      write(3)
      ConversationParticipant.where(conversation_id: conversation.id, user_id: reader.id).delete_all

      expect(page(as: reader).items).to eq([])
    end

    # Nothing inside a conversation is hidden from somebody who reads it: a post
    # written while the reader's membership was not active stands at its
    # position once they read again, and the pages do not step over it.
    it 'shows a post from a time without membership at its position' do
      # A third person, so the conversation is not alone while the reader is away.
      Prosopite.pause { create(:conversation_participant, conversation: conversation, user: member) }
      write(2)
      membership = Membership.find_by!(user_id: reader.id, organisation_id: organisation.id)
      membership.update!(active: false)
      missed = write(1).first
      expect(page(as: User.find(reader.id)).items).to eq([])
      membership.update!(active: true)
      write(2)

      again = User.find(reader.id)
      expect(positions(page(as: again))).to eq([1, 2, 3, 4, 5])
      expect(page(as: again, limit: 2, before: 4).items.last.id).to eq(missed.id)
      expect(Notification.find_by!(notifiable: conversation, recipient_id: reader.id).payload['post_ids'])
        .not_to include(missed.id)
    end
  end

  describe 'a cursor' do
    before { write(3) }

    it 'takes a position as a number or as digits' do
      expect(positions(page(before: '3'))).to eq([1, 2])
      expect(positions(page(after: '1'))).to eq([2, 3])
      expect(positions(page(before: nil, after: ''))).to eq([1, 2, 3])
    end

    it 'refuses anything that is no position, and both cursors at once' do
      ['abc', '-1', '1.5', '1 OR 1=1', ' 2', (2**63).to_s, -3, 2.0, [1], { a: 1 }].each do |value|
        expect { page(before: value) }.to raise_error(described_class::InvalidCursor), "accepted #{value.inspect}"
        expect { page(after: value) }.to raise_error(described_class::InvalidCursor), "accepted #{value.inspect}"
      end
      expect { page(before: 3, after: 1) }.to raise_error(described_class::InvalidCursor)
    end
  end

  # The page is drawn with the author and the text of each post: both come with
  # the page (Prosopite raises on a read per post).
  it 'loads the authors and the texts with the page' do
    write(3)
    write(2, as: reader)

    drawn = page.items.map { |post| [post.user.full_name, post.content.to_plain_text] }

    expect(drawn.size).to eq(5)
    expect(drawn.map(&:last)).to eq(['Stand 1', 'Stand 2', 'Stand 3', 'Stand 1', 'Stand 2'])
  end

  # What an open page asks for beside what came since: the messages it shows
  # that their author corrected behind the number it knows.
  describe 'the corrected messages' do
    let!(:posts) { write(4) }

    # Several pages of one example are the same statements again.
    before { Prosopite.pause }
    after { Prosopite.resume }

    # The page is asked with the conversation as a request finds it: read anew.
    def page(**cursor) = described_class.call(conversation: Conversation.find(conversation.id), user: reader, **cursor)

    def correct(*indexes)
      indexes.each { |index| ConversationPost.find(posts[index].id).correct!('<div>Neu</div>') }
    end

    def corrected(page) = page.corrected.map(&:position)

    it 'come for the posts up to the position, in the order they were corrected, with the number to go on from' do
      correct(2, 0)

      found = page(after: 4, edits: 0)

      expect(corrected(found)).to eq([3, 1])
      expect(found.items).to eq([])
      expect([found.edits, found.more_corrected?, found.edits_moved?]).to eq([2, false, true])
      expect(corrected(page(after: 4, edits: 1))).to eq([1])
    end

    it 'are none behind the last number, and the page stays at it' do
      correct(2, 0)

      found = page(after: 4, edits: 2)

      expect(corrected(found)).to eq([])
      expect([found.edits, found.edits_moved?]).to eq([2, false])
    end

    it 'are handed out once: one behind the position comes with the posts, as it stands' do
      correct(0, 3)

      found = page(after: 2, edits: 0)

      expect(corrected(found)).to eq([1])
      expect(found.items.map { |post| [post.position, post.edit_number] }).to eq([[3, nil], [4, 2]])
      expect(found.edits).to eq(2)
    end

    it 'come a page at a time, and the number stops at the last one handed out' do
      correct(0, 1, 2, 0) # the first message again: its number is the fourth

      first = page(after: 4, edits: 0, limit: 2)
      rest = page(after: 4, edits: first.edits, limit: 2)

      expect(corrected(first)).to eq([2, 3])
      expect([first.edits, first.more_corrected?]).to eq([3, true])
      expect(corrected(rest)).to eq([1])
      expect([rest.edits, rest.more_corrected?]).to eq([4, false])
    end

    # The number is read before the posts. One that commits in between is higher,
    # so the page asks for it again instead of passing it by.
    it 'never moves the page past a correction that committed after the number was read' do
      correct(0)
      read_before = Conversation.find(conversation.id)
      correct(1, 2)

      [nil, 2].each do |limit| # the whole of it, and a page that ends behind the number
        found = described_class.call(conversation: read_before, user: reader, after: 4, edits: 0, limit: limit)

        expect(found.edits).to eq(1)
        expect(corrected(page(after: 4, edits: found.edits))).to eq([2, 3])
      end
    end

    it 'cost no read of their own for a page that knows the last one' do
      correct(1)
      asked = ->(edits) { capture_sql { page(after: 4, edits: edits) }.grep(/edit_number" > /).size }

      expect([asked.call(nil), asked.call(1), asked.call(0)]).to eq([0, 0, 1])
    end

    it 'never moves the page back' do
      correct(1)

      expect(page(after: 4, edits: 9).edits).to eq(9)
    end

    it 'are not read for a page that does not ask, which still learns the number to ask from' do
      correct(1, 2)

      [page, page(before: 3), page(after: 1)].each do |each|
        expect(each.corrected).to eq([])
        expect([each.edits, each.edits_moved?, each.more_corrected?]).to eq([2, false, false])
      end
    end

    it 'are nobody\'s who does not read the conversation' do
      correct(1)

      found = described_class.call(conversation: Conversation.find(conversation.id), user: outsider, after: 4, edits: 0)
      expect(found.corrected).to eq([])
    end

    it 'are asked for with a number, and only beside the position the page shows' do
      ['-1', '1.5', 'x', '1 OR 1=1', "\u0000", 2**63, %w[1]].each do |value|
        expect { page(after: 4, edits: value) }.to raise_error(described_class::InvalidCursor), "accepted #{value.inspect}"
      end
      expect { page(edits: 1) }.to raise_error(described_class::InvalidCursor)
      expect { page(before: 3, edits: 1) }.to raise_error(described_class::InvalidCursor)
      expect(page(after: 4, edits: '').edits_moved?).to be(false)
    end

    # The token API answers a bad position with the sentence raised here
    # (spec/contracts/mcp_contract_spec.rb), and knows nothing of corrections.
    it 'have a refusal of their own: the one of a position does not speak of them' do
      expect { page(after: 'x') }.to raise_error(described_class::InvalidCursor, 'a cursor is the position of a post')
      expect { page(after: 4, edits: 'x') }.to raise_error(described_class::InvalidCursor, 'a cursor is the number of a correction')
    end
  end

  describe 'the files of the posts' do
    include ConversationFiles

    def write_files(count)
      Prosopite.pause do
        Array.new(count) do |index|
          files = [io_file('a', "b-#{index}.txt"), io_file('b', "a-#{index}.txt")]
          Actors::PostToConversation.call(conversation: conversation, params: { body: '' }, current_user: author, files: files).resource
        end
      end
    end

    def names(page)
      page.items.map { |post| post.conversation_post_files.map { |file| file.file.filename.to_s } }
    end

    it 'come with the page for a caller that shows them, in their order, in three statements' do
      posts = write_files(3)

      statements = capture_sql { expect(names(page(files: true))).to eq([%w[b-0.txt a-0.txt], %w[b-1.txt a-1.txt], %w[b-2.txt a-2.txt]]) }
      expect(statements.grep(/FROM "(conversation_post_files|active_storage_\w+)"/).size).to be <= 4
      expect(names(page(files: true, before: posts.second.position))).to eq([%w[b-0.txt a-0.txt]])
      expect(names(page(files: true, after: posts.second.position))).to eq([%w[b-2.txt a-2.txt]])
    end

    it 'are not read for a caller that does not ask' do
      write_files(2)

      statements = capture_sql { expect(page.items.size).to eq(2) }
      expect(statements.grep(/conversation_post_files/)).to be_empty
      expect(page.items.first.association(:conversation_post_files)).not_to be_loaded
    end

    it 'are nobody\'s who does not read the conversation' do
      write_files(1)

      expect(page(as: outsider, files: true).items).to eq([])
    end
  end

  # The end of a membership changes the people of a conversation: an answer that
  # brings its entry draws them again. Its sentence names one person, so it is no
  # event of "+ Person".
  describe 'the events after which the people are drawn again' do
    it 'counts the end of a membership among them, and not among the events of "+ Person"' do
      expect(ConversationPost::SystemEvents::AUDIENCE).to include('membership_ended')
      expect(ConversationPost::SystemEvents::PEOPLE).not_to include('membership_ended')
    end
  end
end
