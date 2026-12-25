//! What scripts do, from the source text to the result. Each case is a script
//! and the JSON of its result, or the code, place and text of its error.

const std = @import("std");
const turret = @import("turret");
const Data = turret.data.Data;
const Signature = turret.types.Signature;
const Type = turret.types.Type;

const issue: Type = .{ .record = &.{
    .{ .name = "id", .type = .{ .int = .{} } },
    .{ .name = "title", .type = .string },
    .{ .name = "state", .type = .string },
    .{ .name = "labels", .type = .{ .list = &.string } },
    .{ .name = "assignee", .type = .{ .optional = &.string } },
} };

const signatures = [_]Signature{
    .{ .name = "issues.search", .params = &.{
        .{ .name = "state", .type = .{ .choice = &.{ "open", "closed", "all" } }, .required = false, .default = "\"all\"" },
    }, .returns = .{ .list = &issue } },
    .{ .name = "issues.comment", .params = &.{
        .{ .name = "id", .type = .{ .int = .{} } },
        .{ .name = "body", .type = .string },
    }, .returns = .{ .record = &.{.{ .name = "ok", .type = .bool }} } },
    .{ .name = "files.list", .returns = .{ .list = &.string } },
    .{ .name = "files.read", .params = &.{.{ .name = "path", .type = .string }}, .returns = .string },
    .{ .name = "math.add", .params = &.{
        .{ .name = "a", .type = .float },
        .{ .name = "b", .type = .float },
    }, .returns = .float },
};

const issues_json =
    \\[{"id":1,"title":"Crash on start","state":"open","labels":["bug","urgent"],"assignee":"ana"},
    \\{"id":2,"title":"Add dark mode","state":"open","labels":["feature"],"assignee":null},
    \\{"id":3,"title":"Typo in help","state":"closed","labels":["docs"],"assignee":"bo"},
    \\{"id":4,"title":"Slow search","state":"open","labels":["bug"],"assignee":"ana"}]
;

const Reply = union(enum) { value: Data, failure: []const u8 };

/// A small world of tools without side effects.
fn answer(arena: std.mem.Allocator, name: []const u8, args: Data) !Reply {
    if (std.mem.eql(u8, name, "issues.search")) {
        const all = try turret.data.parseJson(arena, issues_json);
        const state = args.get("state") orelse return .{ .value = all };
        if (std.mem.eql(u8, state.string, "all")) return .{ .value = all };
        var found: std.ArrayList(Data) = .empty;
        for (all.list) |item| {
            if (std.mem.eql(u8, item.get("state").?.string, state.string)) try found.append(arena, item);
        }
        return .{ .value = .{ .list = found.items } };
    }
    if (std.mem.eql(u8, name, "issues.comment")) return .{ .value = try turret.data.parseJson(arena, "{\"ok\":true}") };
    if (std.mem.eql(u8, name, "files.list")) return .{ .value = try turret.data.parseJson(arena, "[\"a.txt\",\"b.json\",\"missing\",\"notes.md\"]") };
    if (std.mem.eql(u8, name, "files.read")) {
        const path = (args.get("path") orelse return .{ .failure = "path is missing" }).string;
        if (std.mem.eql(u8, path, "a.txt")) return .{ .value = .{ .string = "one\ntwo\nthree\n" } };
        if (std.mem.eql(u8, path, "b.json")) return .{ .value = .{ .string = "{\"name\":\"demo\",\"deps\":{\"x\":\"1.0\",\"y\":\"2.1\"}}" } };
        if (std.mem.eql(u8, path, "notes.md")) return .{ .value = .{ .string = "# Notes\n- TODO: write tests\n- done\n- TODO: ship\n" } };
        return .{ .failure = "no such file" };
    }
    if (std.mem.eql(u8, name, "math.add")) return .{ .value = .{ .int = args.get("a").?.int + args.get("b").?.int } };
    unreachable;
}

/// The result as JSON, or the error as `code line:column message`.
fn run(arena: std.mem.Allocator, source: []const u8) ![]const u8 {
    const module = switch (try turret.compiler.compile(arena, source, &signatures)) {
        .module => |module| module,
        .failed => |failed| return describe(arena, source, failed.code, failed.start, failed.message),
    };
    var vm: turret.vm.Vm = try .init(arena, &module, .{});
    var event = vm.run(arena);
    while (true) {
        const next = event catch |err| {
            if (err != error.ScriptError) return @errorName(err);
            return describe(arena, source, vm.failure.code, vm.failure.position, vm.failure.message);
        };
        switch (next) {
            .done => |data| {
                var out: std.Io.Writer.Allocating = .init(arena);
                try turret.data.writeJson(data, &out.writer);
                return out.written();
            },
            .call => |call| {
                const replied = switch (try answer(arena, signatures[call.capability].name, call.args)) {
                    .value => |data| vm.reply(data),
                    .failure => |message| vm.replyError("ToolError", message),
                };
                event = if (replied) |_| vm.run(arena) else |err| err;
            },
        }
    }
}

