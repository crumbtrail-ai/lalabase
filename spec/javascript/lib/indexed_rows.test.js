// What: the index of a row added to a form (lib/indexed_rows.js).
// Why:  the server makes one record of two rows that share an index.
import { test } from "node:test"
import assert from "node:assert/strict"
import { nextIndex, fillIndex } from "../../../app/javascript/lib/indexed_rows.js"

test("a new row takes the index above the highest present one", () => {
  assert.equal(nextIndex([]), 0)
  assert.equal(nextIndex(["0", "1"]), 2)
  assert.equal(nextIndex(["0", "7", "3"]), 8)
})

test("ignores anything that is not an index", () => {
  assert.equal(nextIndex(["__INDEX__", undefined, "-1", "2a", "1e3", ""]), 0)
  assert.equal(nextIndex(["4", "abc"]), 5)
})

// One more than such a number is the same number again, so two rows would share it.
test("ignores a number too large to count on from", () => {
  assert.equal(nextIndex(["0", "9007199254740992"]), 1)
})

test("fills every placeholder of the template", () => {
  const html = '<select name="person[additional_details][__INDEX__][kind]"></select><input name="person[additional_details][__INDEX__][value]">'

  assert.equal(fillIndex(html, 3), '<select name="person[additional_details][3][kind]"></select><input name="person[additional_details][3][value]">')
})
