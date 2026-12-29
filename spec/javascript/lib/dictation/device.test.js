// What: one dictation the browser recognises itself (lib/dictation/device.js), against
//   a stand-in for the browser's speech recognition.
// Type: node:test with mocked timers. No test browser has a language pack, so the real
//   recognition is tried by hand; spec/system/dictation_spec.rb covers the page around it.
// Why:  this way exists so that NOTHING is sent. A browser that cannot be held to the
//   device must hear nothing at all, and a browser that can must lose no word between
//   what it is still unsure of and what it settles.
import { test, mock } from "node:test"
import assert from "node:assert/strict"
import { DeviceDictation, LAST_WORDS_MS, supported } from "../../../../app/javascript/lib/dictation/device.js"

mock.timers.enable({ apis: ["setTimeout"] })
const settle = () => new Promise((resolve) => setImmediate(resolve))

// A browser's SpeechRecognition. `status` is what it says about the language pack,
// `installs` what loading one answers, `local: false` a browser without the switch.
function browser({ status = "available", installs = true, local = true, keeps = true, throwsOnStart = false } = {}) {
  const made = []
  const asked = { available: [], install: [] }
  class Recognition {
    constructor() {
      this.started = 0
      this.stopped = 0
      this.aborted = 0
      made.push(this)
    }

    static async available(options) {
      asked.available.push(options)
      if (status instanceof Error) throw status
      return status
    }

    static async install(options) {
      asked.install.push(options)
      if (installs instanceof Error) throw installs
      return installs
    }

    start() {
      if (throwsOnStart) throw new Error("no")
      this.started += 1
    }

    stop() { this.stopped += 1 }
    abort() { this.aborted += 1 }
  }
  if (local) {
    Object.defineProperty(Recognition.prototype, "processLocally", {
      get() { return this.held === true },
      set(value) { this.held = keeps ? value : false },
      configurable: true
    })
  }
  return { Recognition, made, asked }
}

const result = (transcript, isFinal = false) => Object.assign([{ transcript }], { isFinal })

function setUp(options = {}, { maxSeconds = 600, recognition } = {}) {
  const stand = browser(options)
  const seen = { states: [], words: [], previews: [], ends: [] }
  const dictation = new DeviceDictation({
    recognition: recognition || (() => stand.Recognition),
    language: "de-DE",
    maxSeconds,
    onState: (state) => seen.states.push(state),
    onWords: (words) => seen.words.push(words),
    onPreview: (heard) => seen.previews.push(heard),
    onEnd: (reason) => seen.ends.push(reason)
  })
  const engine = () => stand.made[0]
  const hear = (...results) => engine().onresult({ results })
  return { dictation, seen, engine, hear, ...stand }
}

test("is supported only by a browser that can be held to the device", () => {
  assert.equal(supported(browser().Recognition), true)
  assert.equal(supported(browser({ local: false }).Recognition), false)
  assert.equal(supported(undefined), false)
  const { Recognition } = browser()
  Recognition.available = undefined
  assert.equal(supported(Recognition), false)
  const other = browser().Recognition
  other.install = undefined
  assert.equal(supported(other), false)
})

test("asks for the language on the device, listens there, and writes what is settled", async () => {
  const { dictation, seen, engine, hear, asked } = setUp()
  await dictation.start()

  assert.deepEqual(asked.available, [{ langs: ["de-DE"], processLocally: true }])
  assert.deepEqual(asked.install, [])
  assert.equal(engine().started, 1)
  assert.deepEqual([engine().lang, engine().continuous, engine().interimResults, engine().processLocally], ["de-DE", true, true, true])
  assert.deepEqual(seen.states, ["connecting", "connecting"])

  // The browser opened the microphone, and no sound is there yet: what is said now is lost.
  engine().onstart?.()
  assert.deepEqual(seen.states, ["connecting", "connecting"])
  engine().onaudiostart()
  assert.deepEqual(seen.states, ["connecting", "connecting", "listening"])

  hear(result("guten"))
  hear(result("guten Morgen"))
  assert.deepEqual(seen.words, [])
  assert.deepEqual(seen.previews, ["guten", "guten Morgen"])

  hear(result(" Guten Morgen. ", true))
  assert.deepEqual(seen.words, ["Guten Morgen."])
  assert.equal(seen.previews.at(-1), "")

  hear(result(" Guten Morgen. ", true), result("wie geht"))
  hear(result(" Guten Morgen. ", true), result("Wie geht es?", true))
  assert.deepEqual(seen.words, ["Guten Morgen.", " Wie geht es?"])
})

