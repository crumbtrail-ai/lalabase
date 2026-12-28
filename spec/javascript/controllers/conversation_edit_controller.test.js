// What: the pencil at one's own message and the form it opens
//   (conversation_edit_controller.js): how long it is there, what it sends,
//   and what happens to the text when the answer is no message.
// Type: node:test, the real controller in a vm with a small fake page, a clock
//   and a fetch the test holds. The page:
//   spec/system/conversation_message_edit_spec.rb.
// Why: the text somebody corrected must not get lost (a refusal, a network that
//   is away, a time that runs out while they write), a save must not go out
//   twice, and a sign-in page must not be taken for the message.
import { test } from "node:test"
import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import { runInNewContext } from "node:vm"
import { setImmediate } from "node:timers/promises"
import * as pageRequest from "../../../app/javascript/lib/page_request.js"

const source = readFileSync(new URL("../../../app/javascript/controllers/conversation_edit_controller.js", import.meta.url), "utf8")
  .replace(/^import .*\n/gm, "")
  .replace("export default class", "class EditController")

const ADDRESS = "/org/o/conversations/c/posts/p"
const OVER = "Die Zeit ist vorbei."
const FAILED = "Nicht gespeichert."
const SENT = "Bis morgn!"

function classList(...names) {
  const set = new Set(names)
  return {
    add: (name) => set.add(name),
    remove: (name) => set.delete(name),
    toggle: (name, on) => (on ? set.add(name) : set.delete(name)),
    contains: (name) => set.has(name)
  }
}

