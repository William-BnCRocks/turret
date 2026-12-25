//! Seeded random tests. Nothing here may crash, leak, hang, or depend on
//! whether a script was interrupted. To search longer, change `SEED` and
//! `SCALE`.

const std = @import("std");
const turret = @import("turret");
const Allocator = std.mem.Allocator;
const Random = std.Random;
const Writer = std.Io.Writer;
const testing = std.testing;
const bytecode = turret.bytecode;
const compiler = turret.compiler;
const snapshot = turret.snapshot;
const Builtin = turret.builtins.Builtin;
const Data = turret.data.Data;
const Limits = turret.vm.Limits;
const Vm = turret.vm.Vm;
const parseJson = turret.data.parseJson;
const writeJson = turret.data.writeJson;
const tool = turret.registry;

const SEED = 1;
const SCALE = 1;

const Tools = struct {
    pub const docs = .{ .echo = "Give back", .wait = "Wait", .key = "Get a key", .use = "Use a key" };
    pub fn echo(_: *tool.Call, args: struct { v: Data = .null }) Data {
        return args.v;
    }
    pub fn wait(_: *tool.Call, args: struct { id: []const u8 = "w" }) tool.Outcome(Data) {
        return .{ .@"suspend" = args.id };
    }
    pub fn key(_: *tool.Call) turret.data.SecretHandle {
        return .fromName("key");
    }
    /// Leaks on purpose. The engine has to clean the text.
    pub fn use(call: *tool.Call, args: struct { key: turret.data.SecretHandle }) ![]const u8 {
        return call.secret(args.key);
    }
};

const registry: tool.Registry = .init(.{ .t = Tools });
const PASSWORD = "correct-horse-battery";

/// What a run came to, as text, so that two runs can be compared.
const Outcome = struct {
    /// Everything a script or its author can see.
    text: []const u8,
    code: []const u8,
    gas: u64,
    calls: usize,
};

const Mode = enum { straight, restored };

/// Runs a program, answering calls from their arguments. With `restored`, the
/// machine goes through a snapshot at each call.
fn drive(arena: Allocator, module: *const bytecode.Module, limits: Limits, mode: Mode) !Outcome {
    var vm = Vm.init(testing.allocator, module, limits) catch return .{ .text = "", .code = "OutOfMemory", .gas = 0, .calls = 0 };
    defer vm.deinit();
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    var calls: usize = 0;
    const code: []const u8 = while (true) {
        const event = vm.run(arena) catch |err| {
            // Text that leaves the machine is always UTF-8.
            try testing.expect(std.unicode.utf8ValidateSlice(vm.failure.message));
            try testing.expect(std.unicode.utf8ValidateSlice(vm.failure.code));
            // The two runs of a memory sweep differ in the numbers.
            if (err != error.ScriptError) break @errorName(err);
            try w.print("{s}: {s} @{d}", .{ vm.failure.code, vm.failure.message, vm.failure.position });
            break try arena.dupe(u8, vm.failure.code);
        };
        switch (event) {
            .done => |data| {
                try writeJson(data, w);
                break "";
            },
            .call => |call| {
                calls += 1;
                if (mode == .restored) {
                    const bytes = try snapshot.freeze(arena, &vm, registry.signatures, "k", null);
                    const opened = try snapshot.open(bytes, null);
                    // Only hand-made bytecode can leave a cell among operands.
                    var restored = snapshot.thaw(testing.allocator, opened, module, registry.signatures, "k", limits) catch |err| {
                        if (err == error.InvalidSnapshot and module.source.len == 0) break "Unrestorable";
                        return err;
                    };
                    vm.deinit();
                    vm = restored;
                    restored = undefined;
                    try testing.expectEqualSlices(u8, bytes, try snapshot.freeze(arena, &vm, registry.signatures, "k", null));
                }
                const failed = if (call.capability == 1)
                    vm.replyError("Refused", "not today")
                else
                    vm.reply(switch (call.capability) {
                        0 => call.args.get("v") orelse call.args,
                        2 => .{ .secret = .fromName("key") },
                        else => .{ .string = "used" },
                    });
                failed catch |err| break @errorName(err);
            },
        }
    };
    for (try vm.logs(arena)) |line| {
        try testing.expect(std.unicode.utf8ValidateSlice(line));
        try w.print("\n{s}", .{line});
    }
    return .{ .text = out.written(), .code = code, .gas = vm.gas, .calls = calls };
}

fn expectSame(a: Outcome, b: Outcome) !void {
    try testing.expectEqualStrings(a.code, b.code);
    try testing.expectEqualStrings(a.text, b.text);
}

/// Whether the resources ran out, which depends on the limits.
fn ranOut(o: Outcome) bool {
    for ([_][]const u8{ "OutOfGas", "OutOfMemory", "Unrestorable" }) |code| if (std.mem.eql(u8, o.code, code)) return true;
    return std.mem.find(u8, o.text, "too large to leave") != null;
}

/// Runs a program with generous and with tight memory, interrupted and not.
fn check(arena: Allocator, r: Random, module: *const bytecode.Module, gas: u64) !Outcome {
    const roomy: Limits = .{ .gas = gas, .memory = 128 * 1024, .frames = 40, .stack = 8192 };
    const first = try drive(arena, module, roomy, .straight);
    const again = try drive(arena, module, roomy, .restored);
    if (!std.mem.eql(u8, again.code, "Unrestorable")) {
        try expectSame(first, again);
        try testing.expectEqual(first.gas, again.gas);
    }
    // Collections happen at other places here, but nobody may notice.
    var tight = roomy;
    tight.memory = r.intRangeAtMost(u32, 128, 6000);
    const small = try drive(arena, module, tight, .straight);
    const small_again = try drive(arena, module, tight, .restored);
    if (!std.mem.eql(u8, small_again.code, "Unrestorable")) {
        try expectSame(small, small_again);
        try testing.expectEqual(small.gas, small_again.gas);
    }
    if (!ranOut(first) and !ranOut(small)) try expectSame(first, small);
    return first;
}

/// Guards against a generator that only makes rejects.
fn expectMany(count: usize, least: usize) !void {
    errdefer std.debug.print("only {d}\n", .{count});
    try testing.expect(count >= least);
}

fn pick(r: Random, comptime T: type, items: []const T) T {
    return items[r.uintLessThan(usize, items.len)];
}

