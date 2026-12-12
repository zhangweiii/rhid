"""GlobalShortcuts and tray services for the private D-Bus session in wayland.sh."""
import os
from threading import Thread

from gi.repository import Gio, GLib

SERVICE = "org.freedesktop.portal.Desktop"
WATCHER = "org.kde.StatusNotifierWatcher"
PORTAL = "org.freedesktop.portal.GlobalShortcuts"
PATH = "/org/freedesktop/portal/desktop"
SESSION = PATH + "/session/rhid"
INTERFACE = """
<node><interface name="org.freedesktop.portal.GlobalShortcuts">
  <method name="CreateSession"><arg type="a{sv}" direction="in"/><arg type="o" direction="out"/></method>
  <method name="BindShortcuts"><arg type="o" direction="in"/><arg type="a(sa{sv})" direction="in"/>
    <arg type="s" direction="in"/><arg type="a{sv}" direction="in"/><arg type="o" direction="out"/>
  </method>
  <signal name="Activated"><arg type="o"/><arg type="s"/><arg type="t"/><arg type="a{sv}"/></signal>
</interface></node>
"""
TRAY = """
<node><interface name="org.kde.StatusNotifierWatcher">
  <property name="IsStatusNotifierHostRegistered" type="b" access="read"/>
  <method name="RegisterStatusNotifierItem"><arg type="s" direction="in"/></method>
</interface></node>
"""


class DesktopPortal:
    def __init__(self):
        assert os.environ["XDG_RUNTIME_DIR"].startswith("/tmp/rhid-headless.")
        self.connection = Gio.bus_get_sync(Gio.BusType.SESSION)
        self.service(SERVICE, True)
        interface = Gio.DBusNodeInfo.new_for_xml(INTERFACE).interfaces[0]
        self.connection.register_object(PATH, interface, self.request)
        self.icons = []
        self.host = True
        watcher = Gio.DBusNodeInfo.new_for_xml(TRAY).interfaces[0]
        self.connection.register_object("/StatusNotifierWatcher", watcher, self.register_icon,
                                        lambda *_: GLib.Variant("b", self.host))
        self.bound = {}
        Thread(target=GLib.MainLoop().run, daemon=True).start()

    def service(self, name, active):
        method = "RequestName" if active else "ReleaseName"
        args = GLib.Variant("(su)", (name, 4)) if active else GLib.Variant("(s)", (name,))
        reply = self.connection.call_sync("org.freedesktop.DBus", "/org/freedesktop/DBus",
            "org.freedesktop.DBus", method, args, None, Gio.DBusCallFlags.NONE, 2000)
        assert reply.unpack()[0] == 1

    def register_icon(self, connection, sender, path, interface, method, parameters, invocation):
        self.icons.append((sender, parameters.unpack()[0]))
        invocation.return_value(None)

    def set_host(self, registered):
        self.host = registered
        change = {"IsStatusNotifierHostRegistered": GLib.Variant("b", registered)}
        self.connection.emit_signal(None, "/StatusNotifierWatcher", "org.freedesktop.DBus.Properties",
                                    "PropertiesChanged", GLib.Variant("(sa{sv}as)", (WATCHER, change, [])))

    def icon_status(self):
        sender, path = self.icons[-1]
        args = GLib.Variant("(ss)", ("org.kde.StatusNotifierItem", "Status"))
        result = self.connection.call_sync(sender, path, "org.freedesktop.DBus.Properties",
            "Get", args, None, Gio.DBusCallFlags.NONE, 2000)
        return result.unpack()[0]

    def request(self, connection, sender, path, interface, method, parameters, invocation):
        args = parameters.unpack()
        request = PATH + "/request/" + sender[1:].replace(".", "_") + "/" + args[-1]["handle_token"]
        if method == "CreateSession":
            result = {"session_handle": GLib.Variant("s", SESSION)}
        else:
            assert args[0] == SESSION
            self.bound = {name: props["preferred_trigger"] for name, props in args[1]}
            for trigger in self.bound.values():
                assert set(trigger.split("+")[:-1]) <= {"CTRL", "SHIFT", "ALT", "NUM", "LOGO"}, trigger
            result = {"shortcuts": GLib.Variant("a(sa{sv})", [
                (name, {"trigger_description": GLib.Variant("s", trigger)}) for name, trigger in self.bound.items()
            ])}
        connection.emit_signal(sender, request, "org.freedesktop.portal.Request", "Response",
                               GLib.Variant("(ua{sv})", (0, result)))
        invocation.return_value(GLib.Variant("(o)", (request,)))

    def revoke(self):
        self.bound = {}
        self.connection.emit_signal(None, SESSION, "org.freedesktop.portal.Session", "Closed",
                                    GLib.Variant("(a{sv})", ({},)))

    def activate(self, board):
        board.until(lambda: self.bound)
        assert self.bound == {"rhid_panel": "CTRL+ALT+k", "rhid_prefix": "CTRL+LOGO+k"}, self.bound
        self.connection.emit_signal(None, PATH, PORTAL, "Activated",
                                    GLib.Variant("(osta{sv})", (SESSION, "rhid_prefix", 0, {})))
