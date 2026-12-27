import { Controller } from "@hotwired/stimulus"

// The server signs every offer. Comparing them never replaces the live form
// (or its unsaved radio selections) with an alternative's read-only preview.
export default class extends Controller {
  static values = { open: String, active: String, filterNames: Object, hints: Object, reasons: Object }

  connect() {
    this.workspace = this.element.querySelector(".ai-access__workspace")
    this.filters = this.element.querySelector("[data-filter]")
    this.form = this.element.querySelector("[data-tier-switch]")
    this.dialog = this.element.querySelector("[data-task-dialog]")
    const pane = new URL(location.href).searchParams.get("pane")
    this.pane = ["tasks", "details"].includes(pane) ? pane : null
    this.markChanges()
  }

  get panel() { return this.element.querySelector("[data-access-panel]:not([hidden])") }
  get currentLink() { return this.element.querySelector("[data-access-choice][aria-current]") }

  open(event) {
    if (this.modified(event)) return
    event.preventDefault()
    const link = event.currentTarget
    this.openValue = link.dataset.accessChoice
    this.currentLink?.removeAttribute("aria-current")
    link.setAttribute("aria-current", "true")
    for (const section of this.element.querySelectorAll("[data-access-panel]")) {
      section.hidden = section.dataset.accessPanel !== this.openValue
    }
    const showTasks = this.openValue === this.activeValue && this.activeValue !== "custom"
    this.showPane(this.pane || (showTasks ? "tasks" : "details"))
    this.workspace.dataset.opened = "true"
    this.updateLocation()
    if (this.currentLink.getClientRects().length === 0) this.panel.querySelector("h3").focus()
  }

  modified(event) {
    return event.metaKey || event.ctrlKey || event.shiftKey || event.altKey || event.button > 0
  }

  back(event) {
    event?.preventDefault()
    this.workspace.dataset.opened = "false"
    this.currentLink?.focus()
    this.updateLocation(true)
  }

  tab(event) {
    if (this.modified(event)) return
    event.preventDefault()
    this.pane = event.currentTarget.dataset.pane
    this.showPane(this.pane)
    this.updateLocation()
    this.panel.querySelector(".ai-access__tabs [aria-current]").focus()
  }

  showPane(pane) {
    if (!this.panel.querySelector("[data-contents=tasks]")) return
    for (const area of this.panel.querySelectorAll("[data-contents]")) {
      area.hidden = area.dataset.contents !== pane
    }
    for (const tab of this.panel.querySelectorAll(".ai-access__tabs [data-pane]")) {
      if (tab.dataset.pane === pane) tab.setAttribute("aria-current", "true")
      else tab.removeAttribute("aria-current")
    }
  }

  key(seat, processing) {
    if (seat && processing) return "both"
    return seat ? "seat" : processing ? "processing" : "neither"
  }

  filter() {
    const [seat, processing] = this.filters.querySelectorAll("input[type=checkbox]")
    this.filters.querySelector("[data-filter-label]").textContent = this.filterNamesValue[this.key(seat.checked, processing.checked)]
    let count = 0
    const exclusions = new Set()
    const reasons = this.reasonsValue
    for (const row of this.element.querySelectorAll("[data-offer]")) {
      const { offer, seat: euSeat, processing: euProcessing } = row.dataset
      const key = this.key(seat.checked && euSeat !== "true", processing.checked && euProcessing !== "true")
      exclusions.add(key)
      const reason = reasons[key]
      const panel = this.element.querySelector('[data-access-panel="' + offer + '"]')
      row.dataset.filtered = panel.dataset.filtered = String(Boolean(reason))
      panel.querySelector("[data-exclusion]").hidden = !reason
      panel.querySelector("[data-exclusion] span").textContent = reason || ""
      panel.querySelector("[data-offer-action]").hidden = Boolean(reason)
      if (!reason) count++
    }
    const result = this.element.querySelector("[data-matched]")
    result.textContent = result.dataset.format.replace("NUM", count)
    this.element.querySelector("[data-no-matches]").hidden = count > 0
    if (!count) {
      const hint = { both: "hint_both", seat: "hint_provider", processing: "hint_processing", neither: "hint_relax_both" }
      const helps = this.key(exclusions.has("seat"), exclusions.has("processing"))
      this.element.querySelector("[data-hint]").textContent = this.hintsValue[hint[helps]]
    }
    this.updateLocation(this.workspace.dataset.opened === "false")
  }