/// Compiles, and checks the shape of an error.
fn compile(arena: Allocator, source: []const u8) !?*bytecode.Module {
    switch (try compiler.compile(arena, source, registry.signatures)) {
        .module => |module| {
            const kept = try arena.create(bytecode.Module);
            kept.* = module;
            return kept;
        },
        .failed => |d| {
            errdefer std.debug.print("{s}: {s}\n", .{ d.code, d.message });
            try testing.expect(d.message.len != 0);
            try testing.expect(d.start <= d.end and d.end <= source.len);
            try testing.expect(!std.mem.eql(u8, d.code, "InternalError"));
            try testing.expect(std.unicode.utf8ValidateSlice(d.message));
            if (d.hint) |hint| try testing.expect(std.unicode.utf8ValidateSlice(hint));
            var out: Writer.Allocating = .init(arena);
            try d.render(source, &out.writer);
            return null;
        },
    }
}

const words = [_][]const u8{
    "let",             "const",           "fn",       "if",                  "else",   "while",    "for",      "in",       "break",    "continue", "return",               "try",           "catch",       "true",      "false", "null",
    "and",             "or",              "not",      "(",                   ")",      "[",        "]",        "{",        "}",        ",",        ";",                    ":",             ".",           "?.",        "?",     "=>",
    "..",              "..=",             "=",        "+=",                  "-=",     "??",       "||",       "&&",       "==",       "!=",       "<",                    ">=",            "+",           "-",         "*",     "/",
    "%",               "!",               "===",      "++",                  "...",    "`",        "${",       "`a${",     "}`",       "\"",       "'",                    "\"a\"",         "'b'",         "\\",        "\n",    "\n",
    "//",              "/*",              "*/",       "#",                   "x",      "y",        "f",        "xs",       "r",        "t",        "echo",                 "t.echo({v:1})", "t.wait()",    "key",       "0",     "1",
    "0x",              "1e",              "1.5",      "9223372036854775807", "1e308",  "_",        "len",      "push",     "map",      "filter",   "sort_by",              "str",           "keys",        "from_json", "log",   "fail",
    "range",           "var",             "function", "class",               "print",  "e",        "\u{e9}",   "\u{201c}", "\u{feff}", "@",        "$",                    "\x00",          "\\u{110000}", "\\ud800",   "x=>x",  "(a,b)=>",
    "fn(a){return a}", "for i in 0..3 {", "try {",    "} catch e {",         "if x {", "} else {", "let x = ", "x.a.b",    "xs[0]",    "r?.a",     "type(x) == \"array\"",
};

/// Scripts that use every part of the language and most of the library.
const corpus = [_][]const u8{
    "let xs = [3, 1, 2]\nlet out = []\nfor i, x in sort(xs) { if x % 2 == 0 { continue }\n push(out, `${i}:${x}`) }\nreturn { out, n: len(out), t: t.echo({ v: out }) }",
    "fn fib(n) { return n < 2 ? n : fib(n - 1) + fib(n - 2) }\nlet memo = {}\nfor i in 0..=9 { memo[str(i)] = fib(i) }\nlog(memo, sum(values(memo)))\nmemo.entries().filter(e => e.value > 3).map(e => e.key).join(\",\")",
    "let total = 0\nlet fs = [1, 2, 3].map(n => { return () => { total += n\n return total } })\nfor f in fs { f() }\ntry { fail(\"no\") } catch e { log(e.code, e.message, e.line) }\n[total, fs[0](), t.echo({ v: total })]",
    "let r = merge({ a: 1, \"b c\": [null, true, -1.5e3] }, { a: \"\\u00e9\\n\", d: { e: [] } })\nr.d.e = r?.x ?? 7\nr[\"z\"] = from_json(to_json(r))\nremove(r, \"a\")\nlet w = null\ntry { w = t.wait({ id: \"job\" }) } catch (e) { w = e }\nreturn { r, w }",
    "let s = \"The quick brown fox, \\u{1F600} caf\\u00e9\"\nlet parts = s.split(\" \").map(p => p.trim().upper())\nlet g = group_by(parts, p => len(p))\nreturn [parts.reverse(), g, s.slice(-4), s[21], s.index_of(\"caf\"), s.replace(\"o\", \"00\"), s.contains(\"fox\"), sort_by(keys(g), k => -num(k))]",
    "let k = t.key()\nlet xs = [k]\nlet u = t.use({ key: xs[0] })\nlet i = 0\nwhile i < 20 { i += 1\n if i > 15 || i == 13 && true { break } }\nlet q = [[1, 2], [3], []]\nreturn { u, i, f: flat(q), type: type(k), m: max(4, i), uniq: unique([1, 1.0, \"1\", [1], [1]]), r: round(2.345, 2) }",
    "fn even(n) { return n == 0 ? true : odd(n - 1) }\nfn odd(n) { return n == 0 ? false : even(n - 1) }\nlet a = [5, 3, 9]\na[0] *= 2\na[1] -= 1\nlet o = { n: { m: 1 } }\no.n.m += even(10) ? 1 : 0\nreduce(a, (x, y) => x + y, 0) + o.n.m + (find(a, x => x == 9) ?? 0) + (any(a, x => x > 9) ? 1 : 0) + num(\"0.5\")",
};

/// A run of letters and digits, or one other character.
fn randomWord(r: Random, text: []const u8) []const u8 {
    var start = r.uintLessThan(usize, text.len);
    var end = start + 1;
    if (!std.ascii.isAlphanumeric(text[start])) return text[start..end];
    while (start > 0 and std.ascii.isAlphanumeric(text[start - 1])) start -= 1;
    while (end < text.len and std.ascii.isAlphanumeric(text[end])) end += 1;
    return text[start..end];
}

