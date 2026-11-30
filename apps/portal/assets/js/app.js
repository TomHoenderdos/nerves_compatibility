// If you want to use Phoenix channels, run `mix help phx.gen.channel`
// to get started and then uncomment the line below.
// import "./user_socket.js"

// You can include dependencies in two ways.
//
// The simplest option is to put them in assets/vendor and
// import them using relative paths:
//
//     import "../vendor/some-package.js"
//
// Alternatively, you can `npm install some-package --prefix assets` and import
// them using a path starting with the package name:
//
//     import "some-package"
//
// If you have dependencies that try to import CSS, esbuild will generate a separate `app.css` file.
// To load it, simply add a second `<link>` to your `root.html.heex` file.

// Include phoenix_html to handle method=PUT/DELETE in forms and buttons.
import "phoenix_html"
// Establish Phoenix Socket and LiveView configuration.
import {Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"
import {hooks as colocatedHooks} from "phoenix-colocated/portal"
// Cinder 0.18's filters mount its colocated `.PartialInputs` hook.
import {hooks as cinderHooks} from "phoenix-colocated/cinder"
import topbar from "../vendor/topbar"
import {initWebAuthn} from "./webauthn"
import {initPackagePicker} from "./package_picker"

const csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content")
// `disconnectedTimeout` is how long a socket may be down before the
// "We can't find the internet" toast in `PortalWeb.Layouts` is shown. It
// exists to swallow reconnects fast enough that nobody needed to know about
// them, and LiveView's 500ms default is not long enough for the one that
// happens most often here.
//
// Firefox throttles timers in a background tab, so the 30s Phoenix heartbeat
// never fires and the socket dies unnoticed. Refocusing the tab runs
// `Socket.handleVisibilityChange`, which tears the dead socket down and opens
// a new one -- a fresh TLS handshake plus a LiveView rejoin, round-tripping to
// the VPS. That reliably takes longer than 500ms, so every return to a tab
// left open flashed the toast for the split second before the rejoin landed.
//
// 2s covers that round trip with room to spare. The cost is that a genuinely
// dead connection is announced 1.5s later than it used to be, which is well
// inside the time it takes someone to notice the page has stopped responding.
//
// `longPollFallbackMs: 5000`: if the websocket has not opened within 5s,
// Phoenix (1.8.13, `Socket.connectWithFallback`) switches to long-poll. That
// keeps the interactive parts working (load more, the log filter, flash
// dismissal) for visitors whose network blocks websockets. It used to be
// 2.5s, which a deploy restart was enough to exceed.
//
// The catch is that a fallback which connects before the websocket ever
// passed a health check is memorised for the tab in sessionStorage as
// `phx:fallback:LongPoll`, and every later page in the tab then starts on
// long-poll without trying the websocket. Measured: one client made 1,409
// `/live/longpoll` requests against 32 websocket connects in a day, while
// websockets go through Apache fine (101). Clearing the flag at boot means a
// tab that fell back once (say, during a restart) tries the websocket again
// on its next page load; a network that really blocks websockets just falls
// back again after 5s.
try {
  sessionStorage.removeItem("phx:fallback:LongPoll")
} catch (_e) {
  // sessionStorage can throw when storage is disabled; nothing to clear then.
}

const liveSocket = new LiveSocket("/live", Socket, {
  longPollFallbackMs: 5000,
  disconnectedTimeout: 2000,
  params: {_csrf_token: csrfToken},
  hooks: {...cinderHooks, ...colocatedHooks},
  // A <details> the user opened stays open when a patch re-renders it: the
  // server never renders `open`, so without this saving a field inside one
  // (the triage note) would fold it shut mid-typing.
  dom: {
    onBeforeElUpdated(from, to) {
      if (from.tagName === "DETAILS" && from.open) to.setAttribute("open", "")
    },
  },
})

// Show progress bar on live navigation and form submits
topbar.config({barColors: {0: "#29d"}, shadowColor: "rgba(0, 0, 0, .3)"})
window.addEventListener("phx:page-loading-start", _info => topbar.show(300))
window.addEventListener("phx:page-loading-stop", _info => topbar.hide())

// connect if there are any LiveViews on the page
liveSocket.connect()

initWebAuthn()
initPackagePicker()

// The bulk rebuild Start button confirms through phoenix_html's
// `data-confirm`, whose text is fixed when the page renders. Starting a sweep
// queues forced Docker builds, so the question names the limit and scope the
// form holds at the moment of the click. This capture listener runs before
// phoenix_html's own click handler reads the attribute.
window.addEventListener("click", e => {
  const button = e.target.closest && e.target.closest("[data-bulk-confirm]")
  if (!button || !button.form) return
  const limit = button.form.elements.namedItem("limit").value
  const what = button.form.querySelector("input[name='what']:checked")
  const scope = what ? what.parentElement.textContent.trim() : "All targets + argus"
  button.setAttribute(
    "data-confirm",
    `Queue forced Docker builds for up to ${limit} packages (${scope})?`
  )
}, true)

// expose liveSocket on window for web console debug logs and latency simulation:
// >> liveSocket.enableDebug()
// >> liveSocket.enableLatencySim(1000)  // enabled for duration of browser session
// >> liveSocket.disableLatencySim()
window.liveSocket = liveSocket

// The lines below enable quality of life phoenix_live_reload
// development features:
//
//     1. stream server logs to the browser console
//     2. click on elements to jump to their definitions in your code editor
//
if (process.env.NODE_ENV === "development") {
  window.addEventListener("phx:live_reload:attached", ({detail: reloader}) => {
    // Enable server log streaming to client.
    // Disable with reloader.disableServerLogs()
    reloader.enableServerLogs()

    // Open configured PLUG_EDITOR at file:line of the clicked element's HEEx component
    //
    //   * click with "c" key pressed to open at caller location
    //   * click with "d" key pressed to open at function component definition location
    let keyDown
    window.addEventListener("keydown", e => keyDown = e.key)
    window.addEventListener("keyup", _e => keyDown = null)
    window.addEventListener("click", e => {
      if(keyDown === "c"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtCaller(e.target)
      } else if(keyDown === "d"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtDef(e.target)
      }
    }, true)

    window.liveReloader = reloader
  })
}

