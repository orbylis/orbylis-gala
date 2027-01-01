/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Orbylis Desktop
 */

/**
 * Orbylis Desktop: tells the panel when something is controlling or recording the screen, and
 * stops it on request. Covers every Mutter remote desktop and screen cast session, including
 * programs that call Mutter directly. Downstream only; remove if upstream Gala gains an indicator.
 */
[DBus (name="org.orbylis.gala.RemoteAccess")]
public class Gala.RemoteAccessManager : Object {
    public signal void active_changed (bool active);
    // Someone used this computer's own keyboard or mouse while Porthole's viewer was here: its session is to end,
    // which is what brings the physical screens back
    public signal void porthole_local_input ();

    private GenericArray<Meta.RemoteAccessHandle> handles = new GenericArray<Meta.RemoteAccessHandle> ();

    private WindowManagerGala wm;
    // The RDP server's bus name while it has a client connected
    private string? remote_desktop_server = null;
    private uint remote_desktop_watch = 0;
    // The client is Porthole's: someone at this computer's own keyboard or mouse locks the session, and the scale it
    // chose for its monitor is kept
    private bool porthole_client = false;
    private uint local_input_filter = 0;
    private bool local_input_told = false;

    // The one program that may speak for Porthole. Not settable over D-Bus; the tests, which run the shell inside
    // their own process, name themselves.
    [DBus (visible = false)]
    public static string porthole_agent = "/usr/libexec/orbylis-porthole-agent";

    // For the tests, which have no input device of their own: what they type counts as typed here
    [DBus (visible = false)]
    public static bool all_input_is_local = false;

    [DBus (visible = false)]
    public RemoteAccessManager (WindowManagerGala wm) {
        this.wm = wm;
        // A marker left behind by a compositor that crashed with a client connected
        set_remote_client_marker (false);
        unowned var display = wm.get_display ();
        unowned var monitor_manager = display.get_context ().get_backend ().get_monitor_manager ();
        monitor_manager.monitors_changed.connect (() => {
            if (remote_desktop_server != null) {
                show_only_virtual_monitors.begin ();
            }
        });

        unowned var controller = display.get_context ().get_backend ().get_remote_access_controller ();
        if (controller != null) {
            controller.new_handle.connect (on_new_handle);
        }
    }

    public bool get_active () throws DBusError, IOError {
        return handles.length > 0;
    }

    public void stop_all () throws DBusError, IOError {
        // Stopping a handle can remove it from the list right away
        Meta.RemoteAccessHandle[] current = {};
        for (uint i = 0; i < handles.length; i++) {
            current += handles[i];
        }

        foreach (unowned var handle in current) {
            handle.stop ();
        }
    }

    /**
     * Called by the RDP server when a client connects and disconnects. While one is connected the physical
     * screens show nothing, and the session is locked on the way in and on the way out. Also undone if the
     * server goes away.
     */
    public void set_remote_desktop_client (bool connected, BusName sender) throws DBusError, IOError {
        if (connected) {
            if (remote_desktop_server != null && remote_desktop_server != sender) {
                throw new DBusError.FAILED ("Another remote desktop client is connected");
            }
            if (remote_desktop_server != null) {
                return;
            }
            // Refusing makes the server drop the client, which is better than showing it an unlocked desktop
            if (wm.screensaver == null) {
                throw new DBusError.FAILED ("The screen cannot be locked");
            }

            remote_desktop_server = sender;
            remote_desktop_watch = Bus.watch_name (SESSION, sender, NONE, null, () => remote_desktop_left ());
            // Before the lock, so no prompt can start without it
            set_remote_client_marker (true);

            // Lock before touching the monitors, so a physical screen that keeps its last frame keeps the lock screen
            lock_session ();
            show_only_virtual_monitors.begin ();
        } else if (remote_desktop_server == sender) {
            remote_desktop_left ();
        }
    }

