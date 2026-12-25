//! Splits a script into tokens.
//!
//! The first malformed token ends the list as `invalid`, so that an error in
//! the text before it is reported first.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Diagnostic = @import("diagnostic.zig").Diagnostic;

pub const Tag = enum {
    eof,
    invalid,
    name,
    number,
    string,
    /// The opening quote, the pieces of text, `${`, the matching `}`, and the
    /// closing quote of a template.
    template_start,
    template_text,
    template_open,
    template_close,
    template_end,

    kw_let,
    kw_const,
    kw_fn,
    kw_if,
    kw_else,
    kw_while,
    kw_for,
    kw_in,
    kw_break,
    kw_continue,
    kw_return,
    kw_try,
    kw_catch,
    kw_true,
    kw_false,
    kw_null,
    kw_not,

    l_paren,
    r_paren,
    l_bracket,
    r_bracket,
    l_brace,
    r_brace,
    comma,
    semicolon,
    colon,
    dot,
    question_dot,
    question,
    arrow,
    range,
    range_inclusive,

    assign,
    add_assign,
    sub_assign,
    mul_assign,
    div_assign,
    rem_assign,

    coalesce,
    or_or,
    and_and,
    equal,
    not_equal,
    less,
    less_equal,
    greater,
    greater_equal,
    plus,
    minus,
    star,
    slash,
    percent,
    bang,

    /// An operator of another language, such as `===`.
    foreign,
};

pub const Token = struct {
    tag: Tag,
    start: u32,
    end: u32,
    /// The token is the first one on its line.
    newline: bool,

    pub fn text(token: Token, source: []const u8) []const u8 {
        return source[token.start..token.end];
    }
};

pub const Tokens = struct {
    /// Ends with `eof` or `invalid`.
    list: []const Token,
    /// Describes the `invalid` token.
    problem: Diagnostic = .{ .message = "" },
};

pub const MAX_SOURCE = 256 * 1024;

const keywords = std.StaticStringMap(Tag).initComptime(.{
    .{ "let", .kw_let },     .{ "const", .kw_const },       .{ "fn", .kw_fn },         .{ "if", .kw_if },
    .{ "else", .kw_else },   .{ "while", .kw_while },       .{ "for", .kw_for },       .{ "in", .kw_in },
    .{ "break", .kw_break }, .{ "continue", .kw_continue }, .{ "return", .kw_return }, .{ "try", .kw_try },
    .{ "catch", .kw_catch }, .{ "true", .kw_true },         .{ "false", .kw_false },   .{ "null", .kw_null },
    .{ "and", .and_and },    .{ "or", .or_or },             .{ "not", .kw_not },
});

pub fn isKeyword(name: []const u8) bool {
    return keywords.has(name);
}

/// Longest first, so that the first match is the right one.
const operators = [_]struct { []const u8, Tag }{
    .{ ">>>=", .foreign },
    .{ "===", .foreign },
    .{ "!==", .foreign },
    .{ "...", .foreign },
    .{ "..=", .range_inclusive },
    .{ "??=", .foreign },
    .{ "&&=", .foreign },
    .{ "||=", .foreign },
    .{ "**=", .foreign },
    .{ "<=>", .foreign },
    .{ ">>>", .foreign },
    .{ "=>", .arrow },
    .{ "==", .equal },
    .{ "!=", .not_equal },
    .{ "<=", .less_equal },
    .{ ">=", .greater_equal },
    .{ "&&", .and_and },
    .{ "||", .or_or },
    .{ "??", .coalesce },
    .{ "?.", .question_dot },
    .{ "..", .range },
    .{ "+=", .add_assign },
    .{ "-=", .sub_assign },
    .{ "*=", .mul_assign },
    .{ "/=", .div_assign },
    .{ "%=", .rem_assign },
    .{ "++", .foreign },
    .{ "--", .foreign },
    .{ "**", .foreign },
    .{ "->", .foreign },
    .{ ":=", .foreign },
    .{ "::", .foreign },
    .{ "<<", .foreign },
    .{ ">>", .foreign },
    .{ "|>", .foreign },
    .{ "<>", .foreign },
    .{ "&=", .foreign },
    .{ "|=", .foreign },
    .{ "^=", .foreign },
    .{ "(", .l_paren },
    .{ ")", .r_paren },
    .{ "[", .l_bracket },
    .{ "]", .r_bracket },
    .{ "{", .l_brace },
    .{ "}", .r_brace },
    .{ ",", .comma },
    .{ ";", .semicolon },
    .{ ":", .colon },
    .{ ".", .dot },
    .{ "?", .question },
    .{ "=", .assign },
    .{ "<", .less },
    .{ ">", .greater },
    .{ "+", .plus },
    .{ "-", .minus },
    .{ "*", .star },
    .{ "/", .slash },
    .{ "%", .percent },
    .{ "!", .bang },
    .{ "&", .foreign },
    .{ "|", .foreign },
    .{ "^", .foreign },
    .{ "~", .foreign },
    .{ "@", .foreign },
    .{ "$", .foreign },
    .{ "\\", .foreign },
};

