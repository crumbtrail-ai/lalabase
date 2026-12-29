import { Controller } from "@hotwired/stimulus"

// The page of the AI access in force: which areas differ from what is stored, the form
// that sets up "Inhalte finden", and the question before unsaved models are left behind.
// Nothing here is saved by itself. Without a script the same forms and links work.
export default class extends Controller {
  static targets = ["form", "bar", "count", "next", "dialog", "summary", "saveOn", "searchOpen", "searchClose", "searchForm", "examples"]
  static values = { one: String, many: String }

  // Also after "back": the browser may have put a choice back that nobody saved.
  connect() { this.mark() }

  mark() {
    if (!this.hasFormTarget) return
    this.changed = []
    for (const row of this.formTarget.querySelectorAll("[data-area-row]")) {
      const field = row.querySelector("select, input")
      const change = this.changeOf(field)
      row.querySelector("[data-area-dot]").hidden = !change
      if (change) this.changed.push({ field, name: row.dataset.areaName, change })
      const recipient = field.selectedOptions?.[0]?.dataset.recipient
      if (recipient) row.querySelector("td[data-recipient]").textContent = recipient
    }
    const count = this.changed.length
    this.barTarget.hidden = count === 0
    this.countTarget.textContent = count === 1 ? this.oneValue : this.manyValue.replace("NUM", count)
  }

  // "before → after", or nothing. A select without a stored choice shows its first option.
  changeOf(field) {
    if (!field.options) return field.value.trim() === field.defaultValue ? null : [field.defaultValue, field.value]
    const before = [...field.options].find((option) => option.defaultSelected) || field.options[0]
    const after = field.selectedOptions[0]
    return before === after ? null : [before.text, after.text]
  }

  discard(event) {
    const field = this.changed[0]?.field
    this.formTarget.reset()
    this.mark()
    if (event) field?.focus()
  }

  openSearch(event) {
    const provider = this.showSearch(event, true)
    if (!provider) return
    this.searchFormTarget.scrollIntoView({ block: "nearest" })
    provider.focus({ preventScroll: true })
  }

  // A key that was typed does not wait in a form nobody sees.
  closeSearch(event) {
    const provider = this.showSearch(event, false)
    if (!provider) return
    provider.form.reset()
    provider.dispatchEvent(new Event("change", { bubbles: true }))
    this.searchOpenTarget.focus()
  }

  // The cross takes the place of the button while the form is open. Hands back the first
  // field of the form, or nothing where the link is left to the browser.
  showSearch(event, open) {
    if (!this.hasSearchFormTarget || this.elsewhere(event)) return null
    event.preventDefault()
    this.searchFormTarget.hidden = !open
    this.searchOpenTarget.hidden = open
    this.searchCloseTarget.hidden = !open
    for (const examples of this.examplesTargets) examples.hidden = open
    return this.searchFormTarget.querySelector("select")
  }

  // The browser opens it somewhere else, so this page stays as it is.
  elsewhere(event) {
    return event.metaKey || event.ctrlKey || event.shiftKey || event.altKey || event.button > 0
  }

  guard(event) {
    if (!this.changed?.length || event.defaultPrevented || this.elsewhere(event)) return
    const way = event.target.closest("a[href], button[type=submit], input[type=submit], button:not([type])")
    if (!way || this.formTarget.contains(way) || this.dialogTarget.contains(way)) return
    event.preventDefault()
    this.way = way
    this.saveOnTarget.hidden = !way.dataset.continue
    this.summaryTarget.replaceChildren(...this.changed.map(({ name, change: [before, after] }) => {
      const item = document.createElement("li")
      const words = document.createElement("strong")
      words.textContent = (before || "–") + " → " + (after || "–")
      item.append(name + " ", words)
      return item
    }))
    this.dialogTarget.showModal()
  }

  saveAndContinue() {
    this.dialogTarget.close()
    this.nextTarget.disabled = false
    this.nextTarget.value = this.way.dataset.continue
    this.formTarget.requestSubmit()
  }

  // A link goes on. A button that writes wants a click of its own once the draft is gone.
  dropAndContinue() {
    this.dialogTarget.close()
    this.discard()
    if (this.way.matches("a")) this.way.click()
    else this.way.focus()
  }
}
