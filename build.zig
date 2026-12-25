const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const turret = b.addModule("turret", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const test_step = b.step("test", "Run all tests");
    const stdio_step = b.step("test-mcp", "Run the MCP test against the binary");
    test_step.dependOn(stdio_step);
    const exe = addSuites(b, target, optimize, turret, test_step, stdio_step);

    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Serve the example tools over MCP on stdio").dependOn(&run.step);

    const fast = module(b, "examples/bench.zig", target, .ReleaseFast, rootModule(b, target, .ReleaseFast));
    const bench = b.addExecutable(.{ .name = "bench", .root_module = fast });
    b.step("bench", "Measure latency, gas throughput and snapshot size").dependOn(&b.addRunArtifact(bench).step);

    // The core imports nothing from an operating system. `mcp` does, and is
    // left out because nothing in the example refers to it.
    const wasm = b.addExecutable(.{
        .name = "freestanding",
        .root_module = freestandingModule(b, .{ .cpu_arch = .wasm32, .os_tag = .freestanding }, optimize),
    });
    wasm.entry = .disabled;
    wasm.rdynamic = true;
    const wasm_step = b.step("check-wasm", "Compile the core for wasm32-freestanding");
    wasm_step.dependOn(&wasm.step);

    const native = b.addObject(.{
        .name = "freestanding",
        .root_module = freestandingModule(b, .{ .cpu_arch = .x86_64, .os_tag = .freestanding, .abi = .none }, optimize),
    });
    const native_step = b.step("check-freestanding", "Compile the core for x86_64-freestanding-none");
    native_step.dependOn(&native.step);

    // A separate build, so that it sees the package the way a dependent does.
    const consumer = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "run", "-j2" });
    consumer.setCwd(b.path("examples/consumer_smoke"));
    consumer.setName("consumer smoke");
    consumer.has_side_effects = true;
    const consumer_step = b.step("test-consumer", "Build and run a project that depends on this package");
    consumer_step.dependOn(&consumer.step);

    const audit = b.step("audit", "Run all tests in Debug and ReleaseSafe, and check the freestanding and consumer builds");
    for ([_]std.builtin.OptimizeMode{ .Debug, .ReleaseSafe }) |mode| {
        if (mode == optimize) {
            audit.dependOn(test_step);
        } else {
            _ = addSuites(b, target, mode, rootModule(b, target, mode), audit, audit);
        }
    }
    audit.dependOn(native_step);
    audit.dependOn(wasm_step);
    audit.dependOn(consumer_step);
}

/// Adds every test suite to `test_step`, and the one that drives the real
/// binary over pipes to `stdio_step`. Returns that binary.
fn addSuites(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    turret: *std.Build.Module,
    test_step: *std.Build.Step,
    stdio_step: *std.Build.Step,
) *std.Build.Step.Compile {
    const showcase = module(b, "examples/showcase.zig", target, optimize, turret);
    const exe = b.addExecutable(.{ .name = "turret", .root_module = module(b, "src/main.zig", target, optimize, turret) });
    exe.root_module.addImport("showcase", showcase);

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

    const stdio = module(b, "tests/mcp_stdio.zig", target, optimize, turret);
    const options = b.addOptions();
    options.addOptionPath("exe", exe.getEmittedBin());
    stdio.addOptions("options", options);
    stdio_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = stdio })).step);
    return exe;
}

fn rootModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    return module(b, "src/root.zig", target, optimize, null);
}

fn freestandingModule(b: *std.Build, query: std.Target.Query, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const target = b.resolveTargetQuery(query);
    return module(b, "examples/freestanding.zig", target, optimize, rootModule(b, target, optimize));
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
