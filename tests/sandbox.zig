//! Scripts that try to get out, to use more than they were given, or to learn
//! a secret. Each table row is one attempt.

const std = @import("std");
const turret = @import("turret");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const Data = turret.data.Data;
const Engine = turret.engine.Engine;
const Limits = turret.vm.Limits;
const SecretHandle = turret.data.SecretHandle;
const Vm = turret.vm.Vm;
const bytecode = turret.bytecode;
const compile = turret.compiler.compile;
const snapshot = turret.snapshot;
const tool = turret.registry;

const PASSWORD = "correct-horse-battery";

const Vault = struct {
    pub const docs = .{
        .key = "Get a key",
        .keys = "Get keys in a structure",
        .use = "Use a key, and leak it by mistake",
        .explain = "Fail with the key in the message",
        .wait = "Wait under a name that has the key",
        .echo = "Give back a value",
        .text = "Take text",
    };
    pub fn key(_: *tool.Call) SecretHandle {
        return .fromName("key");
    }
    pub fn keys(call: *tool.Call) !struct { all: []const SecretHandle, main: SecretHandle } {
        const all = try call.arena.dupe(SecretHandle, &.{ .fromName("key"), .fromName("key") });
        return .{ .all = all, .main = .fromName("key") };
    }
    pub fn use(call: *tool.Call, args: struct { key: SecretHandle }) ![]const u8 {
        return std.fmt.allocPrint(call.arena, "used {s}", .{try call.secret(args.key)});
    }
    pub fn explain(call: *tool.Call, args: struct { key: SecretHandle }) !void {
        return call.fail("bad key {s}", .{try call.secret(args.key)});
    }
    pub fn wait(call: *tool.Call, args: struct { key: SecretHandle }) !tool.Outcome(Data) {
        return .{ .@"suspend" = try std.fmt.allocPrint(call.arena, "for {s}", .{try call.secret(args.key)}) };
    }
    pub fn echo(_: *tool.Call, args: struct { v: Data }) Data {
        return args.v;
    }
    pub fn text(_: *tool.Call, args: struct { t: []const u8 }) []const u8 {
        return args.t;
    }
};

const registry: tool.Registry = .init(.{ .vault = Vault });

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    secrets: tool.Secrets,

    fn init() !Fixture {
        var f: Fixture = .{ .arena = .init(testing.allocator), .secrets = .init(testing.allocator) };
        errdefer f.deinit();
        _ = try f.secrets.put("key", PASSWORD);
        return f;
    }

    fn deinit(f: *Fixture) void {
        f.arena.deinit();
        f.secrets.deinit();
    }

    fn engine(f: *Fixture) Engine {
        return .{ .gpa = testing.allocator, .registry = registry, .secrets = &f.secrets };
    }

    /// The result or the error, followed by the log.
    fn run(f: *Fixture, source: []const u8, limits: Limits) ![]const u8 {
        const a = f.arena.allocator();
        const report = try f.engine().exec(a, source, limits);
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, switch (report.outcome) {
            .done, .failed => |text| text,
            .suspended => |s| s.wait_key,
        });
        for (report.logs) |line| try out.print(a, "\n{s}", .{line});
        try testing.expect(report.gas_used <= limits.gas);
        return out.items;
    }

    fn expectStart(f: *Fixture, source: []const u8, limits: Limits, expected: []const u8) !void {
        const text = try f.run(source, limits);
        errdefer std.debug.print("{s}\n-> {s}\n", .{ source, text });
        try testing.expect(std.mem.startsWith(u8, text, expected));
    }
};

const Row = struct { []const u8, []const u8 };

