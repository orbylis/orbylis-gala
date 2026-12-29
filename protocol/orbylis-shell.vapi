/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

// The interfaces of orbylis-shell-v1.xml. Their requests are laid out as the pantheon ones are, so those tables serve both.
[CCode (cheader_filename = "orbylis-shell-v1-server-protocol.h")]
namespace Orbylis.Shell {
    [CCode (cname = "org_orbylis_shell_v1_interface")]
    public static Wl.Interface shell_interface;
    [CCode (cname = "org_orbylis_extended_behavior_v1_interface")]
    public static Wl.Interface extended_behavior_interface;
    [CCode (cname = "org_orbylis_greeter_v1_interface")]
    public static Wl.Interface greeter_interface;
}
