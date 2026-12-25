//! Turns plain Zig structs into capabilities a script can call.
//!
//! ```
//! const Git = struct {
//!     pub const docs = .{ .log = "List recent commits" };
//!     pub fn log(call: *Call, args: struct { limit: u32 = 10 }) ![]const Commit { ... }
//! };
//! const tools = Registry.init(.{ .git = Git });
//! ```
//!
//! A tool is a public function whose first parameter is `*Call`. Everything
//! else in the struct is ignored. It returns `T`, `!T` or `Outcome(T)`. The
//! signature, the decoder of the arguments and the encoder of the result come
//! from its type, so they cannot disagree with the code.
//!
//! Supported types: `bool`, integers, floats, exhaustive enums, `[]const u8`
//! as text, const slices, optionals, structs, `SecretHandle`, `Data` for any
//! value, and `void`. In arguments, a field with a default and an optional
//! field may be left out.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const data_module = @import("data.zig");
const Data = data_module.Data;
const SecretHandle = data_module.SecretHandle;
const diagnostic = @import("diagnostic.zig");
const types = @import("types.zig");
const Type = types.Type;
const Signature = types.Signature;
const builtins = @import("builtins.zig");

/// Upper bound of what `discover` writes, give or take one line.
pub const DISCOVER_LIMIT = 6000;
const MAX_MATCHES = 12;
const MAX_WORDS = 16;
const MAX_TYPE_DEPTH = 16;
const REDACTED = "[redacted]";

/// What a tool that may take long returns: its value, or the key of the event
/// that will bring the value.
pub fn Outcome(comptime T: type) type {
    return union(enum) {
        value: T,
        @"suspend": []const u8,

        pub const Value = T;
    };
}

/// The host's own state, for `Call.context`.
pub const Context = struct {
    pointer: *anyopaque,
    type_id: *const u8,

    pub fn of(pointer: anytype) Context {
        return .{ .pointer = pointer, .type_id = typeId(@typeInfo(@TypeOf(pointer)).pointer.child) };
    }

    fn typeId(comptime T: type) *const u8 {
        return &struct {
            const Owner = T;
            var id: u8 = 0;
        }.id;
    }
};

/// What a tool gets besides its arguments.
pub const Call = struct {
    /// Freed after the call. The result may point into it.
    arena: Allocator,
    secrets: *const Secrets,
    host: ?Context = null,
    message: []const u8 = "",

    /// The state the host supplied. A wrong type is a bug in the host.
    pub fn context(call: *Call, comptime T: type) *T {
        const host = call.host orelse @panic("the host supplied no context");
        if (host.type_id != Context.typeId(T)) @panic("the context of the host is not a " ++ @typeName(T));
        return @ptrCast(@alignCast(host.pointer));
    }

    /// The bytes behind a handle. They must not be returned or logged.
    pub fn secret(call: *Call, handle: SecretHandle) error{ToolFailed}![]const u8 {
        return call.secrets.get(handle) orelse call.fail("the secret behind this handle does not exist", .{});
    }

    /// `return call.fail("no branch `{s}`", .{name})` raises an error that
    /// the script can read and catch.
    pub fn fail(call: *Call, comptime fmt: []const u8, args: anytype) error{ToolFailed} {
        call.message = std.fmt.allocPrint(call.arena, fmt, args) catch "out of memory";
        return error.ToolFailed;
    }
};

/// What came out of a tool. All text is free of secrets and valid UTF-8.
pub const Reply = union(enum) {
    value: Data,
    /// The wait key.
    waiting: []const u8,
    failed: Failure,

    pub const Failure = struct { code: []const u8, message: []const u8 };
};

