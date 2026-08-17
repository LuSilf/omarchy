import copy
import json
import os
import time
import types


_callbacks = []
_delayed_callbacks = []
_timers = {}
_next_source = 1
_terminal_seen = False


def scenario():
  return os.environ.get("FAKE_NM_SCENARIO", "connected")


def owner_marker(connection_uuid, uid=None):
  return str(os.getuid() if uid is None else uid) + ":" + connection_uuid


def log_event(event):
  path = os.environ.get("FAKE_NM_LOG")
  if not path:
    return
  with open(path, "a", encoding="utf-8") as handle:
    handle.write(json.dumps(event, separators=(",", ":")) + "\n")


def release_delayed_callbacks():
  _callbacks.extend(_delayed_callbacks)
  _delayed_callbacks.clear()


class MainLoop:
  def __init__(self):
    self.running = False

  def run(self):
    self.running = True
    while self.running:
      if _callbacks:
        callback, args = _callbacks.pop(0)
        callback(*args)
        if scenario().startswith("delayed_activation_cancel") and _terminal_seen:
          release_delayed_callbacks()
      elif _timers:
        if scenario().startswith("delayed_activation_cancel") and not _terminal_seen:
          time.sleep(0.01)
          continue
        if scenario() == "delayed_activation_gate":
          gate = os.environ.get("FAKE_NM_GATE")
          if not gate or not os.path.exists(gate):
            time.sleep(0.01)
            continue
          release_delayed_callbacks()
          continue
        source, callback = next(iter(_timers.items()))
        del _timers[source]
        callback()
        if scenario().startswith("delayed_activation_timeout"):
          release_delayed_callbacks()
      elif _delayed_callbacks:
        gate = os.environ.get("FAKE_NM_GATE")
        if scenario() == "delayed_activation_gate" and gate and os.path.exists(gate):
          release_delayed_callbacks()
        elif scenario().startswith("delayed_activation_cancel") and _terminal_seen:
          release_delayed_callbacks()
        else:
          time.sleep(0.01)
      else:
        break

  def quit(self):
    self.running = False


class Bytes:
  def __init__(self, value):
    self.value = value

  @staticmethod
  def new(value):
    return Bytes(value)

  def get_data(self):
    return self.value


class Variant:
  def __init__(self, signature, value):
    self.signature = signature
    self.value = value


class Cancellable:
  def __init__(self):
    self.cancelled = False

  def cancel(self):
    self.cancelled = True


def idle_add(callback):
  global _terminal_seen
  _terminal_seen = True
  _callbacks.append((callback, ()))
  return 1


def timeout_add_seconds(_seconds, callback):
  global _next_source
  source = _next_source
  _next_source += 1
  _timers[source] = callback
  return source


def source_remove(source):
  return _timers.pop(source, None) is not None


class Setting:
  def __init__(self):
    self.values = {}
    self.data = {}

  @classmethod
  def new(cls):
    return cls()

  def set_property(self, name, value):
    self.values[name] = value

  def get_property(self, name):
    return self.values.get(name)

  def set_data(self, name, value):
    if value is None:
      self.data.pop(name, None)
    else:
      self.data[name] = value
    return True

  def get_ssid(self):
    return self.values.get("ssid")

  def get_data(self, name):
    return self.data.get(name)

  def set_secret_flags(self, name, flags):
    self.values[name + "-flags"] = flags
    return True

  def get_psk_flags(self):
    return self.values.get("psk-flags", SettingSecretFlags.NONE)


class ExistingConnection:
  def __init__(self, ssid):
    self.wireless = Setting()
    self.wireless.set_property("ssid", Bytes.new(ssid.encode("utf-8")))

  def get_setting_wireless(self):
    return self.wireless

  def get_setting_by_name(self, _name):
    return None

  def get_uuid(self):
    return "existing"