fn randomSource(arena: Allocator, r: Random, kind: enum { bytes, soup, mutated }) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    switch (kind) {
        .bytes => for (0..r.uintLessThan(usize, 120)) |_| try out.append(arena, if (r.boolean()) r.int(u8) else r.intRangeAtMost(u8, 32, 126)),
        .soup => for (0..r.uintLessThan(usize, 60)) |_| {
            try out.appendSlice(arena, pick(r, []const u8, &words));
            if (r.uintLessThan(u8, 3) != 0) try out.append(arena, ' ');
        },
        .mutated => {
            try out.appendSlice(arena, pick(r, []const u8, &corpus));
            // Changes within the grammar: another name, number or operator.
            if (r.uintLessThan(u8, 3) != 0) {
                for (0..r.intRangeAtMost(usize, 1, 2)) |_| {
                    const old = randomWord(r, out.items);
                    const new = try arena.dupe(u8, randomWord(r, out.items));
                    const at = @intFromPtr(old.ptr) - @intFromPtr(out.items.ptr);
                    try out.replaceRange(arena, at, old.len, new);
                }
            } else for (0..r.intRangeAtMost(usize, 1, 4)) |_| {
                const at = r.uintLessThan(usize, out.items.len + 1);
                const len = r.uintLessThan(usize, @min(12, out.items.len - at) + 1);
                const from = r.uintLessThan(usize, out.items.len + 1);
                const piece = try arena.dupe(u8, out.items[from..][0..@min(out.items.len - from, r.uintLessThan(usize, 30))]);
                try out.replaceRange(arena, at, len, switch (r.uintLessThan(u8, 4)) {
                    0 => "",
                    1 => piece,
                    2 => pick(r, []const u8, &words),
                    else => &.{r.int(u8)},
                });
                if (out.items.len == 0) break;
            }
        },
    }
    return out.items;
}

test "random sources" {
    var prng: Random.DefaultPrng = .init(SEED);
    const r = prng.random();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ran: usize = 0;
    for (0..12000 * SCALE) |i| {
        _ = arena.reset(.retain_capacity);
        const source = try randomSource(a, r, switch (i % 4) {
            0 => .bytes,
            1 => .soup,
            else => .mutated,
        });
        errdefer std.debug.print("source {d}:\n{f}\n", .{ i, std.ascii.hexEscape(source, .lower) });
        const module = try compile(a, source) orelse continue;
        _ = try check(a, r, module, 3000);
        ran += 1;
    }
    try expectMany(ran, 500);
}

