import QtQuick
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Quickshell.Services.UPower
import Quickshell.Wayland
import "IdleModel.js" as IdleModel

Item {
  id: root

  // Injected by omarchy-shell (the first-party service loader).
  property var shell: null

  readonly property string home: Quickshell.env("HOME")
  readonly property string stayAwakeStateDir: home + "/.local/state/omarchy/indicators"
  readonly property string stayAwakeStatePath: stayAwakeStateDir + "/stay-awake"
  readonly property int defaultScreensaverSeconds: 150
  readonly property int defaultLockSeconds: 300
  readonly property var idleConfig: shell && shell.shellConfig && shell.shellConfig.idle ? shell.shellConfig.idle : ({})
  readonly property var powerAwareTimeouts: IdleModel.timeoutsForPowerSource(idleConfig, UPower.onBattery, defaultScreensaverSeconds, defaultLockSeconds)
  readonly property int screensaverTimeoutSeconds: powerAwareTimeouts.screensaver
  readonly property int lockTimeoutSeconds: powerAwareTimeouts.lock
  readonly property var displayOffTimeoutSeconds: powerAwareTimeouts.displayOff
  readonly property int idleMonitorTimeoutSeconds: 1
  readonly property bool idleEnabled: stayAwakeStateLoaded && !stayAwake
  readonly property string screensaverClass: "org.omarchy.screensaver"

  property bool stayAwake: false
  property bool stayAwakeStateLoaded: false
  property bool hasPendingStayAwakePersist: false
  property bool pendingStayAwakePersist: false
  property bool idledThisCycle: false
  property bool screensaverStartedThisCycle: false
  property bool displayOffArmed: false
  property bool displaysOffThisCycle: false
  property bool ignoreActivityUntilIdleAfterLock: false
  property double idleStartedAtMs: 0
  property int cycleScreensaverTimeoutSeconds: defaultScreensaverSeconds
  property int cycleLockTimeoutSeconds: defaultLockSeconds
  property var cycleDisplayOffTimeoutSeconds: null
  property int cycleScreensaverDelaySeconds: 0
  property int cycleLockDelaySeconds: 0
  property int cycleDisplayOffDelaySeconds: 0
  property string lastEvent: "starting"
  property string lastEventAt: ""
  property var screensaverWindows: ({})
  property int screensaverWindowCount: 0

  function secondsFromConfig(value, fallback) {
    return IdleModel.secondsFromConfig(value, fallback)
  }

  function nowIso() {
    return new Date().toISOString()
  }

  function logEvent(event, details) {
    var suffix = details === undefined || details === null || details === "" ? "" : ": " + String(details)
    root.lastEventAt = nowIso()
    root.lastEvent = event + suffix
    console.log("omarchy idle " + root.lastEventAt + " " + root.lastEvent)
  }

  function runProcess(process, label, command) {
    if (process.running) {
      logEvent("process-skip", label + " already running")
      return false
    }
    logEvent("process-start", label + " " + command)
    process.command = ["bash", "-lc", command]
    process.running = true
    return true
  }

  function launchScreensaver() {
    root.screensaverStartedThisCycle = true
    screensaverLaunchGraceTimer.restart()
    runProcess(screensaverProcess, "screensaver", "[[ $(omarchy-shell lock isLocked 2>/dev/null) == \"true\" ]] || omarchy-launch-screensaver")
  }

  function lockSystem(reason) {
    logEvent("lock-system", reason || "requested")
    screensaverTimer.stop()
    lockTimer.stop()
    screensaverLaunchGraceTimer.stop()
    root.idledThisCycle = false
    root.screensaverStartedThisCycle = false
    root.ignoreActivityUntilIdleAfterLock = root.displayOffArmed
    if (!root.displayOffArmed) root.idleStartedAtMs = 0
    resetScreensaverWindows()
    runProcess(lockProcess, "lock", "OMARCHY_IDLE_LOCK=true omarchy-system-lock")
  }

  function idleElapsedSeconds() {
    if (root.idleStartedAtMs <= 0) return 0
    return Math.max(0, (Date.now() - root.idleStartedAtMs) / 1000)
  }

  function armScreensaver(delaySeconds) {
    root.cycleScreensaverDelaySeconds = delaySeconds
    screensaverTimer.stop()
    if (delaySeconds === 0) launchScreensaver()
    else screensaverTimer.restart()
  }

  function armLock(delaySeconds, reason) {
    root.cycleLockDelaySeconds = delaySeconds
    lockTimer.stop()
    if (delaySeconds === 0) lockSystem(reason || "lock-timeout-immediate")
    else lockTimer.restart()
  }

  function turnDisplaysOff() {
    if (!root.displayOffArmed || root.displaysOffThisCycle) return
    root.displayOffArmed = false
    root.displaysOffThisCycle = true
    runProcess(displayOffProcess, "display-off", "[[ $(omarchy-shell lock isLocked 2>/dev/null) == \"true\" ]] && omarchy-brightness-keyboard off && omarchy-brightness-display off")
  }

  function armDisplayOff(delaySeconds) {
    displayOffTimer.stop()
    root.displayOffArmed = delaySeconds !== null
    if (delaySeconds === null) return

    root.cycleDisplayOffDelaySeconds = delaySeconds
    if (delaySeconds === 0) turnDisplaysOff()
    else displayOffTimer.restart()
  }

  function startIdleCycle() {
    if (root.idledThisCycle) {
      logEvent("idle-cycle-already-running")
      return
    }

    root.idleStartedAtMs = Date.now() - root.idleMonitorTimeoutSeconds * 1000
    root.cycleScreensaverTimeoutSeconds = root.screensaverTimeoutSeconds
    root.cycleLockTimeoutSeconds = root.lockTimeoutSeconds
    root.cycleDisplayOffTimeoutSeconds = root.displayOffTimeoutSeconds
    var plan = IdleModel.idleTimerPlan({
      screensaver: root.cycleScreensaverTimeoutSeconds,
      lock: root.cycleLockTimeoutSeconds,
      displayOff: root.cycleDisplayOffTimeoutSeconds
    }, root.idleElapsedSeconds())

    logEvent("idle-cycle-start", "screensaver=" + root.cycleScreensaverTimeoutSeconds + " lock=" + root.cycleLockTimeoutSeconds)
    root.idledThisCycle = true
    root.screensaverStartedThisCycle = false
    root.displaysOffThisCycle = false
    resetScreensaverWindows()

    armDisplayOff(plan.displayOffDelay)
    if (plan.lockDelay === 0) {
      armLock(plan.lockDelay, "lock-timeout-immediate")
      return
    }

    armScreensaver(plan.screensaverDelay)
    armLock(plan.lockDelay)
  }

  function rearmForPowerSourceChange() {
    if (!root.idleEnabled || root.idleStartedAtMs <= 0) return
    if (!root.idledThisCycle && !root.displayOffArmed && !root.displaysOffThisCycle) return

    root.cycleScreensaverTimeoutSeconds = root.screensaverTimeoutSeconds
    root.cycleLockTimeoutSeconds = root.lockTimeoutSeconds
    root.cycleDisplayOffTimeoutSeconds = root.displayOffTimeoutSeconds
    var plan = IdleModel.powerChangeTimerPlan({
      screensaver: root.cycleScreensaverTimeoutSeconds,
      lock: root.cycleLockTimeoutSeconds,
      displayOff: root.cycleDisplayOffTimeoutSeconds
    }, root.idleElapsedSeconds(), root.screensaverStartedThisCycle, root.displaysOffThisCycle)

    logEvent("idle-power-change", "screensaver=" + root.cycleScreensaverTimeoutSeconds + " lock=" + root.cycleLockTimeoutSeconds + " display-off=" + root.cycleDisplayOffTimeoutSeconds)
    if (root.idledThisCycle) {
      if (!root.screensaverStartedThisCycle) armScreensaver(plan.screensaverDelay)
      armLock(plan.lockDelay, "lock-timeout-after-power-change")
    }
    if (!root.displaysOffThisCycle) armDisplayOff(plan.displayOffDelay)
  }

  function handleLockInteraction() {
    cancelIdleCycle("lock-activity", false)
  }

  function cancelIdleCycle(reason, wake) {
    logEvent("idle-cycle-cancel", reason || "requested")
    screensaverTimer.stop()
    lockTimer.stop()
    displayOffTimer.stop()
    screensaverLaunchGraceTimer.stop()

    if (wake !== false && (root.screensaverStartedThisCycle || root.displaysOffThisCycle)) runProcess(wakeProcess, "wake", "omarchy-system-wake")

    root.idledThisCycle = false
    root.screensaverStartedThisCycle = false
    root.displayOffArmed = false
    root.displaysOffThisCycle = false
    root.ignoreActivityUntilIdleAfterLock = false
    root.idleStartedAtMs = 0
    resetScreensaverWindows()
  }

  function resetScreensaverWindows() {
    root.screensaverWindows = ({})
    root.screensaverWindowCount = 0
  }

  function setScreensaverWindow(address, visible) {
    var next = IdleModel.screensaverWindowsAfter(root.screensaverWindows, address, visible)
    root.screensaverWindows = next.windows
    root.screensaverWindowCount = next.count
  }

  function handleScreensaverWindowOpened(address) {
    setScreensaverWindow(address, true)
    screensaverLaunchGraceTimer.stop()
  }

  function handleScreensaverWindowClosed(address) {
    setScreensaverWindow(address, false)

    if (!root.idleEnabled || !root.idledThisCycle || !root.screensaverStartedThisCycle) return
    if (root.screensaverWindowCount > 0) return

    // The user dismissed the screensaver before the lock deadline. Treat that
    // as activity and cancel the pending lock; the lock timer is only allowed
    // to fire while the screensaver remains up.
    root.cancelIdleCycle("screensaver-dismissed")
  }

  function eventParts(event, count) {
    return IdleModel.eventParts(event, count)
  }

  function handleHyprlandEvent(event) {
    var name = String(event && event.name ? event.name : "")
    if (name === "openwindow") {
      var open = eventParts(event, 4)
      if (String(open[2] || "") === root.screensaverClass) root.handleScreensaverWindowOpened(open[0])
    } else if (name === "closewindow") {
      var close = eventParts(event, 1)
      var address = String(close[0] || "")
      if (root.screensaverWindows[address]) root.handleScreensaverWindowClosed(address)
    }
  }

  function handleActiveSignal() {
    if (root.ignoreActivityUntilIdleAfterLock) {
      logEvent("idle-monitor-active", "ignoring lock transition")
      return
    }
    if (!root.idledThisCycle && !root.displayOffArmed && !root.displaysOffThisCycle) return

    // Starting the screensaver can make the compositor report activity. Keep
    // the lock timer running once the screensaver exists (or during its short
    // launch grace); Hyprland window events cancel the cycle if it exits before
    // the normal lock deadline.
    if (root.screensaverStartedThisCycle && (root.screensaverWindowCount > 0 || screensaverLaunchGraceTimer.running)) {
      logEvent("idle-monitor-active", "screensaver cycle remains armed")
      return
    }

    cancelIdleCycle("activity")
  }

  function handleIdleChanged() {
    logEvent("idle-monitor", idleMonitor.isIdle ? "idle" : "active")
    if (!root.idleEnabled) return

    if (idleMonitor.isIdle) {
      if (root.ignoreActivityUntilIdleAfterLock) {
        root.ignoreActivityUntilIdleAfterLock = false
        logEvent("idle-monitor", "lock transition settled")
        return
      }
      startIdleCycle()
    } else handleActiveSignal()
  }

  function statusJson() {
    return JSON.stringify({
      enabled: root.idleEnabled,
      stayAwake: root.stayAwake,
      stayAwakeStateLoaded: root.stayAwakeStateLoaded,
      stayAwakeStatePath: root.stayAwakeStatePath,
      idle: idleMonitor.isIdle,
      inIdleCycle: root.idledThisCycle,
      screensaverStarted: root.screensaverStartedThisCycle,
      onBattery: UPower.onBattery,
      screensaver: root.idledThisCycle ? root.cycleScreensaverTimeoutSeconds : root.screensaverTimeoutSeconds,
      lock: root.idledThisCycle ? root.cycleLockTimeoutSeconds : root.lockTimeoutSeconds,
      displayOff: root.idledThisCycle ? root.cycleDisplayOffTimeoutSeconds : root.displayOffTimeoutSeconds,
      screensaverDelay: root.idledThisCycle ? root.cycleScreensaverDelaySeconds : root.screensaverTimeoutSeconds,
      lockDelay: root.idledThisCycle ? root.cycleLockDelaySeconds : root.lockTimeoutSeconds,
      displayOffDelay: root.displayOffArmed ? root.cycleDisplayOffDelaySeconds : null,
      displaysOff: root.displaysOffThisCycle,
      screensaverWindows: root.screensaverWindowCount,
      timers: {
        screensaver: screensaverTimer.running,
        lock: lockTimer.running,
        displayOff: displayOffTimer.running,
        screensaverLaunchGrace: screensaverLaunchGraceTimer.running
      },
      processes: {
        screensaver: screensaverProcess.running,
        lock: lockProcess.running,
        displayOff: displayOffProcess.running,
        wake: wakeProcess.running
      },
      lastEvent: root.lastEvent,
      lastEventAt: root.lastEventAt
    })
  }

  function persistStayAwake(value) {
    var command = value
      ? "mkdir -p \"$HOME/.local/state/omarchy/indicators\" && touch \"$HOME/.local/state/omarchy/indicators/stay-awake\""
      : "rm -f \"$HOME/.local/state/omarchy/indicators/stay-awake\""

    if (stayAwakeStateWriter.running) {
      root.pendingStayAwakePersist = !!value
      root.hasPendingStayAwakePersist = true
      return
    }

    stayAwakeStateWriter.command = ["bash", "-lc", command]
    stayAwakeStateWriter.running = true
  }

  function refreshStayAwakeState() {
    if (!stayAwakeStateProbe.running) stayAwakeStateProbe.running = true
  }

  function applyStayAwake(value, persist, reason) {
    var enabled = !!value
    var changed = !root.stayAwakeStateLoaded || root.stayAwake !== enabled

    if (persist) persistStayAwake(enabled)

    root.stayAwake = enabled
    root.stayAwakeStateLoaded = true

    if (!changed) return enabled ? "disabled" : "enabled"

    logEvent("stay-awake", (enabled ? "enabled" : "disabled") + (reason ? " " + reason : ""))
    if (enabled) cancelIdleCycle("stay-awake")
    else Qt.callLater(root.handleIdleChanged)

    return enabled ? "disabled" : "enabled"
  }

  function setIdleEnabled(value) {
    return applyStayAwake(!value, true, "ipc")
  }

  // Capture the beginning of inactivity so a later power change can re-evaluate
  // the screensaver against the same last-activity point.
  IdleMonitor {
    id: idleMonitor
    enabled: root.idleEnabled
    timeout: root.idleMonitorTimeoutSeconds
    respectInhibitors: true
    onIsIdleChanged: root.handleIdleChanged()
  }

  Timer {
    id: screensaverTimer
    interval: root.cycleScreensaverDelaySeconds * 1000
    repeat: false
    onTriggered: root.launchScreensaver()
  }

  Timer {
    id: lockTimer
    interval: root.cycleLockDelaySeconds * 1000
    repeat: false
    onTriggered: if (root.idleEnabled && root.idledThisCycle) root.lockSystem("lock-timeout")
  }

  Timer {
    id: displayOffTimer
    interval: root.cycleDisplayOffDelaySeconds * 1000
    repeat: false
    onTriggered: root.turnDisplaysOff()
  }

  Timer {
    id: screensaverLaunchGraceTimer
    interval: 3000
    repeat: false
    onTriggered: {
      if (root.idleEnabled && root.idledThisCycle && root.screensaverStartedThisCycle && root.screensaverWindowCount === 0 && !idleMonitor.isIdle) {
        root.cancelIdleCycle("screensaver-not-running")
      }
    }
  }

  Connections {
    target: Hyprland
    function onRawEvent(event) { root.handleHyprlandEvent(event) }
  }

  Connections {
    target: UPower
    function onOnBatteryChanged() { Qt.callLater(root.rearmForPowerSourceChange) }
  }

  Process {
    id: screensaverProcess
    onExited: function(exitCode, exitStatus) { root.logEvent("process-exit", "screensaver exitCode=" + exitCode + " status=" + exitStatus) }
  }
  Process {
    id: lockProcess
    onExited: function(exitCode, exitStatus) { root.logEvent("process-exit", "lock exitCode=" + exitCode + " status=" + exitStatus) }
  }
  Process {
    id: displayOffProcess
    onExited: function(exitCode, exitStatus) { root.logEvent("process-exit", "display-off exitCode=" + exitCode + " status=" + exitStatus) }
  }
  Process {
    id: wakeProcess
    onExited: function(exitCode, exitStatus) { root.logEvent("process-exit", "wake exitCode=" + exitCode + " status=" + exitStatus) }
  }

  Process {
    id: stayAwakeStateProbe
    command: ["bash", "-c", "mkdir -p \"$HOME/.local/state/omarchy/indicators\"; if [[ -f $HOME/.local/state/omarchy/indicators/stay-awake ]]; then echo yes; else echo no; fi"]
    stdout: SplitParser {
      onRead: function(line) { root.applyStayAwake(String(line).trim() === "yes", false, "state-file") }
    }
    onExited: function() { stayAwakeStateDirWatcher.reload() }
  }

  Process {
    id: stayAwakeStateWriter
    onExited: function() {
      if (root.hasPendingStayAwakePersist) {
        var pending = root.pendingStayAwakePersist
        root.hasPendingStayAwakePersist = false
        root.persistStayAwake(pending)
        return
      }

      root.refreshStayAwakeState()
    }
  }

  FileView {
    id: stayAwakeStateDirWatcher
    path: root.stayAwakeStateDir
    watchChanges: true
    printErrors: false
    onFileChanged: root.refreshStayAwakeState()
  }

  Component.onCompleted: {
    logEvent("service-ready")
    refreshStayAwakeState()
  }

  IpcHandler {
    target: "idle"

    function status(): string {
      return root.statusJson()
    }

    function debug(): string {
      return root.statusJson()
    }

    function enable(): string {
      return root.setIdleEnabled(true)
    }

    function disable(): string {
      return root.setIdleEnabled(false)
    }

    function toggle(): string {
      return root.setIdleEnabled(!root.idleEnabled)
    }
  }
}
