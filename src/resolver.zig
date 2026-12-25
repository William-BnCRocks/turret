//! Decides what every name and call of a script means, and reports the ones
//! that mean nothing.
//!
//! Code that runs directly sees only what was declared above it, so
//! `let keys = keys(r)` calls the builtin. A function runs later, so it also
//! sees the variables that its surrounding blocks declare further down.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const builtins = @import("builtins.zig");
const types = @import("types.zig");
const Builtin = builtins.Builtin;
const Closest = @import("diagnostic.zig").Closest;
const Data = @import("data.zig").Data;
const Error = ast.Error;
const Expr = ast.Expr;
const Reporter = ast.Reporter;
const Signature = types.Signature;
const NameMap = @import("names.zig").NameMap;
const Target = ast.Target;
const clip = types.clip;
const locate = @import("diagnostic.zig").locate;

/// The capabilities a script may call.
pub const Tools = struct {
    signatures: []const Signature = &.{},
    by_name: std.StringHashMapUnmanaged(u32) = .empty,
    /// In the order of the signatures.
    namespaces: std.StringArrayHashMapUnmanaged(void) = .empty,

    pub fn init(arena: Allocator, signatures: []const Signature) Allocator.Error!Tools {
        var tools: Tools = .{ .signatures = signatures };
        for (signatures, 0..) |signature, i| {
            const dot = std.mem.findScalar(u8, signature.name, '.') orelse continue;
            try tools.by_name.put(arena, signature.name, @intCast(i));
            try tools.namespaces.put(arena, signature.name[0..dot], {});
        }
        return tools;
    }

    fn find(tools: *const Tools, r: *Reporter, namespace: []const u8, tool: []const u8) Allocator.Error!?u32 {
        if (!tools.namespaces.contains(namespace)) return null;
        return tools.by_name.get(try r.text("{s}.{s}", .{ namespace, tool }));
    }
};

pub const Options = struct {
    source: []const u8,
    tools: *const Tools,
    /// Library code may call internal builtins.
    library: bool = false,
};

pub fn resolve(reporter: *Reporter, main: *ast.Function, options: Options) Error!void {
    var resolver: Resolver = .{
        .arena = reporter.arena,
        .reporter = reporter,
        .options = options,
        .function = main,
        .names = .init(reporter.seed),
        .closed = .init(reporter.seed),
    };
    try resolver.block(main.body);
}

/// Names of other languages, and what to use. A lone name of a builtin gets
/// its signature added.
const Foreign = std.StaticStringMap([]const u8);

