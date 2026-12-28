// What: the page of the AI access (ai_access_controller.js): which areas count as
//   changed, and what happens to a click that would leave them behind.
// Type: node:test, the real controller in a vm with fake rows. The page in a
//   browser: spec/system/ai_access_spec.rb.
// Why: a model nobody saved must neither look saved nor be lost without a word, and
//   a button that writes must not run on the click that dropped the draft.
import { test } from "node:test"
import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import { runInNewContext } from "node:vm"

const source = readFileSync(new URL("../../../app/javascript/controllers/ai_access_controller.js", import.meta.url), "utf8")
  .replace(/^import .*\n/gm, "")
  .replace("export default class", "class AccessController")

const element = () => ({
  children: [],
  append(...parts) { this.children.push(...parts) },
  // Set as a text of its own, or made of its parts.
  get text() { return this.textContent ?? this.children.map((part) => part.text ?? part).join("") }
})

function select(texts, { stored = 0 } = {}) {
  const options = texts.map((text, index) => ({ text, defaultSelected: index === stored, dataset: { recipient: `at ${text}` } }))
  return { options, chosen: Math.max(stored, 0), focused: 0, get selectedOptions() { return [options[this.chosen]] }, focus() { this.focused += 1 } }
}

function row(name, field) {
  const dot = { hidden: true }
  const recipient = { textContent: "" }
  const found = { "select, input": field, "[data-area-dot]": dot, "td[data-recipient]": recipient }
  return { dataset: { areaName: name }, dot, recipient, field, querySelector: (selector) => found[selector] }
}

function fixture(rows) {
  const Controller = runInNewContext(`${source}\nAccessController`, { Controller: class {}, document: { createElement: element }, Event })
  const controller = new Controller()
  const form = {
    submitted: 0,
    contains: (node) => node.inForm === true,
    querySelectorAll: () => rows,
    reset() { rows.forEach(({ field }) => { field.options ? field.chosen = Math.max(field.options.findIndex((option) => option.defaultSelected), 0) : field.value = field.defaultValue }) },
    requestSubmit() { this.submitted += 1 }
  }
  Object.assign(controller, {
    hasFormTarget: true, formTarget: form, barTarget: { hidden: true }, countTarget: {}, oneValue: "one change", manyValue: "NUM changes",
    nextTarget: { disabled: true, value: "" }, saveOnTarget: {},
    dialogTarget: { open: false, contains: () => false, showModal() { this.open = true }, close() { this.open = false } },
    summaryTarget: { items: [], replaceChildren(...items) { this.items = items } }
  })
  controller.connect()
  return { controller, form }
}

function click(controller, way, extra = {}) {
  const event = { target: { closest: () => way }, button: 0, prevented: false, preventDefault() { this.prevented = true }, ...extra }
  controller.guard(event)
  return event
}

const link = (extra = {}) => ({ dataset: {}, clicked: 0, matches: () => true, click() { this.clicked += 1 }, ...extra })

test("counts the rows that differ from what is stored, and only those", () => {
  const chat = row("Chat", select(["Standard", "Large"], { stored: 1 }))
  const meetings = row("Meetings", select(["Standard", "Small"], { stored: -1 }))
  const typed = row("Tickets", { value: "own", defaultValue: "own" })
  const { controller } = fixture([chat, meetings, typed])
  assert.equal(controller.barTarget.hidden, true)

  meetings.field.chosen = 1
  controller.mark()
  assert.deepEqual([chat.dot.hidden, meetings.dot.hidden, typed.dot.hidden], [true, false, true])
  assert.equal(controller.barTarget.hidden, false)
  assert.equal(controller.countTarget.textContent, "one change")
  assert.equal(meetings.recipient.textContent, "at Small")

  typed.field.value = " other "
  controller.mark()
  assert.equal(controller.countTarget.textContent, "2 changes")

  controller.discard({})
  assert.equal(controller.barTarget.hidden, true)
  assert.equal(meetings.recipient.textContent, "at Standard")
  assert.equal(meetings.field.focused, 1)
})