/// Writes programs that always compile. Most of them also run to the end.
const Generator = struct {
    r: Random,
    w: *Writer,
    /// Variables in scope, by kind. A name is its kind and its number.
    scope: std.ArrayList(Variable) = .empty,
    arena: Allocator,
    names: u32 = 0,
    budget: u32 = 60,
    in_loop: bool = false,
    in_function: bool = false,

    const Kind = enum { number, string, list, record, function, bool };
    const Variable = struct { kind: Kind, id: u32, constant: bool = false };
    const Error = error{ OutOfMemory, WriteFailed };

    fn roll(g: *Generator, n: u32) u32 {
        return g.r.uintLessThan(u32, n);
    }

    fn print(g: *Generator, comptime format: []const u8, args: anytype) Error!void {
        try g.w.print(format, args);
    }

    fn find(g: *Generator, kind: Kind, assignable: bool) ?u32 {
        const n = g.scope.items.len;
        if (n == 0) return null;
        const start = g.roll(@intCast(n));
        for (0..n) |i| {
            const v = g.scope.items[(start + i) % n];
            if (v.kind == kind and !(assignable and v.constant)) return v.id;
        }
        return null;
    }

    fn add(g: *Generator, kind: Kind, constant: bool) Error!u32 {
        g.names += 1;
        try g.scope.append(g.arena, .{ .kind = kind, .id = g.names, .constant = constant });
        return g.names;
    }

    fn spend(g: *Generator) bool {
        if (g.budget == 0) return false;
        g.budget -= 1;
        return true;
    }

    fn expr(g: *Generator, kind: Kind, depth: u32) Error!void {
        if (depth == 0 or g.roll(4) == 0) {
            if (g.find(kind, false)) |id| return g.print("v{d}", .{id});
        }
        const leaf = depth == 0;
        const d = depth -| 1;
        switch (kind) {
            .number => switch (if (leaf) g.roll(3) else g.roll(14)) {
                0 => try g.print("{d}", .{g.r.intRangeAtMost(i32, -9, 99)}),
                1 => try g.print("{d}", .{g.r.int(i40)}),
                2 => try g.print("{s}", .{pick(g.r, []const u8, &.{ "0.5", "1e3", "-2.25", "9223372036854775807", "0x1f", "1e300" })}),
                3, 4, 5 => {
                    try g.print("(", .{});
                    try g.expr(.number, d);
                    try g.print(" {s} ", .{pick(g.r, []const u8, &.{ "+", "-", "*", "/", "%" })});
                    try g.expr(.number, d);
                    try g.print(")", .{});
                },
                6 => try g.wrap("len(", .list, d, ")"),
                7 => try g.wrap("len(", .string, d, ")"),
                8 => try g.wrap("sum(", .list, d, ".filter(x => type(x) == \"number\"))"),
                9 => try g.wrap("(num(", .string, d, ") ?? 3)"),
                10 => {
                    try g.wrap("[", .number, d, ", ");
                    try g.wrap("", .number, d, "]");
                    try g.print(".{s}()", .{pick(g.r, []const u8, &.{ "max", "min", "sum" })});
                },
                11 => {
                    try g.wrap("", .function, d, "(");
                    try g.wrap("", .number, d, ")");
                },
                12 => try g.wrap("round(", .number, d, ", 2)"),
                else => {
                    try g.wrap("(", .bool, d, " ? ");
                    try g.wrap("", .number, d, " : ");
                    try g.wrap("", .number, d, ")");
                },
            },
            .string => switch (if (leaf) g.roll(2) else g.roll(11)) {
                0 => try g.print("\"{s}\"", .{pick(g.r, []const u8, &.{ "", "a", "b,c,d", "h\u{e9}llo", "\u{1F600}\u{1F600}", "\\n\\\"\\u0000", "12", "a longer text with several words" })}),
                1 => try g.print("'k{d}'", .{g.roll(5)}),
                2, 3 => {
                    try g.wrap("`<${", .number, d, "}");
                    try g.wrap("-${", .list, d, "}>`");
                },
                4 => {
                    try g.wrap("(", .string, d, " + ");
                    try g.wrap("", .string, d, ")");
                },
                5 => try g.wrap("str(", .record, d, ")"),
                6 => {
                    try g.wrap("slice(", .string, d, ", ");
                    try g.print("{d}, {d})", .{ g.r.intRangeAtMost(i32, -5, 5), g.r.intRangeAtMost(i32, -3, 9) });
                },
                7 => {
                    try g.wrap("", .list, d, ".map(x => str(x)).join(");
                    try g.wrap("", .string, 0, ")");
                },
                8 => {
                    try g.wrap("replace(", .string, d, ", \"a\", ");
                    try g.wrap("", .string, 0, ")");
                },
                9 => try g.wrap("upper(", .string, d, ")"),
                else => try g.wrap("repeat(", .string, d, ", 3)"),
            },
            .list => switch (if (leaf) 0 else g.roll(14)) {
                0, 1 => {
                    try g.print("[", .{});
                    for (0..g.roll(4)) |i| {
                        if (i != 0) try g.print(", ", .{});
                        try g.expr(pick(g.r, Kind, &.{ .number, .string, .bool }), d);
                    }
                    try g.print("]", .{});
                },
                2 => try g.wrap("split(", .string, d, ", \"\")"),
                3 => try g.wrap("keys(", .record, d, ")"),
                4 => try g.wrap("values(", .record, d, ")"),
                5 => try g.wrap("entries(", .record, d, ")"),
                6 => {
                    try g.wrap("(", .list, d, " + ");
                    try g.wrap("", .list, d, ")");
                },
                7 => try g.wrap("reverse(", .list, d, ")"),
                8 => try g.wrap("unique(", .list, d, ")"),
                9 => {
                    try g.wrap("sort_by(", .list, d, ", x => ");
                    try g.print("{s})", .{pick(g.r, []const u8, &.{ "len(str(x))", "str(x)", "1" })});
                },
                10 => try g.wrap("sort(", .list, d, ".map(x => to_json(x)))"),
                11 => try g.print("range({d}, {d}, {d})", .{ g.r.intRangeAtMost(i32, -9, 9), g.r.intRangeAtMost(i32, -9, 9), pick(g.r, i32, &.{ -2, -1, 1, 3 }) }),
                12 => {
                    try g.wrap("", .list, d, ".map((x, i) => [i, x])");
                    if (g.r.boolean()) try g.print(".flat()", .{});
                },
                else => try g.wrap("from_json(to_json(", .list, d, "))"),
            },
            .record => switch (if (leaf) 0 else g.roll(6)) {
                0, 1, 2 => {
                    try g.print("({{ ", .{});
                    const n = g.roll(4);
                    for (0..n) |i| {
                        try g.print("k{d}: ", .{i});
                        try g.expr(pick(g.r, Kind, &.{ .number, .string, .list }), d);
                        try g.print(", ", .{});
                    }
                    try g.print("}})", .{});
                },
                3 => {
                    try g.wrap("merge(", .record, d, ", ");
                    try g.wrap("", .record, d, ")");
                },
                4 => try g.wrap("group_by(", .list, d, ", x => type(x))"),
                else => try g.wrap("from_json(to_json(", .record, d, "))"),
            },
            .bool => switch (if (leaf) 0 else g.roll(8)) {
                0 => try g.print("{}", .{g.r.boolean()}),
                1, 2 => {
                    try g.wrap("(", .number, d, " ");
                    try g.print("{s} ", .{pick(g.r, []const u8, &.{ "<", "<=", ">", ">=", "==", "!=" })});
                    try g.wrap("", .number, d, ")");
                },
                3 => {
                    try g.wrap("(", .bool, d, " && ");
                    try g.wrap("", .bool, d, " || ");
                    try g.wrap("!", .bool, d, ")");
                },
                4 => {
                    try g.wrap("contains(", .list, d, ", ");
                    try g.wrap("", .number, d, ")");
                },
                5 => {
                    try g.wrap("(", .record, d, " == ");
                    try g.wrap("", .record, d, ")");
                },
                6 => try g.wrap("has(", .record, d, ", \"k1\")"),
                else => {
                    try g.wrap("", .list, d, ".any(x => x == ");
                    try g.wrap("", .string, 0, ")");
                },
            },
            .function => if (g.find(.function, false)) |id| {
                try g.print("v{d}", .{id});
            } else {
                const mark = g.scope.items.len;
                const x = try g.add(.number, false);
                try g.print("(v{d} => ", .{x});
                try g.expr(.number, d);
                try g.print(")", .{});
                g.scope.shrinkRetainingCapacity(mark);
            },
        }
    }

    fn wrap(g: *Generator, before: []const u8, kind: Kind, depth: u32, after: []const u8) Error!void {
        try g.w.writeAll(before);
        try g.expr(kind, depth);
        try g.w.writeAll(after);
    }

    fn block(g: *Generator, depth: u32) Error!void {
        const mark = g.scope.items.len;
        try g.print("{{\n", .{});
        for (0..1 + g.roll(3)) |_| try g.statement(depth);
        try g.print("}}", .{});
        g.scope.shrinkRetainingCapacity(mark);
    }

    fn statement(g: *Generator, depth: u32) Error!void {
        const may_nest = depth > 0 and g.spend();
        switch (if (may_nest) g.roll(20) else g.roll(11)) {
            0, 1, 2, 3 => {
                const kind = g.r.enumValue(Kind);
                const constant = g.roll(4) == 0;
                g.names += 1;
                const id = g.names;
                try g.print("{s} v{d} = ", .{ if (constant) "const" else "let", id });
                try g.expr(kind, 3);
                try g.scope.append(g.arena, .{ .kind = kind, .id = id, .constant = constant });
            },
            4 => {
                const kind = pick(g.r, Kind, &.{ .number, .string, .list });
                const id = g.find(kind, true) orelse return g.print("null\n", .{});
                try g.print("v{d} {s} ", .{ id, if (g.r.boolean()) "=" else "+=" });
                try g.expr(kind, 2);
            },
            5 => {
                const id = g.find(.record, false) orelse return g.print("null\n", .{});
                if (g.r.boolean()) try g.print("v{d}.k{d} = ", .{ id, g.roll(9) }) else {
                    try g.print("v{d}[", .{id});
                    try g.expr(.string, 1);
                    try g.print("] = ", .{});
                }
                try g.expr(pick(g.r, Kind, &.{ .number, .string, .list }), 2);
            },
            6 => {
                const id = g.find(.list, false) orelse return g.print("null\n", .{});
                switch (g.roll(4)) {
                    0, 1 => {
                        try g.print("push(v{d}, ", .{id});
                        try g.expr(pick(g.r, Kind, &.{ .number, .string, .record }), 2);
                        try g.print(")", .{});
                    },
                    2 => try g.print("pop(v{d})", .{id}),
                    else => try g.print("if len(v{0d}) > 1 {{ v{0d}[1] = v{0d}[0]\nremove(v{0d}, 0) }}", .{id}),
                }
            },
            7 => {
                try g.print("log(", .{});
                try g.expr(pick(g.r, Kind, &.{ .number, .string, .list, .record, .bool }), 2);
                try g.print(")", .{});
            },
            8, 9 => {
                const kind = pick(g.r, Kind, &.{ .number, .string, .list, .record });
                g.names += 1;
                const id = g.names;
                try g.print("let v{d} = t.echo({{ v: ", .{id});
                try g.expr(kind, 3);
                try g.print(" }})", .{});
                try g.scope.append(g.arena, .{ .kind = kind, .id = id });
            },
            10 => if (g.in_loop) {
                try g.wrap("if ", .bool, 1, if (g.r.boolean()) " { break }" else " { continue }");
            } else if (g.in_function) {
                try g.wrap("if ", .bool, 1, " { return ");
                try g.wrap("", .number, 1, " }");
            } else try g.expr(.number, 3),
            11, 12 => {
                try g.wrap("if ", .bool, 3, " ");
                try g.block(depth - 1);
                if (g.r.boolean()) {
                    try g.wrap(" else if ", .bool, 2, " ");
                    try g.block(depth - 1);
                }
                if (g.r.boolean()) {
                    try g.print(" else ", .{});
                    try g.block(depth - 1);
                }
            },
            13, 14, 15 => {
                const mark = g.scope.items.len;
                const outer = g.in_loop;
                switch (g.roll(3)) {
                    0 => {
                        const x = try g.add(.number, false);
                        try g.print("for v{d} in {d}..{s}{d} ", .{ x, g.roll(3), if (g.r.boolean()) "=" else "", g.roll(6) });
                    },
                    1 => {
                        g.names += 2;
                        const x = g.names;
                        try g.print("for v{d}, v{d} in slice(", .{ x, x - 1 });
                        try g.expr(.list, 2);
                        try g.print(", 0, 6) ", .{});
                        try g.scope.append(g.arena, .{ .kind = .number, .id = x });
                    },
                    else => {
                        g.names += 2;
                        const x = g.names;
                        try g.print("for v{d}, v{d} in ", .{ x, x - 1 });
                        try g.expr(.record, 2);
                        try g.print(" ", .{});
                        try g.scope.append(g.arena, .{ .kind = .string, .id = x });
                    },
                }
                g.in_loop = true;
                try g.block(depth - 1);
                g.in_loop = outer;
                g.scope.shrinkRetainingCapacity(mark);
            },
            16, 17 => {
                try g.print("try ", .{});
                try g.block(depth - 1);
                try g.print(" catch e {{ log(e.code, e.message)\n", .{});
                const mark = g.scope.items.len;
                try g.statement(0);
                g.scope.shrinkRetainingCapacity(mark);
                try g.print("}}", .{});
            },
            else => {
                g.names += 1;
                const id = g.names;
                const outer_loop = g.in_loop;
                const outer_function = g.in_function;
                g.in_loop = false;
                g.in_function = true;
                const mark = g.scope.items.len;
                const x = try g.add(.number, false);
                try g.print("fn v{d}(v{d}) {{\n", .{ id, x });
                for (0..g.roll(3)) |_| try g.statement(depth - 1);
                try g.wrap("return ", .number, 2, "\n}");
                g.scope.shrinkRetainingCapacity(mark);
                g.in_loop = outer_loop;
                g.in_function = outer_function;
                try g.scope.append(g.arena, .{ .kind = .function, .id = id });
            },
        }
        try g.print("\n", .{});
    }
};

