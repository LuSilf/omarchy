import fcntl
import json
import os
import signal
import stat
import sys
import tempfile
import uuid

termination_requested = False
active_attempt = None


def request_termination(_signum, _frame):
  global termination_requested
  termination_requested = True
  if active_attempt:
    GLib.idle_add(active_attempt.cancel)


signal.signal(signal.SIGTERM, request_termination)

import gi

gi.require_version("NM", "1.0")
from gi.repository import GLib, NM


OWNER_KEY = "omarchy.hidden-wifi.attempt"
RECONCILIATION_TIMEOUT_SECONDS = 5
CLEANUP_TIMEOUT_SECONDS = 5
PROMOTION_TIMEOUT_SECONDS = 10


class HiddenConnectionAttempt:
  def __init__(self, request):
    self.request = request
    self.passphrase = self.request.pop("passphrase")
    self.loop = GLib.MainLoop()
    self.client = NM.Client.new(None)
    self.remote = None
    self.active = None
    self.finished = False
    self.ending = False
    self.committing = False
    self.awaiting_activation = False
    self.terminal_code = None
    self.cleanup_code = None
    self.timeout_source = 0
    self.reconciliation_source = 0
    self.cleanup_source = 0
    self.promotion_source = 0
    self.uid = os.getuid()
    self.attempt_id = str(uuid.uuid4())

  def owner_marker(self, attempt_id):
    return str(self.uid) + ":" + attempt_id

  def connection(self):
    connection = NM.SimpleConnection.new()

    connection_setting = NM.SettingConnection.new()
    connection_setting.set_property(NM.SETTING_CONNECTION_ID, "Omarchy hidden Wi-Fi " + self.attempt_id)
    connection_setting.set_property(NM.SETTING_CONNECTION_UUID, self.attempt_id)
    connection_setting.set_property(NM.SETTING_CONNECTION_TYPE, NM.SETTING_WIRELESS_SETTING_NAME)
    connection_setting.set_property(NM.SETTING_CONNECTION_AUTOCONNECT, False)
    connection_setting.set_property(NM.SETTING_CONNECTION_PERMISSIONS, [])
    connection.add_setting(connection_setting)

    wireless = NM.SettingWireless.new()
    wireless.set_property(NM.SETTING_WIRELESS_SSID, GLib.Bytes.new(self.request["ssid"].encode("utf-8")))
    wireless.set_property(NM.SETTING_WIRELESS_HIDDEN, True)
    wireless.set_property(NM.SETTING_WIRELESS_MODE, "infrastructure")
    connection.add_setting(wireless)

    security = NM.SettingWirelessSecurity.new()
    security.set_property(NM.SETTING_WIRELESS_SECURITY_KEY_MGMT, "wpa-psk")
    security.set_property(NM.SETTING_WIRELESS_SECURITY_PSK, self.passphrase)
    security.set_secret_flags(NM.SETTING_WIRELESS_SECURITY_PSK, NM.SettingSecretFlags.NONE)
    connection.add_setting(security)

    owner = NM.SettingUser.new()
    owner.set_data(OWNER_KEY, self.owner_marker(self.attempt_id))
    connection.add_setting(owner)
    return connection

  def promoted_connection(self, remote):
    promoted = NM.SimpleConnection.new_clone(remote)
    connection = promoted.get_setting_connection()
    connection.set_property(NM.SETTING_CONNECTION_ID, self.request["ssid"])
    connection.set_property(NM.SETTING_CONNECTION_AUTOCONNECT, True)
    connection.set_property(NM.SETTING_CONNECTION_PERMISSIONS, [])

    security = promoted.get_setting_wireless_security()
    if not security:
      raise ValueError("missing wireless security setting")
    security.set_property(NM.SETTING_WIRELESS_SECURITY_PSK, self.passphrase)
    security.set_secret_flags(NM.SETTING_WIRELESS_SECURITY_PSK, NM.SettingSecretFlags.NONE)

    owner = promoted.get_setting_by_name(NM.SETTING_USER_SETTING_NAME)
    if owner:
      owner.set_data(OWNER_KEY, None)
    return promoted

  def promotion_settings(self, promoted):
    return promoted.to_dbus(NM.ConnectionSerializationFlags.ALL)

  def is_owned_volatile(self, connection, attempt_id=None):
    if not connection:
      return False
    try:
      expected = attempt_id or connection.get_uuid()
      if not expected or connection.get_uuid() != expected:
        return False
      owner = connection.get_setting_by_name(NM.SETTING_USER_SETTING_NAME)
      if not owner or owner.get_data(OWNER_KEY) != self.owner_marker(expected):
        return False
      return bool(connection.get_flags() & NM.SettingsConnectionFlags.VOLATILE)
    except Exception:
      return False

  def is_clearly_committed(self, connection):
    if not connection:
      return False
    try:
      if connection.get_uuid() != self.attempt_id:
        return False
      if connection.get_flags() & NM.SettingsConnectionFlags.VOLATILE:
        return False
      owner = connection.get_setting_by_name(NM.SETTING_USER_SETTING_NAME)
      if owner and owner.get_data(OWNER_KEY) is not None:
        return False
      setting = connection.get_setting_connection()
      return (
        setting.get_property(NM.SETTING_CONNECTION_ID) == self.request["ssid"]
        and setting.get_property(NM.SETTING_CONNECTION_AUTOCONNECT) is True
      )
    except Exception:
      return False

  def stop_timer(self, attribute):
    source = getattr(self, attribute)
    if source:
      GLib.source_remove(source)
      setattr(self, attribute, 0)

  def run(self):
    self.timeout_source = GLib.timeout_add_seconds(
      self.request["timeoutSeconds"], self.on_timeout
    )
    try:
      active_by_uuid = {
        active.get_connection().get_uuid(): active
        for active in self.client.get_active_connections()
        if active.get_connection() and active.get_connection().get_uuid()
      }
      self.stale_profiles = [
        (connection, active_by_uuid.get(connection.get_uuid()))
        for connection in self.client.get_connections()
        if self.is_owned_volatile(connection)
      ]
      self.recover_next_stale()
    except Exception:
      self.finish("failed")
    if not self.finished:
      self.loop.run()

  def recover_next_stale(self):
    if self.finished or self.ending or self.terminal_code:
      return
    if not self.stale_profiles:
      self.start_attempt()
      return
    connection, active = self.stale_profiles.pop(0)
    if not self.is_owned_volatile(connection):
      self.recover_next_stale()
      return
    if active:
      try:
        self.client.deactivate_connection_async(
          active,
          None,
          lambda client, result: self.on_stale_deactivated(client, result, connection),
        )
      except Exception:
        self.delete_stale(connection)
    else:
      self.delete_stale(connection)

  def on_stale_deactivated(self, client, result, connection):
    if self.finished or self.ending or self.terminal_code:
      return
    try:
      client.deactivate_connection_finish(result)
    except Exception:
      pass
    self.delete_stale(connection)

  def delete_stale(self, connection):
    if self.finished or self.ending or self.terminal_code:
      return
    if not self.is_owned_volatile(connection):
      self.recover_next_stale()
      return
    try:
      connection.delete_async(None, self.on_stale_deleted)
    except Exception:
      self.recover_next_stale()

  def on_stale_deleted(self, connection, result):
    if self.finished or self.ending or self.terminal_code:
      return
    try:
      connection.delete_finish(result)
    except Exception:
      pass
    self.recover_next_stale()

  def start_attempt(self):
    if self.finished or self.ending or self.terminal_code:
      return
    requested_ssid = self.request["ssid"].encode("utf-8")
    for connection in self.client.get_connections():
      wireless = connection.get_setting_wireless()
      if not wireless:
        continue
      existing_ssid = wireless.get_ssid()
      if existing_ssid is not None and bytes(existing_ssid.get_data()) == requested_ssid:
        self.finish("profile_collision")
        return

    try:
      prepared = self.connection()
      options = GLib.Variant("a{sv}", {"persist": GLib.Variant("s", "volatile")})
      self.awaiting_activation = True
      self.client.add_and_activate_connection2(
        prepared, None, None, options, None, self.on_activated
      )
    except Exception:
      self.awaiting_activation = False
      self.cleanup("failed")

  def on_timeout(self):
    self.timeout_source = 0
    self.request_terminal("timeout")
    return False

  def cancel(self):
    self.request_terminal("cancelled")
    return False

  def request_terminal(self, code):
    if self.finished or self.ending:
      return
    if not self.terminal_code:
      self.terminal_code = code
    if self.committing:
      return
    if self.awaiting_activation:
      if not self.reconciliation_source:
        self.reconciliation_source = GLib.timeout_add_seconds(
          RECONCILIATION_TIMEOUT_SECONDS, self.on_activation_reconciliation
        )
      return
    self.cleanup(self.terminal_code)

  def on_activation_reconciliation(self):
    self.reconciliation_source = 0
    if self.finished or self.ending or not self.awaiting_activation:
      return False
    self.awaiting_activation = False
    self.reconcile_attempt()
    if self.remote or self.active:
      self.cleanup(self.terminal_code or "failed")
    else:
      self.finish(self.terminal_code or "failed")
    return False

  def on_activated(self, client, result):
    if self.finished or self.ending:
      return
    self.stop_timer("reconciliation_source")
    self.awaiting_activation = False
    try:
      self.active, _ = client.add_and_activate_connection2_finish(result)
      self.remote = self.active.get_connection() if self.active else None
    except Exception:
      self.reconcile_attempt()

    if self.terminal_code:
      self.cleanup(self.terminal_code)
      return
    if not self.remote or not self.active:
      self.cleanup("failed")
      return

    try:
      self.active.connect("notify::state", self.on_state_changed)
      self.observe_active_state()
    except Exception:
      self.cleanup("failed")

  def reconcile_attempt(self):
    self.remote = next(
      (connection for connection in self.client.get_connections() if connection.get_uuid() == self.attempt_id),
      None,
    )
    self.active = next(
      (
        active
        for active in self.client.get_active_connections()
        if active.get_connection() and active.get_connection().get_uuid() == self.attempt_id
      ),
      None,
    )

  def on_state_changed(self, _active, _property):
    if not self.ending and not self.finished:
      self.observe_active_state()

  def observe_active_state(self):
    if self.finished or self.ending or not self.active:
      return
    state = self.active.get_state()
    if state == NM.ActiveConnectionState.ACTIVATED:
      self.promote()
    elif state == NM.ActiveConnectionState.DEACTIVATED:
      self.cleanup("auth_or_unavailable")

  def promote(self):
    if self.committing or self.ending or self.finished:
      return
    self.committing = True
    try:
      self.remote = self.active.get_connection()
      if not self.is_owned_volatile(self.remote, self.attempt_id):
        raise ValueError("attempt profile ownership changed")
      promoted = self.promoted_connection(self.remote)
      settings = self.promotion_settings(promoted)
      args = GLib.Variant(
        "a{sv}",
        {"version-id": GLib.Variant("t", self.remote.get_version_id())},
      )
      self.remote.update2(
        settings,
        NM.SettingsUpdate2Flags.TO_DISK,
        args,
        None,
        self.on_promoted,
      )
      self.promotion_source = GLib.timeout_add_seconds(
        PROMOTION_TIMEOUT_SECONDS, self.on_promotion_watchdog
      )
    except Exception:
      self.committing = False
      self.passphrase = None
      self.cleanup("failed")
      return
    self.passphrase = None

  def on_promoted(self, remote, result):
    if self.finished or self.ending:
      return
    self.stop_timer("promotion_source")
    try:
      remote.update2_finish(result)
      self.finish("connected")
    except Exception:
      self.committing = False
      self.reconcile_promotion()

  def on_promotion_watchdog(self):
    self.promotion_source = 0
    if self.finished or self.ending:
      return False
    self.committing = False
    self.reconcile_promotion()
    return False

  def reconcile_promotion(self):
    self.reconcile_attempt()
    if self.is_clearly_committed(self.remote):
      self.finish("connected")
    elif self.is_owned_volatile(self.remote, self.attempt_id):
      self.cleanup("failed")
    else:
      self.finish("failed")

  def cleanup(self, code):
    if self.ending or self.finished:
      return
    self.ending = True
    self.committing = False
    self.cleanup_code = code
    self.cleanup_source = GLib.timeout_add_seconds(
      CLEANUP_TIMEOUT_SECONDS, self.on_cleanup_watchdog
    )
    if not self.active:
      self.delete_owned(code)
      return
    try:
      self.client.deactivate_connection_async(
        self.active,
        None,
        lambda client, result: self.on_deactivated(client, result, code),
      )
    except Exception:
      self.delete_owned(code)

  def on_cleanup_watchdog(self):
    self.cleanup_source = 0
    if not self.finished:
      self.finish(self.cleanup_code or "failed")
    return False

  def on_deactivated(self, client, result, code):
    if self.finished:
      return
    try:
      client.deactivate_connection_finish(result)
    except Exception:
      pass
    self.delete_owned(code)

  def delete_owned(self, code):
    if self.finished:
      return
    if not self.is_owned_volatile(self.remote, self.attempt_id):
      self.finish(code)
      return
    try:
      self.remote.delete_async(None, lambda remote, result: self.on_deleted(remote, result, code))
    except Exception:
      self.finish(code)

  def on_deleted(self, remote, result, code):
    if self.finished:
      return
    try:
      remote.delete_finish(result)
    except Exception:
      pass
    self.finish(code)

  def finish(self, code):
    if self.finished:
      return
    self.finished = True
    self.passphrase = None
    for attribute in (
      "timeout_source",
      "reconciliation_source",
      "cleanup_source",
      "promotion_source",
    ):
      self.stop_timer(attribute)
    sys.stdout.write(json.dumps({"code": code}, separators=(",", ":")) + "\n")
    sys.stdout.flush()
    self.loop.quit()