/// Holds the bytes of secrets for tools. Scripts see only handles.
pub const Secrets = struct {
    gpa: Allocator,
    entries: std.AutoArrayHashMapUnmanaged(SecretHandle, []u8) = .empty,

    pub const none: Secrets = .{ .gpa = std.mem.Allocator.failing };
    pub const MIN_LENGTH = 8;

    pub fn init(gpa: Allocator) Secrets {
        return .{ .gpa = gpa };
    }

    pub fn deinit(s: *Secrets) void {
        for (s.entries.values()) |bytes| s.wipe(bytes);
        s.entries.deinit(s.gpa);
        s.* = undefined;
    }

    /// Stores a copy, and replaces an earlier secret of that name.
    ///
    /// Text from tools is searched for the bytes of every secret. A secret
    /// under 8 bytes also occurs in ordinary text by chance, and the holes
    /// this leaves would tell a script what the secret is.
    pub fn put(s: *Secrets, name: []const u8, bytes: []const u8) error{ SecretTooShort, OutOfMemory }!SecretHandle {
        if (bytes.len < MIN_LENGTH) return error.SecretTooShort;
        const handle: SecretHandle = .fromName(name);
        const copy = try s.gpa.dupe(u8, bytes);
        errdefer s.wipe(copy);
        const entry = try s.entries.getOrPut(s.gpa, handle);
        if (entry.found_existing) s.wipe(entry.value_ptr.*);
        entry.value_ptr.* = copy;
        return handle;
    }

    pub fn get(s: *const Secrets, handle: SecretHandle) ?[]const u8 {
        return s.entries.get(handle);
    }

    fn wipe(s: *Secrets, bytes: []u8) void {
        std.crypto.secureZero(u8, bytes);
        s.gpa.free(bytes);
    }

    /// Replaces every run of bytes that belongs to a secret, then repairs
    /// invalid UTF-8.
    pub fn cleanText(s: *const Secrets, arena: Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
        const found = for (s.entries.values()) |bytes| {
            if (std.mem.find(u8, text, bytes) != null) break true;
        } else false;
        const safe = if (found) try s.redact(arena, text) else text;
        if (std.unicode.utf8ValidateSlice(safe)) return safe;
        return std.fmt.allocPrint(arena, "{f}", .{std.unicode.fmtUtf8(safe)});
    }

    /// Secrets may overlap, so this marks bytes instead of cutting matches.
    fn redact(s: *const Secrets, arena: Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var covered: usize = 0;
        for (text, 0..) |c, i| {
            const inside = i < covered;
            for (s.entries.values()) |bytes| {
                if (std.mem.startsWith(u8, text[i..], bytes)) covered = @max(covered, i + bytes.len);
            }
            if (i >= covered) {
                try out.append(arena, c);
            } else if (!inside) {
                try out.appendSlice(arena, REDACTED);
            }
        }
        return out.items;
    }

    pub const CleanError = error{ OutOfMemory, NumberNotFinite, NestingTooDeep };

    /// Makes a value from outside fit for a script.
    pub fn clean(s: *const Secrets, arena: Allocator, data: Data) CleanError!Data {
        return s.cleanDepth(arena, data, 0);
    }

    fn cleanDepth(s: *const Secrets, arena: Allocator, data: Data, depth: usize) CleanError!Data {
        if (depth > data_module.MAX_DEPTH) return error.NestingTooDeep;
        switch (data) {
            .null, .bool, .int, .secret => return data,
            .float => |f| return if (std.math.isFinite(f)) data else error.NumberNotFinite,
            .string => |text| return .{ .string = try s.cleanText(arena, text) },
            .list => |items| {
                const out = try arena.alloc(Data, items.len);
                for (out, items) |*to, item| to.* = try s.cleanDepth(arena, item, depth + 1);
                return .{ .list = out };
            },
            .record => |fields| {
                const out = try arena.alloc(Data.Field, fields.len);
                for (out, fields) |*to, field| to.* = .{
                    .name = try s.cleanText(arena, field.name),
                    .value = try s.cleanDepth(arena, field.value, depth + 1),
                };
                return .{ .record = out };
            },
        }
    }
};

/// Checks and decodes a record of arguments for a host function that is not a
/// tool. Describes the first problem in `problem`.
pub fn read(comptime T: type, arena: Allocator, data: Data, problem: *Writer) error{ OutOfMemory, TypeMismatch, WriteFailed }!T {
    const expected = comptime typeOf(T, .argument, 0);
    try types.check(expected, data, "arguments", problem);
    return decode(T, arena, data);
}

const Invoker = *const fn (call: *Call, args: Data) anyerror!Reply;

