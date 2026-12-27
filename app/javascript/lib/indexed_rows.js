// What: the index of a row somebody adds to a form, for the forms whose rows travel as an
//   indexed hash (person[additional_details][3][...], ticket_attribute_definition[option_rows][3][...]).
//   The new row is a copy of a <template> with __INDEX__ in the place of its number.
// Why:  a new row needs an index no other row has, or two rows are one on the server. The
//   count of the rows is not one: after a removal it is the number of another row.

// One above the highest index present, 0 for none. Gaps from removed rows stay.
export function nextIndex(indexes) {
  const numbers = indexes
    .map((value) => (/^\d+$/.test(String(value)) ? Number(value) : NaN))
    .filter((number) => Number.isSafeInteger(number))
  return numbers.length === 0 ? 0 : Math.max(...numbers) + 1
}

// The markup of the row template with its placeholder index filled in.
export function fillIndex(html, index) {
  return html.replaceAll("__INDEX__", String(index))
}
