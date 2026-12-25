//! A script that is frozen and restored at every capability call must behave
//! exactly like one that never stops, and no damaged snapshot may get through.

const std = @import("std");
const turret = @import("turret");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Data = turret.data.Data;
const Limits = turret.vm.Limits;
const Module = turret.bytecode.Module;
const Signature = turret.types.Signature;
const Vm = turret.vm.Vm;
const snapshot = turret.snapshot;

const signatures = [_]Signature{
    .{ .name = "job.wait", .params = &.{.{ .name = "id", .type = .any }}, .returns = .any },
    .{ .name = "job.token", .returns = .secret },
    .{ .name = "job.use", .params = &.{.{ .name = "token", .type = .secret }}, .returns = .string },
    .{ .name = "job.broken", .returns = .null },
};

fn compile(arena: Allocator, source: []const u8, tools: []const Signature) !*const Module {
    const module = try arena.create(Module);
    switch (try turret.compiler.compile(arena, source, tools)) {
        .module => |m| module.* = m,
        .failed => |d| {
            var out: std.Io.Writer.Allocating = .init(arena);
            try d.render(source, &out.writer);
            std.debug.print("{s}\n", .{out.written()});
            return error.TestScriptDoesNotCompile;
        },
    }
    return module;
}

const token: turret.data.SecretHandle = @fromBackingInt(0xDEAD_BEEF_0BAD_F00D);

fn answer(vm: *Vm, call: turret.vm.Call) !void {
    switch (call.capability) {
        0 => try vm.reply(call.args.get("id").?),
        1 => try vm.reply(.{ .secret = token }),
        2 => try vm.reply(.{ .string = if (call.args.get("token").?.secret == token) "accepted" else "refused" }),
        else => try vm.replyError("JobFailed", "the job was cancelled"),
    }
}

/// Everything a run shows to the outside: result or error, log, and gas.
fn outcome(arena: Allocator, vm: *Vm, data: ?Data) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    if (data) |d| try turret.data.writeJson(d, &out.writer) else {
        try out.writer.print("{s}: {s} @{d}", .{ vm.failure.code, vm.failure.message, vm.failure.position });
    }
    for (try vm.logs(arena)) |line| try out.writer.print("\nlog {s}", .{line});
    try out.writer.print("\ngas {d}", .{vm.gas});
    return out.written();
}

fn runStraight(arena: Allocator, source: []const u8, limits: Limits) ![]const u8 {
    var vm: Vm = try .init(testing.allocator, try compile(arena, source, &signatures), limits);
    defer vm.deinit();
    while (true) {
        const event = vm.run(arena) catch return outcome(arena, &vm, null);
        switch (event) {
            .done => |data| return outcome(arena, &vm, data),
            .call => |call| answer(&vm, call) catch return outcome(arena, &vm, null),
        }
    }
}

/// Like `runStraight`, but nothing except the snapshot bytes survives a call.
fn runInterrupted(arena: Allocator, source: []const u8, limits: Limits, freezes: *usize) ![]const u8 {
    var vm: Vm = try .init(testing.allocator, try compile(arena, source, &signatures), limits);
    defer vm.deinit();
    while (true) {
        const event = vm.run(arena) catch return outcome(arena, &vm, null);
        switch (event) {
            .done => |data| return outcome(arena, &vm, data),
            .call => |call| {
                const bytes = try snapshot.freeze(arena, &vm, &signatures, "key", null);
                const opened = try snapshot.open(bytes, null);
                const module = try compile(arena, opened.source, &signatures);
                var thawed = try snapshot.thaw(testing.allocator, opened, module, &signatures, "key", limits);
                // The restored state gives the same bytes again.
                {
                    errdefer thawed.deinit();
                    try testing.expectEqualSlices(u8, bytes, try snapshot.freeze(arena, &thawed, &signatures, "key", null));
                }
                vm.deinit();
                vm = thawed;
                freezes.* += 1;
                answer(&vm, call) catch return outcome(arena, &vm, null);
            },
        }
    }
}