pub const Registry = struct {
    /// Tools of one namespace are next to each other.
    signatures: []const Signature,
    invokers: []const Invoker,

    /// Takes a struct of namespaces: `.{ .git = Git, .build = Build }`.
    pub fn init(comptime namespaces: anytype) Registry {
        return comptime collect(namespaces);
    }

    fn collect(comptime namespaces: anytype) Registry {
        comptime {
            @setEvalBranchQuota(10_000_000);
            var signatures: []const Signature = &.{};
            var invokers: []const Invoker = &.{};
            for (@typeInfo(@TypeOf(namespaces)).@"struct".field_names) |namespace| {
                requireName(namespace);
                if (builtins.Builtin.find(namespace) != null or builtins.findPrelude(namespace) != null) {
                    @compileError("namespace `" ++ namespace ++ "` has the name of a builtin function");
                }
                const Tools = @field(namespaces, namespace);
                const before = signatures.len;
                for (@typeInfo(Tools).@"struct".decl_names) |name| {
                    if (!isTool(@TypeOf(@field(Tools, name)))) continue;
                    requireName(name);
                    signatures = signatures ++ .{signatureOf(Tools, namespace, name)};
                    invokers = invokers ++ .{invokerOf(@field(Tools, name))};
                }
                if (signatures.len == before) @compileError("no tools in " ++ @typeName(Tools));
                checkDocs(Tools);
            }
            return .{ .signatures = signatures, .invokers = invokers };
        }
    }

    /// Runs one tool. The caller has checked `args` against the signature.
    pub fn invoke(r: Registry, index: usize, call: *Call, args: Data) error{OutOfMemory}!Reply {
        const name = r.signatures[index].name;
        const reply = r.invokers[index](call, args) catch |err| return r.failure(name, call, err);
        return switch (reply) {
            .value => |value| .{ .value = call.secrets.clean(call.arena, value) catch |err| return r.failure(name, call, err) },
            .waiting => |key| .{ .waiting = try call.secrets.cleanText(call.arena, key) },
            .failed => unreachable, // invokers return errors
        };
    }

    fn failure(_: Registry, name: []const u8, call: *Call, err: anyerror) error{OutOfMemory}!Reply {
        const message = if (err == error.ToolFailed and call.message.len != 0)
            try std.fmt.allocPrint(call.arena, "`{s}`: {s}", .{ name, call.message })
        else
            try std.fmt.allocPrint(call.arena, "`{s}` failed: {s}", .{ name, @errorName(err) });
        return .{ .failed = .{ .code = @errorName(err), .message = try call.secrets.cleanText(call.arena, message) } };
    }

    /// Answers a search. An empty query lists all names, `ns` or `ns.tool`
    /// (or several of them) show exactly those, and other text is matched
    /// against names and docs. The same query always gives the same answer.
    pub fn discover(r: Registry, query: []const u8, writer: *Writer) Writer.Error!void {
        if (std.mem.trim(u8, query, SEPARATORS).len == 0) return r.overview(writer);
        if (try r.exact(query, writer)) return;

        var words: [MAX_WORDS][]const u8 = undefined;
        const wanted = words[0..split(query, &words)];
        var top: [MAX_MATCHES]Match = undefined;
        var len: usize = 0;
        var total: usize = 0;
        for (r.signatures, 0..) |signature, index| {
            const match: Match = .{ .index = index, .score = score(signature, wanted) };
            if (match.score == 0) continue;
            total += 1;
            var at = len;
            while (at > 0 and top[at - 1].score < match.score) at -= 1;
            if (at == MAX_MATCHES) continue;
            if (len < MAX_MATCHES) len += 1;
            std.mem.copyBackwards(Match, top[at + 1 .. len], top[at .. len - 1]);
            top[at] = match;
        }
        if (len == 0) return r.suggest(query, wanted, writer);
        // A tool that matches one word of many is noise next to a full match.
        while (top[len - 1].score * 3 < top[0].score) len -= 1;
        var listing: Listing = .{ .writer = writer };
        for (top[0..len]) |match| try listing.add(r.signatures[match.index]);
        listing.skipped += total - len;
        try listing.finish();
    }

    fn overview(r: Registry, writer: *Writer) Writer.Error!void {
        var used: usize = 0;
        var namespace: []const u8 = "";
        for (r.signatures, 0..) |signature, i| {
            if (used > DISCOVER_LIMIT) {
                return writer.print("\n... and {d} more tools; search with a query", .{r.signatures.len - i});
            }
            if (!std.mem.eql(u8, namespace, signature.namespace())) {
                namespace = signature.namespace();
                try writer.print("{s}{s}: ", .{ if (i == 0) "" else "\n", namespace });
                used += namespace.len + 3;
            } else try writer.writeAll(", ");
            try writer.writeAll(signature.tool());
            used += signature.tool().len + 2;
        }
        try writer.writeAll("\nQuery a namespace, `ns.tool`, or words to see signatures.");
    }

    fn exact(r: Registry, query: []const u8, writer: *Writer) Writer.Error!bool {
        var names = std.mem.tokenizeAny(u8, query, SEPARATORS);
        while (names.next()) |name| {
            for (r.signatures) |signature| {
                if (isNamed(signature, name)) break;
            } else return false;
        }
        var listing: Listing = .{ .writer = writer };
        for (r.signatures) |signature| {
            names.reset();
            while (names.next()) |name| if (isNamed(signature, name)) {
                try listing.add(signature);
                break;
            };
        }
        try listing.finish();
        return true;
    }

    fn suggest(r: Registry, query: []const u8, wanted: []const []const u8, writer: *Writer) Writer.Error!void {
        try writer.print("No tool matches `{s}`.", .{query[0..types.clip(query)]});
        var found: usize = 0;
        for (wanted) |word| {
            var closest: diagnostic.Closest = .init(word);
            for (r.signatures) |signature| {
                closest.offer(signature.namespace());
                closest.offer(signature.tool());
            }
            const name = closest.name orelse continue;
            try writer.print("{s}`{s}`", .{ if (found == 0) " Did you mean " else " or ", name });
            found += 1;
        }
        try writer.writeAll(if (found == 0) " Available:\n" else "? Available:\n");
        try r.overview(writer);
    }
};

const SEPARATORS = " \t\r\n,";

const Match = struct { index: usize, score: usize };

/// Writes signatures until the limit is reached.
const Listing = struct {
    writer: *Writer,
    used: usize = 0,
    skipped: usize = 0,

    fn add(l: *Listing, signature: Signature) Writer.Error!void {
        const size = std.fmt.count("{f}  // {s}\n", .{ signature, signature.doc });
        // The first one is written at any size, or it could never be seen.
        if (l.used != 0 and l.used + size > DISCOVER_LIMIT) {
            l.skipped += 1;
            return;
        }
        l.used += size;
        try l.writer.print("{f}  // {s}\n", .{ signature, signature.doc });
    }

    fn finish(l: *Listing) Writer.Error!void {
        if (l.skipped != 0) try l.writer.print("... and {d} more; use a narrower query\n", .{l.skipped});
    }
};