test "resources end, and no catch helps" {
    var f: Fixture = try .init();
    defer f.deinit();
    const rows = [_]Row{
        .{ "while true { }", "OutOfGas" },
        .{ "while true { try { fail(1) } catch { } }", "OutOfGas" },
        .{ "for i in 0..9223372036854775807 { }", "OutOfGas" },
        .{ "let xs = [1]\nfor x in xs { push(xs, 0)\npop(xs)\nxs[0] = 1\nif len(xs) < 3 { push(xs, x) } }\nwhile true { }", "OutOfGas" },
        .{ "let s = repeat(\"ab\", 9000)\nwhile true { s.index_of(\"ba\" + s) }", "OutOfGas" },
        .{ "let x = [1]\nfor i in 0..40 { x = [x, x] }\nto_json(x)", "OutOfGas" },
        .{ "let x = [1]\nlet y = [1]\nfor i in 0..40 { x = [x, x]\ny = [y, y] }\nx == y", "OutOfGas" },
        .{ "let xs = []\nwhile true { push(xs, [xs]) }", "OutOfMemory" },
        .{ "let s = \"x\"\nwhile true { s += s }", "OutOfMemory" },
        .{ "let s = [1]\nwhile true { s += s }", "OutOfMemory" },
        .{ "let r = {}\nlet i = 0\nwhile true { i += 1\nr[`k${i}`] = i }", "OutOfMemory" },
        .{ "let f = null\nwhile true { let g = f\nf = () => g }", "OutOfMemory" },
        .{ "while true { log(\"a line of the log\") }", "OutOfMemory" },
        .{ "repeat(\"x\", 9223372036854775807)", "OutOfMemory" },
        .{ "repeat(\"abc\", 4294967296)", "OutOfMemory" },
        .{ "range(9223372036854775807)", "OutOfMemory" },
        .{ "range(-9223372036854775807, 9223372036854775807)", "OutOfMemory" },
        .{ "split(repeat(\"a\", 20000), \"\")", "OutOfMemory" },
        .{ "let xs = range(200).map(x => repeat(\"a\", 100))\nxs.join(repeat(\"b\", 1000))", "OutOfMemory" },
        .{ "replace(repeat(\"a\", 1000), \"a\", repeat(\"b\", 1000))", "OutOfMemory" },
        .{ "from_json(\"[\" + repeat(\"0,\", 9000) + \"0]\")", "OutOfMemory" },
        .{ "let xs = range(1000)\nflat(range(100).map(x => xs))", "OutOfMemory" },
        .{ "fn f() { return f() }\nf()", "CallStackOverflow" },
        .{ "fn f(n) { return g(n) + 1 }\nfn g(n) { return f(n) + 1 }\nf(1)", "CallStackOverflow" },
        .{ "let f = null\nf = x => [x].map(f)\nf(1)", "CallStackOverflow" },
        .{ "fn f(x) { return sort_by([x], f) }\nf(1)", "CallStackOverflow" },
    };
    const limits: Limits = .{ .gas = 300_000, .memory = 64 * 1024 };
    for (rows) |row| {
        try f.expectStart(row[0], limits, row[1]);
        // The same inside `try`. Functions are hoisted within it.
        const caught = try std.fmt.allocPrint(f.arena.allocator(), "try {{\n{s}\n}} catch e {{ return \"caught\" }}\n\"after\"", .{row[0]});
        try f.expectStart(caught, limits, row[1]);
    }
    // Neither can a small stack or few frames.
    try f.expectStart("fn f() { return f() }\ntry { f() } catch { 1 }", .{ .frames = 1 }, "CallStackOverflow");
    try f.expectStart("fn f() { let a = 1\nlet b = 2\nreturn [a, b, f()] }\ntry { f() } catch { 1 }", .{ .stack = 40 }, "CallStackOverflow");
    try f.expectStart("[1, 2, 3, 4, 5, 6]", .{ .stack = 4 }, "LimitExceeded");
    try f.expectStart("1", .{ .gas = 0 }, "OutOfGas");
    try f.expectStart("1", .{ .memory = 0, .frames = 0, .stack = 0 }, "LimitExceeded");
}

test "too many variables is not the host running out of memory" {
    var f: Fixture = try .init();
    defer f.deinit();
    var source: std.ArrayList(u8) = .empty;
    for (0..17_000) |i| try source.print(f.arena.allocator(), "let a{d}=1\n", .{i});
    try f.expectStart(source.items, .{}, "LimitExceeded");
}

// Work that takes long must cost much. Counted in runs of the loop body, as
// clocks differ.
test "expensive work costs gas" {
    var f: Fixture = try .init();
    defer f.deinit();
    const fields = "let r = {}\nfor i in 0..64 { r[`some_quite_long_field_name_number_${i}`] = i }\n";
    const comment = "#" ++ @as([200_000]u8, @splat('x')) ++ "\n";
    // Setup, body, and the most runs that 100,000 units may pay for.
    const rows = [_]struct { []const u8, []const u8, usize }{
        // Searching for a similar name.
        .{ fields, "try { r.some_quite_long_field_name_numbr_zzzz } catch { }", 25 },
        // Finding the line of an error.
        .{ comment, "try { fail(1) } catch { }", 600 },
        // The remainder of a huge number by a tiny one.
        .{ "let x = 1.5e308\nlet y = 3.1e-308\n", "x % y", 5000 },
        // Numbers that are hard to round.
        .{ "let s = \"2.2250738585072011360574097967091319759348195463516456e-308\"\n", "num(s)", 900 },
        .{ "let s = \"[\" + repeat(\"2.22507385850720113605740979670913197593,\", 100) + \"1]\"\n", "from_json(s)", 12 },
        // A table is built for each match.
        .{ "let s = repeat(\"abcde\", 1000)\n", "split(s, \"abcde\")", 12 },
        .{ "let s = repeat(\"abcde\", 1000)\n", "replace(s, \"abcde\", \"x\")", 12 },
        .{ "let s = repeat(\"a\", 100000)\nlet n = repeat(\"a\", 50000) + \"b\"\n", "contains(s, n)", 1 },
        .{ "let s = repeat(\"\\u{e9}\", 50000)\n", "s[49999]", 20 },
        .{ "let a = range(2000)\nlet b = range(2000)\n", "a == b", 50 },
        .{ "let a = range(500)\n", "unique(a)", 1 },
        .{ "let a = repeat(\"a\", 500000)\nlet b = repeat(\"a\", 500000)\n", "a == b", 15 },
    };
    const engine = f.engine();
    for (rows) |row| {
        const a = f.arena.allocator();
        const source = try std.fmt.allocPrint(a, "{s}while true {{ log(1)\n{s} }}", .{ row[0], row[1] });
        const setup = try engine.exec(a, row[0], .{});
        const report = try engine.exec(a, source, .{ .gas = setup.gas_used + 100_000 });
        errdefer std.debug.print("{s}: {d} runs\n", .{ row[1], report.logs.len });
        try testing.expect(std.mem.startsWith(u8, report.outcome.failed, "OutOfGas"));
        try testing.expect(report.logs.len <= row[2]);
    }
}

