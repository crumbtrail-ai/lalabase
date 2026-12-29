// One dictation the browser recognises itself, on the device: no sound and no word
// passes the server, and no service hears. It answers like Dictation (start, stop,
// cancel; onState, onWords, onEnd), so the page draws both the same way. Knows no page;
// the browser's speech recognition is handed in, so it runs without one
// (spec/javascript/lib/dictation/device.test.js).
//
// * Only where the browser can be HELD to the device. Its speech recognition has a
//   switch for that (`processLocally`), and a browser that does not know the switch
//   sends the sound to its maker. Such a browser is told nothing here and hears nothing.
// * A language is a pack the browser loads once. Until it is there the state is
//   "installing", and nothing is heard.
// * The field gets what the browser calls final. What it is still unsure of goes to
//   `onPreview`, for the line beside the field.
// * Ending it is a request, as with a service: #stop resolves when the last words are
//   there.

// A browser that never says that it ended.
export const LAST_WORDS_MS = 4000

// What the browser calls an error, in the reasons of the page.
const ERRORS = {
  "not-allowed": "microphone_denied",
  "audio-capture": "microphone_failed",
  "no-speech": "silence",
  aborted: "device_ended",
  "language-not-supported": "device_language",
  "service-not-allowed": "device_unsupported"
}

// Can this browser recognise speech and be held to the device?
export function supported(Recognition) {
  return typeof Recognition === "function" && typeof Recognition.available === "function" &&
    typeof Recognition.install === "function" && "processLocally" in Recognition.prototype
}

export class DeviceDictation {
  // @param recognition [Function] () -> the SpeechRecognition class of the browser, or nothing
  // @param language [String] a language tag ("de-DE"), the one language that is heard
  // @param maxSeconds [Number] after that a dictation ends by itself
  // @param onState [Function] "connecting", "installing", "listening", "finishing"
  // @param onWords [Function] (text) the next words, with the space in front that belongs there
  // @param onPreview [Function] (text) what is heard and not settled yet, "" for nothing
  // @param onEnd [Function] (reason) once, the last call
  constructor({ recognition, language, maxSeconds, onState, onWords, onPreview, onEnd }) {
    this.Recognition = recognition()
    this.language = language
    this.maxSeconds = maxSeconds
    this.onState = onState
    this.onWords = onWords
    this.onPreview = onPreview || (() => {})
    this.onEnd = onEnd
    this.settled = 0
    this.pending = ""
    this.ended = new Promise((resolve) => { this.resolve = resolve })
  }

  async start() {
    this.onState("connecting")
    if (!supported(this.Recognition)) return this.end("device_unsupported")

    const wanted = { langs: [this.language], processLocally: true }
    let status
    try {
      status = await this.Recognition.available(wanted)
    } catch {
      return this.end("device_unsupported")
    }
    if (this.over) return
    if (status === "unavailable") return this.end("device_language")
    if (status !== "available" && !(await this.install(wanted))) return this.end("device_install_failed")
    if (this.over) return

    this.listen()
  }

  // @return [Promise<String>] the reason it ended for, once it has
  stop() {
    if (this.over || this.stopping) return this.ended

    // Not a sound was heard yet: nothing was said.
    if (!this.listening) {
      this.end("done")
      return this.ended
    }
    this.stopping = true
    // Its time running out from here on changes nothing: it ends as it was asked to.
    clearTimeout(this.limit)
    this.onState("finishing")
    this.engine.stop()
    this.timer = setTimeout(() => this.finished(), LAST_WORDS_MS)
    return this.ended
  }

  // Thrown away, with whatever was on its way.
  cancel() {
    this.end("cancelled")
  }

  // --- the browser's speech recognition ------------------------------------------

  async install(wanted) {
    this.onState("installing")
    try {
      return (await this.Recognition.install(wanted)) === true
    } catch {
      return false
    }
  }

  listen() {
    const engine = new this.Recognition()
    engine.lang = this.language
    engine.continuous = true
    engine.interimResults = true
    engine.processLocally = true
    // The switch did not take: this browser would send what is said.
    if (engine.processLocally !== true) return this.end("device_unsupported")

    // Not `onstart`: the browser says that before a sound arrives, and what is said in
    // between is lost.
    engine.onaudiostart = () => this.hears()
    engine.onresult = (event) => this.results(event)
    engine.onerror = (event) => this.failed(event.error)
    engine.onend = () => this.finished()
    this.engine = engine
    this.onState("connecting")
    try {
      engine.start()
    } catch {
      this.end("device_failed")
    }
  }

  hears() {
    if (this.over || this.listening) return

    this.listening = true
    this.onState("listening")
    this.limit = setTimeout(() => {
      this.reason = "max_duration"
      this.stop()
    }, this.maxSeconds * 1000)
  }

  // The list holds everything of this dictation: what is settled stays in it, and what
  // is behind it can still change.
  results(event) {
    if (this.over) return

    this.hears()
    let pending = ""
    for (let index = this.settled; index < event.results.length; index += 1) {
      const result = event.results[index]
      const heard = result[0]?.transcript || ""
      if (result.isFinal && pending === "") {
        this.say(heard)
        this.settled = index + 1
      } else {
        pending += heard
      }
    }
    this.pending = pending
    this.onPreview(pending.replace(/\s+/gu, " ").trim())
  }

  // Every piece after the first comes with a space in front, as a service sends it.
  say(heard) {
    const text = heard.replace(/\s+/gu, " ").trim()
    if (text === "") return

    this.onWords(this.spoke ? ` ${text}` : text)
    this.spoke = true
  }

  failed(error) {
    if (this.over) return
    // Somebody ended it before a word was said: that is no error of theirs.
    if (this.stopping && (error === "no-speech" || error === "aborted")) return

    this.reason = ERRORS[error] || "device_failed"
    this.finished()
  }

  // The browser ended it: because it was asked to, after an error, or by itself.
  finished() {
    if (this.over) return

    // What it heard and never settled is still what was said.
    this.say(this.pending)
    this.pending = ""
    this.end(this.reason || (this.stopping ? "done" : "device_ended"))
  }

  // --- the end ----------------------------------------------------------------------

  end(reason) {
    if (this.over) return

    this.over = true
    clearTimeout(this.timer)
    clearTimeout(this.limit)
    const engine = this.engine
    if (engine) {
      engine.onaudiostart = engine.onresult = engine.onerror = engine.onend = null
      // Also after its own end: a second end is nothing to it.
      try { engine.abort() } catch { /* it is gone already */ }
    }
    this.onPreview("")
    this.onEnd(reason)
    this.resolve(reason)
  }
}