fn isNamed(signature: Signature, name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(signature.name, name) or std.ascii.eqlIgnoreCase(signature.namespace(), name);
}

/// Iterates over runs of letters and digits.
const Words = struct {
    text: []const u8,
    pos: usize = 0,

    fn next(w: *Words) ?[]const u8 {
        while (w.pos < w.text.len and !isLetter(w.text[w.pos])) w.pos += 1;
        const start = w.pos;
        while (w.pos < w.text.len and isLetter(w.text[w.pos])) w.pos += 1;
        return if (w.pos == start) null else w.text[start..w.pos];
    }

    fn isLetter(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c >= 0x80;
    }
};

fn split(query: []const u8, out: *[MAX_WORDS][]const u8) usize {
    var words: Words = .{ .text = query };
    var len: usize = 0;
    next: while (words.next()) |word| {
        if (len == MAX_WORDS) break;
        for ([_][]const u8{ "a", "an", "and", "for", "in", "of", "on", "or", "the", "to", "with" }) |common| {
            if (std.ascii.eqlIgnoreCase(word, common)) continue :next;
        }
        out[len] = word;
        len += 1;
    }
    return len;
}

fn score(signature: Signature, wanted: []const []const u8) usize {
    var total: usize = 0;
    for (wanted) |word| {
        total += 6 * similarity(word, signature.tool()) + 4 * similarity(word, signature.namespace()) +
            2 * similarity(word, signature.doc);
    }
    return total;
}

/// 2 if the text has the word, 1 if one is the start of the other, as in
/// `commit` and `commits`.
fn similarity(word: []const u8, text: []const u8) usize {
    var words: Words = .{ .text = text };
    var best: usize = 0;
    while (words.next()) |other| {
        const common = @min(word.len, other.len);
        if (!std.ascii.eqlIgnoreCase(word[0..common], other[0..common])) continue;
        if (word.len == other.len) return 2;
        if (common >= 3) best = 1;
    }
    return best;
}

// Everything below runs at compile time or is generated for one type.

const KEYWORDS = [_][]const u8{
    "let", "const", "fn",   "if",    "else", "while", "for", "in",  "break", "continue", "return",
    "try", "catch", "true", "false", "null", "and",   "or",  "not",
};

fn requireName(comptime name: []const u8) void {
    for (name, 0..) |c, i| switch (c) {
        'a'...'z', 'A'...'Z', '_' => {},
        '0'...'9' => if (i == 0) @compileError("not a name a script can write: " ++ name),
        else => @compileError("not a name a script can write: " ++ name),
    };
    for (KEYWORDS) |keyword| if (std.mem.eql(u8, name, keyword)) @compileError("`" ++ name ++ "` is a keyword of the language");
}

fn isTool(comptime F: type) bool {
    if (@typeInfo(F) != .@"fn") return false;
    const params = @typeInfo(F).@"fn".param_types;
    return params.len != 0 and params[0] == *Call;
}

fn ArgsOf(comptime F: type) type {
    const params = @typeInfo(F).@"fn".param_types;
    if (params.len == 1) return struct {};
    const Args = if (params.len == 2) params[1] orelse void else void;
    if (@typeInfo(Args) != .@"struct") @compileError("a tool takes `*Call` and at most one struct: " ++ @typeName(F));
    return Args;
}

fn ReturnOf(comptime F: type) type {
    const Return = @typeInfo(F).@"fn".return_type orelse @compileError("a tool cannot be generic: " ++ @typeName(F));
    return switch (@typeInfo(Return)) {
        .error_union => |info| info.payload,
        else => Return,
    };
}

fn isOutcome(comptime T: type) bool {
    return @typeInfo(T) == .@"union" and @hasDecl(T, "Value") and T == Outcome(T.Value);
}

fn signatureOf(comptime Tools: type, comptime namespace: []const u8, comptime name: []const u8) Signature {
    const F = @TypeOf(@field(Tools, name));
    const Return = ReturnOf(F);
    const full = namespace ++ "." ++ name;
    if (!@hasDecl(Tools, "docs") or !@hasField(@TypeOf(Tools.docs), name)) {
        @compileError("`" ++ full ++ "` has no line in `pub const docs` of " ++ @typeName(Tools));
    }
    const doc: []const u8 = @field(Tools.docs, name);
    if (doc.len == 0 or std.mem.findScalar(u8, doc, '\n') != null or !std.unicode.utf8ValidateSlice(doc)) {
        @compileError("the docs of `" ++ full ++ "` must be one line of text");
    }
    return .{
        .name = full,
        .doc = doc,
        .params = typeOf(ArgsOf(F), .argument, 0).record,
        .returns = typeOf(if (isOutcome(Return)) Return.Value else Return, .result, 0),
    };
}