fn describe(arena: std.mem.Allocator, source: []const u8, code: []const u8, position: u32, message: []const u8) ![]const u8 {
    const at = turret.diagnostic.locate(source, position);
    return std.fmt.allocPrint(arena, "{s} {d}:{d} {s}", .{ code, at.line, at.column, message });
}

const Case = struct { []const u8, []const u8 };

fn check(cases: []const Case) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var failures: usize = 0;
    for (cases) |case| {
        _ = arena.reset(.retain_capacity);
        const got = try run(arena.allocator(), case[0]);
        if (std.mem.eql(u8, got, case[1])) continue;
        failures += 1;
        std.debug.print("\n{s}\n  wanted: {s}\n  got:    {s}\n", .{ case[0], case[1], got });
    }
    try std.testing.expectEqual(0, failures);
}

test "numbers and operators" {
    try check(&.{
        .{ "1 + 2 * 3", "7" },
        .{ "(1 + 2) * 3", "9" },
        .{ "10 - 3 - 2", "5" },
        .{ "2 * 3 % 4", "2" },
        .{ "7 / 2", "3.5" },
        .{ "6 / 2", "3" },
        .{ "-7 % 3", "-1" },
        .{ "-(2 + 3)", "-5" },
        .{ "1 - -1", "2" },
        .{ "0.1 + 0.2 < 0.4", "true" },
        .{ "0xff + 1_000 + 1e3 + 0b11", "2258" },
        .{ "-9223372036854775808", "-9223372036854775808" },
        .{ "1 == 1.0", "true" },
        .{ "1 != 2 && 2 >= 2 && !(3 < 2)", "true" },
        .{ "true || fail('no')", "true" },
        .{ "false && fail('no')", "false" },
        .{ "true && false || true", "true" },
        .{ "false or true and not false", "true" },
        .{ "not 1 == 2", "true" },
        .{ "null ?? 1", "1" },
        .{ "false ?? 1", "false" },
        .{ "null ?? null ?? 3 ?? fail('no')", "3" },
        .{ "null ?? false || true", "true" },
        .{ "1 < 2 ? 'a' : 'b'", "\"a\"" },
        .{ "let n = 5\nn < 3 ? 'low' : n < 6 ? 'mid' : 'high'", "\"mid\"" },
        .{ "'a' < 'b'", "true" },
        .{ "[1, [2, { a: 3 }]] == [1, [2, { a: 3 }]]", "true" },
        .{ "{ a: 1, b: 2 } == { b: 2, a: 1 }", "true" },
        .{ "[1] != [1, 2]", "true" },
        .{ "null == false", "false" },
        .{ "'1' == 1", "false" },
        .{ "let x = 10\nx += 5\nx -= 3\nx *= 4\nx /= 6\nx %= 5\nx", "3" },
        .{ "1 / 0", "MathError 1:3 division by zero" },
        .{ "9223372036854775807 + 1", "MathError 1:21 the result does not fit into a 64-bit whole number" },
        .{ "1 +\n  null", "TypeError 1:3 `+` cannot join number and null" },
        .{ "'a' - 1", "TypeError 1:5 `-` needs two numbers, got string and number" },
        .{ "1 && true", "TypeError 1:3 the left side of `&&` must be true or false, got number; compare with `x != 0`" },
        .{ "true && 1", "TypeError 1:6 the right side of `&&` or `||` must be true or false, got number; compare with `x != 0`" },
        .{ "null || 1", "TypeError 1:6 the left side of `||` must be true or false, got null; for a default value write `x ?? default`" },
        .{ "!null", "TypeError 1:1 the operand of `!` must be true or false, got null; null is not false, compare with `x != null`" },
        .{ "[1] < [2]", "TypeError 1:5 only two numbers or two strings have an order, got list and list" },
    });
}

