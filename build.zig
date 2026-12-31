const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const btsnoop = b.addExecutable(.{ .name = "btsnoop", .root_module = b.createModule(.{
        .root_source_file = b.path("src/btsnoop.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    b.installArtifact(btsnoop);
    b.installArtifact(b.addExecutable(.{ .name = "leakcheck", .root_module = b.createModule(.{
        .root_source_file = b.path("src/leakcheck.zig"),
        .target = target,
        .optimize = optimize,
    }) }));
    b.installArtifact(b.addExecutable(.{ .name = "goluboytooth", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    }) }));
    b.installArtifact(b.addExecutable(.{ .name = "netaudio", .root_module = b.createModule(.{
        .root_source_file = b.path("src/netaudio.zig"),
        .target = target,
        .optimize = optimize,
    }) }));
    b.installArtifact(b.addExecutable(.{ .name = "gbt", .root_module = b.createModule(.{
        .root_source_file = b.path("src/gbt.zig"),
        .target = target,
        .optimize = optimize,
    }) }));
    const run = b.addRunArtifact(btsnoop);
    run.addPassthruArgs();
    const run_drops = b.addRunArtifact(btsnoop);
    run_drops.addArg("drops");
    run_drops.addPassthruArgs();
    b.step("drops", "Paired drop report for captures (the row 1.2 report)").dependOn(&run_drops.step);
    b.step("btsnoop", "List the connects and disconnects in captures").dependOn(&run.step);
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    b.step("test", "Run every test").dependOn(&b.addRunArtifact(tests).step);
}
