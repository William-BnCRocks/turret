//! Values on the host side of the boundary, and their JSON form.
//!
//! The virtual machine never hands out references into its heap. Arguments
//! leave it as a `Data` tree, and replies enter it as one.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const NameMap = @import("names.zig").NameMap;
const seedOf = @import("names.zig").seedOf;

/// Deepest nesting that is parsed, printed, compared or copied.
pub const MAX_DEPTH = 64;

/// A token for a secret the host holds. It is derived from the name of the
/// secret, never from its bytes, so it stays valid across a restart.
pub const SecretHandle = enum(u64) {
    _,

    pub fn fromName(name: []const u8) SecretHandle {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(name, &digest, .{});
        return @fromBackingInt(std.mem.readInt(u64, digest[0..8], .little));
    }
};

pub const Data = union(enum) {
    null,
    bool: bool,
    int: i64,
    float: f64,
    string: []const u8,
    list: []const Data,
    record: []const Field,
    secret: SecretHandle,

    pub const Field = struct { name: []const u8, value: Data };

    pub fn get(data: Data, name: []const u8) ?Data {
        if (data != .record) return null;
        for (data.record) |field| if (std.mem.eql(u8, field.name, name)) return field.value;
        return null;
    }

    /// The name a script sees for the type of this value.
    pub fn typeName(data: Data) []const u8 {
        return switch (data) {
            .null => "null",
            .bool => "bool",
            .int, .float => "number",
            .string => "string",
            .list => "list",
            .record => "record",
            .secret => "secret",
        };
    }
};

pub const WriteError = Writer.Error || error{ SecretEscape, NestingTooDeep };

/// Writes compact JSON. A secret handle has no JSON form.
pub fn writeJson(data: Data, writer: *Writer) WriteError!void {
    return writeJsonDepth(data, writer, 0);
}

fn writeJsonDepth(data: Data, writer: *Writer, depth: usize) WriteError!void {
    if (depth > MAX_DEPTH) return error.NestingTooDeep;
    switch (data) {
        .null => try writer.writeAll("null"),
        .bool => |b| try writer.writeAll(if (b) "true" else "false"),
        .int => |i| try writer.print("{d}", .{i}),
        .float => |f| try writeFloat(f, writer),
        .string => |s| try writeString(s, writer),
        .list => |items| {
            try writer.writeByte('[');
            for (items, 0..) |item, i| {
                if (i != 0) try writer.writeByte(',');
                try writeJsonDepth(item, writer, depth + 1);
            }
            try writer.writeByte(']');
        },
        .record => |fields| {
            try writer.writeByte('{');
            for (fields, 0..) |field, i| {
                if (i != 0) try writer.writeByte(',');
                try writeString(field.name, writer);
                try writer.writeByte(':');
                try writeJsonDepth(field.value, writer, depth + 1);
            }
            try writer.writeByte('}');
        },
        .secret => return error.SecretEscape,
    }
}

/// Shortest text that reads back as the same number. Whole numbers have no
/// fraction, and only finite numbers exist here.
pub fn writeFloat(f: f64, writer: *Writer) Writer.Error!void {
    if (!std.math.isFinite(f)) return writer.writeAll("null");
    if (f == 0) return writer.writeByte('0');
    const size = @abs(f);
    if (size >= 1e21 or size < 1e-6) return writer.print("{e}", .{f});
    return writer.print("{d}", .{f});
}

pub fn writeString(s: []const u8, writer: *Writer) Writer.Error!void {
    try writer.writeByte('"');
    var start: usize = 0;
    for (s, 0..) |c, i| {
        if (c >= 0x20 and c != '"' and c != '\\') continue;
        try writer.writeAll(s[start..i]);
        start = i + 1;
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => try writer.print("\\u{x:0>4}", .{c}),
        }
    }
    try writer.writeAll(s[start..]);
    try writer.writeByte('"');
}

pub const ParseError = Allocator.Error || error{ InvalidJson, NestingTooDeep };

/// Parses one JSON document. Strings without escapes point into `text`; the
/// rest is allocated from `arena`. The last of several equal keys wins.
pub fn parseJson(arena: Allocator, text: []const u8) ParseError!Data {
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidJson;
    var parser: Parser = .{ .arena = arena, .text = text };
    const result = try parser.value(0);
    parser.space();
    if (parser.pos != text.len) return error.InvalidJson;
    return result;
}