/// Docs of a tool that was renamed or removed must not go unnoticed.
fn checkDocs(comptime Tools: type) void {
    for (@typeInfo(@TypeOf(Tools.docs)).@"struct".field_names) |name| {
        if (!@hasDecl(Tools, name) or !isTool(@TypeOf(@field(Tools, name)))) {
            @compileError(@typeName(Tools) ++ " documents a missing tool: " ++ name);
        }
    }
}

/// Results always have all fields, so a script need not test for them.
const Role = enum { argument, result };

fn typeOf(comptime T: type, comptime role: Role, comptime depth: usize) Type {
    if (depth > MAX_TYPE_DEPTH) @compileError("type is recursive or nested too deeply: " ++ @typeName(T));
    if (T == Data) return .any;
    if (T == SecretHandle) return .secret;
    if (T == []const u8) return .string;
    switch (@typeInfo(T)) {
        .void => return .null,
        .bool => return .bool,
        .float => return .float,
        .int => return .{ .int = .{
            .min = std.math.cast(i64, std.math.minInt(T)) orelse std.math.minInt(i64),
            .max = std.math.cast(i64, std.math.maxInt(T)) orelse std.math.maxInt(i64),
        } },
        .@"enum" => |info| {
            if (info.mode != .exhaustive or info.field_names.len == 0) @compileError("enum must be exhaustive and not empty: " ++ @typeName(T));
            var names: []const []const u8 = &.{};
            for (info.field_names) |name| names = names ++ .{name};
            return .{ .choice = names };
        },
        .optional => |info| {
            if (info.child == Data or info.child == void or @typeInfo(info.child) == .optional) {
                @compileError("null would be ambiguous: " ++ @typeName(T));
            }
            const child = typeOf(info.child, role, depth + 1);
            return .{ .optional = &child };
        },
        .pointer => |info| {
            if (info.size != .slice or !info.attrs.@"const" or info.sentinel_ptr != null) {
                @compileError("only const slices without sentinel are supported: " ++ @typeName(T));
            }
            const child = typeOf(info.child, role, depth + 1);
            return .{ .list = &child };
        },
        .@"struct" => |info| {
            if (info.is_tuple) @compileError("tuples are not supported: " ++ @typeName(T));
            var fields: []const Type.Field = &.{};
            for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
                if (attrs.@"comptime") @compileError("comptime fields are not supported: " ++ @typeName(T));
                const default = if (role == .argument) attrs.defaultValue(Field) else null;
                const optional = role == .argument and @typeInfo(Field) == .optional;
                fields = fields ++ .{Type.Field{
                    .name = name,
                    .type = typeOf(Field, role, depth + 1),
                    .required = default == null and !optional,
                    .default = if (default) |value| (if (optional and value == null) null else literal(Field, value)) else null,
                }};
            }
            return .{ .record = fields };
        },
        else => @compileError("type is not supported in tools: " ++ @typeName(T)),
    }
}

/// A value as script source.
fn literal(comptime T: type, comptime value: T) []const u8 {
    if (T == Data) return if (value == .null) "null" else @compileError("the only default of a `Data` field is null");
    if (T == SecretHandle) @compileError("a secret cannot have a default");
    if (T == []const u8) {
        var out: []const u8 = "\"";
        for (value) |c| out = out ++ switch (c) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\t' => "\\t",
            '\r' => "\\r",
            else => &[_]u8{c},
        };
        return out ++ "\"";
    }
    return switch (@typeInfo(T)) {
        .void => "null",
        .bool => if (value) "true" else "false",
        .int, .float => std.fmt.comptimePrint("{d}", .{value}),
        .@"enum" => "\"" ++ @tagName(value) ++ "\"",
        .optional => |info| if (value) |child| literal(info.child, child) else "null",
        .pointer => |info| {
            var out: []const u8 = "[";
            for (value, 0..) |item, i| out = out ++ (if (i == 0) "" else ", ") ++ literal(info.child, item);
            return out ++ "]";
        },
        .@"struct" => |info| {
            var out: []const u8 = "{";
            for (info.field_names, info.field_types, 0..) |name, Field, i| {
                out = out ++ (if (i == 0) " " else ", ") ++ name ++ ": " ++ literal(Field, @field(value, name));
            }
            return out ++ (if (info.field_names.len == 0) "}" else " }");
        },
        else => comptime unreachable, // typeOf ran first
    };
}

fn invokerOf(comptime tool: anytype) Invoker {
    const F = @TypeOf(tool);
    return struct {
        fn invoke(call: *Call, data: Data) anyerror!Reply {
            const result = if (@typeInfo(F).@"fn".param_types.len == 1)
                tool(call)
            else
                tool(call, try decode(ArgsOf(F), call.arena, data));
            const value = if (@typeInfo(@TypeOf(result)) == .error_union) try result else result;
            if (comptime !isOutcome(@TypeOf(value))) return .{ .value = try encode(call.arena, value) };
            return switch (value) {
                .value => |inner| .{ .value = try encode(call.arena, inner) },
                .@"suspend" => |key| if (key.len == 0) error.EmptyWaitKey else .{ .waiting = key },
            };
        }
    }.invoke;
}