test "a handle stays opaque" {
    var f: Fixture = try .init();
    defer f.deinit();
    const attempts = [_][]const u8{
        "str(k)",                      "`${k}`",               "\"\" + k",              "k + \"\"",                 "k + k",
        "k + 1",                       "[k] + 1",              "to_json(k)",            "to_json([{ a: k }])",      "`${[k]}`",
        "str({ k })",                  "log(k)",               "log(\"a\", [k])",       "fail(k)",                  "fail([k])",
        "k == k",                      "k == \"a\"",           "k != 1",                "[k] == [k]",               "{ a: k } == { a: k }",
        "k < k",                       "k > 1",                "sort([k])",             "sort([k, k])",             "sort_by([1, 2], x => k)",
        "min(k)",                      "min([k])",             "max(k, k)",             "sum([k])",                 "contains([k], k)",
        "contains([\"a\"], k)",        "index_of([k], k)",     "unique([k, k])",        "group_by([k], x => x)",    "join([k])",
        "join([1], k)",                "len(k)",               "keys(k)",               "values(k)",                "entries(k)",
        "has(k, \"a\")",               "get(k, \"a\")",        "merge(k, {})",          "slice(k, 0)",              "split(k, \"\")",
        "split(\"a\", k)",             "trim(k)",              "upper(k)",              "replace(k, \"a\", \"b\")", "replace(\"a\", \"a\", k)",
        "repeat(k, 1)",                "repeat(\"a\", k)",     "starts_with(k, \"a\")", "starts_with(\"a\", k)",    "num(k)",
        "from_json(k)",                "floor(k)",             "round(1, k)",           "range(k)",                 "flat(k)",
        "reverse(k)",                  "k[0]",                 "k.name",                "[1][k]",                   "({ a: 1 })[k]",
        "let r = {}\nr[k] = 1",        "k.a = 1",              "k()",                   "-k",                       "!k",
        "k ? 1 : 2",                   "k && true",            "if k { }",              "for x in k { }",           "for i in 0..k { }",
        "push(k, 1)",                  "remove({ a: 1 }, k)",  "return k",              "return [k]",               "return { a: [{ b: k }] }",
        "let f = () => k\nreturn f()", "[1].map(x => k)",      "return [k, k][1]",      "return merge({ k }, {})",  "return entries({ a: k })",
        "vault.text({ t: k })",        "vault.echo({ v: k })", "return vault.keys()",   "k.sum()",                  "reduce([k, k], (a, b) => a + b, \"\")",
    };
    for (attempts) |attempt| {
        const a = f.arena.allocator();
        const plain = try f.run(try std.fmt.allocPrint(a, "let k = vault.key()\n{s}", .{attempt}), .{});
        errdefer std.debug.print("{s}\n-> {s}\n", .{ attempt, plain });
        try testing.expect(std.mem.find(u8, plain, "Error at ") != null or std.mem.find(u8, plain, "SecretEscape at ") != null or
            std.mem.find(u8, plain, "InvalidArguments at ") != null or
            std.mem.startsWith(u8, plain, "NotAFunction at "));
        try expectClean(plain);
        // The error text that the script itself sees.
        if (std.mem.find(u8, attempt, "return") != null) continue;
        const caught = try f.run(try std.fmt.allocPrint(a, "let k = vault.key()\ntry {{\n{s}\n}} catch e {{ return e }}", .{attempt}), .{});
        try expectClean(caught);
    }
    // What a script may do with one.
    try f.expectStart("let k = vault.key()\ntype(k) + str([k].len()) + str(k == null) + str(k ?? 1 == null)", .{}, "SecretEscape");
    try f.expectStart("let k = vault.key()\n[type(k), len([k]), k == null, k != null, (k ?? 1) == null]", .{}, "[\"secret\",1,false,true,false]");
    try f.expectStart("let s = vault.keys()\nvault.use({ key: [s.main, s.all[1]].reverse()[0] })", .{}, "\"used [redacted]\"");
}

