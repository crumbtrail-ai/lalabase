// What: the pure rules of an open conversation (lib/conversation_live.js):
//   posts go into the list by position, the line "n new messages" counts the
//   messages of others across answers, and which failures are asked again.
// Type: node:test unit spec, with a list of plain objects for the DOM.
// Why: Turbo's append moved a late post behind newer ones (1, 2, 4, 3), and the
//   line said only what the last answer brought. And the read of a post that
//   only arrived was booked like the read of a page somebody opened, which
//   kept the session of a page nobody sat at alive. A corrected message takes
//   the place of the one the page shows, and must neither set a page back to an
//   older wording nor take the form away from an author who is writing in it.
import { test } from "node:test"
import assert from "node:assert/strict"
import {
  announce, arrivals, arrivedByItself, correctPost, markArrived, mergePosts, newestPost, noticeText, placeFor, retryable, unseenAfter
} from "../../../app/javascript/lib/conversation_live.js"

function list(...children) {
  const node = {
    children: [],
    insertBefore(child, before) {
      const index = before ? this.children.indexOf(before) : this.children.length
      assert.ok(index >= 0, "inserted before an element that is not in the list")
      this.children.splice(index, 0, child)
      child.parent = this
    }
  }
  children.forEach((child) => node.insertBefore(child, null))
  return node
}

function post(position, { kind = "message", own = false, id = `conversation_post_${position}`, edit = 0, editing = false, arrived = false } = {}) {
  const dataset = { conversationPost: kind, position: String(position), conversationEditNumber: String(edit) }
  if (own) dataset.conversationPostOwn = "true"
  if (editing) dataset.conversationEditing = "true"
  if (arrived) dataset.conversationArrived = "true"
  return {
    id, dataset,
    replaceWith(other) {
      const siblings = this.parent.children
      siblings.splice(siblings.indexOf(this), 1, other)
      other.parent = this.parent
    }
  }
}

const divider = () => ({ id: "", dataset: { conversationNewDivider: "" } })
const positions = (node) => node.children.map((child) => child.dataset.position ?? "divider")

test("a post goes behind the posts before it, not at the end", () => {
  const page = list(post(1), post(2), post(4))

  const added = mergePosts(page, [post(3)])

  assert.deepEqual(positions(page), ["1", "2", "3", "4"])
  assert.deepEqual(added.map((item) => item.dataset.position), ["3"])
})

// The late live answer of the review: the page shows 1, 2, 3, 4 (a reply's
// answer came first), and the answer that only knew 3 arrives after it.
test("a late answer with a post the page already shows leaves the order as it is", () => {
  const page = list(post(1), post(2), post(3), post(4))
  const again = post(3)

  const added = mergePosts(page, [again])

  assert.deepEqual(positions(page), ["1", "2", "3", "4"])
  assert.equal(page.children[2], again, "the post is replaced where it stands")
  assert.deepEqual(added, [])
})

// A reply's answer and a correction can cross: the answer was drawn from the
// message before it, and the page shows the new wording already.
test("an answer with an older wording leaves the corrected message, and it counts as asked for", () => {
  const corrected = post(2, { edit: 3, arrived: true })
  const page = list(post(1), corrected)

  const added = mergePosts(page, [post(2, { edit: 0 })])

  assert.equal(page.children[1], corrected)
  assert.equal(arrivedByItself(corrected), false)
  assert.deepEqual(added, [])
})

test("an answer with the same or a later wording is drawn", () => {
  const page = list(post(1, { edit: 3 }), post(2, { edit: 3 }))
  const same = post(1, { edit: 3 }), later = post(2, { edit: 4 })

  mergePosts(page, [same, later])

  assert.deepEqual(page.children, [same, later])
})

test("an answer leaves a message whose form is open", () => {
  const written = post(2, { own: true, editing: true })
  const page = list(post(1), written)

  mergePosts(page, [post(2, { own: true, edit: 1 })])

  assert.equal(page.children[1], written)
})

test("a correction takes the place of the message the page shows", () => {
  const page = list(post(1), post(2), post(3))
  const corrected = post(2, { edit: 1 })

  assert.equal(correctPost(page.children[1], corrected), "corrected")

  assert.deepEqual(positions(page), ["1", "2", "3"])
  assert.equal(page.children[1], corrected)
})

test("a correction the page shows already changes nothing, and neither does an older one", () => {
  const shown = post(2, { edit: 5 })
  const page = list(post(1), shown)

  assert.equal(correctPost(shown, post(2, { edit: 5 })), null)
  assert.equal(correctPost(shown, post(2, { edit: 4 })), null)
  assert.equal(page.children[1], shown)
})

// The numbers count per conversation, so they grow past one digit, and text
// would compare "10" as less than "9".
test("corrections are compared as numbers", () => {
  const page = list(post(1, { edit: 9 }))

  assert.equal(correctPost(page.children[0], post(1, { edit: 10 })), "corrected")
  assert.equal(correctPost(page.children[0], post(1, { edit: 9 })), null)
})