function fixture({ remaining = 120_000, enterSends = true, until = null, replyEnabled = true, open = false, dataset = {} } = {}) {
  const page = { now: 1_000_000, active: null, inserted: 0 }
  const requests = [], timers = [], dispatched = [], reported = [], answers = new Map()

  const focusable = (name, extra = {}) => ({ name, focus() { page.active = this }, ...extra })
  const reply = focusable("reply")
  const conversation = {
    dataset: { conversationView: "v".repeat(32), ...(enterSends ? { conversationEnterSends: "" } : {}) },
    querySelector: (selector) => (selector === "#conversation_reply:enabled" && replyEnabled ? reply : null)
  }

  // A message of the page: its pencil, its text, and its form once it is open.
  function message(id) {
    const node = {
      id, isConnected: true, dataset: {}, form: null, replacedBy: null,
      // As in a browser: what nobody sees takes no focus.
      pencil: { name: "pencil", classList: classList("invisible"), focus() { if (!this.classList.contains("invisible")) page.active = this } },
      text: { classList: classList(), before(form) { node.form = form; page.inserted += 1 } },
      closest: (selector) => (selector === "[data-conversation-view]" ? conversation : null),
      querySelector(selector) {
        if (selector === "[data-conversation-post-body]") return this.text
        if (selector === '[data-conversation-edit-target="pencil"]') return this.pencil
        return null
      },
      contains(element) { return element === this.pencil || Boolean(this.form?.contains(element)) },
      replaceWith(other) {
        this.replacedBy = other
        this.isConnected = false
        // Stimulus connects what was put into the page behind the running script: then its pencil shows.
        queueMicrotask(() => other.pencil.classList.remove("invisible"))
        if (page.active && this.contains(page.active)) page.active = body
      }
    }
    return node
  }

  function form() {
    const field = focusable("field", {
      value: SENT, defaultValue: SENT, readOnly: false, selection: null, events: [],
      setSelectionRange(...range) { this.selection = range },
      dispatchEvent(event) { this.events.push(event.type) }
    })
    const save = focusable("save", { disabled: false })
    const node = { field, save, error: { textContent: "" } }
    node.contains = (element) => element === field || element === save
    node.remove = () => {
      if (node.contains(page.active)) page.active = body
      element.form = null
    }
    return node
  }

  const body = focusable("body")
  page.active = body
  const document = {
    body,
    querySelector: () => ({ content: "token" }),
    createElement: () => ({
      content: { firstElementChild: null },
      set innerHTML(html) { this.content = { firstElementChild: answers.get(html) || null } }
    })
  }
  Object.defineProperty(document, "activeElement", { get: () => page.active })

  const Controller = runInNewContext(`${source}\nEditController`, {
    Controller: class {}, ...pageRequest, document, URLSearchParams, JSON, Number, String, Boolean,
    Date: { now: () => page.now },
    Event: class { constructor(type) { this.type = type } },
    queueMicrotask,
    reportError: (error) => reported.push(error),
    setTimeout(callback, delay) { const timer = { callback, delay }; timers.push(timer); return timer },
    clearTimeout(timer) { if (timer) timer.cancelled = true },
    fetch(url, options) { return new Promise((resolve, reject) => requests.push({ url, options, resolve, reject })) }
  })

  const element = message("conversation_post_p")
  Object.assign(element.dataset, dataset)
  if (until !== null) element.dataset.conversationEditUntil = String(until)
  if (open) element.form = form()
  const controller = new Controller()
  Object.assign(controller, {
    element, urlValue: ADDRESS, remainingValue: remaining, overValue: OVER, failedValue: FAILED,
    pencilTarget: element.pencil, templateTarget: { content: { cloneNode: () => form() } },
    dispatch: (name, { target = element } = {}) => dispatched.push({ name, target })
  })
  for (const [name, read] of Object.entries({
    form: () => element.form, field: () => element.form?.field, save: () => element.form?.save, error: () => element.form?.error
  })) {
    const upper = name[0].toUpperCase() + name.slice(1)
    Object.defineProperty(controller, `has${upper}Target`, { get: () => Boolean(read()) })
    Object.defineProperty(controller, `${name}Target`, { get: read })
  }
  controller.connect()

  const event = (extra = {}) => ({ prevented: false, preventDefault() { this.prevented = true }, ...extra })
  return {
    controller, element, page, requests, timers, dispatched, reported, answers, document, reply, message, event,
    get pencilShown() { return !element.pencil.classList.contains("invisible") },
    get form() { return element.form },
    get running() { return timers.filter((timer) => !timer.cancelled) },
    // The clock moves on, and the timer that is due by then fires.
    async after(ms) {
      page.now += ms
      const due = timers.findLast((timer) => !timer.cancelled)
      if (due && due.delay <= ms) { due.cancelled = true; due.callback() }
    },
    write(text) { element.form.field.value = text },
    save() {
      const submit = event()
      controller.save(submit)
      return submit
    },
    key(key, extra = {}) {
      const press = event({ key, shiftKey: false, isComposing: false, repeat: false, ...extra })
      controller.enter(press)
      return press
    },
    async answer(index, { status = 200, html = "", type = "basic" }) {
      requests[index].resolve({ ok: status >= 200 && status < 300, status, type, text: async () => html })
      await setImmediate()
      await setImmediate()
    }
  }
}

test("the pencil is there while the time runs, and goes when it is over", async () => {
  const f = fixture({ remaining: 90_000 })
  assert.equal(f.pencilShown, true)
  assert.equal(f.running.at(-1).delay, 90_000)

  await f.after(90_000)

  assert.equal(f.pencilShown, false)
  assert.equal(f.running.length, 0)
})

// Turbo keeps a copy of the page as it stood. `remaining` in it is as old as the
// page, so the end is written on the message when it first stands there.
test("a page that comes back from the cache does not start the time again", () => {
  assert.equal(fixture({ until: 1_000_000 - 1 }).pencilShown, false)

  const running = fixture({ until: 1_000_000 + 5_000 })
  assert.equal(running.pencilShown, true)
  assert.equal(running.running.at(-1).delay, 5_000)
})

test("nothing runs on once the message leaves the page", () => {
  const f = fixture()

  f.controller.disconnect()

  assert.equal(f.running.length, 0)
})