const foreign_functions = Foreign.initComptime(.{
    .{ "print", "log" },
    .{ "println", "log" },
    .{ "printf", "log" },
    .{ "puts", "log" },
    .{ "echo", "log" },
    .{ "parseInt", "num" },
    .{ "parseFloat", "num" },
    .{ "Number", "num" },
    .{ "int", "num" },
    .{ "float", "num" },
    .{ "to_i", "num" },
    .{ "to_f", "num" },
    .{ "parse", "use `num(text)` for a number, or `from_json(text)` for JSON" },
    .{ "String", "str" },
    .{ "string", "str" },
    .{ "toString", "str" },
    .{ "to_string", "str" },
    .{ "to_s", "str" },
    .{ "repr", "to_json" },
    .{ "stringify", "to_json" },
    .{ "bool", "compare instead, as in `x != null` or `len(x) > 0`" },
    .{ "Boolean", "compare instead, as in `x != null` or `len(x) > 0`" },
    .{ "size", "len" },
    .{ "count", "use `len(x)`, or `len(xs.filter(x => ...))` to count matches" },
    .{ "length", "len" },
    .{ "is_empty", "use `len(x) == 0`" },
    .{ "isEmpty", "use `len(x) == 0`" },
    .{ "includes", "contains" },
    .{ "include", "contains" },
    .{ "indexOf", "index_of" },
    .{ "findIndex", "use `index_of(xs, x)`, or `for i, x in xs { ... }`" },
    .{ "position", "use `index_of(xs, x)`, or `for i, x in xs { ... }`" },
    .{ "toUpperCase", "upper" },
    .{ "to_uppercase", "upper" },
    .{ "to_upper", "upper" },
    .{ "toLowerCase", "lower" },
    .{ "to_lowercase", "lower" },
    .{ "to_lower", "lower" },
    .{ "startsWith", "starts_with" },
    .{ "startswith", "starts_with" },
    .{ "endsWith", "ends_with" },
    .{ "endswith", "ends_with" },
    .{ "strip", "trim" },
    .{ "trimStart", "trim" },
    .{ "trimEnd", "trim" },
    .{ "replaceAll", "replace" },
    .{ "replace_all", "replace" },
    .{ "append", "push" },
    .{ "add", "use `push(list, x)`, or `record[key] = x`" },
    .{ "push_back", "push" },
    .{ "extend", "use `xs = xs + ys`" },
    .{ "concat", "use `a + b`, for lists and for strings" },
    .{ "insert", "use `record[key] = x`, or `slice(xs, 0, i) + [x] + slice(xs, i)`" },
    .{ "set", "use `record[key] = x`; for a set use `unique(list)`" },
    .{ "shift", "use `remove(xs, 0)`" },
    .{ "unshift", "use `xs = [x] + xs`" },
    .{ "splice", "use `remove(xs, i)`, or join slices: `slice(xs, 0, i) + slice(xs, i + n)`" },
    .{ "delete", "remove" },
    .{ "substring", "slice" },
    .{ "substr", "use `slice(text, start, end)`; the third argument is an end, not a length" },
    .{ "charAt", "use `text[i]`" },
    .{ "at", "use `xs[i]`; the last item is `xs[len(xs) - 1]`" },
    .{ "first", "use `xs[0]`" },
    .{ "last", "use `xs[len(xs) - 1]`" },
    .{ "chars", "use `split(text, \"\")`" },
    .{ "lines", "use `split(text, \"\\n\")`" },
    .{ "splitlines", "use `split(text, \"\\n\")`" },
    .{ "take", "use `slice(xs, 0, n)`" },
    .{ "skip", "use `slice(xs, n)`" },
    .{ "toFixed", "round" },
    .{ "pow", "multiply, as in `x * x`, or use a loop" },
    .{ "trunc", "floor" },
    .{ "avg", "use `sum(xs) / len(xs)`" },
    .{ "mean", "use `sum(xs) / len(xs)`" },
    .{ "average", "use `sum(xs) / len(xs)`" },
    .{ "forEach", "use a loop: `for x in xs { ... }`" },
    .{ "for_each", "use a loop: `for x in xs { ... }`" },
    .{ "each", "use a loop: `for x in xs { ... }`" },
    .{ "enumerate", "use `for i, x in xs { ... }`" },
    .{ "zip", "use `xs.map((x, i) => [x, ys[i]])`" },
    .{ "items", "use `for key, value in record { ... }`, or `entries(record)`" },
    .{ "some", "any" },
    .{ "every", "all" },
    .{ "collect", "remove it; `map` and `filter` return lists" },
    .{ "iter", "remove it; lists have `map` and `filter`" },
    .{ "toArray", "remove it; `map` and `filter` return lists" },
    .{ "list", "remove it; `map`, `filter`, `keys` and `values` return lists" },
    .{ "flatMap", "use `flat(xs.map(f))`" },
    .{ "flat_map", "use `flat(xs.map(f))`" },
    .{ "flatten", "flat" },
    .{ "fold", "reduce" },
    .{ "inject", "reduce" },
    .{ "sorted", "use `sort(xs)`, or `sort_by(xs, x => key)`" },
    .{ "toSorted", "use `sort(xs)`, or `sort_by(xs, x => key)`" },
    .{ "sortBy", "sort_by" },
    .{ "groupBy", "group_by" },
    .{ "localeCompare", "use `sort_by(xs, x => x.name)`" },
    .{ "reversed", "reverse" },
    .{ "toReversed", "reverse" },
    .{ "uniq", "unique" },
    .{ "distinct", "unique" },
    .{ "dedup", "unique" },
    .{ "hasOwnProperty", "has" },
    .{ "contains_key", "has" },
    .{ "has_key", "has" },
    .{ "assign", "merge" },
    .{ "update", "merge" },
    .{ "clone", "use `x + []` for a list, or `merge(r, {})` for a record" },
    .{ "copy", "use `x + []` for a list, or `merge(r, {})` for a record" },
    .{ "padStart", "use `repeat(\" \", n - len(text)) + text`" },
    .{ "padEnd", "use `text + repeat(\" \", n - len(text))`" },
    .{ "match", "there are no regular expressions; use `contains`, `starts_with`, `split` or `index_of`" },
    .{ "test", "there are no regular expressions; use `contains`, `starts_with`, `split` or `index_of`" },
    .{ "json", "from_json" },
    .{ "then", "remove it; every call waits for its result, so use the value directly" },
    .{ "unwrap", "remove it; calls return plain values, and errors go to `catch`" },
    .{ "isinstance", "use `type(x) == \"list\"`" },
    .{ "typeof", "type" },
    .{ "isNaN", "use `num(text) == null`; numbers are never NaN" },
    .{ "error", "fail" },
    .{ "panic", "fail" },
    .{ "Error", "fail" },
    .{ "exit", "use `return value` at the top level" },
    .{ "require", "there are no modules; every builtin and tool is already available" },
    .{ "eval", "code cannot be created at run time; write it as part of the script" },
    .{ "fetch", "a script reaches the outside only through its tools" },
    .{ "open", "a script reaches files only through its tools" },
    .{ "sleep", "a script cannot wait; every tool call already waits for its result" },
    .{ "setTimeout", "a script cannot wait; every tool call already waits for its result" },
    .{ "dict", "write a record: `{}`" },
    .{ "tuple", "write a list: `[a, b]`" },
    .{ "random", "there are no random numbers" },
    .{ "now", "there is no clock; use a tool if one returns the time" },
});

const foreign_values = Foreign.initComptime(.{
    .{ "None", "use `null`" },
    .{ "nil", "use `null`" },
    .{ "undefined", "use `null`" },
    .{ "NULL", "use `null`" },
    .{ "Null", "use `null`" },
    .{ "True", "use `true`" },
    .{ "TRUE", "use `true`" },
    .{ "False", "use `false`" },
    .{ "FALSE", "use `false`" },
    .{ "NaN", "numbers are never NaN; use `null` for a missing number" },
    .{ "Infinity", "numbers are always finite; use `null`, or start from the first item" },
    .{ "this", "there are no objects with methods; pass the record as an argument" },
    .{ "self", "there are no objects with methods; pass the record as an argument" },
    .{ "super", "there are no classes" },
    .{ "arguments", "name the parameters, or take a list" },
    .{ "Math", "the math functions are builtins, as in `floor(x)`, `round(x, 2)` and `max(a, b)`" },
    .{ "JSON", "use `to_json(x)` and `from_json(text)`" },
    .{ "Object", "use `keys(r)`, `values(r)`, `entries(r)` and `merge(a, b)`" },
    .{ "console", "use `log(x)`" },
    .{ "Array", "write a list as `[ ... ]`, and test for one with `type(x) == \"list\"`" },
    .{ "Map", "use a record: `{}`" },
    .{ "Set", "use `unique(list)`" },
    .{ "Date", "there is no clock; use a tool if one returns the time" },
    .{ "Promise", "remove it; every call waits for its result" },
    .{ "process", "a script reaches the outside only through its tools" },
    .{ "os", "a script reaches the outside only through its tools" },
    .{ "sys", "a script reaches the outside only through its tools" },
    .{ "window", "a script reaches the outside only through its tools" },
});