const Parser = struct {
    arena: Allocator,
    text: []const u8,
    pos: usize = 0,

    fn space(p: *Parser) void {
        while (p.pos < p.text.len) : (p.pos += 1) switch (p.text[p.pos]) {
            ' ', '\t', '\n', '\r' => {},
            else => return,
        };
    }

    fn peek(p: *Parser) u8 {
        return if (p.pos < p.text.len) p.text[p.pos] else 0;
    }

    fn take(p: *Parser, c: u8) bool {
        p.space();
        if (p.peek() != c or p.pos == p.text.len) return false;
        p.pos += 1;
        return true;
    }

    fn word(p: *Parser, text: []const u8, result: Data) ParseError!Data {
        if (!std.mem.startsWith(u8, p.text[p.pos..], text)) return error.InvalidJson;
        p.pos += text.len;
        return result;
    }

    fn value(p: *Parser, depth: usize) ParseError!Data {
        if (depth > MAX_DEPTH) return error.NestingTooDeep;
        p.space();
        switch (p.peek()) {
            'n' => return p.word("null", .null),
            't' => return p.word("true", .{ .bool = true }),
            'f' => return p.word("false", .{ .bool = false }),
            '"' => return .{ .string = try p.string() },
            '-', '0'...'9' => return p.number(),
            '[' => {
                p.pos += 1;
                var items: std.ArrayList(Data) = .empty;
                if (p.take(']')) return .{ .list = &.{} };
                while (true) {
                    try items.append(p.arena, try p.value(depth + 1));
                    if (p.take(',')) continue;
                    if (p.take(']')) return .{ .list = items.items };
                    return error.InvalidJson;
                }
            },
            '{' => {
                p.pos += 1;
                var fields: std.ArrayList(Data.Field) = .empty;
                var seen: FieldIndex = .{};
                if (p.take('}')) return .{ .record = &.{} };
                while (true) {
                    p.space();
                    if (p.peek() != '"') return error.InvalidJson;
                    const name = try p.string();
                    if (!p.take(':')) return error.InvalidJson;
                    const item = try p.value(depth + 1);
                    if (try seen.find(p, fields.items, name)) |i| {
                        fields.items[i].value = item;
                    } else try fields.append(p.arena, .{ .name = name, .value = item });
                    if (p.take(',')) continue;
                    if (p.take('}')) return .{ .record = fields.items };
                    return error.InvalidJson;
                }
            },
            else => return error.InvalidJson,
        }
    }

    /// Finds fields by name. Most records are too small to need a map.
    const FieldIndex = struct {
        const SMALL = 16;
        map: ?NameMap(usize) = null,

        /// A name that is not found gets the index after the last field.
        fn find(index: *FieldIndex, p: *Parser, fields: []const Data.Field, name: []const u8) ParseError!?usize {
            if (fields.len < SMALL) {
                for (fields, 0..) |field, i| if (std.mem.eql(u8, field.name, name)) return i;
                return null;
            }
            if (index.map == null) {
                index.map = .init(seedOf(p.text));
                for (fields, 0..) |field, i| try index.map.?.put(p.arena, field.name, i);
            }
            const entry = try index.map.?.getOrPut(p.arena, name);
            if (entry.found_existing) return entry.value_ptr.*;
            entry.value_ptr.* = fields.len;
            return null;
        }
    };

    fn digits(p: *Parser) ParseError!void {
        const start = p.pos;
        while (std.ascii.isDigit(p.peek())) p.pos += 1;
        if (p.pos == start) return error.InvalidJson;
    }

    fn number(p: *Parser) ParseError!Data {
        const start = p.pos;
        var whole = true;
        if (p.peek() == '-') p.pos += 1;
        if (p.peek() == '0') p.pos += 1 else try p.digits();
        if (p.peek() == '.') {
            whole = false;
            p.pos += 1;
            try p.digits();
        }
        if (p.peek() == 'e' or p.peek() == 'E') {
            whole = false;
            p.pos += 1;
            if (p.peek() == '+' or p.peek() == '-') p.pos += 1;
            try p.digits();
        }
        const text = p.text[start..p.pos];
        if (whole) {
            if (std.fmt.parseInt(i64, text, 10)) |i| return .{ .int = i } else |_| {}
        }
        const f = std.fmt.parseFloat(f64, text) catch return error.InvalidJson;
        if (!std.math.isFinite(f)) return error.InvalidJson;
        return .{ .float = f };
    }

    fn hex(p: *Parser) ParseError!u21 {
        if (p.text.len - p.pos < 4) return error.InvalidJson;
        var code: u21 = 0;
        for (p.text[p.pos..][0..4]) |c| {
            code = code * 16 + (std.fmt.charToDigit(c, 16) catch return error.InvalidJson);
        }
        p.pos += 4;
        return code;
    }

    fn string(p: *Parser) ParseError![]const u8 {
        p.pos += 1;
        const start = p.pos;
        var end = start;
        var escaped = false;
        while (true) : (end += 1) {
            if (end >= p.text.len) return error.InvalidJson;
            switch (p.text[end]) {
                '"' => break,
                '\\' => {
                    escaped = true;
                    end += 1;
                },
                0...0x1f => return error.InvalidJson,
                else => {},
            }
        }
        if (!escaped) {
            p.pos = end + 1;
            return p.text[start..end];
        }
        // Decoding never makes a string longer.
        const out = try p.arena.alloc(u8, end - start);
        var len: usize = 0;
        while (p.pos < end) {
            const c = p.text[p.pos];
            p.pos += 1;
            if (c != '\\') {
                out[len] = c;
                len += 1;
                continue;
            }
            const e = p.text[p.pos];
            p.pos += 1;
            const plain: u8 = switch (e) {
                '"', '\\', '/' => e,
                'b' => 8,
                'f' => 12,
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                'u' => {
                    var code = try p.hex();
                    if (code >= 0xDC00 and code < 0xE000) return error.InvalidJson;
                    if (code >= 0xD800 and code < 0xDC00) {
                        if (!std.mem.startsWith(u8, p.text[p.pos..], "\\u")) return error.InvalidJson;
                        p.pos += 2;
                        const low = try p.hex();
                        if (low < 0xDC00 or low >= 0xE000) return error.InvalidJson;
                        code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00);
                    }
                    len += std.unicode.utf8Encode(code, out[len..]) catch return error.InvalidJson;
                    continue;
                },
                else => return error.InvalidJson,
            };
            out[len] = plain;
            len += 1;
        }
        p.pos = end + 1;
        return out[0..len];
    }
};