    /**
     * Called by Porthole's agent (Remote Control) when a viewer connects and leaves. The physical screens show nothing
     * meanwhile, any use of this computer's own keyboard or mouse locks at once and asks the agent to end the session,
     * and leaving locks. A viewer who gave
     * the account's password finds the lock screen, as with Remote Desktop; a `trusted` one, a computer paired with this
     * account, is let straight in. Only the agent may say which.
     */
    public async void set_porthole_client (bool connected, bool trusted, BusName sender) throws DBusError, IOError {
        if (!connected) {
            if (remote_desktop_server == sender) {
                remote_desktop_left ();
            }
            return;
        }

        if (!yield is_porthole_agent (sender)) {
            throw new DBusError.ACCESS_DENIED ("Only Remote Control may do that");
        }
        if (remote_desktop_server != null && remote_desktop_server != sender) {
            throw new DBusError.FAILED ("Another remote desktop client is connected");
        }
        if (remote_desktop_server != null) {
            return;
        }
        if (wm.screensaver == null) {
            throw new DBusError.FAILED ("The screen cannot be locked");
        }

        remote_desktop_server = sender;
        porthole_client = true;
        remote_desktop_watch = Bus.watch_name (SESSION, sender, NONE, null, () => remote_desktop_left ());
        set_remote_client_marker (true);

        if (trusted) {
            wm.screensaver.session_locker.unlock_for_trusted_client ();
        } else {
            lock_session ();
        }
        local_input_told = false;
        local_input_filter = Clutter.Event.add_filter (null, on_event);
        show_only_virtual_monitors.begin ();
    }

    private async bool is_porthole_agent (BusName sender) {
        try {
            var bus = yield Bus.get (SESSION);
            var reply = yield bus.call (
                "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "GetConnectionUnixProcessID",
                new Variant ("(s)", sender), new VariantType ("(u)"), NONE, -1
            );
            var pid = reply.get_child_value (0).get_uint32 ();
            return FileUtils.read_link ("/proc/%u/exe".printf (pid)) == porthole_agent;
        } catch (Error e) {
            warning ("Could not tell who is asking: %s", e.message);
            return false;
        }
    }

    // Only a real device has a node: what a remote client types and points with is virtual
    // Mutter passes no actor for events that are not on one
    private bool on_event (Clutter.Event event, Clutter.Actor? event_actor) {
        switch (event.get_type ()) {
            case KEY_PRESS:
            case BUTTON_PRESS:
            case MOTION:
            case SCROLL:
            case TOUCH_BEGIN:
                unowned var device = event.get_source_device ();
                if (device != null && (all_input_is_local || device.get_device_node () != null) && !local_input_told) {
                    local_input_told = true;
                    Idle.add (() => {
                        if (wm.screensaver != null && !wm.screensaver.session_locker.is_locked) {
                            lock_session ();
                        }
                        porthole_local_input ();
                        return Source.REMOVE;
                    });
                }
                break;
            default:
                break;
        }

        return Clutter.EVENT_PROPAGATE;
    }

    public bool get_remote_desktop_client () throws DBusError, IOError {
        return remote_desktop_server != null;
    }

    // For the RDP server, which keeps the clipboard from its client until the session is unlocked
    public bool get_locked () throws DBusError, IOError {
        return wm.screensaver == null || wm.screensaver.session_locker.is_locked;
    }

    /**
     * PolicyKit prompts accept a PIN, but never while someone is typing from a remote desktop client. The PAM module
     * (pam_orbylis_pin.so local-only), which runs as root and cannot ask this session, looks for this file.
     */
    private static void set_remote_client_marker (bool present) {
        var path = Path.build_filename (Environment.get_user_runtime_dir (), "orbylis-remote-client");
        try {
            if (present) {
                FileUtils.set_contents (path, "");
            } else {
                File.new_for_path (path).delete ();
            }
        } catch (Error e) {
            if (!(e is IOError.NOT_FOUND)) {
                warning ("Could not update %s: %s", path, e.message);
            }
        }
    }

    private void remote_desktop_left () {
        remote_desktop_server = null;
        Bus.unwatch_name (remote_desktop_watch);
        set_remote_client_marker (false);
        porthole_client = false;
        if (local_input_filter != 0) {
            Clutter.Event.remove_filter (local_input_filter);
            local_input_filter = 0;
        }
        // Mutter brings the usual layout back by itself once the virtual monitor is gone
        lock_session ();
    }

