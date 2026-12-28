import { Controller } from "@hotwired/stimulus"
import { Unreachable, asPage, overTheNetwork } from "page_request"

// The pencil at the reader's own message, and the form it opens in the place of
// the text (organisations/conversations/_post, _edit_form): the author corrects
// what they sent a moment ago (Actors::EditConversationPost). Mounted on the
// message itself, and only where the server says that it can still be corrected.
//
// Rules:
// * The time is the server's. It says how long it still runs (`remaining`), and
//   the end is written on the message when it first stands on a page: one that
//   comes back from Turbo's cache does not start the time again. When it is over
//   the pencil goes. A form that stands open then keeps its text and says so.
// * Whether the form is open is read from the page (the `form` target), not kept
//   here: a page from Turbo's cache with an open form goes on where it was.
// * While it is open the message says so (data-conversation-editing), and a live
//   answer puts nothing in its place (lib/conversation_live.js). `closed` lets the
//   page ask for what it held back.
// * Saving is a request of this script and no Turbo submission, which
//   conversation-live would take for a reply on its way. One at a time. The text
//   stays in the field until the server took it: the answer is the message as it
//   stands now, and takes this one's place. A refusal of the server stands at the
//   form as its own sentence; anything else says that it was not saved. Sending
//   the same text again is harmless, also when only the answer got lost.
// * Without an answer the server may have stored the text all the same. The message
//   says so from the moment a save goes out (data-conversation-edit-unanswered), so
//   a form opened again and a page from Turbo's cache know it as well. From then on
//   every text is sent, the first wording too (it would take the correction back),
//   and also when the time is over: the server alone knows what the message says.
//   A refusal is an answer: nothing was written, and the word goes again, unless a
//   save in front of it had left it there.
// * The list beside the conversation shows the last message: it hears of a saved
//   correction (`saved`), on the document when the conversation left the page
//   meanwhile (conversation-list-live).
// * Enter saves where Enter sends (data-conversation-enter-sends on the
//   conversation). Closed, a desk goes back to the reply field. A phone would
//   bring its keyboard up for that: there the pencil has the focus.
const ACCEPT = "text/html, application/json"

export default class extends Controller {
  static targets = ["pencil", "template", "form", "field", "save", "error"]
  static values = { url: String, remaining: Number, over: String, failed: String }

  connect() {
    this.element.dataset.conversationEditUntil ||= String(Date.now() + this.remainingValue)
    this.saving = false
    this.settle()
  }

  disconnect() {
    clearTimeout(this.timer)
  }

  open() {
    if (!this.hasFormTarget && this.left() > 0) {
      this.text().before(this.templateTarget.content.cloneNode(true))
      this.text().classList.add("hidden")
      this.element.dataset.conversationEditing = "true"
      const field = this.fieldTarget
      field.focus()
      field.setSelectionRange(field.value.length, field.value.length)
      // Behind the connect of the form's own controller, which gives the field its height.
      queueMicrotask(() => field.dispatchEvent(new Event("input", { bubbles: true })))
    }
    this.settle()
  }

  enter(event) {
    if (event.key !== "Enter" || event.shiftKey || event.isComposing || !this.enterSends()) return

    event.preventDefault()
    // A held Enter repeats: only the first press saves.
    if (!event.repeat) this.save(event)
  }

  cancel(event) {
    if (event.isComposing) return

    event.preventDefault()
    if (this.hasFormTarget) this.close()
  }

  async save(event) {
    event.preventDefault()
    if (this.saving || !this.hasFormTarget) return
    if (this.over()) return this.settle()

    const field = this.fieldTarget
    if (field.value === field.defaultValue && !this.unanswered()) return this.close()

    const before = this.unanswered()
    this.saving = true
    this.element.dataset.conversationEditUnanswered = "true"
    this.say("")
    this.settle()
    const { post, refused, sentence } = await this.send(field.value)
    this.saving = false
    if (post) return this.take(post)

    if (refused && !before) delete this.element.dataset.conversationEditUnanswered
    this.say(sentence || this.failedValue)
    this.settle()
  }