test "json round trip" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_][]const u8{
        "null",                "true",                 "[]", "{}", "[1,-2,3.5,1e30]", "{\"a\":{\"b\":[\"x\\n\\\"\"]}}", "\"\u{e9}\"",
        "9223372036854775807", "-9223372036854775808",
    };
    for (cases) |case| {
        var out: Writer.Allocating = .init(arena.allocator());
        try writeJson(try parseJson(arena.allocator(), case), &out.writer);
        try std.testing.expectEqualStrings(case, out.written());
    }
    const pair = try parseJson(arena.allocator(), "\"\\ud83d\\ude00\\u00e9\"");
    try std.testing.expectEqualStrings("\u{1F600}\u{e9}", pair.string);
    const last = try parseJson(arena.allocator(), "{\"a\":1,\"a\":2}");
    try std.testing.expectEqual(1, last.record.len);
    try std.testing.expectEqual(2, last.get("a").?.int);
}

test "json rejects malformed text" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_][]const u8{
        "",          " ",           "nul",   "01",    "1.",     "[1,]",    "[1", "{\"a\"}", "{a:1}",  "\"\\x\"",
        "\"\\u12\"", "\"\\ud800\"", "\"a",   "1 2",   "\"\\\"", "1e999",   "-",  "\xff",    "\"\n\"", "{\"a\":1,}",
        "+1",        "\"\\",        "\"\\u", "[1 2]", "\x00",   "tru\x00",
    };
    for (cases) |case| try std.testing.expectError(error.InvalidJson, parseJson(arena.allocator(), case));
    try std.testing.expectError(error.NestingTooDeep, parseJson(arena.allocator(), &@as([1000]u8, @splat('['))));
}