test("listens once it has words, also in a browser that never said that sound arrived", async () => {
  const { dictation, seen, engine, hear } = setUp()
  await dictation.start()
  hear(result("Guten Tag.", true))

  assert.equal(seen.states.at(-1), "listening")
  assert.deepEqual(seen.words, ["Guten Tag."])
  const stopped = dictation.stop()
  assert.equal(engine().stopped, 1)
  engine().onend()
  assert.equal(await stopped, "done")
})

test("ends when asked, with the last words the browser still settles", async () => {
  const { dictation, seen, engine, hear } = setUp()
  await dictation.start()
  engine().onaudiostart()
  hear(result("noch ein"))

  const stopped = dictation.stop()
  assert.equal(engine().stopped, 1)
  assert.equal(seen.states.at(-1), "finishing")
  assert.equal(dictation.stop(), stopped)

  hear(result("Noch ein Satz", true))
  engine().onend()
  assert.equal(await stopped, "done")
  assert.deepEqual(seen.words, ["Noch ein Satz"])
  assert.deepEqual(seen.ends, ["done"])
})

test("keeps what was heard and never settled", async () => {
  const { dictation, seen, engine, hear } = setUp()
  await dictation.start()
  engine().onaudiostart()
  hear(result("Erster Satz.", true), result(" und der Rest"))

  const stopped = dictation.stop()
  engine().onend()
  assert.equal(await stopped, "done")
  assert.deepEqual(seen.words, ["Erster Satz.", " und der Rest"])
})

test("does not wait for ever for a browser that never says it ended", async () => {
  const { dictation, seen, engine, hear } = setUp()
  await dictation.start()
  engine().onaudiostart()
  hear(result("ein Wort"))

  const stopped = dictation.stop()
  mock.timers.tick(LAST_WORDS_MS)
  assert.equal(await stopped, "done")
  assert.deepEqual(seen.words, ["ein Wort"])
  assert.equal(engine().aborted, 1)
})

test("settles nothing twice, and nothing in front of what is still open", async () => {
  const { dictation, seen, engine, hear } = setUp()
  await dictation.start()
  engine().onaudiostart()

  hear(result("eins"), result("zwei", true))
  assert.deepEqual(seen.words, [])
  assert.equal(seen.previews.at(-1), "einszwei")
  hear(result("Eins", true), result("zwei", true))
  hear(result("Eins", true), result("zwei", true))
  assert.deepEqual(seen.words, ["Eins", " zwei"])
})

test("writes no empty piece and joins white space", async () => {
  const { dictation, seen, engine, hear } = setUp()
  await dictation.start()
  engine().onaudiostart()

  hear(result("   ", true))
  hear(result("   ", true), result(" Guten\n  Tag ", true))
  assert.deepEqual(seen.words, ["Guten Tag"])
})

test("loads the language pack first, and says so", async () => {
  const { dictation, seen, engine, asked } = setUp({ status: "downloadable" })
  await dictation.start()

  assert.deepEqual(asked.install, [{ langs: ["de-DE"], processLocally: true }])
  assert.deepEqual(seen.states, ["connecting", "installing", "connecting"])
  assert.equal(engine().started, 1)
})

