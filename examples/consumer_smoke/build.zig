const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const turret = b.dependency("turret", .{ .target = target, .optimize = optimize });

    const exe = b.addExecutable(.{
        .name = "consumer_smoke",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "turret", .module = turret.module("turret") }},
        }),
    });
    b.installArtifact(exe);
    b.step("run", "Use the package the way a dependent does").dependOn(&b.addRunArtifact(exe).step);
}