const nested =
    \\let seen = []
    \\let total = 0
    \\fn visit(node, depth) {
    \\  let got = job.wait({ id: node })
    \\  total += got * depth
    \\  push(seen, `${depth}:${got}`)
    \\  if depth < 4 {
    \\    for child in [1, 2] { visit(node * 10 + child, depth + 1) }
    \\  }
    \\  return got
    \\}
    \\for i in 1..3 {
    \\  for j in [i, i + 1] {
    \\    if j == 9 { continue }
    \\    let r = visit(j, 1)
    \\    log("visited", r, total)
    \\  }
    \\}
    \\return { total, seen, last: seen[len(seen) - 1] }
;

const scripts = [_][]const u8{
    nested,
    // Suspends inside callbacks, with captured variables on both sides.
    \\let sum = 0
    \\let doubled = [1, 2, 3].map(x => { let y = job.wait({ id: x }); sum += y; return y * 2 })
    \\let kept = doubled.filter(x => job.wait({ id: x > 2 }))
    \\return { sum, doubled, kept, sorted: ["b", "a"].sort_by(s => job.wait({ id: s })) }
    ,
    // Suspends inside try, and the failure arrives after the restart.
    \\let out = []
    \\for i in 0..3 {
    \\  try { job.wait({ id: i }); if i == 1 { job.broken() } push(out, i) } catch e { push(out, e) }
    \\}
    \\job.broken()
    ,
    // Handles, shared and cyclic data, every kind of value.
    \\let t = job.token()
    \\let shared = { n: 1.5, s: "h\u00e9", big: -9223372036854775807, none: null, yes: true }
    \\let ring = [shared, shared, 1, t]
    \\push(ring, ring)
    \\let make = n => () => { n += 1; return n }
    \\let counter = make(10)
    \\counter()
    \\job.wait({ id: 0 })
    \\ring[0].n = 2
    \\return [job.use({ token: ring[3] }), ring[1].n, ring[4][4][0].s, counter(), shared]
    ,
    // Runs out of gas at the same place.
    \\let i = 0
    \\while true { i += job.wait({ id: 1 }); if i > 40 { while true { i += 1 } } }
    ,
};

test "interrupted runs equal straight runs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var freezes: usize = 0;
    for (scripts) |source| {
        const limits: Limits = .{ .gas = 200_000, .memory = 64 << 10 };
        const straight = try runStraight(arena, source, limits);
        try testing.expectEqualStrings(straight, try runInterrupted(arena, source, limits, &freezes));
        try testing.expectEqualStrings(straight, try runStraight(arena, source, limits));
    }
    try testing.expect(freezes > 100);
    try testing.expectEqualStrings(
        "[\"accepted\",2,\"h\u{e9}\",12,{\"n\":2,\"s\":\"h\u{e9}\",\"big\":-9223372036854775807,\"none\":null,\"yes\":true}]",
        std.mem.sliceTo(try runStraight(arena, scripts[3], .{}), '\n'),
    );
}

test "memory limits and collections do not depend on restarts" {
    // Makes garbage and live data around each call, so that collections happen
    // at different physical sizes. Every limit must give the same outcome.
    const source =
        \\let live = []
        \\for i in 0..60 {
        \\  let junk = repeat(`${i}`, 40)
        \\  let got = job.wait({ id: { text: junk, i } })
        \\  push(live, got.text + "!")
        \\  for j in 0..i { junk = junk + "x" }
        \\}
        \\return len(join(live))
    ;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var failed: usize = 0;
    var passed: usize = 0;
    var memory: u32 = 1024;
    while (memory < 24 << 10) : (memory += 488) {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        const limits: Limits = .{ .memory = memory };
        var freezes: usize = 0;
        const straight = try runStraight(arena, source, limits);
        try testing.expectEqualStrings(straight, try runInterrupted(arena, source, limits, &freezes));
        if (std.mem.startsWith(u8, straight, "OutOfMemory")) failed += 1 else passed += 1;
    }
    try testing.expect(failed > 3 and passed > 3);
}