test "control flow" {
    try check(&.{
        .{ "", "null" },
        .{ "let x = 1", "null" },
        .{ "1; 2; 3", "3" },
        .{ "return 1\n2", "1" },
        .{ "if true { 1 }", "null" },
        .{ "let r = 0\nif r > 0 { r = 1 } else if r == 0 { r = 2 } else { r = 3 }\nr", "2" },
        .{ "let i = 0\nwhile i < 5 { i += 1 }\ni", "5" },
        .{ "let i = 0\nwhile true { i += 1; if i == 3 { continue } if i > 6 { break } }\ni", "7" },
        .{ "let s = 0\nfor i in 0..4 { s += i }\ns", "6" },
        .{ "let s = 0\nfor i in 0..=4 { s += i }\ns", "10" },
        .{ "let s = 0\nfor i in 3..1 { s += 1 }\ns", "0" },
        .{ "let out = []\nfor x in ['a', 'b'] { out.push(x) }\nout", "[\"a\",\"b\"]" },
        .{ "let out = []\nfor i, x in ['a', 'b'] { out.push(`${i}${x}`) }\nout", "[\"0a\",\"1b\"]" },
        .{ "let out = []\nfor k, v in { a: 1, b: 2 } { out.push([k, v]) }\nout", "[[\"a\",1],[\"b\",2]]" },
        .{ "let out = []\nfor k in { a: 1, b: 2 } { out.push(k) }\nout", "[\"a\",\"b\"]" },
        .{ "let n = 0\nfor a in [1, 2, 3] { for b in [1, 2, 3] { if b == 2 { continue } if a == 3 { break } n += a * b } }\nn", "12" },
        .{ "let xs = [1, 2, 3]\nfor x in xs { x = x * 2 }\nxs", "[1,2,3]" },
        .{ "let x = 1\n{ let x = 2\n x += 1 }\nx", "1" },
        .{ "let x = 1\nif true { x = 2 }\nx", "2" },
        .{ "for x in [1, 2, 3] { if x == 2 { return x } }", "2" },
        .{ "let x = 2\nlet y = x\n  * 3\ny", "6" },
        .{ "let x = 2\n-x", "-2" },
        .{ "let a = [3]\n[1]", "[1]" },
        .{ "let c = true\nlet x = c\n  ? 'yes'\n  : 'no'\nx", "\"yes\"" },
        .{ "// a\n# b\n/* c\n */ 5 // d", "5" },
        .{ "let a = 1\n{ a }", "{\"a\":1}" },
        .{ "{}", "{}" },
        .{ "if 1 { }", "TypeError 1:4 the condition must be true or false, got number; compare with `x != 0`" },
        .{ "while null { }", "TypeError 1:7 the condition must be true or false, got null; null is not false, compare with `x != null`" },
        .{ "for x in 5 { }", "TypeError 1:10 `for` needs a list or a record, got number; write `for i in 0..n`" },
        .{ "for x in 0..'a' { }", "TypeError 1:11 the end of a range must be a whole number, got string" },
        .{ "while true { }", "OutOfGas" },
    });
}

test "functions and closures" {
    try check(&.{
        .{ "fn add(a, b) { return a + b }\nadd(1, 2)", "3" },
        .{ "fn add(a, b) { a + b }\nadd(1, 2)", "3" },
        .{ "fn f() { }\nf()", "null" },
        .{ "let f = fn(x) { return x * 2 }\nf(4)", "8" },
        .{ "let f = x => x * 2\nf(4)", "8" },
        .{ "let f = (a, b) => { let c = a + b; return c }\nf(1, 2)", "3" },
        .{ "let f = () => ({ a: 1 })\nf()", "{\"a\":1}" },
        .{ "let f = () => { a: 1 }\nf()", "{\"a\":1}" },
        .{ "fn fib(n) { if n < 2 { return n } return fib(n - 1) + fib(n - 2) }\nfib(12)", "144" },
        .{ "let fact = n => n <= 1 ? 1 : n * fact(n - 1)\nfact(5)", "120" },
        .{ "fn even(n) { return n == 0 || odd(n - 1) }\nfn odd(n) { return n != 0 && even(n - 1) }\neven(10)", "true" },
        .{ "let r = later(2)\nfn later(x) { return x + 1 }\nr", "3" },
        .{ "fn counter() { let n = 0; return { up: () => { n += 1; return n }, get: () => n } }\nlet c = counter()\n(c.up)()\n(c.up)()\nlet d = counter()\nreturn [(c.get)(), (d.get)()]", "[2,0]" },
        .{ "let fs = []\nfor i in 0..3 { fs.push(() => i) }\nfs.map(f => f())", "[0,1,2]" },
        .{ "let fs = []\nfor x in [5, 6] { let y = x * 2; fs.push(() => { y += 1; return y }) }\n[fs[0](), fs[0](), fs[1]()]", "[11,12,13]" },
        .{ "let i = 0\nlet fs = []\nwhile i < 2 { let j = i; fs.push(() => j); i += 1 }\nfs.map(f => f())", "[0,1]" },
        .{ "let total = 0\n[1, 2, 3].map(x => { total += x })\ntotal", "6" },
        .{ "let add = a => b => c => a + b + c\nadd(1)(2)(3)", "6" },
        .{ "fn f(a) { let g = () => a; a = 5; return g() }\nf(1)", "5" },
        .{ "fn f(a) { let a = a ?? 7; return a }\nf(null)", "7" },
        .{ "fn show(x) { return x + suffix }\nlet suffix = '!'\nshow('hi')", "\"hi!\"" },
        .{ "fn show() { return suffix }\nlet r = show()\nlet suffix = '!'\nr", "NameError 1:20 this variable is used before its `let` has run" },
        .{ "let msg = ''\ntry { fail('x') } catch e { let f = () => e.message; msg = f() }\nmsg", "\"x\"" },
        .{ "let keys = keys({ a: 1 })\nkeys", "[\"a\"]" },
        .{ "let rs = [{ a: 1 }]\nlet keys = rs.map(r => keys(r))\nkeys", "[[\"a\"]]" },
        .{ "let r = { f: x => x + 1 }\n(r.f)(1)", "2" },
        .{ "(x => x + 1)(2)", "3" },
        .{ "fn outer() { fn inner() { return 2 } return inner() * 2 }\nouter()", "4" },
        .{ "fn f(n) { return f(n + 1) }\nf(0)", "CallStackOverflow" },
        .{ "let f = x => x\nf()", "TypeError 2:1 `f` takes 1 argument, got 0" },
        .{ "let f = null\nf = f ?? 5\nf()", "TypeError 3:1 only functions can be called, this is number" },
        .{ "[1].map((a, b, c) => a)", "TypeError 1:5 `anonymous` takes 3 arguments, got 2" },
        .{ "() => 1", "TypeError 1:1 a function cannot leave the script; call it, or pass its result" },
    });
}

