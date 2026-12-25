//! Uses turret as a package: registers tools, runs scripts, hits a limit,
//! gets a bad call refused, and carries a snapshot from one engine to another.

const std = @import("std");
const turret = @import("turret");
const Call = turret.registry.Call;
const Engine = turret.engine.Engine;
const Outcome = turret.registry.Outcome;

const Math = struct {
    pub const docs = .{ .add = "Add two integers", .later = "Double an integer, once someone has the answer" };

    pub fn add(_: *Call, args: struct { a: i64, b: i64 }) !i64 {
        return std.math.add(i64, args.a, args.b);
    }

    pub fn later(_: *Call, _: struct { n: i64 }) Outcome(i64) {
        return .{ .@"suspend" = "math:later" };
    }
};

const key: [32]u8 = @splat(7);

fn newEngine(gpa: std.mem.Allocator) Engine {
    return .{ .gpa = gpa, .registry = .init(.{ .math = Math }), .key = &key };
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const first = newEngine(init.gpa);

    const sum = try first.exec(arena, "return { total: math.add({ a: 2, b: 40 }) }", .{});
    try expectDone("{\"total\":42}", sum);

    const endless = try first.exec(arena, "while true { }", .{ .gas = 1000 });
    try expectFailed("OutOfGas", endless);

    const misspelled = try first.exec(arena, "math.ad({ a: 1, b: 2 })", .{});
    try expectFailed("math.add", misspelled);

    const waiting = switch ((try first.exec(arena, "let n = 1\nreturn n + math.later({ n: 20 })", .{})).outcome) {
        .suspended => |suspended| suspended,
        else => return error.NotSuspended,
    };
    const second = newEngine(init.gpa);
    const resumed = try second.@"resume"(arena, waiting.snapshot, waiting.wait_key, .{ .value = .{ .int = 40 } });
    try expectDone("41", resumed);

    const damaged = try arena.dupe(u8, waiting.snapshot);
    damaged[damaged.len / 2] ^= 1;
    const refused = try second.@"resume"(arena, damaged, waiting.wait_key, .{ .value = .{ .int = 40 } });
    try expectFailed("damaged", refused);
}

fn expectDone(expected: []const u8, report: turret.engine.Report) !void {
    switch (report.outcome) {
        .done => |json| if (std.mem.eql(u8, expected, json)) return,
        else => {},
    }
    std.debug.print("expected {s}, got {any}\n", .{ expected, report.outcome });
    return error.UnexpectedOutcome;
}

fn expectFailed(expected: []const u8, report: turret.engine.Report) !void {
    switch (report.outcome) {
        .failed => |text| if (std.mem.find(u8, text, expected) != null) return,
        else => {},
    }
    std.debug.print("expected a failure with `{s}`, got {any}\n", .{ expected, report.outcome });
    return error.UnexpectedOutcome;
}