class SimpleConnection:
  def __init__(self):
    self.settings = []

  @classmethod
  def new(cls):
    return cls()

  @classmethod
  def new_clone(cls, connection):
    if scenario() == "clone_throws":
      raise RuntimeError("clone failed")
    return copy.deepcopy(connection)

  def add_setting(self, setting):
    self.settings.append(setting)

  def get_setting_connection(self):
    return next(setting for setting in self.settings if setting.__class__.__name__ == "SettingConnection")

  def get_setting_wireless(self):
    return next((setting for setting in self.settings if setting.__class__.__name__ == "SettingWireless"), None)

  def get_setting_wireless_security(self):
    return next((setting for setting in self.settings if setting.__class__.__name__ == "SettingWirelessSecurity"), None)

  def get_setting_by_name(self, name):
    if name != "user":
      return None
    return next((setting for setting in self.settings if setting.__class__.__name__ == "SettingUser"), None)

  def to_dbus(self, _flags):
    if scenario() == "serialization_throws":
      raise RuntimeError("serialization failed")
    return self


class RemoteConnection(SimpleConnection):
  def __init__(self, source, flags=None):
    self.settings = copy.deepcopy(source.settings)
    security = self.get_setting_wireless_security()
    if security:
      security.values.pop("psk", None)
    self.flags = SettingsConnectionFlags.VOLATILE if flags is None else flags
    self.version_id = 41

  def get_uuid(self):
    return self.get_setting_connection().values.get("uuid")

  def get_flags(self):
    return self.flags

  def get_version_id(self):
    return self.version_id

  def update2(self, settings, flags, args, _cancellable, callback):
    if scenario() == "update2_sync_throws":
      raise RuntimeError("update2 failed synchronously")
    self.pending_settings = settings.settings
    connection = settings.get_setting_connection()
    security = settings.get_setting_wireless_security()
    owner = settings.get_setting_by_name("user")
    version = args.value.get("version-id")
    log_event({
      "event": "promoted",
      "toDisk": bool(flags & SettingsUpdate2Flags.TO_DISK),
      "id": connection.values.get("id"),
      "autoconnect": connection.values.get("autoconnect"),
      "permissions": len(connection.values.get("permissions", [])),
      "owned": bool(owner and owner.get_data("omarchy.hidden-wifi.attempt")),
      "pskRestored": bool(security and security.values.get("psk")),
      "pskFlags": security.get_psk_flags() if security else None,
      "versionId": version.value if isinstance(version, Variant) else None,
    })
    if scenario() == "promotion_callback_never_committed":
      self.settings = self.pending_settings
      self.flags = SettingsConnectionFlags.NONE
    elif scenario() == "promotion_callback_never_external":
      self.flags = SettingsConnectionFlags.NONE
    if scenario().startswith("promotion_callback_never"):
      return
    _callbacks.append((callback, (self, object())))

  def update2_finish(self, _result):
    if scenario() == "promotion_failed":
      raise RuntimeError("promotion failed")
    self.settings = self.pending_settings
    self.flags = SettingsConnectionFlags.NONE
    return Variant("a{sv}", {})

  def delete_async(self, _cancellable, callback):
    owner = self.get_setting_by_name("user")
    log_event({
      "event": "deleted",
      "owned": bool(owner and owner.get_data("omarchy.hidden-wifi.attempt") == owner_marker(self.get_uuid())),
    })
    if scenario() == "delete_callback_never":
      return
    _callbacks.append((callback, (self, object())))

  def delete_finish(self, _result):
    return True


class TaggedConnection(RemoteConnection):
  def __init__(self, connection_uuid, marker, flags):
    source = SimpleConnection()
    connection = NM.SettingConnection.new()
    connection.set_property("uuid", connection_uuid)
    source.add_setting(connection)
    wireless = NM.SettingWireless.new()
    wireless.set_property("ssid", Bytes.new((connection_uuid + " SSID").encode("utf-8")))
    source.add_setting(wireless)
    if marker is not None:
      owner = NM.SettingUser.new()
      owner.set_data("omarchy.hidden-wifi.attempt", marker)
      source.add_setting(owner)
    super().__init__(source, flags)

  def delete_async(self, _cancellable, callback):
    log_event({"event": "stale-deleted", "uuid": self.get_uuid()})
    _callbacks.append((callback, (self, object())))