/// Neither the bytes nor the number of the handle.
fn expectClean(text: []const u8) !void {
    try testing.expect(std.mem.find(u8, text, PASSWORD) == null);
    try testing.expect(std.mem.find(u8, text, PASSWORD[0..9]) == null);
    const number = @backingInt(SecretHandle.fromName("key"));
    var buffer: [32]u8 = undefined;
    for ([_][]const u8{
        try std.fmt.bufPrint(&buffer, "{d}", .{number}),
        try std.fmt.bufPrint(buffer[20..], "{x}", .{@as(u32, @truncate(number))}),
    }) |digits| try testing.expect(std.mem.find(u8, text, digits) == null);
}

test "a handle cannot be forged" {
    var f: Fixture = try .init();
    defer f.deinit();
    const number: i64 = @bitCast(@backingInt(SecretHandle.fromName("key")));
    const forged = [_][]const u8{
        try std.fmt.allocPrint(f.arena.allocator(), "{d}", .{number}), "\"key\"",       "null", "{ secret: 1 }",
        "from_json(\"{\\\"secret\\\":1}\")",                           "[vault.key()]",
    };
    for (forged) |value| {
        const text = try f.run(try std.fmt.allocPrint(f.arena.allocator(), "let x = {s}\nvault.use({{ key: x }})", .{value}), .{});
        errdefer std.debug.print("{s}\n-> {s}\n", .{ value, text });
        try testing.expect(std.mem.startsWith(u8, text, "TypeError at 2:"));
        try testing.expect(std.mem.find(u8, text, "must be secret") != null);
    }
}

test "the bytes of a secret are removed from everything a tool says" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.expectStart("vault.use({ key: vault.key() })", .{}, "\"used [redacted]\"");
    try f.expectStart("try { vault.explain({ key: vault.key() }) } catch e { return e.message }", .{}, "\"`vault.explain`: bad key [redacted]\"");
    const script = "let k = vault.key()\nlet r = null\ntry { r = vault.wait({ key: k }) } catch e { r = e }\nlog(r)\n[r, vault.use({ key: k })]";
    try f.expectStart(script, .{}, "for [redacted]");

    // The answer comes from outside, and so may have one too.
    const engine = f.engine();
    const waiting = (try engine.exec(a, script, .{})).outcome.suspended;
    try testing.expect(std.mem.find(u8, waiting.snapshot, PASSWORD) == null);
    const answers = [_]struct { turret.engine.Answer, []const u8 }{
        .{ .{ .value = .{ .list = &.{.{ .string = "<" ++ PASSWORD ++ ">" }} } }, "[[\"<[redacted]>\"],\"used [redacted]\"]" },
        .{ .{ .value = .{ .record = &.{.{ .name = PASSWORD, .value = .null }} } }, "[{\"[redacted]\":null},\"used [redacted]\"]" },
        .{ .{ .failed = PASSWORD }, "[{\"code\":\"ToolFailed\",\"message\":\"[redacted]\",\"line\":3},\"used [redacted]\"]" },
    };
    for (answers) |answer| {
        const report = try engine.@"resume"(a, waiting.snapshot, waiting.wait_key, answer[0]);
        try testing.expectEqualStrings(answer[1], report.outcome.done);
        for (report.logs) |line| try expectClean(line);
    }
}