test "lists and records" {
    try check(&.{
        .{ "[1, 'a', null, [true], { b: 2.5 },]", "[1,\"a\",null,[true],{\"b\":2.5}]" },
        .{ "let a = 1\n{ a, 'b c': 2, if: 3, }", "{\"a\":1,\"b c\":2,\"if\":3}" },
        .{ "let xs = [1, 2, 3]\nxs[0] = 9\nxs[1] += 5\nxs", "[9,7,3]" },
        .{ "let r = { a: { b: [1, 2] } }\nr.a.b[1] = 5\nr.a.c = 'x'\nr['d'] = r.a.b[1]\nr", "{\"a\":{\"b\":[1,5],\"c\":\"x\"},\"d\":5}" },
        .{ "let r = { n: 1 }\nr.n += 1\nr['n'] *= 5\nr.n", "10" },
        .{ "let n = 0\nlet xs = [1, 2]\nfn next() { n += 1; return n - 1 }\nxs[next()] += 10\n[xs, n]", "[[11,2],1]" },
        .{ "let n = 0\nlet r = { a: 1 }\nfn get_r() { n += 1; return r }\nget_r().a += 10\n[r.a, n]", "[11,1]" },
        .{ "let a = [1]\nlet b = a\nb.push(2)\na", "[1,2]" },
        .{ "[1, 2] + [3]", "[1,2,3]" },
        .{ "let r = { a: null }\n[r?.a, r?.b, r?.a?.c, null?.x]", "[null,null,null,null]" },
        .{ "let x = null\n[x?.len(), x?.map(y => y), 'ab'?.len(), [1]?.map(y => y + 1)]", "[null,null,2,[2]]" },
        .{ "let r = { name: 'x' }\nr.nmae", "KeyError 2:3 the record has no field `nmae`; did you mean `name`?" },
        .{ "let r = { name: 'x' }\nr.size", "KeyError 2:3 the record has no field `size`; it has: name. If the field may be missing, write `x ?? default`" },
        .{ "let n = {}\nfor w in ['a', 'b', 'a'] { n[w] = (n[w] ?? 0) + 1 }\nn", "{\"a\":2,\"b\":1}" },
        .{ "let r = { a: {}, x: null }\nlet xs = [1]\n[r.b ?? 1, r.a.b ?? 2, xs[1] ?? 3, xs[-1] ?? 4, r.x[0] ?? 5, r.b ?? r.c ?? 6, xs[0] ?? 7]", "[1,2,3,4,5,6,1]" },
        .{ "let r = {}\nr.a.b ?? 1", "KeyError 2:3 the record has no field `a`; it is empty. If the field may be missing, write `x ?? default`" },
        .{ "let r = {}\n1 + (true ? r.a : 0)", "KeyError 2:15 the record has no field `a`; it is empty. If the field may be missing, write `x ?? default`" },
        .{ "null.a", "TypeError 1:6 cannot read `a` of null; use `?.a` if it may be missing" },
        .{ "[1, 2].length", "TypeError 1:8 a list has no field `length`; use len(x)" },
        .{ "{ length: 4 }.length", "4" },
        .{ "[1, 2][2]", "IndexError 1:7 index 2 is out of range, the length is 2" },
        .{ "[1, 2][-1]", "IndexError 1:7 index -1 is negative; the last item is xs[len(xs) - 1]" },
        .{ "let xs = []\nxs[0] = 1", "IndexError 2:3 index 0 is one past the end; use push(xs, value) to add an item" },
        .{ "let r = {}\nr[1] = 1", "TypeError 2:2 a record key must be a string, got number; use str(x)" },
    });
}

test "strings and templates" {
    try check(&.{
        .{ "'a' + 1 + true", "\"a1true\"" },
        .{ "1 + 'a'", "\"1a\"" },
        .{ "`a ${1 + 1} b ${`c${3}`} ${[1, 'x']} ${null}`", "\"a 2 b c3 [1,\\\"x\\\"] null\"" },
        .{ "`two\nlines`", "\"two\\nlines\"" },
        .{ "`cost \\${5} \\` $5`", "\"cost ${5} ` $5\"" },
        .{ "`${{ a: { b: 1 } }.a.b}`", "\"1\"" },
        .{ "``", "\"\"" },
        .{ "'\\n\\t\\\\\\'\\u00e9\\u{1F600}'", "\"\\n\\t\\\\'\u{e9}\u{1F600}\"" },
        .{ "'h\u{e9}\u{1F600}!'.len()", "4" },
        .{ "'h\u{e9}\u{1F600}!'[2]", "\"\u{1F600}\"" },
        .{ "'h\u{e9}\u{1F600}!'.slice(1, 3)", "\"\u{e9}\u{1F600}\"" },
        .{ "'h\u{e9}!'.index_of('!')", "2" },
        .{ "\"it's\" + 'say \"hi\"'", "\"it'ssay \\\"hi\\\"\"" },
    });
}