const Frozen = struct { bytes: []u8, module: *const Module };

/// The nested script at its tenth call.
fn freezeNested(arena: Allocator, key: ?*const snapshot.Key) !Frozen {
    const module = try compile(arena, nested, &signatures);
    var vm: Vm = try .init(testing.allocator, module, small);
    defer vm.deinit();
    for (0..9) |_| try answer(&vm, (try vm.run(arena)).call);
    _ = try vm.run(arena);
    return .{ .bytes = try snapshot.freeze(arena, &vm, &signatures, "build-42", key), .module = module };
}

const small: Limits = .{ .memory = 32 << 10, .stack = 1024, .frames = 32 };

fn restore(frozen: Frozen, bytes: []const u8, key: ?*const snapshot.Key, wait_key: []const u8, max: Limits) snapshot.Error!void {
    var vm = try snapshot.thaw(testing.allocator, try snapshot.open(bytes, key), frozen.module, &signatures, wait_key, max);
    vm.deinit();
}

test "damaged snapshots are refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const frozen = try freezeNested(arena, null);
    const bytes = frozen.bytes;
    try restore(frozen, bytes, null, "build-42", small);

    // Every shorter length, and every single changed bit.
    for (0..bytes.len) |len| {
        if (restore(frozen, bytes[0..len], null, "build-42", small)) return error.TestAcceptedTruncated else |err| switch (err) {
            error.Truncated => {},
            else => return err,
        }
    }
    for (0..bytes.len * 8) |bit| {
        const mask = @as(u8, 1) << @intCast(bit % 8);
        bytes[bit / 8] ^= mask;
        defer bytes[bit / 8] ^= mask;
        try testing.expect(std.meta.isError(restore(frozen, bytes, null, "build-42", small)));
    }
    const longer = try std.mem.concat(arena, u8, &.{ bytes, "x" });
    try testing.expectError(error.InvalidSnapshot, restore(frozen, longer, null, "build-42", small));

    bytes[0] = 'X';
    try testing.expectError(error.BadMagic, restore(frozen, bytes, null, "build-42", small));
    bytes[0] = 'T';
    bytes[4] = 9;
    try testing.expectError(error.UnsupportedVersion, restore(frozen, bytes, null, "build-42", small));
    bytes[4] = 1;
    bytes[bytes.len / 2] ^= 1;
    try testing.expectError(error.ChecksumMismatch, restore(frozen, bytes, null, "build-42", small));
}

test "snapshots belong to one wait key, program and set of limits" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const frozen = try freezeNested(arena, null);
    try testing.expectError(error.WrongWaitKey, restore(frozen, frozen.bytes, null, "build-43", small));
    try testing.expectError(error.WrongWaitKey, restore(frozen, frozen.bytes, null, "", small));
    try testing.expectError(error.LimitsExceeded, restore(frozen, frozen.bytes, null, "build-42", .{ .gas = 1, .memory = 32 << 10 }));
    try testing.expectError(error.LimitsExceeded, restore(frozen, frozen.bytes, null, "build-42", .{ .memory = 1024 }));

    const other: Frozen = .{ .bytes = frozen.bytes, .module = try compile(arena, "return job.wait({ id: 1 })", &signatures) };
    try testing.expectError(error.ProgramMismatch, restore(other, frozen.bytes, null, "build-42", small));

    // A capability the script uses has changed its signature.
    var changed = signatures;
    changed[0].returns = .string;
    const opened = try snapshot.open(frozen.bytes, null);
    try testing.expectError(error.ProgramMismatch, snapshot.thaw(testing.allocator, opened, try compile(arena, opened.source, &changed), &changed, "build-42", small));

    // New capabilities that it does not use make no difference.
    const more = [_]Signature{.{ .name = "alpha.first" }} ++ signatures;
    var vm = try snapshot.thaw(testing.allocator, opened, try compile(arena, opened.source, &more), &more, "build-42", small);
    defer vm.deinit();
    try testing.expectEqual(1, vm.module.capabilities[vm.pending.?].index);
}