class ActiveConnection:
  def __init__(self, remote, state=None):
    self.remote = remote
    self.state = state if state is not None else self.initial_state()
    self.state_callback = None
    self.state_observed = False

  def initial_state(self):
    if scenario() in (
      "activation_failed",
      "activation_failed_unowned",
      "cleanup_callback_never",
      "delete_callback_never",
    ):
      return ActiveConnectionState.DEACTIVATED
    if scenario() in ("activation_timeout", "activation_cancel"):
      return ActiveConnectionState.ACTIVATING
    if scenario() == "state_transition_during_subscribe":
      return ActiveConnectionState.ACTIVATING
    return ActiveConnectionState.ACTIVATED

  def get_connection(self):
    return self.remote

  def get_state(self):
    if scenario() == "state_transition_during_subscribe" and not self.state_observed:
      self.state_observed = True
      observed = self.state
      self.state = ActiveConnectionState.ACTIVATED
      if self.state_callback:
        self.state_callback(self, None)
      return observed
    return self.state

  def connect(self, _signal, callback):
    self.state_callback = callback
    return 1


class Client:
  def __init__(self):
    volatile = SettingsConnectionFlags.VOLATILE
    self.stale_active = TaggedConnection("stale-active", owner_marker("stale-active"), volatile)
    self.stale_inactive = TaggedConnection("stale-inactive", owner_marker("stale-inactive"), volatile)
    self.foreign_uid = TaggedConnection("foreign-uid", owner_marker("foreign-uid", os.getuid() + 1), volatile)
    self.unowned = TaggedConnection("unowned", None, volatile)
    self.malformed = TaggedConnection("malformed", owner_marker("different-uuid"), volatile)
    self.nonvolatile = TaggedConnection("nonvolatile", owner_marker("nonvolatile"), SettingsConnectionFlags.NONE)
    self.stale_active_connection = ActiveConnection(self.stale_active, ActiveConnectionState.ACTIVATED)
    self.remote = None
    self.active = None

  @classmethod
  def new(cls, _cancellable):
    return cls()

  def add_and_activate_connection2(self, settings, _device, _specific, options, _cancellable, callback):
    by_type = {setting.__class__.__name__: setting for setting in settings.settings}
    connection = by_type["SettingConnection"]
    wireless = by_type["SettingWireless"]
    security = by_type["SettingWirelessSecurity"]
    owner = by_type["SettingUser"]
    persist = options.value.get("persist")
    log_event({
      "event": "prepared",
      "persist": persist.value if isinstance(persist, Variant) else None,
      "hidden": wireless.values.get("hidden"),
      "keyMgmt": security.values.get("key-mgmt"),
      "pskFlags": security.get_psk_flags(),
      "autoconnect": connection.values.get("autoconnect"),
      "permissions": len(connection.values.get("permissions", [])),
      "owned": owner.get_data("omarchy.hidden-wifi.attempt") == owner_marker(connection.values.get("uuid")),
    })
    self.remote = RemoteConnection(settings)
    self.active = ActiveConnection(self.remote)
    if scenario() in ("activation_failed_unowned", "promotion_unowned"):
      self.remote.get_setting_by_name("user").data.clear()
    if scenario() == "promotion_nonvolatile":
      self.remote.flags = SettingsConnectionFlags.NONE
    log_event({"event": "activated"})
    queued = (callback, (self, object()))
    if scenario() == "activation_callback_never":
      return
    if scenario() in (
      "delayed_activation_cancel",
      "delayed_activation_cancel_reconcile",
      "delayed_activation_timeout",
      "delayed_activation_timeout_reconcile",
      "delayed_activation_gate",
    ):
      _delayed_callbacks.append(queued)
    else:
      _callbacks.append(queued)

  def add_and_activate_connection2_finish(self, _result):
    if scenario().endswith("_reconcile"):
      raise RuntimeError("activation callback lost its result")
    return self.active, Variant("a{sv}", {})

  def deactivate_connection_async(self, active, _cancellable, callback):
    remote = active.get_connection()
    if remote is self.stale_active:
      log_event({"event": "stale-deactivated", "uuid": remote.get_uuid()})
    else:
      log_event({"event": "deactivated"})
    if scenario() in ("cleanup_callback_never", "stale_recovery_callback_never"):
      return
    _callbacks.append((callback, (self, object())))

  def deactivate_connection_finish(self, _result):
    return True

  def get_connections(self):
    connections = []
    if scenario() == "profile_collision":
      connections.append(ExistingConnection("Existing Hidden"))
    if scenario() in ("stale_recovery", "stale_recovery_callback_never"):
      connections.extend([
        self.stale_active,
        self.stale_inactive,
        self.foreign_uid,
        self.unowned,
        self.malformed,
        self.nonvolatile,
      ])
    if self.remote:
      connections.append(self.remote)
    return connections

  def get_active_connections(self):
    connections = []
    if scenario() in ("stale_recovery", "stale_recovery_callback_never"):
      connections.append(self.stale_active_connection)
    if self.active:
      connections.append(self.active)
    return connections


