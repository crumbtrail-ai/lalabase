# frozen_string_literal: true

require 'rails_helper'

# What:  the correction of a message that was sent a moment ago
#        (Actors::EditConversationPost), called directly, without the door in
#        front of it.
# Why:   other people have the message on their screen, in their inbox and
#        perhaps in a mail. So it is the author's alone, for two minutes, it
#        always shows (edited_at), and it moves nothing else: no read mark, no
#        unread row, no place in a list, no mail. A refusal changes nothing.
# How:   messages written by the actor of the web, the clock moved by hand, the
#        live signal replaced to see what the open pages are told
#        (what travels: spec/services/conversations/live_signal_spec.rb).
RSpec.describe Actors::EditConversationPost, :ci_guard do
  include ActiveSupport::Testing::TimeHelpers
  include ConversationFiles

  let(:organisation) { create(:organisation) }
  let(:member_role) { create(:role, organisation: organisation) }
  let(:creator) { member }
  let(:author) { member }
  let(:reader) { member }
  let(:written_at) { Time.zone.local(2026, 12, 28, 12, 0, 0) }

  let(:conversation) do
    create(:conversation, creator: creator, title: 'Angebot').tap do |created|
      [creator, author, reader].each { |person| create(:conversation_participant, conversation: created, user: person) }
    end
  end
  let(:message) { message_from(author) }
  # What the open pages were told of corrections. The messages written for an example send
  # signals as well, which name none.
  let(:signals) { [] }

  before do
    Prosopite.pause
    ActsAsTenant.current_tenant = organisation
    allow(Conversations::LiveSignal).to receive(:call) { |**stamps| signals << stamps if stamps.key?(:edits) }
    travel_to(written_at)
    message
  end

  after do
    travel_back
    ActsAsTenant.current_tenant = nil
    Prosopite.resume
  end

  def member(role = member_role)
    user = create(:user)
    create(:membership, user: user, organisation: organisation, role: role)
    User.find(user.id)
  end

  def message_from(person, body: "Bis morgn!\n\nIch bringe den Plan mit.", files: [])
    result = Actors::PostToConversation.call(conversation: Conversation.find(conversation.id), params: { body: body },
                                             current_user: User.find(person.id), files: files)
    result.success? ? result.resource : raise("the message was not written: #{result.errors.inspect}")
  end

  def correct(post = message, as: author, body: 'Bis morgen!')
    described_class.call(post: ConversationPost.find(post.id), params: { body: body }, current_user: User.find(as.id))
  end

  def stored(post = message) = ConversationPost.find(post.id)
  def text(post = message) = stored(post).content.to_plain_text

  describe 'the author, a moment after sending' do
    it 'replaces the text, marks the message and answers it' do
      travel_to(written_at + 40)

      result = correct(body: "Bis morgen!\n\nIch bringe den Plan mit.")

      expect(result).to be_success
      expect(result.resource).to have_attributes(id: message.id, edit_number: 1, edited_at: written_at + 40)
      expect(stored).to have_attributes(plain_text_version: "Bis morgen!\n\nIch bringe den Plan mit.", edited_at: written_at + 40,
                                        edit_number: 1, created_at: written_at, position: message.position, user_id: author.id)
    end

    it 'stores markup as the text it is' do
      correct(body: '<b>Bis</b> morgen & <script>alert(1)</script>')

      expect(text).to eq('<b>Bis</b> morgen & <script>alert(1)</script>')
      expect(stored.content.to_s).not_to include('<script>')
    end

    it 'corrects a second time: another number, and the mark names the later moment' do
      travel_to(written_at + 10)
      correct(body: 'Bis morgen')
      travel_to(written_at + 20)
      correct(body: 'Bis übermorgen')

      expect(stored).to have_attributes(plain_text_version: 'Bis übermorgen', edit_number: 2, edited_at: written_at + 20)
    end

    it 'tells the open pages once: that something was corrected, and no new post' do
      answer = message_from(reader, body: 'Prima.')

      correct

      expect(signals).to eq([{ conversation_id: conversation.id, position: answer.position, edits: 1 }])
    end

    it 'keeps the files of the message, and drops the translations of the text before' do
      post = message_from(author, body: 'Anbei der Plahn', files: [io_file('Zeile eins', 'plan.txt')])
      stored(post).keep_translation!(language: 'en', text: 'The plahn is attached')

      correct(post, body: 'Anbei der Plan')

      expect(stored(post)).to have_attributes(files_count: 1, withdrawn_files_count: 0, translations: nil)
      expect(ConversationPostFile.where(conversation_post_id: post.id).map { |file| file.file.filename.to_s }).to eq(['plan.txt'])
    end

    # The message was sent when somebody read along. That nobody does any more is no reason
    # to leave a mistake in it; a reply is refused there, and a correction is none.
    it 'corrects also once nobody else reads the conversation' do
      ConversationParticipant.where(conversation_id: conversation.id).where.not(user_id: author.id).delete_all
      expect(Conversation.find(conversation.id).alone_for?(User.find(author.id))).to be(true)

      expect(correct).to be_success
    end

    it 'may be a guest' do
      guest = member(Role.guest_for(organisation))
      create(:conversation_participant, conversation: conversation, user: guest)
      post = message_from(guest, body: 'Fom Gast')

      expect(correct(post, as: guest, body: 'Vom Gast')).to be_success
      expect(text(post)).to eq('Vom Gast')
    end
  end

  # Somebody has read the message, somebody has not, one archived the conversation: none
  # of it moves, and nobody hears of the correction but the pages that show it.
  describe 'what a correction leaves as it is' do
    around { |example| with_test_queue_adapter { example.run } }

    def marks
      [Conversation.where(id: conversation.id).pick(:updated_at, :last_post_at, :last_post_position, :title),
       ConversationParticipant.where(conversation_id: conversation.id).order(:user_id)
                              .pluck(:user_id, :last_read_position, :archived_at, :alone_notified_at),
       Notification.order(:id).map(&:attributes), Activity.count, ConversationPost.count]
    end

    it 'is every read mark, every unread row, the archive, the place in the lists and the queue' do
      Actors::MarkConversationRead.call(conversation: Conversation.find(conversation.id), up_to: message.id, current_user: reader)
      ConversationParticipant.where(conversation_id: conversation.id, user_id: reader.id).update_all(archived_at: written_at)
      before = marks
      expect(before.third).not_to be_empty # the creator has an unread row
      queue = ActiveJob::Base.queue_adapter.enqueued_jobs
      queue.clear
      travel_to(written_at + 30)

      expect(correct).to be_success

      expect(marks).to eq(before)
      expect(queue).to be_empty
    end
  end

  describe 'a text that is the one the message has' do
    it 'succeeds and changes nothing: no mark, no number, nobody told' do
      result = correct(body: "Bis morgn!\n\nIch bringe den Plan mit.")

      expect(result).to be_success
      expect(result.resource.id).to eq(message.id)
      expect(stored).to have_attributes(edited_at: nil, edit_number: nil)
      expect(Conversation.find(conversation.id).last_edit_number).to eq(0)
      expect(signals).to be_empty
    end

    # The answer to a save got lost and the page sends it again: the second one must not
    # say that the time is over for a text that was saved in time.
    it 'succeeds also when the time is over: a save sent twice is answered twice' do
      travel_to(written_at + 119)
      expect(correct).to be_success
      travel_to(written_at + 125)

      expect(correct).to be_success
      expect(stored).to have_attributes(edited_at: written_at + 119, edit_number: 1)
      expect(signals.size).to eq(1)
    end
  end

  describe 'refusals' do
    def expect_refused(code, post = message, **)
      before = stored(post).attributes
      result = correct(post, **)

      expect(result).not_to be_success
      expect(result.code).to eq(code)
      expect(stored(post).attributes).to eq(before)
      expect(Conversation.find(conversation.id).last_edit_number).to eq(0)
      expect(signals).to be_empty
      result
    end

    it 'is open until the last instant before two minutes, and closed from there on' do
      travel_to(written_at + 120)
      result = expect_refused(:edit_window_over)
      expect(result.errors).to eq([I18n.t('services.actors.conversations.edit_window_over')])

      travel_to(written_at + 1.day)
      expect_refused(:edit_window_over)

      travel_to(written_at + 119)
      expect(correct).to be_success
    end

    it 'refuses another participant, the creator of the conversation and an account admin' do
      admin = member(create(:role, organisation: organisation, title: Role::ACCOUNT_ADMIN_TITLE))

      [reader, creator, admin].each { |person| expect_refused(:forbidden, as: person) }
      create(:conversation_participant, conversation: conversation, user: admin)
      expect_refused(:forbidden, as: admin)
    end

    # Somebody who may not is told the same as about a message that is not there, also when
    # the time is over: the sentence about the time is the author's.
    it 'refuses them the same way once the time is over' do
      travel_to(written_at + 1.day)

      expect_refused(:forbidden, as: reader)
    end

    it 'refuses the author once their participation ended' do
      ConversationParticipant.where(conversation_id: conversation.id, user_id: author.id).delete_all

      expect_refused(:forbidden)
      expect_refused(:forbidden, body: "Bis morgn!\n\nIch bringe den Plan mit.") # nor is an unchanged text a way in
    end

    it 'refuses the author while their membership is deactivated' do
      Membership.where(user_id: author.id, organisation_id: organisation.id).update_all(active: false)

      expect_refused(:forbidden)
    end

    it 'refuses a system entry, also to whoever caused it, and a message of files alone' do
      entry = create(:conversation_post, :system, conversation: conversation, user: author)
      files_alone = message_from(author, body: '', files: [io_file('Zeile eins', 'plan.txt')])

      expect_refused(:forbidden, entry)
      expect_refused(:forbidden, files_alone)
    end

    it 'refuses a message without a text' do
      [nil, '', "  \n\t ", 42, { 'x' => 'y' }].each { |body| expect_refused(:blank_body, body: body) }
    end

    it 'refuses text that cannot be read' do
      expect_refused(:invalid_body, body: (+"Bis morgen \xFF").force_encoding('UTF-8'))
    end

    it 'refuses a message whose conversation was deleted meanwhile, and one that is gone itself' do
      # As a door hands them over: found a moment ago, with their conversation.
      found, lost = [message, message_from(author)].map { |post| ConversationPost.includes(:conversation).find(post.id) }
      ConversationPost.where(id: lost.id).delete_all
      expect(described_class.call(post: lost, params: { body: 'Neu' }, current_user: author).code).to eq(:forbidden)

      Conversation.where(id: conversation.id).delete_all
      expect(described_class.call(post: found, params: { body: 'Neu' }, current_user: author).code).to eq(:forbidden)
    end
  end

  # Only a conversation that is gone is a refusal: any other record that is not found is a
  # bug, and answered as a refusal it would reach nobody.
  it 'takes no other missing record for a conversation that is gone' do
    allow_any_instance_of(ConversationPost).to receive(:correct!)
      .and_raise(ActiveRecord::RecordNotFound.new('not there', 'ActionText::RichText'))

    expect { correct }.to raise_error(ActiveRecord::RecordNotFound, 'not there')
  end

  it 'leaves everything as it was when the write fails inside its transaction, and tells nobody' do
    allow_any_instance_of(ConversationPost).to receive(:save!).and_wrap_original do |original, *args|
      original.call(*args)
      raise ActiveRecord::StatementInvalid, 'broken after the text was written'
    end

    expect { correct }.to raise_error(ActiveRecord::StatementInvalid) # an unexpected error is raised in tests
    expect(stored).to have_attributes(plain_text_version: "Bis morgn!\n\nIch bringe den Plan mit.", edited_at: nil, edit_number: nil)
    expect(Conversation.find(conversation.id).last_edit_number).to eq(0)
    expect(signals).to be_empty
  end
end