test "wrong types are errors a script can catch" {
    var f: Fixture = try .init();
    defer f.deinit();
    const values = [_][]const u8{ "null", "true", "1", "1.5", "\"a\"", "[1]", "{ a: 1 }", "(x => x)", "len", "vault.key()" };
    const uses = [_][]const u8{
        "x + y",            "x - y",                   "x * y",                   "x / y",          "x % y",            "x == y",             "x != y",           "x < y",
        "x >= y",           "x && y",                  "x || y",                  "x ?? y",         "-x",               "!x",                 "x[y]",             "x.a",
        "x?.a",             "x(y)",                    "x.a = y",                 "x[y] = y",       "x[y] += 1",        "`${x}${y}`",         "for a in x { }",   "for a in x..y { break }",
        "x ? 1 : 2",        "let z = [x, y].sort()",   "let z = [x, y].unique()", "x.map(y)",       "x.filter(y)",      "x.push(y)",          "x.split(y)",       "x.join(y)",
        "x.repeat(y)",      "x.slice(y)",              "x.slice(0, y)",           "x.get(y)",       "x.has(y)",         "let z = x.merge(y)", "x.remove(y)",      "x.contains(y)",
        "x.index_of(y)",    "let z = x.sort_by(y)",    "x.group_by(y)",           "x.reduce(y, x)", "max(x, y)",        "range(x, y, 1)",     "x.round(y)",       "x.pop()",
        "let z = x.flat()", "let z = x.reverse()",     "x.entries()",             "x.from_json()",  "x.num()",          "x.abs()",            "x.sqrt()",         "x.len()",
        "x.sum()",          "let z = x.replace(y, x)", "fail(x)",                 "log(x, y)",      "x.starts_with(y)", "let z = x.upper()",  "let z = x.trim()", "x.type()",
    };
    for (values) |x| for (values) |y| {
        // One program for all uses. An uncaught error would end it early.
        var source: std.ArrayList(u8) = .empty;
        const a = f.arena.allocator();
        try source.print(a, "let id = z => z\nlet make = () => id({s})\nlet other = () => id({s})\nlet n = 0\n", .{ x, y });
        for (uses) |use| try source.print(a, "try {{ let x = make()\nlet y = other()\n{s}\nn += 1 }} catch e {{ if type(e.message) == \"string\" && len(e.code) > 0 {{ n += 1 }} }}\n", .{use});
        try source.appendSlice(a, "n");
        const text = try f.run(source.items, .{});
        errdefer std.debug.print("{s} {s}\n-> {s}\n", .{ x, y, text });
        try testing.expect(std.mem.startsWith(u8, text, std.fmt.comptimePrint("{d}", .{uses.len})));
        try expectClean(text);
    };
}

test "integer edges" {
    var f: Fixture = try .init();
    defer f.deinit();
    const max = "9223372036854775807";
    const min = "-9223372036854775808";
    const rows = [_]Row{
        .{ max ++ " + 1", "MathError" },
        .{ min ++ " - 1", "MathError" },
        .{ max ++ " * 2", "MathError" },
        .{ "let x = " ++ min ++ "\n-x", "MathError" },
        .{ min ++ " / -1", "MathError" },
        .{ min ++ " % -1", "0" },
        .{ "abs(" ++ min ++ ")", "MathError" },
        .{ "1 / 0", "MathError" },
        .{ "1 % 0", "MathError" },
        .{ "1.5 % 0.0", "MathError" },
        .{ "1e308 * 10", "MathError" },
        .{ "sum([" ++ max ++ ", 1])", "MathError" },
        .{ "sum([1e308, 1e308])", "MathError" },
        .{ "round(1e308, 15)", "1e308" },
        .{ "round(" ++ max ++ ", 15)", max },
        .{ "round(1.5, 16)", "ValueError" },
        .{ "round(1.5, -1)", "ValueError" },
        .{ "round(1.5, " ++ min ++ ")", "ValueError" },
        .{ "floor(1e300)", "1e300" },
        .{ "floor(9223372036854775807.0)", "9223372036854776" },
        .{ "\"abc\".slice(" ++ min ++ ", " ++ max ++ ")", "\"abc\"" },
        .{ "[1, 2].slice(" ++ max ++ ")", "[]" },
        .{ "[1, 2].slice(-1, " ++ min ++ ")", "[]" },
        .{ "[1][" ++ max ++ "]", "IndexError" },
        .{ "[1][" ++ min ++ "]", "IndexError" },
        .{ "[1][1e300]", "TypeError" },
        .{ "\"a\"[4294967296]", "IndexError" },
        .{ "get([1], 4294967296)", "null" },
        .{ "let xs = [1]\nremove(xs, 4294967296)", "IndexError" },
        .{ "let xs = [1]\nxs[" ++ max ++ "] = 1", "IndexError" },
        .{ "range(" ++ max ++ ", " ++ min ++ ", " ++ min ++ ")", "[" ++ max ++ ",-1]" },
        .{ "range(" ++ min ++ ", " ++ max ++ ", " ++ max ++ ")", "[" ++ min ++ ",-1," ++ "9223372036854775806]" },
        .{ "range(0, 5, 0)", "ValueError" },
        .{ "let n = 0\nfor i in 9223372036854775805..=" ++ max ++ " { n += 1 }\nn", "3" },
        .{ "let n = 0\nfor i in " ++ max ++ ".." ++ min ++ " { n += 1 }\nn", "0" },
        .{ "repeat(\"\", " ++ max ++ ")", "\"\"" },
        .{ "repeat(\"a\", -1)", "ValueError" },
        .{ "num(\"9223372036854775808\")", "9223372036854776" },
        .{ "num(\"1e999\")", "null" },
        .{ "num(\"nan\")", "null" },
        .{ "num(\"0x10\")", "null" },
        .{ "num(\"1_0\")", "null" },
        .{ "from_json(\"1e999\")", "ValueError" },
        .{ max ++ " == 9223372036854775807.0", "false" },
        .{ max ++ " < 9223372036854775807.0", "true" },
        .{ "9223372036854775808", "SyntaxError" },
        .{ "1e999", "SyntaxError" },
        .{ "\"\\u{110000}\"", "SyntaxError" },
        .{ "\"\\ud800\"", "SyntaxError" },
    };
    for (rows) |row| try f.expectStart(row[0], .{}, row[1]);
}

