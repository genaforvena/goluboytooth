//! goluboytooth. Each module is imported here so that `zig build test` runs its tests.
const std = @import("std");

test {
    std.testing.refAllDecls(@This());
}
