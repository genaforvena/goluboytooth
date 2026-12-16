//! goluboytooth. Each module is imported here so that `zig build test` runs its tests.
const std = @import("std");
pub const btsnoop = @import("btsnoop.zig");
pub const leakcheck = @import("leakcheck.zig");

test {
    std.testing.refAllDecls(@This());
}