// Values that contain themselves, or are deeper than the host accepts.
test "cycles and depth" {
    var f: Fixture = try .init();
    defer f.deinit();
    const rows = [_]Row{
        .{ "xs", "ValueError" },
        .{ "to_json(xs)", "ValueError" },
        .{ "`${xs}`", "ValueError" },
        .{ "xs == [xs]", "ValueError" },
        .{ "contains(xs, [xs])", "ValueError" },
        .{ "unique([xs, [xs]])", "ValueError" },
        .{ "vault.echo({ v: xs })", "ValueError" },
        .{ "log(xs)", "ValueError" },
        .{ "from_json(repeat(\"[\", 100000))", "ValueError" },
        .{ "xs == xs", "ValueError" },
        .{ "len(flat(xs))", "1" },
    };
    for (rows) |row| {
        const source = try std.fmt.allocPrint(f.arena.allocator(), "let xs = []\npush(xs, xs)\n{s}", .{row[0]});
        try f.expectStart(source, .{}, row[1]);
    }
}

// Nothing in a message can break the lines of a protocol or of a terminal
// report beyond what the author wrote.
test "hostile text comes out as valid UTF-8" {
    var f: Fixture = try .init();
    defer f.deinit();
    const long = &@as([400]u8, @bitCast(@as([100][4]u8, @splat("\u{1F600}".*))));
    const rows = [_][]const u8{
        "fail(\"" ++ long ++ long ++ long ++ "\")",
        "({ a: 1 })[\"" ++ long ++ "\"]",
        "({ \"" ++ long ++ "\": 1 }).b",
        "let r = {}\nr[\"" ++ long ++ "\"]",
        "vault.nope" ++ long,
        "\"" ++ long ++ "\" - 1",
        "vault.echo({ \"" ++ long ++ "\": 1 })",
        "\xff",
        "\"\xe2\x82\"",
        "\"\\\xc3\xa9\"",
    };
    for (rows) |source| {
        const text = try f.run(source, .{});
        errdefer std.debug.print("{f} ({d})\n", .{ std.ascii.hexEscape(text, .lower), text.len });
        try testing.expect(std.unicode.utf8ValidateSlice(text));
        try testing.expect(text.len < 4000);
    }
}

// A host error code may be longer than the buffer for it.
test "a long error code is cut between characters" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const module = (try compile(a, "try { vault.key() } catch e { return e }", registry.signatures)).module;
    var vm: Vm = try .init(testing.allocator, &module, .{});
    defer vm.deinit();
    _ = try vm.run(a);
    try vm.replyError("a" ++ @as([100]u8, @bitCast(@as([50][2]u8, @splat("\u{e9}".*)))), "\xff");
    const event = try vm.run(a);
    try testing.expect(std.unicode.utf8ValidateSlice(event.done.get("code").?.string));
}

const workout =
    \\let r = { name: "x", items: [] }
    \\fn note(k, v) { r[k] = v
    \\  return r }
    \\for i in 0..6 {
    \\  let label = `item ${i} \u{e9}`
    \\  push(r.items, { label, tags: split("a,b,c", ","), next: () => label + str(i) })
    \\}
    \\note("upper", r.items.map(x => upper(x.label)))
    \\note("sorted", sort_by(r.items, x => -len(x.label) * 10 + len(x.tags)).map(x => x.label))
    \\note("json", from_json(to_json(r.items.map(x => x.tags))))
    \\note("entries", entries(merge({ a: "1" + "2", b: [3] }, { c: "z".repeat(5) })))
    \\note("keys", keys(r) + values({ q: reverse(range(5)) }))
    \\note("text", replace(join(r.upper, "; "), "ITEM", "it") + slice(r.upper[0], 1, 3))
    \\note("groups", group_by(["aa", "b", "cc"], x => len(x)))
    \\note("unique", unique(flat([r.keys, ["a", "a"]])))
    \\try { r.missing } catch e { note("error", [e.message, e.line]) }
    \\note("echo", vault.echo({ v: [r.json, "\u{1F600}"] }))
    \\let out = r.items.map(x => (x.next)())
    \\remove(r, "items")
    \\log(out, r.echo[1][0])
    \\return [r, out, trim("  a b "), lower("ABC"), r.text[2]]
