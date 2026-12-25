//! `zig build bench` prints the numbers in the README.

const std = @import("std");
const turret = @import("turret");
const Allocator = std.mem.Allocator;
const Signature = turret.types.Signature;
const Vm = turret.vm.Vm;

const signatures = [_]Signature{.{
    .name = "ci.wait",
    .params = &.{.{ .name = "id", .type = .{ .int = .{} } }},
    .returns = .{ .record = &.{ .{ .name = "id", .type = .{ .int = .{} } }, .{ .name = "ok", .type = .bool } } },
}};

const small =
    \\let results = []
    \\for id in 0..8 {
    \\  let build = ci.wait({ id: id })
    \\  if build.ok { push(results, `build ${build.id} passed`) }
    \\}
    \\return { passed: len(results), results }
;
const workloads = [_]struct { name: []const u8, source: []const u8 }{
    .{ .name = "integer loop", .source = "let t = 0; for i in 0..2000000 { t = (t * 31 + i) % 1000003 } return t" },
    .{ .name = "fib(27) calls", .source = "fn fib(n) { return n < 2 ? n : fib(n - 1) + fib(n - 2) } return fib(27)" },
    .{ .name = "list map/filter", .source = "let n = 0; for r in 0..200 { n += len(range(1000).map(x => x * 2).filter(x => x % 3 == 0)) } return n" },
    .{ .name = "strings and records", .source = "let seen = {}; for i in 0..100000 { let k = `k${i % 50}`; seen[k] = get(seen, k, 0) + 1 } return len(seen)" },
};
const limits: turret.vm.Limits = .{ .gas = 1 << 40 };

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    const arena = arena_state.allocator();
    var buffer: [4096]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), io, &buffer);
    const out = &stdout.interface;

    for (workloads) |workload| {
        // The best of several runs is the one the machine disturbed least.
        var best: u64 = std.math.maxInt(u64);
        var gas: u64 = 0;
        for (0..7) |_| {
            _ = arena_state.reset(.retain_capacity);
            const module = try compile(arena, workload.source);
            var vm: Vm = try .init(std.heap.smp_allocator, module, limits);
            defer vm.deinit();
            const start = now(io);
            _ = try vm.run(arena);
            best = @min(best, now(io) - start);
            gas = limits.gas - vm.gas;
        }
        try out.print("{s}: {d} gas in {d:.2} ms, {d:.0} M gas/s\n", .{
            workload.name, gas, ms(best), @as(f64, @floatFromInt(gas)) * 1e3 / @as(f64, @floatFromInt(best)),
        });
    }

    const rounds = 2000;
    const samples = try std.heap.smp_allocator.alloc(u64, rounds);
    for (samples) |*sample| {
        _ = arena_state.reset(.retain_capacity);
        const start = now(io);
        var vm: Vm = try .init(std.heap.smp_allocator, try compile(arena, small), .{});
        defer vm.deinit();
        while (true) switch (try vm.run(arena)) {
            .call => |call| try vm.reply(try reply(arena, call.args)),
            .done => break,
        };
        sample.* = now(io) - start;
    }
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    try out.print("exec, compile and 8 tool calls: median {d:.1} us, p99 {d:.1} us\n", .{ us(samples[rounds / 2]), us(samples[rounds * 99 / 100]) });

    var size: usize = 0;
    for (samples) |*sample| {
        _ = arena_state.reset(.retain_capacity);
        var vm: Vm = try .init(std.heap.smp_allocator, try compile(arena, small), .{});
        for (0..5) |_| {
            const call = (try vm.run(arena)).call;
            try vm.reply(try reply(arena, call.args));
        }
        _ = try vm.run(arena);
        const start = now(io);
        const bytes = try turret.snapshot.freeze(arena, &vm, &signatures, "build-5", null);
        vm.deinit();
        const opened = try turret.snapshot.open(bytes, null);
        var thawed = try turret.snapshot.thaw(std.heap.smp_allocator, opened, try compile(arena, opened.source), &signatures, "build-5", .{});
        sample.* = now(io) - start;
        thawed.deinit();
        size = bytes.len;
    }
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    try out.print("snapshot: {d} bytes, of which {d} are the source; save and restore: median {d:.1} us\n", .{ size, small.len, us(samples[rounds / 2]) });
    try out.flush();
}

fn compile(arena: Allocator, source: []const u8) !*const turret.bytecode.Module {
    const module = try arena.create(turret.bytecode.Module);
    module.* = (try turret.compiler.compile(arena, source, &signatures)).module;
    return module;
}

fn reply(arena: Allocator, args: turret.data.Data) !turret.data.Data {
    return .{ .record = try arena.dupe(turret.data.Data.Field, &.{
        .{ .name = "id", .value = args.get("id").? },
        .{ .name = "ok", .value = .{ .bool = true } },
    }) };
}

fn now(io: std.Io) u64 {
    return @intCast(std.Io.Clock.awake.now(io).nanoseconds);
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

fn us(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e3;
}