const DecodeError = error{ OutOfMemory, TypeMismatch };

/// `types.check` words the errors, so this only has to refuse.
fn decode(comptime T: type, arena: Allocator, data: Data) DecodeError!T {
    if (T == Data) return data;
    if (T == SecretHandle) return if (data == .secret) data.secret else error.TypeMismatch;
    if (T == []const u8) return if (data == .string) data.string else error.TypeMismatch;
    switch (@typeInfo(T)) {
        .void => return if (data == .null) {} else error.TypeMismatch,
        .bool => return if (data == .bool) data.bool else error.TypeMismatch,
        .int => {
            const whole = switch (data) {
                .int => |i| i,
                .float => |f| types.wholeNumber(f) orelse return error.TypeMismatch,
                else => return error.TypeMismatch,
            };
            return std.math.cast(T, whole) orelse error.TypeMismatch;
        },
        .float => {
            const f: T = switch (data) {
                .int => |i| @floatFromInt(i),
                .float => |f| @floatCast(f),
                else => return error.TypeMismatch,
            };
            return if (std.math.isFinite(f)) f else error.TypeMismatch;
        },
        .@"enum" => {
            if (data != .string) return error.TypeMismatch;
            return std.meta.stringToEnum(T, data.string) orelse error.TypeMismatch;
        },
        .optional => |info| return if (data == .null) null else try decode(info.child, arena, data),
        .pointer => |info| {
            if (data != .list) return error.TypeMismatch;
            const out = try arena.alloc(info.child, data.list.len);
            for (out, data.list) |*to, item| to.* = try decode(info.child, arena, item);
            return out;
        },
        .@"struct" => |info| {
            if (data != .record) return error.TypeMismatch;
            var out: T = undefined;
            inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
                @field(out, name) = if (data.get(name)) |value|
                    try decode(Field, arena, value)
                else if (comptime attrs.defaultValue(Field)) |default|
                    default
                else if (@typeInfo(Field) == .optional)
                    null
                else
                    return error.TypeMismatch;
            }
            return out;
        },
        else => comptime unreachable, // typeOf ran first
    }
}

/// The value a script would see for `value`.
pub fn encode(arena: Allocator, value: anytype) error{ OutOfMemory, NumberTooLarge }!Data {
    const T = @TypeOf(value);
    if (T == Data) return value;
    if (T == SecretHandle) return .{ .secret = value };
    if (T == []const u8) return .{ .string = value };
    switch (@typeInfo(T)) {
        .void => return .null,
        .bool => return .{ .bool = value },
        .int => return .{ .int = std.math.cast(i64, value) orelse return error.NumberTooLarge },
        .float => return .{ .float = @floatCast(value) },
        .@"enum" => return .{ .string = @tagName(value) },
        .optional => return if (value) |child| encode(arena, child) else .null,
        .pointer => {
            const out = try arena.alloc(Data, value.len);
            for (out, value) |*to, item| to.* = try encode(arena, item);
            return .{ .list = out };
        },
        .@"struct" => |info| {
            const out = try arena.alloc(Data.Field, info.field_names.len);
            inline for (info.field_names, out) |name, *to| {
                to.* = .{ .name = name, .value = try encode(arena, @field(value, name)) };
            }
            return .{ .record = out };
        },
        else => comptime unreachable, // typeOf ran first
    }
}

const testing = std.testing;

const Example = struct {
    pub const docs = .{
        .echo = "Return every kind of argument",
        .count = "Count things in the host",
        .leak = "Return text around a secret by mistake",
        .fetch = "Download a file, which takes a while",
        .broken = "Fail in several ways",
        .open_key = "Get the handle of a key",
    };
    const Level = enum { low, high };
    const Point = struct { x: i8, y: f32 = 0.5 };

    const Everything = struct {
        flag: bool = true,
        small: u8,
        ratio: f64 = 1.5,
        level: Level = .low,
        text: []const u8 = "a\"b",
        tags: []const []const u8 = &.{"x"},
        point: ?Point = null,
        origin: Point = .{ .x = 1 },
        extra: Data = .null,
    };

    pub fn echo(_: *Call, args: Everything) Everything {
        return args;
    }

    pub fn count(call: *Call) u32 {
        const n = call.context(u32);
        n.* += 1;
        return n.*;
    }

    pub fn leak(call: *Call, args: struct { key: SecretHandle, how: enum { value, message, wait, field } }) !Outcome(Data) {
        const text = try std.fmt.allocPrint(call.arena, "<{s}\xff>", .{try call.secret(args.key)});
        return switch (args.how) {
            .value => .{ .value = .{ .string = text } },
            .message => call.fail("{s}", .{text}),
            .wait => .{ .@"suspend" = text },
            .field => .{ .value = .{ .record = try call.arena.dupe(Data.Field, &.{.{ .name = text, .value = .null }}) } },
        };
    }

    pub fn fetch(_: *Call, args: struct { ready: bool }) Outcome([]const u8) {
        return if (args.ready) .{ .value = "done" } else .{ .@"suspend" = "download-1" };
    }

    pub fn broken(_: *Call, args: struct { how: enum { named, large, infinite, empty_key } }) !Outcome(Data) {
        return switch (args.how) {
            .named => error.FileNotFound,
            .large => .{ .value = try encode(testing.failing_allocator, @as(u64, std.math.maxInt(u64))) },
            .infinite => .{ .value = .{ .float = std.math.inf(f64) } },
            .empty_key => .{ .@"suspend" = "" },
        };
    }

    pub fn open_key(_: *Call) SecretHandle {
        return .fromName("key");
    }

    pub fn helper(x: u32) u32 {
        return x;
    }
};