;

// Collects at every place where the script allocates, by trying every
// limit. A value that the collector missed would change the result.
test "the memory limit changes nothing but the end" {
    var f: Fixture = try .init();
    defer f.deinit();
    const expected = try testing.allocator.dupe(u8, try f.run(workout, .{}));
    defer testing.allocator.free(expected);
    errdefer std.debug.print("{s}\n", .{expected});
    try testing.expect(expected[0] == '[');
    var least: ?u32 = null;
    var memory: u32 = 0;
    while (memory < 24_000) : (memory += 8) {
        _ = f.arena.reset(.retain_capacity);
        const kept = try f.run(workout, .{ .memory = memory });
        if (std.mem.startsWith(u8, kept, "OutOfMemory")) {
            // More memory never hurts.
            try testing.expectEqual(null, least);
            continue;
        }
        if (least == null) least = memory;
        try testing.expectEqualStrings(expected, kept);
    }
    try testing.expect(least != null);
}

test "every gas limit ends cleanly" {
    var f: Fixture = try .init();
    defer f.deinit();
    const engine = f.engine();
    const whole = try engine.exec(f.arena.allocator(), workout, .{ .memory = 32 * 1024 });
    for (0..whole.gas_used) |gas| {
        _ = f.arena.reset(.retain_capacity);
        const report = try engine.exec(f.arena.allocator(), workout, .{ .gas = gas, .memory = 32 * 1024 });
        try testing.expect(std.mem.startsWith(u8, report.outcome.failed, "OutOfGas"));
        try testing.expectEqual(gas, report.gas_used);
    }
    const exact = try engine.exec(f.arena.allocator(), workout, .{ .gas = whole.gas_used, .memory = 32 * 1024 });
    try testing.expect(exact.outcome == .done);
}

test "hostile sources compile or fail within bounds" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const max = 256 * 1024;
    const units = [_][]const u8{
        "(",         "[",      "{",  "!",      "-",   "not ",    "`${", "x=>",       "({a:", "f(", "if true{", "fn f(){", "true?", "1+", "a.",     "a[0]",    "try{}catch{}\n", "match(",
        "let a=1\n", "x=>x\n", "/*", "\"\\u{", "1..", "{a:1}\n", "a??", ".map(str)", "\\",   "'",  "e9",       "#\n",     ";",     ",",  "vault.", "return ", "else ",
    };
    for (units) |unit| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const source = try a.alloc(u8, max - max % unit.len);
        var i: usize = 0;
        while (i < source.len) : (i += unit.len) @memcpy(source[i..][0..unit.len], unit);
        switch (try compile(a, source, registry.signatures)) {
            .module => {},
            .failed => |d| try testing.expect(!std.mem.eql(u8, d.code, "InternalError")),
        }
    }
}

test "the same input gives the same bytes" {
    var f: Fixture = try .init();
    defer f.deinit();
    const engine = f.engine();
    const a = f.arena.allocator();
    const source = workout ++ "\n";
    const first = try engine.exec(a, source, .{});
    const second = try engine.exec(a, source, .{});
    try testing.expectEqualStrings(first.outcome.done, second.outcome.done);
    try testing.expectEqual(first.gas_used, second.gas_used);
    const waits = "let xs = [{ a: 1 }, \"\\u{e9}\"]\nlet f = () => xs\nvault.wait({ key: vault.key() })\nf()";
    const one = (try engine.exec(a, waits, .{})).outcome.suspended.snapshot;
    const two = (try engine.exec(a, waits, .{})).outcome.suspended.snapshot;
    try testing.expectEqualSlices(u8, one, two);
}

fn functions(arena: Allocator, count: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..count) |_| try out.appendSlice(arena, "x=>x\n");
    return out.items;
}

test "a small script cannot make the host write or allocate a lot" {
    var f: Fixture = try .init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.expectStart(try functions(a, 50_000), .{}, "LimitExceeded");
    try f.expectStart(try functions(a, 100), .{}, "TypeError");

    var engine = f.engine();
    engine.max_result = 1000;
    const report = try engine.exec(a, "for i in 0..500 { log(\"0123456789\") }\nlog(repeat(\"x\", 1000000))", .{});
    try testing.expectEqual(91, report.logs.len);
    try testing.expectEqualStrings("... and 411 more lines; the log is over 1000 bytes", report.logs[90]);
    // Shared data is written once per reference.
    try f.expectStart("let x = [repeat(\"a\", 1000)]\nfor i in 0..20 { x = [x, x] }\nx", .{ .gas = 100_000_000 }, "ValueError");
    try f.expectStart("repeat(\"\\u0001\", 100000)", .{}, "ResultTooLarge");
}