/// `source` must be valid UTF-8 of at most `MAX_SOURCE` bytes.
pub fn tokenize(arena: Allocator, source: []const u8) Allocator.Error!Tokens {
    var lexer: Lexer = .{ .arena = arena, .source = source };
    lexer.run() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => try lexer.add(.invalid, lexer.problem.start, lexer.problem.end),
    };
    return .{ .list = lexer.tokens.items, .problem = lexer.problem };
}

const Lexer = struct {
    arena: Allocator,
    source: []const u8,
    pos: u32 = 0,
    newline: bool = true,
    tokens: std.ArrayList(Token) = .empty,
    /// Open braces inside each open `${`.
    templates: std.ArrayList(u32) = .empty,
    problem: Diagnostic = .{ .message = "" },

    const Error = error{ OutOfMemory, Invalid };

    fn fail(l: *Lexer, start: usize, end: usize, message: []const u8, hint: ?[]const u8) error{Invalid} {
        l.problem = .{ .start = @intCast(start), .end = @intCast(end), .message = message, .hint = hint };
        return error.Invalid;
    }

    fn add(l: *Lexer, tag: Tag, start: u32, end: u32) Allocator.Error!void {
        try l.tokens.append(l.arena, .{ .tag = tag, .start = start, .end = end, .newline = l.newline });
        l.newline = false;
    }

    fn at(l: *const Lexer, offset: u32) u8 {
        return if (l.pos + offset < l.source.len) l.source[l.pos + offset] else 0;
    }

    fn rest(l: *const Lexer) []const u8 {
        return l.source[l.pos..];
    }

    fn run(l: *Lexer) Error!void {
        while (l.pos < l.source.len) {
            const start = l.pos;
            switch (l.source[l.pos]) {
                '\n' => {
                    l.newline = true;
                    l.pos += 1;
                },
                ' ', '\t', '\r' => l.pos += 1,
                '#' => l.skipLine(),
                'a'...'z', 'A'...'Z', '_' => {
                    while (isNameByte(l.at(0))) l.pos += 1;
                    try l.add(keywords.get(l.source[start..l.pos]) orelse .name, start, l.pos);
                },
                '0'...'9' => try l.number(),
                '"', '\'' => |quote| try l.string(quote),
                '`' => {
                    if (std.mem.startsWith(u8, l.rest(), "```"))
                        return l.fail(start, start + 3, "a Markdown code fence is not part of the script", "send only the code between the ``` lines");
                    l.pos += 1;
                    try l.add(.template_start, start, l.pos);
                    try l.templateText();
                },
                else => try l.operator(),
            }
        }
        if (l.templates.items.len != 0)
            return l.fail(l.pos, l.pos, "the script ends inside `${ }` of a template", "close it with }`");
        try l.add(.eof, l.pos, l.pos);
    }

    fn skipLine(l: *Lexer) void {
        l.pos = @intCast(std.mem.findScalarPos(u8, l.source, l.pos, '\n') orelse l.source.len);
    }

    fn operator(l: *Lexer) Error!void {
        const start = l.pos;
        if (l.at(0) == '/' and l.at(1) == '/') {
            const line_start = l.pos;
            l.skipLine();
            if (l.looksLikeDivision(l.source[line_start + 2 .. l.pos]))
                return l.fail(start, start + 2, "`//` starts a comment, it does not divide", "for whole-number division write `floor(a / b)`; for a comment add words after `//`");
            return;
        }
        if (l.at(0) == '/' and l.at(1) == '*') {
            const end = std.mem.findPos(u8, l.source, l.pos + 2, "*/") orelse
                return l.fail(start, start + 2, "this comment is never closed", "end it with `*/`");
            if (std.mem.findScalar(u8, l.source[start..end], '\n') != null) l.newline = true;
            l.pos = @intCast(end + 2);
            return;
        }
        const tag, const len: u32 = for (operators) |entry| {
            if (std.mem.startsWith(u8, l.rest(), entry[0])) break .{ entry[1], @intCast(entry[0].len) };
        } else return l.strange();
        // `a ?.5 : 1`
        if (tag == .question_dot and std.ascii.isDigit(l.at(2))) {
            l.pos += 1;
            return l.add(.question, start, l.pos);
        }
        l.pos += len;
        if (l.templates.items.len != 0) {
            const depth = &l.templates.items[l.templates.items.len - 1];
            if (tag == .l_brace) depth.* += 1;
            if (tag == .r_brace) {
                if (depth.* == 0) {
                    _ = l.templates.pop();
                    try l.add(.template_close, start, l.pos);
                    return l.templateText();
                }
                depth.* -= 1;
            }
        }
        try l.add(tag, start, l.pos);
    }

    /// Whether the text after `//` is `2`, or `count)`: the rest of a division
    /// rather than a comment.
    fn looksLikeDivision(l: *const Lexer, comment: []const u8) bool {
        if (l.newline or l.tokens.items.len == 0) return false;
        switch (l.tokens.items[l.tokens.items.len - 1].tag) {
            .name, .number, .r_paren, .r_bracket => {},
            else => return false,
        }
        const text = std.mem.trim(u8, comment, " \t\r");
        var i: usize = 0;
        while (i < text.len and isNameByte(text[i])) i += 1;
        if (i == 0) return false;
        const closers = text[i..];
        for (closers) |c| if (std.mem.findScalar(u8, ")];, {", c) == null) return false;
        return std.ascii.isDigit(text[0]) or std.mem.startsWith(u8, closers, ")");
    }

    /// A character that starts no token.
    fn strange(l: *Lexer) Error!void {
        const start = l.pos;
        const len = std.unicode.utf8ByteSequenceLength(l.source[start]) catch 1;
        const end = @min(l.source.len, start + len);
        const char = l.source[start..end];
        for ([_][]const u8{ "\u{a0}", "\u{feff}", "\u{200b}", "\u{2028}", "\u{2029}" }) |space| {
            if (!std.mem.eql(u8, char, space)) continue;
            l.pos = @intCast(end);
            return;
        }
        for ([_][]const u8{ "\u{201c}", "\u{201d}", "\u{2018}", "\u{2019}" }) |quote| {
            if (std.mem.eql(u8, char, quote)) return l.fail(start, end, "typographic quotes do not work in code", "use plain \" or '");
        }
        if (char[0] < 0x20 or char[0] == 0x7f) return l.fail(start, end, "there is a control character in the script", "remove it; inside a string write it as \\u{...}");
        const message = try std.fmt.allocPrint(l.arena, "`{s}` cannot be used here", .{char});
        return l.fail(start, end, message, "names use the letters a-z, digits and _; other text belongs in a string");
    }

    fn number(l: *Lexer) Error!void {
        const start = l.pos;
        const radix = l.at(0) == '0' and std.mem.findScalar(u8, "xXbBoO", l.at(1)) != null and l.at(1) != 0;
        while (true) : (l.pos += 1) {
            const c = l.at(0);
            if (isNameByte(c)) continue;
            if (radix) break;
            if (c == '.' and std.ascii.isDigit(l.at(1))) continue;
            const previous = l.source[l.pos - 1] | 0x20;
            if ((c == '+' or c == '-') and previous == 'e' and std.ascii.isDigit(l.at(1))) continue;
            break;
        }
        try l.add(.number, start, l.pos);
    }

    fn string(l: *Lexer, quote: u8) Error!void {
        const start = l.pos;
        if (l.at(1) == quote and l.at(2) == quote)
            return l.fail(start, start + 3, "triple quotes are not supported", "write text of several lines as a template: `...`");
        l.pos += 1;
        while (true) switch (l.at(0)) {
            '\\' => l.pos += 2,
            0, '\n' => {
                if (l.pos < l.source.len and l.source[l.pos] == 0) {
                    l.pos += 1;
                    continue;
                }
                return l.fail(start, @min(l.pos, l.source.len), "this string is not closed on its line", "close the quote, write a line break as \\n, or use a `...` template for text of several lines");
            },
            else => |c| {
                l.pos += 1;
                if (c == quote) break;
            },
        };
        try l.add(.string, start, l.pos);
    }

    /// Reads the text of a template up to `${` or the closing quote.
    fn templateText(l: *Lexer) Error!void {
        const start = l.pos;
        while (l.pos < l.source.len) switch (l.source[l.pos]) {
            '\\' => l.pos += 2,
            '`' => {
                if (l.pos != start) try l.add(.template_text, start, l.pos);
                l.pos += 1;
                return l.add(.template_end, l.pos - 1, l.pos);
            },
            '$' => {
                if (l.at(1) != '{') {
                    l.pos += 1;
                    continue;
                }
                if (l.pos != start) try l.add(.template_text, start, l.pos);
                l.pos += 2;
                try l.templates.append(l.arena, 0);
                return l.add(.template_open, l.pos - 2, l.pos);
            },
            else => l.pos += 1,
        };
        return l.fail(start - 1, start, "this template is never closed", "end it with `");
    }
};