for (const installs of [false, new Error("no")]) {
  test(`hears nothing when the language pack does not come (${installs})`, async () => {
    const { dictation, seen, made } = setUp({ status: "downloading", installs })
    await dictation.start()

    assert.deepEqual(seen.ends, ["device_install_failed"])
    assert.equal(made.length, 0)
  })
}

test("hears nothing for a language the browser has no pack for", async () => {
  const { dictation, seen, made, asked } = setUp({ status: "unavailable" })
  await dictation.start()

  assert.deepEqual(seen.ends, ["device_language"])
  assert.deepEqual(asked.install, [])
  assert.equal(made.length, 0)
})

// The reason this file exists: without the switch a browser sends the sound to its maker.
test("hears nothing in a browser that cannot be held to the device", async () => {
  for (const options of [{ local: false }, { status: new Error("no") }]) {
    const { dictation, seen, made } = setUp(options)
    await dictation.start()

    assert.deepEqual(seen.ends, ["device_unsupported"])
    assert.equal(made.length, 0)
  }

  const none = setUp({}, { recognition: () => undefined })
  await none.dictation.start()
  assert.deepEqual(none.seen.ends, ["device_unsupported"])
})

test("never starts a recognition whose switch did not take", async () => {
  const { dictation, seen, engine } = setUp({ keeps: false })
  await dictation.start()

  assert.deepEqual(seen.ends, ["device_unsupported"])
  assert.equal(engine().started, 0)
})

test("says in the words of the page why the browser ended it", async () => {
  const reasons = {
    "not-allowed": "microphone_denied", "audio-capture": "microphone_failed", "no-speech": "silence",
    "language-not-supported": "device_language", "service-not-allowed": "device_unsupported",
    network: "device_failed", aborted: "device_ended", "something-new": "device_failed"
  }
  for (const [error, reason] of Object.entries(reasons)) {
    const { dictation, seen, engine } = setUp()
    await dictation.start()
    engine().onaudiostart()
    const handlers = { onerror: engine().onerror, onend: engine().onend }
    handlers.onerror({ error })
    assert.deepEqual(seen.ends, [reason], error)
    assert.equal(engine().onend, null)
  }
})

test("keeps the words in front of an error", async () => {
  const { dictation, seen, engine, hear } = setUp()
  await dictation.start()
  engine().onaudiostart()
  hear(result("Bis hier.", true), result(" und noch"))
  engine().onerror({ error: "network" })

  assert.deepEqual(seen.words, ["Bis hier.", " und noch"])
  assert.deepEqual(seen.ends, ["device_failed"])
})

test("says that the browser ended by itself", async () => {
  const { dictation, seen, engine } = setUp()
  await dictation.start()
  engine().onaudiostart()
  engine().onend()

  assert.deepEqual(seen.ends, ["device_ended"])
  assert.equal(seen.states.includes("finishing"), false)
})

test("is no error when somebody ends it before a word", async () => {
  const { dictation, seen, engine } = setUp()
  await dictation.start()
  engine().onaudiostart()
  const stopped = dictation.stop()
  engine().onerror({ error: "no-speech" })
  assert.deepEqual(seen.ends, [])
  engine().onend()

  assert.equal(await stopped, "done")
})

test("ends at once when stopped before the browser hears", async () => {
  const { dictation, seen, engine } = setUp()
  await dictation.start()

  assert.equal(await dictation.stop(), "done")
  assert.deepEqual(seen.ends, ["done"])
  assert.equal(engine().aborted, 1)
  assert.equal(engine().stopped, 0)
})

test("starts nothing when it was thrown away while the language pack loaded", async () => {
  let arrive
  const stand = browser({ status: "downloadable" })
  stand.Recognition.install = () => new Promise((resolve) => { arrive = resolve })
  const seen = { ends: [] }
  const dictation = new DeviceDictation({
    recognition: () => stand.Recognition, language: "de-DE", maxSeconds: 600,
    onState: () => {}, onWords: () => {}, onEnd: (reason) => seen.ends.push(reason)
  })
  const started = dictation.start()
  await settle()
  dictation.cancel()
  arrive(true)
  await started

  assert.deepEqual(seen.ends, ["cancelled"])
  assert.equal(stand.made.length, 0)
})