/// `Object.keys` and the like.
const foreign_members = Foreign.initComptime(.{
    .{ "Object.assign", "merge" },
    .{ "Object.fromEntries", "fill a record in a loop: `for e in list { r[e.key] = e.value }`" },
    .{ "Object.hasOwn", "has" },
    .{ "Object.freeze", "remove it" },
    .{ "JSON.stringify", "to_json" },
    .{ "JSON.parse", "from_json" },
    .{ "json.dumps", "to_json" },
    .{ "json.loads", "from_json" },
    .{ "Math.pow", "multiply, as in `x * x`, or use a loop" },
    .{ "Math.trunc", "use `floor(x)`, or `ceil(x)` for a negative number" },
    .{ "Math.random", "there are no random numbers" },
    .{ "Array.isArray", "use `type(x) == \"list\"`" },
    .{ "Array.from", "use `range(n)` for numbers; `keys`, `values` and `split` already return lists" },
    .{ "Number.isInteger", "use `floor(x) == x`" },
    .{ "Number.isNaN", "use `num(text) == null`; numbers are never NaN" },
    .{ "Promise.all", "remove it; use `xs.map(x => namespace.tool({ ... }))`, as every call waits for its result" },
});

const type_names = [_][]const u8{ "null", "bool", "number", "string", "list", "record", "function", "secret" };