fn isNameByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn expectTags(source: []const u8, expected: []const Tag) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const tokens = try tokenize(arena.allocator(), source);
    var tags: std.ArrayList(Tag) = .empty;
    for (tokens.list) |token| try tags.append(arena.allocator(), token.tag);
    try std.testing.expectEqualSlices(Tag, expected, tags.items);
}

test "tokens" {
    try expectTags("let x = a?.b ?? 1.5e-3 # note", &.{ .kw_let, .name, .assign, .name, .question_dot, .name, .coalesce, .number, .eof });
    try expectTags("0..n 1..=2 3.abs() 0xff-1", &.{
        .number,  .range,   .name,   .number, .range_inclusive, .number, .number, .dot, .name,
        .l_paren, .r_paren, .number, .minus,  .number,          .eof,
    });
    try expectTags("`a${ {b:`c`} }d` === x", &.{
        .template_start, .template_text, .template_open,  .l_brace,       .name,         .colon,   .template_start, .template_text,
        .template_end,   .r_brace,       .template_close, .template_text, .template_end, .foreign, .name,           .eof,
    });
    try expectTags("a /* x\n */ b // words here", &.{ .name, .name, .eof });
    try expectTags("c ?.5 : 1", &.{ .name, .question, .dot, .number, .colon, .number, .eof });
}

test "malformed tokens" {
    const cases = [_][]const u8{
        "a \"abc", "a 'abc\n'", "a `abc", "a `${", "a `${x",  "a /* b",    "a \x00", "a \u{201c}hi\u{201d}", "a \u{4f60}",
        "a // 2",  "f(a // n)", "a \"\\", "a `\\", "a ```js", "a \"\"\"b", "a \x7f",
    };
    for (cases) |case| {
        errdefer std.log.err("{s}", .{case});
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const tokens = try tokenize(arena.allocator(), case);
        const last = tokens.list[tokens.list.len - 1];
        try std.testing.expectEqual(.invalid, last.tag);
        try std.testing.expect(last.start <= last.end and last.end <= case.len);
        try std.testing.expect(tokens.problem.message.len != 0);
    }
}
