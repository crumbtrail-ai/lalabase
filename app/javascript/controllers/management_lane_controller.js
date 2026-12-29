import { Controller } from "@hotwired/stimulus"
import { trapTabKey } from "dialog_a11y"

// A page of the management area with a lane beside it: the tags, the areas of the AI access
// (organisations/shared/_management_split and _management_lane). The page keeps its search,
// its scroll position and what was chosen in it. Only the frame of the lane changes.
export default class extends Controller {
  static targets = ["frame", "panel"]
  static classes = ["enter"]

  // The lane names the link that stands for it on the page (data-row-link).
  panelTargetConnected(panel) {
    this.row = document.getElementById(panel.dataset.rowLink)
    this.row?.setAttribute("aria-current", "true")
    if (!panel.querySelector("[autofocus]")) panel.focus({ preventScroll: true })
  }

  panelTargetDisconnected() {
    this.row?.removeAttribute("aria-current")
  }

  // A second click on what is open closes it, just as on the members list.
  follow(event) {
    if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return
    const link = event.target.closest("a[href]")
    if (!link || link.dataset.action) return
    const beside = !this.hasPanelTarget || !this.panelTarget.contains(link)
    if (beside && this.hasPanelTarget && link.href === this.row?.href) return this.close(event)
    // A link with a question of its own does not get a second one in front of it.
    if (!link.dataset.turboConfirm && !this.canLeave()) return event.preventDefault()
    if (beside && link.dataset.turboFrame === this.frameTarget.id) this.opener = link
  }

  // A form beside the lane loads the page or its list again. One that closes a dialog does not.
  submit(event) {
    const form = event.target
    if (!this.hasPanelTarget || this.panelTarget.contains(form) || form.method === "dialog" || this.canLeave()) return
    event.preventDefault()
    const search = form.querySelector("input[type=search]")
    if (search) search.value = this.frameTarget.dataset.query || ""
  }

  // Asks only about typed text: what was picked in a list is picked again with one click.
  canLeave() {
    if (!this.hasPanelTarget) return true
    const typed = this.panelTarget.querySelectorAll("input:enabled:not([type=checkbox], [type=radio]), textarea:enabled")
    if ([...typed].every((field) => field.value === field.defaultValue)) return true
    if (!window.confirm(this.panelTarget.dataset.discardConfirm)) return false
    // The lane can outlast the answer, and must not ask about the same text again.
    for (const form of this.panelTarget.querySelectorAll("form")) {
      form.reset()
      form.querySelector("select")?.dispatchEvent(new Event("change", { bubbles: true }))
    }
    return true
  }

  // A lane that opens comes in from the side. One that shows something else stays put.
  draw(event) {
    if (event.target !== this.frameTarget) return
    const { newFrame, render } = event.detail
    if (this.hasEnterClass && !this.hasPanelTarget) newFrame.firstElementChild?.classList.add(this.enterClass)
    event.detail.render = (...frames) => this.keepPlace(() => render(...frames))
  }

  // The answer has no lane, so it is a page: the sign-in, or one that says what is gone.
  missing(event) {
    if (event.target !== this.frameTarget) return
    event.preventDefault()
    event.detail.visit(event.detail.response)
  }

  // Only on a phone does the lane cover the page and its navigation.
  keepFocus(event) {
    if (event.key === "Tab" && getComputedStyle(this.panelTarget).position === "fixed") trapTabKey(event, this.panelTarget)
  }

  ownsEscape() {
    return this.hasPanelTarget && this.panelTarget.contains(document.activeElement)
  }

  escape(event) {
    if (!this.ownsEscape() || event.defaultPrevented || event.target.matches("select")) return
    this.close(event)
  }

  close(event) {
    event.preventDefault()
    if (!this.canLeave()) return
    const link = this.link
    this.keepPlace(() => {
      this.frameTarget.removeAttribute("src")
      this.frameTarget.replaceChildren()
    })
    link?.focus({ preventScroll: true })
  }

  // The page is narrower beside the lane, so everything above the link can get higher or
  // lower. The link stays where it was clicked.
  keepPlace(change) {
    const link = this.link
    const before = link?.getBoundingClientRect().top
    change()
    if (link) window.scrollBy({ top: link.getBoundingClientRect().top - before, behavior: "instant" })
  }

  // Two links can open the same lane. The one that did gets the focus back.
  get link() {
    return this.opener?.isConnected ? this.opener : this.row
  }
}