def read_request():
  line = sys.stdin.readline()
  if not line:
    raise ValueError("expected one JSON document line")
  request = json.loads(line)
  if not isinstance(request, dict):
    raise ValueError("expected object")
  if not isinstance(request.get("ssid"), str) or not request["ssid"]:
    raise ValueError("invalid SSID")
  if not isinstance(request.get("passphrase"), str) or not request["passphrase"]:
    raise ValueError("invalid passphrase")
  timeout = request.get("timeoutSeconds", 30)
  if isinstance(timeout, bool) or not isinstance(timeout, int) or timeout <= 0:
    raise ValueError("invalid timeout")
  request["timeoutSeconds"] = timeout
  return request


def acquire_lock():
  uid = os.getuid()
  runtime_dir = os.environ.get("XDG_RUNTIME_DIR", "")
  if not runtime_dir or not os.path.isdir(runtime_dir) or os.stat(runtime_dir).st_uid != uid:
    runtime_dir = tempfile.gettempdir()
  path = os.path.join(runtime_dir, "omarchy-hidden-wifi-" + str(uid) + ".lock")
  flags = os.O_CREAT | os.O_RDWR | getattr(os, "O_CLOEXEC", 0) | getattr(os, "O_NOFOLLOW", 0)
  fd = os.open(path, flags, 0o600)
  metadata = os.fstat(fd)
  if metadata.st_uid != uid or not stat.S_ISREG(metadata.st_mode):
    os.close(fd)
    raise PermissionError("unsafe lock file")
  os.fchmod(fd, 0o600)
  handle = os.fdopen(fd, "w")
  try:
    fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
  except BlockingIOError:
    handle.close()
    return None
  return handle


def write_failed():
  sys.stdout.write('{"code":"failed"}\n')
  sys.stdout.flush()


def main():
  global active_attempt
  try:
    request = read_request()
    lifecycle_lock = acquire_lock()
    if not lifecycle_lock:
      write_failed()
      return
    attempt = HiddenConnectionAttempt(request)
    active_attempt = attempt
    if termination_requested:
      attempt.request_terminal("cancelled")
    try:
      attempt.run()
    finally:
      active_attempt = None
      lifecycle_lock.close()
  except Exception:
    write_failed()


if __name__ == "__main__":
  signal.signal(signal.SIGPIPE, signal.SIG_DFL)
  main()