fn generate(arena: Allocator, r: Random) ![]const u8 {
    var out: Writer.Allocating = .init(arena);
    var g: Generator = .{ .r = r, .w = &out.writer, .arena = arena };
    for (0..r.intRangeAtMost(usize, 3, 12)) |_| try g.statement(3);
    try g.print("return [", .{});
    for (g.scope.items) |v| if (v.kind != .function) try g.print("v{d}, ", .{v.id});
    try g.print("]", .{});
    return out.written();
}

test "generated programs" {
    var prng: Random.DefaultPrng = .init(SEED);
    const r = prng.random();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var finished: usize = 0;
    var calls: usize = 0;
    for (0..1800 * SCALE) |i| {
        _ = arena.reset(.retain_capacity);
        const source = try generate(a, r);
        errdefer std.debug.print("source {d}:\n{s}\n", .{ i, source });
        const module = try compile(a, source) orelse return error.GeneratedProgramRejected;
        const outcome = try check(a, r, module, 30_000);
        finished += @intFromBool(outcome.code.len == 0);
        calls += outcome.calls;
    }
    try expectMany(finished, 1000);
    try expectMany(calls, 1000);
}

/// Assembles random programs that the verifier accepts by construction, most
/// of which no compiler would produce.
const Assembler = struct {
    r: Random,
    arena: Allocator,
    constants: []const bytecode.Constant,
    functions: []bytecode.Function,

    fn function(s: *Assembler, index: usize) !void {
        const r = s.r;
        const f = &s.functions[index];
        var code: std.ArrayList(bytecode.Instruction) = .empty;
        var depths: std.ArrayList(u16) = .empty;
        var jumps: std.ArrayList(u32) = .empty;
        const length = r.intRangeAtMost(usize, 5, 60);
        // Something to work on in every slot.
        for (f.params..f.locals) |slot| {
            const make: bytecode.Instruction = switch (r.uintLessThan(u8, 6)) {
                0 => .{ .op = .make_list },
                1 => .{ .op = .make_record },
                2 => .{ .op = .push_const, .a = r.uintLessThan(u24, @intCast(s.constants.len)) },
                3 => .{ .op = .push_int, .a = r.uintLessThan(u24, 9) },
                4 => continue,
                else => .{ .op = .new_cell, .a = @intCast(slot) },
            };
            try code.append(s.arena, make);
            try depths.append(s.arena, 0);
            if (make.op == .new_cell) continue;
            try code.append(s.arena, .{ .op = .set_local, .a = @intCast(slot) });
            try depths.append(s.arena, 1);
        }
        var depth: usize = 0;
        while (code.items.len < length) {
            const op = r.enumValue(bytecode.Op);
            const slot: u24 = r.uintLessThan(u24, f.locals);
            var a: u24 = 0;
            var pop: usize = 0;
            var push: usize = 1;
            switch (op) {
                .push_null, .push_true, .push_false => {},
                .push_int => a = r.int(u24) >> r.uintLessThan(u5, 24),
                .push_const => a = r.uintLessThan(u24, @intCast(s.constants.len)),
                .push_fn, .closure => {
                    a = r.uintLessThan(u24, @intCast(s.functions.len));
                    const usable = for (s.functions[a].captures) |capture| {
                        if (op == .push_fn) break false;
                        switch (capture) {
                            .slot => |n| if (n >= f.locals) break false,
                            .capture => |n| if (n >= f.captures.len) break false,
                        }
                    } else true;
                    if (!usable) continue;
                },
                .get_local, .get_cell => a = slot,
                .new_cell => {
                    a = slot;
                    push = 0;
                },
                .set_local, .set_cell => {
                    a = slot;
                    pop = 1;
                    push = 0;
                },
                .get_capture, .set_capture => {
                    if (f.captures.len == 0) continue;
                    a = r.uintLessThan(u24, @intCast(f.captures.len));
                    pop = @intFromBool(op == .set_capture);
                    push = 1 - pop;
                },
                .pop => {
                    pop = 1;
                    push = 0;
                },
                .add, .sub, .mul, .div, .rem, .eq, .ne, .lt, .le, .gt, .ge, .get_index, .get_index_opt => pop = 2,
                .neg, .not, .check_bool => pop = 1,
                .set_index => {
                    pop = 3;
                    push = 0;
                },
                .get_field, .get_field_opt => {
                    a = r.uintLessThan(u24, 3);
                    pop = 1;
                },
                .set_field => {
                    a = r.uintLessThan(u24, 3);
                    pop = 2;
                    push = 0;
                },
                .make_list, .concat => {
                    a = r.uintLessThan(u24, 5);
                    pop = a;
                },
                .make_record => {
                    a = r.uintLessThan(u24, 3);
                    pop = 2 * a;
                },
                .iter_next, .range_next => {
                    const width: u24 = if (op == .iter_next) 4 else 3;
                    if (f.locals < width) continue;
                    a = r.uintLessThan(u24, f.locals - width + 1) | @as(u24, r.uintLessThan(u24, 2)) << 16;
                },
                .call, .call_flex => {
                    a = r.uintLessThan(u24, 4);
                    pop = a + 1;
                },
                .call_builtin => {
                    const builtin = r.enumValue(Builtin);
                    const info = builtin.info();
                    const count = r.intRangeAtMost(u24, info.min, @min(info.max, 4));
                    a = @backingInt(builtin) | count << 8;
                    pop = count;
                },
                .call_capability => {
                    a = r.uintLessThan(u24, 4);
                    pop = 1;
                },
                .jump, .jump_if_false, .jump_and, .jump_or, .jump_not_null => {
                    if (r.boolean()) continue;
                    pop = @intFromBool(op != .jump);
                    push = 0;
                },
                .ret => {
                    if (r.uintLessThan(u8, 4) != 0) continue;
                    pop = 1;
                    push = 0;
                },
            }
            if (depth < pop or depth - pop + push > 12) continue;
            switch (op) {
                .jump, .jump_if_false, .jump_and, .jump_or, .jump_not_null => {
                    const wanted = if (op == .jump_if_false) depth - 1 else depth;
                    a = @intCast(r.uintLessThan(usize, code.items.len + 1));
                    if (r.boolean() or a == code.items.len or depths.items[a] != wanted) try jumps.append(s.arena, @intCast(code.items.len));
                },
                else => {},
            }
            try code.append(s.arena, .{ .op = op, .a = a });
            try depths.append(s.arena, @intCast(depth));
            depth = depth - pop + push;
        }
        // Where jumps without a target end up: `pads + 2 * depth`.
        try code.appendSlice(s.arena, &.{ .{ .op = .push_null }, .{ .op = .ret } });
        try depths.appendSlice(s.arena, &.{ @intCast(depth), @intCast(depth + 1) });
        const pads = code.items.len;
        for (0..16) |d| {
            try code.appendSlice(s.arena, &.{ .{ .op = if (d == 0) .push_null else .pop }, .{ .op = .ret } });
            if (d == 1) code.items[code.items.len - 2].op = .push_true;
        }
        for (jumps.items) |at| {
            const instruction = &code.items[at];
            const wanted: usize = depths.items[at] - @intFromBool(instruction.op == .jump_if_false);
            instruction.a = @intCast(pads + 2 * wanted);
            // Land on a later instruction instead, if one fits.
            const later = r.uintLessThan(usize, pads - at) + at;
            if (later > at and depths.items[later] == wanted) instruction.a = @intCast(later);
        }
        var handlers: std.ArrayList(bytecode.Handler) = .empty;
        for (0..r.uintLessThan(usize, 4)) |_| {
            const start = r.uintLessThan(usize, pads - 1);
            const end = r.intRangeAtMost(usize, start + 1, pads);
            const depth_kept = std.mem.min(u16, depths.items[start..end]);
            const target = r.uintLessThan(usize, pads);
            try handlers.append(s.arena, .{
                .start = @intCast(start),
                .end = @intCast(end),
                .depth = depth_kept,
                .target = @intCast(if (depths.items[target] == depth_kept + 1) target else pads + 2 * (@as(usize, depth_kept) + 1)),
            });
        }
        const positions = try s.arena.alloc(u32, code.items.len);
        @memset(positions, 0);
        f.code = code.items;
        f.handlers = handlers.items;
        f.positions = positions;
    }

    fn module(arena: Allocator, r: Random) !*bytecode.Module {
        const constants: []const bytecode.Constant = &.{
            .{ .string = "a" },                .{ .string = "v" },     .{ .string = "code" },
            .{ .string = "h\u{e9}\u{1F600}" }, .{ .float = 1.5 },      .{ .float = -1e300 },
            .{ .int = std.math.minInt(i64) },  .{ .string = "" },      .{ .string = "[1,{\"a\":[2.5,\"\\u00e9\"]}]" },
            .{ .int = std.math.maxInt(i64) },  .{ .string = "a,b,a" }, .{ .int = -1 },
        };
        var s: Assembler = .{ .r = r, .arena = arena, .constants = constants, .functions = try arena.alloc(bytecode.Function, r.intRangeAtMost(usize, 1, 5)) };
        for (s.functions, 0..) |*f, i| {
            const params: u8 = if (i == 0) 0 else r.uintLessThan(u8, 3);
            const captures = try arena.alloc(bytecode.Capture, if (i == 0) 0 else r.uintLessThan(usize, 3));
            for (captures) |*capture| capture.* = if (r.uintLessThan(u8, 4) == 0) .{ .capture = 0 } else .{ .slot = r.uintLessThan(u16, 4) };
            f.* = .{ .name = "f", .params = params, .locals = params + r.intRangeAtMost(u16, 1, 7), .captures = captures, .code = &.{}, .positions = &.{} };
        }
        for (0..s.functions.len) |i| try s.function(i);
        const result = try arena.create(bytecode.Module);
        result.* = .{ .functions = s.functions, .constants = constants, .capabilities = &.{
            .{ .name = "t.echo", .index = 0 }, .{ .name = "t.wait", .index = 1 }, .{ .name = "t.key", .index = 2 }, .{ .name = "t.use", .index = 3 },
        } };
        return result;
    }
};