  // No page visit on a filter change. Keep bookmarks and the next POST in
  // sync with the two settings that the administrator can see.
  updateLocation(list = false) {
    const url = new URL(location.href)
    const params = url.searchParams
    params.delete("package_mode")
    if (list) params.delete("preview")
    else params.set("preview", this.openValue)
    if (this.pane) params.set("pane", this.pane)
    for (const box of this.element.querySelectorAll("[data-filter] input[type=checkbox]")) {
      const value = box.checked ? "eu" : "any"
      params.set(box.name, value)
      if (this.form) this.form.elements[box.name].value = value
    }
    url.hash = ""
    history.replaceState(history.state, "", url)
  }

  editFilter() {
    if (this.onMobilePanel) this.back()
    this.filters.open = true
    this.filters.querySelector("input[type=checkbox]:checked")?.focus()
  }

  closeFilter(event) {
    if (this.filters?.open && !this.filters.contains(event.target) && !event.target.closest("[data-exclusion]")) {
      this.filters.open = false
    }
  }

  done(event) {
    event?.preventDefault()
    this.filters.open = false
    this.filters.querySelector("summary").focus()
  }

  relax(event) {
    event.preventDefault()
    for (const box of this.filters.querySelectorAll("input[type=checkbox]")) box.checked = false
    this.filter()
    this.done()
  }

  get onMobilePanel() { return this.element.querySelector(".ai-access__mobile").getClientRects().length > 0 }

  ownsEscape() {
    return Boolean(this.dialog?.open || (this.filters?.open && this.filters.getClientRects().length) || this.onMobilePanel)
  }

  escape(event) {
    if (this.dialog?.open || !this.ownsEscape()) return
    event.preventDefault()
    if (this.filters?.open && this.filters.getClientRects().length) this.done()
    else this.back()
  }

  markChanges() {
    if (!this.form) return
    const summary = this.dialog.querySelector("[data-summary]")
    const repair = this.form.querySelector("[data-repair]")
    repair.hidden = true
    summary.replaceChildren()
    for (const row of this.form.querySelectorAll("[data-feature]")) {
      const before = row.querySelector("input[checked]")
      const after = row.querySelector("input:checked")
      // A checked but disabled tier satisfies the native radio group
      // constraint even though its value would be absent from the POST.
      const missing = !after || after.disabled
      if (missing) repair.hidden = false
      row.querySelector("input:enabled")?.setCustomValidity(missing ? repair.textContent : "")
      const changed = before !== after
      row.querySelector("[data-changed]").hidden = !changed
      row.classList.toggle("changed", changed)
      if (!changed) continue

      const item = document.createElement("li")
      const change = document.createElement("strong")
      change.textContent = (before?.dataset.tier || "–") + " → " + after.dataset.tier
      item.append(row.querySelector("th span").textContent, change)
      summary.append(item)
    }
    this.dirty = summary.childElementCount > 0
    this.form.querySelector("[data-save-actions]").hidden = !this.dirty
    for (const hint of this.element.querySelectorAll("[data-pending]")) hint.hidden = !this.dirty
  }

  discard(event) {
    event?.preventDefault()
    const field = this.form.querySelector(".changed input[checked]:enabled")
    this.form.reset()
    this.markChanges()
    if (event) field?.focus()
  }

  guard(event) {
    if (!this.dirty || event.defaultPrevented || this.modified(event)) return
    const button = event.target.closest("a, button[type=submit], input[type=submit], button:not([type])")
    if (!button || this.form.contains(button) || this.dialog.contains(button) || this.filters?.contains(button)) return
    event.preventDefault()
    this.pending = button
    this.dialog.showModal()
  }

  saveAndContinue() {
    this.dialog.close()
    if (!this.form.checkValidity()) {
      this.pane = "tasks"
      this.element.querySelector('[data-access-choice="' + this.activeValue + '"]').click()
    }
    this.form.elements.preview.value = this.openValue
    this.form.requestSubmit()
  }

  dropAndContinue() {
    this.dialog.close()
    this.discard()
    // A direct package switch posts the form. Require a separate, deliberate
    // click on that action after the user has discarded the draft.
    if (this.pending.matches("a")) this.pending.click()
    else this.pending.focus()
  }
}
