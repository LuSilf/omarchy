function secondsFromConfig(value, fallback) {
  var n = Number(value)
  if (!isFinite(n) || n < 0) return fallback
  return Math.floor(n)
}

function timeoutsForPowerSource(config, onBattery, defaultScreensaver, defaultLock) {
  var idleConfig = config && typeof config === "object" && !Array.isArray(config) ? config : {}
  var sharedScreensaver = secondsFromConfig(idleConfig.screensaver, defaultScreensaver)
  var sharedLock = secondsFromConfig(idleConfig.lock, defaultLock)
  var batteryConfig = onBattery && idleConfig.battery && typeof idleConfig.battery === "object" && !Array.isArray(idleConfig.battery)
    ? idleConfig.battery : {}

  return {
    screensaver: secondsFromConfig(batteryConfig.screensaver, sharedScreensaver),
    lock: secondsFromConfig(batteryConfig.lock, sharedLock)
  }
}

function secondsUntil(timeout, elapsed) {
  var timeoutSeconds = Number(timeout)
  var elapsedSeconds = Number(elapsed)
  if (!isFinite(timeoutSeconds) || timeoutSeconds < 0) timeoutSeconds = 0
  if (!isFinite(elapsedSeconds) || elapsedSeconds < 0) elapsedSeconds = 0
  return Math.max(0, Math.ceil(timeoutSeconds - elapsedSeconds))
}

function idleTimerPlan(timeouts, elapsed) {
  var profile = timeouts && typeof timeouts === "object" ? timeouts : {}
  return {
    screensaverDelay: secondsUntil(profile.screensaver, elapsed),
    lockDelay: secondsUntil(profile.lock, elapsed)
  }
}

function powerChangeTimerPlan(timeouts, elapsed, screensaverStarted) {
  var profile = timeouts && typeof timeouts === "object" ? timeouts : {}
  return {
    screensaverDelay: screensaverStarted ? null : secondsUntil(profile.screensaver, elapsed),
    lockDelay: secondsFromConfig(profile.lock, 0)
  }
}

function eventParts(event, count) {
  try {
    if (event && event.parse) return event.parse(count)
  } catch (error) {
  }
  return String(event && event.data ? event.data : "").split(",")
}

function screensaverWindowsAfter(windows, address, visible) {
  var key = String(address || "")
  if (!key) {
    var current = windows || {}
    var existingCount = 0
    for (var currentKey in current) {
      if (current[currentKey]) existingCount++
    }
    return { windows: current, count: existingCount }
  }

  var next = {}
  var count = 0
  for (var existing in windows || {}) {
    if (existing !== key && windows[existing]) {
      next[existing] = true
      count++
    }
  }

  if (visible) {
    next[key] = true
    count++
  }

  return {
    windows: next,
    count: count
  }
}

if (typeof module !== "undefined") {
  module.exports = {
    secondsFromConfig: secondsFromConfig,
    timeoutsForPowerSource: timeoutsForPowerSource,
    idleTimerPlan: idleTimerPlan,
    powerChangeTimerPlan: powerChangeTimerPlan,
    eventParts: eventParts,
    screensaverWindowsAfter: screensaverWindowsAfter
  }
}
