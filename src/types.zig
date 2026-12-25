//! The types a capability declares, their compact text form, and the check of
//! a host value against them.

const std = @import("std");
const Data = @import("data.zig").Data;
const Closest = @import("diagnostic.zig").Closest;
const Writer = std.Io.Writer;

pub const Type = union(enum) {
    any,
    null,
    bool,
    int: Int,
    float,
    string,
    /// An opaque handle. Scripts can pass it on, and nothing else.
    secret,
    /// One of a fixed set of strings.
    choice: []const []const u8,
    optional: *const Type,
    list: *const Type,
    record: []const Field,

    pub const Int = struct { min: i64 = std.math.minInt(i64), max: i64 = std.math.maxInt(i64) };

    pub const Field = struct {
        name: []const u8,
        type: Type,
        required: bool = true,
        /// The default as script source, shown in the signature.
        default: ?[]const u8 = null,
    };

    pub fn format(t: Type, writer: *Writer) Writer.Error!void {
        switch (t) {
            .any, .null, .bool, .int, .float, .string, .secret => try writer.writeAll(@tagName(t)),
            .choice => |names| for (names, 0..) |name, i| {
                try writer.print("{s}\"{s}\"", .{ if (i == 0) "" else "|", name });
            },
            .optional => |child| try writer.print("{f}|null", .{child.*}),
            .list => |child| switch (child.*) {
                .choice, .optional => try writer.print("[({f})]", .{child.*}),
                else => try writer.print("[{f}]", .{child.*}),
            },
            .record => |fields| try formatFields(fields, writer),
        }
    }
};

pub const Signature = struct {
    /// `namespace.tool`
    name: []const u8,
    doc: []const u8 = "",
    params: []const Type.Field = &.{},
    returns: Type = .null,

    pub fn namespace(s: Signature) []const u8 {
        return s.name[0..std.mem.findScalar(u8, s.name, '.').?];
    }

    pub fn tool(s: Signature) []const u8 {
        return s.name[std.mem.findScalar(u8, s.name, '.').? + 1 ..];
    }

    /// `git.log({ limit?: int = 10 }) -> [{ sha: string }]`
    pub fn format(s: Signature, writer: *Writer) Writer.Error!void {
        try writer.print("{s}(", .{s.name});
        if (s.params.len != 0) try formatFields(s.params, writer);
        try writer.print(") -> {f}", .{s.returns});
    }
};

fn formatFields(fields: []const Type.Field, writer: *Writer) Writer.Error!void {
    if (fields.len == 0) return writer.writeAll("{}");
    for (fields, 0..) |field, i| {
        try writer.print("{s}{s}{s}: {f}", .{ if (i == 0) "{ " else ", ", field.name, if (field.required) "" else "?", field.type });
        if (field.default) |default| try writer.print(" = {s}", .{default});
    }
    try writer.writeAll(" }");
}

pub const CheckError = error{ TypeMismatch, WriteFailed };

/// Checks `data` against `t`. On a mismatch, describes the first problem in
/// `problem`, starting with `path`.
pub fn check(t: Type, data: Data, path: []const u8, problem: *Writer) CheckError!void {
    // Paths are only built when something is wrong, so checking is cheap.
    var trail: Trail = .{ .parent = null, .step = .{ .name = path } };
    return checkAt(t, data, &trail, problem);
}

const Trail = struct {
    parent: ?*const Trail,
    step: union(enum) { name: []const u8, index: usize },

    pub fn format(trail: Trail, writer: *Writer) Writer.Error!void {
        if (trail.parent) |parent| try parent.format(writer);
        switch (trail.step) {
            .name => |name| try writer.print("{s}{s}", .{ if (trail.parent == null) "" else ".", name }),
            .index => |i| try writer.print("[{d}]", .{i}),
        }
    }
};

