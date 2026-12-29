// What: the lane beside a page of the management area (management_lane_controller.js):
//   which clicks close it, which ones ask about typed text first, who gets the focus
//   back, and when it slides in.
// Type: node:test, the real controller in a vm with fake elements. In a browser:
//   spec/system/tags_management_spec.rb and spec/system/ai_access_spec.rb.
// Why: a click that is taken for the wrong one throws a typed key away, or asks about
//   text nobody typed.
import { test } from "node:test"
import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import { runInNewContext } from "node:vm"

const source = readFileSync(new URL("../../../app/javascript/controllers/management_lane_controller.js", import.meta.url), "utf8")
  .replace(/^import .*\n/gm, "")
  .replace("export default class", "class ManagementLaneController")

const link = (href, dataset = {}) => ({
  href, dataset, isConnected: true, focused: 0, attributes: {},
  setAttribute(name, value) { this.attributes[name] = value },
  removeAttribute(name) { delete this.attributes[name] },
  getBoundingClientRect: () => ({ top: 0 }),
  focus() { this.focused += 1 }
})

// typed: the value of the one text field of the lane, which was drawn empty.
function fixture({ open = true, typed = "", enter = true, answer = false } = {}) {
  const asked = []
  const row = link("/areas/finding", { turboFrame: "management_lane" })
  const select = { events: [], dispatchEvent(event) { this.events.push(event.type) } }
  const field = { value: typed, defaultValue: "" }
  const form = { resets: 0, reset() { this.resets += 1; field.value = "" }, querySelector: () => select }
  const inside = new Set()
  const panel = {
    dataset: { rowLink: "row", discardConfirm: "Discard?" }, focused: 0, autofocus: null,
    contains: (node) => inside.has(node),
    querySelector: () => panel.autofocus,
    querySelectorAll: (selector) => (selector === "form" ? [form] : [field]),
    focus() { panel.focused += 1 }
  }
  const frame = { id: "management_lane", dataset: {}, src: "/areas/finding", emptied: 0, removeAttribute() { this.src = null }, replaceChildren() { this.emptied += 1; controller.hasPanelTarget = false } }
  const window = { confirm: (question) => { asked.push(question); return answer }, scrollBy() {} }
  const document = { getElementById: (id) => (id === "row" ? row : null) }
  const Controller = runInNewContext(`${source}\nManagementLaneController`, { Controller: class {}, window, document, Event })
  const controller = new Controller()
  Object.assign(controller, { frameTarget: frame, panelTarget: panel, hasPanelTarget: open, hasEnterClass: enter, enterClass: "slide" })
  if (open) controller.panelTargetConnected(panel)
  const click = (way, extra = {}) => {
    const event = { target: { closest: () => way }, prevented: false, preventDefault() { this.prevented = true }, ...extra }
    controller.follow(event)
    return event.prevented
  }
  return { controller, panel, frame, form, field, select, row, asked, inside, click }
}

test("marks the link that stands for it, and takes the focus unless something in it does", () => {
  const { controller, panel, row } = fixture()
  assert.deepEqual([row.attributes["aria-current"], panel.focused], ["true", 1])
  controller.panelTargetDisconnected()
  assert.equal(row.attributes["aria-current"], undefined)

  panel.autofocus = {}
  controller.panelTargetConnected(panel)
  assert.equal(panel.focused, 1, "the reason of a refusal has the focus")
})

test("a second click on what is open closes it, a new tab does not", () => {
  const { click, frame, row } = fixture()
  assert.equal(click(row, { metaKey: true }), false)
  assert.equal(frame.emptied, 0)
  assert.equal(click(row), true)
  assert.deepEqual([frame.src, frame.emptied, row.focused], [null, 1, 1])
})

test("asks about typed text before a link throws it away, and about nothing else", () => {
  const other = link("/areas/speech", { turboFrame: "management_lane" })
  const untouched = fixture()
  assert.deepEqual([untouched.click(other), untouched.asked], [false, []])

  const kept = fixture({ typed: "secret" })
  assert.equal(kept.click(other), true)
  assert.deepEqual([kept.asked, kept.field.value], [["Discard?"], "secret"])

  // The lane stays until the answer is there. By then the text must be gone.
  const dropped = fixture({ typed: "secret", answer: true })
  assert.equal(dropped.click(other), false)
  assert.deepEqual([dropped.field.value, dropped.form.resets, dropped.select.events], ["", 1, ["change"]])
  assert.equal(dropped.click(other), false)
  assert.equal(dropped.asked.length, 1)
})

test("leaves a link with a question of its own, or with an action, to itself", () => {
  const { click, asked } = fixture({ typed: "secret" })
  assert.equal(click(link("/remove", { turboConfirm: "Remove?" })), false)
  assert.equal(click(link("/close", { action: "management-lane#close" })), false)
  assert.deepEqual(asked, [])
})

test("gives the focus back to the link that opened it, and to its row once that is gone", () => {
  const { controller, click, inside, row } = fixture()
  const above = link("/areas/finding#top", { turboFrame: "management_lane" })
  click(above)
  assert.equal(controller.link, above)
  // A link within the lane loads it again, but it goes with the lane.
  const within = link("/areas/finding?page=2", { turboFrame: "management_lane" })
  inside.add(within)
  click(within)
  assert.equal(controller.link, above)
  above.isConnected = false
  assert.equal(controller.link, row)
})

test("stays open while somebody keeps what was typed", () => {
  const { controller, frame } = fixture({ typed: "secret" })
  let prevented = false
  controller.close({ preventDefault() { prevented = true } })
  assert.deepEqual([prevented, frame.emptied], [true, 0])
})

test("slides in when it opens, not when it shows something else, and never for a frame inside it", () => {
  const drawn = (options, target) => {
    const { controller, frame } = fixture(options)
    const names = []
    const event = { target: target || frame, detail: { newFrame: { firstElementChild: { classList: { add: (name) => names.push(name) } } }, render: "before" } }
    controller.draw(event)
    return [names, event.detail.render === "before"]
  }
  assert.deepEqual(drawn({ open: false }), [["slide"], false])
  assert.deepEqual(drawn({ open: true }), [[], false])
  assert.deepEqual(drawn({ open: false, enter: false }), [[], false])
  assert.deepEqual(drawn({ open: false }, { id: "estimate" }), [[], true])
})

test("opens an answer without a lane as a page", () => {
  const { controller, frame } = fixture({ open: false })
  const visited = []
  const event = { target: frame, prevented: false, preventDefault() { this.prevented = true }, detail: { response: "sign-in", visit: (response) => visited.push(response) } }
  controller.missing(event)
  assert.deepEqual([event.prevented, visited], [true, ["sign-in"]])
})
