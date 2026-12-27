// What: inline_status_controller, the menu of a field in the head of a ticket, against fakes of its
//   button and menu.
// Type: node:test over the controller's own source in a vm context, the way
//   upload_zone_controller.test.js does it; how far a menu moves is lib/menu_fit.js, with a spec of
//   its own.
// Why: with three fields in the head by default (issue #536) one of these buttons stands near the
//   right edge of the row, and its menu reached past the screen of a phone and past the lane beside
//   a list, which cuts off what stands out.
import { test } from "node:test"
import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import { runInNewContext } from "node:vm"
import { menuShift } from "../../../app/javascript/lib/menu_fit.js"

const source = readFileSync(new URL("../../../app/javascript/controllers/inline_status_controller.js", import.meta.url), "utf8")
  .replace(/^import .*\n/gm, "")
  .replace("export default class", "class InlineStatusController")

const MENU_WIDTH = 192

// A button whose left edge stands at `at`, in a row that reaches from `row[0]` to `row[1]` of the
// page. The menu hangs from the button's edge (left-0), so its box is the button's place plus its
// own `left`.
function fixture({ at = 20, row = [16, 374], date } = {}) {
  const classes = new Set(["hidden"])
  const attributes = { "aria-expanded": "false" }
  const heard = new Map()
  const document = {
    addEventListener: (type, listener) => heard.set(type, listener),
    removeEventListener: (type) => heard.delete(type)
  }
  const Controller = runInNewContext(`${source}\nInlineStatusController`, { Controller: class {}, document, menuShift })
  const controller = new Controller()
  const menu = {
    classList: { add: (name) => classes.add(name), remove: (name) => classes.delete(name), contains: (name) => classes.has(name) },
    style: { left: "" },
    get offsetLeft() { return parseFloat(this.style.left) || 0 },
    getBoundingClientRect() { return { left: at + this.offsetLeft, right: at + this.offsetLeft + MENU_WIDTH } }
  }
  const submitted = []
  Object.assign(controller, {
    element: { parentElement: { getBoundingClientRect: () => ({ left: row[0], width: row[1] - row[0] }) } },
    hasMenuTarget: true, menuTarget: menu,
    hasBadgeTarget: true, badgeTarget: { setAttribute: (name, value) => { attributes[name] = value } },
    hasHiddenFieldTarget: true, hiddenFieldTarget: { value: "new" },
    hasFormTarget: true, formTarget: { requestSubmit: () => submitted.push(controller.hiddenFieldTarget.value) },
    dateFieldTarget: date
  })
  controller.connect()
  // A click reaches the button first and the document last, unless somebody stops it on the way.
  const click = () => {
    let stopped = false
    controller.toggle({ stopPropagation() { stopped = true } })
    return { stopped }
  }
  return { controller, menu, attributes, heard, submitted, click }
}

test("a menu with room stays at its button", () => {
  const { click, menu } = fixture({ at: 20 })
  click()
  assert.equal(menu.style.left, "")
})

test("a menu that would leave the row on the right ends where the row ends", () => {
  const { click, menu } = fixture({ at: 300 })
  click()
  assert.equal(menu.getBoundingClientRect().right, 374)
})

// Beside a list the window reaches further than the lane, and the lane further than the row.
test("the row counts, not the window", () => {
  const { click, menu } = fixture({ at: 1080, row: [716, 1229] })
  click()
  assert.equal(menu.getBoundingClientRect().right, 1229)
})

test("in a row narrower than the menu, the menu starts where the row starts", () => {
  const { click, menu } = fixture({ at: 100, row: [40, 180] })
  click()
  assert.equal(menu.getBoundingClientRect().left, 40)
})

test("opened again it is measured from its button, not from where it was moved to", () => {
  const { click, menu } = fixture({ at: 300 })
  click()
  const first = menu.style.left
  click()
  click()
  assert.equal(menu.style.left, first)
})

// A turned phone, or a lane somebody made wider.
test("opened again in a row that has room now, the menu is back at its button", () => {
  const row = [16, 374]
  const { click, menu } = fixture({ at: 300, row })
  click()
  click()
  row[1] = 900
  click()
  assert.equal(menu.getBoundingClientRect().left, 300)
})

test("a click inside the menu and any other key leave it open, a click beside it closes it", () => {
  const { click, controller, attributes, heard } = fixture()
  click()
  const inside = {}
  controller.element.contains = (node) => node === inside
  heard.get("click")({ target: inside })
  heard.get("keydown")({ key: "Tab" })
  assert.equal(attributes["aria-expanded"], "true")
  heard.get("click")({ target: {} })
  assert.equal(attributes["aria-expanded"], "false")
})

test("the button says whether its menu is open", () => {
  const { click, controller, attributes } = fixture()
  click()
  assert.equal(attributes["aria-expanded"], "true")
  assert.equal(controller.ownsEscape(), true)
  click()
  assert.equal(attributes["aria-expanded"], "false")
  click()
  controller.closeOnEscape({ key: "Escape" })
  assert.equal(attributes["aria-expanded"], "false")
  assert.equal(controller.ownsEscape(), false)
})

// The menus of the head stand side by side, and each one closes on a click beside it, which it
// hears on the document.
test("a click on the button goes on to the menus that are open", () => {
  const { click } = fixture()
  assert.equal(click().stopped, false)
  assert.equal(click().stopped, false)
})

// "Fertig" below a date: what the form would send is what the input holds.
function submitDate(date) {
  const { click, controller, attributes } = fixture({ date })
  click()
  let sent = true
  controller.submitDate({ preventDefault() { sent = false } })
  return { sent, open: attributes["aria-expanded"] === "true" }
}

test("another day is sent, and so is an emptied one", () => {
  assert.equal(submitDate({ defaultValue: "2026-12-31", value: "2027-01-15" }).sent, true)
  assert.equal(submitDate({ defaultValue: "2026-12-31", value: "" }).sent, true)
  assert.equal(submitDate({ defaultValue: "", value: "2027-01-15" }).sent, true)
})

test("an untouched date closes the menu and sends nothing, also where the stored value is no day", () => {
  assert.deepEqual(submitDate({ defaultValue: "2026-12-31", value: "2026-12-31" }), { sent: false, open: false })
  assert.deepEqual(submitDate({ defaultValue: "", value: "" }), { sent: false, open: false })
})

test("an option is sent and closes the menu", () => {
  const { click, controller, attributes, submitted, heard } = fixture()
  click()
  controller.select({ currentTarget: { dataset: { value: "resolved" } } })
  assert.deepEqual(submitted, ["resolved"])
  assert.equal(attributes["aria-expanded"], "false")
  assert.equal(heard.size, 0)
})

test("the empty option is sent as an empty value", () => {
  const { click, controller, submitted } = fixture()
  click()
  controller.select({ currentTarget: { dataset: { value: "" } } })
  assert.deepEqual(submitted, [""])
})
