#!/bin/bash

set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

helper="$ROOT/shell/plugins/panels/network/hidden_connection.py"
fake_gi="$SHELL_TEST_DIR/fixtures/network"
fake_nm_log=$(mktemp)
cancel_output=$(mktemp)
first_output=$(mktemp)
gate=$(mktemp)
stderr_log=$(mktemp)
rm -f "$gate"
trap 'rm -f "$fake_nm_log" "$cancel_output" "$first_output" "$gate" "$stderr_log"' EXIT

real_libnm_result=$(/usr/bin/python3 - "$helper" <<'PY'
import importlib.util
import os
import sys

spec = importlib.util.spec_from_file_location("hidden_connection", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
attempt = module.HiddenConnectionAttempt.__new__(module.HiddenConnectionAttempt)
attempt.request = {"ssid": "synthetic-test-only", "timeoutSeconds": 30}
attempt.passphrase = "synthetic-passphrase"
attempt.uid = os.getuid()
attempt.attempt_id = "00000000-0000-4000-8000-000000000001"
prepared = attempt.connection()
without_secrets = module.NM.SimpleConnection.new_from_dbus(
  prepared.to_dbus(module.NM.ConnectionSerializationFlags.NO_SECRETS)
)
promoted = attempt.promoted_connection(without_secrets)
prepared_connection = prepared.get_setting_connection()
prepared_security = prepared.get_setting_wireless_security()
promoted_connection = promoted.get_setting_connection()
promoted_security = promoted.get_setting_wireless_security()
promoted_owner = promoted.get_setting_by_name(module.NM.SETTING_USER_SETTING_NAME)
promotion_settings = attempt.promotion_settings(promoted).unpack()
valid = all((
  prepared.verify(),
  promoted.verify(),
  prepared_connection.get_property(module.NM.SETTING_CONNECTION_AUTOCONNECT) is False,
  prepared_connection.get_property(module.NM.SETTING_CONNECTION_PERMISSIONS) == [],
  prepared_security.get_psk_flags() == module.NM.SettingSecretFlags.NONE,
  promoted_connection.get_property(module.NM.SETTING_CONNECTION_AUTOCONNECT) is True,
  promoted_connection.get_property(module.NM.SETTING_CONNECTION_PERMISSIONS) == [],
  promoted_security.get_psk() == "synthetic-passphrase",
  promoted_security.get_psk_flags() == module.NM.SettingSecretFlags.NONE,
  promotion_settings["connection"]["uuid"] == attempt.attempt_id,
  bytes(promotion_settings["802-11-wireless"]["ssid"]) == b"synthetic-test-only",
  promotion_settings["802-11-wireless-security"]["psk"] == "synthetic-passphrase",
  not promoted_owner or not promoted_owner.get_data("omarchy.hidden-wifi.attempt"),
))
print("verified" if valid else "invalid")
PY
)
[[ $real_libnm_result == verified ]] || fail "hidden Wi-Fi helper builds prepared and promoted profiles accepted by installed libnm" "$real_libnm_result"
pass "hidden Wi-Fi helper builds prepared and promoted profiles accepted by installed libnm"

set +e
open_pipe_result=$(/usr/bin/python3 - "$helper" "$fake_gi" <<'PY'
import json
import os
import select
import subprocess
import sys

helper, fake_gi = sys.argv[1:]
environment = os.environ.copy()
environment.update(PYTHONPATH=fake_gi, FAKE_NM_SCENARIO="connected")
process = subprocess.Popen(
  ["/usr/bin/python3", helper],
  stdin=subprocess.PIPE,
  stdout=subprocess.PIPE,
  stderr=subprocess.PIPE,
  text=True,
  env=environment,
)
process.stdin.write(json.dumps({
  "ssid": "Pipe stays open",
  "passphrase": "not observable",
  "timeoutSeconds": 30,
}) + "\n")
process.stdin.flush()
readable, _, _ = select.select([process.stdout], [], [], 1)
if not readable:
  process.terminate()
  process.wait(timeout=2)
  raise SystemExit("helper waited for stdin EOF")
result = process.stdout.readline().strip()
process.stdin.close()
process.wait(timeout=2)
print(result)
PY
)
open_pipe_status=$?
set -e
[[ $open_pipe_status -eq 0 && $open_pipe_result == '{"code":"connected"}' ]] ||
  fail "hidden Wi-Fi helper handles one request line while stdin remains open" "$open_pipe_result"
pass "hidden Wi-Fi helper handles one request line while stdin remains open"

connected_result=$(printf '%s\n' '{"ssid":"Hidden Lab","passphrase":"correct horse battery staple","timeoutSeconds":30}' |
  PYTHONPATH="$fake_gi" FAKE_NM_SCENARIO=connected /usr/bin/python3 "$helper")
[[ $connected_result == '{"code":"connected"}' ]] || fail "hidden Wi-Fi helper connects through its JSON CLI" "$connected_result"
pass "hidden Wi-Fi helper connects through its JSON CLI"

collision_result=$(printf '%s\n' '{"ssid":"Existing Hidden","passphrase":"never used","timeoutSeconds":30}' |
  PYTHONPATH="$fake_gi" FAKE_NM_SCENARIO=profile_collision FAKE_NM_LOG="$fake_nm_log" /usr/bin/python3 "$helper")
[[ $collision_result == '{"code":"profile_collision"}' && ! -s $fake_nm_log ]] ||
  fail "hidden Wi-Fi helper leaves an existing byte-equal SSID profile untouched" "$collision_result"
pass "hidden Wi-Fi helper leaves an existing byte-equal SSID profile untouched"

enterprise_mentions=$(grep -icE '\beap\b|802[-_.]?1x|enterprise' "$helper" || true)
(( enterprise_mentions == 0 )) && grep -q 'SETTING_WIRELESS_SECURITY_KEY_MGMT, "wpa-psk"' "$helper" ||
  fail "hidden Wi-Fi helper builds only WPA-PSK profiles without any enterprise flow" "$enterprise_mentions"
pass "hidden Wi-Fi helper builds only WPA-PSK profiles without any enterprise flow"

: >"$fake_nm_log"
stale_result=$(printf '%s\n' '{"ssid":"Fresh Hidden","passphrase":"not observable","timeoutSeconds":30}' |
  PYTHONPATH="$fake_gi" FAKE_NM_SCENARIO=stale_recovery FAKE_NM_LOG="$fake_nm_log" /usr/bin/python3 "$helper")
stale_events=$(grep '"event":"stale-' "$fake_nm_log" || true)
expected_stale_events=$'{"event":"stale-deactivated","uuid":"stale-active"}\n{"event":"stale-deleted","uuid":"stale-active"}\n{"event":"stale-deleted","uuid":"stale-inactive"}'
[[ $stale_result == '{"code":"connected"}' && $stale_events == "$expected_stale_events" && $stale_events != *foreign-uid* ]] ||
  fail "hidden Wi-Fi helper recovers only current-user exact-owned volatile stale profiles" "$stale_events"
pass "hidden Wi-Fi helper ignores same-tag volatile profiles owned by another UID"

: >"$fake_nm_log"
printf '%s\n' '{"ssid":"Transactional Hidden","passphrase":"not observable","timeoutSeconds":30}' |
  PYTHONPATH="$fake_gi" FAKE_NM_SCENARIO=connected FAKE_NM_LOG="$fake_nm_log" /usr/bin/python3 "$helper" >/dev/null
expected_lifecycle=$'{"event":"prepared","persist":"volatile","hidden":true,"keyMgmt":"wpa-psk","pskFlags":0,"autoconnect":false,"permissions":0,"owned":true}\n{"event":"activated"}\n{"event":"promoted","toDisk":true,"id":"Transactional Hidden","autoconnect":true,"permissions":0,"owned":false,"pskRestored":true,"pskFlags":0,"versionId":41}'
actual_lifecycle=$(<"$fake_nm_log")
[[ $actual_lifecycle == "$expected_lifecycle" ]] ||
  fail "hidden Wi-Fi helper promotes a clone with restored secrets and optimistic version guard" "$actual_lifecycle"
pass "hidden Wi-Fi helper promotes only a confirmed exact-owned volatile profile"

: >"$fake_nm_log"
failed_result=$(printf '%s\n' '{"ssid":"Unavailable Hidden","passphrase":"wrong or unavailable","timeoutSeconds":30}' |
  PYTHONPATH="$fake_gi" FAKE_NM_SCENARIO=activation_failed FAKE_NM_LOG="$fake_nm_log" /usr/bin/python3 "$helper")
expected_cleanup=$'{"event":"deactivated"}\n{"event":"deleted","owned":true}'
[[ $failed_result == '{"code":"auth_or_unavailable"}' && $(tail -n 2 "$fake_nm_log") == "$expected_cleanup" ]] ||
  fail "hidden Wi-Fi helper cleans up its prepared profile after activation failure" "$failed_result"
pass "hidden Wi-Fi helper cleans up its prepared profile after activation failure"

: >"$fake_nm_log"
unowned_result=$(printf '%s\n' '{"ssid":"Ownership changed","passphrase":"not observable","timeoutSeconds":30}' |
  PYTHONPATH="$fake_gi" FAKE_NM_SCENARIO=activation_failed_unowned FAKE_NM_LOG="$fake_nm_log" /usr/bin/python3 "$helper")
[[ $unowned_result == '{"code":"auth_or_unavailable"}' && $(tail -n 1 "$fake_nm_log") == '{"event":"deactivated"}' ]] ||
  fail "hidden Wi-Fi helper never deletes a profile it no longer owns" "$unowned_result"
pass "hidden Wi-Fi helper never deletes a profile it no longer owns"

for invalid_owner_scenario in promotion_unowned promotion_nonvolatile; do
  : >"$fake_nm_log"
  invalid_owner_result=$(printf '%s\n' '{"ssid":"Ownership changed","passphrase":"not observable","timeoutSeconds":30}' |
    PYTHONPATH="$fake_gi" FAKE_NM_SCENARIO="$invalid_owner_scenario" FAKE_NM_LOG="$fake_nm_log" /usr/bin/python3 "$helper")
  invalid_promotions=$(grep -c '"event":"promoted"' "$fake_nm_log" || true)
  if [[ $invalid_owner_result != '{"code":"failed"}' || $(tail -n 1 "$fake_nm_log") != '{"event":"deactivated"}' ]] || (( invalid_promotions != 0 )); then
    fail "hidden Wi-Fi helper refuses promotion for $invalid_owner_scenario" "$invalid_owner_result"
  fi
done
pass "hidden Wi-Fi helper revalidates exact volatile ownership immediately before promotion"

for promotion_scenario in promotion_failed clone_throws serialization_throws update2_sync_throws; do
  : >"$fake_nm_log"
  promotion_failure_result=$(printf '%s\n' '{"ssid":"Promotion Failure","passphrase":"not observable","timeoutSeconds":30}' |
    PYTHONPATH="$fake_gi" FAKE_NM_SCENARIO="$promotion_scenario" FAKE_NM_LOG="$fake_nm_log" /usr/bin/python3 "$helper")
  [[ $promotion_failure_result == '{"code":"failed"}' && $(tail -n 2 "$fake_nm_log") == "$expected_cleanup" ]] ||
    fail "hidden Wi-Fi helper cleans up when $promotion_scenario fails" "$promotion_failure_result"
done
pass "hidden Wi-Fi helper cleans up after asynchronous and synchronous promotion failures"

bounded_request='{"ssid":"Bounded Hidden","passphrase":"not observable","timeoutSeconds":1}'

: >"$fake_nm_log"
stale_never_result=$(printf '%s\n' "$bounded_request" |
  PYTHONPATH="$fake_gi" FAKE_NM_SCENARIO=stale_recovery_callback_never FAKE_NM_LOG="$fake_nm_log" \
  timeout 2s /usr/bin/python3 "$helper")
[[ $stale_never_result == '{"code":"timeout"}' ]] ||
  fail "hidden Wi-Fi helper bounds stale-profile recovery from run start" "$stale_never_result"
pass "hidden Wi-Fi helper bounds stale-profile recovery from run start"

: >"$fake_nm_log"
activation_never_result=$(printf '%s\n' "$bounded_request" |
  PYTHONPATH="$fake_gi" FAKE_NM_SCENARIO=activation_callback_never FAKE_NM_LOG="$fake_nm_log" \
  timeout 2s /usr/bin/python3 "$helper")
[[ $activation_never_result == '{"code":"timeout"}' && $(tail -n 2 "$fake_nm_log") == "$expected_cleanup" ]] ||
  fail "hidden Wi-Fi helper reconciles an activation callback that never arrives" "$activation_never_result"
pass "hidden Wi-Fi helper reconciles an activation callback that never arrives"

for cleanup_scenario in cleanup_callback_never delete_callback_never; do
  : >"$fake_nm_log"
  cleanup_never_result=$(printf '%s\n' "$bounded_request" |
    PYTHONPATH="$fake_gi" FAKE_NM_SCENARIO="$cleanup_scenario" FAKE_NM_LOG="$fake_nm_log" \
    timeout 2s /usr/bin/python3 "$helper")
  [[ $cleanup_never_result == '{"code":"auth_or_unavailable"}' ]] ||
    fail "hidden Wi-Fi helper bounds $cleanup_scenario" "$cleanup_never_result"
done
pass "hidden Wi-Fi helper bounds missing deactivation and deletion callbacks"

: >"$fake_nm_log"
promotion_committed_result=$(printf '%s\n' "$bounded_request" |
  PYTHONPATH="$fake_gi" FAKE_NM_SCENARIO=promotion_callback_never_committed FAKE_NM_LOG="$fake_nm_log" \
  timeout 2s /usr/bin/python3 "$helper")
[[ $promotion_committed_result == '{"code":"connected"}' ]] ||
  fail "hidden Wi-Fi helper recognizes a committed profile when promotion callback never arrives" "$promotion_committed_result"

: >"$fake_nm_log"
promotion_volatile_result=$(printf '%s\n' "$bounded_request" |
  PYTHONPATH="$fake_gi" FAKE_NM_SCENARIO=promotion_callback_never_volatile FAKE_NM_LOG="$fake_nm_log" \
  timeout 2s /usr/bin/python3 "$helper")
[[ $promotion_volatile_result == '{"code":"failed"}' && $(tail -n 2 "$fake_nm_log") == "$expected_cleanup" ]] ||
  fail "hidden Wi-Fi helper cleans an owned volatile profile when promotion callback never arrives" "$promotion_volatile_result"

: >"$fake_nm_log"
promotion_external_result=$(printf '%s\n' "$bounded_request" |
  PYTHONPATH="$fake_gi" FAKE_NM_SCENARIO=promotion_callback_never_external FAKE_NM_LOG="$fake_nm_log" \
  timeout 2s /usr/bin/python3 "$helper")
promotion_external_cleanup=$(grep -E '"event":"(deactivated|deleted)"' "$fake_nm_log" || true)
[[ $promotion_external_result == '{"code":"failed"}' && -z $promotion_external_cleanup ]] ||
  fail "hidden Wi-Fi helper does not delete ambiguous state after a missing promotion callback" "$promotion_external_cleanup"
pass "hidden Wi-Fi helper reconciles missing promotion callbacks without deleting external state"

: >"$fake_nm_log"
timeout_result=$(printf '%s\n' '{"ssid":"Slow Hidden","passphrase":"not observable","timeoutSeconds":1}' |
  PYTHONPATH="$fake_gi" FAKE_NM_SCENARIO=delayed_activation_timeout_reconcile FAKE_NM_LOG="$fake_nm_log" /usr/bin/python3 "$helper")
[[ $timeout_result == '{"code":"timeout"}' && $(tail -n 2 "$fake_nm_log") == "$expected_cleanup" ]] ||
  fail "hidden Wi-Fi helper reconciles delayed activation before timeout cleanup" "$timeout_result"
pass "hidden Wi-Fi helper waits for delayed activation callback before timeout cleanup"

: >"$fake_nm_log"
PYTHONPATH="$fake_gi" FAKE_NM_SCENARIO=delayed_activation_cancel_reconcile FAKE_NM_LOG="$fake_nm_log" \
  /usr/bin/python3 "$helper" >"$cancel_output" \
  <<<'{"ssid":"Cancelled Hidden","passphrase":"not observable","timeoutSeconds":30}' &
cancel_pid=$!
for _ in {1..40}; do
  grep -q '"event":"prepared"' "$fake_nm_log" && break
  sleep 0.05
done
grep -q '"event":"prepared"' "$fake_nm_log" || fail "hidden Wi-Fi helper starts the cancellation fixture"
kill -TERM "$cancel_pid"
wait "$cancel_pid"
cancel_result=$(<"$cancel_output")
[[ $cancel_result == '{"code":"cancelled"}' && $(tail -n 2 "$fake_nm_log") == "$expected_cleanup" ]] ||
  fail "hidden Wi-Fi helper reconciles delayed activation before cancellation cleanup" "$cancel_result"
pass "hidden Wi-Fi helper waits for delayed activation callback before cancellation cleanup"

state_transition_result=$(printf '%s\n' '{"ssid":"Fast Hidden","passphrase":"not observable","timeoutSeconds":30}' |
  PYTHONPATH="$fake_gi" FAKE_NM_SCENARIO=state_transition_during_subscribe /usr/bin/python3 "$helper")
[[ $state_transition_result == '{"code":"connected"}' ]] ||
  fail "hidden Wi-Fi helper observes activation transitioning during subscription" "$state_transition_result"
pass "hidden Wi-Fi helper subscribes before first active-state observation"

PYTHONPATH="$fake_gi" FAKE_NM_SCENARIO=delayed_activation_gate FAKE_NM_GATE="$gate" \
  /usr/bin/python3 "$helper" >"$first_output" \
  <<<'{"ssid":"First Hidden","passphrase":"not observable","timeoutSeconds":30}' &
first_pid=$!
sleep 0.1
if pgrep -P "$first_pid" >/dev/null; then
  kill -TERM "$first_pid"
  touch "$gate"
  wait "$first_pid"
  fail "hidden Wi-Fi helper runs without child processes"
fi
second_result=$(printf '%s\n' '{"ssid":"Second Hidden","passphrase":"not observable","timeoutSeconds":30}' |
  PYTHONPATH="$fake_gi" FAKE_NM_SCENARIO=connected /usr/bin/python3 "$helper")
[[ $second_result == '{"code":"failed"}' ]] || fail "hidden Wi-Fi helper rejects a concurrent lifecycle" "$second_result"
touch "$gate"
wait "$first_pid"
[[ $(<"$first_output") == '{"code":"connected"}' ]] || fail "hidden Wi-Fi helper keeps the lifecycle lock until completion" "$(<"$first_output")"
pass "hidden Wi-Fi helper serializes the whole per-user lifecycle without child processes"

invalid_result=$(printf '%s\n' '{"ssid":"private-input","passphrase":false}' |
  PYTHONPATH="$fake_gi" /usr/bin/python3 "$helper" 2>"$stderr_log")
[[ $invalid_result == '{"code":"failed"}' && ! -s $stderr_log ]] ||
  fail "hidden Wi-Fi helper emits only stable stdout results" "$invalid_result"
pass "hidden Wi-Fi helper emits stable stdout without raw errors or inputs"

run_node_test <<'JS'
const fs = require('fs')
const network = requireFromRoot('shell/plugins/panels/network/Model.js')
const panelSource = fs.readFileSync(root + '/shell/plugins/panels/network/Panel.qml', 'utf8')

assert(/IpcHandler[\s\S]*?function toggleNetwork\(\) \{ root\.toggleNetwork\(\) \}/.test(panelSource), 'network exposes the Wi-Fi radio toggle over IPC')
assert(/manageIpc: false/.test(panelSource), 'network owns its IPC handler so it can extend the target methods')

// Opening from the bar must call open() and nothing else. open() runs
// refresh(true), which defers the PHY scan; a second bare refresh() defaults
// scanWifi to false, sets scannerEnabled synchronously, and stalls the open on
// NetworkManager's access-point flood.
const barPress = panelSource.match(/onPressed: function\(b\) \{[\s\S]*?\n {4}\}/)
assert(barPress, 'network bar button has an onPressed handler')
const barPressCode = barPress[0].replace(/\/\/.*$/gm, '')
assert(!/refresh\(/.test(barPressCode), 'network bar click opens the panel without a second refresh that would undo the deferred scan')

// A closed panel has no nearby-network list to fill. Quickshell's scanner
// re-arms RequestScan on its own timer, and every sweep takes the radio off
// the operating channel, so a scanner left enabled behind a closed panel keeps
// degrading the connection it is scanning from.
const refreshFn = panelSource.match(/function refresh\(scanWifi\)[\s\S]*?\n {2}\}/)
assert(refreshFn, 'network has a refresh() function')
assert(/if \(opened && wifiDevice\)/.test(refreshFn[0]), 'network only touches the scanner from refresh() while its panel is open')

// The 100ms deferral can outlive the panel: closing inside the window would
// otherwise re-enable scanning from a timer nobody is watching.
const scanRestart = panelSource.match(/id: scanRestart[\s\S]*?onTriggered: \{[\s\S]*?\n {4}\}/)
assert(scanRestart, 'network has the deferred scan restart timer')
assert(/root\.opened/.test(scanRestart[0]), 'network re-checks the panel before the deferred restart re-enables scanning')
assert(/scanRestart\.stop\(\)/.test(panelSource), 'network cancels a pending scan restart when the panel closes')

// scannerEnabled lives on a shared WifiDevice with no reference counting, so
// the panel has to own what it enabled. Run the helper's own JavaScript against
// stand-in devices: the two invariants it carries are that a closed panel never
// takes a device, and that adopting a new one releases the previous.
const scannerHelper = panelSource.match(/function setScannerEnabled\(enabled\) \{[\s\S]*?\n {2}\}/)
assert(scannerHelper, 'network has a scanner ownership helper')

var opened = false
var wifiDevice = { scannerEnabled: false }
var scannerDevice = null
eval(scannerHelper[0])

setScannerEnabled(true)
assert(
  scannerDevice === null && wifiDevice.scannerEnabled === false,
  'network does not let a closed panel claim or enable a scanner device'
)

var previousScannerDevice = { scannerEnabled: true }
var replacementScannerDevice = { scannerEnabled: false }
opened = true
scannerDevice = previousScannerDevice
wifiDevice = replacementScannerDevice
setScannerEnabled(true)
assert(
  previousScannerDevice.scannerEnabled === false &&
    scannerDevice === replacementScannerDevice &&
    replacementScannerDevice.scannerEnabled === true,
  'network releases the previous scanner device before enabling its replacement'
)

// Destruction is the case a guard-only fix misses: the widget dies with the
// panel still open, as a bar reload does, and nothing else would release it.
assert(
  /Component\.onDestruction[\s\S]{0,420}scannerDevice\.scannerEnabled = false/.test(panelSource),
  'network releases the scanner it owns when the widget is destroyed'
)
assert(!/wifiDevice\.scannerEnabled\s*=/.test(panelSource), 'network writes scanner state through its owned device reference rather than the moving wifiDevice reference')

// A row is a primitive snapshot that can outlive its WifiNetwork, and
// disconnect() falls back to the live connection when handed null, so row
// activation must go through the guarded disconnectRow().
assert(
  /function disconnectRow\(ssid\) \{\s*var network = networkForSsid\(ssid\)\s*if \(network\) disconnect\(network\)/.test(panelSource),
  'network guards row disconnects so a stale row cannot drop an unrelated connection'
)
assert(!/disconnect\(\s*(root\.)?networkForSsid\(/.test(panelSource), 'network never passes an unguarded networkForSsid() lookup to disconnect()')

assertDeepEqual(
  network.parseNetworkStatus('wifi\tCafe WiFi\t78\t5200\n'),
  { kind: 'wifi', label: 'Cafe WiFi', signalStrength: 78, frequency: '5200' },
  'network parses bar status'
)
assertEqual(network.connectionIcon('wifi', 80), network.wifiIconFor(80), 'network maps wifi icon from signal')
assertEqual(network.formatHeaderSpeed('1000'), '1gbit', 'network formats gigabit speed')
assertEqual(network.formatHeaderSpeed('2500'), '2.5gbit', 'network formats fractional gigabit speed')
assertEqual(network.formatHeaderFreq('2462'), '2.4ghz', 'network formats 2.4GHz wifi band')
assertEqual(network.formatHeaderFreq('5200'), '5ghz', 'network formats 5GHz wifi band')
assertEqual(network.formatHeaderFreq('6455.0'), '6ghz', 'network formats 6GHz wifi band')
assertEqual(network.formatHeaderFreq('18300'), '18.3ghz', 'network falls back to exact GHz for unknown bands')
assertEqual(network.headerDetail({ type: 'ethernet', speed: '100' }), '100mbit', 'network header uses ethernet speed')

assertDeepEqual(
  network.parseKeyValue('iface\twlan0\nrx_bytes\t100\ntx_bytes\t50\n'),
  { iface: 'wlan0', rx_bytes: '100', tx_bytes: '50' },
  'network parses detail key values'
)
assertEqual(network.decodeIwSsid('Cafe\\xe2\\x80\\x99'), 'Cafe’', 'network decodes UTF-8 SSID bytes')
assertEqual(network.decodeIwSsid('Smile \\xf0\\x9f\\x98\\x80'), 'Smile 😀', 'network decodes emoji SSID bytes')
assertEqual(network.decodeIwSsid('\\x20Cafe\\x20'), ' Cafe ', 'network preserves edge spaces in SSIDs')
assertEqual(network.decodeIwSsid('slash\\x5cname'), 'slash\\name', 'network decodes SSID backslashes once')
assertEqual(network.decodeIwSsid('invalid\\xff'), 'invalid\\xff', 'network preserves invalid UTF-8 escapes')
assertEqual(network.decodeIwSsid('already 😀'), 'already 😀', 'network safely preserves unexpected non-BMP input')
assertDeepEqual(
  network.parseKeyValue('ssid\tline\\x0abreak\\x09tab\\x00nul\nsignal_dbm\t-40\n'),
  { ssid: 'line\\x0abreak\\x09tab\\x00nul', signal_dbm: '-40' },
  'network leaves control-byte escapes safe for single-line display'
)
assertDeepEqual(
  network.throughputState({ prevIface: '', prevSampleTime: 0 }, { iface: 'wlan0', rx_bytes: '100', tx_bytes: '50' }, 10),
  { prevIface: 'wlan0', prevRxBytes: 100, prevTxBytes: 50, prevSampleTime: 10, downloadRate: 0, uploadRate: 0 },
  'network seeds throughput state on first sample'
)
assertDeepEqual(
  network.throughputState({ prevIface: 'wlan0', prevRxBytes: 100, prevTxBytes: 50, prevSampleTime: 10 }, { iface: 'wlan0', rx_bytes: '300', tx_bytes: '90' }, 12),
  { prevIface: 'wlan0', prevRxBytes: 300, prevTxBytes: 90, prevSampleTime: 12, downloadRate: 100, uploadRate: 20 },
  'network computes throughput deltas'
)

let ping = network.pingLatencyState(
  { pingIface: '', routerPingSamples: [], internetPingSamples: [] },
  { iface: 'wlan0', router_ping_ms: '2.0', internet_ping_ms: '20.0' },
  4
)
assertDeepEqual(
  ping,
  { pingIface: 'wlan0', routerPingSamples: [2], internetPingSamples: [20], routerPingLatency: 2, internetPingLatency: 20, internetPingPacketLoss: 0 },
  'network seeds ping latency samples'
)

ping = network.pingLatencyState(ping, { iface: 'wlan0', router_ping_ms: '4.0', internet_ping_ms: '' }, 4)
assertDeepEqual(
  ping,
  { pingIface: 'wlan0', routerPingSamples: [2, 4], internetPingSamples: [20, null], routerPingLatency: 3, internetPingLatency: 20, internetPingPacketLoss: 50 },
  'network averages recent successful ping samples'
)

assertDeepEqual(
  network.pingLatencyState(ping, { iface: 'eth0', router_ping_ms: '1.5', internet_ping_ms: '10.0' }, 4),
  { pingIface: 'eth0', routerPingSamples: [1.5], internetPingSamples: [10], routerPingLatency: 1.5, internetPingLatency: 10, internetPingPacketLoss: 0 },
  'network resets ping samples when interface changes'
)

assertDeepEqual(
  network.pingLatencyState(ping, { iface: 'wlan0', internet_ping_ms: '22.0' }, 4),
  { pingIface: 'wlan0', routerPingSamples: [], internetPingSamples: [20, null, 22], routerPingLatency: -1, internetPingLatency: 21, internetPingPacketLoss: 33 },
  'network clears ping samples when a target is unavailable'
)

assertEqual(network.formatBytes(1536), '1.5 KB', 'network formats bytes')
assertEqual(network.formatRate(1536), '1.5 KB/s', 'network formats rates')
assertEqual(network.formatPingLatency('2.54'), '2.5 ms', 'network formats low ping with precision')
assertEqual(network.formatPingLatency('25.4'), '25 ms', 'network formats ping')
assertEqual(network.formatPingLatency(''), 'Timeout', 'network formats missing ping as timeout')
assertEqual(network.formatPingLatency(-1, false), '--', 'network holds the ping row before the first sample')
assertEqual(network.formatPingLatency('25.4', true), '25 ms', 'network formats ping once samples exist')
assertEqual(network.formatPingLatency('', true), 'Timeout', 'network still reports a timeout among real samples')
assertEqual(network.formatPacketLoss(2), '2%', 'network formats packet loss')
assertEqual(network.formatPacketLoss(0), '0%', 'network formats zero packet loss')
assertEqual(network.formatPacketLoss(0, false), '--', 'network holds the packet loss row before the first sample')
assertEqual(network.formatPacketLoss(0, true), '0%', 'network reports zero loss once samples exist')

const rows = network.sortWifiRows([
  { ssid: 'Open', connected: false, known: false, signal: 95 },
  { ssid: 'Known', connected: false, known: true, signal: 10 },
  { ssid: 'Connected', connected: true, known: true, signal: 20 }
])
assertDeepEqual(rows.map(row => row.ssid), ['Connected', 'Known', 'Open'], 'network sorts wifi rows by connection and known state')
assertEqual(network.wifiSectionTitle(rows, 0), 'KNOWN NETWORKS', 'network labels known wifi section')
assertEqual(network.wifiSectionTitle(rows, 2), 'OTHER NETWORKS', 'network labels other wifi section')

assertDeepEqual(
  network.wifiSelectionAfterMove(1, false, 2, 1),
  { target: 'footer', rowIndex: -1 },
  'network moves down from the final scan row to the hidden-network footer'
)
assertDeepEqual(
  network.wifiSelectionAfterMove(-1, true, 5, 1),
  { target: 'footer', rowIndex: -1 },
  'network keeps footer selection stable when scan rows are added'
)
assertDeepEqual(
  network.wifiSelectionAfterMove(-1, true, 3, -1),
  { target: 'row', rowIndex: 2 },
  'network moves up from the footer to the current final scan row'
)
assertDeepEqual(
  network.wifiSelectionAfterMove(-1, true, 0, -1),
  { target: 'dns', rowIndex: -1 },
  'network moves up from an empty Wi-Fi list to DNS'
)
assertDeepEqual(
  network.wifiSelectionAfterMove(-1, false, 0, 1),
  { target: 'footer', rowIndex: -1 },
  'network makes the hidden-network action reachable when no scan rows exist'
)

const wifiRow = network.wifiRow({ connected: true, known: true, name: 'Home', signalStrength: 0.8, security: 1 })
assertDeepEqual(
  wifiRow,
  { connected: true, known: true, ssid: 'Home', signal: 80, security: 1 },
  'network projects wifi rows with primitives so delegates never hold the live WifiNetwork object'
)
assertDeepEqual(
  Object.keys(wifiRow).sort(),
  ['connected', 'known', 'security', 'signal', 'ssid'],
  'network wifi rows project exactly the primitive fields, so each delegate stores no live QObject'
)

assert(!('hiddenPskConnectScript' in network), 'network no longer exports the legacy hidden-network shell script')
assert(!('hiddenPskFailureReason' in network), 'network no longer parses localized nmcli failures')
assert(/function openHiddenNetworkPrompt\(\)/.test(panelSource), 'network exposes an explicit hidden-network prompt')
assert(/function submitHiddenNetwork\(\)/.test(panelSource), 'network submits hidden-network credentials through a dedicated flow')
assert(/Connect hidden network…/.test(panelSource), 'network renders a separate hidden-network action')
assert(/placeholderText: "SSID"/.test(panelSource), 'network asks for a hidden network SSID')
assert(
  /id: hiddenConnectButton[\s\S]{0,600}enabled:[^\n]*hiddenNetworkSsid\.length > 0[^\n]*hiddenNetworkPassword\.length > 0/.test(panelSource),
  'network keeps hidden Connect disabled until both SSID and passphrase are filled'
)
const hiddenFormSource = panelSource.match(/id: hiddenSsidField[\s\S]*?text: "Cancel"/)
assert(hiddenFormSource && !/eap|802[-_.]?1x|enterprise/i.test(hiddenFormSource[0]), 'network keeps the hidden form free of enterprise fields')
assert(
  /hiddenConnectionHelperPath:[\s\S]{0,180}Qt\.resolvedUrl\("hidden_connection\.py"\)/.test(panelSource),
  'network resolves the hidden-network helper beside the loaded panel so plugin clones remain self-contained'
)
const hiddenProcessSource = panelSource.match(/Process \{\s*id: hiddenConnect[\s\S]*?function completeIfReady\(\)/)
assert(hiddenProcessSource, 'network declares a dedicated hidden-network helper process')
assert(
  /command: \["\/usr\/bin\/python3", root\.hiddenConnectionHelperPath\][\s\S]*?stdinEnabled: true/.test(hiddenProcessSource[0]),
  'hidden-network process runs only the adjacent helper without credentials in argv'
)
assert(/JSON\.stringify\(\{[\s\S]*?ssid: hiddenNetworkSsid,[\s\S]*?passphrase: hiddenNetworkPassword/.test(panelSource), 'network serializes SSID and passphrase into one stdin request')
assert(/write\(pendingRequest \+ "\\n"\)/.test(panelSource), 'network writes exactly one newline-delimited helper request')
assert(/stdout: StdioCollector/.test(hiddenProcessSource[0]) && !/stderr: StdioCollector/.test(hiddenProcessSource[0]), 'hidden-network process consumes stable stdout results without displaying raw stderr')
assertDeepEqual(network.hiddenConnectionResult('profile_collision', false), { state: 'failed', message: 'Existing network profile needs manual management', focus: 'ssid' }, 'network maps profile collisions to manual management')
assertDeepEqual(network.hiddenConnectionResult('auth_or_unavailable', false), { state: 'failed', message: 'Wrong password or network unavailable', focus: 'password' }, 'network maps authentication and availability failures neutrally')
assertDeepEqual(network.hiddenConnectionResult('timeout', false), { state: 'failed', message: 'Connection timed out', focus: 'password' }, 'network maps helper timeout without raw diagnostics')
assertDeepEqual(network.hiddenConnectionResult('failed', false), { state: 'failed', message: 'Connection failed', focus: 'password' }, 'network maps unclassified helper failure neutrally')
assertDeepEqual(network.hiddenConnectionResult('connected', true), { state: 'connected', message: '', focus: '' }, 'network preserves a connection committed while cancellation races with success')
assertDeepEqual(network.hiddenConnectionResult('cancelled', true), { state: 'cancelled', message: '', focus: '' }, 'network keeps expected cancellation silent')
assert(/onStreamFinished:[\s\S]{0,180}outputReady/.test(panelSource) && /exitReady/.test(panelSource), 'network declares output and exit as the normal helper completion barrier')
assert(/attemptSerial/.test(panelSource) && /activeSerial/.test(panelSource) && /userCancelled/.test(panelSource), 'network tags attempts and distinguishes expected cancellation from stale exits')
assert(/readonly property bool hiddenWifiFlowActive/.test(panelSource), 'network exposes one hidden-flow mutation guard')
assert(/function runNetworkAction[\s\S]{0,180}hiddenWifiFlowActive/.test(panelSource), 'ordinary row mutations reject while the hidden flow owns Wi-Fi')
assert(/function openPasswordPrompt[\s\S]{0,160}hiddenWifiFlowActive/.test(panelSource), 'ordinary password prompts reject while the hidden flow owns Wi-Fi')
assert(/function openHiddenNetworkPrompt[\s\S]{0,120}wifiMutationBusy[\s\S]{0,180}cancelPasswordPrompt/.test(panelSource), 'opening the hidden prompt rejects ordinary mutations and closes an idle ordinary prompt')
assert(/function submitHiddenNetwork[\s\S]{0,220}actionKind !== ""/.test(panelSource), 'hidden submit rejects while an ordinary row mutation owns Wi-Fi')
assert(/function toggleNetwork\(\)[\s\S]{0,100}wifiMutationBusy/.test(panelSource), 'Wi-Fi radio toggles reject while another Wi-Fi mutation owns the panel')
assert(/function setBand\(band\)[\s\S]{0,120}wifiMutationBusy/.test(panelSource), 'Wi-Fi band changes reject while another Wi-Fi mutation owns the panel')
assert(/hiddenCancelButton\.forceActiveFocus\(\)/.test(panelSource), 'hidden submit explicitly hands focus to enabled Cancel')
assert(/onHiddenNetworkPromptOpenChanged[\s\S]{0,220}Qt\.callLater[\s\S]{0,120}keyCatcher\.forceActiveFocus/.test(panelSource), 'closing the hidden prompt schedules panel-key focus restoration while open')
assert(/KeyNavigation\.tab: hiddenPasswordField/.test(panelSource), 'hidden SSID declares passphrase as its next focus target')
assert(/KeyNavigation\.tab: hiddenConnectButton/.test(panelSource), 'hidden passphrase declares Connect as its next focus target')
assert(/KeyNavigation\.tab: hiddenCancelButton/.test(panelSource), 'hidden Connect declares Cancel as its next focus target')
assert(/text: "Cancel"[\s\S]{0,420}enabled: root\.hiddenNetworkPromptOpen/.test(panelSource), 'hidden-network Cancel remains enabled while connecting')
assert(/property bool hiddenFooterSelected/.test(panelSource), 'network gives the hidden-network footer identity independent of scan row count')
assert(!/selectedIndex === (root\.)?wifiNetworks\.length/.test(panelSource), 'network does not encode footer identity as the changing scan-row count')
assert(/else \{  \/\/ wifi\s*root\.selectByDelta\(dy\)/.test(panelSource), 'network routes footer movement through stable Wi-Fi selection semantics')
assert(!/footer: Button \{[\s\S]{0,300}bordered: true/.test(panelSource), 'hidden-network footer stays borderless while idle')
assert(/id: hiddenStartWatchdog[\s\S]{0,80}interval: 5000/.test(panelSource) && /onStarted:[\s\S]{0,180}hiddenStartWatchdog\.stop\(\)/.test(panelSource), 'network keeps the helper startup watchdog at five seconds')
assert(/id: hiddenSettleWatchdog[\s\S]{0,80}interval: 20000/.test(panelSource), 'network gives cancellation settlement enough time for promotion reconciliation and cleanup')
assert(/id: hiddenConnectLoader/.test(panelSource), 'network isolates watchdog-recovered process callbacks from later attempts')
assert(/Component\.onDestruction:[\s\S]{0,320}cancelHiddenNetworkAttempt/.test(panelSource), 'network makes a best-effort cancellation request when its panel instance is destroyed')

const reasons = { NoSecrets: 1, WifiAuthTimeout: 2, WifiNetworkLost: 3, WifiClientDisconnected: 4, WifiClientFailed: 5 }
assertEqual(network.networkFailureReason(1, reasons), 'Passphrase required', 'network maps missing passphrase failures')
assertEqual(network.networkFailureReason(2, reasons), 'Wrong password', 'network maps auth timeout failures')
assertEqual(network.networkFailureReason(99, reasons), 'Failed to connect', 'network maps unknown failures')

assertEqual(network.shouldRepromptPassphrase(reasons.NoSecrets, false, reasons), true, 'network reprompts when secrets are missing')
assertEqual(network.shouldRepromptPassphrase(reasons.WifiAuthTimeout, true, reasons), true, 'network reprompts a protected network after a wrong password')
assertEqual(network.shouldRepromptPassphrase(reasons.WifiAuthTimeout, false, reasons), false, 'network does not reprompt an open network on auth timeout')
assertEqual(network.shouldRepromptPassphrase(reasons.WifiClientFailed, true, reasons), false, 'network does not reprompt on generic connection failures')


assertEqual(network.bandLabel('2.4'), '2.4ghz', 'network labels the 2.4GHz band')
assertEqual(network.bandLabel('6'), '6ghz', 'network labels the 6GHz band')
assertEqual(network.bandLabel('auto'), 'Auto', 'network labels the automatic band choice')

assertEqual(network.bandSectionTitle('auto', '2.4'), 'WI-FI BAND: 2.4GHZ', 'network names the live band in the header under automatic')
assertEqual(network.bandSectionTitle('auto', ''), 'WI-FI BAND', 'network omits an unknown band from the header')
assertEqual(network.bandSectionTitle('5', '5'), 'WI-FI BAND', 'network drops the header band once the pills are showing')
assertEqual(network.bandSectionTitle('5', '2.4'), 'WI-FI BAND', 'network keeps a plain header while a pin is settling')

assertDeepEqual(
  network.parseBandStatus('band\t5\navailable\t2.4 5 6\nselected\tauto\n'),
  { band: '5', selected: 'auto', available: ['2.4', '5', '6'] },
  'network parses band status'
)
assertDeepEqual(
  network.parseBandStatus(''),
  { band: '', selected: 'auto', available: [] },
  'network parses empty band status without a wifi connection'
)



assertEqual(network.headerDetail({ type: 'wifi', freq: '5745' }), '', 'network keeps wifi band state out of the hero')
assertEqual(network.headerDetail({ type: 'ethernet', speed: '100' }), '100mbit', 'network keeps ethernet speed in the hero')
JS