test "builtins" {
    try check(&.{
        .{ "[len([1, 2]), len({ a: 1 }), len('abc'), 'abc'.len()]", "[2,1,3,3]" },
        .{ "[str(1), str(1.5), str(true), str(null), str('a'), str([1, 'b'])]", "[\"1\",\"1.5\",\"true\",\"null\",\"a\",\"[1,\\\"b\\\"]\"]" },
        .{ "[num('12'), num(' 1.5 '), num('x'), num(3), num('')]", "[12,1.5,null,3,null]" },
        .{ "[type(null), type(true), type(1), type(1.5), type(''), type([]), type({}), type(len)]", "[\"null\",\"bool\",\"number\",\"number\",\"string\",\"list\",\"record\",\"function\"]" },
        .{ "to_json({ a: [1, 'x'] })", "\"{\\\"a\\\":[1,\\\"x\\\"]}\"" },
        .{ "from_json('{\"a\":[1,2.5]}').a[1]", "2.5" },
        .{ "[floor(1.7), floor(-1.2), ceil(1.2), round(1.5), round(1.256, 2), abs(-3), sqrt(16)]", "[1,-2,2,2,1.26,3,4]" },
        .{ "[min(3, 1, 2), max([3, 1, 2]), min(1, 2), sum([1, 2, 3.5]), sum([])]", "[1,3,1,6.5,0]" },
        .{ "let r = { b: 1, a: 2 }\n[keys(r), values(r), entries(r)]", "[[\"b\",\"a\"],[1,2],[{\"key\":\"b\",\"value\":1},{\"key\":\"a\",\"value\":2}]]" },
        .{ "let r = { a: null }\n[has(r, 'a'), r.has('b'), get(r, 'b'), get(r, 'b', 5), get([1], 0), [1].get(4, 'none')]", "[true,false,null,5,1,\"none\"]" },
        .{ "let a = { x: 1, y: 1 }\nlet b = merge(a, { y: 2 }, { z: 3 })\n[a, b]", "[{\"x\":1,\"y\":1},{\"x\":1,\"y\":2,\"z\":3}]" },
        .{ "let r = { a: 1, b: 2 }\nlet xs = [1, 2, 3]\n[remove(r, 'a'), r, xs.remove(0), xs, xs.pop(), xs, [].pop()]", "[1,{\"b\":2},1,[2],3,[2],null]" },
        .{ "[contains([1, 2], 2), 'abc'.contains('bc'), [[1]].contains([1]), 'a'.contains('b')]", "[true,true,true,false]" },
        .{ "[index_of([5, 6], 6), 'abc'.index_of('z')]", "[1,-1]" },
        .{ "[[1, 2, 3, 4].slice(1, 3), [1, 2, 3].slice(-2), 'abcd'.slice(1), 'abcd'.slice(0, -1), [1].slice(5)]", "[[2,3],[2,3],\"bcd\",\"abc\",[]]" },
        .{ "[[1, 'a', true].join('-'), ['x', 'y'].join(), 'a,b,,c'.split(','), 'abc'.split('')]", "[\"1-a-true\",\"xy\",[\"a\",\"b\",\"\",\"c\"],[\"a\",\"b\",\"c\"]]" },
        .{ "[trim('  a b \\n'), upper('aB'), lower('aB'), 'a-b-c'.replace('-', '+'), 'ab'.repeat(3)]", "[\"a b\",\"AB\",\"ab\",\"a+b+c\",\"ababab\"]" },
        .{ "['abc'.starts_with('ab'), 'abc'.ends_with('ab')]", "[true,false]" },
        .{ "let xs = [3, 1, 2]\n[xs.sort(), xs, ['b', 'a'].sort(), xs.reverse(), xs.sort().reverse()]", "[[1,2,3],[3,1,2],[\"a\",\"b\"],[2,1,3],[3,2,1]]" },
        .{ "[[1, 1, 2, 'a', 'a'].unique(), [[1], [2, 3], []].flat()]", "[[1,2,\"a\"],[1,2,3]]" },
        .{ "[range(3), range(1, 4), range(10, 0, -5), range(0)]", "[[0,1,2],[1,2,3],[10,5],[]]" },
        .{ "log('a', 1, [2])", "null" },
        .{ "fail('boom')", "Error 1:1 boom" },
        .{ "['1', '2'].map(num)", "[1,2]" },
        .{ "[1.5, 2.5].map(floor)", "[1,2]" },
        .{ "[[2, 1], [3]].map(len)", "[2,1]" },
        .{ "[3, 9, 4].reduce(max, 0)", "9" },
        .{ "let f = map\nf([1], x => x + 1)", "[2]" },
        .{ "len(5)", "TypeError 1:1 len needs a list, a record or a string, got number" },
        .{ "upper(5)", "TypeError 1:1 upper needs a string, got number" },
        .{ "sum(['a'])", "TypeError 1:1 sum needs a number, got string" },
        .{ "'abc'.push(1)", "TypeError 1:7 push needs a list, got string" },
        .{ "keys([1])", "TypeError 1:1 keys needs a record, got list" },
        .{ "from_json('{a}')", "ValueError 1:1 from_json got text that is not valid JSON" },
        .{ "sort([1, 'a'])", "TypeError 1:1 only two numbers or two strings have an order, got number and string" },
        .{ "sqrt(-1)", "MathError 1:1 sqrt of a negative number" },
        .{ "range(0, 5, 0)", "ValueError 1:1 the step of range is 0" },
        .{ "min([])", "ValueError 1:1 min of an empty list; check len(xs) > 0 first" },
    });
}

