// What: detail_settings_modal_controller, what the dialog "Customize detail view" sends when one of
//   its switches moves, and what its preview shows.
// Type: node:test over the controller's own source in a vm context, the way
//   upload_zone_controller.test.js does it; the dialog is a list of radios and previews.
// Why: the fields in the head of a ticket follow a default until somebody switches one on or off
//   (issue #536). The dialog used to send its whole list with every setting, so a click on "Actions:
//   Icons" turned the default of that day into a choice for good.
import { test } from "node:test"
import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import { runInNewContext } from "node:vm"

const source = readFileSync(new URL("../../../app/javascript/controllers/detail_settings_modal_controller.js", import.meta.url), "utf8")
  .replace(/^import .*\n/gm, "")
  .replace("export default class", "class DetailSettingsModalController")

const radio = (name, value, dataset = {}) => ({ name: `${name[0]}[${name[1]}]`, value, checked: false, dataset })
const setting = (key, ...values) => values.map(value => radio(["detail_settings", key], value))
const toggle = (key) => ["on", "off"].map(value => radio(["field_toggle", key], value, { fieldKey: key }))
const custom = (key) => ["off", "text", "colored"].map(value => radio(["custom_field_display", key], value, { customFieldKey: key }))

function preview(field, mode) {
  const classes = new Set(["hidden"])
  return {
    dataset: { previewField: field, ...(mode ? { previewCustomMode: mode } : {}) },
    classList: { toggle: (name, on) => { on ? classes.add(name) : classes.delete(name) } },
    get shown() { return !classes.has("hidden") }
  }
}

// The dialog of a project with a status, a priority and a due date, as its template draws it.
function fixture({ shown = ["assignees", "custom_status", "custom_priority", "custom_due_date", "tags"], own = {} } = {}) {
  const radios = [
    ...setting("assignee_display", "full_name", "off"), ...setting("action_bar", "text", "icons"),
    ...toggle("tags"), ...toggle("created_at"),
    ...custom("custom_due_date"), ...custom("custom_priority"), ...custom("custom_status")
  ]
  const previews = {
    status: { text: preview("custom_status", "text"), colored: preview("custom_status", "colored") },
    dueDate: preview("custom_due_date")
  }
  const everyPreview = [previews.status.text, previews.status.colored, previews.dueDate]
  const modal = {
    querySelectorAll(selector) {
      const checked = radios.filter(entry => entry.checked)
      if (selector === 'input[type="radio"]:checked') return checked
      const named = selector.match(/^input\[name\^="(\w+)\["\]:checked$/)
      if (named) return checked.filter(entry => entry.name.startsWith(`${named[1]}[`))
      const field = selector.match(/^\[data-preview-field="(\w+)"\](:not\(\[data-preview-custom-mode\]\))?$/)
      return everyPreview.filter(el => el.dataset.previewField === field[1] && !(field[2] && el.dataset.previewCustomMode))
    }
  }
  const sent = []
  const context = {
    Controller: class {},
    console,
    fetch: async (_url, request) => { sent.push(JSON.parse(request.body).view_configuration); return { ok: false } },
    document: { querySelector: () => ({ content: "token" }) }
  }
  const controller = new (runInNewContext(`${source}\nDetailSettingsModalController`, context))()
  Object.assign(controller, {
    modalTarget: modal, shownValue: shown, updateUrlValue: "/view_configuration", hasColorHintTarget: false,
    previewAssigneeTargets: [], previewActionBarTargets: []
  })

  const choose = (key, value) => radios.filter(entry => entry.name.endsWith(`[${key}]`))
    .forEach(entry => { entry.checked = entry.value === value })
  choose("assignee_display", "full_name")
  choose("action_bar", "text")
  for (const key of ["tags", "created_at"]) choose(key, shown.includes(key) ? "on" : "off")
  for (const key of ["custom_status", "custom_priority", "custom_due_date"]) choose(key, shown.includes(key) ? own[key] || "colored" : "off")
  controller.initialize?.()

  // A click on a radio and the save it leads to, without the pause in between.
  const click = async (key, value) => { choose(key, value); controller.updatePreview(); await controller.save(); return sent.at(-1) }
  return { controller, click, sent, previews }
}

test("a setting that is no field leaves the fields to the default", async () => {
  const { click } = fixture()
  const request = await click("action_bar", "icons")
  assert.equal(request.detail_settings.action_bar, "icons")
  assert.equal("header_columns" in request, false)
})

test("the look of a field is no choice of fields either", async () => {
  const { click } = fixture()
  const request = await click("custom_status", "text")
  assert.equal(request.detail_settings.custom_field_display.custom_status, "text")
  assert.equal("header_columns" in request, false)
})

test("a field switched off leaves the others in their order", async () => {
  const { click } = fixture()
  const request = await click("custom_priority", "off")
  assert.deepEqual(request.header_columns, ["assignees", "custom_status", "custom_due_date", "tags"])
})

test("a field switched on goes behind the ones that show", async () => {
  const { click } = fixture()
  const request = await click("created_at", "on")
  assert.deepEqual(request.header_columns, ["assignees", "custom_status", "custom_priority", "custom_due_date", "tags", "created_at"])
})

test("a field switched back reaches the server, and so does the list with every later save", async () => {
  const { click } = fixture()
  await click("custom_priority", "off")
  const back = await click("custom_priority", "colored")
  assert.deepEqual(back.header_columns, ["assignees", "custom_status", "custom_priority", "custom_due_date", "tags"])
  const later = await click("action_bar", "icons")
  assert.deepEqual(later.header_columns, back.header_columns)
})

test("a list the reader chose keeps its order", async () => {
  const { click } = fixture({ shown: ["tags", "custom_status", "assignees"], own: { custom_status: "text" } })
  const request = await click("created_at", "on")
  assert.deepEqual(request.header_columns, ["tags", "custom_status", "assignees", "created_at"])
})

test("a field that is no longer offered is not a switch: the list goes only with a real one", async () => {
  const { click } = fixture({ shown: ["assignees", "custom_gone", "tags"] })
  const untouched = await click("action_bar", "icons")
  assert.equal("header_columns" in untouched, false)
  const switched = await click("tags", "off")
  assert.deepEqual(switched.header_columns, ["assignees"])
})

test("the preview shows the look that is chosen, and a date in both", async () => {
  const { click, previews } = fixture()
  await click("custom_status", "text")
  assert.deepEqual([previews.status.text.shown, previews.status.colored.shown], [true, false])
  await click("custom_status", "off")
  assert.deepEqual([previews.status.text.shown, previews.status.colored.shown], [false, false])
  for (const [mode, shown] of [["text", true], ["colored", true], ["off", false]]) {
    await click("custom_due_date", mode)
    assert.equal(previews.dueDate.shown, shown, mode)
  }
})