test("the pencil opens the form in the place of the text, with the caret behind it", async () => {
  const f = fixture()

  f.controller.open()
  await setImmediate()

  assert.equal(f.form.field.value, SENT)
  assert.equal(f.element.text.classList.contains("hidden"), true)
  assert.equal(f.element.dataset.conversationEditing, "true")
  assert.equal(f.pencilShown, false)
  assert.equal(f.page.active, f.form.field)
  assert.deepEqual(f.form.field.selection, [SENT.length, SENT.length])
  assert.deepEqual(f.form.field.events, ["input"], "the field takes the height of its text")

  f.controller.open()
  assert.equal(f.page.inserted, 1, "one form")
})

test("a click that comes when the time is over opens nothing", () => {
  const f = fixture({ remaining: 1_000 })
  f.page.now += 1_000

  f.controller.open()

  assert.equal(f.form, null)
  assert.equal(f.pencilShown, false)
})

test("saving sends the text as a script that follows no redirect", () => {
  const f = fixture()
  f.controller.open()
  f.write("Bis morgen!")

  assert.equal(f.save().prevented, true)

  assert.equal(f.requests.length, 1)
  const { url, options } = f.requests[0]
  assert.equal(url, ADDRESS)
  assert.equal(options.method, "PATCH")
  assert.equal(options.redirect, "manual")
  assert.equal(options.headers["X-Requested-With"], "XMLHttpRequest")
  assert.equal(options.headers["X-CSRF-Token"], "token")
  assert.deepEqual(Object.fromEntries(options.body), { "post[body]": "Bis morgen!", conversation_view: "v".repeat(32) })
  assert.equal(f.form.field.readOnly, true, "and the text stays as it was sent until the answer is there")
  assert.equal(f.form.save.disabled, true)
})

test("the answer takes the message's place: the page and the list hear of it", async () => {
  const f = fixture()
  f.controller.open()
  f.write("Bis morgen!")
  f.save()
  const corrected = f.message("conversation_post_p")
  f.answers.set("message", corrected)

  await f.answer(0, { html: "message" })

  assert.equal(f.element.replacedBy, corrected)
  assert.deepEqual(f.dispatched.map(({ name }) => name), ["saved", "closed"])
  assert.ok(f.dispatched.every(({ target }) => target === corrected), "from the message that stands there now")
  assert.equal(f.page.active, f.reply, "and writing goes on in the reply field")
})

test("one save at a time", async () => {
  const f = fixture()
  f.controller.open()
  f.write("Bis morgen!")

  f.save()
  f.save()
  f.key("Enter")
  assert.equal(f.requests.length, 1)

  await f.answer(0, { status: 503 })
  f.save()
  assert.equal(f.requests.length, 2, "and the next one once the first is answered")
})

test("a text nobody changed closes the form and sends nothing", () => {
  const f = fixture()
  f.controller.open()

  f.save()

  assert.equal(f.requests.length, 0)
  assert.equal(f.form, null)
  assert.equal(f.element.text.classList.contains("hidden"), false)
  assert.equal("conversationEditing" in f.element.dataset, false)
  assert.equal(f.pencilShown, true)
  assert.deepEqual(f.dispatched.map(({ name }) => name), ["closed"])
})

test("a refusal stands at the form in the server's words, and the text stays", async () => {
  const f = fixture()
  f.controller.open()
  f.write("   ")
  f.save()

  await f.answer(0, { status: 422, html: JSON.stringify({ error: "Bitte schreibe eine Nachricht." }) })

  assert.equal(f.form.error.textContent, "Bitte schreibe eine Nachricht.")
  assert.equal(f.form.field.value, "   ")
  assert.equal(f.form.field.readOnly, false)
  assert.equal(f.form.save.disabled, false)
  assert.equal(f.element.replacedBy, null)

  f.write("Bis morgen!")
  f.save()
  assert.equal(f.form.error.textContent, "", "the sentence belongs to the save before")
})