test "library functions" {
    try check(&.{
        .{ "[1, 2, 3].map(x => x * 2)", "[2,4,6]" },
        .{ "map([1, 2], (x, i) => x * i)", "[0,2]" },
        .{ "[1, 2, 3, 4].filter(x => x % 2 == 0).map(x => x * x)", "[4,16]" },
        .{ "[1, 2, 3].reduce((total, x) => total + x, 10)", "16" },
        .{ "[[1, 2, 3].find(x => x > 1), [1].find(x => x > 1)]", "[2,null]" },
        .{ "[[1, 2].any(x => x > 1), [1, 2].all(x => x > 1), [].any(x => true), [].all(x => false)]", "[true,false,false,true]" },
        .{ "['ccc', 'a', 'bb'].sort_by(len)", "[\"a\",\"bb\",\"ccc\"]" },
        .{ "[{ n: 'b', v: 1 }, { n: 'a', v: 1 }, { n: 'c', v: 0 }].sort_by(x => x.v).map(x => x.n)", "[\"c\",\"b\",\"a\"]" },
        .{ "['ab', 'c', 'ad'].group_by(s => s[0])", "{\"a\":[\"ab\",\"ad\"],\"c\":[\"c\"]}" },
        .{ "[1, 2, 3].group_by(x => x % 2 == 0)", "{\"false\":[1,3],\"true\":[2]}" },
        .{ "let map = 1\n[2].map(x => x + map)", "[3]" },
        .{ "[1, 2].filter(x => x)", "TypeError 1:8 the condition must be true or false, got number; compare with `x != 0`" },
        .{ "[1, 'a'].map(x => x * 2)", "TypeError 1:21 `*` needs two numbers, got string and number" },
        .{ "map(5, x => x)", "TypeError 1:1 `for` needs a list or a record, got number; write `for i in 0..n`" },
        .{ "let f = 1\n[1].map(f)", "TypeError 2:5 only functions can be called, this is number" },
    });
}

test "try and catch" {
    try check(&.{
        .{ "try { fail('x') } catch e { return e }", "{\"code\":\"Error\",\"message\":\"x\",\"line\":1}" },
        .{ "let r = null\ntry {\n  r = {}.a\n} catch (e) {\n  r = [e.code, e.line]\n}\nr", "[\"KeyError\",3]" },
        .{ "try { fail('x') } catch { }\n1", "1" },
        .{ "try { 1 } catch e { return 2 }\n3", "3" },
        .{ "try { } catch e { return 2 }\n3", "3" },
        .{ "try { try { fail('a') } catch e { fail(e.message + 'b') } } catch e { return e.message }", "\"ab\"" },
        .{ "try { fail('a') } catch e { fail('b') }", "Error 1:29 b" },
        .{ "let out = []\nfor x in [1, 2, 3, 4] {\n  try {\n    if x == 1 { continue }\n    if x == 3 { break }\n    fail(str(x))\n  } catch e { out.push(e.message) }\n  out.push(x)\n}\nout", "[\"2\",2]" },
        .{ "let out = []\nfor x in [1, 2, 3] {\n  try { fail('x') } catch e {\n    if x == 1 { continue }\n    if x == 3 { break }\n  }\n  out.push(x)\n}\nout", "[2]" },
        .{ "fn f() { try { return 1 } catch e { return 2 } }\nf()", "1" },
        .{ "fn f() { try { fail('x') } catch e { return 2 } return 3 }\nf()", "2" },
        .{ "fn deep(n) { if n == 0 { fail('bottom') } deep(n - 1) }\ntry { deep(5) } catch e { return [e.message, e.line] }", "[\"bottom\",1]" },
        .{ "try { [1, 2].map(x => fail(`no ${x}`)) } catch e { return e.message }", "\"no 1\"" },
        .{ "let x = null\nlet y = x ?? fail('x is missing')", "Error 2:14 x is missing" },
        .{ "let n = 0\nwhile n < 3 { try { n += 1; fail('') } catch { } }\nn", "3" },
        .{ "try { while true { } } catch e { return 1 }", "OutOfGas" },
    });
}