test "random bytecode" {
    var prng: Random.DefaultPrng = .init(SEED);
    const r = prng.random();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var verified: usize = 0;
    var calls: usize = 0;
    var finished: usize = 0;
    for (0..9000 * SCALE) |i| {
        _ = arena.reset(.retain_capacity);
        const module = try Assembler.module(a, r);
        errdefer {
            std.debug.print("module {d}:\n", .{i});
            var buffer: [16 * 1024]u8 = undefined;
            var w: Writer = .fixed(&buffer);
            bytecode.disassemble(module, &w) catch {};
            std.debug.print("{s}\n", .{w.buffered()});
        }
        // A handler can cover a part that only a jump makes reachable.
        bytecode.verify(a, module) catch continue;
        verified += 1;
        const outcome = try check(a, r, module, 2000);
        calls += outcome.calls;
        finished += @intFromBool(outcome.code.len == 0);
    }
    try expectMany(verified, 3000);
    try expectMany(calls, 1000);
    try expectMany(finished, 1000);
}

test "damaged bytecode" {
    var prng: Random.DefaultPrng = .init(SEED);
    const r = prng.random();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var accepted: usize = 0;
    for (0..12000 * SCALE) |_| {
        _ = arena.reset(.retain_capacity);
        const module = if (r.boolean()) try Assembler.module(a, r) else (try compile(a, pick(r, []const u8, &corpus))).?;
        for (0..r.intRangeAtMost(usize, 1, 3)) |_| {
            const f = &module.functions[r.uintLessThan(usize, module.functions.len)];
            const code = try a.dupe(bytecode.Instruction, f.code);
            const at = r.uintLessThan(usize, code.len);
            switch (r.uintLessThan(u8, 5)) {
                0 => code[at].op = r.enumValue(bytecode.Op),
                1 => code[at].a = r.int(u24),
                2 => code[at].a = r.uintLessThan(u24, @intCast(code.len + 2)),
                3 => f.locals = r.uintLessThan(u16, 12),
                else => f.handlers = try a.dupe(bytecode.Handler, &.{.{
                    .start = r.uintLessThan(u32, 40),
                    .end = r.uintLessThan(u32, 40),
                    .target = r.uintLessThan(u32, 40),
                    .depth = r.uintLessThan(u16, 4),
                }}),
            }
            f.code = code;
        }
        bytecode.verify(a, module) catch continue;
        accepted += 1;
        // The source no longer matches, as in hand-made bytecode.
        module.source = "";
        _ = try check(a, r, module, 1000);
    }
    try expectMany(accepted, 1000);
}