const NOT_SAVED = {
  "a 404 (the participation ended)": { status: 404, html: "x" },
  "a server error": { status: 500 },
  "a server error with this message in it": { status: 500, html: "own" },
  "a redirect, which is not followed": { status: 0, type: "opaqueredirect" },
  "a session that ended": { status: 401 },
  "a page that is not this message": { status: 200, html: "foreign" },
  "an answer without any markup": { status: 200, html: "" }
}
for (const [name, response] of Object.entries(NOT_SAVED)) {
  test(`${name}: not saved, and the text stays`, async () => {
    const f = fixture()
    f.controller.open()
    f.write("Bis morgen!")
    f.save()
    f.answers.set("foreign", f.message("conversation_post_other"))
    f.answers.set("own", f.message("conversation_post_p"))

    await f.answer(0, response)

    assert.equal(f.form.error.textContent, FAILED)
    assert.equal(f.form.field.value, "Bis morgen!")
    assert.equal(f.form.save.disabled, false)
    assert.equal(f.element.replacedBy, null)
    assert.deepEqual(f.dispatched, [])
    assert.deepEqual(f.reported, [])
  })
}

test("a failure of the network says that it was not saved, and an error of the page is reported as well", async () => {
  const f = fixture()
  f.controller.open()
  f.write("Bis morgen!")
  f.save()
  f.requests[0].reject(new TypeError("Failed to fetch"))
  await setImmediate()
  await setImmediate()
  assert.equal(f.form.error.textContent, FAILED)
  assert.deepEqual(f.reported, [])

  f.save()
  await f.answer(1, { status: 422, html: "no JSON" })
  assert.equal(f.form.error.textContent, FAILED)
  assert.equal(f.reported.length, 1)
  assert.equal(f.form.save.disabled, false)
})

// The server may have stored a save whose answer never came. The page does not know, so
// it neither takes the first wording for "nothing changed" nor stops the author
// because the time is over: it lets the author send, and the server answers.
const UNANSWERED = {
  "the network failed": async (f) => { f.requests[0].reject(new TypeError("Failed to fetch")); await setImmediate(); await setImmediate() },
  "the server failed": (f) => f.answer(0, { status: 500 }),
  "the answer was not this message": (f) => {
    f.answers.set("foreign", f.message("conversation_post_other"))
    return f.answer(0, { status: 200, html: "foreign" })
  }
}
for (const [name, lose] of Object.entries(UNANSWERED)) {
  test(`a save without an answer (${name}) can be taken back: the first wording is sent`, async () => {
    const f = fixture()
    f.controller.open()
    f.write("Bis morgen!")
    f.save()
    await lose(f)

    f.write(SENT)
    f.save()

    assert.notEqual(f.form, null, "the form does not close as if nothing had been sent")
    assert.equal(f.requests.length, 2)
    assert.equal(f.requests[1].options.body.get("post[body]"), SENT)
  })

  test(`a save without an answer (${name}) can be sent again when the time is over`, async () => {
    const f = fixture({ remaining: 10_000 })
    f.controller.open()
    f.write("Bis morgen!")
    f.save()
    await lose(f)

    await f.after(10_000)

    assert.equal(f.form.error.textContent, FAILED)
    assert.equal(f.form.save.disabled, false)
    f.save()
    assert.equal(f.requests.length, 2)

    const corrected = f.message("conversation_post_p")
    f.answers.set("message", corrected)
    await f.answer(1, { html: "message" })
    assert.equal(f.element.replacedBy, corrected)
  })
}

