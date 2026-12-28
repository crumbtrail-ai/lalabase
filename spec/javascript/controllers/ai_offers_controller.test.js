// What: the comparison of the AI accesses (ai_offers_controller.js): the filter greys
//   and closes what does not match, one row is open at a time, the address keeps both.
// Type: node:test, the real controller in a vm with fake rows. The page in a browser:
//   spec/system/ai_access_spec.rb.
// Why: a greyed row that still opens offers an access the filter ruled out.
import { test } from "node:test"
import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import { runInNewContext } from "node:vm"

const source = readFileSync(new URL("../../../app/javascript/controllers/ai_offers_controller.js", import.meta.url), "utf8")
  .replace(/^import .*\n/gm, "")
  .replace("export default class", "class OffersController")

function row(offer, facts, { open = false, filtered = false } = {}) {
  const attributes = { "aria-expanded": String(open) }
  const link = {
    dataset: { href: `/choose?preview=${offer}` }, href: `/choose?preview=${offer}`,
    getAttribute: (name) => attributes[name] ?? null,
    setAttribute: (name, value) => { attributes[name] = value },
    removeAttribute(name) { name === "href" ? delete this.href : delete attributes[name] }
  }
  const note = { hidden: !filtered }
  return {
    dataset: { offer, filtered: String(filtered), ...facts }, link, note, attributes, nextElementSibling: { hidden: !open },
    querySelector: (selector) => ({ "th a": link, "[data-no-match]": note })[selector]
  }
}

function fixture(rows, checked = { seat: false, processing: false }) {
  const location = { href: "https://example.com/org/1/ai_settings/providers?locale=de" }
  const history = { state: null, replaceState: (_state, _title, url) => { location.href = String(url) } }
  const Controller = runInNewContext(`${source}\nOffersController`, { Controller: class {}, URL, location, history })
  const boxes = Object.entries(checked).map(([axis, on]) => ({ name: `${axis}_scope`, checked: on, dataset: { axis } }))
  const controller = new Controller()
  Object.assign(controller, { rowTargets: rows, legendTarget: { hidden: true }, hasFilterTarget: true, filterTarget: { querySelectorAll: () => boxes } })
  const press = (target, extra = {}) => {
    const event = { currentTarget: { closest: () => target }, button: 0, prevented: false, preventDefault() { this.prevented = true }, ...extra }
    controller.toggle(event)
    return event
  }
  return { controller, boxes, press, address: () => new URL(location.href).searchParams }
}

const isOpen = ({ attributes, nextElementSibling }) => attributes["aria-expanded"] === "true" && !nextElementSibling.hidden

test("greys, closes and locks a row that does not match, and brings it back", () => {
  const europe = row("europe", { seat: "true", processing: "true" })
  const mixed = row("mixed", { seat: "false", processing: "true" }, { open: true })
  const own = row("own", {})
  const { controller, boxes, press, address } = fixture([europe, mixed, own])

  boxes[0].checked = true
  controller.filter()
  assert.deepEqual([europe, mixed, own].map((each) => each.dataset.filtered), ["false", "true", "false"])
  assert.equal(mixed.link.href, undefined)
  assert.equal(mixed.attributes["aria-disabled"], "true")
  assert.equal(mixed.note.hidden, false)
  assert.equal(isOpen(mixed), false)
  assert.equal(controller.legendTarget.hidden, false)
  assert.deepEqual([address().get("preview"), address().get("seat_scope"), address().get("processing_scope"), address().get("locale")], [null, "eu", "any", "de"])

  press(mixed)
  assert.equal(isOpen(mixed), false)

  boxes[0].checked = false
  controller.filter()
  assert.equal(mixed.link.href, "/choose?preview=mixed")
  assert.equal(mixed.attributes["aria-disabled"], undefined)
  assert.equal(controller.legendTarget.hidden, true)
})

test("holds one row open at a time and keeps it in the address", () => {
  const rows = [row("a", { seat: "true" }), row("b", { seat: "true" })]
  const { press, address } = fixture(rows)
  press(rows[0])
  press(rows[1])
  assert.deepEqual(rows.map(isOpen), [false, true])
  assert.equal(address().get("preview"), "b")
  press(rows[1])
  assert.deepEqual(rows.map(isOpen), [false, false])
  assert.equal(address().get("preview"), null)
})

test("leaves a click for a new tab to the browser", () => {
  const only = row("a", { seat: "true" })
  const { press } = fixture([only])
  for (const extra of [{ metaKey: true }, { ctrlKey: true }, { shiftKey: true }, { button: 1 }]) assert.equal(press(only, extra).prevented, false)
  assert.equal(isOpen(only), false)
})