const Notes = struct {
    pub const docs = .{ .add = "Write a note", .find_all = "Search notes for a word" };

    pub fn add(_: *Call, _: struct { text: []const u8 }) void {}
    pub fn find_all(_: *Call, _: struct { word: []const u8 }) []const []const u8 {
        return &.{};
    }
};

const example = Registry.init(.{ .example = Example, .notes = Notes });

const TestHost = struct {
    arena: std.heap.ArenaAllocator,
    secrets: Secrets,
    counter: u32 = 0,

    fn init() TestHost {
        return .{ .arena = .init(testing.allocator), .secrets = .init(testing.allocator) };
    }

    fn deinit(h: *TestHost) void {
        h.arena.deinit();
        h.secrets.deinit();
    }

    fn call(h: *TestHost, name: []const u8, args: Data) !Reply {
        const index = for (example.signatures, 0..) |signature, i| {
            if (std.mem.eql(u8, signature.name, name)) break i;
        } else unreachable;
        var c: Call = .{ .arena = h.arena.allocator(), .secrets = &h.secrets, .host = .of(&h.counter) };
        return example.invoke(index, &c, args);
    }

    fn json(h: *TestHost, name: []const u8, args: []const u8) ![]const u8 {
        const a = h.arena.allocator();
        const reply = try h.call(name, try data_module.parseJson(a, args));
        var out: Writer.Allocating = .init(a);
        switch (reply) {
            .value => |value| try data_module.writeJson(value, &out.writer),
            .waiting => |key| try out.writer.print("wait {s}", .{key}),
            .failed => |f| try out.writer.print("{s}: {s}", .{ f.code, f.message }),
        }
        return out.written();
    }
};

test "signatures" {
    try testing.expectEqual(8, example.signatures.len);
    const made_at_runtime: Registry = .init(.{ .notes = Notes });
    try testing.expectEqual(2, made_at_runtime.signatures.len);
    try testing.expectFmt(
        \\example.echo({ flag?: bool = true, small: int, ratio?: float = 1.5, level?: "low"|"high" = "low", text?: string = "a\"b", tags?: [string] = ["x"], point?: { x: int, y?: float = 0.5 }|null, origin?: { x: int, y?: float = 0.5 } = { x: 1, y: 0.5 }, extra?: any = null }) -> { flag: bool, small: int, ratio: float, level: "low"|"high", text: string, tags: [string], point: { x: int, y: float }|null, origin: { x: int, y: float }, extra: any }
    , "{f}", .{example.signatures[0]});
    try testing.expectFmt("example.count() -> int", "{f}", .{example.signatures[1]});
    try testing.expectFmt("example.fetch({ ready: bool }) -> string", "{f}", .{example.signatures[3]});
    try testing.expectFmt("notes.add({ text: string }) -> null", "{f}", .{example.signatures[6]});
    try testing.expectEqual(255, example.signatures[0].params[1].type.int.max);
}

test "values survive the round trip" {
    var host: TestHost = .init();
    defer host.deinit();
    try testing.expectEqualStrings(
        \\{"flag":true,"small":7,"ratio":1.5,"level":"low","text":"a\"b","tags":["x"],"point":null,"origin":{"x":1,"y":0.5},"extra":null}
    , try host.json("example.echo", "{\"small\":7.0}"));
    try testing.expectEqualStrings(
        \\{"flag":false,"small":255,"ratio":2,"level":"high","text":"","tags":[],"point":{"x":-128,"y":0.25},"origin":{"x":0,"y":0.5},"extra":[{"a":1}]}
    , try host.json("example.echo",
        \\{"flag":false,"small":255,"ratio":2,"level":"high","text":"","tags":[],"point":{"x":-128,"y":0.25},"origin":{"x":0},"extra":[{"a":1}]}
    ));
    try testing.expectEqualStrings("1", try host.json("example.count", "{}"));
    try testing.expectEqualStrings("2", try host.json("example.count", "{}"));
    try testing.expectEqualStrings("null", try host.json("notes.add", "{\"text\":\"\"}"));
}

test "arguments that skipped the check are refused" {
    var host: TestHost = .init();
    defer host.deinit();
    for ([_][]const u8{
        "{}",                          "[]",                          "{\"small\":256}",                 "{\"small\":-1}",
        "{\"small\":1.5}",             "{\"small\":1,\"flag\":1}",    "{\"small\":1,\"level\":\"mid\"}", "{\"small\":1,\"tags\":[1]}",
        "{\"small\":1,\"origin\":{}}", "{\"small\":1,\"text\":null}",
    }) |args| {
        try testing.expectEqualStrings("TypeMismatch: `example.echo` failed: TypeMismatch", try host.json("example.echo", args));
    }
}