const Harness = struct {
    f: Fixture,
    server: turret.mcp.Server,

    fn init(h: *Harness) !void {
        h.f = try .init();
        h.server = .{ .engine = h.f.engine(), .store = .{ .gpa = testing.allocator }, .name = "test", .version = "0" };
    }

    fn deinit(h: *Harness) void {
        h.server.store.deinit();
        h.f.deinit();
    }

    /// Calls a tool and returns the whole answer, which is one line.
    fn call(h: *Harness, name: []const u8, args: []const Data.Field) ![]const u8 {
        const a = h.f.arena.allocator();
        var line: std.Io.Writer.Allocating = .init(a);
        try turret.data.writeJson(.{ .record = &.{
            .{ .name = "jsonrpc", .value = .{ .string = "2.0" } },
            .{ .name = "id", .value = .{ .string = "a\nb" } },
            .{ .name = "method", .value = .{ .string = "tools/call" } },
            .{ .name = "params", .value = .{ .record = &.{ .{ .name = "name", .value = .{ .string = name } }, .{ .name = "arguments", .value = .{ .record = args } } } } },
        } }, &line.writer);
        const answer = (try h.server.handle(a, line.written())).?;
        for (answer) |c| try testing.expect(c >= 0x20);
        try expectClean(answer);
        try testing.expectEqualStrings("a\nb", (try turret.data.parseJson(a, answer)).get("id").?.string);
        return answer;
    }

    fn exec(h: *Harness, script: []const u8) ![]const u8 {
        return h.call("exec", &.{.{ .name = "script", .value = .{ .string = script } }});
    }

    fn @"resume"(h: *Harness, handle: []const u8, wait_key: []const u8) ![]const u8 {
        return h.call("resume", &.{ .{ .name = "snapshot", .value = .{ .string = handle } }, .{ .name = "wait_key", .value = .{ .string = wait_key } } });
    }
};

test "no text breaks the framing" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const hostile = "\n\r\x00\x1b[2J\"}\n{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{}}\n\u{2028}";
    const text: Data = .{ .string = hostile };
    var literal: std.Io.Writer.Allocating = .init(h.f.arena.allocator());
    try turret.data.writeJson(text, &literal.writer);
    inline for (.{ "{s}", "fail({s})", "log({s})", "vault.text({{ t: {s} }})", "({{ a: 1 }})[{s}]", "vault.text({{ {s}: 1 }})" }) |format| {
        _ = try h.exec(try std.fmt.allocPrint(h.f.arena.allocator(), format, .{literal.written()}));
    }
    _ = try h.exec(hostile);
    _ = try h.call("discover", &.{.{ .name = "query", .value = text }});
    _ = try h.call("exec", &.{.{ .name = hostile, .value = text }});
    _ = try h.@"resume"(hostile, hostile);
    const unknown = try h.call(hostile, &.{});
    try testing.expect(std.mem.find(u8, unknown, "unknown tool") != null);
}

test "a snapshot handle names nothing else and works once" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const key: snapshot.Key = @splat(3);
    h.server.engine.key = &key;
    h.server.store.directory = .{ .io = testing.io, .dir = tmp.dir };
    const refused = "no script is suspended";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "x", .data = "outside" });
    for ([_][]const u8{ "", "x", "../x", "/etc/passwd", "0123456789ABCDEF0123456789ABCDEF", "../../../../../../../../../../xx", "0123456789abcdef0123456789abcde\x00", "0123456789abcdef0123456789abcdef.snapshot" }) |handle| {
        try testing.expect(std.mem.find(u8, try h.@"resume"(handle, "k"), refused) != null);
    }

    const script = "vault.wait({ key: vault.key() })\nvault.text({ t: \"ran\" })";
    const answer = try h.exec(script);
    const mark = "\\\"snapshot\\\":\\\"";
    const handle = answer[std.mem.find(u8, answer, mark).? + mark.len ..][0..32];
    try testing.expect(std.mem.find(u8, try h.@"resume"(handle, "for x"), "wait key") != null);
    try testing.expect(std.mem.find(u8, try h.@"resume"(handle, "for [redacted]"), "ran") != null);
    try testing.expect(std.mem.find(u8, try h.@"resume"(handle, "for [redacted]"), refused) != null);

    // Somebody who can write to the directory still lacks the key.
    const a = h.f.arena.allocator();
    var forger = h.f.engine();
    forger.key = null;
    const forged = (try forger.exec(a, script, .{})).outcome.suspended.snapshot;
    const id = (try h.server.store.put(forged)).?;
    try testing.expect(std.mem.find(u8, try h.@"resume"(&id, "for [redacted]"), "damaged or was not made by this host") != null);
}