test "keyed snapshots need the key" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const key: snapshot.Key = @splat(7);
    const wrong: snapshot.Key = @splat(8);
    const keyed = try freezeNested(arena, &key);
    try restore(keyed, keyed.bytes, &key, "build-42", small);
    try testing.expectError(error.ChecksumMismatch, restore(keyed, keyed.bytes, &wrong, "build-42", small));
    try testing.expectError(error.ChecksumMismatch, restore(keyed, keyed.bytes, null, "build-42", small));
    const plain = try freezeNested(arena, null);
    try testing.expectError(error.ChecksumMismatch, restore(plain, plain.bytes, &key, "build-42", small));
}

test "forged snapshots are refused or harmless" {
    // The attacker can compute the checksum here, so only the checks of
    // `thaw` and the type checks of the machine stand in the way.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const frozen = try freezeNested(arena_state.allocator(), null);
    var run_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer run_arena.deinit();
    var random: std.Random.DefaultPrng = .init(1);
    const r = random.random();
    const forged = try arena_state.allocator().dupe(u8, frozen.bytes);
    const body = forged.len - 32;
    // Leave the source alone, or nearly every change is a program mismatch.
    const first = 12 + nested.len + 2 + 9 + 32;
    var accepted: usize = 0;
    for (0..20_000) |_| {
        _ = run_arena.reset(.retain_capacity);
        @memcpy(forged, frozen.bytes);
        for (0..r.intRangeAtMost(usize, 1, 3)) |_| {
            const at = r.intRangeLessThan(usize, first, body);
            forged[at] = if (r.boolean()) r.int(u8) else forged[at] ^ (@as(u8, 1) << r.int(u3));
        }
        std.crypto.hash.sha2.Sha256.hash(forged[0..body], forged[body..][0..32], .{});
        const opened = try snapshot.open(forged, null);
        var vm = snapshot.thaw(testing.allocator, opened, frozen.module, &signatures, "build-42", .{ .memory = 64 << 10 }) catch continue;
        defer vm.deinit();
        accepted += 1;
        vm.gas = @min(vm.gas, 5000);
        vm.reply(.{ .int = 1 }) catch continue;
        for (0..50) |_| switch (vm.run(run_arena.allocator()) catch break) {
            .call => |call| answer(&vm, call) catch break,
            .done => break,
        };
    }
    try testing.expect(accepted > 100);
}

test "a script cannot reach the log through a forged snapshot" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = "log(\"a\")\nlet xs = [\"b\"]\njob.wait({ id: 1 })\npush(xs, 1)\nlen(xs)";
    const module = try compile(arena, source, &signatures);
    var vm: Vm = try .init(testing.allocator, module, small);
    defer vm.deinit();
    _ = try vm.run(arena);
    const bytes = try snapshot.freeze(arena, &vm, &signatures, "k", null);

    // Skip the header, the source, the wait key and the program hash, and then
    // the pending call, four limits, the gas and the size of the heap.
    var at: usize = 12 + 1 + source.len + 2 + 32;
    for (0..7) |_| {
        while (bytes[at] & 0x80 != 0) at += 1;
        at += 1;
    }
    const count = bytes[at];
    const log = bytes[at + 1];
    try testing.expect(count >= 2 and count < 0x80 and log < count);
    const body = bytes.len - 32;
    for (0..count + 1) |number| {
        bytes[at + 1] = @intCast(number);
        std.crypto.hash.sha2.Sha256.hash(bytes[0..body], bytes[body..][0..32], .{});
        var other = snapshot.thaw(testing.allocator, try snapshot.open(bytes, null), module, &signatures, "k", small) catch |err| {
            try testing.expectEqual(error.InvalidSnapshot, err);
            try testing.expect(number != log);
            continue;
        };
        defer other.deinit();
        try testing.expectEqual(log, number);
    }
}