fn mutate(arena: Allocator, r: Random, bytes: []const u8, most: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, bytes);
    for (0..r.intRangeAtMost(usize, 1, most)) |_| {
        const at = r.uintLessThan(usize, out.items.len + 1);
        const len = @min(out.items.len - at, r.uintLessThan(usize, 5));
        const from = r.uintLessThan(usize, bytes.len);
        switch (r.uintLessThan(u8, 5)) {
            0 => try out.replaceRange(arena, at, len, ""),
            1 => try out.replaceRange(arena, at, 0, try arena.dupe(u8, bytes[from..][0..@min(bytes.len - from, 9)])),
            2 => try out.insert(arena, at, r.int(u8)),
            3 => if (at < out.items.len) {
                out.items[at] = r.int(u8);
            },
            else => if (at < out.items.len) {
                out.items[at] ^= @as(u8, 1) << r.int(u3);
            },
        }
    }
    return out.items;
}

test "mutated json" {
    const documents = [_][]const u8{
        "{\"a\":[1,-2.5e-3,true,null,\"x\\u00e9\\ud83d\\ude00\\n\"],\"b\":{\"a\":{},\"\":[[]]},\"a\":0}",
        "[9223372036854775807,-9223372036854775808,1e308,0.1,[\"\\\\\\\"\\/\\b\\f\"],{\"k\":\"\u{e9}\"}]",
        " { \"x\" : [ 1 , 2 ] , \"y\" : \"\" } ",
    };
    var prng: Random.DefaultPrng = .init(SEED);
    const r = prng.random();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var accepted: usize = 0;
    for (0..40000 * SCALE) |_| {
        _ = arena.reset(.retain_capacity);
        const text = try mutate(a, r, pick(r, []const u8, &documents), 2);
        errdefer std.debug.print("{f}\n", .{std.ascii.hexEscape(text, .lower)});
        const parsed = parseJson(a, text) catch continue;
        accepted += 1;
        // Another parser agrees that it is JSON.
        try testing.expect(try std.json.validate(a, text));
        var first: Writer.Allocating = .init(a);
        try writeJson(parsed, &first.writer);
        var second: Writer.Allocating = .init(a);
        try writeJson(try parseJson(a, first.written()), &second.writer);
        try testing.expectEqualStrings(first.written(), second.written());
    }
    try expectMany(accepted, 3000);
}

/// Replaces the checksum, as somebody who forges a snapshot would.
fn seal(bytes: []u8) void {
    const len = bytes.len - 32;
    std.mem.writeInt(u32, bytes[8..12], @intCast(len - 12), .little);
    std.crypto.hash.sha2.Sha256.hash(bytes[0..len], bytes[len..][0..32], .{});
}

