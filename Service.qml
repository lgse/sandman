import QtQuick
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Quickshell.Wayland
import "Model.js" as Model
import "bridge" as SandmanBridge

Item {
  id: root

  property var shell: null
  property var configState: ({ screensaver: 150, display: 0, lock: 300, sleep: 0, hibernate: 0, lid: "system" })
  property bool saving: false
  property string lastError: ""
  property string hibernateDiagnostic: ""
  property bool suspendPending: false
  property int pendingHibernateSeconds: 0
  property bool displaysOff: false
  property bool idleCycleRunning: false
  property bool idleMonitorRearming: false
  property var screensaverWindows: ({})
  property int screensaverWindowCount: 0
  property bool stayAwake: false
  property bool stayAwakeStateLoaded: false

  readonly property string home: Quickshell.env("HOME")
  readonly property string configPath: home + "/.config/omarchy/sandman.json"
  // Omarchy's Stay Awake toggle (and clones of its idle service) persist the
  // mode as this flag file; it is the shared contract between idle services.
  readonly property string stayAwakeStateDir: home + "/.local/state/omarchy/indicators"
  readonly property string stayAwakeStatePath: stayAwakeStateDir + "/stay-awake"
  readonly property string screensaverClass: "org.omarchy.screensaver"
  readonly property int screensaverSeconds: Model.normalizedSeconds(configState.screensaver, 150, true)
  readonly property int displaySeconds: Model.normalizedSeconds(configState.display, 0, true)
  readonly property int lockSeconds: Model.normalizedSeconds(configState.lock, 300, true)
  readonly property int sleepSeconds: Model.normalizedSeconds(configState.sleep, 0, true)
  readonly property int hibernateSeconds: Model.normalizedSeconds(configState.hibernate, 0, true)
  readonly property string lidAction: Model.normalizedLidAction(configState.lid)
  // Omarchy lets a plugin look up only its own service, never the lock, so the
  // lock state comes from Omarchy's public CLI (lockProbe below): read fresh
  // whenever the cycle has to decide whether the user returned, and polled
  // while a cycle runs locked, so an unlock still ends it.
  property bool sessionLocked: false
  property bool cancelCheckPending: false
  readonly property bool lidPresent: lidService.present
  readonly property bool lidClosed: lidService.closed
  readonly property string internalDisplay: lidService.internalDisplay
  readonly property bool hibernateAvailable: lidService.hibernateAvailable
  readonly property bool suspendThenHibernateAvailable: lidService.suspendThenHibernateAvailable
  readonly property bool displayEnabled: displaySeconds > 0
  readonly property bool sleepEnabled: sleepSeconds > 0
  // The screensaver, display-off, and sleep stages are all self-observed here so
  // the cycle can survive the screensaver's brief activity blip (see below). The
  // shared monitor fires at the earliest of the enabled stage boundaries. Stay
  // Awake pauses the whole cycle, and nothing runs until its state is known.
  readonly property bool idleAllowed: stayAwakeStateLoaded && !stayAwake
  readonly property bool cycleEnabled: idleAllowed && (displayEnabled || sleepEnabled)
  readonly property int firstIdleSeconds: {
    if (!cycleEnabled) return 1
    var candidates = []
    if (screensaverSeconds > 0) candidates.push(screensaverSeconds)
    if (displayEnabled) candidates.push(displaySeconds)
    if (sleepEnabled) candidates.push(sleepSeconds)
    return Math.min.apply(Math, candidates)
  }
  readonly property int displayDelaySeconds: displayEnabled ? Math.max(0, displaySeconds - firstIdleSeconds) : 0
  readonly property int sleepDelaySeconds: sleepEnabled ? Math.max(0, sleepSeconds - firstIdleSeconds) : 0
  readonly property string helperPath: {
    var url = String(Qt.resolvedUrl("sandman.py"))
    return decodeURIComponent(url.indexOf("file://") === 0 ? url.substring(7) : url)
  }
  // This helper is installed root-owned; never execute plugin code through pkexec.
  readonly property string hibernateHelperPath: "/usr/local/libexec/sandman-configure-hibernate"

  function refreshLockState() {
    if (!lockProbe.running) lockProbe.running = true
  }

  function cycleState() {
    return {
      cycleRunning: root.idleCycleRunning,
      idle: idleMonitor.isIdle,
      sessionLocked: root.sessionLocked,
      screensaverWindows: root.screensaverWindowCount,
      graceRunning: screensaverGrace.running || screensaverCloseGrace.running
    }
  }

  // Decide on a fresh lock state: input at the lock screen must not end the cycle.
  function cancelIfUserReturned() {
    if (!root.idleCycleRunning) return
    root.cancelCheckPending = true
    refreshLockState()
  }

  function finishCancelCheck() {
    if (!root.cancelCheckPending) return
    root.cancelCheckPending = false
    if (Model.shouldCancelCycle(cycleState())) cancelIdleCycle()
  }

  function runHelper(arguments) {
    if (settingsProcess.running || hibernateConfigProcess.running) return false
    root.saving = true
    root.lastError = ""
    settingsProcess.command = ["python3", root.helperPath].concat(arguments)
    settingsProcess.running = true
    return true
  }

  function runSetter(command, seconds) {
    var value = Model.requestedSeconds(seconds)
    if (value < 0) {
      root.lastError = "Ignored an invalid timeout"
      return false
    }
    return runHelper([command, String(value)])
  }

  function setScreensaver(seconds) {
    return runSetter("set-screensaver", seconds)
  }

  function setLock(seconds) {
    return runSetter("set-lock", seconds)
  }

  function setDisplay(seconds) {
    return runSetter("set-display", seconds)
  }

  function setSleep(seconds) {
    return runSetter("set-sleep", seconds)
  }

  function setHibernate(seconds) {
    var value = Model.requestedSeconds(seconds)
    if (value < 0) {
      root.lastError = "Ignored an invalid timeout"
      return false
    }
    if (value > 0 && !root.suspendThenHibernateAvailable) {
      root.lastError = "Suspend then hibernate is not available on this computer"
      return false
    }
    if (hibernateConfigProcess.running || settingsProcess.running) return false
    root.saving = true
    root.lastError = ""
    root.pendingHibernateSeconds = value
    hibernateConfigProcess.command = ["pkexec", root.hibernateHelperPath,
      "configure-hibernate", String(value)]
    hibernateConfigProcess.running = true
    return true
  }

  function setLid(action) {
    var value = String(action)
    if (Model.lidActions.indexOf(value) < 0) {
      root.lastError = "Ignored an invalid lid action"
      return false
    }
    return runHelper(["set-lid", value])
  }

  function refresh() {
    configFile.reload()
  }

  function rearmIdleMonitor() {
    cancelIdleCycle()
    if (!root.cycleEnabled) return
    root.idleMonitorRearming = true
    Qt.callLater(function() { root.idleMonitorRearming = false })
  }

  function resetScreensaverWindows() {
    root.screensaverWindows = ({})
    root.screensaverWindowCount = 0
  }

  function setScreensaverWindow(address, visible) {
    var key = String(address || "")
    if (!key) return
    var next = Object.assign({}, root.screensaverWindows)
    if (visible) next[key] = true
    else delete next[key]
    root.screensaverWindows = next
    root.screensaverWindowCount = Object.keys(next).length
  }

  function eventParts(event, count) {
    try {
      if (event && event.parse) return event.parse(count)
    } catch (error) {
    }
    return String(event && event.data ? event.data : "").split(",")
  }

  function handleHyprlandEvent(event) {
    var name = String(event && event.name ? event.name : "")
    var parts = eventParts(event, name === "openwindow" ? 4 : 1)
    if (name === "openwindow" && String(parts[2] || "") === root.screensaverClass) {
      setScreensaverWindow(parts[0], true)
      screensaverGrace.stop()
    } else if (name === "closewindow" && root.screensaverWindows[String(parts[0] || "")]) {
      setScreensaverWindow(parts[0], false)
      if (root.screensaverWindowCount === 0) screensaverCloseGrace.restart()
    }
  }

  function refreshStayAwakeState() {
    if (!stayAwakeProbe.running) stayAwakeProbe.running = true
  }

  function applyStayAwake(value) {
    root.stayAwake = !!value
    root.stayAwakeStateLoaded = true
  }

  function startIdleCycle() {
    if (!root.cycleEnabled || root.idleCycleRunning) return
    root.idleCycleRunning = true
    refreshLockState()
    resetScreensaverWindows()

    // Omarchy starts the screensaver at the screensaver boundary. It briefly
    // reports compositor activity while opening, so allow its window event to
    // arrive before deciding that the user really returned. Arm the grace now if
    // the screensaver is the first stage, otherwise schedule it for the later
    // screensaver boundary (e.g. Display=2m, Screensaver=5m) so launching it
    // then does not cancel the cycle and turn the displays back on.
    if (root.screensaverSeconds > 0) {
      if (root.firstIdleSeconds === root.screensaverSeconds) screensaverGrace.restart()
      else screensaverBoundaryTimer.restart()
    }

    if (root.displayEnabled) {
      if (root.displayDelaySeconds === 0) turnDisplaysOff()
      else displayTimer.restart()
    }

    if (root.sleepEnabled) {
      if (root.sleepDelaySeconds === 0) requestSuspend()
      else sleepTimer.restart()
    }
  }

  function cancelIdleCycle() {
    displayTimer.stop()
    sleepTimer.stop()
    screensaverGrace.stop()
    screensaverCloseGrace.stop()
    screensaverBoundaryTimer.stop()
    root.idleCycleRunning = false
    resetScreensaverWindows()
    if (root.displaysOff) turnDisplaysOn()
  }

  function handleIdleChanged() {
    if (idleMonitor.isIdle) startIdleCycle()
    else cancelIfUserReturned()
  }

  onSessionLockedChanged: if (!root.sessionLocked && root.idleCycleRunning) cancelIdleCycle()
  Component.onCompleted: {
    SandmanBridge.Bridge.service = root
    refreshLockState()
    refreshStayAwakeState()
  }

  // A reloaded instance may already have published itself.
  Component.onDestruction: if (SandmanBridge.Bridge.service === root) SandmanBridge.Bridge.service = null

  function turnDisplaysOff() {
    if (!root.displayEnabled || !root.idleAllowed || displayOffProcess.running) return
    root.displaysOff = true
    root.lastError = ""
    displayOffProcess.running = true
  }

  function turnDisplaysOn() {
    root.displaysOff = false
    if (displayOnProcess.running) return
    displayOnProcess.running = true
  }

  function requestSuspend() {
    if (!root.sleepEnabled || !root.idleAllowed || suspendProcess.running) return
    root.suspendPending = true
    root.lastError = ""
    suspendProcess.command = ["python3", root.helperPath, "sleep"]
      .concat(root.hibernateSeconds > 0 ? ["--hibernate-after"] : [])
    suspendProcess.running = true
  }

  // Quickshell's IdleMonitor does not re-register its idle notification when
  // only `timeout` changes. Toggle it off and back on so changed settings take
  // effect without requiring an omarchy-shell restart.
  onScreensaverSecondsChanged: rearmIdleMonitor()
  onDisplaySecondsChanged: rearmIdleMonitor()
  onSleepSecondsChanged: rearmIdleMonitor()
  // Toggling Stay Awake cancels any pending stage and starts a fresh idle period.
  onCycleEnabledChanged: rearmIdleMonitor()

  LidService {
    id: lidService
    action: root.lidAction
    hibernateAfterSleep: root.hibernateSeconds > 0
    helperPath: root.helperPath
    onErrorOccurred: function(message) { root.lastError = message }
  }

  Process {
    id: hibernateDiagnosticProcess
    command: ["python3", root.helperPath, "diagnose-hibernate"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        try {
          var result = JSON.parse(String(text))
          root.hibernateDiagnostic = String(result.summary || "")
        } catch (error) {
          root.hibernateDiagnostic = ""
        }
      }
    }
    Component.onCompleted: running = true
  }

  Process {
    id: initializeProcess
    command: ["python3", root.helperPath, "init"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.configState = Model.parseConfig(text)
    }
    Component.onCompleted: running = true
    onExited: function(exitCode) {
      if (exitCode !== 0) root.lastError = "Could not initialize Sandman settings"
      configFile.reload()
    }
  }

  Process {
    id: hibernateConfigProcess
    onExited: function(exitCode) {
      if (exitCode === 0) {
        root.runHelper(["set-hibernate", String(root.pendingHibernateSeconds)])
      } else {
        root.saving = false
        root.lastError = "Could not change the system hibernate delay"
      }
    }
  }

  Process {
    id: settingsProcess
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.configState = Model.parseConfig(text)
    }
    onExited: function(exitCode) {
      root.saving = false
      if (exitCode !== 0) root.lastError = "Could not save that setting"
      configFile.reload()
    }
  }

  FileView {
    id: configFile
    path: root.configPath
    watchChanges: true
    printErrors: false
    onLoaded: root.configState = Model.parseConfig(text())
    onFileChanged: reload()
  }

  Process {
    id: stayAwakeProbe
    // Create the directory so the watcher below has something to watch.
    command: ["sh", "-c", "mkdir -p \"$1\" && test -e \"$2\"", "sh",
      root.stayAwakeStateDir, root.stayAwakeStatePath]
    onExited: function(exitCode) {
      root.applyStayAwake(exitCode === 0)
      stayAwakeDirWatcher.reload()
    }
  }

  // Watch the directory: the flag file itself is created and deleted.
  FileView {
    id: stayAwakeDirWatcher
    path: root.stayAwakeStateDir
    watchChanges: true
    printErrors: false
    onFileChanged: root.refreshStayAwakeState()
  }

  // Fallback for missed watch events, e.g. if the directory is recreated.
  Timer {
    interval: 30000
    repeat: true
    running: true
    onTriggered: root.refreshStayAwakeState()
  }

  IdleMonitor {
    id: idleMonitor
    enabled: root.cycleEnabled && !root.idleMonitorRearming
    timeout: root.firstIdleSeconds
    respectInhibitors: true
    onIsIdleChanged: root.handleIdleChanged()
  }

  Timer {
    id: displayTimer
    interval: root.displayDelaySeconds * 1000
    repeat: false
    onTriggered: root.turnDisplaysOff()
  }

  Timer {
    id: sleepTimer
    interval: root.sleepDelaySeconds * 1000
    repeat: false
    onTriggered: root.requestSuspend()
  }

  Timer {
    id: screensaverGrace
    interval: 3000
    repeat: false
    onTriggered: root.cancelIfUserReturned()
  }

  // Hyprland can announce the screensaver closing before Omarchy reports the lock.
  Timer {
    id: screensaverCloseGrace
    interval: 1500
    repeat: false
    onTriggered: root.cancelIfUserReturned()
  }

  // When the screensaver boundary comes after the first idle stage (e.g. displays
  // off before the screensaver), arm the grace as that boundary arrives so the
  // screensaver launch's brief activity does not cancel the cycle.
  Timer {
    id: screensaverBoundaryTimer
    interval: Math.max(0, root.screensaverSeconds - root.firstIdleSeconds) * 1000
    repeat: false
    onTriggered: if (root.idleCycleRunning) screensaverGrace.restart()
  }

  Process {
    id: lockProbe
    command: ["omarchy-shell", "lock", "isLocked"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        root.sessionLocked = String(text).trim() === "true"
        root.finishCancelCheck()
      }
    }
  }

  // Only an unlock needs watching: it ends the cycle (onSessionLockedChanged).
  Timer {
    interval: 5000
    repeat: true
    running: root.idleCycleRunning && root.sessionLocked
    onTriggered: root.refreshLockState()
  }

  Connections {
    target: Hyprland
    function onRawEvent(event) { root.handleHyprlandEvent(event) }
  }

  // Hyprland's Lua config parses `hyprctl dispatch` args as Lua, so the classic
  // `dpms off` form is a syntax error there; use the `hl.dsp` shorthand and fall
  // back to the classic form for older Hyprland, mirroring omarchy-launch-screensaver.
  // The action MUST be passed as a table (`{ action = "off" }`); a bare string is
  // treated as the default *toggle*, so an explicit "on" after input already woke
  // the displays would toggle them back off.
  Process {
    id: displayOffProcess
    command: ["bash", "-lc", "hyprctl dispatch 'hl.dsp.dpms({ action = \"off\" })' || hyprctl dispatch dpms off"]
    onExited: function(exitCode) {
      if (exitCode !== 0) {
        root.displaysOff = false
        root.lastError = "Could not turn the displays off"
      }
    }
  }

  Process {
    id: displayOnProcess
    command: ["bash", "-lc", "hyprctl dispatch 'hl.dsp.dpms({ action = \"on\" })' || hyprctl dispatch dpms on"]
    onExited: lidService.reapplyAfterGlobalDisplayOn()
  }

  Process {
    id: suspendProcess
    command: ["systemctl", "suspend"]
    onExited: function(exitCode) {
      root.suspendPending = false
      root.cancelIdleCycle()
      if (exitCode !== 0)
        root.lastError = root.hibernateSeconds > 0
          ? "Suspend then hibernate was blocked or unavailable"
          : "Sleep was blocked by the system or an application"
    }
  }

  IpcHandler {
    target: "lgse.sandman"

    function status(): string {
      return JSON.stringify({
        screensaver: root.screensaverSeconds,
        display: root.displaySeconds,
        lock: root.lockSeconds,
        sleep: root.sleepSeconds,
        hibernate: root.hibernateSeconds,
        lid: root.lidAction,
        lidPresent: root.lidPresent,
        lidClosed: root.lidClosed,
        internalDisplay: root.internalDisplay,
        hibernateAvailable: root.hibernateAvailable,
        suspendThenHibernateAvailable: root.suspendThenHibernateAvailable,
        hibernateDiagnostic: root.hibernateDiagnostic,
        idle: idleMonitor.isIdle,
        sessionLocked: root.sessionLocked,
        stayAwake: root.stayAwake,
        stayAwakeStateLoaded: root.stayAwakeStateLoaded,
        idleMonitoringEnabled: root.cycleEnabled,
        idleCycleRunning: root.idleCycleRunning,
        displayDelay: root.displayDelaySeconds,
        displaysOff: root.displaysOff,
        sleepDelay: root.sleepDelaySeconds,
        screensaverWindows: root.screensaverWindowCount,
        saving: root.saving,
        suspendPending: root.suspendPending,
        error: root.lastError
      })
    }

    function setScreensaver(seconds: int): bool { return root.setScreensaver(seconds) }
    function setDisplay(seconds: int): bool { return root.setDisplay(seconds) }
    function setLock(seconds: int): bool { return root.setLock(seconds) }
    function setSleep(seconds: int): bool { return root.setSleep(seconds) }
    function setHibernate(seconds: int): bool { return root.setHibernate(seconds) }
    function setLid(action: string): bool { return root.setLid(action) }
    // bool, not void: qmllint (Qt 6.12) exits 255 on any `: void` annotation.
    function refresh(): bool { root.refresh(); return true }
  }
}
