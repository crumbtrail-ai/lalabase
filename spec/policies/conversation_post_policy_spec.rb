# frozen_string_literal: true

require 'rails_helper'

# What: ConversationPostPolicy#update?: the text of a message is corrected by the person
#   who wrote it, while they read its conversation.
# Why: the policy has no rule of its own. An admin role, a right on the labelled project
#   or having started the conversation gives nobody the words of somebody else, and
#   having written a message opens nothing once the participation ended.
# Each refusal stands next to a yes about the same message, and a person is loaded fresh
#   after their membership changed.
RSpec.describe ConversationPostPolicy, :ci_guard, type: :policy do
  include ConversationFiles

  let(:organisation) { create(:organisation) }
  let(:other_organisation) { create(:organisation) }
  let(:starter) { member_of(organisation) }
  let(:author) { member_of(organisation) }
  let(:conversation) { create(:conversation, creator: starter) }
  let(:post) { create(:conversation_post, conversation: conversation, user: author) }

  before do
    Prosopite.pause
    ActsAsTenant.current_tenant = organisation
    [starter, author].each { |user| take_part(user) }
  end

  after do
    Prosopite.resume
    ActsAsTenant.current_tenant = nil
  end

  def role_in(org, **attributes)
    ActsAsTenant.with_tenant(org) { create(:role, organisation: org, **attributes) }
  end

  def member_of(org, role: nil)
    create(:user).tap { |user| create(:membership, user: user, organisation: org, role: role || role_in(org)) }
  end

  def take_part(user) = create(:conversation_participant, conversation: conversation, user: user)

  # The answer for a person as the database knows them now.
  def corrects?(user, message = post)
    described_class.new(User.find(user.id), ConversationPost.find(message.id)).update?
  end

  it 'lets the author correct, and not whoever started the conversation' do
    expect(corrects?(author)).to be(true)
    expect(corrects?(starter)).to be(false)
  end

  it 'lets a guest correct what they wrote, and nothing else' do
    guest = member_of(organisation, role: Role.guest_for(organisation))
    take_part(guest)
    theirs = create(:conversation_post, conversation: conversation, user: guest)

    expect(corrects?(guest, theirs)).to be(true)
    expect(corrects?(guest)).to be(false)
    expect(corrects?(author, theirs)).to be(false)
  end

  it 'refuses an account admin, whether or not they take part' do
    admin = member_of(organisation, role: role_in(organisation, title: Role::ACCOUNT_ADMIN_TITLE))
    expect(corrects?(admin)).to be(false)

    take_part(admin)
    expect(corrects?(admin)).to be(false)
  end

  it 'refuses a member with every right on the labelled project' do
    project = create(:project, organisation: organisation)
    conversation.update!(project: project)
    member = member_of(organisation)
    create(:project_permission, user: member, project: project, documents_access: 'read_write', tickets_access: 'read_write')

    expect(corrects?(member)).to be(false)
  end

  it 'refuses the author once their participation ended' do
    expect { ConversationParticipant.where(conversation_id: conversation.id, user_id: author.id).delete_all }
      .to change { corrects?(author) }.from(true).to(false)
  end

  it 'refuses a deactivated author, and gives it back with the membership' do
    memberships = Membership.where(user_id: author.id)
    expect { memberships.update_all(active: false) }.to change { corrects?(author) }.from(true).to(false)
    expect { memberships.update_all(active: true) }.to change { corrects?(author) }.to(true)
  end

  it 'refuses a member of another organisation who wrote here once, also with a row left in the conversation' do
    stranger = member_of(other_organisation)
    theirs = create(:conversation_post, conversation: conversation, user: stranger)
    expect(corrects?(stranger, theirs)).to be(false)

    ConversationParticipant.insert!({ conversation_id: conversation.id, user_id: stranger.id, organisation_id: organisation.id })
    expect(corrects?(stranger, theirs)).to be(false)
  end

  it 'has nothing to correct in a system entry, nor in a message of files alone' do
    entry = create(:conversation_post, :system, conversation: conversation, user: author)
    files_alone = build(:conversation_post, conversation: conversation, user: author, body: nil)
    files_alone.conversation_post_files.build(organisation: organisation, position: 1, file: io_file('Zeile eins', 'plan.txt'))
    files_alone.save!

    expect(corrects?(author, entry)).to be(false)
    expect(corrects?(author, files_alone)).to be(false)
  end

  # Whether the time is over is the actor's question: its author gets a sentence, not a 404.
  it 'does not ask how old the message is' do
    ConversationPost.where(id: post.id).update_all(created_at: 1.year.ago)

    expect(corrects?(author)).to be(true)
  end

  it 'answers nobody without an account' do
    expect { described_class.new(nil, post) }.to raise_error(Pundit::NotAuthorizedError)
  end
end