test("a correction waits while the form of that message is open", () => {
  const written = post(2, { own: true, edit: 1, editing: true })
  const page = list(post(1), written)

  assert.equal(correctPost(written, post(2, { own: true, edit: 2 })), "held")
  assert.equal(correctPost(written, post(2, { own: true, edit: 1 })), null, "one it shows already is nothing to wait for")
  assert.equal(page.children[1], written)
})

// The mark decides whether the read of a post counts as the person's own or as
// the page's (conversation-read): a correction says nothing about that.
test("a correction keeps whether the message arrived by itself", () => {
  const page = list(post(1, { arrived: true }), post(2))
  const first = post(1, { edit: 1 }), second = post(2, { edit: 2 })

  correctPost(page.children[0], first)
  correctPost(page.children[1], second)

  assert.equal(arrivedByItself(first), true)
  assert.equal(arrivedByItself(second), false)
})

test("only a post is corrected", () => {
  const page = list(post(1), divider())

  assert.equal(correctPost(page.children[1], post(2, { edit: 1 })), null)
  assert.equal(correctPost(page.children[0], { id: "x", dataset: { conversationEditNumber: "9" } }), null)
  assert.equal(correctPost(page.children[0], null), null)
  assert.deepEqual(positions(page), ["1", "divider"])
})

test("an answer after a newer one keeps the order of the conversation", () => {
  const page = list(post(1), post(2))
  mergePosts(page, [post(3), post(4), post(5)])

  mergePosts(page, [post(3), post(4)])

  assert.deepEqual(positions(page), ["1", "2", "3", "4", "5"])
})

test("a post goes in front of the 'Neu' divider that stands in front of a newer post", () => {
  const page = list(post(1), divider(), post(3))

  mergePosts(page, [post(2)])

  assert.deepEqual(positions(page), ["1", "2", "divider", "3"])
})

test("placeFor names the end of the list for the newest post", () => {
  assert.equal(placeFor([post(1), post(2)], 3), null)
  assert.equal(placeFor([], 1), null)
})

test("only posts are merged", () => {
  const page = list(post(1))

  assert.deepEqual(mergePosts(page, [{ id: "x", dataset: {} }]), [])
  assert.deepEqual(positions(page), ["1"])
})

test("the newest post is the one with the highest position, wherever it stands", () => {
  assert.equal(newestPost([post(1), post(3), divider(), post(2)]).dataset.position, "3")
  assert.equal(newestPost([divider()]), null)
})

test("what arrived is the messages of others, not one's own and not a system entry", () => {
  const found = arrivals([post(2), post(3, { own: true }), post(4, { kind: "system" }), post(5)])

  assert.deepEqual(found, [
    { id: "conversation_post_2", position: 2 },
    { id: "conversation_post_5", position: 5 }
  ])
})

// The line of the review: two messages a few seconds apart, two answers. The
// line says two and leads to the first; an answer with nothing for the reader
// (only one's own post from another tab) leaves it as it is.
test("the line counts across answers and leads to the first", () => {
  let announced = announce([], [{ id: "a", position: 5 }])
  announced = announce(announced, [{ id: "b", position: 6 }])
  announced = announce(announced, [])

  assert.deepEqual(announced.map((entry) => entry.id), ["a", "b"])
  assert.equal(noticeText(announced.length, { one: "%{count} neue Nachricht", other: "%{count} neue Nachrichten" }),
    "2 neue Nachrichten")
})

test("a message announced twice counts once", () => {
  const announced = announce([{ id: "a", position: 5 }], [{ id: "a", position: 5 }, { id: "b", position: 4 }])

  assert.deepEqual(announced, [{ id: "b", position: 4 }, { id: "a", position: 5 }])
})

test("a read booked up to a post takes what is announced up to it", () => {
  const announced = [{ id: "a", position: 5 }, { id: "b", position: 6 }, { id: "c", position: 7 }]

  assert.deepEqual(unseenAfter(announced, 6), [{ id: "c", position: 7 }])
  assert.deepEqual(unseenAfter(announced, 9), [])
})

// What a live answer brought arrived by itself: nobody asked for it. The read
// controller says so when it books the read of such a post.
test("the posts of a live answer are marked as arrived by themselves, and no other post is", () => {
  const brought = [post(2), post(3, { own: true }), divider()]

  assert.equal(markArrived(brought), brought)

  assert.equal(arrivedByItself(brought[0]), true)
  assert.equal(arrivedByItself(brought[1]), true, "one's own post from another tab arrived as well")
  assert.equal(arrivedByItself(brought[2]), false, "the divider is no post")
  assert.equal(arrivedByItself(post(4)), false, "a post the reader's own request drew")
  assert.equal(arrivedByItself(null), false)
  assert.equal(arrivedByItself(undefined), false)
})

test("the words for one and for more", () => {
  const forms = { one: "%{count} new message", other: "%{count} new messages" }

  assert.equal(noticeText(1, forms), "1 new message")
  assert.equal(noticeText(3, forms), "3 new messages")
})

test("a timeout, a throttle and a server error are asked again; a refusal is not", () => {
  for (const status of [408, 429, 500, 502, 503, 504]) assert.equal(retryable(status), true, String(status))
  for (const status of [400, 401, 403, 404, 422]) assert.equal(retryable(status), false, String(status))
})
