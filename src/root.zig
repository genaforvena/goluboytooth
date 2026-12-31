//! goluboytooth. Each module is imported here so that `zig build test` runs its tests.
const std = @import("std");
pub const bluez = @import("bluez.zig");
pub const btsnoop = @import("btsnoop.zig");
pub const dbus = @import("dbus.zig");
pub const fanout = @import("fanout.zig");
pub const gbt = @import("gbt.zig");
pub const gbt_test = @import("gbt_test.zig");
pub const gbt_audio_test = @import("gbt_audio_test.zig");
pub const leakcheck = @import("leakcheck.zig");
pub const netaudio = @import("netaudio.zig");
pub const main = @import("main.zig");
pub const reconcile = @import("reconcile.zig");

test {
    std.testing.refAllDecls(@This());
}
