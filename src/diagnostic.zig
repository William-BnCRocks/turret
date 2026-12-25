//! Error messages that tell the author of a script what to write instead.

const std = @import("std");
const Writer = std.Io.Writer;

/// Longest name considered for a suggestion.
pub const MAX_NAME = 48;

pub const Diagnostic = struct {
    /// Stable machine-readable code, such as `SyntaxError`.
    code: []const u8 = "SyntaxError",
    /// Byte range in the source.
    start: u32 = 0,
    end: u32 = 0,
    message: []const u8,
    /// What to write instead.
    hint: ?[]const u8 = null,

    /// ```
    /// UnknownName at 2:9: `gti` is not defined
    ///   2 | let x = gti.log({})
    ///     |         ^^^
    /// hint: did you mean `git`?
    /// ```
    pub fn render(d: Diagnostic, source: []const u8, writer: *Writer) Writer.Error!void {
        const at = locate(source, d.start);
        try writer.print("{s} at {d}:{d}: {s}\n", .{ d.code, at.line, at.column, d.message });
        const line = source[at.line_start..at.line_end];
        const offset = @min(d.start, source.len) - at.line_start;
        // Long lines are cut to a window around the error.
        const from = floorChar(line, offset -| 60);
        const to = floorChar(line, @min(line.len, offset + 60));
        const digits = std.fmt.count("{d}", .{at.line});
        // The source may be invalid UTF-8, and the message must not be.
        try writer.print("  {d} | {f}\n  ", .{ at.line, std.unicode.fmtUtf8(line[from..to]) });
        try writer.splatByteAll(' ', digits);
        try writer.writeAll(" | ");
        try writer.splatByteAll(' ', count(line[from..@min(offset, to)]));
        const marked = line[@min(offset, to)..@max(@min(offset, to), @min(to, @max(d.end, d.start) - at.line_start))];
        try writer.splatByteAll('^', @max(1, count(marked)));
        if (d.hint) |hint| try writer.print("\nhint: {s}", .{hint});
    }
};

pub const Location = struct { line: u32, column: u32, line_start: usize, line_end: usize };

/// Lines and columns count from 1, and columns count characters.
pub fn locate(source: []const u8, position: usize) Location {
    const pos = @min(position, source.len);
    const start = if (std.mem.findScalarLast(u8, source[0..pos], '\n')) |i| i + 1 else 0;
    const end = std.mem.findScalarPos(u8, source, pos, '\n') orelse source.len;
    return .{
        .line = @intCast(1 + std.mem.countScalar(u8, source[0..pos], '\n')),
        .column = @intCast(1 + count(source[start..pos])),
        .line_start = start,
        .line_end = end,
    };
}

fn count(text: []const u8) usize {
    var n: usize = 0;
    for (text) |c| n += @intFromBool(c & 0xC0 != 0x80);
    return n;
}

fn floorChar(text: []const u8, index: usize) usize {
    var i = index;
    while (i > 0 and i < text.len and text[i] & 0xC0 == 0x80) i -= 1;
    return i;
}

/// Edit distance in which swapping two neighbours counts as one edit. Case is
/// ignored. Returns null when a name is longer than `MAX_NAME`.
pub fn distance(a: []const u8, b: []const u8) ?usize {
    if (a.len > MAX_NAME or b.len > MAX_NAME) return null;
    var rows: [3][MAX_NAME + 1]u8 = undefined;
    for (0..b.len + 1) |j| rows[0][j] = @intCast(j);
    for (a, 1..) |ca, i| {
        const row = &rows[i % 3];
        const above = &rows[(i - 1) % 3];
        row[0] = @intCast(i);
        for (b, 1..) |cb, j| {
            const same = std.ascii.toLower(ca) == std.ascii.toLower(cb);
            row[j] = @min(above[j] + 1, row[j - 1] + 1, above[j - 1] + @intFromBool(!same));
            if (i > 1 and j > 1 and ca == b[j - 2] and a[i - 2] == cb) {
                row[j] = @min(row[j], rows[(i - 2) % 3][j - 2] + 1);
            }
        }
    }
    return rows[a.len % 3][b.len];
}

/// Keeps the closest of the names offered to it.
pub const Closest = struct {
    wanted: []const u8,
    name: ?[]const u8 = null,
    best: usize,

    pub fn init(wanted: []const u8) Closest {
        // One edit in short names, about a third of the letters in longer ones.
        return .{ .wanted = wanted, .best = @max(2, wanted.len / 3 + 1) };
    }

    /// `best` is an exclusive bound, so the first of equally close names stays.
    pub fn offer(c: *Closest, name: []const u8) void {
        const d = distance(c.wanted, name) orelse return;
        // `commits` for `getCommits`, or the other way around.
        const part = c.wanted.len >= 4 and name.len >= 4 and
            (std.ascii.findIgnoreCase(name, c.wanted) != null or std.ascii.findIgnoreCase(c.wanted, name) != null);
        const score = if (part) @min(d, 2) else d;
        if (score >= c.best or (score >= name.len and !part)) return;
        c.best = score;
        c.name = name;
    }
};

test distance {
    try std.testing.expectEqual(0, distance("abc", "ABC").?);
    try std.testing.expectEqual(1, distance("gti", "git").?);
    try std.testing.expectEqual(3, distance("kitten", "sitting").?);
    try std.testing.expectEqual(4, distance("", "four").?);
    try std.testing.expectEqual(null, distance(&@as([49]u8, @splat('a')), "a"));
}

test Closest {
    var c: Closest = .init("comits");
    for ([_][]const u8{ "branch", "commits", "limits" }) |name| c.offer(name);
    try std.testing.expectEqualStrings("commits", c.name.?);
    var none: Closest = .init("x");
    for ([_][]const u8{ "alpha", "b" }) |name| none.offer(name);
    try std.testing.expectEqual(null, none.name);
}

test "render" {
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const source = "let a = 1\nlet x = gti.log({})\n";
    const d: Diagnostic = .{ .code = "UnknownName", .start = 18, .end = 21, .message = "`gti` is not defined", .hint = "did you mean `git`?" };
    try d.render(source, &out.writer);
    try std.testing.expectEqualStrings(
        \\UnknownName at 2:9: `gti` is not defined
        \\  2 | let x = gti.log({})
        \\    |         ^^^
        \\hint: did you mean `git`?
    , out.written());
}