test "tools" {
    try check(&.{
        .{ "math.add({ a: 1, b: 2 })", "3" },
        .{ "let a = 1\nlet b = 5\nmath.add({ a, b }) * 2", "12" },
        .{ "files.list()", "[\"a.txt\",\"b.json\",\"missing\",\"notes.md\"]" },
        .{ "files.list().map(path => { try { return files.read({ path }).len() } catch e { return e.message } })", "[14,44,\"no such file\",48]" },
        .{ "files.read({ path: 'missing' })", "ToolError 1:7 no such file" },
        .{ "[1, 2, 3].reduce((total, x) => math.add({ a: total, b: x }), 0)", "6" },
        .{ "let args = { a: 1, b: 2 }\nmath.add(args)", "3" },
        .{ "let files = files.list()\nfiles.len()", "4" },
        .{ "issues.serach({})", "UnknownTool 1:8 the namespace `issues` has no tool `serach`" },
        .{ "issues.search({ state: 'opened' })", "InvalidArguments 1:24 `args.state` must be one of \"open\"|\"closed\"|\"all\", got \"opened\"; did you mean \"open\"?" },
        .{ "math.add({ a: 1 })", "InvalidArguments 1:10 `args` is missing required field `b: float`" },
    });
}

test "scripts as they are written" {
    try check(&.{
        .{
            \\const open = issues.search({ state: "open" });
            \\const bugs = open.filter((i) => i.labels.contains("bug"));
            \\return bugs.map((b) => b.title);
            ,
            "[\"Crash on start\",\"Slow search\"]",
        },
        .{
            \\let counts = {}
            \\for issue in issues.search({}) {
            \\    for label in issue.labels {
            \\        counts[label] = get(counts, label, 0) + 1
            \\    }
            \\}
            \\return counts
            ,
            "{\"bug\":2,\"urgent\":1,\"feature\":1,\"docs\":1}",
        },
        .{
            \\let text = files.read({ path: "a.txt" })
            \\let lines = text.split("\n").filter(l => l != "")
            \\return { count: lines.len(), longest: lines.sort_by(l => -l.len())[0] }
            ,
            "{\"count\":3,\"longest\":\"three\"}",
        },
        .{
            \\let pkg = from_json(files.read({ path: "b.json" }))
            \\let out = []
            \\for name, version in pkg.deps {
            \\  out.push(`${name}@${version}`)
            \\}
            \\return { name: pkg.name, deps: out.join(", ") }
            ,
            "{\"name\":\"demo\",\"deps\":\"x@1.0, y@2.1\"}",
        },
        .{
            \\# read every file, and remember which ones fail
            \\let ok = {}
            \\let failed = []
            \\for path in files.list() {
            \\  try {
            \\    ok[path] = len(files.read({ path: path }))
            \\  } catch err {
            \\    failed.push({ path, reason: err.message })
            \\  }
            \\}
            \\{ ok, failed }
            ,
            "{\"ok\":{\"a.txt\":14,\"b.json\":44,\"notes.md\":48},\"failed\":[{\"path\":\"missing\",\"reason\":\"no such file\"}]}",
        },
        .{
            \\const todos = files.read({ path: "notes.md" })
            \\  .split("\n")
            \\  .filter(line => line.contains("TODO:"))
            \\  .map(line => line.split("TODO:")[1].trim());
            \\
            \\return { todos, total: todos.len() };
            ,
            "{\"todos\":[\"write tests\",\"ship\"],\"total\":2}",
        },
        .{
            \\let by_person = issues.search({ state: "open" }).group_by(i => i.assignee ?? "nobody")
            \\let report = []
            \\for person, items in by_person {
            \\  report.push(person + ": " + items.map(i => "#" + i.id).join(" "))
            \\}
            \\report.sort().join("\n")
            ,
            "\"ana: #1 #4\\nnobody: #2\"",
        },
        .{
            \\fn notify(issue) {
            \\  if issue.assignee == null {
            \\    return null
            \\  }
            \\  let result = issues.comment({
            \\    id: issue.id,
            \\    body: `@${issue.assignee}: please look at "${issue.title}"`,
            \\  })
            \\  return result.ok ? issue.id : null
            \\}
            \\issues.search({ state: "open" }).map(notify).filter(id => id != null)
            ,
            "[1,4]",
        },
        .{
            \\let page = 0
            \\let all = []
            \\while (true) {
            \\  let batch = range(page * 3, min((page + 1) * 3, 7))
            \\  if (batch.len() == 0) { break }
            \\  all = all + batch
            \\  page += 1
            \\}
            \\return { page, all }
            ,
            "{\"page\":3,\"all\":[0,1,2,3,4,5,6]}",
        },
        .{
            \\fn retry(times, action) {
            \\  let last = null
            \\  for attempt in 1..=times {
            \\    try {
            \\      return action(attempt)
            \\    } catch e {
            \\      last = e
            \\    }
            \\  }
            \\  fail(`gave up after ${times} tries: ${last.message}`)
            \\}
            \\let good = retry(3, n => n < 3 ? fail("not yet") : `done at ${n}`)
            \\let bad = ""
            \\try { retry(2, n => fail("never")) } catch e { bad = e.message }
            \\[good, bad]
            ,
            "[\"done at 3\",\"gave up after 2 tries: never\"]",
        },
        .{
            \\let xs = [5, 3, 8, 1]
            \\let n = len(xs)
            \\for i in 0..n {
            \\  for j in 0..(n - i - 1) {
            \\    if xs[j] > xs[j + 1] {
            \\      let tmp = xs[j]
            \\      xs[j] = xs[j + 1]
            \\      xs[j + 1] = tmp
            \\    }
            \\  }
            \\}
            \\xs
            ,
            "[1,3,5,8]",
        },
        .{
            \\let primes = [];
            \\for (n in 2..30) {
            \\  if (primes.all(p => n % p != 0)) { primes.push(n); }
            \\}
            \\primes
            ,
            "[2,3,5,7,11,13,17,19,23,29]",
        },
        .{
            \\let cache = {}
            \\let fib = n => {
            \\  if n < 2 { return n }
            \\  let key = str(n)
            \\  if !cache.has(key) { cache[key] = fib(n - 1) + fib(n - 2) }
            \\  return cache[key]
            \\}
            \\fib(60)
            ,
            "1548008755920",
        },
        .{
            \\let tree = { v: 1, kids: [{ v: 2, kids: [] }, { v: 3, kids: [{ v: 4, kids: [] }] }] }
            \\fn total(node) {
            \\  return node.v + sum(node.kids.map(total))
            \\}
            \\total(tree)
            ,
            "10",
        },
        .{
            \\let words = "the cat and the dog and the bird".split(" ")
            \\let freq = words.reduce((acc, w) => {
            \\  acc[w] = (acc?.[w] ?? 0) + 1
            \\  return acc
            \\}, {})
            ,
            "SyntaxError 3:16 `?.` needs a field name",
        },
        .{
            \\let words = "the cat and the dog and the bird".split(" ")
            \\let freq = words.reduce((acc, w) => {
            \\  acc[w] = acc.get(w, 0) + 1
            \\  return acc
            \\}, {})
            \\let top = entries(freq).sort_by(e => -e.value).slice(0, 2)
            \\top.map(e => `${e.key}=${e.value}`)
            ,
            "[\"the=3\",\"and=2\"]",
        },
        .{
            \\let config = { retries: 0, name: null }
            \\let settings = merge({ retries: 3, timeout: 10, name: "x" }, config)
            \\let name = settings.name ?? "default"
            \\return {
            \\  name: name,
            \\  retries: settings.retries,
            \\  slow: settings.timeout > 5 and not (settings.retries > 0),
            \\  label: settings.timeout >= 10
            \\    ? "long"
            \\    : "short",
            \\}
            ,
            "{\"name\":\"default\",\"retries\":0,\"slow\":true,\"label\":\"long\"}",
        },
        .{
            \\let rows = [["name", "qty"], ["pen", "3"], ["cup", "12"]]
            \\let header = rows[0]
            \\let records = rows.slice(1).map(row => {
            \\  let r = {}
            \\  for i, column in header { r[column] = num(row[i]) ?? row[i] }
            \\  return r
            \\})
            \\{ records, total: sum(records.map(r => r.qty)) }
            ,
            "{\"records\":[{\"name\":\"pen\",\"qty\":3},{\"name\":\"cup\",\"qty\":12}],\"total\":15}",
        },
        .{
            \\fn walk(value, path, out) {
            \\  if type(value) == "record" {
            \\    for k, v in value { walk(v, path + "." + k, out) }
            \\  } else if type(value) == "list" {
            \\    for i, v in value { walk(v, `${path}[${i}]`, out) }
            \\  } else {
            \\    out.push(path)
            \\  }
            \\  return out
            \\}
            \\walk({ a: [1, { b: 2 }], c: null }, "$", [])
            ,
            "[\"$.a[0]\",\"$.a[1].b\",\"$.c\"]",
        },
        .{
            \\let prices = [19.99, 5.01, 100]
            \\let total = prices.sum()
            \\let average = round(total / prices.len(), 2)
            \\`${prices.len()} items, ${round(total, 2)} in total, ${average} each`
            ,
            "\"3 items, 125 in total, 41.67 each\"",
        },
        .{
            \\let latest = issues.search({}).sort_by(i => i.id).reverse()[0]
            \\if latest.state != "closed" && latest.labels.any(l => l == "bug") {
            \\  return `${latest.title} needs work`
            \\}
            \\return "all good"
            ,
            "\"Slow search needs work\"",
        },
    });
}
