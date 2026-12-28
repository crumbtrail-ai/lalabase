# frozen_string_literal: true

require 'rails_helper'

# What: correcting a message a moment after it was sent, in the browser, with a second
#   person who has the conversation open (conversation_edit_controller.js, the live half in
#   conversation_live_controller.js, Organisations::ConversationPostsController#update).
# Why: the request spec of the door knows who may and what is answered
#   (spec/requests/organisations/conversation_post_edit_spec.rb). Only the browser shows that
#   * the pencil stands at the message the pointer is on, and opens the text in its place;
#   * the page of the other person shows the corrected text by itself, in the same place,
#     and keeps the reply somebody is writing there;
#   * Escape gives up the correction and leaves the lane open, and a lane that is shut
#     asks before it drops a changed text;
#   * the time runs out in the open page, and what was typed stays;
#   * a page on which the message is being corrected draws nothing over it.
# How: two browsers. The message is sent through the reply field, so the second page sees
#   it arrive by the live path first. The end of the time is written into the page, or into
#   the database: no example waits for it.
RSpec.describe 'Correcting a message that was just sent', type: :system do
  let(:north) { create(:organisation, name: 'Nord GmbH') }
  let(:ada) { create(:user, first_name: 'Ada', last_name: 'Autorin') }
  let(:ben) { create(:user, first_name: 'Ben', last_name: 'Leser') }
  let(:conversation) { start(north) }

  before do
    Prosopite.pause
    add_members(north)
    page.driver.browser.manage.window.resize_to(1400, 900)
  end

  after do
    ActsAsTenant.current_tenant = nil
    Prosopite.resume
  end

  def add_members(organisation)
    ActsAsTenant.with_tenant(organisation) do
      role = create(:role, organisation: organisation, title: Role::ACCOUNT_ADMIN_TITLE)
      [ada, ben].each { |user| create(:membership, user: user, organisation: organisation, role: role, active: true) }
    end
  end

  # Ben starts it, so the first message is nobody's to correct for Ada.
  def start(organisation)
    ActsAsTenant.with_tenant(organisation) do
      Actors::StartConversation.call(organisation: organisation, current_user: ben,
                                     params: { title: 'Budget Nord', body: 'Guten Morgen', recipient_ids: [ada.id] }).resource
    end
  end

  def text(key, **options) = I18n.t("views.organisations.conversations.show.#{key}", raise: true, **options)
  def edit_action = text('edit.action')
  def over = I18n.t('services.actors.conversations.edit_window_over', raise: true)

  def open_conversation(person, **query)
    sign_in person
    visit organisation_conversation_path(north, conversation, **query)
    listening
  end

  def listening
    wait_for_conversation_live
    wait_for_stimulus('#conversation_composer form', 'neo-chat-composer')
    wait_for_stimulus('.conversation-history', 'hover-reveal')
  end

  def reply = find_by_id('conversation_reply')

  # Ada's message, sent as she sends one. => the post
  def send_message(words)
    reply.set(words)
    find('#conversation_composer button[type="submit"]').click
    expect(page).to have_css('[data-conversation-post-body]', text: words, wait: 15)
    newest.tap { |post| wait_for_stimulus(id_of(post), 'conversation-edit') }
  end

  def newest = ActsAsTenant.with_tenant(north) { ConversationPost.where(conversation_id: conversation.id).in_order.last }
  def stored(post) = ActsAsTenant.with_tenant(north) { ConversationPost.find(post.id) }
  def id_of(post) = "#conversation_post_#{post.id}"
  def item(post) = find(id_of(post))
  def pencil(post) = item(post).find('[data-conversation-edit-target="pencil"]', visible: :all)
  def opacity(element) = element.evaluate_script('getComputedStyle(this).opacity')

  # The pointer goes to the message first: with a mouse the pencil shows there only.
  def open_form(post)
    find('[data-conversation-name]').hover
    item(post).hover
    item(post).find_button(edit_action).click
    item(post).find_field(edit_action)
  end

  # The messages on the page in their order, each with its text and whether it says "bearbeitet".
  # Read in one step inside the browser: a corrected message is replaced as a whole.
  def shown
    page.evaluate_script(<<~JS)
      Array.from(document.querySelectorAll('#conversation_posts [data-conversation-post]')).map((post) =>
        [post.querySelector('[data-conversation-post-body]').textContent.trim(), Boolean(post.querySelector('[data-conversation-edited]'))])
    JS
  end

  def expect_shown(*messages)
    page.document.synchronize(15) { shown == messages or raise Capybara::ExpectationNotMet, "the page shows #{shown.inspect}" }
  end

  def focused_id = page.evaluate_script('document.activeElement.id')

  # The time of the message ends now, for the page: as if its two minutes were over. The
  # message is put in its place again, as Turbo does with a page from its cache.
  def let_the_time_run_out(post)
    page.execute_script(<<~JS, post.id)
      const post = document.getElementById(`conversation_post_${arguments[0]}`)
      post.dataset.conversationEditUntil = String(Date.now() + 300)
      const again = post.cloneNode(true)
      post.replaceWith(again)
    JS
  end

  it 'shows the corrected text to both, in its place and marked, and leaves the draft of the other alone' do
    Capybara.using_session(:ben) do
      open_conversation(ben)
      reply.set('Ich schreibe gerade')
    end
    open_conversation(ada)
    message = send_message('Wir sehen uns am Dienstg.')
    Capybara.using_session(:ben) { expect_shown(['Guten Morgen', false], ['Wir sehen uns am Dienstg.', false]) }

    # With a mouse the pencil shows at the message the pointer is on, at Ada's own only.
    expect(page).to have_css('[data-conversation-edit-target="pencil"]', count: 1, visible: :all)
    find('[data-conversation-name]').hover
    expect(opacity(pencil(message))).to eq('0')
    item(message).hover
    expect(opacity(pencil(message))).to eq('1')

    field = open_form(message)
    expect(field.value).to eq('Wir sehen uns am Dienstg.')
    expect(page).to have_no_css("#{id_of(message)} [data-conversation-post-body]")
    field.send_keys(:backspace, :backspace, 'ag, 10 Uhr.', :enter)

    expect_shown(['Guten Morgen', false], ['Wir sehen uns am Dienstag, 10 Uhr.', true])
    expect(page).to have_no_field(edit_action)
    expect(focused_id).to eq('conversation_reply')
    expect(item(message).find('[data-conversation-edited]').text).to eq("\u00b7 #{text('edited')}")
    expect(stored(message)).to have_attributes(plain_text_version: 'Wir sehen uns am Dienstag, 10 Uhr.', edit_number: 1, position: 2)
    # The row beside the conversation names its last message.
    expect(page).to have_css("#conversation_row_#{conversation.id} [data-conversation-last]", text: 'Dienstag, 10 Uhr.', wait: 15)

    Capybara.using_session(:ben) do
      expect_shown(['Guten Morgen', false], ['Wir sehen uns am Dienstag, 10 Uhr.', true])
      expect(page).to have_css("#conversation_row_#{conversation.id} [data-conversation-last]", text: 'Dienstag, 10 Uhr.', wait: 15)
      expect(page).to have_no_css("#{id_of(message)} [data-conversation-edit-target]", visible: :all)
      expect(reply.value).to eq('Ich schreibe gerade')
    end

    # What was corrected can be corrected again, and the other page follows again.
    open_form(message).set('Wir sehen uns am Mittwoch.')
    click_button text('edit.save')
    expect_shown(['Guten Morgen', false], ['Wir sehen uns am Mittwoch.', true])
    Capybara.using_session(:ben) { expect_shown(['Guten Morgen', false], ['Wir sehen uns am Mittwoch.', true]) }
  end

  it 'gives up with Escape and leaves the lane open, and asks before a changed text is dropped' do
    open_conversation(ada)
    message = send_message('Bis morgn')
    question = I18n.t('views.organisations.notifications.pane.discard_draft', raise: true)

    open_form(message).send_keys(' und so', :escape)
    expect(page).to have_no_field(edit_action)
    expect_shown(['Guten Morgen', false], ['Bis morgn', false])
    expect(page).to have_css('#ticket_pane [data-lane-title]', text: 'Budget Nord')

    # An open form that says what was sent is no draft; a changed one is.
    field = open_form(message)
    expect(field.value).to eq('Bis morgn')
    field.set('Bis morgen')
    close = find('#ticket_pane').find("[aria-label='#{I18n.t('common.close')}']", match: :first)
    dismiss_confirm(question) { close.click }
    expect(item(message).find_field(edit_action).value).to eq('Bis morgen')

    click_button text('edit.cancel')
    expect(page).to have_no_field(edit_action)
    open_form(message)
    close.click
    expect(page).to have_no_css('#ticket_pane [data-lane-title]')
    expect(stored(message)).to have_attributes(plain_text_version: 'Bis morgn', edit_number: nil)
  end

  it 'takes the pencil away when the time is over, and keeps what was typed until then' do
    open_conversation(ada)
    message = send_message('Bis morgn')
    open_form(message).set('Bis morgen')

    let_the_time_run_out(message)
    expect(item(message)).to have_css('[role="alert"]', text: over, wait: 15)
    expect(item(message).find_field(edit_action).value).to eq('Bis morgen')
    expect(item(message)).to have_button(text('edit.save'), disabled: true)

    click_button text('edit.cancel')
    expect(page).to have_no_field(edit_action)
    item(message).hover
    expect(page).to have_no_button(edit_action)
    expect(pencil(message)[:class]).to include('invisible')
  end

  it 'says so when the server finds the message too old, and keeps the text in the field' do
    open_conversation(ada)
    message = send_message('Bis morgn')
    field = open_form(message)
    stored(message).update_columns(created_at: 3.minutes.ago)

    field.set('Bis morgen')
    field.send_keys(:enter)

    expect(item(message)).to have_css('[role="alert"]', text: over, wait: 15)
    expect(item(message).find_field(edit_action).value).to eq('Bis morgen')
    expect(stored(message)).to have_attributes(plain_text_version: 'Bis morgn', edit_number: nil)
  end

  it 'draws nothing over a message that is being corrected, and shows the other state once the form is closed' do
    open_conversation(ada)
    message = send_message('Erste Fassung')
    # The same person on a second page, in the middle of a correction.
    Capybara.using_session(:second_page) do
      open_conversation(ada)
      open_form(message).set('Dritte Fassung')
    end

    open_form(message).set('Zweite Fassung')
    click_button text('edit.save')
    expect_shown(['Guten Morgen', false], ['Zweite Fassung', true])
    send_message('Noch etwas')

    Capybara.using_session(:second_page) do
      # The new message arrived, so the page has asked; the form stands as it was.
      expect(page).to have_css('[data-conversation-post-body]', text: 'Noch etwas', wait: 15)
      expect(item(message).find_field(edit_action).value).to eq('Dritte Fassung')

      click_button text('edit.cancel')
      expect_shown(['Guten Morgen', false], ['Zweite Fassung', true], ['Noch etwas', false])
    end
  end

  it 'corrects in the list above the organisations as well' do
    south = create(:organisation, name: 'Suedhang AG')
    add_members(south)
    conversation
    sign_in ada
    visit all_conversations_path(conversation: conversation.id)
    listening
    message = send_message('Bis morgn')

    open_form(message).set('Bis morgen')
    click_button text('edit.save')

    expect_shown(['Guten Morgen', false], ['Bis morgen', true])
    expect(page).to have_css("#conversation_row_#{conversation.id} [data-conversation-last]", text: 'Bis morgen', wait: 15)
    expect(URI(page.current_url).path).to eq(all_conversations_path)
  end

  it 'shows the pencil on a phone without hovering; there Enter is a new line and the button saves' do
    page.driver.browser.execute_cdp('Emulation.setDeviceMetricsOverride', width: 390, height: 844,
                                                                          deviceScaleFactor: 1, mobile: true)
    page.driver.browser.execute_cdp('Emulation.setTouchEmulationEnabled', enabled: true, maxTouchPoints: 1)
    open_conversation(ada, viewport: 'mobile')
    message = send_message('Zeile eins')

    expect(opacity(pencil(message))).to eq('1')
    pencil(message).click
    item(message).find_field(edit_action).send_keys(:enter, 'Zeile zwei')
    expect(item(message).find_field(edit_action).value).to eq("Zeile eins\nZeile zwei")
    click_button text('edit.save')

    expect(page).to have_css("#{id_of(message)} [data-conversation-edited]")
    expect(stored(message).plain_text_version).to eq("Zeile eins\nZeile zwei")
    # The keyboard of the phone stays shut: the focus is at the pencil, not in the reply field.
    expect(page.evaluate_script('document.activeElement.dataset.conversationEditTarget')).to eq('pencil')
  ensure
    # The browser outlives the example: without this every later spec runs on a phone.
    page.driver.browser.execute_cdp('Emulation.clearDeviceMetricsOverride')
    page.driver.browser.execute_cdp('Emulation.setTouchEmulationEnabled', enabled: false)
  end
end