class ActiveConnectionState:
  ACTIVATED = 2
  ACTIVATING = 1
  DEACTIVATED = 4


class SettingsConnectionFlags:
  NONE = 0
  UNSAVED = 1
  VOLATILE = 4


class SettingsUpdate2Flags:
  TO_DISK = 1


class ConnectionSerializationFlags:
  ALL = 0
  NO_SECRETS = 1
  WITH_SECRETS = 2


class SettingSecretFlags:
  NONE = 0


NM = types.SimpleNamespace(
  Client=Client,
  SimpleConnection=SimpleConnection,
  SettingConnection=type("SettingConnection", (Setting,), {}),
  SettingWireless=type("SettingWireless", (Setting,), {}),
  SettingWirelessSecurity=type("SettingWirelessSecurity", (Setting,), {}),
  SettingUser=type("SettingUser", (Setting,), {}),
  ActiveConnectionState=ActiveConnectionState,
  SettingsConnectionFlags=SettingsConnectionFlags,
  SettingsUpdate2Flags=SettingsUpdate2Flags,
  ConnectionSerializationFlags=ConnectionSerializationFlags,
  SettingSecretFlags=SettingSecretFlags,
  SETTING_CONNECTION_ID="id",
  SETTING_CONNECTION_UUID="uuid",
  SETTING_CONNECTION_TYPE="type",
  SETTING_CONNECTION_AUTOCONNECT="autoconnect",
  SETTING_CONNECTION_PERMISSIONS="permissions",
  SETTING_WIRELESS_SETTING_NAME="802-11-wireless",
  SETTING_USER_SETTING_NAME="user",
  SETTING_WIRELESS_SSID="ssid",
  SETTING_WIRELESS_HIDDEN="hidden",
  SETTING_WIRELESS_MODE="mode",
  SETTING_WIRELESS_SECURITY_SETTING_NAME="802-11-wireless-security",
  SETTING_WIRELESS_SECURITY_KEY_MGMT="key-mgmt",
  SETTING_WIRELESS_SECURITY_PSK="psk",
)

GLib = types.SimpleNamespace(
  MainLoop=MainLoop,
  Bytes=Bytes,
  Variant=Variant,
  idle_add=idle_add,
  timeout_add_seconds=timeout_add_seconds,
  source_remove=source_remove,
)
Gio = types.SimpleNamespace(Cancellable=Cancellable)
GObject = types.SimpleNamespace()
