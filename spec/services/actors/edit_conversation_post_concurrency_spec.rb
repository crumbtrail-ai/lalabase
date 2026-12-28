# frozen_string_literal: true

require 'rails_helper'

# A correction beside the other writes that take the row of its conversation, on
# two real connections with committed data.
#
# The correction locks the conversation row (FOR NO KEY UPDATE) first, then reads
# the message again inside it and asks the policy and the time again:
# * of two corrections of one conversation, the second waits: the numbers follow
#   the order they commit in, and the later text stands;
# * one that waited for the end of the author's participation is refused, and so
#   is one that waited for the delete of the conversation;
# * one that waited for a reply names that reply's position to the open pages.
#
# A run is held inside its transaction until the example releases it; the other
# is watched by the pid of its backend (LockWaits), never timed with a sleep.
RSpec.describe Actors::EditConversationPost, 'beside other writes', :ci_guard do
  self.use_transactional_tests = false

  around { |example| with_test_queue_adapter { example.run } }

  before do
    DatabaseCleaner.clean
    DatabaseCleaner.strategy = :truncation
    DatabaseCleaner.start
    Prosopite.pause
    ActsAsTenant.current_tenant = organisation
    allow(Conversations::LiveSignal).to receive(:call)
    [message, second_message]
  end

  after do
    Prosopite.resume
    ActsAsTenant.current_tenant = nil
    Current.reset
  end

  let(:organisation) { create(:organisation, name: 'Nord GmbH') }
  let(:member_role) { create(:role, organisation: organisation) }
  let(:creator) { member }
  let(:author) { member }

  let(:conversation) do
    create(:conversation, creator: creator, title: 'Angebot').tap do |created|
      [creator, author].each { |person| create(:conversation_participant, conversation: created, user: person) }
    end
  end
  let(:message) { write('Bis morgn') }
  let(:second_message) { write('Oder übermorgn') }

  def member
    user = create(:user)
    create(:membership, user: user, organisation: organisation, role: member_role)
    User.find(user.id)
  end

  def write(body, as: author)
    result = Actors::PostToConversation.call(conversation: Conversation.find(conversation.id), params: { body: body },
                                             current_user: User.find(as.id))
    result.success? ? result.resource : raise("the message was not written: #{result.errors.inspect}")
  end

  def correct(post, body)
    described_class.call(post: ConversationPost.find(post.id), params: { body: body }, current_user: User.find(author.id))
  end

  # A run under the tenant (LockWaits#in_thread).
  def in_thread(name, &) = super(name, tenant: organisation, &)

  def stored(post) = ConversationPost.where(id: post.id).pick(:plain_text_version, :edit_number)

  # `held` stands inside its transaction with the conversation row locked, the correction
  # waits for that row, and both go on. => their results
  def beside(held, held_at:, correction:)
    ready = Queue.new
    release = Queue.new
    hold(*held_at, :held, ready, release)
    first, = in_thread(:held, &held)
    Timeout.timeout(10) { ready.pop }
    second, second_pid = in_thread(:correction, &correction)

    expect(waiting_statement(second_pid)).to match(/FROM "conversations"/).and match(/FOR NO KEY UPDATE/)

    release << true
    finish(first, second)
    [first.value, second.value]
  ensure
    stop([first, second], [second_pid], release)
  end

  it 'numbers two corrections of two messages in the order they commit' do
    results = beside(-> { correct(second_message, 'Oder übermorgen') }, held_at: [ConversationPostPolicy, :new],
                                                                        correction: -> { correct(message, 'Bis morgen') })

    expect(results).to all(be_success)
    expect([stored(second_message), stored(message)]).to eq([['Oder übermorgen', 1], ['Bis morgen', 2]])
    expect(Conversation.find(conversation.id).last_edit_number).to eq(2)
  end

  it 'lets the later of two corrections of one message stand' do
    results = beside(-> { correct(message, 'Bis Dienstag') }, held_at: [ConversationPostPolicy, :new],
                                                              correction: -> { correct(message, 'Bis Mittwoch') })

    expect(results).to all(be_success)
    expect(stored(message)).to eq(['Bis Mittwoch', 2])
  end

  it 'refuses a correction that waited for the end of the author\'s participation' do
    removal, correction = beside(
      lambda {
        Actors::RemoveConversationParticipant.call(conversation: Conversation.find(conversation.id),
                                                   person: User.find(author.id), current_user: User.find(creator.id))
      },
      held_at: [Conversations::EndParticipation, :call], correction: -> { correct(message, 'Bis morgen') }
    )

    expect(removal).to be_success
    expect(correction).not_to be_success
    expect(correction.code).to eq(:forbidden)
    expect(stored(message)).to eq(['Bis morgn', nil])
  end

  it 'refuses a correction that waited for the delete of the conversation, like a message that is gone' do
    deletion, correction = beside(
      -> { Actors::DestroyConversation.call(conversation: Conversation.find(conversation.id), current_user: User.find(creator.id)) },
      held_at: [Invitation, :delete_left_by_conversations!], correction: -> { correct(message, 'Bis morgen') }
    )

    expect(deletion).to be_success
    expect(correction).not_to be_success
    expect(correction.code).to eq(:forbidden)
    expect(ConversationPost.where(id: message.id)).not_to exist
  end

  it 'names the newest post to the open pages, also one that was written while the correction waited' do
    reply, correction = beside(-> { write('Passt.', as: creator) }, held_at: [Notifications::ConversationNotifier, :call],
                                                                    correction: -> { correct(message, 'Bis morgen') })

    expect(correction).to be_success
    expect(reply.position).to eq(3)
    expect(Conversations::LiveSignal).to have_received(:call).with(conversation_id: conversation.id, position: 3, edits: 1).once
  end
end
