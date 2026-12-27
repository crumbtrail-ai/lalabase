import { Controller } from "@hotwired/stimulus"

// The comparison of the AI accesses: the filter greys the rows that do not match, a row
// opens in place. Neither asks the server; the address keeps both, so a reload and a
// shared link show the same table. The server draws the same states without a script.
export default class extends Controller {
  static targets = ["filter", "legend", "row"]

  filter() {
    const strict = this.boxes.filter((box) => box.checked)
    for (const row of this.rowTargets) {
      const facts = row.dataset
      // Without facts the row is the own key, which no filter is about.
      const out = strict.some((box) => facts[box.dataset.axis] === "false")
      const link = row.querySelector("th a")
      facts.filtered = String(out)
      row.querySelector("[data-no-match]").hidden = !out
      if (out) {
        link.removeAttribute("href")
        link.setAttribute("aria-disabled", "true")
        this.show(row, false)
      } else {
        link.href = link.dataset.href
        link.removeAttribute("aria-disabled")
      }
    }
    this.legendTarget.hidden = strict.length === 0
    this.remember()
  }

  // The whole row opens it; what stands in the opened part is its own.
  toggle(event) {
    if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey || event.button > 0) return
    event.preventDefault()
    const row = event.currentTarget.closest("tr")
    if (row.dataset.filtered === "true") return
    const open = !this.isOpen(row)
    for (const other of this.rowTargets) this.show(other, open && other === row)
    this.remember()
  }

  get boxes() {
    return this.hasFilterTarget ? [...this.filterTarget.querySelectorAll("input[type=checkbox]")] : []
  }

  isOpen(row) {
    return row.querySelector("th a").getAttribute("aria-expanded") === "true"
  }

  show(row, open) {
    row.querySelector("th a").setAttribute("aria-expanded", String(open))
    row.nextElementSibling.hidden = !open
  }

  remember() {
    const url = new URL(location.href)
    const open = this.rowTargets.find((row) => this.isOpen(row))
    if (open) url.searchParams.set("preview", open.dataset.offer)
    else url.searchParams.delete("preview")
    for (const box of this.boxes) url.searchParams.set(box.name, box.checked ? "eu" : "any")
    history.replaceState(history.state, "", url)
  }
}