test("a form opened again still knows of the save without an answer, whenever it was closed", async () => {
  for (const closedOnItsWay of [true, false]) {
    const f = fixture()
    f.controller.open()
    f.write("Bis morgen!")
    f.save()
    if (closedOnItsWay) f.controller.cancel(f.event())
    await UNANSWERED["the network failed"](f)
    if (!closedOnItsWay) f.controller.cancel(f.event())

    f.controller.open()
    f.save()

    assert.equal(f.requests.length, 2, `closed ${closedOnItsWay ? "before" : "after"} it failed`)
    assert.equal(f.requests[1].options.body.get("post[body]"), SENT)
  }
})

// Turbo copies the page the moment it is left: a save on its way stands in that copy.
test("a page left while a save is on its way comes back knowing of it", () => {
  const left = fixture()
  left.controller.open()
  left.write("Bis morgen!")
  left.save()

  const back = fixture({ open: true, dataset: left.element.dataset })
  back.save()

  assert.equal(back.requests.length, 1)
  assert.equal(back.requests[0].options.body.get("post[body]"), SENT)
})

// A refusal is an answer: nothing was written, and the page goes on as before the save.
const REFUSED = {
  "a sentence of the server": { status: 422, html: JSON.stringify({ error: "Bitte schreibe eine Nachricht." }) },
  "a 422 that cannot be read": { status: 422, html: "no JSON" },
  "a session that ended": { status: 401 },
  "a 404": { status: 404 },
  "a throttle": { status: 429 },
  "a redirect": { status: 0, type: "opaqueredirect" }
}
for (const [name, response] of Object.entries(REFUSED)) {
  test(`after a refusal (${name}) the first wording closes the form, and the time runs out as ever`, async () => {
    const f = fixture({ remaining: 10_000 })
    f.controller.open()
    f.write("Bis morgen!")
    f.save()
    await f.answer(0, response)

    f.write(SENT)
    f.save()
    assert.equal(f.form, null)
    assert.equal(f.requests.length, 1)

    f.controller.open()
    await f.after(10_000)
    assert.equal(f.form.error.textContent, OVER)
    assert.equal(f.form.save.disabled, true)
  })
}

test("a refusal says nothing about the save without an answer in front of it", async () => {
  const f = fixture()
  f.controller.open()
  f.write("Bis morgen!")
  f.save()
  await UNANSWERED["the network failed"](f)
  f.write("   ")
  f.save()
  await f.answer(1, REFUSED["a sentence of the server"])

  f.write(SENT)
  f.save()

  assert.equal(f.requests.length, 3)
})

test("when the time runs out over an open form the text stays, and the page says why it cannot be saved", async () => {
  const f = fixture({ remaining: 10_000 })
  f.controller.open()
  f.write("Bis morgen!")

  await f.after(10_000)

  assert.equal(f.form.field.value, "Bis morgen!")
  assert.equal(f.form.error.textContent, OVER)
  assert.equal(f.form.save.disabled, true)
  f.save()
  f.key("Enter")
  assert.equal(f.requests.length, 0)

  f.controller.cancel(f.event())
  assert.equal(f.form, null)
  assert.equal(f.pencilShown, false, "and it cannot be opened again")
})

test("a save that is on its way when the time runs out is answered by the server", async () => {
  const f = fixture({ remaining: 10_000 })
  f.controller.open()
  f.write("Bis morgen!")
  f.save()

  await f.after(10_000)
  assert.equal(f.form.error.textContent, "", "the page does not decide what the server is asked")

  await f.answer(0, { status: 422, html: JSON.stringify({ error: OVER }) })
  assert.equal(f.form.error.textContent, OVER)
  assert.equal(f.form.save.disabled, true)
})