test("ends after its longest time, with the words until then", async () => {
  const { dictation, seen, engine, hear } = setUp({}, { maxSeconds: 60 })
  await dictation.start()
  engine().onaudiostart()
  hear(result("Lange Rede.", true))

  mock.timers.tick(60_000)
  assert.equal(engine().stopped, 1)
  assert.equal(seen.states.at(-1), "finishing")
  engine().onend()
  assert.deepEqual(seen.ends, ["max_duration"])
  assert.deepEqual(seen.words, ["Lange Rede."])
})

// Loading a language can take minutes. The time counts from the first sound.
test("counts its longest time from the first sound, and not a second less", async () => {
  const { dictation, seen, engine } = setUp({}, { maxSeconds: 60 })
  await dictation.start()
  mock.timers.tick(600_000)
  assert.deepEqual(seen.ends, [])

  engine().onaudiostart()
  mock.timers.tick(59_999)
  assert.equal(engine().stopped, 0)
  mock.timers.tick(1)
  assert.equal(engine().stopped, 1)
})

// "Send" waits for the last words and sends only after an end the person asked for.
test("stays the end somebody asked for when the longest time passes while the last words arrive", async () => {
  const { dictation, seen, engine, hear } = setUp({}, { maxSeconds: 60 })
  await dictation.start()
  engine().onaudiostart()
  mock.timers.tick(59_000)
  const stopped = dictation.stop()
  mock.timers.tick(1_000)
  hear(result("Bis morgen.", true))
  engine().onend()

  assert.equal(await stopped, "done")
  assert.deepEqual(seen.ends, ["done"])
  assert.deepEqual(seen.words, ["Bis morgen."])
})

test("says nothing more once it is over, whatever time still passes", async () => {
  const { dictation, seen, engine } = setUp({}, { maxSeconds: 60 })
  await dictation.start()
  engine().onaudiostart()
  dictation.cancel()
  mock.timers.tick(60_000 + LAST_WORDS_MS)

  assert.equal(engine().stopped, 0)
  assert.deepEqual(seen.ends, ["cancelled"])
  assert.equal(seen.states.at(-1), "listening")
})

test("loads no language for a dictation that was thrown away while the browser was asked", async () => {
  const { dictation, seen, made, asked } = setUp({ status: "downloadable" })
  const started = dictation.start()
  dictation.cancel()
  await started

  assert.deepEqual(asked.install, [])
  assert.deepEqual(seen.ends, ["cancelled"])
  assert.equal(made.length, 0)
})

test("breaks off with the reason of the browser also while the last words are on their way", async () => {
  const { dictation, seen, engine, hear } = setUp()
  await dictation.start()
  engine().onaudiostart()
  hear(result("halb"))
  const stopped = dictation.stop()
  engine().onerror({ error: "network" })

  assert.equal(await stopped, "device_failed")
  assert.deepEqual(seen.words, ["halb"])
})

test("throws away without a word, and takes its hands off the browser", async () => {
  const { dictation, seen, engine, hear } = setUp()
  await dictation.start()
  engine().onaudiostart()
  hear(result("halb"))
  const onresult = engine().onresult
  dictation.cancel()

  assert.deepEqual(seen.ends, ["cancelled"])
  assert.deepEqual(seen.words, [])
  assert.equal(engine().aborted, 1)
  assert.equal(engine().onresult, null)
  onresult.call(engine(), { results: [result("zu spät", true)] })
  assert.deepEqual(seen.words, [])
  assert.equal(await dictation.stop(), "cancelled")
})

test("says a start the browser refuses", async () => {
  const { dictation, seen } = setUp({ throwsOnStart: true })
  await dictation.start()

  assert.deepEqual(seen.ends, ["device_failed"])
})