  // Escape belongs here while somebody writes in the form (lib/escape_owner.js):
  // it gives up the correction, and the lane behind it stays.
  ownsEscape() {
    return this.hasFormTarget && this.formTarget.contains(document.activeElement)
  }

  // --- the form --------------------------------------------------------------

  // Draws what the time and the form say, and comes back when the time is over.
  settle() {
    clearTimeout(this.timer)
    const left = this.left()
    this.pencilTarget.classList.toggle("invisible", left <= 0 || this.hasFormTarget)
    if (this.hasFormTarget) {
      this.fieldTarget.readOnly = this.saving
      this.saveTarget.disabled = this.saving || this.over()
      if (this.over() && !this.saving) this.say(this.overValue)
    }
    if (left > 0) this.timer = setTimeout(() => this.settle(), left)
  }

  close() {
    const focused = this.focused()
    this.formTarget.remove()
    this.text().classList.remove("hidden")
    delete this.element.dataset.conversationEditing
    this.settle()
    if (focused) this.focusFrom(this.element)
    this.dispatch("closed")
  }

  say(sentence) {
    if (this.hasErrorTarget) this.errorTarget.textContent = sentence
  }

  // --- the request -----------------------------------------------------------

  // => { post }, the message as it stands now, or { refused, sentence }: whether the
  // server turned the text down, and why where it says so. Neither: nobody knows
  // what became of it.
  async send(text) {
    const token = document.querySelector('meta[name="csrf-token"]')?.content || ""
    const body = new URLSearchParams({ "post[body]": text, conversation_view: this.conversation()?.dataset.conversationView || "" })
    let refused = false
    try {
      const response = await overTheNetwork(() => fetch(this.urlValue, asPage({
        accept: ACCEPT, method: "PATCH", headers: { "X-CSRF-Token": token }, body
      })))
      refused = response.type === "opaqueredirect" || (response.status >= 400 && response.status < 500)
      const answer = await overTheNetwork(() => response.text())
      const post = response.ok ? this.read(answer) : null
      if (post) return { post }
      if (response.status === 422) return { refused, sentence: JSON.parse(answer).error }
    } catch (error) {
      if (!(error instanceof Unreachable)) reportError(error)
    }
    return { refused }
  }

  // The message out of the markup of the answer, if it is this one.
  read(html) {
    const template = document.createElement("template")
    template.innerHTML = html
    const post = template.content.firstElementChild
    return post?.id === this.element.id ? post : null
  }

  take(post) {
    if (!this.element.isConnected) return this.dispatch("saved", { target: document })

    const focused = this.focused()
    this.element.replaceWith(post)
    // Behind the connect of the new message, which shows its pencil: an unseen one takes no focus.
    if (focused) queueMicrotask(() => this.focusFrom(post))
    this.dispatch("saved", { target: post })
    this.dispatch("closed", { target: post })
  }

  // --- the page --------------------------------------------------------------

  // How long the message can still be corrected, in milliseconds.
  left() {
    return Number(this.element.dataset.conversationEditUntil) - Date.now()
  }

  // Whether the form can save nothing any more.
  over() {
    return this.left() <= 0 && !this.unanswered()
  }

  // Whether a save went out and no answer said what became of it.
  unanswered() {
    return "conversationEditUnanswered" in this.element.dataset
  }

  text() {
    return this.element.querySelector("[data-conversation-post-body]")
  }

  conversation(element = this.element) {
    return element.closest("[data-conversation-view]")
  }

  enterSends(element = this.element) {
    return "conversationEnterSends" in (this.conversation(element)?.dataset || {})
  }

  // Whether the focus is the form's to give: it stands in this message, or nowhere
  // (a button that was switched off while it had the focus lost it).
  focused() {
    return this.element.contains(document.activeElement) || document.activeElement === document.body
  }

  focusFrom(message) {
    const reply = this.enterSends(message) ? this.conversation(message).querySelector("#conversation_reply:enabled") : null
    const target = reply || message.querySelector('[data-conversation-edit-target="pencil"]')
    target?.focus({ preventScroll: true })
  }
}