test("Enter saves where Enter sends, and is a new line on a phone", () => {
  const desk = fixture()
  desk.controller.open()
  desk.write("Bis morgen!")
  assert.equal(desk.key("Enter", { shiftKey: true }).prevented, false)
  assert.equal(desk.key("Enter", { isComposing: true }).prevented, false)
  assert.equal(desk.key("a").prevented, false)
  assert.equal(desk.requests.length, 0)

  const held = desk.key("Enter", { repeat: true })
  assert.equal(held.prevented, true, "no line break")
  assert.equal(desk.requests.length, 0, "a held key saves nothing")

  assert.equal(desk.key("Enter").prevented, true)
  assert.equal(desk.requests.length, 1)

  const phone = fixture({ enterSends: false })
  phone.controller.open()
  phone.write("Bis morgen!")
  assert.equal(phone.key("Enter").prevented, false)
  assert.equal(phone.requests.length, 0)
})

test("Escape gives up the correction, and is the form's while somebody writes in it", () => {
  const f = fixture()
  assert.equal(f.controller.ownsEscape(), false)

  f.controller.open()
  f.write("Bis übermorgen!")
  assert.equal(f.controller.ownsEscape(), true)
  f.page.active = f.reply
  assert.equal(f.controller.ownsEscape(), false, "somebody writes elsewhere")
  f.page.active = f.form.field

  const composing = f.event({ isComposing: true })
  f.controller.cancel(composing)
  assert.equal(composing.prevented, false, "that one ends the composition")
  assert.notEqual(f.form, null)

  f.controller.cancel(f.event())
  assert.equal(f.form, null)
  assert.equal(f.requests.length, 0)
  assert.equal(f.pencilShown, true)
  assert.deepEqual(f.dispatched.map(({ name }) => name), ["closed"])
})

test("closed, a desk goes on in the reply field, a phone at the pencil", () => {
  const desk = fixture()
  desk.controller.open()
  desk.controller.cancel(desk.event())
  assert.equal(desk.page.active, desk.reply)

  const phone = fixture({ enterSends: false })
  phone.controller.open()
  phone.controller.cancel(phone.event())
  assert.equal(phone.page.active, phone.element.pencil)

  const alone = fixture({ replyEnabled: false })
  alone.controller.open()
  alone.controller.cancel(alone.event())
  assert.equal(alone.page.active, alone.element.pencil, "a reply field that takes nothing")
})

test("saved, a phone goes on at the pencil of the message that stands there now", async () => {
  const f = fixture({ enterSends: false })
  f.controller.open()
  f.write("Bis morgen!")
  f.save()
  const corrected = f.message("conversation_post_p")
  f.answers.set("message", corrected)

  await f.answer(0, { html: "message" })

  assert.equal(f.page.active, corrected.pencil)
})

test("the focus of somebody who went on elsewhere is left where it is", async () => {
  const f = fixture()
  f.controller.open()
  f.write("Bis morgen!")
  f.save()
  const elsewhere = { focus() {} }
  f.page.active = elsewhere
  f.answers.set("message", f.message("conversation_post_p"))

  await f.answer(0, { html: "message" })

  assert.equal(f.page.active, elsewhere)
})

test("given up while the save was on its way, the message still shows what was saved", async () => {
  const f = fixture()
  f.controller.open()
  f.write("Bis morgen!")
  f.save()
  f.controller.cancel(f.event())
  const corrected = f.message("conversation_post_p")
  f.answers.set("message", corrected)

  await f.answer(0, { html: "message" })

  assert.equal(f.element.replacedBy, corrected)
})

test("a save answered after the conversation left the page is told to the list all the same", async () => {
  const f = fixture()
  f.controller.open()
  f.write("Bis morgen!")
  f.save()
  f.element.isConnected = false
  f.controller.disconnect()
  f.answers.set("message", f.message("conversation_post_p"))

  await f.answer(0, { html: "message" })

  assert.equal(f.element.replacedBy, null)
  assert.deepEqual(f.dispatched, [{ name: "saved", target: f.document }])
})

test("a page from the cache with an open form goes on where it was", () => {
  const f = fixture({ until: 1_000_000 + 5_000, open: true })

  assert.equal(f.pencilShown, false)
  f.write("Bis morgen!")
  f.save()

  assert.equal(f.requests.length, 1)
})