test "outcomes and errors" {
    var host: TestHost = .init();
    defer host.deinit();
    const cases = .{
        .{ "example.fetch", "{\"ready\":true}", "\"done\"" },
        .{ "example.fetch", "{\"ready\":false}", "wait download-1" },
        .{ "example.broken", "{\"how\":\"named\"}", "FileNotFound: `example.broken` failed: FileNotFound" },
        .{ "example.broken", "{\"how\":\"large\"}", "NumberTooLarge: `example.broken` failed: NumberTooLarge" },
        .{ "example.broken", "{\"how\":\"infinite\"}", "NumberNotFinite: `example.broken` failed: NumberNotFinite" },
        .{ "example.broken", "{\"how\":\"empty_key\"}", "EmptyWaitKey: `example.broken` failed: EmptyWaitKey" },
    };
    inline for (cases) |case| try testing.expectEqualStrings(case[2], try host.json(case[0], case[1]));
}

test "secrets never reach a script" {
    var host: TestHost = .init();
    defer host.deinit();
    try testing.expectError(error.SecretTooShort, host.secrets.put("key", "1234567"));
    const key = try host.secrets.put("key", "old-value");
    try testing.expectEqual(key, try host.secrets.put("key", "hunter2hunter2"));
    _ = try host.secrets.put("overlap", "hunter2-tail");
    const cases = .{ .{ "value", "<[redacted]\u{FFFD}>" }, .{ "message", "`example.leak`: <[redacted]\u{FFFD}>" }, .{ "wait", "<[redacted]\u{FFFD}>" }, .{ "field", "<[redacted]\u{FFFD}>" } };
    inline for (cases) |case| {
        const reply = try host.call("example.leak", .{ .record = &.{
            .{ .name = "key", .value = .{ .secret = key } },
            .{ .name = "how", .value = .{ .string = case[0] } },
        } });
        const text = switch (reply) {
            .value => |value| if (value == .record) value.record[0].name else value.string,
            .waiting => |wait| wait,
            .failed => |failed| failed.message,
        };
        try testing.expectEqualStrings(case[1], text);
    }
    // Overlapping secrets leave no tail behind.
    const a = host.arena.allocator();
    try testing.expectEqualStrings("a [redacted] b [redacted]", try host.secrets.cleanText(a, "a hunter2hunter2-tail b hunter2-tail"));
    try testing.expectEqualStrings("hunter2", try host.secrets.cleanText(a, "hunter2"));

    const unknown = try host.call("example.leak", .{ .record = &.{
        .{ .name = "key", .value = .{ .secret = .fromName("other") } },
        .{ .name = "how", .value = .{ .string = "value" } },
    } });
    try testing.expectEqualStrings("`example.leak`: the secret behind this handle does not exist", unknown.failed.message);
    try testing.expectEqual(key, (try host.call("example.open_key", .{ .record = &.{} })).value.secret);
}

test "discover" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const cases = .{
        .{ " ", "example: echo, count, leak, fetch, broken, open_key\nnotes: add, find_all\nQuery a namespace, `ns.tool`, or words to see signatures." },
        .{ "notes.add", "notes.add({ text: string }) -> null  // Write a note\n" },
        .{ "Example.Count, notes", "example.count() -> int  // Count things in the host\nnotes.add({ text: string }) -> null  // Write a note\nnotes.find_all({ word: string }) -> [string]  // Search notes for a word\n" },
        .{ "how to download files", "example.fetch({ ready: bool }) -> string  // Download a file, which takes a while\n" },
        .{ "searching", "notes.find_all({ word: string }) -> [string]  // Search notes for a word\n" },
        .{ "cuont", "No tool matches `cuont`. Did you mean `count`? Available:\nexample: echo, count, leak, fetch, broken, open_key\nnotes: add, find_all\nQuery a namespace, `ns.tool`, or words to see signatures." },
    };
    inline for (cases) |case| {
        out.clearRetainingCapacity();
        try example.discover(case[0], &out.writer);
        try testing.expectEqualStrings(case[1], out.written());
    }
}

test "discover stays small with many tools" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const many = try a.alloc(Signature, 5000);
    for (many, 0..) |*signature, i| signature.* = .{
        .name = try std.fmt.allocPrint(a, "space{d}.tool_{d}", .{ i / 100, i }),
        .doc = "Do something with a widget",
        .params = example.signatures[0].params,
    };
    const registry: Registry = .{ .signatures = many, .invokers = &.{} };
    for ([_][]const u8{ "", "space7", "widget", "nothing" }) |query| {
        var out: Writer.Allocating = .init(a);
        try registry.discover(query, &out.writer);
        try testing.expect(out.written().len < DISCOVER_LIMIT + 500);
        try testing.expect(std.mem.find(u8, out.written(), " more") != null);
    }
}
