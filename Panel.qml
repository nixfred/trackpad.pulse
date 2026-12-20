pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls
import Quickshell
import Quickshell.Io
import qs.Ui
import qs.Commons
import qs.Commons as Commons
import "Model.js" as Model
import "Curve.js" as Curve
import "Pulse.js" as Pulse

// Trackpad Pulse: a trackpad that shows you what your fingers are doing, on
// top of Trackpad Plus's per-device controls and pointer-feel editor.
//
// Two halves, kept deliberately separate:
//   * settings — David Fano's trackpads.py and the action queue below it,
//     unchanged in behaviour: every write is scoped to one device, debounced,
//     journalled and rolled back on failure;
//   * telemetry — the Trackpad Pulse recorder (collectors/trackpad_pulse.py),
//     a user service that reads the pad's own event node and writes
//     snapshot / live / history files this panel only ever reads.
Panel {
  id: root
  moduleName: "nixfred.trackpad-pulse"
  ipcTarget: "nixfred.trackpad-pulse"
  manageIpc: false

  property string releaseVersion: ""
  FileView {
    path: Qt.resolvedUrl("manifest.json")
    onLoaded: {
      try { root.releaseVersion = JSON.parse(text()).version || "" }
      catch (error) { root.releaseVersion = "" }
    }
  }

  // ---- settings state (Trackpad Plus) --------------------------------------
  // Each panel instance can select a device; the helper serializes writes across bars.
  property var devices: []
  property string selectedDevice: "apple"
  property string selectedLabel: "Apple"
  property bool deviceConnected: false
  property bool hasSavedSettings: false
  property string deviceName: ""
  property bool touchpadEnabled: true
  property bool naturalScroll: false
  property bool tapToClick: true
  property bool disableWhileTyping: true
  property bool clickfingerBehavior: true
  property bool pointerAcceleration: true
  property var pointerFeel: ({ profile: "adaptive", curve: Curve.defaults() })
  property var previousFeels: ({})
  property bool editingCurve: false
  property bool deviceSettingsOpen: false
  property real scrollScale: 1
  property real scrollFactor: 0.2
  property real pointerSpeed: 0.0
  property real pendingPointerSpeed: 0.0
  property string settingsError: ""
  property string readError: ""
  property string writeError: ""
  property bool writeInFlight: false
  property var optimizationEntry: null
  property int optimizationWrites: 0
  readonly property bool settingsBusy: writeInFlight || actionProc.running || pendingActions.length > 0 || scrollDebounce.running || pointerDebounce.running
  readonly property bool pulseBusy: pulseProc.running || optimizationEntry !== null
  property var pendingActions: []
  property int editGeneration: 0
  property int stateGeneration: 0
  property bool refreshPending: false
  readonly property string backend: decodeURIComponent(String(Qt.resolvedUrl("trackpads.py")).replace(/^file:\/\//, ""))

  function updateState(raw) {
    let data
    try { data = JSON.parse(raw) } catch (e) { data = null }
    if (!data || data.error || !Array.isArray(data.devices) || data.devices.some(function(row) {
      return !row || !row.id || !row.settings || !Array.isArray(row.names)
    })) {
      readError = (data && data.error) || "Could not read trackpad settings"
      settingsError = readError
      return
    }
    if (settingsError === readError) settingsError = ""
    readError = ""
    devices = data.devices
    loadSelection()
  }

  function loadSelection() {
    var row = null
    for (let i = 0; i < devices.length; i++) {
      if (devices[i].id === selectedDevice) row = devices[i]
    }
    if (!row && devices.length) { row = devices[0]; selectedDevice = row.id }
    if (!row || (proposal && proposal.device !== selectedDevice)) proposal = null
    if (!row) { deviceName = ""; deviceConnected = false; selectedLabel = ""; return }
    selectedLabel = row.label
    deviceConnected = row.connected
    hasSavedSettings = row.configured !== false
    deviceName = row.names[0] || ""
    var v = row.settings
    touchpadEnabled = v.enabled
    naturalScroll = v.natural_scroll
    tapToClick = v.tap_to_click
    disableWhileTyping = v.disable_while_typing
    clickfingerBehavior = v.clickfinger_behavior
    pointerAcceleration = v.accel_profile !== "flat"
    pointerFeel = Curve.fromSettings(v)
    var previous = Curve.copy(previousFeels)
    if (row.previous_pointer_feel) previous[selectedDevice] = row.previous_pointer_feel
    else delete previous[selectedDevice]
    previousFeels = previous
    scrollScale = v.scroll_scale || Math.max(1, v.scroll_factor)
    scrollFactor = v.scroll_factor / scrollScale
    pendingScrollFactor = scrollFactor
    pointerSpeed = v.sensitivity
    pendingPointerSpeed = pointerSpeed
  }

  function selectDevice(key) {
    // Flush pending slider edits against the OLD device before changing selection.
    if (scrollDebounce.running) { scrollDebounce.stop(); commitScrollFactor() }
    if (pointerDebounce.running) { pointerDebounce.stop(); commitPointerSpeed() }
    selectedDevice = key
    settingsError = ""
    loadSelection()
  }

  function enqueue(option, value) {
    var queue = pendingActions.slice()
    // Replace only consecutive writes of the same scalar; preserve profile/undo ordering.
    var last = queue.length ? queue[queue.length - 1] : null
    if (last && last.device === selectedDevice && last.option === option && option !== "pointer_feel") {
      queue.pop()
    }
    if (queue.length >= 128) {
      settingsError = "Too many pending changes; wait for them to finish"
      loadSelection()
      return
    }
    editGeneration++
    settingsError = ""
    queue.push({ device: selectedDevice, option: option, value: value })
    pendingActions = queue
    // Keep the local snapshot consistent while queued writes finish.
    for (let i = 0; i < devices.length; i++) {
      if (devices[i].id === selectedDevice) {
        let settings = devices[i].settings
        if (option === "pointer_feel") {
          devices[i].previous_pointer_feel = Curve.fromSettings(settings)
          settings.accel_profile = value.profile === "mac" || value.profile === "custom" ? "custom" : value.profile
          settings.curve = Curve.copy(value.curve)
          settings.curve_preset = value.profile === "mac" ? "mac" : "custom"
        } else if (option === "scroll_scale") {
          let oldScale = settings.scroll_scale || Math.max(1, settings.scroll_factor)
          settings.scroll_factor = Math.round(settings.scroll_factor * value / oldScale * 1000000) / 1000000
          settings.scroll_scale = value
        } else settings[option] = value
      }
    }
    runNextAction()
  }

  function runNextAction() {
    if (writeInFlight || actionProc.running || pendingActions.length === 0) return
    writeInFlight = true
    writeError = ""
    var queue = pendingActions.slice()
    var next = queue.shift()
    pendingActions = queue
    actionProc.command = bounded(10, ["python3", backend, "set", next.device, next.option, JSON.stringify(next.value)])
    actionProc.running = true
  }

  // Pending scroll factor while dragging the slider.
  property real pendingScrollFactor: 0.4
  property bool scrollSetQueued: false

  // ---- Cursor navigation (controls page) ----
  property string focusSection: "header"
  property int selectedIndex: 0
  property bool cursorActive: false

  readonly property var allSections: ["device", "header", "scroll"].concat(
    pointerFeel.profile === "mac" || pointerFeel.profile === "custom" ? [] : ["pointer"]
  ).concat(["scale", "acceleration", "natural", "tap", "typing", "clickfinger"])

  readonly property string icon: {
    if (!deviceName) return ""
    return touchpadEnabled ? "󰟸" : "󰤳"
  }

  readonly property string heroStatusText: deviceConnected
    ? (touchpadEnabled ? (hasSavedSettings ? "Settings saved separately" : "Ready to customize") : "Trackpad disabled")
    : "Disconnected · settings remembered"

  readonly property color hoverFill: Qt.alpha(ink, 0.07)

  function moveCursor(delta) {
    var sections = allSections
    var sIdx = sections.indexOf(focusSection)
    if (sIdx < 0) { focusSection = sections[0]; return }

    if (delta > 0) {
      if (sIdx < sections.length - 1) focusSection = sections[sIdx + 1]
    } else {
      if (sIdx > 0) focusSection = sections[sIdx - 1]
    }
  }

  function moveCursorH(delta) {
    if (!touchpadEnabled && focusSection !== "device") return
    if (focusSection === "device") {
      let index = devices.findIndex(function(d) { return d.id === selectedDevice })
      let next = Math.max(0, Math.min(devices.length - 1, index + delta))
      if (devices[next]) selectDevice(devices[next].id)
    } else if (focusSection === "scroll") {
      adjustScrollFactor(delta > 0 ? 0.01 : -0.01)
    } else if (focusSection === "pointer") {
      adjustPointerSpeed(delta > 0 ? 0.1 : -0.1)
    } else if (focusSection === "scale") {
      setScrollScale(scrollScale + (delta > 0 ? 0.1 : -0.1))
    }
  }

  function activateCursor() {
    if (!touchpadEnabled && focusSection !== "header") return
    if (focusSection === "acceleration") { openCurveEditor(); return }
    if (focusSection === "header") { toggleTouchpad(); return }
    if (focusSection === "natural") { toggleNaturalScroll(); return }
    if (focusSection === "tap") { toggleTapToClick(); return }
    if (focusSection === "typing") { toggleDisableWhileTyping(); return }
    if (focusSection === "clickfinger") { toggleClickfingerBehavior(); return }
  }

  // ---- Process discipline ----
  //
  // Nothing this widget launches may outlive its usefulness. Every spawn goes
  // through here, so a wedged hyprctl, a stuck omarchy-* tool or a helper
  // blocked on something unforeseen is reaped rather than accumulating one
  // orphan per click.
  function bounded(seconds, argv) {
    return ["timeout", "-k", "2", String(seconds)].concat(argv)
  }

  // ---- Actions: every change is scoped to the selected trackpad. ----
  function toggleTouchpad() {
    if (!deviceName) return
    touchpadEnabled = !touchpadEnabled
    enqueue("enabled", touchpadEnabled)
  }

  function setTouchpadEnabled(on) {
    if (!deviceName || touchpadEnabled === on) return
    touchpadEnabled = on
    enqueue("enabled", on)
  }

  function toggleNaturalScroll() {
    var next = !naturalScroll
    naturalScroll = next
    setHyprOption("natural_scroll", next)
  }

  function toggleTapToClick() {
    var next = !tapToClick
    tapToClick = next
    setHyprOption("tap_to_click", next)
  }

  function toggleDisableWhileTyping() {
    var next = !disableWhileTyping
    disableWhileTyping = next
    setHyprOption("disable_while_typing", next)
  }

  function toggleClickfingerBehavior() {
    var next = !clickfingerBehavior
    clickfingerBehavior = next
    setHyprOption("clickfinger_behavior", next)
  }

  function setHyprOption(option, value) { enqueue(option, value) }

  function togglePointerAcceleration() {
    if (!touchpadEnabled) return
    pointerAcceleration = !pointerAcceleration
    enqueue("accel_profile", pointerAcceleration ? "adaptive" : "flat")
  }

  function openCurveEditor() {
    if (!touchpadEnabled) return
    showPage("feel")
  }

  function applyPointerFeel(value) {
    var previous = Curve.copy(previousFeels)
    previous[selectedDevice] = Curve.copy(pointerFeel)
    previousFeels = previous
    enqueue("pointer_feel", value)
    loadSelection()
  }

  function restorePointerFeel() {
    if (!previousFeels[selectedDevice]) return
    var value = Curve.copy(previousFeels[selectedDevice])
    applyPointerFeel(value)
    curveEditor.draft = Curve.copy(value)
  }

  function toggleDeviceSettings(key) {
    var sameDevice = key === selectedDevice
    selectDevice(key)
    deviceSettingsOpen = sameDevice ? !deviceSettingsOpen : true
  }

  function setScrollScale(value) {
    var next = Math.max(0.1, Math.min(10, Math.round(value * 100) / 100))
    if (Math.abs(next - scrollScale) < 0.000001) return
    // A pending speed edit belongs to the old scale; keep that ordering.
    if (scrollDebounce.running) { scrollDebounce.stop(); commitScrollFactor() }
    enqueue("scroll_scale", next)
    scrollScale = next
  }

  function adjustScrollFactor(delta) {
    var next = Model.clampScrollFactor(scrollFactor + delta)
    scrollFactor = next
    pendingScrollFactor = next
    scrollDebounce.restart()
  }

  function setScrollFactor(value) {
    var clamped = Model.clampScrollFactor(value)
    scrollFactor = clamped
    pendingScrollFactor = clamped
    scrollDebounce.restart()
  }

  function commitScrollFactor() {
    setHyprOption("scroll_factor", Math.round(pendingScrollFactor * scrollScale * 1000000) / 1000000)
  }

  function adjustPointerSpeed(delta) {
    if (pointerFeel.profile === "mac" || pointerFeel.profile === "custom") return
    var next = Model.clampSensitivity(pointerSpeed + delta)
    pointerSpeed = next
    pendingPointerSpeed = next
    pointerDebounce.restart()
  }

  function setPointerSpeed(value) {
    if (pointerFeel.profile === "mac" || pointerFeel.profile === "custom") return
    var clamped = Model.clampSensitivity(value)
    pointerSpeed = clamped
    pendingPointerSpeed = clamped
    pointerDebounce.restart()
  }

  function commitPointerSpeed() {
    enqueue("sensitivity", Model.clampSensitivity(pendingPointerSpeed))
  }

  function refresh() {
    refreshPending = true
    if (!stateProc.running && !writeInFlight && !actionProc.running && pendingActions.length === 0
        && !scrollDebounce.running && !pointerDebounce.running) {
      refreshPending = false
      stateGeneration = editGeneration
      stateProc.running = true
    }
  }

  function receiveState(raw) {
    // A read remains stale even after the newer write has finished.
    if (stateGeneration !== editGeneration || actionProc.running || pendingActions.length
        || scrollDebounce.running || pointerDebounce.running) {
      refreshPending = true
      return
    }
    updateState(raw)
  }

  function finishStateRead(code) {
    if (code !== 0 && !settingsError) {
      readError = "Could not read trackpad settings"
      settingsError = readError
    }
    if (refreshPending) refresh()
  }

  function finishAction(code) {
    writeInFlight = false
    if (code !== 0 || writeError) {
      settingsError = writeError || "Could not save trackpad settings"
      if (optimizationEntry) actionStatus = "Could not apply adjustment."
      optimizationEntry = null
      optimizationWrites = 0
    } else if (optimizationEntry && --optimizationWrites === 0) {
      const entry = optimizationEntry
      optimizationEntry = null
      runPulse("optimize-applied", [JSON.stringify(entry)], "applied")
    }
    writeError = ""
    if (pendingActions.length) runNextAction()
    else refresh()
  }

  // ---- telemetry (Trackpad Pulse) ---------------------------------------
  readonly property string stateDir: (Quickshell.env("XDG_STATE_HOME") || Quickshell.env("HOME") + "/.local/state") + "/trackpad-pulse"
  readonly property string runtimeDir: (Quickshell.env("XDG_RUNTIME_DIR") || "/tmp") + "/trackpad-pulse"
  readonly property string collector: decodeURIComponent(String(Qt.resolvedUrl("collectors/trackpad_pulse.py")).replace(/^file:\/\//, ""))
  property var snap: ({})
  property real stoppedAt: 0
  property var live: ({})
  property var histories: ({})
  property real now: Date.now() / 1000
  property string active: "overview"
  property bool chooseMode: false
  property int range: 3600
  property string actionStatus: ""
  onActionStatusChanged: if (actionStatus !== "") statusExpiry.restart()
  Timer { id: statusExpiry; interval: 9000; onTriggered: root.actionStatus = "" }
  readonly property var pages: [
    { key: "overview", label: "Overview" },
    { key: "controls", label: "Controls" },
    { key: "feel", label: "Pointer feel" },
    { key: "gestures", label: "Gestures" },
    { key: "lab", label: "Touch lab" },
    { key: "report", label: "Report" },
    { key: "about", label: "About" }
  ]
  readonly property int pageIndex: {
    for (let i = 0; i < root.pages.length; i++) if (root.pages[i].key === root.active) return i
    return 0
  }
  readonly property bool stale: !snap.warm || now - Pulse.num(snap.ts) > 20 || Pulse.num(snap.ts) > now + 5
  readonly property bool customCurve: pointerFeel.profile === "mac" || pointerFeel.profile === "custom"
  readonly property bool cursorOnly: !stale && snap.access === "cursor"
  readonly property bool noAccess: !stale && (snap.access === "none" || snap.access === "cursor")
  readonly property var today: snap.today || ({})
  readonly property var todayCounts: today.counts || ({})
  readonly property var week: snap.week || ({})
  readonly property real binWidth: Pulse.num(snap.binMmS) || 5
  readonly property real mmPerUnitMs: Pulse.num(snap.mmPerUnitMs) || 25.4
  readonly property var todayHist: root.cursorOnly ? ((today.cursor || {}).hist || []) : (today.hist || [])
  // The curve editor wants a distribution with some weight in it; a fresh day
  // borrows the week until it has half a minute of movement of its own.
  readonly property var feelHist: Pulse.padHist(snap, root.selectedDevice, Pulse.total(todayHist) >= 30 || !week.hist ? todayHist : week.hist)
  readonly property var chart: histories[String(range)] || ({ points: [], seconds: range, now: now, bucket: 60, count: 0, peak: 0, busiest: 0, touches: 0, distance: 0 })
  readonly property var spans: snap.windows || ({})
  // All time is the `days` table, which is never pruned, plus today. It only ever grows.
  readonly property var allTime: spans.all || ({})
  readonly property int allDays: Pulse.num(allTime.days)
  readonly property var pads: snap.pads || []
  readonly property real presetScale: Pulse.presetScale(snap, root.selectedDevice)
  readonly property var readablePads: pads.filter(function(p) { return p.readable })
  readonly property bool frameFresh: !stale && deviceConnected && touchpadEnabled && Pulse.freshFrame(live, now)
  readonly property var livePads: frameFresh && snap.access === "evdev" ? (live.pads || []) : []
  readonly property var liveFingers: {
    var out = []
    for (let i = 0; i < root.livePads.length; i++) out = out.concat(root.livePads[i].fingers || [])
    return out
  }
  readonly property int fingersNow: liveFingers.length
  readonly property bool palmNow: liveFingers.some(function(f) { return f.palm })
  readonly property real speedNow: {
    var s = 0
    for (let i = 0; i < root.livePads.length; i++) s = Math.max(s, Pulse.num(root.livePads[i].speed))
    if (root.cursorOnly && root.frameFresh && root.live.cursor) s = Pulse.num(root.live.cursor.speed) / 10
    return s
  }
  readonly property real hzNow: {
    var h = 0
    for (let i = 0; i < root.livePads.length; i++) h = Math.max(h, Pulse.num(root.livePads[i].hz))
    for (let j = 0; !h && j < root.pads.length; j++) h = Math.max(h, Pulse.num(root.pads[j].hz))
    return h
  }
  readonly property real padAspect: readablePads.length && readablePads[0].height > 0 ? readablePads[0].width / readablePads[0].height : 1.6
  readonly property real level: Pulse.clamp(speedNow / 200, 0, 1)
  readonly property bool animated: root.setting("animated", true) !== false

  readonly property color ink: Commons.Color.popups.text
  readonly property color ground: Commons.Color.popups.background
  readonly property color accent: Commons.Color.accent
  readonly property color inkDim: Util.alpha(ink, 0.76)
  readonly property color card: Util.alpha(ink, 0.045)
  readonly property color cardEdge: Util.alpha(ink, 0.10)
  readonly property color rule: Util.alpha(ink, 0.14)
  readonly property color heat: Commons.Color.urgent
  readonly property color tint: !deviceConnected || !touchpadEnabled || stale ? Commons.Color.muted
    : palmNow ? Commons.Color.urgent : accent
  readonly property string verdict: Pulse.verdict(snap, frameFresh ? live : null, touchpadEnabled, deviceConnected, now)

  function setSetting(key, value) {
    var next = {}
    for (let k in root.settings) next[k] = root.settings[k]
    next[key] = value
    root.settings = next
    var saved = root.bar && root.bar.shell
      ? root.bar.shell.updateEntryInline(root.moduleName, root.settings) !== false
      : false
    if (!saved) root.actionStatus = "Changed for now, but it could not be saved to shell.json."
    return saved
  }
  function showPage(key) {
    for (let i = 0; i < root.pages.length; i++) {
      if (root.pages[i].key !== key) continue
      if (key === "feel" && active !== key) selectDevice(selectedDevice)
      root.chooseMode = false
      root.active = key
      return true
    }
    root.actionStatus = "No such page: " + key
    return false
  }
  function stepPage(delta) {
    root.showPage(root.pages[Math.max(0, Math.min(root.pages.length - 1, root.pageIndex + delta))].key)
  }
  function status() {
    return JSON.stringify({ opened: root.opened, active: root.active, chooseMode: root.chooseMode, version: root.releaseVersion,
      recorderVersion: root.snap.version || "", recorderPid: root.snap.pid || 0, frameFresh: root.frameFresh,
      todayClicks: Pulse.clicks(root.todayCounts), settingsBusy: root.settingsBusy,
      device: root.selectedDevice, deviceName: root.deviceName, connected: root.deviceConnected, enabled: root.touchpadEnabled,
      scrollFactor: root.scrollFactor, scrollScale: root.scrollScale, pointerSpeed: root.pointerSpeed, profile: root.pointerFeel.profile,
      access: root.snap.access || "offline", stale: root.stale, verdict: root.verdict, animated: root.animated,
      fingers: root.fingersNow, speed: root.speedNow, hz: root.hzNow, today: root.todayCounts, peak: root.today.peak || 0,
      samples: root.chart.count || 0, pads: root.pads.length, panelWidth: panel.contentWidth, panelHeight: panel.contentHeight,
      travel: root.spans, gestures: root.gestures, hint: root.hintActive ? root.hint.summary : "", catalogue: root.catalogue.length,
      contentNeeded: shell.implicitHeight, availableHeight: panel.availableCardHeight, availableWidth: panel.availableCardWidth,
      action: root.actionStatus, error: root.settingsError })
  }
  // The recorder's actions return one JSON line each. Links never go through
  // here: they are constants handed to xdg-open detached, after the panel
  // closes, the way the other Pulse plugins learned to do it.
  function runPulse(action, extra, mode) {
    if (pulseBusy) return
    pulseProc.mode = mode || "status"
    pulseProc.action = action
    if (!mode) root.actionStatus = action === "grant-access" ? "Asking polkit for permission to install the udev rule…"
      : action === "revoke-access" ? "Asking polkit to remove the udev rule…"
      : action === "install-service" ? "Starting the recorder…" : "Working…"
    const deadline = mode === "optimize" ? 60 : mode && mode !== "ensure" ? 30 : 130
    pulseProc.command = root.bounded(deadline, ["python3", root.collector, action].concat(extra || []))
    pulseProc.running = true
  }
  // ---- the standing check ------------------------------------------------
  // The recorder re-runs the optimizer every ten minutes against the settings
  // in use and leaves hint.json. A hint with changes and some confidence that
  // you have not seen yet lights the Optimize button and the Pointer feel tab.
  property var hint: ({})
  readonly property bool hintActive: !!(root.hint && (!root.hint.device || root.hint.device === root.selectedDevice) && root.hint.changes && root.hint.changes.length > 0 && root.hint.confidence !== "low"
    && String(root.setting("hintSeen", "")) !== String(root.hint.signature) && !root.stale && !root.noAccess)
  function hintSeen() {
    if (root.hintActive && root.hint.signature) root.setSetting("hintSeen", String(root.hint.signature))
  }
  // Auto mode: the recorder applied a change on its own. The note stays on the
  // Overview until you press OK or Undo, whatever later passes say.
  property var autoLocal: null
  readonly property bool autoOptimizeOn: root.autoLocal === null ? !!((root.snap.autoOptimize || {}).enabled) : !!root.autoLocal
  function setAutoOptimize(on) {
    if (pulseBusy) return
    root.autoLocal = on
    root.runPulse(on ? "auto-optimize-on" : "auto-optimize-off")
  }
  readonly property var autoNote: root.hint && root.hint.auto ? root.hint.auto : null
  readonly property bool autoActive: !!(root.autoNote && (!root.autoNote.device || root.autoNote.device === root.selectedDevice) && String(root.setting("autoSeen", "")) !== String(root.autoNote.signature) && !root.stale)
  function autoSeen() { root.setSetting("autoSeen", root.autoNote ? String(root.autoNote.signature) : "") }
  function undoLastAuto() {
    if (pulseBusy || !root.autoNote) return
    root.actionStatus = "Putting it back…"
    pulseProc.undoSignature = root.autoNote.signature
    root.runPulse("optimize-undo-last", [JSON.stringify({ device: root.autoNote.device || root.selectedDevice, signature: pulseProc.undoSignature })], "undo")
  }
  FileView {
    id: hintFile; path: root.stateDir + "/hint.json"; watchChanges: true; printErrors: false
    onFileChanged: reload()
    onLoaded: {
      try {
        let next = JSON.parse(text())
        let was = root.hint && root.hint.auto ? root.hint.auto.signature : ""
        root.hint = next
        if (next.auto && next.auto.signature !== was) root.refresh()
      } catch (e) {}
    }
  }

  // ---- gestures ----------------------------------------------------------
  // The catalogue comes from the recorder, so the panel never holds a command
  // line; it sends slot and action ids and the recorder writes the Lua.
  property var catalogue: []
  property var catalogueMeta: ({})
  readonly property var gestureDefaults: root.catalogueMeta.defaults || ({})
  // The recorder keeps the applied map beside the Lua it wrote, so the page
  // knows what is live even when the widget entry could not save it.
  readonly property var gestures: root.catalogueMeta.applied === false ? null
    : root.catalogueMeta.current || root.setting("gestures", null) || null
  readonly property bool gesturesApplied: !!root.gestures
  readonly property var gestureOptions: {
    var out = []
    for (let i = 0; i < root.catalogue.length; i++) {
      let a = root.catalogue[i]
      if (!a.available) continue
      out.push({ value: a.id, label: a.group === "Nothing" ? "Nothing" : a.group + "  ·  " + a.label, description: a.hint })
    }
    return out
  }
  function gestureValue(slot) {
    var g = root.gestures || gestureDraft || root.gestureDefaults
    return g && g[slot] ? String(g[slot]) : "none"
  }
  function actionById(id) {
    for (let i = 0; i < root.catalogue.length; i++) if (root.catalogue[i].id === id) return root.catalogue[i]
    return null
  }
  property bool pageLoadPending: false
  function loadPageData() {
    pageLoadPending = false
    if (!opened || chooseMode || (active !== "report" && active !== "gestures")) return
    const mode = active === "report" ? "report" : "catalogue"
    if (pulseBusy) {
      pageLoadPending = !pulseProc.running || pulseProc.mode !== mode
      return
    }
    root.runPulse(mode === "report" ? "report" : "gestures-catalogue", [], mode)
  }
  property var gestureDraft: null
  function setGesture(slot, id) {
    var base = root.gestures || gestureDraft || root.gestureDefaults, next = {}
    for (let k in base) next[k] = base[k]
    next[slot] = id
    var parts = slot.split("-"), partners = { left: "right", right: "left", up: "down", down: "up" }
    var partner = partners[parts[1]] ? parts[0] + "-" + partners[parts[1]] : null
    var spec = root.actionById(id), was = partner ? root.actionById(next[partner]) : null
    if (partner && spec && spec.pair) next[partner] = id
    else if (partner && was && was.pair && !(spec && spec.pair)) next[partner] = "none"
    if (root.gestures) root.applyGestures(next)
    else gestureDraft = next
  }
  function applyGestures(map) {
    if (pulseBusy) return
    root.actionStatus = "Writing the gesture file and reloading Hyprland…"
    root.runPulse("gestures-apply", [JSON.stringify(map)], "gestures")
  }

  // ---- the report and auto-off --------------------------------------------
  property var reportData: ({})
  property var autoOffLocal: null
  readonly property bool autoOffOn: root.autoOffLocal === null ? !!((root.snap.autoOff || {}).enabled) : !!root.autoOffLocal
  onSnapChanged: {
    if (root.autoOffLocal !== null && !!((root.snap.autoOff || {}).enabled) === !!root.autoOffLocal) root.autoOffLocal = null
    if (root.strayLocal !== null && !!((root.snap.strayGuard || {}).enabled) === !!root.strayLocal) root.strayLocal = null
    if (root.autoLocal !== null && !!((root.snap.autoOptimize || {}).enabled) === !!root.autoLocal) root.autoLocal = null
  }
  function setAutoOff(on) {
    if (pulseBusy) return
    root.autoOffLocal = on
    root.runPulse(on ? "auto-off-on" : "auto-off-off")
  }
  // The stray guard: opt-in, the recorder puts the cursor back after an
  // accidental-looking touch. Same local-echo pattern as auto-off.
  property var strayLocal: null
  readonly property var strayGuard: root.snap.strayGuard || ({})
  readonly property bool strayGuardOn: root.strayLocal === null ? !!root.strayGuard.enabled : !!root.strayLocal
  function setStrayGuard(on) {
    if (pulseBusy) return
    root.strayLocal = on
    root.runPulse(on ? "stray-guard-on" : "stray-guard-off")
  }
  Timer { interval: 60000; repeat: true; running: root.opened && root.active === "report"; onTriggered: root.loadPageData() }

  // ---- the optimizer ----------------------------------------------------
  // A proposal from the recorder: what to change and why, from the shape of
  // the finger-speed distribution and the overshoot / re-stroke rates since
  // the last applied pass. Nothing moves until Apply.
  property var proposal: null
  readonly property var optimizeCurrent: ({
    profile: root.pointerFeel.profile, curve: root.pointerFeel.curve, scrollFactor: root.scrollFactor, scrollScale: root.scrollScale,
    gainMaximum: root.scrollScale, practiceMedianMs: curveEditor.practiceMedianMs, device: root.selectedDevice, presetScale: root.presetScale })
  function tuningKey() {
    return JSON.stringify([selectedDevice, pointerFeel, scrollScale, scrollFactor])
  }
  function requestOptimize() {
    if (pulseBusy || settingsBusy || !deviceName || !deviceConnected || stale || snap.access !== "evdev") {
      root.actionStatus = "Wait for a connected pad and the recorder before tuning."
      return
    }
    pulseProc.requestKey = tuningKey()
    root.proposal = null
    root.chooseMode = false
    root.active = "feel"
    root.actionStatus = "Reading a week of touches…"
    root.runPulse("optimize", [JSON.stringify(root.optimizeCurrent)], "optimize")
  }
  function applyProposal() {
    var p = root.proposal
    if (!p || !p.proposal || !p.changes.length || pulseBusy || settingsBusy) return
    if (p.device !== selectedDevice || !deviceConnected || (p.requestKey && p.requestKey !== tuningKey())) {
      root.proposal = null
      root.actionStatus = "Trackpad settings changed. Run Optimize again."
      return
    }
    var feel = { profile: p.proposal.profile || "custom", curve: Curve.copy(p.proposal.curve) }
    var curveChanged = p.changes.some(function(c) { return c.key !== "scroll" })
    var scrollChanged = p.changes.some(function(c) { return c.key === "scroll" })
    // Reserve the helper until the settings queue confirms these exact writes.
    optimizationEntry = { changes: p.changes, evidence: p.evidence, verdict: p.verdict, practiceMedianMs: curveEditor.practiceMedianMs, device: selectedDevice }
    optimizationWrites = Number(curveChanged) + Number(scrollChanged)
    if (curveChanged) {
      curveEditor.draft = Curve.copy(feel)
      root.applyPointerFeel(feel)
    }
    if (scrollChanged) {
      root.setScrollFactor(p.proposal.scrollFactor)
      scrollDebounce.stop()
      root.commitScrollFactor()
    }
    root.proposal = null
    root.actionStatus = "Saving adjustment…"
  }
  // You disagree with an undo: the recorder marks the change kept and the
  // next pass moves on to the next one.
  function keepAnyway() {
    if (pulseBusy || !proposal || proposal.device !== selectedDevice) return
    root.actionStatus = "Keeping it…"
    root.runPulse("optimize-keep", [JSON.stringify({ device: root.selectedDevice })], "keep")
  }
  function fmtValue(key, v) {
    if (v === null || v === undefined) return "—"
    if (key === "start" || key === "end") return Pulse.speed(Pulse.curveToMm(v, root.mmPerUnitMs)) + " (" + (Pulse.num(v) / 4 * 100).toFixed(2) + "%)"
    if (key === "scroll") return Pulse.num(v).toFixed(2) + "×"
    if (key === "profile") return String(v)
    return Pulse.num(v).toFixed(4) + "×"
  }
  readonly property var links: ({ site: "https://nixfred.com", repo: "https://github.com/nixfred/trackpad.pulse", plugins: "https://omarchy.nixfred.com",
    upstream: "https://github.com/davefano/omarchy-trackpad-plus", origin: "https://github.com/awkent01/omarchy-touchpad-widget" })
  function openLink(name) {
    var url = root.links[name]
    if (!url) return
    root.close()
    Quickshell.execDetached(["xdg-open", url])
  }

  FileView {
    id: snapshotFile; path: root.stateDir + "/snapshot.json"; watchChanges: true; printErrors: false
    onFileChanged: reload()
    onLoaded: {
      try {
        const m = JSON.parse(text())
        if (m && m.warm && Pulse.num(m.ts) > root.stoppedAt && Array.isArray(m.pads)) root.snap = m
      } catch (e) { /* Use the last complete snapshot until it expires. */ }
    }
  }
  FileView {
    id: liveFile; path: root.runtimeDir + "/live.json"; watchChanges: true; printErrors: false
    onFileChanged: reload()
    onLoaded: {
      try {
        const frame = JSON.parse(text())
        if (frame && Array.isArray(frame.pads)) root.live = frame
      } catch (e) { /* A partial write expires with the previous frame. */ }
    }
  }
  // The live file lives on tmpfs and does not exist until the recorder's first
  // write after a boot. A watch armed on a missing file never fires, and the
  // chip sits dead while the counts keep moving. The snapshot, which does
  // arrive, says when the pad was last touched: if that is newer than the last
  // live frame we saw, the watch is re-armed by giving the view its path again.
  readonly property bool liveWatchDead: !root.stale && Pulse.num(root.snap.lastTouch) > Pulse.num(root.live.ts) + 1.0
  Timer {
    interval: 1500; repeat: true; running: root.liveWatchDead
    onTriggered: {
      var p = root.runtimeDir + "/live.json"
      liveFile.path = ""
      liveFile.path = p
      liveFile.reload()
    }
  }
  FileView {
    id: historyFile; path: root.stateDir + "/history.json"; watchChanges: true; printErrors: false
    onFileChanged: reload()
    onLoaded: { try { root.histories = JSON.parse(text()) } catch (e) {} }
  }
  Timer {
    interval: 3000; running: true; repeat: true
    onTriggered: { root.now = Date.now() / 1000; if (root.stale) { snapshotFile.reload(); historyFile.reload() } }
  }
  Timer { id: reoptimize; interval: 200; onTriggered: root.requestOptimize() }
  // `omarchy plugin add` runs no installer, so a fresh machine had no
  // recorder until someone found Start the recorder. Once per load, a snapshot
  // still stale after a few seconds asks the recorder to start itself; it
  // leaves one you stopped alone.
  Timer {
    id: ensureRecorder; interval: 5000
    onTriggered: { if (!root.stale) return; if (root.pulseBusy) { restart(); return } root.runPulse("ensure-service", [], "ensure") }
  }
  Process {
    id: pulseProc
    property string mode: "status"
    property string action: ""
    property string requestKey: ""
    property string undoSignature: ""
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        let result
        try { result = JSON.parse(String(text)) } catch (e) { result = null }
        root.finishPulse(pulseProc.mode, pulseProc.action, result)
      }
    }
    onExited: function(code, status) {
      Qt.callLater(function() {
        if (root.pageLoadPending) root.loadPageData()
      })
    }
  }

  function finishPulse(mode, action, result) {
    const r = result || { error: "The recorder helper did not answer." }
    if (r.error) {
      if (action.indexOf("auto-optimize-") === 0) autoLocal = null
      if (action.indexOf("auto-off-") === 0) autoOffLocal = null
      if (action.indexOf("stray-guard-") === 0) strayLocal = null
      actionStatus = (mode === "applied" ? "Settings saved, but logging failed. " : "") + r.error
    } else if (mode === "optimize") {
      if (r.device === selectedDevice && pulseProc.requestKey === tuningKey() && deviceConnected) {
        proposal = Object.assign({}, r, { requestKey: pulseProc.requestKey })
        actionStatus = ""
      } else actionStatus = "Trackpad settings changed. Run Optimize again."
    } else if (mode === "catalogue") {
      catalogue = r.actions || []
      catalogueMeta = r
    } else if (mode === "report") {
      reportData = r
    } else if (mode !== "ensure") {
      actionStatus = r.message || "Done"
      if (mode === "gestures" && r.gestures) {
        gestureDraft = null
        catalogueMeta = Object.assign({}, catalogueMeta, { current: r.gestures, applied: true })
        root.setSetting("gestures", r.gestures)
      }
      if (action === "uninstall-service") {
        root.stoppedAt = Date.now() / 1000
        root.snap = Object.assign({}, root.snap, { warm: false })
        root.live = {}
      }
      if (mode === "undo") {
        root.setSetting("autoSeen", pulseProc.undoSignature)
        root.refresh()
      }
      if (mode === "applied" || mode === "keep") {
        root.hintSeen()
        if (mode === "keep") { proposal = null; reoptimize.start() }
      }
    }
    if (action !== "uninstall-service" || r.error) snapshotFile.reload()
  }

  IpcHandler {
    target: root.ipcTarget
    function open(): void { root.chooseMode = false; root.open() }
    function close(): void { root.close() }
    function show(): void { root.chooseMode = false; root.open() }
    function hide(): void { root.close() }
    function toggle(): void { root.chooseMode = false; root.toggle() }
    function status(): string { return root.status() }
    function page(name: string): void { if (root.showPage(String(name))) root.open() }
    function chooser(): void { root.chooseMode = true; root.open() }
    function enable(on: bool): void { root.setTouchpadEnabled(on) }
    function optimize(): void { root.requestOptimize(); root.open() }
    function gestures(): void { root.showPage("gestures"); root.open() }
    function report(): void { root.showPage("report"); root.open() }
  }

  // ---- Lifecycle ----
  visible: deviceName !== ""
  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  Component.onCompleted: { refresh(); ensureRecorder.start() }

  onOpenedChanged: {
    if (opened) {
      editingCurve = false
      refresh()
      snapshotFile.reload()
      historyFile.reload()
      focusSection = "device"
      cursorActive = false
      Qt.callLater(root.enterPage)
    }
  }
  // Panel opening and a page change can arrive together from the chooser or IPC.
  // Move focus only after the panel has installed its own default focus target.
  function enterPage() {
    if (!opened) return
    editingCurve = !chooseMode && active === "feel"
    if (editingCurve) curveEditor.begin()
    else keyCatcher.forceActiveFocus()
    loadPageData()
  }
  onActiveChanged: if (opened) Qt.callLater(root.enterPage)
  onChooseModeChanged: if (opened) Qt.callLater(root.enterPage)

  // Poll while open so external changes are reflected.
  Timer {
    interval: 3000
    running: root.opened || root.devices.length === 0
    repeat: true
    onTriggered: root.refresh()
  }

  Timer {
    id: scrollDebounce
    interval: 200
    repeat: false
    onTriggered: root.commitScrollFactor()
  }

  Timer {
    id: pointerDebounce
    interval: 200
    repeat: false
    onTriggered: root.commitPointerSpeed()
  }

  Process {
    id: stateProc
    command: root.bounded(15, ["python3", root.backend, "state"])
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        root.receiveState(String(text))
      }
    }
    onExited: function(code, status) {
      Qt.callLater(function() { root.finishStateRead(code) })
    }
  }

  Process {
    id: actionProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        try {
          let data = JSON.parse(String(text))
          if (data.error || !Array.isArray(data.devices)) root.writeError = data.error || "Invalid settings response"
        } catch (e) { root.writeError = "Could not save trackpad settings" }
      }
    }
    onExited: function(code, status) {
      Qt.callLater(function() { root.finishAction(code) })
    }
  }

  // ---- Bar entry ----
  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    labelVisible: false
    hasVisualContent: true
    fixedWidth: vertical ? -1 : barRow.implicitWidth + 12
    fixedHeight: vertical ? barRow.implicitHeight + 12 : -1
    tooltipText: {
      var lines = ["Trackpad Pulse" + (root.releaseVersion !== "" ? " v" + root.releaseVersion : "") + " · " + root.selectedLabel]
      lines.push(root.verdict)
      if (root.cursorOnly) {
        lines.push("Cursor travel today   ·   " + Pulse.readout(root.snap, root.live, 1))
      } else if (!root.stale && root.snap.access === "evdev") {
        lines.push("Today   ·   " + Pulse.readout(root.snap, root.live, 0) + " touches · " + Pulse.readout(root.snap, root.live, 2) + " taps · " + Pulse.int(Pulse.clicks(root.todayCounts)) + " clicks · " + Pulse.readout(root.snap, root.live, 1))
        lines.push("Peak " + Pulse.readout(root.snap, root.live, 3) + " · active " + Pulse.readout(root.snap, root.live, 6) + " · " + Pulse.readout(root.snap, root.live, 7) + " palms rejected · " + Pulse.int(root.todayCounts.strays) + " stray touches")
        if (root.spans.all) lines.push("Travelled " + Pulse.distance((root.spans.week || {}).distance) + " this week · " + Pulse.distance(root.spans.all.distance) + " all time")
        if (root.allDays > 0) lines.push(Pulse.int(root.allTime.clicks) + " clicks all time · " + Pulse.int(root.allTime.touches) + " touches over " + root.allDays + (root.allDays === 1 ? " day" : " days"))
      }
      if (root.hintActive) lines.push("Optimize has a new proposal: " + root.hint.summary)
      if (root.autoActive) lines.push("Auto optimize applied: " + root.autoNote.summary)
      lines.push("Left-click for the dashboard · Right-click for power and shortcuts")
      return lines.join("\n")
    }
    onPressed: function(b) {
      if (b === Qt.RightButton) { root.chooseMode = true; root.open() }
      else { root.chooseMode = false; root.toggle() }
    }
    // The chip alone. It already says everything the bar needs: whether the
    // pad is on, whether a finger is down and where, and how fast it moves.
    Row {
      id: barRow
      anchors.centerIn: parent
      TrackpadChip {
        anchors.verticalCenter: parent.verticalCenter
        compact: true
        width: 34; height: 24
        fingers: root.liveFingers
        tint: root.tint
        surface: Commons.Color.background
        mutedTint: Commons.Color.muted
        glint: root.ink
        padEnabled: root.touchpadEnabled && root.deviceConnected
        animate: !root.stale && root.animated
        level: root.level
        aspect: root.padAspect
      }
    }
  }

  // ---- Shared components ----
  component Label: Text {
    color: root.inkDim
    font.pixelSize: 12
    textFormat: Text.PlainText
  }
  component Heading: Text {
    color: root.ink
    font.pixelSize: 15
    font.weight: Font.DemiBold
    textFormat: Text.PlainText
  }
  component Action: Rectangle {
    id: act
    property string text: ""
    property bool selected: false
    property color accent: root.accent
    signal clicked()
    Accessible.name: text
    Accessible.role: Accessible.Button
    Accessible.onPressAction: if (enabled) clicked()
    implicitWidth: caption.implicitWidth + 24
    implicitHeight: 34
    radius: 7
    opacity: act.enabled ? 1 : 0.52
    color: area.pressed ? Qt.alpha(accent, 0.28) : act.selected ? Qt.alpha(accent, area.containsMouse ? 0.24 : 0.15)
      : Qt.alpha(root.ink, area.containsMouse ? 0.11 : 0.045)
    border.color: act.selected ? Qt.alpha(accent, 0.65) : area.containsMouse ? Qt.alpha(root.ink, 0.36) : root.rule
    Behavior on color { ColorAnimation { duration: 100 } }
    Label {
      id: caption
      anchors.centerIn: parent
      width: Math.min(implicitWidth, act.width - 8)
      horizontalAlignment: Text.AlignHCenter; elide: Text.ElideRight
      text: act.text; color: root.ink
      font.weight: act.selected ? Font.DemiBold : Font.Medium
    }
    MouseArea {
      id: area
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onClicked: if (act.enabled) act.clicked()
    }
  }
  component Stat: Rectangle {
    id: stat
    property string label: ""
    property string value: ""
    property string hint: ""
    property color valueColor: root.ink
    radius: 9
    color: root.card
    Column {
      anchors.fill: parent
      anchors.margins: 12
      spacing: 5
      Label { text: stat.label; font.pixelSize: 12; font.weight: Font.Medium }
      Heading { text: stat.value; font.pixelSize: 20; color: stat.valueColor; width: parent.width; elide: Text.ElideRight }
      Label { text: stat.hint; font.pixelSize: 11; width: parent.width; elide: Text.ElideRight }
    }
  }
  component Card: Rectangle {
    radius: 12
    color: root.card
    border.color: root.cardEdge
  }
  component SettingRow: CursorSurface {
    id: settingRow
    required property string sectionName
    foreground: root.ink
    fill: Qt.alpha(root.accent, 0.09)
    radius: 7
    hasCursor: root.cursorActive && root.focusSection === sectionName
    z: hasCursor ? 1 : 0
    Rectangle {
      anchors.left: parent.left; anchors.right: parent.right; anchors.top: parent.top
      height: 1; color: Qt.alpha(settingRow.foreground, 0.12); visible: !settingRow.hasCursor
    }
    Rectangle {
      anchors.left: parent.left; anchors.right: parent.right; anchors.bottom: parent.bottom
      height: 1; color: Qt.alpha(settingRow.foreground, 0.12); visible: !settingRow.hasCursor
    }
    HoverHandler {
      onHoveredChanged: if (hovered) {
        root.cursorActive = true
        root.focusSection = settingRow.sectionName
      }
    }
  }
  component ToggleRow: SettingRow {
    id: toggleRow
    required property string label
    required property string description
    required property bool checked
    signal toggled()
    hasCursor: root.cursorActive && root.focusSection === sectionName
    foreground: root.ink
    fill: root.hoverFill
    implicitHeight: Math.max(Style.space(58), rowContent.implicitHeight + Style.space(24))
    opacity: root.touchpadEnabled ? 1.0 : 0.55
    MouseArea {
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onContainsMouseChanged: if (containsMouse) { root.cursorActive = true; root.focusSection = toggleRow.sectionName }
      onClicked: if (toggleRow.enabled) toggleRow.toggled()
    }
    Item {
      id: rowContent
      anchors.left: parent.left; anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(10); anchors.rightMargin: Style.space(10)
      implicitHeight: Math.max(rowLabels.implicitHeight, rowSwitch.implicitHeight)
      Column {
        id: rowLabels
        anchors.left: parent.left; anchors.right: rowSwitch.left; anchors.rightMargin: Style.space(12); anchors.verticalCenter: parent.verticalCenter
        spacing: Style.space(1)
        Text { text: toggleRow.label; color: toggleRow.foreground; font.pixelSize: 13; font.weight: Font.Medium; elide: Text.ElideRight; width: parent.width }
        Text { visible: toggleRow.description !== ""; text: toggleRow.description; color: root.inkDim; font.pixelSize: 12; elide: Text.ElideRight; width: parent.width; wrapMode: Text.WordWrap }
      }
      ToggleSwitch {
        id: rowSwitch
        anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
        checked: toggleRow.checked
        foreground: checked ? root.accent : toggleRow.foreground
        onToggled: if (toggleRow.enabled) toggleRow.toggled()
      }
    }
  }
  // A slider row with − / + ends, shared by scroll speed and pointer speed.
  component SliderRow: SettingRow {
    id: sliderRow
    required property string label
    required property string valueText
    required property real minimum
    required property real maximum
    required property real step
    required property real value
    property bool dimmed: false
    signal moved(real v)
    signal released(real v)
    signal nudged(real delta)
    readonly property alias dragging: slider.dragging
    readonly property alias liveValue: slider.liveValue
    implicitHeight: content.implicitHeight + Style.space(26)
    Column {
      id: content
      anchors.left: parent.left; anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(10); anchors.rightMargin: Style.space(10)
      spacing: Style.space(6)
      opacity: sliderRow.dimmed ? 0.55 : 1
      Item {
        width: parent.width
        implicitHeight: sliderLabel.implicitHeight
        Text { id: sliderLabel; anchors.left: parent.left; text: sliderRow.label; color: sliderRow.foreground; font.pixelSize: 13; font.weight: Font.Medium }
        Text { anchors.right: parent.right; text: sliderRow.valueText; color: root.inkDim; font.pixelSize: 12 }
      }
      Item {
        width: parent.width
        implicitHeight: Style.space(32)
        CursorSurface {
          id: minusSurface
          anchors.left: parent.left; anchors.verticalCenter: parent.verticalCenter
          width: Style.space(32); height: Style.space(32)
          hasCursor: false; foreground: sliderRow.foreground; fill: root.hoverFill
          Text { anchors.centerIn: parent; text: "−"; color: sliderRow.foreground; font.pixelSize: Style.font.heading; opacity: sliderRow.value <= sliderRow.minimum ? 0.3 : 1 }
          MouseArea { anchors.fill: parent; hoverEnabled: true; cursorShape: Qt.PointingHandCursor; onClicked: sliderRow.nudged(-sliderRow.step); onContainsMouseChanged: if (containsMouse) { root.cursorActive = true; root.focusSection = sliderRow.sectionName } }
        }
        CursorSurface {
          anchors.left: minusSurface.right; anchors.right: plusSurface.left; anchors.leftMargin: Style.space(4); anchors.rightMargin: Style.space(4); anchors.verticalCenter: parent.verticalCenter
          height: slider.implicitHeight + Style.spacing.controlGap
          hasCursor: false; foreground: sliderRow.foreground; outline: true
          PanelSlider {
            id: slider
            bar: root.bar
            anchors.fill: parent; anchors.leftMargin: Style.space(6); anchors.rightMargin: Style.space(6)
            minimum: sliderRow.minimum; maximum: sliderRow.maximum; step: sliderRow.step
            value: sliderRow.value
            onMoved: function(v) { sliderRow.moved(v) }
            onReleased: function(v) { sliderRow.released(v) }
          }
          HoverHandler { onHoveredChanged: if (hovered) { root.cursorActive = true; root.focusSection = sliderRow.sectionName } }
        }
        CursorSurface {
          id: plusSurface
          anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
          width: Style.space(32); height: Style.space(32)
          hasCursor: false; foreground: sliderRow.foreground; fill: root.hoverFill
          Text { anchors.centerIn: parent; text: "+"; color: sliderRow.foreground; font.pixelSize: Style.font.heading; opacity: sliderRow.value >= sliderRow.maximum ? 0.3 : 1 }
          MouseArea { anchors.fill: parent; hoverEnabled: true; cursorShape: Qt.PointingHandCursor; onClicked: sliderRow.nudged(sliderRow.step); onContainsMouseChanged: if (containsMouse) { root.cursorActive = true; root.focusSection = sliderRow.sectionName } }
        }
      }
    }
  }

  // ---- Popup panel ----
  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    // Both dimensions are the content's real size; KeyboardPanel fits them to
    // the screen itself. Nothing here scrolls: the pages are laid out wide so
    // every control and every number is on screen at once.
    contentWidth: panel.fittedContentWidth(root.chooseMode ? 540 : 1200)
    contentHeight: panel.fittedContentHeight(shell.implicitHeight)

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      blocked: root.editingCurve && root.active === "feel" && !root.chooseMode
      onMoveRequested: function(dx, dy) {
        if (root.chooseMode) return
        if (root.active !== "controls") { if (dx !== 0) root.stepPage(dx); return }
        if (!root.cursorActive) { root.cursorActive = true; return }
        if (dy !== 0) root.moveCursor(dy)
        else if (dx !== 0) root.moveCursorH(dx)
      }
      onActivateRequested: if (root.cursorActive && root.active === "controls") root.activateCursor()
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }

      // The popup card can be translucent under some themes; the dashboard
      // paints its own ground, as the other Pulse panels do, so a terminal
      // behind it never shows through a graph.
      Rectangle { anchors.fill: parent; anchors.margins: -10; radius: 14; color: Commons.Color.popups.background; z: -1 }

      Column {
        id: shell
        width: parent.width
        spacing: 12

        // The same navigation and recorder status stay put on every page.
        Item {
          width: parent.width
          height: 52
          Row {
            id: brand
            height: parent.height
            spacing: 10
            TrackpadChip {
              anchors.verticalCenter: parent.verticalCenter
              compact: true; width: 40; height: 29
              fingers: root.liveFingers; tint: root.tint; surface: root.ground; glint: root.ink
              padEnabled: root.touchpadEnabled && root.deviceConnected
              animate: root.opened && root.animated && !root.stale
              level: root.level; aspect: root.padAspect
            }
            Column {
              anchors.verticalCenter: parent.verticalCenter
              spacing: 1
              Heading { text: "Trackpad Pulse"; font.pixelSize: 18; font.weight: Font.DemiBold }
              Label { text: root.selectedLabel || "No device"; width: 148; elide: Text.ElideRight; font.pixelSize: 11 }
            }
          }
          Row {
            id: tabs
            visible: !root.chooseMode
            anchors.left: brand.right; anchors.leftMargin: 16
            height: parent.height
            spacing: 2
            Repeater {
              model: root.pages
              Item {
                id: tab
                required property var modelData
                readonly property bool current: root.active === modelData.key
                width: tabTitle.implicitWidth + (shell.width < 1100 ? 16 : 30)
                height: tabs.height
                Accessible.role: Accessible.PageTab
                Accessible.name: modelData.label
                Accessible.selected: current
                Accessible.onPressAction: root.showPage(tab.modelData.key)
                Label {
                  id: tabTitle
                  anchors.centerIn: parent
                  text: tab.modelData.label
                  font.pixelSize: 13; font.weight: Font.DemiBold
                  color: tab.current || tabMouse.containsMouse ? root.ink : root.inkDim
                }
                Rectangle {
                  anchors.left: tabTitle.right; anchors.leftMargin: 3; y: 14
                  width: 6; height: 6; radius: 3; color: root.accent
                  visible: tab.modelData.key === "feel" && root.hintActive
                }
                Rectangle {
                  anchors.bottom: parent.bottom
                  width: parent.width; height: 3; radius: 1
                  color: tab.current ? root.accent : tabMouse.containsMouse ? root.rule : "transparent"
                  Behavior on color { ColorAnimation { duration: 120 } }
                }
                MouseArea {
                  id: tabMouse
                  anchors.fill: parent; hoverEnabled: true; cursorShape: Qt.PointingHandCursor
                  onClicked: root.showPage(tab.modelData.key)
                }
              }
            }
          }
          Row {
            anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
            spacing: 8
            Rectangle {
              anchors.verticalCenter: parent.verticalCenter
              width: 8; height: 8; radius: 4
              color: root.stale || root.noAccess ? root.heat : root.tint
            }
            Label {
              width: Math.min(implicitWidth, Math.max(60, shell.width - brand.width - (root.chooseMode ? 0 : tabs.width) - 48))
              text: root.verdict.charAt(0) + root.verdict.slice(1).toLowerCase()
              font.pixelSize: 12; font.weight: Font.Medium; color: root.ink
              elide: Text.ElideRight
            }
          }
          Rectangle { anchors.bottom: parent.bottom; width: parent.width; height: 1; color: root.rule; z: -1 }
        }

        Label {
          width: parent.width
          visible: root.settingsError !== "" && !root.chooseMode
          text: root.settingsError; color: root.ink
          wrapMode: Text.Wrap; maximumLineCount: 2; elide: Text.ElideRight
        }

        // ================= OVERVIEW =================
        Column {
          width: parent.width
          spacing: 12
          visible: !root.chooseMode && root.active === "overview"
          height: visible ? implicitHeight : 0

          // Something is in the way of telemetry: say what, and offer the fix.
          Rectangle {
            width: parent.width
            visible: root.stale || root.noAccess
            height: visible ? 64 : 0
            radius: 12
            color: Util.alpha(Commons.Color.accent, 0.09)
            border.color: Util.alpha(Commons.Color.accent, 0.38)
            Row {
              anchors.fill: parent; anchors.margins: 12; spacing: 14
              Column {
                width: parent.width - 260; anchors.verticalCenter: parent.verticalCenter; spacing: 3
                Heading {
                  font.pixelSize: 12
                  text: root.stale ? "Recorder offline" : root.cursorOnly ? "Only cursor movement is available" : "Touchpad access needed"
                }
                Label {
                  width: parent.width; wrapMode: Text.WordWrap; font.pixelSize: 10
                  text: root.stale ? "Start recording to see live touches and history. Your trackpad controls still work."
                    : "Grant this session access to touchpad events. Keyboard access stays unchanged."
                }
              }
              Action {
                anchors.verticalCenter: parent.verticalCenter
                accent: Commons.Color.accent; selected: true
                text: root.stale ? "Start the recorder" : "Grant touchpad access"
                enabled: !root.pulseBusy
                onClicked: root.runPulse(root.stale ? "install-service" : "grant-access")
              }
            }
          }

          // Auto mode applied a change on its own: say what and why, offer Undo.
          Rectangle {
            width: parent.width
            visible: root.autoActive && !root.noAccess
            height: visible ? 64 : 0
            radius: 12
            color: Util.alpha(root.tint, 0.10)
            border.color: Qt.alpha(root.tint, 0.55)
            Row {
              anchors.fill: parent; anchors.margins: 12; spacing: 14
              Column {
                width: parent.width - 230; anchors.verticalCenter: parent.verticalCenter; spacing: 3
                Heading { width: parent.width; elide: Text.ElideRight; font.pixelSize: 13; text: "Automatic adjustment   ·   " + String(root.autoNote ? root.autoNote.summary : "") }
                Label { width: parent.width; elide: Text.ElideRight; font.pixelSize: 10; text: (root.autoNote ? String(root.autoNote.reason || "") : "") + "  ·  " + Pulse.ago(root.autoNote ? root.autoNote.ts : 0, root.now) }
              }
              Action { anchors.verticalCenter: parent.verticalCenter; text: "Undo"; accent: root.tint; selected: true; enabled: !root.pulseBusy; onClicked: root.undoLastAuto() }
              Action { anchors.verticalCenter: parent.verticalCenter; text: "OK"; onClicked: root.autoSeen() }
            }
          }

          // The standing check found a better curve than the one in use.
          Rectangle {
            width: parent.width
            visible: root.hintActive && !root.autoActive
            height: visible ? 64 : 0
            radius: 12
            color: Util.alpha(root.tint, 0.10)
            border.color: Qt.alpha(root.tint, 0.35)
            Row {
              anchors.fill: parent; anchors.margins: 12; spacing: 14
              Column {
                width: parent.width - 230; anchors.verticalCenter: parent.verticalCenter; spacing: 3
                Heading { font.pixelSize: 13; text: "Suggested adjustment   ·   " + String(root.hint.confidence || "") + " confidence" }
                Label { width: parent.width; elide: Text.ElideRight; font.pixelSize: 10; text: String(root.hint.summary || "") + "  ·  checked " + Pulse.ago(root.hint.ts, root.now) }
              }
              Action { anchors.verticalCenter: parent.verticalCenter; text: "Review"; accent: root.tint; selected: true; onClicked: root.requestOptimize() }
              Action { anchors.verticalCenter: parent.verticalCenter; text: "Later"; onClicked: root.hintSeen() }
            }
          }

          // Keep live input, the day's totals and its contact map together.
          Item {
            id: liveBand
            width: parent.width; height: 202
            readonly property bool measuring: !root.stale && (root.cursorOnly || root.snap.access === "evdev")
            readonly property bool padData: measuring && !root.cursorOnly
            readonly property real median: Pulse.percentile(root.todayHist, root.binWidth, 0.5)
            readonly property string medianLabel: root.cursorOnly ? Pulse.pxSpeed(median * 10) : Pulse.speed(median)

            TrackpadChip {
              id: liveDiagram
              anchors.left: parent.left; anchors.verticalCenter: parent.verticalCenter
              width: Math.round(parent.width * 0.25); height: parent.height
              fingers: root.liveFingers; tint: root.tint; surface: root.ground
              mutedTint: Commons.Color.muted; glint: root.ink; palmTint: root.heat
              padEnabled: root.touchpadEnabled && root.deviceConnected
              animate: root.opened && visible && liveBand.padData && root.animated
              level: root.level; aspect: root.padAspect
            }
            Column {
              id: liveReadout
              anchors.left: liveDiagram.right; anchors.leftMargin: 18
              anchors.verticalCenter: parent.verticalCenter
              width: Math.round(parent.width * 0.16)
              spacing: 7
              Label { text: root.cursorOnly ? "Cursor speed" : "Live touch"; font.pixelSize: 13 }
              Heading {
                width: parent.width; elide: Text.ElideRight
                font.pixelSize: 26
                text: !liveBand.measuring ? "—" : root.cursorOnly ? Pulse.pxSpeed(root.speedNow * 10) : Pulse.speed(root.speedNow)
              }
              Label {
                width: parent.width; elide: Text.ElideRight
                text: !liveBand.padData ? Pulse.accessLabel(root.stale ? null : root.snap)
                  : root.fingersNow + (root.fingersNow === 1 ? " finger" : " fingers") + (root.hzNow ? "   ·   " + Pulse.hz(root.hzNow) : "")
              }
              Label {
                width: parent.width; elide: Text.ElideRight
                text: root.readablePads.length ? root.readablePads[0].width + " × " + root.readablePads[0].height + " mm" : root.deviceName
              }
              Item { width: 1; height: 1 }
              Action {
                text: "Tune pointer"
                selected: true
                onClicked: root.showPage("feel")
              }
            }
            Rectangle {
              id: split
              x: Math.round(parent.width * 0.45); y: 12
              width: 1; height: parent.height - 24; color: root.rule
            }
            Column {
              id: daily
              anchors.left: split.right; anchors.leftMargin: 24
              anchors.right: mapColumn.left; anchors.rightMargin: 14
              anchors.verticalCenter: parent.verticalCenter
              spacing: 12
              Heading { text: "Today"; font.pixelSize: 17 }
              Grid {
                id: dayGrid
                width: parent.width
                columns: 3; columnSpacing: 8; rowSpacing: 15
                Repeater {
                  model: [
                    { label: "Touches", value: liveBand.padData ? Pulse.int(root.todayCounts.touches) : "—" },
                    { label: "Taps", value: liveBand.padData ? Pulse.readout(root.snap, null, 2) : "—" },
                    { label: "Clicks", value: liveBand.padData ? Pulse.int(Pulse.clicks(root.todayCounts)) : "—" },
                    { label: "Distance", value: liveBand.measuring ? Pulse.readout(root.snap, null, 1) : "—" },
                    { label: "Active time", value: liveBand.measuring ? Pulse.readout(root.snap, null, 6) : "—" },
                    { label: "Peak speed", value: liveBand.measuring ? Pulse.readout(root.snap, null, 3) : "—" }
                  ]
                  Column {
                    id: dayMetric
                    required property var modelData
                    width: (dayGrid.width - 16) / 3; spacing: 3
                    Label { text: dayMetric.modelData.label }
                    Heading {
                      width: parent.width; text: dayMetric.modelData.value
                      font.pixelSize: 20; minimumPixelSize: 12; fontSizeMode: Text.HorizontalFit
                      elide: Text.ElideRight
                    }
                  }
                }
              }
              Label {
                width: parent.width; font.pixelSize: 11; elide: Text.ElideRight
                text: !liveBand.measuring ? "Waiting for touch data" : root.cursorOnly ? "Cursor travel is measured in pixels."
                  : Pulse.int(root.todayCounts.taps2) + " two-finger taps   ·   " + Pulse.int(root.todayCounts.rightClicks) + " right clicks   ·   " + Pulse.distance(root.todayCounts.scroll) + " scrolled"
              }
            }
            Column {
              id: mapColumn
              anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
              width: liveBand.padData ? Math.round(parent.width * 0.175) : 0
              visible: liveBand.padData; spacing: 6
              HeatMap {
                width: parent.width; height: 138
                heat: root.today.heat || []; cols: Pulse.num(root.snap.heatW) || 32; rows: Pulse.num(root.snap.heatH) || 20
                aspect: root.padAspect; tint: root.accent; hot: root.heat; ink: root.ink; surface: root.ground
                emptyText: "No touches yet"
              }
              Label { width: parent.width; horizontalAlignment: Text.AlignHCenter; font.pixelSize: 11; text: "Contact map today" }
            }
          }

          Row {
            width: parent.width; spacing: 12
            Card {
              width: Math.round((parent.width - 12) * 0.58); height: 228
              Column {
                anchors.fill: parent; anchors.margins: 14; spacing: 7
                Row {
                  width: parent.width; spacing: 4
                  Heading { text: "Touch history"; width: parent.width - 210; anchors.verticalCenter: parent.verticalCenter }
                  Repeater {
                    model: [{ t: "1 hour", s: 3600 }, { t: "24 hours", s: 86400 }, { t: "7 days", s: 604800 }]
                    Action {
                      required property var modelData
                      text: modelData.t; selected: root.range === modelData.s
                      implicitWidth: 66; implicitHeight: 28; onClicked: root.range = modelData.s
                    }
                  }
                }
                Item {
                  width: parent.width; height: 138
                  TouchHistoryGraph {
                    anchors.fill: parent; visible: root.chart.count > 0
                    historyData: root.chart; tint: root.accent; heat: root.heat; ink: root.ink; surface: root.ground
                  }
                  Label {
                    anchors.centerIn: parent; visible: !root.chart.count
                    text: root.stale ? "Start the recorder to see history." : root.noAccess ? "Touch history needs pad access." : "Your first minute of activity will appear here."
                  }
                }
                Row {
                  spacing: 8
                  Rectangle { width: 8; height: 10; radius: 1; anchors.verticalCenter: parent.verticalCenter; color: root.accent }
                  Label { text: "Touches"; font.pixelSize: 11 }
                  Rectangle { width: 13; height: 2; anchors.verticalCenter: parent.verticalCenter; color: root.heat }
                  Label { text: "Peak mm/s"; font.pixelSize: 11 }
                  Label {
                    width: Math.max(60, parent.parent.width - 170); horizontalAlignment: Text.AlignRight; elide: Text.ElideRight; font.pixelSize: 11
                    text: root.chart.count ? Pulse.int(root.chart.touches) + " touches   ·   " + Pulse.distance(root.chart.distance) + "   ·   " + Pulse.int(root.chart.count) + " min recorded" : ""
                  }
                }
              }
            }
            Card {
              width: Math.floor((parent.width - 12) * 0.42); height: 228
              Column {
                anchors.fill: parent; anchors.margins: 14; spacing: 7
                Item {
                  width: parent.width; height: 28
                  Heading { anchors.verticalCenter: parent.verticalCenter; text: root.cursorOnly ? "Cursor speed" : "Finger speed" }
                  Label { anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter; text: "Today" }
                }
                Item {
                  width: parent.width; height: 138
                  SpeedHistogram {
                    anchors.fill: parent; visible: liveBand.measuring && Pulse.total(root.todayHist) > 0
                    hist: root.todayHist; binWidth: root.binWidth; mmPerUnitMs: root.mmPerUnitMs; cursorUnits: root.cursorOnly
                    curveStart: !root.cursorOnly && root.customCurve ? root.pointerFeel.curve.start : -1
                    curveEnd: !root.cursorOnly && root.customCurve ? root.pointerFeel.curve.end : -1
                    tint: root.accent; heat: root.heat; ink: root.ink; surface: root.ground
                  }
                  Label {
                    anchors.centerIn: parent; visible: !liveBand.measuring || Pulse.total(root.todayHist) <= 0
                    text: liveBand.measuring ? "Move the pointer to see your speed distribution." : "No speed data available."
                  }
                }
                Label {
                  width: parent.width; font.pixelSize: 11; elide: Text.ElideRight
                  visible: liveBand.measuring && Pulse.total(root.todayHist) > 0
                  text: "Median " + liveBand.medianLabel + "   ·   90% under " + (root.cursorOnly ? Pulse.pxSpeed(Pulse.percentile(root.todayHist, root.binWidth * 10, 0.9)) : Pulse.speed(Pulse.percentile(root.todayHist, root.binWidth, 0.9)))
                    + (liveBand.padData && root.customCurve ? "   ·   Shaded acceleration range" : "")
                }
              }
            }
          }

          Row {
            width: parent.width; spacing: 32
            Column {
              width: Math.round((parent.width - 12) * 0.58) - 10
              spacing: 2
              Item {
                width: parent.width; height: 31
                Heading { text: root.cursorOnly ? "Trackpad activity" : "Activity"; anchors.verticalCenter: parent.verticalCenter }
                Label {
                  anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
                  text: root.allDays ? Pulse.int(root.allTime.clicks) + " lifetime clicks   ·   " + Pulse.int(Pulse.num(root.allTime.clicks) / root.allDays) + " per day" + (root.spans.firstDay ? " since " + root.spans.firstDay : "") : ""
                }
              }
              Repeater {
                model: [
                  { l: "Period", k: "" }, { l: "Last minute", k: "minute" }, { l: "Last hour", k: "hour" },
                  { l: "Today", k: "today" }, { l: "Last 7 days", k: "week" }, { l: "Last 30 days", k: "month" },
                  { l: "Last 365 days", k: "year" }, { l: "All time", k: "all" }
                ]
                Rectangle {
                  id: totalRow
                  required property var modelData
                  readonly property var span: root.spans[modelData.k]
                  readonly property bool highlight: modelData.k === "today"
                  width: parent.width; height: 23; radius: 4
                  color: highlight ? Qt.alpha(root.accent, 0.10) : "transparent"
                  Row {
                    anchors.fill: parent; anchors.leftMargin: 8; anchors.rightMargin: 8
                    Repeater {
                      model: !totalRow.modelData.k ? ["Period", "Distance", "Touches", "Taps", "Clicks", "Active"]
                        : !totalRow.span || root.stale ? [totalRow.modelData.l, "—", "—", "—", "—", "—"]
                        : [totalRow.modelData.l, Pulse.distance(totalRow.span.distance), Pulse.int(totalRow.span.touches),
                           Pulse.int(totalRow.span.taps), Pulse.int(totalRow.span.clicks), Pulse.duration(totalRow.span.active)]
                      Label {
                        required property int index
                        required property string modelData
                        width: parent.width * (index === 0 || index === 5 ? 0.20 : 0.15)
                        height: parent.height; horizontalAlignment: index === 0 ? Text.AlignLeft : Text.AlignRight
                        verticalAlignment: Text.AlignVCenter
                        font.pixelSize: 12; minimumPixelSize: 10; fontSizeMode: Text.HorizontalFit
                        font.weight: totalRow.highlight ? Font.DemiBold : Font.Normal
                        color: totalRow.modelData.k ? root.ink : root.inkDim
                        text: modelData; elide: Text.ElideRight
                      }
                    }
                  }
                }
              }
            }
            Column {
              id: activityBreakdown
              width: Math.floor((parent.width - 12) * 0.42) - 10
              spacing: 2
              readonly property var kinds: [
                { l: "Pointer moves", k: "moves" }, { l: "Two-finger scrolls", k: "scrolls" },
                { l: "Pinches", k: "pinches" }, { l: "Three-finger swipes", k: "swipes3" },
                { l: "Four-finger swipes", k: "swipes4" }, { l: "Palms rejected", k: "palms" },
                { l: "Stray touches", k: "strays" }
              ]
              readonly property real peak: Math.max(1, ...kinds.map(function(item) { return Pulse.num(root.todayCounts[item.k]) }))
              Item {
                width: parent.width; height: 31
                Heading { text: "Gestures today"; anchors.verticalCenter: parent.verticalCenter }
                Label {
                  anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter; font.pixelSize: 11
                  text: liveBand.padData ? Pulse.duration(root.todayCounts.moving) + " moving" + (root.today.peakAt ? "   ·   Peak at " + Pulse.clock(root.today.peakAt) : "") : ""
                }
              }
              Repeater {
                model: activityBreakdown.kinds
                Item {
                  id: gestureCount
                  required property var modelData
                  readonly property real count: Pulse.num(root.todayCounts[modelData.k])
                  width: parent.width; height: 26
                  Label { text: gestureCount.modelData.l; anchors.verticalCenter: parent.verticalCenter; color: root.ink }
                  Rectangle {
                    anchors.verticalCenter: parent.verticalCenter; x: 154
                    width: Math.max(1, parent.width - 227); height: 5; radius: 2.5; color: root.rule
                    Rectangle {
                      width: liveBand.padData && gestureCount.count ? Math.max(3, parent.width * gestureCount.count / activityBreakdown.peak) : 0
                      height: parent.height; radius: 2.5; color: root.accent
                    }
                  }
                  Label { anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter; color: root.ink; font.weight: Font.DemiBold; text: liveBand.padData ? Pulse.int(gestureCount.count) : "—" }
                }
              }
            }
          }
        }

        // ================= CONTROLS =================
        Column {
          width: parent.width
          spacing: 12
          visible: !root.chooseMode && root.active === "controls"
          height: visible ? implicitHeight : 0

          Row {
            width: parent.width
            spacing: Style.space(8)
            Repeater {
              model: root.devices
              Action {
                id: deviceButton
                required property var modelData
                width: Math.min(260, (shell.width - Style.space(8) * (root.devices.length - 1)) / Math.max(1, root.devices.length))
                height: 38
                selected: root.selectedDevice === modelData.id
                text: modelData.label + (modelData.connected ? "" : "  ·  away")
                border.width: root.cursorActive && root.focusSection === "device" && selected ? 2 : 1
                onClicked: { root.selectDevice(modelData.id); root.focusSection = "device" }
              }
            }
            Label { anchors.verticalCenter: parent.verticalCenter; visible: root.devices.length > 1 && root.devices.length < 4 && shell.width >= 1120; text: "Each trackpad saves its own settings." }
          }

          Row {
            width: parent.width
            spacing: 24
            // Left: the pad, the speeds and the scale.
            Column {
              id: settingsLeft
              width: (parent.width - 24) / 2
              spacing: -1
              SettingRow {
                sectionName: "header"
                width: parent.width
                implicitHeight: heroContent.implicitHeight + Style.space(24)
                Item {
                  id: heroContent
                  anchors.left: parent.left; anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
                  anchors.leftMargin: Style.space(10); anchors.rightMargin: Style.space(10)
                  implicitHeight: Math.max(heroIcon.implicitHeight, heroLabels.implicitHeight, powerSwitch.implicitHeight)
                  Text { id: heroIcon; anchors.left: parent.left; anchors.verticalCenter: parent.verticalCenter; text: root.icon; color: root.ink; font.family: root.bar ? root.bar.fontFamily : Style.font.family; font.pixelSize: Style.font.display; opacity: root.touchpadEnabled ? 1 : 0.5 }
                  ToggleSwitch {
                    id: powerSwitch
                    visible: root.deviceName !== ""
                    checked: root.touchpadEnabled
                    hasCursor: false
                    foreground: checked ? root.accent : root.ink
                    anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
                    onHovered: function(on) { if (on) { root.cursorActive = true; root.focusSection = "header" } }
                    onToggled: root.toggleTouchpad()
                    PanelToolTip { visible: powerSwitch.containsMouse; text: root.touchpadEnabled ? "Disable touchpad" : "Enable touchpad"; fontFamily: root.bar ? root.bar.fontFamily : Style.font.family }
                  }
                  Column {
                    id: heroLabels
                    anchors.left: heroIcon.right; anchors.leftMargin: Style.space(14); anchors.right: parent.right; anchors.rightMargin: powerSwitch.visible ? powerSwitch.width + Style.space(12) : 0
                    anchors.verticalCenter: parent.verticalCenter
                    spacing: Style.space(2)
                    Text { text: /touchpad|trackpad/i.test(root.selectedLabel) ? root.selectedLabel : root.selectedLabel + " trackpad"; color: root.ink; font.pixelSize: 15; font.bold: true; elide: Text.ElideRight; width: parent.width; textFormat: Text.PlainText }
                    Text { text: root.heroStatusText; color: root.inkDim; font.pixelSize: 12; font.weight: Font.Normal; elide: Text.ElideRight; width: parent.width }
                  }
                }
              }
              SliderRow {
                id: scrollRow
                sectionName: "scroll"
                width: parent.width
                label: "Scroll speed"
                valueText: {
                  var v = scrollRow.dragging ? scrollRow.liveValue : root.scrollFactor
                  return Model.scrollSpeedLabel(v) + "  " + v.toFixed(2) + (root.scrollScale === 1 ? "×" : " × " + root.scrollScale.toFixed(2))
                }
                minimum: 0.01; maximum: 1.0; step: 0.01
                value: root.scrollFactor
                dimmed: !root.touchpadEnabled
                enabled: root.touchpadEnabled
                onMoved: function(v) { root.setScrollFactor(v) }
                onReleased: function(v) { root.setScrollFactor(v); scrollDebounce.stop(); root.commitScrollFactor() }
                onNudged: function(d) { root.adjustScrollFactor(d) }
              }
              SliderRow {
                id: pointerRow
                sectionName: "pointer"
                width: parent.width
                visible: root.pointerFeel.profile !== "mac" && root.pointerFeel.profile !== "custom"
                height: visible ? implicitHeight : 0
                label: "Pointer speed"
                valueText: {
                  var v = pointerRow.dragging ? pointerRow.liveValue : root.pointerSpeed
                  return Model.pointerSpeedLabel(v) + "  " + v.toFixed(1)
                }
                minimum: -1.0; maximum: 1.0; step: 0.1
                value: root.pointerSpeed
                dimmed: !root.touchpadEnabled
                enabled: root.touchpadEnabled
                onMoved: function(v) { root.setPointerSpeed(v) }
                onReleased: function(v) { root.setPointerSpeed(v); pointerDebounce.stop(); root.commitPointerSpeed() }
                onNudged: function(d) { root.adjustPointerSpeed(d) }
              }
              SettingRow {
                sectionName: "scale"
                width: parent.width
                implicitHeight: scaleContent.implicitHeight + Style.space(24)
                Item {
                  id: scaleContent
                  anchors.left: parent.left; anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
                  anchors.leftMargin: Style.space(10); anchors.rightMargin: Style.space(10)
                  implicitHeight: Math.max(scaleLabels.implicitHeight, scaleSpinner.implicitHeight)
                  Column {
                    id: scaleLabels
                    anchors.left: parent.left; anchors.right: scaleSpinner.left; anchors.rightMargin: Style.space(12); anchors.verticalCenter: parent.verticalCenter
                    spacing: Style.space(1)
                    Text { text: "Device scale"; color: root.ink; font.pixelSize: 13; font.weight: Font.Medium }
                    Text { text: "Sets the maximum scroll speed and curve gain."; color: root.inkDim; font.pixelSize: 12; width: parent.width; elide: Text.ElideRight }
                  }
                  SpinBox {
                    id: scaleSpinner
                    objectName: "scrollScaleSpinner"
                    anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
                    width: Style.space(110)
                    from: 10; to: 1000; stepSize: 10
                    value: Math.round(root.scrollScale * 100)
                    editable: true; live: false; wheelEnabled: false
                    font.family: root.bar ? root.bar.fontFamily : Style.font.family
                    font.pixelSize: Style.font.body
                    textFromValue: function(value, locale) { return (value / 100).toLocaleString(locale, 'f', 2) }
                    valueFromText: function(text, locale) { return Math.round(Number.fromLocaleString(locale, text) * 100) }
                    validator: DoubleValidator { bottom: 0.1; top: 10; decimals: 2; notation: DoubleValidator.StandardNotation; locale: scaleSpinner.locale.name }
                    onValueModified: root.setScrollScale(value / 100)
                    Accessible.name: "Device scale for " + root.selectedLabel
                    implicitHeight: Style.space(34)
                    leftPadding: Style.space(8); rightPadding: Style.space(24)
                    function handleLargeStep(event) {
                      if (!(event.modifiers & Qt.ShiftModifier) || (event.key !== Qt.Key_Up && event.key !== Qt.Key_Down)) return
                      var current = scaleInput.acceptableInput ? valueFromText(scaleInput.text, locale) : value
                      root.setScrollScale(Math.max(from, Math.min(to, current + (event.key === Qt.Key_Up ? 1 : -1) * stepSize * 10)) / 100)
                      event.accepted = true
                    }
                    Keys.onPressed: function(event) { handleLargeStep(event) }
                    contentItem: TextInput {
                      id: scaleInput
                      objectName: "scrollScaleInput"
                      text: scaleSpinner.textFromValue(scaleSpinner.value, scaleSpinner.locale)
                      font: scaleSpinner.font
                      color: root.ink
                      selectionColor: Commons.Color.accent
                      selectedTextColor: Commons.Color.background
                      verticalAlignment: TextInput.AlignVCenter
                      selectByMouse: true; clip: true
                      validator: scaleSpinner.validator
                      inputMethodHints: Qt.ImhFormattedNumbersOnly
                      Keys.onPressed: function(event) { scaleSpinner.handleLargeStep(event) }
                    }
                    background: Rectangle {
                      color: Qt.alpha(root.ink, 0.04)
                      border.width: 1
                      border.color: scaleSpinner.activeFocus ? Commons.Color.accent : Qt.alpha(root.ink, 0.2)
                    }
                    up.indicator: Text { x: scaleSpinner.width - width; y: 0; width: Style.space(22); height: scaleSpinner.height / 2; text: "▴"; color: root.ink; horizontalAlignment: Text.AlignHCenter; verticalAlignment: Text.AlignVCenter; opacity: scaleSpinner.up.pressed ? 1 : 0.65 }
                    down.indicator: Text { x: scaleSpinner.width - width; y: scaleSpinner.height / 2; width: Style.space(22); height: scaleSpinner.height / 2; text: "▾"; color: root.ink; horizontalAlignment: Text.AlignHCenter; verticalAlignment: Text.AlignVCenter; opacity: scaleSpinner.down.pressed ? 1 : 0.65 }
                  }
                }
              }
            }
            // Right: the toggles and the way into the curve editor.
            Column {
              width: (parent.width - 24) / 2
              spacing: -1
              SettingRow {
                sectionName: "acceleration"
                width: parent.width
                height: Style.space(58)
                foreground: root.ink
                fill: root.hoverFill
                opacity: root.touchpadEnabled ? 1 : 0.4
                enabled: root.touchpadEnabled
                Column {
                  anchors.left: parent.left; anchors.leftMargin: Style.space(10); anchors.verticalCenter: parent.verticalCenter
                  spacing: Style.space(3)
                  Text { text: "Pointer feel  ›"; color: root.ink; font.pixelSize: 13; font.weight: Font.Medium }
                  Text { text: ({ adaptive: "System", flat: "Flat", mac: "Mac-inspired", custom: "Custom" })[root.pointerFeel.profile] + " · Presets and acceleration curve"; color: root.inkDim; font.pixelSize: 12 }
                }
                MouseArea {
                  anchors.fill: parent; hoverEnabled: true; cursorShape: Qt.PointingHandCursor
                  onContainsMouseChanged: if (containsMouse) { root.cursorActive = true; root.focusSection = "acceleration" }
                  onClicked: root.openCurveEditor()
                }
              }
              ToggleRow { width: parent.width; label: "Natural scrolling"; description: "Scroll content in the direction of finger movement"; checked: root.naturalScroll; sectionName: "natural"; enabled: root.touchpadEnabled; onToggled: root.toggleNaturalScroll() }
              ToggleRow { width: parent.width; label: "Tap to click"; description: "Tap the touchpad to click"; checked: root.tapToClick; sectionName: "tap"; enabled: root.touchpadEnabled; onToggled: root.toggleTapToClick() }
              ToggleRow { width: parent.width; label: "Disable while typing"; description: "Ignore touchpad input while typing"; checked: root.disableWhileTyping; sectionName: "typing"; enabled: root.touchpadEnabled; onToggled: root.toggleDisableWhileTyping() }
              ToggleRow { width: parent.width; label: "Two-finger right click"; description: "Press with two fingers to right-click"; checked: root.clickfingerBehavior; sectionName: "clickfinger"; enabled: root.touchpadEnabled; onToggled: root.toggleClickfingerBehavior() }
            }
          }
          Label {
            width: parent.width; wrapMode: Text.WordWrap; font.pixelSize: 10
            text: root.hasSavedSettings ? "Settings save automatically for this trackpad." : "Your first change saves all the settings shown for this trackpad."
          }
        }

        // ================= POINTER FEEL =================
        Row {
          width: parent.width
          spacing: 20
          visible: !root.chooseMode && root.active === "feel"
          height: visible ? implicitHeight : 0
          Column {
            id: editorColumn
            width: Math.round((parent.width - 20) * 0.52)
            spacing: Style.space(10)
            CurveEditor {
              id: curveEditor
              width: parent.width
              foreground: root.ink
              accent: Commons.Color.accent
              fontFamily: root.bar ? root.bar.fontFamily : Style.font.family
              uiScale: Style.space(100) / 100
              saved: root.pointerFeel
              gainMaximum: root.scrollScale
              hardwareScale: root.presetScale
              deviceLabel: /touchpad|trackpad/i.test(root.selectedLabel) ? root.selectedLabel : root.selectedLabel + " Trackpad"
              busy: root.settingsBusy
              settingsError: root.settingsError
              canRestore: !!root.previousFeels[root.selectedDevice]
              speedHistogram: root.cursorOnly ? [] : root.feelHist
              histogramBinUnits: root.binWidth / root.mmPerUnitMs
              histogramColor: root.tint
              onApplyRequested: function(value) { root.applyPointerFeel(value) }
              onRestoreRequested: root.restorePointerFeel()
              onBackRequested: { root.active = "controls"; keyCatcher.forceActiveFocus() }
            }
          }
          Column {
            width: parent.width - editorColumn.width - 20
            spacing: 12
            Card {
              width: parent.width; height: 250
              Column {
                anchors.fill: parent; anchors.margins: 14; spacing: 8
                Row {
                  width: parent.width
                  Heading { text: "Finger speed"; font.pixelSize: 15; width: parent.width - 90 }
                  Label { text: root.feelHist === root.todayHist ? "today" : "this week"; font.pixelSize: 11; width: 90; horizontalAlignment: Text.AlignRight }
                }
                Label {
                  visible: root.cursorOnly || Pulse.total(root.feelHist) <= 0
                  width: parent.width; height: 160; horizontalAlignment: Text.AlignHCenter; verticalAlignment: Text.AlignVCenter
                  text: root.cursorOnly ? "Grant trackpad access in Touch lab to measure finger speed." : "No finger movement recorded yet."
                }
                SpeedHistogram {
                  visible: !root.cursorOnly && Pulse.total(root.feelHist) > 0
                  width: parent.width; height: 160
                  hist: root.cursorOnly ? [] : root.feelHist; binWidth: root.binWidth; mmPerUnitMs: root.mmPerUnitMs
                  curveStart: curveEditor.custom ? curveEditor.draft.curve.start : -1
                  curveEnd: curveEditor.custom ? curveEditor.draft.curve.end : -1
                  tint: root.tint; heat: root.heat; ink: root.ink; surface: Commons.Color.popups.background
                }
                Label { width: parent.width; font.pixelSize: 11; wrapMode: Text.WordWrap; text: root.cursorOnly || !Pulse.total(root.feelHist) ? "" : "Each bar shows time spent in a 5 mm/s range. The solid line marks the median and the dotted line marks the 90th percentile." + (curveEditor.custom ? " Shading shows the acceleration range." : "") }
              }
            }
            Card {
              width: parent.width; height: optimizeColumn.implicitHeight + 28
              border.color: root.proposal ? Qt.alpha(root.tint, 0.55) : root.cardEdge
              Column {
                id: optimizeColumn
                anchors.left: parent.left; anchors.right: parent.right; anchors.top: parent.top; anchors.margins: 14
                spacing: 8
                Row {
                  width: parent.width
                  Heading { text: "Pointer tuning"; font.pixelSize: 15; width: parent.width - 150 }
                  Label {
                    width: 150; horizontalAlignment: Text.AlignRight; font.pixelSize: 11
                    text: root.proposal ? root.proposal.verdict + " · " + root.proposal.confidence + " confidence" : ""
                    color: root.proposal && root.proposal.confidence === "high" ? root.tint : root.inkDim
                  }
                }
                Label {
                  visible: !root.proposal
                  width: parent.width; wrapMode: Text.WordWrap; font.pixelSize: 11
                  text: "Review a suggested adjustment based on a week of speed, overshoot and scrolling data. The next check measures the result."
                }
                Column {
                  visible: !!root.proposal
                  width: parent.width; spacing: 6
                  Repeater {
                    model: root.proposal ? root.proposal.changes : []
                    Column {
                      id: changeRow
                      required property var modelData
                      width: parent.width; spacing: 1
                      Row {
                        spacing: 8
                        Heading { text: changeRow.modelData.label; font.pixelSize: 12; width: 110 }
                        Label { text: root.fmtValue(changeRow.modelData.key, changeRow.modelData.from) + "  →  "; font.pixelSize: 12 }
                        Heading { text: root.fmtValue(changeRow.modelData.key, changeRow.modelData.to); font.pixelSize: 12; color: root.tint }
                      }
                      Label { text: changeRow.modelData.reason; width: parent.width; wrapMode: Text.WordWrap; font.pixelSize: 11 }
                    }
                  }
                  Label {
                    visible: !!root.proposal && root.proposal.verdict === "watching"
                    width: parent.width; wrapMode: Text.WordWrap; font.pixelSize: 11; color: root.ink
                    text: root.proposal && root.proposal.previous ? "Still judging " + String(root.proposal.previous.summary || "the last pass") + ", applied " + Pulse.ago(root.proposal.previous.ts, root.now) + ": " + String(root.proposal.previous.reason || "") + " Nothing else changes until it is kept or undone." : ""
                  }
                  Label {
                    visible: !!root.proposal && root.proposal.changes.length === 0 && root.proposal.verdict !== "watching"
                    width: parent.width; wrapMode: Text.WordWrap; font.pixelSize: 11; color: root.ink
                    text: "Nothing to change: the shape already fits and neither overshoots nor re-strokes are running high."
                  }
                  Label {
                    visible: !!root.proposal && (root.proposal.queued || []).length > 0
                    width: parent.width; wrapMode: Text.WordWrap; font.pixelSize: 11
                    text: "Seen, waiting its turn: " + (root.proposal ? (root.proposal.queued || []).map(function(q) { return q.label + " " + root.fmtValue(q.key, q.from) + " → " + root.fmtValue(q.key, q.to) }).join("  ·  ") : "")
                  }
                  Repeater {
                    model: root.proposal ? root.proposal.notes : []
                    Label { required property string modelData; text: "· " + modelData; width: optimizeColumn.width; wrapMode: Text.WordWrap; font.pixelSize: 11; color: root.ink }
                  }
                  Label {
                    width: parent.width; wrapMode: Text.WordWrap; font.pixelSize: 11
                    text: {
                      var p = root.proposal
                      if (!p) return ""
                      var e = p.evidence || {}
                      return p.message + "  Overshoot corrections " + Math.round(Pulse.num(e.correctionRate) * 100) + "% of long moves (" + Math.round(Pulse.num(e.fastCorrectionRate) * 100) + "% after fast ones)  ·  re-strokes " + Math.round(Pulse.num(e.restrokeRate) * 100) + "%  ·  scroll reversals " + Math.round(Pulse.num(e.scrollReversalRate) * 100) + "% of " + Pulse.int(e.scrolls) + " scrolls."
                    }
                  }
                  Label {
                    visible: !!(root.proposal && root.proposal.previous) && root.proposal.verdict !== "watching"
                    width: parent.width; wrapMode: Text.WordWrap; font.pixelSize: 11; color: root.ink
                    text: {
                      var q = root.proposal ? root.proposal.previous : null
                      if (!q) return ""
                      var when = Qt.formatDateTime(new Date(Pulse.num(q.ts) * 1000), "ddd d MMM h:mm AP")
                      var s = "Last pass, " + when + ", " + (q.undo ? "undid " : "") + String(q.summary || "") + ": " + (q.judgement === "undo" ? "undo proposed. " : String(q.judgement || "") + ". ") + String(q.reason || "")
                      if (q.practiceBefore && q.practiceAfter) s += " Target practice " + (Pulse.num(q.practiceBefore) / 1000).toFixed(2) + " s → " + (Pulse.num(q.practiceAfter) / 1000).toFixed(2) + " s."
                      return s
                    }
                  }
                }
                Row {
                  spacing: 8
                  Action { visible: !root.proposal; text: pulseProc.running && pulseProc.mode === "optimize" ? "Reading…" : root.hintActive ? "Optimize for my hand  ·  new proposal" : "Optimize for my hand"; accent: root.tint; selected: true; enabled: !root.pulseBusy && !root.settingsBusy && root.deviceConnected && root.snap.access === "evdev" && !root.stale; onClicked: root.requestOptimize() }
                  Action { visible: !!root.proposal && root.proposal.changes.length > 0; text: root.proposal && root.proposal.verdict === "undo" ? "Undo it" : "Apply this"; accent: root.tint; selected: true; enabled: !root.settingsBusy && !root.pulseBusy; onClicked: root.applyProposal() }
                  Action { visible: !!root.proposal && root.proposal.verdict === "undo"; text: "Keep it anyway"; enabled: !root.pulseBusy; onClicked: root.keepAnyway() }
                  Action { visible: !!root.proposal; text: root.proposal && root.proposal.changes.length > 0 ? "Dismiss" : "Close"; onClicked: { root.proposal = null; root.hintSeen() } }
                  Label { visible: root.cursorOnly || root.stale; anchors.verticalCenter: parent.verticalCenter; font.pixelSize: 11; text: root.stale ? "needs the recorder" : "needs pad access, not cursor-only" }
                }
                Row {
                  spacing: 8
                  Label { text: "Auto"; anchors.verticalCenter: parent.verticalCenter; color: root.ink }
                  Action { text: "On"; implicitWidth: 52; implicitHeight: 26; selected: root.autoOptimizeOn; accent: root.tint; enabled: !root.pulseBusy && !root.stale; onClicked: root.setAutoOptimize(true) }
                  Action { text: "Off"; implicitWidth: 52; implicitHeight: 26; selected: !root.autoOptimizeOn; accent: root.tint; enabled: !root.pulseBusy && !root.stale; onClicked: root.setAutoOptimize(false) }
                  Label { anchors.verticalCenter: parent.verticalCenter; width: optimizeColumn.width - 200; wrapMode: Text.WordWrap; font.pixelSize: 11; text: root.autoOptimizeOn ? "Checks every 10 minutes. Automatic adjustments appear in Overview with Undo. You approve the first fit." : "Review each suggestion before applying it." }
                }
              }
            }
            Card {
              width: parent.width; height: readingColumn.implicitHeight + 28
              Column {
                id: readingColumn
                anchors.left: parent.left; anchors.right: parent.right; anchors.top: parent.top; anchors.margins: 14
                spacing: 8
                Heading { text: "How the curve fits"; font.pixelSize: 15 }
                Label {
                  width: parent.width; wrapMode: Text.WordWrap; font.pixelSize: 11; color: root.ink
                  text: {
                    if (root.stale) return "Start the recorder in Touch lab to compare your finger speed with this curve."
                    if (root.noAccess) return "Grant trackpad access in Touch lab to compare your finger speed with this curve."
                    var h = root.feelHist
                    if (Pulse.total(h) < 5) return "Move a finger for at least five seconds to compare your speed with the curve."
                    var med = Pulse.percentile(h, root.binWidth, 0.5), p90 = Pulse.percentile(h, root.binWidth, 0.9)
                    var lines = ["Median speed is " + Pulse.speed(med) + ". You spend 90% of the time below " + Pulse.speed(p90) + "."]
                    if (curveEditor.custom) {
                      let s = Pulse.curveToMm(curveEditor.draft.curve.start, root.mmPerUnitMs), e = Pulse.curveToMm(curveEditor.draft.curve.end, root.mmPerUnitMs)
                      let below = Pulse.shareBelow(h, root.binWidth, s), inside = Pulse.shareBelow(h, root.binWidth, e) - below
                      lines.push("Precision up to " + Pulse.speed(s) + " covers " + Math.round(below * 100) + "% of your movement. " + Math.round(inside * 100) + "% falls in transition and " + Math.round((1 - below - inside) * 100) + "% reaches full gain above " + Pulse.speed(e) + ".")
                      if (below > 0.85) lines.push("Lower Start if you want acceleration to begin sooner.")
                      if (below + inside < 0.3) lines.push("Raise End to spread the transition across more of your movement.")
                    } else {
                      lines.push("Choose Custom or Mac-inspired to compare the acceleration range with your speed.")
                    }
                    var beyond = 1 - Pulse.shareBelow(h, root.binWidth, Pulse.curveToMm(4, root.mmPerUnitMs))
                    if (beyond > 0.15) lines.push(Math.round(beyond * 100) + "% of your movement is faster than the graph's right edge; libinput holds the fast-swipe gain out there.")
                    return lines.join("  ")
                  }
                }
              }
            }
          }
        }

        // ================= GESTURES =================
        Column {
          width: parent.width
          spacing: 12
          visible: !root.chooseMode && root.active === "gestures"
          height: visible ? implicitHeight : 0
          Rectangle {
            width: parent.width; height: 68; radius: 12
            color: Util.alpha(root.gesturesApplied ? root.tint : Commons.Color.accent, 0.09)
            border.color: Util.alpha(root.gesturesApplied ? root.tint : Commons.Color.accent, 0.38)
            Row {
              anchors.fill: parent; anchors.margins: 12; spacing: 14
              Column {
                width: parent.width - 380; anchors.verticalCenter: parent.verticalCenter; spacing: 4
                Heading { text: root.gesturesApplied ? "Active in Hyprland" : root.gestureDraft ? "Preview changes" : "Suggested gestures" }
                Label { width: parent.width; elide: Text.ElideRight; font.pixelSize: 11
                  text: root.gesturesApplied ? "Changes apply immediately. Paired actions use both directions."
                    : "Choose an action for each gesture. Apply the full set when you’re ready." }
              }
              Action { anchors.verticalCenter: parent.verticalCenter; text: root.gesturesApplied ? "Reset to suggested" : root.gestureDraft ? "Apply changes" : "Apply suggested"; accent: root.accent; selected: !root.gesturesApplied; enabled: !root.pulseBusy && root.catalogue.length > 0; onClicked: root.applyGestures(root.gesturesApplied ? root.gestureDefaults : root.gestureDraft || root.gestureDefaults) }
              Action { visible: !root.gesturesApplied && !!root.gestureDraft; anchors.verticalCenter: parent.verticalCenter; text: "Reset"; enabled: !root.pulseBusy; onClicked: root.gestureDraft = null }
              Action { anchors.verticalCenter: parent.verticalCenter; text: "Clear all"; enabled: !root.pulseBusy && root.catalogue.length > 0; onClicked: { let none = {}; for (let k in root.gestureDefaults) none[k] = "none"; if (root.gesturesApplied) root.applyGestures(none); else root.gestureDraft = none } }
            }
          }
          Row {
            width: parent.width; spacing: 10
            Repeater {
              model: [3, 4]
              Card {
                id: fingerCard
                required property int modelData
                width: (shell.width - 10) / 2; height: gestureColumn.implicitHeight + 28
                Column {
                  id: gestureColumn
                  anchors.left: parent.left; anchors.right: parent.right; anchors.top: parent.top; anchors.margins: 14
                  spacing: 8
                  Row {
                    width: parent.width
                    Heading { text: fingerCard.modelData + " fingers"; font.pixelSize: 15; width: parent.width / 2 }
                    Label { text: "swipe and pinch"; font.pixelSize: 11; width: parent.width / 2; horizontalAlignment: Text.AlignRight }
                  }
                  Repeater {
                    model: [
                      { d: "left", l: "←  Swipe left" }, { d: "right", l: "→  Swipe right" }, { d: "up", l: "↑  Swipe up" }, { d: "down", l: "↓  Swipe down" },
                      { d: "pinchin", l: "⤡  Pinch in" }, { d: "pinchout", l: "⤢  Pinch out" }
                    ]
                    Row {
                      id: gestureRow
                      required property var modelData
                      readonly property string slot: fingerCard.modelData + "-" + modelData.d
                      readonly property var current: root.actionById(root.gestureValue(slot))
                      width: gestureColumn.width; spacing: 10
                      Label { text: gestureRow.modelData.l; width: 128; color: root.ink; font.pixelSize: 12; anchors.verticalCenter: parent.verticalCenter }
                      SearchableDropdown {
                        width: gestureColumn.width - 138
                        enabled: !root.pulseBusy && root.catalogue.length > 0
                        showLabel: false
                        options: root.gestureOptions
                        value: root.gestureValue(gestureRow.slot)
                        placeholderText: "Search actions…"
                        emptyText: "No action matches"
                        onChanged: function(v) { if (v !== root.gestureValue(gestureRow.slot)) root.setGesture(gestureRow.slot, v) }
                      }
                    }
                  }
                  Label { width: parent.width; wrapMode: Text.WordWrap; font.pixelSize: 11
                    text: fingerCard.modelData === 3 ? "Sliding, moving and resizing follow your fingers in both directions." : "The suggested swipes change themes and backgrounds or open the menu." }
                }
              }
            }
          }
          Label { visible: root.catalogue.length === 0; text: pulseProc.running ? "Loading the action catalogue…" : "The action catalogue did not load. " + root.actionStatus; font.pixelSize: 11; color: root.ink }
          Label {
            width: parent.width; wrapMode: Text.WordWrap; font.pixelSize: 11
            text: "Hyprland reloads the gesture file after each save. Check input.lua for duplicate bindings if a gesture fires twice."
          }
        }

        // ================= REPORT =================
        Column {
          width: parent.width
          spacing: 12
          visible: !root.chooseMode && root.active === "report"
          height: visible ? implicitHeight : 0
          readonly property var rp: root.reportData || ({})
          readonly property var wk: rp.week || ({})
          readonly property var lw: rp.lastWeek || ({})
          function delta(a, b) { a = Pulse.num(a); b = Pulse.num(b); if (b <= 0) return "No prior week"; var d = (a - b) / b * 100; return (d >= 0 ? "+" : "") + d.toFixed(0) + "% vs last week" }
          id: reportPage
          Row {
            width: parent.width; spacing: 10
            Stat { width: (parent.width - 30) / 4; height: 96; label: "Distance this week"; value: Pulse.distance(reportPage.wk.distance); hint: reportPage.delta(reportPage.wk.distance, reportPage.lw.distance) + " · " + (reportPage.wk.days || 0) + " days recorded" }
            Stat { width: (parent.width - 30) / 4; height: 96; label: "Touches"; value: Pulse.int(reportPage.wk.touches); hint: reportPage.delta(reportPage.wk.touches, reportPage.lw.touches) + " · " + Pulse.int(reportPage.wk.taps) + " taps" }
            Stat { width: (parent.width - 30) / 4; height: 96; label: "Clicks"; value: Pulse.int(reportPage.wk.clicks); hint: reportPage.delta(reportPage.wk.clicks, reportPage.lw.clicks) + " · " + Pulse.int(reportPage.wk.gestures) + " gestures" }
            Stat { width: (parent.width - 30) / 4; height: 96; label: "Active time"; value: Pulse.duration(reportPage.wk.active); hint: "Peak " + Pulse.speed(reportPage.wk.peak) + (reportPage.rp.busiestDay ? "   ·   Busiest " + reportPage.rp.busiestDay.slice(5) : "") }
          }
          Row {
            width: parent.width; spacing: 10
            Card {
              width: parent.width * 0.6 - 5; height: 200
              Column {
                anchors.fill: parent; anchors.margins: 14; spacing: 6
                Row {
                  width: parent.width
                  Heading { text: "Last 7 days"; font.pixelSize: 15; width: parent.width / 2 }
                  Label { text: "distance per day · touches below"; font.pixelSize: 11; width: parent.width / 2; horizontalAlignment: Text.AlignRight }
                }
                Item {
                  id: weekBars
                  width: parent.width; height: 140
                  readonly property var days: reportPage.rp.days || []
                  readonly property real peak: { let m = 1; for (let i = 0; i < weekBars.days.length; i++) m = Math.max(m, Pulse.num(weekBars.days[i].distance)); return m }
                  Row {
                    anchors.fill: parent; spacing: 8
                    Repeater {
                      model: weekBars.days
                      Item {
                        id: dayBar
                        required property var modelData
                        width: (weekBars.width - 8 * Math.max(0, weekBars.days.length - 1)) / Math.max(1, weekBars.days.length); height: weekBars.height
                        Label { anchors.top: parent.top; anchors.horizontalCenter: parent.horizontalCenter; font.pixelSize: 11; text: Pulse.distance(dayBar.modelData.distance) }
                        Rectangle {
                          anchors.bottom: parent.bottom; anchors.bottomMargin: 26; anchors.horizontalCenter: parent.horizontalCenter
                          width: parent.width * 0.7; radius: 3
                          height: Math.max(2, (weekBars.height - 44) * Pulse.num(dayBar.modelData.distance) / weekBars.peak)
                          color: dayBar.modelData.day === (root.today.day || "") ? root.tint : Util.alpha(root.tint, 0.45)
                        }
                        Label { anchors.bottom: parent.bottom; anchors.bottomMargin: 13; anchors.horizontalCenter: parent.horizontalCenter; font.pixelSize: 11; text: Pulse.int(dayBar.modelData.touches) }
                        Label { anchors.bottom: parent.bottom; anchors.horizontalCenter: parent.horizontalCenter; font.pixelSize: 11; color: root.ink; text: String(dayBar.modelData.day || "").slice(5) }
                      }
                    }
                  }
                  Label { visible: weekBars.days.length === 0; anchors.centerIn: parent; text: "No days recorded yet." }
                }
              }
            }
            Card {
              width: parent.width * 0.4 - 5; height: 200
              Column {
                anchors.fill: parent; anchors.margins: 14; spacing: 6
                Heading { text: "Hand estimate"; font.pixelSize: 15 }
                Heading {
                  readonly property var hand: root.snap.hand || reportPage.rp.hand || ({})
                  text: hand.hand === "right" ? "Right hand" : hand.hand === "left" ? "Left hand" : "Not sure yet"; font.pixelSize: 26; color: root.tint
                }
                Label { readonly property var hand: root.snap.hand || reportPage.rp.hand || ({}); text: hand.confidence ? "confidence " + Pulse.pct(hand.confidence) : ""; font.pixelSize: 11 }
                Label { readonly property var hand: root.snap.hand || reportPage.rp.hand || ({}); width: parent.width; wrapMode: Text.WordWrap; font.pixelSize: 11; text: String(hand.reason || "") }
                Label { width: parent.width; wrapMode: Text.WordWrap; font.pixelSize: 11; text: "This estimate uses today’s contact map and palm positions." }
              }
            }
          }
          Row {
            width: parent.width; spacing: 10
            Card {
              width: parent.width * 0.5 - 5; height: 186
              Column {
                anchors.fill: parent; anchors.margins: 14; spacing: 7
                Row {
                  width: parent.width
                  Heading { text: "Mouse and trackpad"; font.pixelSize: 15; width: parent.width / 2 }
                  Label { text: "this week, by active time"; font.pixelSize: 11; width: parent.width / 2; horizontalAlignment: Text.AlignRight }
                }
                Item {
                  width: parent.width; height: 14
                  readonly property real pad: Pulse.num(reportPage.wk.active)
                  readonly property real mouse: Pulse.num(reportPage.wk.mouse)
                  readonly property real share: pad + mouse > 0 ? pad / (pad + mouse) : 0.5
                  Rectangle { anchors.fill: parent; radius: 7; color: Util.alpha(root.ink, 0.13) }
                  Rectangle { width: parent.width * parent.share; height: parent.height; radius: 7; color: root.tint }
                }
                Label {
                  readonly property real pad: Pulse.num(reportPage.wk.active)
                  readonly property real mouse: Pulse.num(reportPage.wk.mouse)
                  width: parent.width; font.pixelSize: 11; color: root.ink
                  text: pad + mouse > 0 ? "Trackpad " + Pulse.pct(pad / (pad + mouse)) + " · mouse " + Pulse.pct(mouse / (pad + mouse)) + "  ·  " + Pulse.duration(pad) + " on the pad, " + Pulse.duration(mouse) + " on a mouse" : "Nothing measured yet."
                }
                Row {
                  spacing: 8
                  Label { text: "Auto-off"; anchors.verticalCenter: parent.verticalCenter; color: root.ink }
                  Action { text: "On"; implicitWidth: 52; implicitHeight: 26; selected: root.autoOffOn; accent: root.tint; enabled: !root.pulseBusy; onClicked: root.setAutoOff(true) }
                  Action { text: "Off"; implicitWidth: 52; implicitHeight: 26; selected: !root.autoOffOn; accent: root.tint; enabled: !root.pulseBusy; onClicked: root.setAutoOff(false) }
                  Label { anchors.verticalCenter: parent.verticalCenter; font.pixelSize: 11; text: (root.snap.autoOff || {}).offNow ? "pad is off right now · a tap or a real move brings it back" : "switched off " + Pulse.int((root.snap.autoOff || {}).today) + "× today" }
                }
                Label { width: parent.width; wrapMode: Text.WordWrap; font.pixelSize: 11; text: "Auto-off pauses the trackpad after 15 seconds of mouse movement. Tap or move a finger 10 mm to wake it." }
              }
            }
            Card {
              width: parent.width * 0.5 - 5; height: 186
              Column {
                anchors.fill: parent; anchors.margins: 14; spacing: 5
                Row {
                  width: parent.width
                  Heading { text: "Activity by app"; font.pixelSize: 15; width: parent.width / 2 }
                  Label { text: "touches by focused window, this week"; font.pixelSize: 11; width: parent.width / 2; horizontalAlignment: Text.AlignRight }
                }
                Repeater {
                  model: (reportPage.rp.apps || []).slice(0, 6)
                  Row {
                    id: appRow
                    required property var modelData
                    readonly property real peak: Pulse.num(((reportPage.rp.apps || [])[0] || {}).touches) || 1
                    width: parent.width; spacing: 8; height: 18
                    Label { text: appRow.modelData.app || "—"; width: 150; elide: Text.ElideRight; color: root.ink; font.pixelSize: 11; anchors.verticalCenter: parent.verticalCenter }
                    Item {
                      width: parent.width - 150 - 8 - 150 - 8; height: parent.height
                      Rectangle { anchors.verticalCenter: parent.verticalCenter; width: parent.width; height: 6; radius: 3; color: Util.alpha(root.ink, 0.13)
                        Rectangle { width: parent.width * Pulse.clamp(Pulse.num(appRow.modelData.touches) / appRow.peak, 0, 1); height: parent.height; radius: 3; color: root.tint } }
                    }
                    Label { text: Pulse.int(appRow.modelData.touches) + " · " + Pulse.distance(appRow.modelData.distance); width: 150; horizontalAlignment: Text.AlignRight; font.pixelSize: 11; anchors.verticalCenter: parent.verticalCenter }
                  }
                }
                Label { visible: (reportPage.rp.apps || []).length === 0; text: "Use the trackpad to see activity by focused app."; font.pixelSize: 11; width: parent.width; wrapMode: Text.WordWrap }
              }
            }
          }
          Card {
            width: parent.width; height: optColumn2.implicitHeight + 28
            Column {
              id: optColumn2
              anchors.left: parent.left; anchors.right: parent.right; anchors.top: parent.top; anchors.margins: 14
              spacing: 5
              Row {
                width: parent.width
                Heading { text: "Tuning history"; font.pixelSize: 15; width: parent.width / 2 }
                Label { text: Pulse.int(reportPage.wk.palms) + " palms rejected this week" + ((reportPage.rp.palms || {}).x !== null && (reportPage.rp.palms || {}).x !== undefined ? ", landing " + ((reportPage.rp.palms || {}).x >= 0.5 ? "right" : "left") + " of centre" : "") + "  ·  " + Pulse.int((reportPage.rp.strays || {}).week) + " stray touches, " + Pulse.int((reportPage.rp.strays || {}).reverts) + " put back"; font.pixelSize: 11; width: parent.width / 2; horizontalAlignment: Text.AlignRight; elide: Text.ElideLeft }
              }
              Repeater {
                model: reportPage.rp.optimize || []
                Label {
                  required property var modelData
                  width: optColumn2.width; font.pixelSize: 11; color: root.ink
                  elide: Text.ElideRight
                  text: Qt.formatDateTime(new Date(Pulse.num(modelData.ts) * 1000), "ddd d MMM h:mm AP") + "  ·  " + (modelData.auto ? "auto " : modelData.byUser ? "you " : "") + (modelData.undo ? "undid " : "changed ") + ((modelData.changes || []).join(", ") || "nothing") + "  ·  " + (modelData.judgement === "watching" ? "being judged" : modelData.judgement === "undo" ? "undo proposed" : String(modelData.judgement || "")) + (modelData.reason ? "  ·  " + String(modelData.reason) : "")
                }
              }
              Label { visible: (reportPage.rp.optimize || []).length === 0; width: parent.width; font.pixelSize: 11; text: "No adjustments yet. Open Pointer feel to review a suggestion." }
            }
          }
          Label { width: parent.width; font.pixelSize: 11; text: reportPage.rp.ts ? "Report built " + Pulse.ago(reportPage.rp.ts, root.now) + " · refreshes every minute while open" : (pulseProc.running ? "Building the report…" : "The report did not load. " + root.actionStatus) }
        }

        // ================= TOUCH LAB =================
        Column {
          width: parent.width
          spacing: 12
          visible: !root.chooseMode && root.active === "lab"
          height: visible ? implicitHeight : 0
          Row {
            width: parent.width; spacing: 10
            Card {
              width: parent.width * 0.5 - 5; height: 214
              Column {
                anchors.fill: parent; anchors.margins: 14; spacing: 6
                Row {
                  width: parent.width
                  Heading { text: "Finger positions"; font.pixelSize: 15; width: parent.width / 2 }
                  Label { text: root.fingersNow > 0 ? root.fingersNow + " on the pad" : root.stale ? "recorder offline" : root.cursorOnly ? "no pad access" : "nothing touching"; width: parent.width / 2; horizontalAlignment: Text.AlignRight; color: Commons.Color.accent }
                }
                Row {
                  width: parent.width
                  Label { text: "SLOT"; font.pixelSize: 11; width: parent.width * 0.12 }
                  Label { text: "X mm"; font.pixelSize: 11; width: parent.width * 0.18 }
                  Label { text: "Y mm"; font.pixelSize: 11; width: parent.width * 0.18 }
                  Label { text: "SPEED"; font.pixelSize: 11; width: parent.width * 0.22 }
                  Label { text: "PRESSURE"; font.pixelSize: 11; width: parent.width * 0.16 }
                  Label { text: "TOOL"; font.pixelSize: 11; width: parent.width * 0.14 }
                }
                Repeater {
                  model: 5
                  Row {
                    id: fingerRow
                    required property int index
                    readonly property var f: root.active === "lab" && index < root.liveFingers.length ? root.liveFingers[index] : null
                    readonly property var pad: root.readablePads.length ? root.readablePads[0] : null
                    width: parent.width; height: 24
                    opacity: f ? 1 : 0.3
                    Label { text: fingerRow.f ? String(fingerRow.f.slot) : String(fingerRow.index); width: parent.width * 0.12; color: root.ink; anchors.verticalCenter: parent.verticalCenter }
                    Label { text: fingerRow.f && fingerRow.pad ? (fingerRow.f.x * fingerRow.pad.width).toFixed(1) : "—"; width: parent.width * 0.18; anchors.verticalCenter: parent.verticalCenter }
                    Label { text: fingerRow.f && fingerRow.pad ? (fingerRow.f.y * fingerRow.pad.height).toFixed(1) : "—"; width: parent.width * 0.18; anchors.verticalCenter: parent.verticalCenter }
                    Item {
                      width: parent.width * 0.22; height: parent.height
                      Rectangle { anchors.verticalCenter: parent.verticalCenter; width: parent.width - 8; height: 5; radius: 3; color: Util.alpha(root.ink, 0.13)
                        Rectangle { width: parent.width * Pulse.clamp((fingerRow.f ? fingerRow.f.speed : 0) / 300, 0, 1); height: parent.height; radius: 3; color: root.tint } }
                    }
                    Label { text: fingerRow.f ? (fingerRow.f.p === null || fingerRow.f.p === undefined ? "n/a" : Pulse.pct(fingerRow.f.p)) : "—"; width: parent.width * 0.16; anchors.verticalCenter: parent.verticalCenter }
                    Label { text: fingerRow.f ? (fingerRow.f.palm ? "palm" : "finger") : "—"; width: parent.width * 0.14; color: fingerRow.f && fingerRow.f.palm ? root.heat : root.inkDim; anchors.verticalCenter: parent.verticalCenter }
                  }
                }
              }
            }
            Card {
              width: parent.width * 0.5 - 5; height: 214
              Column {
                anchors.fill: parent; anchors.margins: 14; spacing: 8
                Heading { text: "Device details"; font.pixelSize: 15 }
                Grid {
                  width: parent.width; columns: 3; columnSpacing: 10; rowSpacing: 8
                  Repeater {
                    model: {
                      var p = root.readablePads.length ? root.readablePads[0] : (root.pads.length ? root.pads[0] : null)
                      if (!p) return [{ l: "DEVICE", v: root.deviceName || "—", h: "as Hyprland names it" }]
                      return [
                        { l: "SIZE", v: p.width ? p.width + " × " + p.height + " mm" : "—", h: p.unitsX ? p.unitsX + " × " + p.unitsY + " units" : "" },
                        { l: "RESOLUTION", v: p.resX ? p.resX + " units/mm" : "—", h: p.resX ? (25.4 * p.resX).toFixed(0) + " dpi" : "" },
                        { l: "FINGERS", v: p.slots ? p.slots + " slots" : "—", h: p.multitouch ? "multitouch" : "single touch" },
                        { l: "REPORT RATE", v: Pulse.hz(p.hz), h: "while touching the pad" },
                        { l: "PRESSURE", v: p.pressure ? "yes" : "no", h: p.major ? "touch size reported" : "no touch size" },
                        { l: "BUS", v: (p.bus || "—") + (p.vendor ? "  " + p.vendor + ":" + p.product : ""), h: p.node || "" }
                      ]
                    }
                    Column {
                      id: padFact
                      required property var modelData
                      width: (shell.width * 0.5 - 5 - 28 - 20) / 3
                      spacing: 2
                      Label { text: padFact.modelData.l; font.pixelSize: 11; font.letterSpacing: 1 }
                      Heading { text: padFact.modelData.v; font.pixelSize: 14; width: parent.width; elide: Text.ElideRight }
                      Label { text: padFact.modelData.h; font.pixelSize: 11; width: parent.width; elide: Text.ElideRight }
                    }
                  }
                }
                Label { width: parent.width; font.pixelSize: 11; elide: Text.ElideRight; text: root.readablePads.length ? (root.readablePads[0].kernelName || root.readablePads[0].name) + "  ·  " + root.readablePads[0].phys : "" }
              }
            }
          }
          Row {
            width: parent.width; spacing: 10
            Rectangle {
              width: parent.width * 0.5 - 5; height: 196; radius: 12
              color: Util.alpha(Commons.Color.accent, 0.09); border.color: Util.alpha(Commons.Color.accent, 0.38)
              Column {
                anchors.fill: parent; anchors.margins: 14; spacing: 8
                Heading { text: "Recorder access"; font.pixelSize: 15 }
                Label {
                  width: parent.width; wrapMode: Text.WordWrap; font.pixelSize: 11; color: root.inkDim
                  text: {
                    if (root.stale) return "No recent data. Start the recorder to check access and collect activity."
                    const access = "Input group " + (root.snap.inputGroup ? "enabled" : "disabled") + "   ·   Access rule " + (root.snap.udevRule ? "installed" : "absent")
                    const detail = root.snap.access === "evdev" ? "Reading touches directly from the trackpad."
                      : root.snap.access === "nopad" ? "Connect a trackpad to start recording."
                      : "Grant access to record touches. The removable udev rule covers trackpads only and requires authentication."
                    return detail + "\n" + access
                  }
                }
                Row {
                  spacing: 8
                  Action { text: root.stale ? "Start recorder" : "Restart recorder"; accent: Commons.Color.accent; enabled: !root.pulseBusy; onClicked: root.runPulse("install-service") }
                  Action { visible: !root.stale; text: root.snap.udevRule ? "Remove access rule" : "Grant access"; accent: Commons.Color.accent; selected: !root.snap.udevRule && root.noAccess; enabled: !root.pulseBusy; onClicked: root.runPulse(root.snap.udevRule ? "revoke-access" : "grant-access") }
                  Action { visible: !root.stale; text: "Stop recorder"; enabled: !root.pulseBusy; onClicked: root.runPulse("uninstall-service") }
                }
              }
            }
            Card {
              width: parent.width * 0.5 - 5; height: 196
              Column {
                anchors.fill: parent; anchors.margins: 14; spacing: 3
                Row {
                  width: parent.width
                  Heading { text: "Activity by period"; font.pixelSize: 15; width: parent.width / 2 }
                  Label { text: root.spans.firstDay ? "recording since " + root.spans.firstDay : ""; font.pixelSize: 11; width: parent.width / 2; horizontalAlignment: Text.AlignRight }
                }
                Row {
                  width: parent.width
                  Label { text: ""; width: parent.width * 0.16; font.pixelSize: 11 }
                  Repeater {
                    model: ["Distance", "Touches", "Taps", "Clicks", "Active", "Touches/h"]
                    Label { required property string modelData; text: modelData; font.pixelSize: 11; width: (parent.width * 0.84) / 6; horizontalAlignment: Text.AlignRight }
                  }
                }
                Repeater {
                  model: [
                    { l: "Last minute", k: "minute", s: 60 }, { l: "Last hour", k: "hour", s: 3600 }, { l: "Today", k: "today", s: 0 }, { l: "7 days", k: "week", s: 0 },
                    { l: "30 days", k: "month", s: 0 }, { l: "365 days", k: "year", s: 0 }, { l: "All time", k: "all", s: 0 }
                  ]
                  Row {
                    id: clockRow
                    required property var modelData
                    readonly property var span: root.spans[clockRow.modelData.k] || ({})
                    // Touches per hour of active use, so a day of typing does not dilute it.
                    readonly property real perHour: Pulse.num(clockRow.span.active) > 30 ? Pulse.num(clockRow.span.touches) / (Pulse.num(clockRow.span.active) / 3600) : 0
                    width: parent.width
                    Label { text: clockRow.modelData.l; width: parent.width * 0.16; font.pixelSize: 11; color: root.ink }
                    Label { text: root.stale ? "—" : Pulse.distance(clockRow.span.distance); width: (parent.width * 0.84) / 6; horizontalAlignment: Text.AlignRight; font.pixelSize: 11; color: root.ink }
                    Label { text: root.stale ? "—" : Pulse.int(clockRow.span.touches); width: (parent.width * 0.84) / 6; horizontalAlignment: Text.AlignRight; font.pixelSize: 11 }
                    Label { text: root.stale ? "—" : Pulse.int(clockRow.span.taps); width: (parent.width * 0.84) / 6; horizontalAlignment: Text.AlignRight; font.pixelSize: 11 }
                    Label { text: root.stale ? "—" : Pulse.int(clockRow.span.clicks); width: (parent.width * 0.84) / 6; horizontalAlignment: Text.AlignRight; font.pixelSize: 11 }
                    Label { text: root.stale ? "—" : Pulse.duration(clockRow.span.active); width: (parent.width * 0.84) / 6; horizontalAlignment: Text.AlignRight; font.pixelSize: 11 }
                    Label { text: root.stale || clockRow.perHour <= 0 ? "—" : Pulse.int(clockRow.perHour); width: (parent.width * 0.84) / 6; horizontalAlignment: Text.AlignRight; font.pixelSize: 11 }
                  }
                }
              }
            }
          }
          Row {
            width: parent.width; spacing: 10
            Card {
              width: parent.width * 0.5 - 5; height: 206
              Column {
                anchors.fill: parent; anchors.margins: 14; spacing: 6
                Row {
                  width: parent.width
                  Heading { text: "Stray touches"; font.pixelSize: 15; width: parent.width / 2 }
                  Label { text: "where they start · today"; font.pixelSize: 11; width: parent.width / 2; horizontalAlignment: Text.AlignRight }
                }
                Row {
                  width: parent.width; spacing: 12
                  HeatMap { width: parent.width * 0.42; height: 112; emptyText: "No stray touches yet"; heat: root.today.strayHeat || []; cols: Pulse.num(root.snap.heatW) || 32; rows: Pulse.num(root.snap.heatH) || 20; aspect: root.padAspect; tint: root.tint; hot: root.heat; ink: root.ink; surface: Commons.Color.background }
                  Column {
                    width: parent.width * 0.58 - 12; spacing: 5
                    Label { width: parent.width; font.pixelSize: 11; color: root.ink; text: root.stale || root.cursorOnly ? "Requires trackpad access." : Pulse.int(root.strayGuard.today) + " today · " + Pulse.int(root.strayGuard.week) + " this week" }
                    Label { width: parent.width; font.pixelSize: 11; wrapMode: Text.WordWrap; text: "A brief brush or slow edge movement that shifted the cursor." }
                    Row {
                      spacing: 8
                      Label { text: "Put back"; anchors.verticalCenter: parent.verticalCenter; color: root.ink }
                      Action { text: "On"; implicitWidth: 52; implicitHeight: 26; selected: root.strayGuardOn; accent: root.tint; enabled: !root.pulseBusy && !root.stale; onClicked: root.setStrayGuard(true) }
                      Action { text: "Off"; implicitWidth: 52; implicitHeight: 26; selected: !root.strayGuardOn; accent: root.tint; enabled: !root.pulseBusy && !root.stale; onClicked: root.setStrayGuard(false) }
                    }
                    Label { width: parent.width; font.pixelSize: 11; wrapMode: Text.WordWrap; text: Pulse.int(root.strayGuard.reverts) + " restored   ·   " + Pulse.int(root.strayGuard.regrets) + " reversed" }
                    Label { width: parent.width; font.pixelSize: 11; wrapMode: Text.WordWrap; text: "Put back restores the cursor after 0.3 seconds unless you move it again." }
                  }
                }
              }
            }
            Card {
              width: parent.width * 0.5 - 5; height: 206
              Column {
                anchors.fill: parent; anchors.margins: 14; spacing: 6
                Row {
                  width: parent.width
                  Heading { text: "Hourly activity"; font.pixelSize: 15; width: parent.width / 2 }
                  Label { text: "touches per hour of the day"; font.pixelSize: 11; width: parent.width / 2; horizontalAlignment: Text.AlignRight }
                }
                Item {
                  id: rhythm
                  width: parent.width; height: 130
                  readonly property var hours: root.today.hours || []
                  readonly property real peak: { let m = 1; for (let i = 0; i < rhythm.hours.length; i++) m = Math.max(m, Pulse.num(rhythm.hours[i])); return m }
                  Row {
                    anchors.fill: parent; spacing: 3
                    Repeater {
                      model: 24
                      Item {
                        id: hourBar
                        required property int index
                        width: (rhythm.width - 3 * 23) / 24; height: rhythm.height
                        Rectangle {
                          anchors.bottom: parent.bottom; anchors.bottomMargin: 14; width: parent.width; radius: 2
                          height: Math.max(2, (rhythm.height - 16) * Pulse.num(rhythm.hours[hourBar.index]) / rhythm.peak)
                          color: hourBar.index === new Date(root.now * 1000).getHours() ? root.tint : Util.alpha(root.tint, 0.45)
                        }
                        Label { anchors.bottom: parent.bottom; anchors.horizontalCenter: parent.horizontalCenter; font.pixelSize: 10; text: hourBar.index % 3 === 0 ? String(hourBar.index) : "" }
                      }
                    }
                  }
                }
                Label { width: parent.width; font.pixelSize: 11; elide: Text.ElideRight
                  text: { let h = rhythm.hours, best = 0; for (let i = 0; i < h.length; i++) if (Pulse.num(h[i]) > Pulse.num(h[best])) best = i
                    return Pulse.num(h[best]) > 0 ? "Busiest hour so far: " + best + ":00 with " + Pulse.int(h[best]) + " touches" : "No touches recorded today yet" } }
              }
            }
          }
          Label {
            width: parent.width; wrapMode: Text.WordWrap; font.pixelSize: 11
            text: "Settings and history stay on this device. Live positions use a temporary file in your session’s runtime directory."
          }
        }

        // ================= ABOUT =================
        Column {
          width: parent.width
          spacing: 12
          visible: !root.chooseMode && root.active === "about"
          height: visible ? implicitHeight : 0
          Row {
            width: parent.width; spacing: 28
            TrackpadChip {
              width: 208; height: 144
              fingers: root.liveFingers; tint: root.tint; surface: root.ground; glint: root.ink
              padEnabled: root.touchpadEnabled && root.deviceConnected
              animate: root.opened && root.active === "about" && root.animated && !root.stale
              level: root.level; aspect: root.padAspect
            }
            Column {
              anchors.verticalCenter: parent.verticalCenter; spacing: 12
              Heading { text: "Trackpad Pulse" + (root.releaseVersion ? "   v" + root.releaseVersion : ""); font.pixelSize: 23 }
              Label { text: "Live touch tracking and per-device tuning for Omarchy. Built by Nix under the MIT license."; font.pixelSize: 13 }
              Row {
                spacing: 8
                Action { text: "nixfred.com ↗"; selected: true; onClicked: root.openLink("site") }
                Action { text: "Source on GitHub ↗"; onClicked: root.openLink("repo") }
                Action { text: "More Omarchy plugins ↗"; onClicked: root.openLink("plugins") }
              }
            }
          }
          Card {
            width: parent.width; height: aboutInfo.implicitHeight + 36
            Column {
              id: aboutInfo
              anchors.top: parent.top; anchors.left: parent.left; anchors.right: parent.right; anchors.margins: 18
              spacing: 15
              Heading { text: "Recording and privacy" }
              Repeater {
                model: [
                  { label: "Recorder", detail: (root.stale ? "Offline" : Pulse.accessLabel(root.snap)) + "   ·   Manage access and recording in Touch lab." },
                  { label: "Storage", detail: "Minute history stays on this device for 7 days. Daily totals are kept indefinitely. No activity data is uploaded." },
                  { label: "App activity", detail: "The report groups touches by the focused app. The recorder reads touchpad events, never keystrokes." },
                  { label: "Optional actions", detail: "Automatic tuning can change settings. Auto-off can pause the pad. Put back can restore the cursor after a stray touch." }
                ]
                Row {
                  id: privacyRow
                  required property var modelData
                  width: aboutInfo.width; spacing: 12
                  Label { width: 164; text: privacyRow.modelData.label; color: root.ink; font.weight: Font.DemiBold }
                  Label { width: parent.width - 176; text: privacyRow.modelData.detail; wrapMode: Text.WordWrap }
                }
              }
            }
          }
          Item { width: 1; height: 2 }
          Heading { text: "Credits" }
          Label { text: "Trackpad Pulse builds on David Fano’s Trackpad Plus and Andrew Kent’s original touchpad widget." }
          Row {
            spacing: 8
            Action { text: "Trackpad Plus ↗"; onClicked: root.openLink("upstream") }
            Action { text: "Omarchy Touchpad Widget ↗"; onClicked: root.openLink("origin") }
          }
        }

        // ================= CHOOSER (right-click) =================
        Column {
          width: parent.width
          spacing: 12
          visible: root.chooseMode
          Row {
            width: parent.width
            spacing: 12
            Column {
              width: parent.width - quickPower.width - quickAnimation.width - 24
              spacing: 4
              Heading { text: root.touchpadEnabled ? "Trackpad on" : "Trackpad off" }
              Label { width: parent.width; text: root.deviceName || "No device selected"; elide: Text.ElideRight }
            }
            ToggleSwitch {
              id: quickPower
              anchors.verticalCenter: parent.verticalCenter
              checked: root.touchpadEnabled; enabled: root.deviceName !== ""
              foreground: root.ink; onToggled: root.toggleTouchpad()
            }
            Action {
              id: quickAnimation
              anchors.verticalCenter: parent.verticalCenter
              text: root.animated ? "Animation on" : "Animation off"
              selected: root.animated; accent: root.accent
              onClicked: root.setSetting("animated", !root.animated)
            }
          }
          Grid {
            width: parent.width; columns: 3; columnSpacing: 8; rowSpacing: 8
            Repeater {
              model: root.pages.slice(0, 6)
              Action {
                required property var modelData
                width: (shell.width - 16) / 3
                text: modelData.label
                onClicked: root.showPage(modelData.key)
              }
            }
          }
        }

        Item {
          width: parent.width; height: Math.max(28, footerMessage.implicitHeight + 12)
          Rectangle { width: parent.width; height: 1; color: root.rule }
          Label {
            id: footerMessage
            wrapMode: Text.Wrap; maximumLineCount: 2
            anchors.left: parent.left; anchors.right: shortcuts.left; anchors.rightMargin: 12; anchors.bottom: parent.bottom
            elide: Text.ElideRight
            font.pixelSize: 11
            color: root.actionStatus !== "" ? root.ink : root.inkDim
            text: root.actionStatus || (root.stale ? (root.active === "overview" && !root.chooseMode ? "Recording paused" : "Recorder offline. Open Overview to restart it.")
              : "Updated " + Qt.formatTime(new Date(Pulse.num(root.snap.ts) * 1000), "h:mm:ss AP") + "   ·   Saved locally")
          }
          Label {
            id: shortcuts
            anchors.right: parent.right; anchors.bottom: parent.bottom
            font.pixelSize: 11
            text: (root.chooseMode ? "Esc closes" : root.active === "feel" ? "Esc returns to controls"
              : root.active === "controls" ? "↑ ↓ select     ← → adjust     Enter toggle     Esc close"
              : "← → pages     Esc close") + (root.releaseVersion ? "     ·     v" + root.releaseVersion : "")
          }
        }
      }
    }
  }
}
