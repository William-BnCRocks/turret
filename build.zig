const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const turret = b.addModule("turret", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const showcase = module(b, "examples/showcase.zig", target, optimize, turret);

    const exe = b.addExecutable(.{ .name = "turret", .root_module = module(b, "src/main.zig", target, optimize, turret) });
    exe.root_module.addImport("showcase", showcase);
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Serve the example tools over MCP on stdio").dependOn(&run.step);

    const test_step = b.step("test", "Run all tests");
    const suites = [_]*std.Build.Module{
        turret,
        showcase,
        module(b, "tests/language.zig", target, optimize, turret),
        module(b, "tests/sandbox.zig", target, optimize, turret),
        module(b, "tests/snapshot.zig", target, optimize, turret),
        module(b, "tests/fuzz.zig", target, optimize, turret),
    };
    for (suites) |suite| {
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = suite })).step);
    }

    // Drives the real binary over pipes.
    const stdio = module(b, "tests/mcp_stdio.zig", target, optimize, turret);
    const options = b.addOptions();
    options.addOptionPath("exe", exe.getEmittedBin());
    stdio.addOptions("options", options);
    const stdio_step = b.step("test-mcp", "Run the MCP test against the binary");
    stdio_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = stdio })).step);
    test_step.dependOn(stdio_step);

    const fast = module(b, "examples/bench.zig", target, .ReleaseFast, null);
    fast.addImport("turret", b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    }));
    const bench = b.addExecutable(.{ .name = "bench", .root_module = fast });
    b.step("bench", "Measure latency, gas throughput and snapshot size").dependOn(&b.addRunArtifact(bench).step);

    const freestanding = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });
    const wasm = b.addExecutable(.{ .name = "freestanding", .root_module = module(b, "examples/freestanding.zig", freestanding, optimize, null) });
    wasm.root_module.addImport("turret", b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = freestanding,
        .optimize = optimize,
    }));
    wasm.entry = .disabled;
    wasm.rdynamic = true;
    b.step("check-wasm", "Compile the core for wasm32-freestanding").dependOn(&wasm.step);
}

fn module(
    b: *std.Build,
    path: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    turret: ?*std.Build.Module,
) *std.Build.Module {
    const m = b.createModule(.{ .root_source_file = b.path(path), .target = target, .optimize = optimize });
    if (turret) |dependency| m.addImport("turret", dependency);
    return m;
}