const Resolver = struct {
    arena: Allocator,
    reporter: *Reporter,
    options: Options,
    function: *const ast.Function,
    /// The innermost binding of each name.
    names: NameMap(*ast.Binding),
    /// Bindings of the open scopes.
    live: std.ArrayList(*ast.Binding) = .empty,
    /// Bindings of closed scopes, to explain a name used outside its block.
    closed: NameMap(*ast.Binding),
    scopes: u32 = 0,

    fn fail(r: *Resolver, code: []const u8, start: u32, end: u32, message: []const u8, hint: ?[]const u8) Error {
        return r.reporter.fail(code, start, end, message, hint);
    }

    fn text(r: *Resolver, comptime format: []const u8, args: anytype) Allocator.Error![]const u8 {
        return r.reporter.text(format, args);
    }

    fn lineOf(r: *const Resolver, position: u32) u32 {
        return locate(r.options.source, position).line;
    }

    // Scopes

    /// Makes `bindings` visible. Returns what `close` needs.
    fn open(r: *Resolver, bindings: []const *ast.Binding, state: @FieldType(ast.Binding, "state")) Error!usize {
        const mark = r.live.items.len;
        r.scopes += 1;
        const scope = r.scopes;
        for (bindings) |binding| {
            const entry = try r.names.getOrPut(r.arena, binding.name);
            binding.shadowed = if (entry.found_existing) entry.value_ptr.* else null;
            if (binding.shadowed) |other| if (other.scope == scope and !std.mem.eql(u8, binding.name, "_")) {
                const name = binding.name[0..clip(binding.name)];
                if (binding.kind == .parameter or binding.kind == .loop)
                    return r.fail("DuplicateName", binding.start, binding.end, try r.text("the name `{s}` is there twice", .{name}), "give each one its own name");
                return r.fail("DuplicateName", binding.start, binding.end, try r.text("`{s}` is already declared on line {d}", .{ name, r.lineOf(other.start) }), if (other.kind == .let and binding.kind == .let)
                    try r.text("to change it write `{s} = ...` without `let`", .{name})
                else
                    "choose another name");
            };
            binding.owner = r.function;
            binding.scope = scope;
            binding.state = if (binding.kind == .function) .declared else state;
            entry.value_ptr.* = binding;
            try r.live.append(r.arena, binding);
        }
        return mark;
    }

    fn close(r: *Resolver, mark: usize) Allocator.Error!void {
        while (r.live.items.len > mark) {
            const binding = r.live.pop().?;
            if (binding.shadowed) |outer| {
                r.names.getPtr(binding.name).?.* = outer;
            } else _ = r.names.remove(binding.name);
            try r.closed.put(r.arena, binding.name, binding);
        }
    }

    fn isGlobal(r: *const Resolver, name: []const u8) bool {
        return r.findBuiltin(name) != null or builtins.findPrelude(name) != null or r.options.tools.namespaces.contains(name);
    }

    fn findBuiltin(r: *const Resolver, name: []const u8) ?Builtin {
        if (r.options.library and std.mem.eql(u8, name, "sort_keys")) return .sort_keys;
        return Builtin.find(name);
    }

    fn lookup(r: *const Resolver, name: []const u8) ?*ast.Binding {
        var current = r.names.get(name);
        var later: ?*ast.Binding = null;
        while (current) |binding| : (current = binding.shadowed) {
            if (binding.state == .declared) return binding;
            if (binding.owner == r.function) continue;
            // A function that uses a variable declared further down.
            if (binding.literal != null) return binding;
            if (later == null) later = binding;
            // `let keys = rs.map(r => keys(r))` means the outer `keys`.
            if (binding.state != .initializing and !r.isGlobal(name)) return binding;
        }
        return if (r.isGlobal(name)) null else later;
    }

    fn use(r: *Resolver, binding: *ast.Binding) Target {
        if (binding.owner != r.function) binding.captured = true;
        return .{ .variable = binding };
    }

    // Statements

    fn block(r: *Resolver, body: ast.Block) Error!void {
        const mark = try r.open(body.bindings, .later);
        for (body.statements, 1..) |*statement, n| {
            try r.stmt(statement);
            // The last one can be the result of the script or function.
            if (n != body.statements.len and statement.kind == .expr) try r.checkUsed(&statement.kind.expr);
        }
        try r.close(mark);
    }

    /// `xs.sort()` alone does nothing, though in other languages it changes
    /// the list.
    fn checkUsed(r: *Resolver, e: *const Expr) Error!void {
        if (e.kind != .postfix) return;
        const steps = e.kind.postfix.steps;
        const name = switch (callTarget(steps) orelse return) {
            .builtin => |builtin| switch (builtin) {
                .sort, .reverse, .unique, .flat, .merge, .trim, .upper, .lower, .replace => @tagName(builtin),
                else => return,
            },
            .prelude => |i| if (std.mem.eql(u8, builtins.prelude[i].name, "sort_by")) "sort_by" else return,
            else => return,
        };
        const last = steps[steps.len - 1];
        const start = if (steps.len == 1 and last.kind == .call) e.start else last.start;
        return r.fail("UnusedResult", start, last.end, try r.text("`{s}` returns a new value and changes nothing", .{name}), try r.text("keep the result, as in `x = {s}(x)`", .{name}));
    }

    fn stmt(r: *Resolver, statement: *ast.Stmt) Error!void {
        switch (statement.kind) {
            .declare => |*s| {
                s.binding.state = .initializing;
                try r.expr(&s.value);
                s.binding.state = .declared;
                s.binding.plain = isPlain(&s.value);
            },
            .function => |s| try r.functionBody(s.function),
            .assign => |*s| {
                if (s.target.kind == .name) {
                    try r.assigned(&s.target);
                } else try r.expr(&s.target);
                try r.expr(&s.value);
            },
            .expr => |*e| try r.expr(e),
            .@"if" => |s| {
                for (s.arms) |*arm| {
                    try r.expr(&arm.condition);
                    try r.block(arm.body);
                }
                if (s.otherwise) |body| try r.block(body);
            },
            .@"while" => |*s| {
                try r.expr(&s.condition);
                try r.block(s.body);
            },
            .@"for" => |s| {
                try r.expr(&s.iterable);
                if (s.end) |*end| try r.expr(end);
                var names: [2]*ast.Binding = .{ s.value, s.value };
                if (s.key) |key| names[0] = key;
                const mark = try r.open(names[if (s.key == null) 1 else 0..], .declared);
                try r.block(s.body);
                try r.close(mark);
            },
            .@"break", .@"continue" => {},
            .@"return" => |*value| if (value.*) |*e| try r.expr(e),
            .@"try" => |s| {
                try r.block(s.body);
                const caught: []const *ast.Binding = if (s.caught) |*binding| binding[0..1] else &.{};
                const mark = try r.open(caught, .declared);
                try r.block(s.handler);
                try r.close(mark);
            },
            .block => |body| try r.block(body),
        }
    }

    fn assigned(r: *Resolver, target: *Expr) Error!void {
        const name = target.kind.name.text;
        const shown = name[0..clip(name)];
        const binding = r.lookup(name) orelse {
            if (r.names.contains(name) or r.closed.contains(name)) return r.unknownName(target, false);
            var closest: Closest = .init(name);
            for (r.live.items) |live| if (live.state == .declared) closest.offer(live.name);
            const hint = if (closest.name) |best|
                try r.text("did you mean `{s}`? A new variable needs `let {s} = ...`", .{ best, shown })
            else
                try r.text("write `let {s} = ...` to create it", .{shown});
            return r.fail("UnknownName", target.start, target.end, try r.text("`{s}` is not declared", .{shown}), hint);
        };
        switch (binding.kind) {
            .@"const" => return r.fail("ConstAssignment", target.start, target.end, try r.text("`{s}` is a `const` and cannot be assigned again", .{shown}), try r.text("declare it with `let {s} = ...` on line {d}", .{ shown, r.lineOf(binding.start) })),
            .function => return r.fail("ConstAssignment", target.start, target.end, try r.text("`{s}` is a function declared on line {d}", .{ shown, r.lineOf(binding.start) }), "use another name for the variable"),
            else => {},
        }
        binding.reassigned = true;
        target.kind.name.target = r.use(binding);
    }

    fn functionBody(r: *Resolver, function: *ast.Function) Error!void {
        const outer = r.function;
        r.function = function;
        const mark = try r.open(function.params, .declared);
        try r.block(function.body);
        try r.close(mark);
        r.function = outer;
    }

    // Expressions

    fn expr(r: *Resolver, e: *Expr) Error!void {
        switch (e.kind) {
            .null, .bool, .int, .float, .string => {},
            .template, .list => |items| for (items) |*item| try r.expr(item),
            .record => |fields| for (fields) |*field| try r.expr(&field.value),
            .function => |function| try r.functionBody(function),
            .name => |*name| name.target = try r.nameValue(e),
            .unary => |u| try r.expr(u.operand),
            .chain => |c| {
                try r.expr(c.first);
                for (c.links) |*link| try r.expr(&link.right);
                if (c.links[0].op == .eq or c.links[0].op == .ne) {
                    try r.checkTypeName(c.first, &c.links[0].right);
                    try r.checkTypeName(&c.links[0].right, c.first);
                }
            },
            .ternary => |t| {
                for (t.arms) |*arm| {
                    try r.expr(&arm.condition);
                    try r.expr(&arm.value);
                }
                try r.expr(t.otherwise);
            },
            .postfix => |p| try r.postfix(p.base, p.steps),
        }
    }

    /// `type(x) == "array"` would silently be false.
    fn checkTypeName(r: *Resolver, call: *const Expr, literal: *const Expr) Error!void {
        if (literal.kind != .string or call.kind != .postfix) return;
        const target = callTarget(call.kind.postfix.steps) orelse return;
        if (target != .builtin or target.builtin != .type) return;
        const name = literal.kind.string;
        for (type_names) |known| if (std.mem.eql(u8, known, name)) return;
        const others = Foreign.initComptime(.{
            .{ "array", "list" },   .{ "Array", "list" }, .{ "object", "record" },  .{ "dict", "record" },
            .{ "map", "record" },   .{ "int", "number" }, .{ "integer", "number" }, .{ "float", "number" },
            .{ "boolean", "bool" }, .{ "str", "string" }, .{ "text", "string" },    .{ "undefined", "null" },
            .{ "None", "null" },    .{ "nil", "null" },
        });
        return r.fail("InvalidArguments", literal.start, literal.end, try r.text("`type` never returns \"{s}\"", .{name[0..clip(name)]}), if (others.get(name)) |known|
            try r.text("use \"{s}\"", .{known})
        else
            builtins.Builtin.type.info().signature);
    }

    /// The meaning of a name that is used as a value.
    fn nameValue(r: *Resolver, e: *const Expr) Error!Target {
        const name = e.kind.name.text;
        if (r.lookup(name)) |binding| return r.use(binding);
        if (r.options.tools.namespaces.contains(name)) {
            const first = for (r.options.tools.signatures) |signature| {
                if (std.mem.startsWith(u8, signature.name, name) and signature.name[name.len..].len > 0 and signature.name[name.len] == '.') break signature;
            } else unreachable;
            return r.fail("InvalidArguments", e.start, e.end, try r.text("`{s}` is a namespace of tools, not a value", .{name}), try r.text("call one of its tools: {f}", .{first}));
        }
        if (r.findBuiltin(name)) |builtin| return .{ .builtin = builtin };
        if (builtins.findPrelude(name)) |found| return .{ .prelude = preludeIndex(found) };
        return r.unknownName(e, false);
    }

    fn postfix(r: *Resolver, base: *Expr, steps: []ast.Step) Error!void {
        var rest = steps;
        const first = &steps[0];
        if (base.kind == .name) named: {
            const name = base.kind.name.text;
            const variable = r.lookup(name);
            switch (first.kind) {
                .call => |*call| {
                    if (variable) |binding| {
                        base.kind.name.target = r.use(binding);
                        try r.checkVariableCall(base, binding, call);
                    } else if (r.findBuiltin(name)) |builtin| {
                        try r.checkBuiltinCall(base.start, base.end, builtin, call.args, null);
                        call.target = .{ .builtin = builtin };
                    } else if (builtins.findPrelude(name)) |found| {
                        try r.checkPreludeCall(base.start, base.end, found, call.args, null);
                        call.target = .{ .prelude = preludeIndex(found) };
                    } else return r.unknownName(base, true);
                    try r.arguments(call);
                },
                .method => |*method| {
                    if (variable != null) {
                        try r.checkHiddenTool(name, variable.?, first);
                        break :named;
                    }
                    const tools = r.options.tools;
                    if (!tools.namespaces.contains(name)) {
                        if (!r.isGlobal(name)) return r.unknownObject(base, first);
                        break :named;
                    }
                    const index = try tools.find(r.reporter, name, method.name) orelse return r.unknownTool(name, first);
                    try r.checkCapabilityCall(first, index);
                    method.call.target = .{ .capability = index };
                    for (method.call.args) |*arg| try r.expr(arg);
                },
                .field => |field| {
                    if (variable != null) break :named;
                    if (try r.options.tools.find(r.reporter, name, field)) |index| {
                        return r.fail("InvalidArguments", base.start, first.end, try r.text("the tool `{s}.{s}` must be called", .{ name, field }), try r.text("{f}; as a function write `x => {s}.{s}({{ ... }})`", .{ r.options.tools.signatures[index], name, field }));
                    }
                    if (r.options.tools.namespaces.contains(name)) return r.unknownTool(name, first);
                    if (!r.isGlobal(name)) return r.unknownObject(base, first);
                    break :named;
                },
                .index => break :named,
            }
            rest = steps[1..];
        }
        if (rest.len == steps.len) try r.expr(base);
        for (rest, steps.len - rest.len..) |*step, i| switch (step.kind) {
            .field => {},
            .index => |key| try r.expr(key),
            .call => |*call| try r.arguments(call),
            .method => |*method| {
                // The receiver as written, if it is a single value.
                const receiver: ?*const Expr = if (i == 0) base else null;
                const name = method.name;
                if (r.findBuiltin(name)) |builtin| {
                    try r.checkBuiltinCall(step.start, step.end, builtin, method.call.args, .{ .literal = receiver });
                    method.call.target = .{ .builtin = builtin };
                } else if (builtins.findPrelude(name)) |found| {
                    try r.checkPreludeCall(step.start, step.end, found, method.call.args, .{ .literal = receiver });
                    method.call.target = .{ .prelude = preludeIndex(found) };
                } else return r.unknownMethod(step);
                try r.arguments(&method.call);
            },
        };
    }

    fn arguments(r: *Resolver, call: *ast.Call) Error!void {
        for (call.args) |*arg| try r.expr(arg);
    }

    // Checks of calls

    /// The value before the dot of a method call, which is the first argument.
    const Receiver = struct { literal: ?*const Expr };

    fn plural(n: usize) []const u8 {
        return if (n == 1) "" else "s";
    }

    fn checkVariableCall(r: *Resolver, base: *const Expr, binding: *const ast.Binding, call: *const ast.Call) Error!void {
        const name = binding.name[0..clip(binding.name)];
        if (binding.plain and !binding.reassigned and binding.state == .declared) {
            const line = r.lineOf(binding.start);
            if (r.isGlobal(binding.name))
                return r.fail("NotAFunction", base.start, base.end, try r.text("`{s}` is a variable here, and hides the builtin `{s}`", .{ name, name }), try r.text("rename the variable declared on line {d}", .{line}));
            return r.fail("NotAFunction", base.start, base.end, try r.text("`{s}` is not a function", .{name}), try r.text("it is declared on line {d}; use `{s}[i]` for an item", .{ line, name }));
        }
        if (binding.kind != .function and binding.kind != .@"const") return;
        const function = binding.literal orelse return;
        if (function.params.len == call.args.len) return;
        var signature: std.Io.Writer.Allocating = .init(r.arena);
        writeParams(&signature.writer, name, function.params) catch return error.OutOfMemory;
        return r.fail("WrongArguments", base.start, base.end, try r.text("`{s}` takes {d} argument{s}, got {d}", .{ name, function.params.len, plural(function.params.len), call.args.len }), try r.text("it is declared on line {d} as `{s}`", .{ r.lineOf(binding.start), signature.written() }));
    }

    fn writeParams(writer: *std.Io.Writer, name: []const u8, params: []const *ast.Binding) std.Io.Writer.Error!void {
        try writer.print("{s}(", .{name});
        for (params, 0..) |param, i| try writer.print("{s}{s}", .{ if (i == 0) "" else ", ", param.name[0..clip(param.name)] });
        try writer.writeByte(')');
    }

    fn wrongCount(r: *Resolver, start: u32, end: u32, name: []const u8, min: usize, max: usize, given: usize, is_method: bool, hint: []const u8) Error {
        const wanted = if (min == max)
            try r.text("{d} argument{s}", .{ min, plural(min) })
        else if (max == Builtin.VARIADIC)
            try r.text("{d} to {d} arguments", .{ min, max })
        else
            try r.text("{d} or {d} arguments", .{ min, max });
        const note = if (is_method) ", counting the value before the dot" else "";
        return r.fail("WrongArguments", start, end, try r.text("`{s}` takes {s}, got {d}{s}", .{ name, wanted, given, note }), hint);
    }

    fn checkBuiltinCall(r: *Resolver, start: u32, end: u32, builtin: Builtin, args: []const Expr, receiver: ?Receiver) Error!void {
        const info = builtin.info();
        const name = @tagName(builtin);
        const given = args.len + @intFromBool(receiver != null);
        if (given < info.min or given > info.max) {
            const hint = if (builtin == .sort and given == 2) "use `sort_by(xs, x => x.size)`; add `.reverse()` for the largest first" else info.signature;
            return r.wrongCount(start, end, name, info.min, info.max, given, receiver != null, hint);
        }
        const first = if (receiver) |x| x.literal orelse return else &args[0];
        // `", ".join(xs)`
        if (builtin == .join and first.kind == .string)
            return r.fail("WrongArguments", first.start, first.end, "`join` takes the list first, then the separator", "write `xs.join(\", \")`");
    }

    fn checkPreludeCall(r: *Resolver, start: u32, end: u32, prelude: *const builtins.Prelude, args: []const Expr, receiver: ?Receiver) Error!void {
        const given = args.len + @intFromBool(receiver != null);
        if (receiver == null and args.len > 0 and args[0].kind == .function)
            return r.fail("WrongArguments", args[0].start, args[0].end, try r.text("`{s}` takes the list first, then the function", .{prelude.name}), prelude.signature);
        if (given != prelude.params) return r.wrongCount(start, end, prelude.name, prelude.params, prelude.params, given, receiver != null, prelude.signature);
        const callback = &args[if (receiver == null) 1 else 0];
        switch (callback.kind) {
            .null, .bool, .int, .float, .string, .template, .list, .record => {},
            else => return,
        }
        const hint = if (callback.kind == .string and isName(callback.kind.string))
            try r.text("write `x => x.{s}`", .{callback.kind.string})
        else
            prelude.signature;
        return r.fail("WrongArguments", callback.start, callback.end, try r.text("`{s}` needs a function here", .{prelude.name}), hint);
    }

    fn checkCapabilityCall(r: *Resolver, step: *const ast.Step, index: u32) Error!void {
        const signature = r.options.tools.signatures[index];
        const args = step.kind.method.call.args;
        const given: ?*const Expr = switch (args.len) {
            0 => null,
            1 => &args[0],
            else => return r.fail("InvalidArguments", args[1].start, args[1].end, try r.text("`{s}` takes one record of named fields", .{signature.name}), try r.text("{f}", .{signature})),
        };
        if (given) |arg| switch (arg.kind) {
            .record => {},
            .null, .bool, .int, .float, .string, .template, .list, .function => return r.fail("InvalidArguments", arg.start, arg.end, try r.text("`{s}` takes one record of named fields", .{signature.name}), try r.text("{f}", .{signature})),
            else => return,
        };
        const whole: Expr = .{ .start = step.start, .end = step.end, .kind = .{ .record = &.{} } };
        try r.checkLiteral(.{ .record = signature.params }, given orelse &whole, "args", signature);
    }

    /// Checks the parts of an argument that are written out.
    fn checkLiteral(r: *Resolver, declared: types.Type, e: *const Expr, path: []const u8, signature: Signature) Error!void {
        var t = declared;
        while (t == .optional) t = if (e.kind == .null) return else t.optional.*;
        const data: Data = switch (e.kind) {
            .null => .null,
            .bool => |b| .{ .bool = b },
            .int => |i| .{ .int = i },
            .float => |f| .{ .float = f },
            .string => |s| .{ .string = s },
            .template => if (t == .choice) return else .{ .string = "" },
            .function => return r.invalidArgument(e.start, e.end, try r.text("`{s}` cannot be a function", .{path}), signature),
            .list => |items| {
                if (t == .any) return;
                if (t != .list) return r.checkData(t, .{ .list = &.{} }, e.start, e.end, path, signature);
                for (items, 0..) |*item, i| {
                    if (item.kind == .name or item.kind == .postfix) continue;
                    try r.checkLiteral(t.list.*, item, try r.text("{s}[{d}]", .{ path, i }), signature);
                }
                return;
            },
            .record => |fields| {
                if (t == .any) return;
                if (t != .record) return r.checkData(t, .{ .record = &.{} }, e.start, e.end, path, signature);
                for (fields) |*field| {
                    const known = for (t.record) |known| {
                        if (std.mem.eql(u8, known.name, field.name)) break known;
                    } else {
                        const unknown: Data = .{ .record = &.{.{ .name = field.name, .value = .null }} };
                        return r.checkData(t, unknown, field.start, field.end, path, signature);
                    };
                    try r.checkLiteral(known.type, &field.value, try r.text("{s}.{s}", .{ path, known.name }), signature);
                }
                for (t.record) |known| {
                    if (!known.required) continue;
                    for (fields) |field| {
                        if (std.mem.eql(u8, known.name, field.name)) break;
                    } else return r.invalidArgument(e.start, e.end, try r.text("`{s}` is missing required field `{s}: {f}`", .{ path, known.name, known.type }), signature);
                }
                return;
            },
            else => return,
        };
        return r.checkData(t, data, e.start, e.end, path, signature);
    }

    fn checkData(r: *Resolver, t: types.Type, data: Data, start: u32, end: u32, path: []const u8, signature: Signature) Error!void {
        var problem: std.Io.Writer.Allocating = .init(r.arena);
        types.check(t, data, path, &problem.writer) catch |err| return switch (err) {
            error.WriteFailed => error.OutOfMemory,
            error.TypeMismatch => r.invalidArgument(start, end, problem.written(), signature),
        };
    }

    fn invalidArgument(r: *Resolver, start: u32, end: u32, problem: []const u8, signature: Signature) Error {
        return r.fail("InvalidArguments", start, end, problem, try r.text("{f}", .{signature}));
    }

    /// A call that was meant for a tool, but goes to a variable.
    fn checkHiddenTool(r: *Resolver, name: []const u8, variable: *const ast.Binding, step: *const ast.Step) Error!void {
        const method = step.kind.method;
        if (!r.options.tools.namespaces.contains(name)) return;
        const with_record = method.call.args.len == 1 and method.call.args[0].kind == .record;
        const is_function = r.findBuiltin(method.name) != null or builtins.findPrelude(method.name) != null;
        if (is_function and !(with_record and try r.options.tools.find(r.reporter, name, method.name) != null)) return;
        return r.fail("UnknownFunction", variable.start, variable.end, try r.text("the variable `{s}` hides the tools of the namespace `{s}`, so `{s}.{s}` is not reachable on line {d}", .{
            name, name, name, method.name[0..clip(method.name)], r.lineOf(step.start),
        }), "rename the variable");
    }

    // Unknown names

    /// Explains the replacement for a name of another language.
    fn replacement(r: *Resolver, use_instead: []const u8) Allocator.Error![]const u8 {
        const signature = signatureOf(use_instead) orelse return use_instead;
        return r.text("use `{s}`: {s}", .{ use_instead, signature });
    }

    fn signatureOf(name: []const u8) ?[]const u8 {
        if (Builtin.find(name)) |builtin| return builtin.info().signature;
        if (builtins.findPrelude(name)) |prelude| return prelude.signature;
        return null;
    }

    /// What to use for a misspelled name of another language, like `lenght`.
    fn misspelled(name: []const u8) ?[]const u8 {
        var closest: Closest = .init(name);
        for (foreign_functions.keys()) |foreign| closest.offer(foreign);
        return foreign_functions.get(closest.name orelse return null);
    }

    fn offerFunctions(closest: *Closest) void {
        for (std.enums.values(Builtin)) |builtin| if (builtin != .sort_keys) closest.offer(@tagName(builtin));
        for (builtins.prelude) |prelude| closest.offer(prelude.name);
    }

    /// The tool whose name without the namespace is the closest to `name`.
    fn closestTool(r: *const Resolver, name: []const u8, namespace: ?[]const u8, exact: bool) ?Signature {
        var closest: Closest = .init(name);
        var best: ?Signature = null;
        for (r.options.tools.signatures) |signature| {
            const dot = std.mem.findScalar(u8, signature.name, '.') orelse continue;
            if (namespace) |wanted| if (!std.mem.eql(u8, wanted, signature.name[0..dot])) continue;
            const tool = signature.name[dot + 1 ..];
            if (exact) {
                if (std.mem.eql(u8, tool, name)) return signature;
                continue;
            }
            const before = closest.best;
            closest.offer(tool);
            if (closest.best != before) best = signature;
        }
        return best;
    }

    fn unknownName(r: *Resolver, e: *const Expr, is_call: bool) Error {
        const name = e.kind.name.text;
        const shown = name[0..clip(name)];
        const message = try r.text("`{s}` is not defined", .{shown});
        if (r.names.get(name)) |binding| {
            const hint = if (binding.state == .initializing)
                "its first value cannot use the variable itself"
            else
                "move the declaration up, before its first use";
            return r.fail("UnknownName", e.start, e.end, try r.text("`{s}` is used before its declaration on line {d}", .{ shown, r.lineOf(binding.start) }), hint);
        }
        if (r.closed.get(name)) |binding| {
            return r.fail("UnknownName", e.start, e.end, try r.text("`{s}` exists only inside the block on line {d}", .{ shown, r.lineOf(binding.start) }), try r.text("write `let {s} = null` before that block, and assign it inside with `{s} = ...`", .{ shown, shown }));
        }
        if (foreign_values.get(name)) |instead| return r.fail("UnknownName", e.start, e.end, message, instead);
        if (foreign_functions.get(name)) |instead| return r.fail("UnknownName", e.start, e.end, message, try r.replacement(instead));
        if (r.closestTool(name, null, true)) |signature|
            return r.fail("UnknownName", e.start, e.end, message, try r.text("use the tool with its namespace: {f}", .{signature}));

        var closest: Closest = .init(name);
        var i = r.live.items.len;
        while (i > 0) {
            i -= 1;
            if (r.live.items[i].state == .declared) closest.offer(r.live.items[i].name);
        }
        const variables = closest.best;
        offerFunctions(&closest);
        if (closest.best != variables) return r.fail("UnknownName", e.start, e.end, message, try r.text("did you mean `{s}`? {s}", .{ closest.name.?, signatureOf(closest.name.?).? }));
        for (r.options.tools.namespaces.keys()) |namespace| closest.offer(namespace);
        if (closest.name) |best| return r.fail("UnknownName", e.start, e.end, message, try r.text("did you mean `{s}`?", .{best}));
        if (r.closestTool(name, null, false)) |signature|
            return r.fail("UnknownName", e.start, e.end, message, try r.text("did you mean this tool? {f}", .{signature}));
        if (is_call) if (misspelled(name)) |instead| return r.fail("UnknownName", e.start, e.end, message, try r.replacement(instead));
        return r.fail("UnknownName", e.start, e.end, message, if (is_call)
            try r.text("define it with `fn {s}(...) {{ ... }}`{s}", .{ shown, try r.namespaceList() })
        else
            try r.text("declare it with `let {s} = ...`; text needs quotes", .{shown}));
    }

    fn namespaceList(r: *Resolver) Allocator.Error![]const u8 {
        const names = r.options.tools.namespaces.keys();
        if (names.len == 0) return "";
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(r.arena, "; tools are called as `namespace.tool({ ... })`, with the namespaces ");
        for (names[0..@min(names.len, 20)], 0..) |name, i| try out.print(r.arena, "{s}`{s}`", .{ if (i == 0) "" else ", ", name });
        return out.items;
    }

    /// `base.step` where `base` is no variable and no namespace.
    fn unknownObject(r: *Resolver, base: *const Expr, step: *const ast.Step) Error {
        const name = base.kind.name.text;
        const member = switch (step.kind) {
            .method => |method| method.name,
            .field => |field| field,
            else => unreachable,
        };
        if (r.names.contains(name) or r.closed.contains(name)) return r.unknownName(base, false);
        if (foreign_values.has(name) or std.mem.eql(u8, name, "json") or std.mem.eql(u8, name, "math") or std.mem.eql(u8, name, "Number") or std.mem.eql(u8, name, "String")) {
            const full = try r.text("{s}.{s}", .{ name, member[0..clip(member)] });
            const instead = foreign_members.get(full) orelse
                if (signatureOf(member) != null) member else foreign_functions.get(member) orelse foreign_values.get(name);
            if (instead) |known| return r.fail("UnknownName", base.start, step.end, try r.text("`{s}` is not defined", .{full}), try r.replacement(known));
        }
        var closest: Closest = .init(name);
        for (r.options.tools.namespaces.keys()) |namespace| closest.offer(namespace);
        const message = try r.text("`{s}` is not defined", .{name[0..clip(name)]});
        const tool = if (closest.name) |namespace|
            r.closestTool(member, namespace, true) orelse r.closestTool(member, namespace, false)
        else
            r.closestTool(member, null, true);
        // A variable that is as close is more likely than the namespace.
        for (r.live.items) |live| if (live.state == .declared) closest.offer(live.name);
        if (tool) |signature| if (closest.name == null or r.options.tools.namespaces.contains(closest.name.?))
            return r.fail("UnknownName", base.start, base.end, message, try r.text("did you mean `{s}`? {f}", .{ signature.name, signature }));
        if (closest.name) |best| return r.fail("UnknownName", base.start, base.end, message, try r.text("did you mean `{s}`?", .{best}));
        return r.fail("UnknownName", base.start, base.end, message, try r.text("declare it with `let {s} = ...`{s}", .{ name[0..clip(name)], try r.namespaceList() }));
    }

    fn unknownTool(r: *Resolver, namespace: []const u8, step: *const ast.Step) Error {
        const name = switch (step.kind) {
            .method => |method| method.name,
            .field => |field| field,
            else => unreachable,
        };
        const message = try r.text("the namespace `{s}` has no tool `{s}`", .{ namespace, name[0..clip(name)] });
        const near = r.closestTool(name, namespace, false) orelse r.closestTool(name, null, true);
        if (near) |signature| return r.fail("UnknownTool", step.start, step.end, message, try r.text("did you mean `{s}`? {f}", .{ signature.name, signature }));
        var out: std.ArrayList(u8) = .empty;
        var count: usize = 0;
        for (r.options.tools.signatures) |signature| {
            const dot = std.mem.findScalar(u8, signature.name, '.') orelse continue;
            if (!std.mem.eql(u8, signature.name[0..dot], namespace)) continue;
            count += 1;
            if (count > 20) continue;
            try out.print(r.arena, "{s}`{s}`", .{ if (count == 1) "" else ", ", signature.name });
        }
        return r.fail("UnknownTool", step.start, step.end, message, try r.text("it has {s}{s}", .{ out.items, if (count > 20) ", and more" else "" }));
    }

    fn unknownMethod(r: *Resolver, step: *const ast.Step) Error {
        const name = step.kind.method.name;
        const shown = name[0..clip(name)];
        const message = try r.text("there is no function `{s}`", .{shown});
        if (r.lookup(name) != null)
            return r.fail("UnknownFunction", step.start, step.end, try r.text("`{s}` is a variable, and only builtin functions can follow a dot", .{shown}), try r.text("write `{s}(x)` instead of `x.{s}()`", .{ shown, shown }));
        if (foreign_functions.get(name)) |instead| return r.fail("UnknownFunction", step.start, step.end, message, try r.replacement(instead));
        const stored = try r.text("for a function stored in a field write `(x.{s})(...)`", .{shown});
        var closest: Closest = .init(name);
        offerFunctions(&closest);
        const best = closest.name orelse {
            const instead = misspelled(name) orelse return r.fail("UnknownFunction", step.start, step.end, message, stored);
            return r.fail("UnknownFunction", step.start, step.end, message, try r.text("{s}; {s}", .{ try r.replacement(instead), stored }));
        };
        return r.fail("UnknownFunction", step.start, step.end, message, try r.text("did you mean `{s}`? {s}; {s}", .{ best, signatureOf(best).?, stored }));
    }
};