test "forged snapshots" {
    var prng: Random.DefaultPrng = .init(SEED);
    const r = prng.random();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var made: std.heap.ArenaAllocator = .init(testing.allocator);
    defer made.deinit();

    const Waiting = struct { module: *bytecode.Module, bytes: []const u8 };
    var waiting: std.ArrayList(Waiting) = .empty;
    const limits: Limits = .{ .gas = 5000, .memory = 16 * 1024, .frames = 40, .stack = 2048 };
    while (waiting.items.len < 60) {
        const m = made.allocator();
        const source = if (waiting.items.len % 3 == 0) pick(r, []const u8, &corpus) else try generate(m, r);
        const module = (try compile(m, source)).?;
        var vm: Vm = try .init(testing.allocator, module, limits);
        defer vm.deinit();
        for (0..r.intRangeAtMost(usize, 1, 4)) |_| {
            const event = vm.run(m) catch break;
            if (event == .done) break;
            try waiting.append(m, .{ .module = module, .bytes = try snapshot.freeze(m, &vm, registry.signatures, "k", null) });
            vm.reply(event.call.args) catch break;
        }
    }

    var accepted: usize = 0;
    for (0..40000 * SCALE) |_| {
        _ = arena.reset(.retain_capacity);
        const original = pick(r, Waiting, waiting.items);
        // Changes to the source are found by the hash, so aim behind it.
        const state = std.mem.find(u8, original.bytes, original.module.source).? + original.module.source.len + 2 + 32;
        const changed = try mutate(a, r, original.bytes[state .. original.bytes.len - 32], 3);
        const bytes = try std.mem.concat(a, u8, &.{ original.bytes[0..state], changed, &@as([32]u8, @splat(0)) });
        errdefer std.debug.print("{s}\n{x}\n", .{ original.module.source, bytes });
        seal(bytes);
        const opened = try snapshot.open(bytes, null);
        var vm = snapshot.thaw(testing.allocator, opened, original.module, registry.signatures, "k", limits) catch continue;
        defer vm.deinit();
        accepted += 1;
        // What was accepted has one form, and is safe to run.
        const again = try snapshot.freeze(a, &vm, registry.signatures, "k", null);
        var copy = try snapshot.thaw(testing.allocator, try snapshot.open(again, null), original.module, registry.signatures, "k", limits);
        copy.deinit();
        vm.reply(.{ .int = 1 }) catch continue;
        for (0..5) |_| {
            const event = vm.run(a) catch break;
            if (event == .done) break;
            vm.reply(event.call.args) catch break;
        }
        _ = try vm.logs(a);
    }
    try expectMany(accepted, 2000);
}

test "damaged snapshots" {
    var prng: Random.DefaultPrng = .init(SEED);
    const r = prng.random();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const module = (try compile(a, corpus[0])).?;
    var vm: Vm = try .init(testing.allocator, module, .{});
    defer vm.deinit();
    _ = try vm.run(a);
    const key: snapshot.Key = @splat(5);
    for ([_]?*const snapshot.Key{ null, &key }) |k| {
        const good = try snapshot.freeze(a, &vm, registry.signatures, "k", k);
        for (0..good.len) |len| try testing.expect(std.meta.isError(snapshot.open(good[0..len], k)));
        for (0..5000 * SCALE) |_| {
            const bad = try mutate(a, r, good, 4);
            if (std.mem.eql(u8, bad, good)) continue;
            try testing.expect(std.meta.isError(snapshot.open(bad, k)));
        }
        try testing.expect(std.meta.isError(snapshot.open(good, if (k == null) &key else null)));
    }
}

fn request(arena: Allocator, name: []const u8, args: []const Data.Field) ![]const u8 {
    var out: Writer.Allocating = .init(arena);
    try writeJson(.{ .record = &.{
        .{ .name = "jsonrpc", .value = .{ .string = "2.0" } },
        .{ .name = "id", .value = .{ .int = 1 } },
        .{ .name = "method", .value = .{ .string = "tools/call" } },
        .{ .name = "params", .value = .{ .record = &.{ .{ .name = "name", .value = .{ .string = name } }, .{ .name = "arguments", .value = .{ .record = args } } } } },
    } }, &out.writer);
    return out.written();
}

test "mutated messages" {
    var secrets: tool.Secrets = .init(testing.allocator);
    defer secrets.deinit();
    _ = try secrets.put("key", PASSWORD);
    var server: turret.mcp.Server = .{
        .engine = .{ .gpa = testing.allocator, .registry = registry, .secrets = &secrets, .max_limits = .{ .gas = 5000, .memory = 64 * 1024 } },
        .store = .{ .gpa = testing.allocator },
        .name = "fuzz",
        .version = "0",
    };
    defer server.store.deinit();
    var prng: Random.DefaultPrng = .init(SEED);
    const r = prng.random();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plain = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{}}}",
        "{\"jsonrpc\":\"2.0\",\"id\":\"x\",\"method\":\"tools/list\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"discover\",\"arguments\":{\"query\":\"key wait\"}}}",
    };
    var answered: usize = 0;
    var resumed: usize = 0;
    var last_id: []const u8 = "0123456789abcdef0123456789abcdef";
    var id_buffer: [32]u8 = undefined;
    for (0..12000 * SCALE) |_| {
        _ = arena.reset(.retain_capacity);
        const line = switch (r.uintLessThan(u8, 5)) {
            0 => pick(r, []const u8, &plain),
            1 => try request(a, "exec", &.{.{ .name = "script", .value = .{ .string = pick(r, []const u8, &corpus) } }}),
            2 => try request(a, "exec", &.{.{ .name = "script", .value = .{ .string = try generate(a, r) } }}),
            3 => try request(a, "exec", &.{.{ .name = "script", .value = .{ .string = "t.wait({ id: `w\\n${t.use({ key: t.key() })}` })" } }}),
            else => try request(a, "resume", &.{
                .{ .name = "snapshot", .value = .{ .string = last_id } },
                .{ .name = "wait_key", .value = .{ .string = "w\n[redacted]" } },
                .{ .name = "value", .value = .{ .list = &.{.{ .string = PASSWORD }} } },
            }),
        };
        const sent = if (r.uintLessThan(u8, 3) == 0) line else try mutate(a, r, line, 3);
        errdefer std.debug.print("{f}\n", .{std.ascii.hexEscape(sent, .lower)});
        const answer = try server.handle(a, sent) orelse continue;
        answered += 1;
        try testing.expect(std.mem.findScalar(u8, answer, '\n') == null);
        try testing.expect(std.mem.find(u8, answer, PASSWORD) == null);
        const message = try parseJson(a, answer);
        try testing.expect((message.get("result") == null) != (message.get("error") == null));
        if (std.mem.find(u8, answer, "\\\"snapshot\\\":\\\"")) |at| {
            @memcpy(&id_buffer, answer[at + 15 ..][0..32]);
            last_id = &id_buffer;
        }
        resumed += @intFromBool(std.mem.find(u8, answer, "\"text\":\"[\\\"[redacted]\\\"]\"") != null);
    }
    try expectMany(answered, 5000);
    try expectMany(resumed, 50);
}