test("lets every click through while nothing is changed", () => {
  const { controller } = fixture([row("Chat", select(["Standard", "Large"]))])
  assert.equal(click(controller, link()).prevented, false)
  assert.equal(controller.dialogTarget.open, false)
})

function changed() {
  const chat = row("Chat", select(["Standard", "Large"]))
  const page = fixture([chat])
  chat.field.chosen = 1
  page.controller.mark()
  return { ...page, chat }
}

test("asks before a click leaves a change behind, and names it", () => {
  const { controller } = changed()
  assert.equal(click(controller, link()).prevented, true)
  assert.equal(controller.dialogTarget.open, true)
  assert.equal(controller.saveOnTarget.hidden, true, "nothing to go on to after a save")
  assert.deepEqual(controller.summaryTarget.items.map((item) => item.text), ["Chat Standard → Large"])
})

test("does not ask inside the form, for a new tab or for a click that somebody took", () => {
  const { controller } = changed()
  for (const [way, extra] of [[link({ inForm: true }), {}], [link(), { metaKey: true }], [link(), { button: 1 }], [link(), { defaultPrevented: true }], [null, {}]]) {
    assert.equal(click(controller, way, extra).prevented, false)
  }
  assert.equal(controller.dialogTarget.open, false)
})

test("saves and says where to go on", () => {
  const { controller, form } = changed()
  click(controller, link({ dataset: { continue: "providers" } }))
  assert.equal(controller.saveOnTarget.hidden, false)
  controller.saveAndContinue()
  assert.deepEqual([controller.nextTarget.disabled, controller.nextTarget.value, form.submitted], [false, "providers", 1])
})

test("follows a dropped link, but leaves a button that writes to a click of its own", () => {
  const first = changed()
  const way = link()
  click(first.controller, way)
  first.controller.dropAndContinue()
  assert.equal(way.clicked, 1)
  assert.equal(first.controller.changed.length, 0)

  const second = changed()
  const button = link({ matches: () => false, focused: 0, focus() { this.focused += 1 } })
  click(second.controller, button)
  second.controller.dropAndContinue()
  assert.deepEqual([button.clicked, button.focused], [0, 1])
})

test("a form for finding content swaps the button for a cross, and closed again keeps no typed key", () => {
  const { controller } = fixture([])
  const events = []
  const provider = { form: { resets: 0, reset() { this.resets += 1 } }, focused: 0, focus() { this.focused += 1 }, dispatchEvent: (event) => events.push(event.type) }
  const button = { hidden: false, focused: 0, focus() { this.focused += 1 } }
  const cross = { hidden: true }
  Object.assign(controller, {
    hasSearchFormTarget: true, searchOpenTarget: button, searchCloseTarget: cross, examplesTargets: [{ hidden: false }],
    searchFormTarget: { hidden: true, querySelector: () => provider, scrollIntoView() {} }
  })
  const click = { button: 0, preventDefault() {} }
  const drawn = () => [controller.searchFormTarget.hidden, controller.examplesTargets[0].hidden, button.hidden, cross.hidden]
  controller.openSearch(click)
  assert.deepEqual(drawn(), [false, true, true, false])
  assert.deepEqual([provider.form.resets, provider.focused], [0, 1])

  // The link in the table says "set up": a second click on it closes nothing and keeps what was typed.
  controller.openSearch(click)
  assert.deepEqual(drawn(), [false, true, true, false])
  assert.deepEqual([provider.form.resets, provider.focused], [0, 2])

  controller.closeSearch(click)
  assert.deepEqual(drawn(), [true, false, false, true])
  assert.equal(provider.form.resets, 1)
  assert.deepEqual(events, ["change"])
  assert.equal(button.focused, 1)
})