fn preludeIndex(prelude: *const builtins.Prelude) u8 {
    return @intCast(prelude - &builtins.prelude[0]);
}

/// What the last step calls, if it is a call.
fn callTarget(steps: []const ast.Step) ?Target {
    return switch (steps[steps.len - 1].kind) {
        .call => |call| call.target,
        .method => |method| method.call.target,
        else => null,
    };
}

/// Whether the value is certainly not a function.
fn isPlain(e: *const Expr) bool {
    return switch (e.kind) {
        .null, .bool, .int, .float, .string, .template, .list, .record, .unary => true,
        .function, .name => false,
        .chain => |c| c.links[0].op != .jump_not_null,
        .ternary => |t| for (t.arms) |arm| {
            if (!isPlain(&arm.value)) break false;
        } else isPlain(t.otherwise),
        .postfix => |p| switch (callTarget(p.steps) orelse return false) {
            .builtin => |builtin| switch (builtin) {
                .get, .pop, .remove => false,
                else => true,
            },
            .prelude => |i| !std.mem.eql(u8, builtins.prelude[i].name, "reduce") and !std.mem.eql(u8, builtins.prelude[i].name, "find"),
            .capability => true,
            .value, .variable => false,
        },
    };
}

fn isName(name: []const u8) bool {
    if (name.len == 0 or name.len > 80 or std.ascii.isDigit(name[0])) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}