    private void lock_session () {
        if (wm.screensaver == null) {
            return;
        }

        unowned var locker = wm.screensaver.session_locker;
        // A prompt that is already showing chose between the sign-in rules with and without PIN when it started
        if (locker.in_greeter) {
            ShellClientsManager.get_instance ().stop_lock_client ();
            ShellClientsManager.get_instance ().start_lock_client ();
            return;
        }

        locker.@lock (false);
        // Show the password prompt at once rather than a black screen until a key is pressed
        locker.wake ();
    }

    // A temporary layout: nothing is saved, and it falls away when the virtual monitor does
    private async void show_only_virtual_monitors () {
        try {
            var bus = yield Bus.get (SESSION);
            var state = yield bus.call (
                "org.gnome.Mutter.DisplayConfig", "/org/gnome/Mutter/DisplayConfig", "org.gnome.Mutter.DisplayConfig",
                "GetCurrentState", null, null, NONE, -1
            );

            var logical = new VariantBuilder (new VariantType ("a(iiduba(ssa{sv}))"));
            var x = 0;
            var found = false;
            var has_physical = false;
            foreach (var monitor in state.get_child_value (1)) {
                var connector = monitor.get_child_value (0).get_child_value (0).get_string ();
                // Mutter names virtual monitors Meta-N
                if (!connector.has_prefix ("Meta-")) {
                    continue;
                }

                string? mode_id = null;
                var width = 0;
                foreach (var mode in monitor.get_child_value (1)) {
                    var current = mode.get_child_value (6).lookup_value ("is-current", VariantType.BOOLEAN);
                    if (mode_id == null || (current != null && current.get_boolean ())) {
                        mode_id = mode.get_child_value (0).get_string ();
                        width = mode.get_child_value (1).get_int32 ();
                    }
                }
                if (mode_id == null) {
                    continue;
                }

                var scale = 1.0;
                if (porthole_client) {
                    foreach (var logical_monitor in state.get_child_value (2)) {
                        foreach (var spec in logical_monitor.get_child_value (5)) {
                            if (spec.get_child_value (0).get_string () == connector) {
                                scale = logical_monitor.get_child_value (2).get_double ();
                            }
                        }
                    }
                }

                var monitors = new VariantBuilder (new VariantType ("a(ssa{sv})"));
                monitors.add ("(ss@a{sv})", connector, mode_id, new Variant.array (new VariantType ("{sv}"), {}));
                logical.add ("(iidub@a(ssa{sv}))", x, 0, scale, 0u, !found, monitors.end ());
                found = true;
                x += (int) Math.round (width / scale);
            }

            foreach (var logical_monitor in state.get_child_value (2)) {
                foreach (var spec in logical_monitor.get_child_value (5)) {
                    has_physical = has_physical || !spec.get_child_value (0).get_string ().has_prefix ("Meta-");
                }
            }

            // Without a virtual monitor the client is mirroring a physical one, which has to stay on
            if (!found || !has_physical) {
                return;
            }

            yield bus.call (
                "org.gnome.Mutter.DisplayConfig", "/org/gnome/Mutter/DisplayConfig", "org.gnome.Mutter.DisplayConfig",
                "ApplyMonitorsConfig", new Variant (
                    "(uu@a(iiduba(ssa{sv}))@a{sv})", state.get_child_value (0).get_uint32 (), 1u, logical.end (),
                    new Variant.array (new VariantType ("{sv}"), {})
                ), null, NONE, -1
            );
        } catch (Error e) {
            warning ("Unable to turn off the physical monitors: %s", e.message);
        }
    }

    private void on_new_handle (Meta.RemoteAccessHandle handle) {
        handles.add (handle);
        handle.stopped.connect (on_handle_stopped);

        if (handles.length == 1) {
            active_changed (true);
        }
    }

    private void on_handle_stopped (Meta.RemoteAccessHandle handle) {
        handle.stopped.disconnect (on_handle_stopped);

        if (handles.remove (handle) && handles.length == 0) {
            active_changed (false);
        }
    }
}