fn checkAt(t: Type, data: Data, trail: *const Trail, problem: *Writer) CheckError!void {
    const ok = switch (t) {
        .any => true,
        .null => data == .null,
        .bool => data == .bool,
        .int => |range| switch (data) {
            .int => |i| {
                if (i >= range.min and i <= range.max) return;
                try problem.print("`{f}` must be between {d} and {d}, got {d}", .{ trail.*, range.min, range.max, i });
                return error.TypeMismatch;
            },
            .float => |f| {
                if (wholeNumber(f)) |i| return checkAt(t, .{ .int = i }, trail, problem);
                try problem.print("`{f}` must be a whole number, got {d}", .{ trail.*, f });
                return error.TypeMismatch;
            },
            else => false,
        },
        .float => data == .float or data == .int,
        .string => data == .string,
        .secret => data == .secret,
        .choice => |names| {
            if (data != .string) {
                try problem.print("`{f}` must be one of {f}, got {s}", .{ trail.*, t, data.typeName() });
                return error.TypeMismatch;
            }
            var closest: Closest = .init(data.string);
            for (names) |name| {
                if (std.mem.eql(u8, name, data.string)) return;
                closest.offer(name);
            }
            try problem.print("`{f}` must be one of {f}, got \"{s}\"", .{ trail.*, t, data.string[0..clip(data.string)] });
            if (closest.name) |name| try problem.print("; did you mean \"{s}\"?", .{name});
            return error.TypeMismatch;
        },
        .optional => |child| return if (data == .null) {} else checkAt(child.*, data, trail, problem),
        .list => |child| {
            if (data == .list) {
                for (data.list, 0..) |item, i| {
                    const at: Trail = .{ .parent = trail, .step = .{ .index = i } };
                    try checkAt(child.*, item, &at, problem);
                }
                return;
            }
            try mismatch(t, data, trail, problem);
            return error.TypeMismatch;
        },
        .record => |fields| {
            if (data != .record) {
                try mismatch(t, data, trail, problem);
                return error.TypeMismatch;
            }
            for (data.record) |given| {
                const field = for (fields) |field| {
                    if (std.mem.eql(u8, field.name, given.name)) break field;
                } else {
                    try unknownField(fields, given.name, trail, problem);
                    return error.TypeMismatch;
                };
                const at: Trail = .{ .parent = trail, .step = .{ .name = field.name } };
                try checkAt(field.type, given.value, &at, problem);
            }
            for (fields) |field| {
                if (!field.required or data.get(field.name) != null) continue;
                try problem.print("`{f}` is missing required field `{s}: {f}`", .{ trail.*, field.name, field.type });
                return error.TypeMismatch;
            }
            return;
        },
    };
    if (ok) return;
    try mismatch(t, data, trail, problem);
    return error.TypeMismatch;
}

fn mismatch(t: Type, data: Data, trail: *const Trail, problem: *Writer) Writer.Error!void {
    try problem.print("`{f}` must be {f}, got {s}", .{ trail.*, t, data.typeName() });
    if (data == .secret) try problem.writeAll("; a secret handle is accepted only where the signature says `secret`");
    if (t == .secret and data == .string) try problem.writeAll("; a secret handle comes from a capability, never from text");
}

fn unknownField(fields: []const Type.Field, name: []const u8, trail: *const Trail, problem: *Writer) Writer.Error!void {
    try problem.print("`{f}` has no field `{s}`", .{ trail.*, name[0..clip(name)] });
    var closest: Closest = .init(name);
    for (fields) |field| closest.offer(field.name);
    if (closest.name) |best| return problem.print("; did you mean `{s}`?", .{best});
    if (fields.len == 0) return problem.writeAll("; it takes no fields");
    try problem.writeAll("; it accepts ");
    for (fields, 0..) |field, i| try problem.print("{s}`{s}`", .{ if (i == 0) "" else ", ", field.name });
}

/// Length of the part of a script-controlled text to repeat in a message.
pub fn clip(text: []const u8) usize {
    if (text.len <= 80) return text.len;
    var i: usize = 80;
    while (text[i] & 0xC0 == 0x80) i -= 1;
    return i;
}

/// The integer equal to `f`, if there is one.
pub fn wholeNumber(f: f64) ?i64 {
    if (!(f >= -0x1p63 and f < 0x1p63) or @trunc(f) != f) return null;
    return @trunc(f);
}

const example: Signature = .{
    .name = "git.log",
    .params = &.{
        .{ .name = "limit", .type = .{ .int = .{ .min = 0, .max = 100 } }, .required = false, .default = "10" },
        .{ .name = "order", .type = .{ .choice = &.{ "newest", "oldest" } } },
    },
    .returns = .{ .list = &.{ .record = &.{.{ .name = "sha", .type = .string }} } },
};

test "signature text" {
    try std.testing.expectFmt(
        \\git.log({ limit?: int = 10, order: "newest"|"oldest" }) -> [{ sha: string }]
    , "{f}", .{example});
    try std.testing.expectEqualStrings("git", example.namespace());
    try std.testing.expectEqualStrings("log", example.tool());
}

test check {
    const params: Type = .{ .record = example.params };
    const cases = .{
        .{ "{\"order\":\"newest\",\"limit\":3.0}", "" },
        .{ "{\"order\":\"newst\"}", "`args.order` must be one of \"newest\"|\"oldest\", got \"newst\"; did you mean \"newest\"?" },
        .{ "{\"limt\":1}", "`args` has no field `limt`; did you mean `limit`?" },
        .{ "{\"limit\":101}", "`args.limit` must be between 0 and 100, got 101" },
        .{ "{\"limit\":1.5}", "`args.limit` must be a whole number, got 1.5" },
        .{ "{}", "`args` is missing required field `order: \"newest\"|\"oldest\"`" },
        .{ "[]", "`args` must be { limit?: int = 10, order: \"newest\"|\"oldest\" }, got list" },
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    inline for (cases) |case| {
        var out: Writer.Allocating = .init(arena.allocator());
        const data = try @import("data.zig").parseJson(arena.allocator(), case[0]);
        const result = check(params, data, "args", &out.writer);
        if (case[1].len == 0) try result else try std.testing.expectError(error.TypeMismatch, result);
        try std.testing.expectEqualStrings(case[1], out.written());
    }
}
