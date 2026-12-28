# frozen_string_literal: true

require 'rails_helper'

# What:  the correction of a message its author sent a moment ago, over the web: the pencil
#        and the form at the message, the door behind them
#        (PATCH /org/:organisation_id/conversations/:conversation_id/posts/:id,
#        Organisations::ConversationPostsController#update), and how the pages of the
#        others come to the new text (timeline?after=&live=1&edits=).
# Why:   a message somebody else wrote is their word. Pinned here:
#        * the author corrects, while they read the conversation and for two minutes; everybody
#          else gets the 404 of a message that does not exist, never a 403;
#        * the author who is too late, or leaves no text, gets a sentence, and the message stays;
#        * every reader sees that a message was corrected;
#        * an open page gets the corrected message in its place, through the read rule, and
#          neither its reply field nor a read mark moves.
# How:   messages written by the actors of the web, requests of signed-in people, the clock
#        moved by hand.
RSpec.describe 'Correcting a message of a conversation', :ci_guard, type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include ConversationFiles

  include_context 'with conversations over a token'

  let(:written_at) { Time.zone.local(2026, 12, 28, 12, 0, 0) }
  let(:conversation) { start_conversation(north, to: [reader, third], body: 'Guten Morgen.') }
  let(:message) { write(conversation, body: 'Wir sehen uns am Dienstg.') }
  let(:view) { 'a' * 32 }
  let(:stream_headers) { { 'Accept' => 'text/vnd.turbo-stream.html' } }

  before do
    Prosopite.pause
    travel_to(written_at)
    message # written before any example changes who reads
  end

  after do
    Prosopite.resume
    travel_back
  end

  def ids_of(post, **ids)
    { organisation_id: post.organisation_id, conversation_id: post.conversation_id, id: post.id }.merge(ids)
  end

  # As the page sends it (conversation_edit_controller).
  def correct(post = message, body: 'Wir sehen uns am Dienstag.', params: { post: { body: body } }, **ids)
    patch organisation_conversation_post_path(**ids_of(post, **ids)), params: params.merge(conversation_view: view),
                                                                      headers: { 'Accept' => 'text/html, application/json', 'X-Requested-With' => 'XMLHttpRequest' }
  end

  def stored(post = message) = in_org(post.organisation) { ConversationPost.find(post.id) }
  def text(post = message) = stored(post).plain_text_version
  def page = Nokogiri::HTML(response.body)
  def sentence(key, **options) = I18n.t("services.actors.conversations.#{key}", raise: true, **options)

  # One message on the page, with what stands in its template.
  def drawn(post = message, html: page) = html.at_css("#conversation_post_#{post.id}")

  def open_page(as:, **)
    sign_in as
    get organisation_conversation_path(north, conversation, frame: 'content', **)
    expect(response).to have_http_status(:ok)
    page
  end

  def live(after:, edits: nil, as: reader, live: 1)
    sign_in as
    get timeline_organisation_conversation_path(north, conversation, { after: after, live: live, edits: edits, conversation_view: view }.compact),
        headers: stream_headers
  end

  def streams = page.css('turbo-stream').index_by { |stream| stream['targets'].split(' #').last }

  def send_files(*files, body: '', from: author)
    in_org(north) do
      Actors::PostToConversation.call(conversation: Conversation.find(conversation.id), params: { body: body }, current_user: from, files: files)
                                .then { |result| result.success? ? result.resource : raise(result.errors.to_s) }
    end
  end

  describe 'the pencil at a message' do
    def editable(html = page) = html.css('[data-controller~="conversation-edit"]').pluck('data-post-id')

    it 'stands at one\'s own message, with the address, the time that is left and the text as it was sent' do
      travel_to(written_at + 30)
      open_page(as: author)

      item = drawn
      expect(item['data-conversation-edit-url-value']).to eq(organisation_conversation_post_path(north, conversation, message))
      expect(item['data-conversation-edit-remaining-value'].to_i).to eq(90_000)
      expect(item['data-conversation-edit-over-value']).to eq(sentence(:edit_window_over))
      expect(item['data-conversation-edit-number']).to eq('0')
      pencil = item.at_css('button[data-conversation-edit-target="pencil"]')
      expect(pencil['aria-label']).to eq(I18n.t('views.organisations.conversations.show.edit.action'))
      expect(pencil['class'].split).to include('invisible') # until the script shows it
      form = item.at_css('template form')
      expect(form.at_css('textarea').text.strip).to eq('Wir sehen uns am Dienstg.')
      expect(form.at_css('textarea')['data-lane-draft']).to eq('changed')
      # In the author's own zone, one hour ahead of the application's in December.
      expect(author.time_zone.to_s).to include('Berlin')
      expect(form.text).to include(I18n.t('views.organisations.conversations.show.edit.until', time: '13:02'))
      expect(item.ancestors('form')).to be_empty
    end

    it 'goes when the time is over, and stands at the messages of nobody else' do
      own = write(conversation, from: reader, body: 'Bis dann')
      expect(editable(open_page(as: author))).to match_array(posts_of(conversation).select { |post| post.user_id == author.id }.map(&:id))
      expect(editable(open_page(as: reader))).to eq([own.id])
      expect(editable(open_page(as: third))).to eq([])

      travel_to(written_at + 119)
      expect(editable(open_page(as: author))).to include(message.id)
      travel_to(written_at + 120)
      expect(editable(open_page(as: author))).to eq([])
      expect(drawn['data-conversation-edit-number']).to eq('0')
    end

    it 'stands neither at a system entry the reader caused nor at a message of files alone' do
      files_alone = send_files(io_file('Zeile eins', 'plan.txt'))
      with_text = send_files(io_file('Zeile eins', 'plan.txt'), body: 'Anbei')
      entry = in_org(north) { create(:conversation_post, :system, conversation: Conversation.find(conversation.id), user: author, subject_user: third) }

      open_page(as: author)

      expect([files_alone, entry].map { |post| drawn(post) }).to all(be_present)
      expect(editable).to include(with_text.id)
      expect(editable).not_to include(files_alone.id)
      expect(editable).not_to include(entry.id)
    end

    it 'keeps markup in the field as the text it is' do
      markup = '</textarea></template><script>alert(1)</script> & "so"'
      post = write(conversation, body: markup)

      open_page(as: author)

      expect(drawn(post).at_css('template textarea').text.strip).to eq(markup)
      expect(drawn(post).css('script')).to be_empty
    end
  end

  describe 'who corrects a message' do
    it 'is its author: the text changes, and the answer is the message as it stands now' do
      travel_to(written_at + 60)
      sign_in author

      correct

      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq('text/html')
      expect(stored).to have_attributes(plain_text_version: 'Wir sehen uns am Dienstag.', edited_at: written_at + 60, edit_number: 1)
      items = Nokogiri::HTML.fragment(response.body).children.select(&:element?)
      expect(items.pluck('id')).to eq(["conversation_post_#{message.id}"])
      expect(items.first.at_css('[data-conversation-post-body]').text.strip).to eq('Wir sehen uns am Dienstag.')
      expect(items.first['data-conversation-edit-number']).to eq('1')
      expect(items.first.at_css('[data-conversation-edited]')).to be_present
      # It can be corrected again, for what is left of the time.
      expect(items.first['data-conversation-edit-remaining-value'].to_i).to eq(60_000)
      expect(items.first.at_css('template textarea').text.strip).to eq('Wir sehen uns am Dienstag.')
    end

    it 'is a guest who wrote it' do
      guest = create(:user)
      in_org(north) do
        create(:membership, user: guest, organisation: north, role: Role.guest_for(north), active: true)
        ConversationParticipant.create!(conversation_id: conversation.id, user_id: guest.id, organisation: north)
      end
      theirs = write(conversation, from: guest, body: 'Fom Gast')
      sign_in guest

      correct(theirs, body: 'Vom Gast')
      expect(response).to have_http_status(:ok)
      expect(text(theirs)).to eq('Vom Gast')
      correct
      expect(response).to have_http_status(:not_found)
    end

    it 'is nobody else, and each gets the answer of a message that does not exist' do
      stranger = make_token_owner_a_member(create(:user), south)
      # `reader` takes part; `third` takes part and is an account admin; `stranger` is no
      # member and is led to the organisation picker, as from every page of the organisation.
      { reader => 404, third => 404, stranger => 302 }.each do |person, status|
        answers = [message.id, SecureRandom.uuid].map do |id|
          sign_in person
          correct(id: id)
          [response.status, response.location]
        end
        expect(answers.first).to eq(answers.last)
        expect(answers.first.first).to eq(status)
      end
      expect(stored).to have_attributes(plain_text_version: 'Wir sehen uns am Dienstg.', edit_number: nil)
    end

    it 'is not whoever started the conversation, for the message of another' do
      reply = write(conversation, from: reader, body: 'Bis dann')
      sign_in author

      correct(reply)
      expect(response).to have_http_status(:not_found)
      expect(text(reply)).to eq('Bis dann')
    end

    it 'is not an account admin who takes no part, nor a member with every right on the project of the label' do
      project = in_org(north) { create(:project, organisation: north, name: 'Musterprojekt') }
      labelled = start_conversation(north, to: [reader], project: project)
      theirs = posts_of(labelled).first
      admin = create(:user)
      in_org(north) { create(:membership, user: admin, organisation: north, role: Membership.find_by!(user: author).role, active: true) }
      planner = make_token_owner_a_member(create(:user), north, projects: [project])

      [admin, planner].each do |person|
        sign_in person
        correct(theirs)
        expect(response).to have_http_status(:not_found)
      end
      expect(stored(theirs).edit_number).to be_nil
    end

    it 'is not the author once the participation ended, or while the membership is deactivated' do
      sign_in author
      leave!(conversation, author)
      correct
      expect(response).to have_http_status(:not_found)

      in_org(north) { ConversationParticipant.create!(conversation_id: conversation.id, user_id: author.id, organisation: north) }
      deactivate!(north, author)
      sign_in author
      correct
      expect(response).to have_http_status(:found) # to the organisation picker, as every page of an organisation
      expect(stored.edit_number).to be_nil
    end

    it 'is nobody at an address put together from other ids' do
      elsewhere = posts_of(start_conversation(north, title: 'Andere', body: 'Anderswo')).first
      foreign = posts_of(start_conversation(south, title: 'Fremde', body: 'Im Süden')).first
      entry = in_org(north) { create(:conversation_post, :system, conversation: Conversation.find(conversation.id), user: author, subject_user: third) }

      [{ conversation_id: elsewhere.conversation_id }, { id: elsewhere.id }, { id: foreign.id }, { organisation_id: south.id },
       { id: SecureRandom.uuid }, { id: 'nichts' }, { id: entry.id }].each do |ids|
        sign_in author
        correct(message, **ids)
        expect(response).to have_http_status(:not_found), ids.inspect
      end
      expect([message, elsewhere, foreign].map { |post| stored(post).edit_number }).to eq([nil, nil, nil])
    end

    it 'is nobody without a session: a script gets a 401, and nothing changes' do
      correct

      expect(response).to have_http_status(:unauthorized)
      expect(stored.edit_number).to be_nil
    end

    # The access went between the look-up and the lock.
    it 'answers a refusal under the lock with the 404 as well' do
      refused = Actors::BaseActor::Result.new(success: false, code: :forbidden, errors: [sentence(:forbidden)])
      allow(Actors::EditConversationPost).to receive(:call).and_return(refused)
      sign_in author

      correct

      expect(response).to have_http_status(:not_found)
    end

    # In production an unexpected error of the actor is a failure carrying the exception's own text.
    it 'answers a failure that is no refusal with a 500 without its text' do
      failure = Actors::BaseActor::Result.new(success: false, code: :internal_error, errors: ['PG::ConnectionBad: Dienstg'])
      allow(Actors::EditConversationPost).to receive(:call).and_return(failure)
      sign_in author

      correct

      expect(response).to have_http_status(:internal_server_error)
      expect(response.body).to eq('')
    end
  end

  describe 'a refusal the author can read' do
    before { sign_in author }

    def expect_refused(key)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.media_type).to eq('application/json')
      expect(response.parsed_body).to eq('error' => sentence(key))
      expect(stored).to have_attributes(plain_text_version: 'Wir sehen uns am Dienstg.', edited_at: nil, edit_number: nil)
    end

    it 'comes two minutes after the message was sent, and not an instant before' do
      travel_to(written_at + 120)
      correct
      expect_refused(:edit_window_over)

      travel_to(written_at + 119)
      correct
      expect(response).to have_http_status(:ok)
    end

    it 'comes for a message without a text, whatever the request carries in its place' do
      [{ post: { body: '' } }, { post: { body: "  \n " } }, { post: { body: { x: 'y' } } }, { post: { body: ['x'] } },
       { post: 'x' }, { post: { files: ['x'] } }, {}].each do |params|
        correct(params: params)
        expect_refused(:blank_body)
      end
    end

    it 'is in the language of the author' do
      author.update!(language_preference: 'en')
      travel_to(written_at + 1.hour)

      correct

      expect(response.parsed_body['error']).to eq(sentence(:edit_window_over, locale: :en))
      expect(sentence(:edit_window_over, locale: :en)).not_to eq(sentence(:edit_window_over, locale: :de))
    end
  end

  # The answer to a save got lost on the way, and the page sends it again.
  it 'answers the same text again like the first time, also when the time is over' do
    sign_in author
    correct
    travel_to(written_at + 10.minutes)

    correct

    expect(response).to have_http_status(:ok)
    expect(drawn(html: Nokogiri::HTML.fragment(response.body))['data-conversation-edit-number']).to eq('1')
    expect(stored).to have_attributes(edited_at: written_at, edit_number: 1)
  end

  it 'keeps the files of the message, on the page and in the answer' do
    post = send_files(io_file('Zeile eins', 'plan.txt'), body: 'Anbei der Plahn')
    sign_in author

    correct(post, body: 'Anbei der Plan')

    item = drawn(post, html: Nokogiri::HTML.fragment(response.body))
    expect(item.css('[data-conversation-file]').size).to eq(1)
    expect(item.text).to include('plan.txt')
  end

  describe 'the mark' do
    it 'stands at a corrected message for every reader, with the moment, and at no other' do
      in_org(north) { stored.correct!('<div>Wir sehen uns am Dienstag.</div>') }
      travel_to(written_at + 1.hour)

      [author, reader, third].each do |person|
        open_page(as: person)
        marks = page.css('[data-conversation-edited]')
        expect(marks.size).to eq(1)
        expect(marks.first.text).to eq('· bearbeitet')
        expect(marks.first['title']).to eq(I18n.t('views.organisations.conversations.show.edited_at', time: '28.12.2026 13:00'))
        expect(marks.first.ancestors('li').first['id']).to eq("conversation_post_#{message.id}")
      end
      reader.update!(language_preference: 'en')
      expect(open_page(as: reader).at_css('[data-conversation-edited]').text).to eq('· edited')
    end
  end

  # Two other people have the conversation open: they hear a stamp (LiveSignal) and ask.
  describe 'the open pages of the others' do
    def correct!(post = message, body = 'Wir sehen uns am Dienstag.') = in_org(north) { stored(post).correct!("<div>#{body}</div>") }
    def read_marks = in_org(north) { ConversationParticipant.where(conversation_id: conversation.id).order(:user_id).pluck(:last_read_position) }

    it 'know the last correction from the page they opened' do
      expect(open_page(as: reader).at_css('#conversation_edits')['data-number']).to eq('0')

      correct!

      expect(open_page(as: reader).at_css('#conversation_edits')['data-number']).to eq('1')
      expect(page.at_css('#conversation_live_signal')['data-edit-stamp']).to be_nil # nothing to ask for
    end

    it 'get the corrected message for its place and the number to go on from, and nothing else' do
      correct!
      before = read_marks

      live(after: 2, edits: 0)

      expect(response).to have_http_status(:ok)
      expect(streams.keys).to eq(["conversation_post_#{message.id}", 'conversation_edits'])
      expect(streams.values.pluck('action').uniq).to eq(['replace'])
      expect(streams.values.pluck('targets')).to all(start_with("[data-conversation-id='#{conversation.id}'][data-conversation-view='#{view}']"))
      item = drawn
      expect(item.at_css('[data-conversation-post-body]').text.strip).to eq('Wir sehen uns am Dienstag.')
      expect(item['data-conversation-edit-number']).to eq('1')
      expect(item.at_css('[data-conversation-edited]')).to be_present
      expect(item.at_css('[data-conversation-edit-target]')).to be_nil # it is not theirs to correct
      expect(page.at_css('#conversation_edits')['data-number']).to eq('1')
      expect(response.headers['X-Conversation-Newer']).to be_nil
      expect(read_marks).to eq(before)

      live(after: 2, edits: 1)
      expect(response.body.strip).to eq('')
    end

    it 'get it once beside a new message: one they do not show yet comes with the posts, as it stands' do
      later = write(conversation, body: 'Um zehm Uhr.')
      correct!(later, 'Um zehn Uhr.')
      correct!

      live(after: 2, edits: 0)

      expect(streams.keys).to include('conversation_posts', 'conversation_after', "conversation_post_#{message.id}", 'conversation_edits')
      expect(streams.keys).not_to include("conversation_post_#{later.id}")
      expect(streams.fetch('conversation_posts').to_html).to include('Um zehn Uhr.')
      expect(page.at_css('#conversation_edits')['data-number']).to eq('2')
    end

    it 'are told that more corrections stand behind the answer' do
      stub_const('Conversations::Timeline::DEFAULT_LIMIT', 1)
      first = posts_of(conversation).first
      correct!
      correct!(first, 'Guten Tag.')

      live(after: 2, edits: 0)
      expect(streams.keys).to eq(["conversation_post_#{message.id}", 'conversation_edits'])
      expect(page.at_css('#conversation_edits')['data-number']).to eq('1')
      expect(response.headers['X-Conversation-Newer']).to eq('1')

      live(after: 2, edits: 1)
      expect(streams.keys).to eq(["conversation_post_#{first.id}", 'conversation_edits'])
      expect(response.headers['X-Conversation-Newer']).to be_nil
    end

    it 'show the pencil to the author on a second page as well' do
      correct!

      live(after: 2, edits: 0, as: author)

      expect(drawn['data-controller']).to include('conversation-edit')
      expect(drawn.at_css('template textarea').text.strip).to eq('Wir sehen uns am Dienstag.')
    end

    # A page from before corrections names no number, and a click on "load new" is no live load.
    it 'get what came since as before when they do not ask for corrections' do
      correct!

      live(after: 2)
      expect(response.body.strip).to eq('')
      live(after: 2, edits: 0, live: nil)
      expect(response.body.strip).to eq('')
    end

    it 'get the 404 for a number that is none, and once they no longer read the conversation' do
      correct!
      ['x', '-1', '1.5', '99999999999999999999'].each do |number|
        live(after: 2, edits: number)
        expect(response).to have_http_status(:not_found), number
      end

      leave!(conversation)
      live(after: 2, edits: 0)
      expect(response).to have_http_status(:not_found)
    end
  end

  describe 'where the message is read elsewhere' do
    before do
      sign_in author
      correct
    end

    it 'is the corrected text in the last line of both lists' do
      sign_in reader
      [organisation_conversations_path(north), all_conversations_path].each do |list|
        get list
        row = page.at_css("[data-conversation-row='#{conversation.id}']")
        expect(row.text).to include('Wir sehen uns am Dienstag.')
        expect(response.body).not_to include('Dienstg')
      end
    end

    it 'is the corrected text over a token' do
      get "/api/v1/conversations/#{conversation.id}/posts", headers: bearer

      expect(response).to have_http_status(:ok)
      expect(response.body).to include('Wir sehen uns am Dienstag.')
      expect(response.body).not_to include('Dienstg')
    end
  end
end
