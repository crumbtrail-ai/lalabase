import { Controller } from "@hotwired/stimulus"
import { menuShift } from "menu_fit"

// Connects to data-controller="inline-status"
// The control of a field in the head of a ticket (tickets/_ticket_head_control):
// a button with the value, and a menu with the options of a select or the input
// of a date.
export default class extends Controller {
  static targets = ["form", "menu", "badge", "hiddenField"]

  connect() {
    this.closeOnClickOutside = this.closeOnClickOutside.bind(this)
    this.closeOnEscape = this.closeOnEscape.bind(this)
  }

  toggle(event) {
    event.stopPropagation()
    if (this.hasMenuTarget) {
      const isOpen = !this.menuTarget.classList.contains("hidden")
      isOpen ? this.close() : this.open()
    }
  }

  open() {
    if (!this.hasMenuTarget) return
    this.menuTarget.classList.remove("hidden")
    this.fit()
    if (this.hasBadgeTarget) this.badgeTarget.setAttribute("aria-expanded", "true")
    document.addEventListener("click", this.closeOnClickOutside)
    document.addEventListener("keydown", this.closeOnEscape)
  }

  // The menu hangs from the left edge of its button, and the button can stand anywhere in a
  // wrapped row. It stays inside that row: the lane beside a list cuts off what reaches past
  // it, on a phone the screen does. Moved through `left`, never a transform: the lane would
  // keep a scrollbar for the menu that did not move (details_autoclose_controller).
  fit() {
    const menu = this.menuTarget
    menu.style.left = ""
    const row = this.element.parentElement.getBoundingClientRect()
    const { left, right } = menu.getBoundingClientRect()
    const shift = menuShift({ left: left - row.left, right: right - row.left }, row.width, 0)
    if (shift !== 0) menu.style.left = `${menu.offsetLeft + shift}px`
  }

  close() {
    if (!this.hasMenuTarget) return
    this.menuTarget.classList.add("hidden")
    if (this.hasBadgeTarget) this.badgeTarget.setAttribute("aria-expanded", "false")
    document.removeEventListener("click", this.closeOnClickOutside)
    document.removeEventListener("keydown", this.closeOnEscape)
  }

  select(event) {
    const value = event.currentTarget.dataset.value
    if (this.hasHiddenFieldTarget) {
      this.hiddenFieldTarget.value = value
    }
    this.close()
    if (this.hasFormTarget) {
      this.formTarget.requestSubmit()
    }
  }

  // Legacy: auto-submit when native select changes (fallback)
  submit() {
    if (this.hasFormTarget) {
      this.formTarget.requestSubmit()
    } else {
      this.element.requestSubmit()
    }
  }

  closeOnClickOutside(event) {
    if (!this.element.contains(event.target)) {
      this.close()
    }
  }

  // Escape owner (lib/escape_owner.js): the lane behind stays open while this is true.
  ownsEscape() {
    return this.hasMenuTarget && !this.menuTarget.classList.contains("hidden")
  }

  closeOnEscape(event) {
    if (event.key === "Escape") {
      this.close()
    }
  }

  disconnect() {
    document.removeEventListener("click", this.closeOnClickOutside)
    document.removeEventListener("keydown", this.closeOnEscape)
  }
}
