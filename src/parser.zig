//! Builds the syntax tree of a script, or explains what to write instead.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const lexer = @import("lexer.zig");
const clip = @import("types.zig").clip;
const NameMap = @import("names.zig").NameMap;
const Op = @import("bytecode.zig").Op;
const Error = ast.Error;
const Expr = ast.Expr;
const Reporter = ast.Reporter;
const Stmt = ast.Stmt;
const Tag = lexer.Tag;
const Token = lexer.Token;

/// Deepest nesting of expressions and blocks.
pub const MAX_NESTING = 64;
/// Most parameters of a function, and most arguments of a call.
const MAX_ARGUMENTS = 200;

/// Returns the script as a function without parameters.
pub fn parse(reporter: *Reporter, source: []const u8) Error!*ast.Function {
    const tokens = try lexer.tokenize(reporter.arena, source);
    var parser: Parser = .{ .arena = reporter.arena, .reporter = reporter, .source = source, .tokens = tokens };
    const main = try parser.arena.create(ast.Function);
    main.* = .{ .name = "main", .body = try parser.statements(.eof), .start = 0 };
    return main;
}

const Infix = struct { op: Op, precedence: u8 };

fn infixOf(tag: Tag) ?Infix {
    return switch (tag) {
        .coalesce => .{ .op = .jump_not_null, .precedence = 1 },
        .or_or => .{ .op = .jump_or, .precedence = 2 },
        .and_and => .{ .op = .jump_and, .precedence = 3 },
        .equal => .{ .op = .eq, .precedence = EQUALITY },
        .not_equal => .{ .op = .ne, .precedence = EQUALITY },
        .less => .{ .op = .lt, .precedence = COMPARISON },
        .less_equal => .{ .op = .le, .precedence = COMPARISON },
        .greater => .{ .op = .gt, .precedence = COMPARISON },
        .greater_equal => .{ .op = .ge, .precedence = COMPARISON },
        .plus => .{ .op = .add, .precedence = 6 },
        .minus => .{ .op = .sub, .precedence = 6 },
        .star => .{ .op = .mul, .precedence = 7 },
        .slash => .{ .op = .div, .precedence = 7 },
        .percent => .{ .op = .rem, .precedence = 7 },
        else => null,
    };
}

const EQUALITY = 4;
const COMPARISON = 5;

const Advice = struct { message: []const u8, hint: []const u8 };

/// Operators that other languages have.
const foreign_operators = std.StaticStringMap(Advice).initComptime(.{
    .{ "===", Advice{ .message = "`===` is not an operator here", .hint = "use `==`; it never converts types" } },
    .{ "!==", Advice{ .message = "`!==` is not an operator here", .hint = "use `!=`; it never converts types" } },
    .{ "<>", Advice{ .message = "`<>` is not an operator here", .hint = "use `!=`" } },
    .{ "++", Advice{ .message = "`++` is not an operator here", .hint = "write `x += 1` as its own statement; join lists and strings with `+`" } },
    .{ "--", Advice{ .message = "`--` is not an operator here", .hint = "write `x -= 1` as its own statement" } },
    .{ "**", Advice{ .message = "there is no power operator", .hint = "multiply, as in `x * x`, or use a loop" } },
    .{ "**=", Advice{ .message = "there is no power operator", .hint = "multiply, as in `x *= x`, or use a loop" } },
    .{ "->", Advice{ .message = "`->` is not used here", .hint = "write a function as `x => x + 1` or `fn(x) { return x + 1 }`, without types" } },
    .{ ":=", Advice{ .message = "`:=` is not an operator here", .hint = "declare with `let x = ...`, and assign with `x = ...`" } },
    .{ "::", Advice{ .message = "`::` is not an operator here", .hint = "use a dot, as in `namespace.tool({ ... })`" } },
    .{ "...", Advice{ .message = "there is no spread operator", .hint = "use `merge(a, b)` for records and `a + b` for lists" } },
    .{ "??=", Advice{ .message = "`??=` is not an operator here", .hint = "write `x = x ?? value`" } },
    .{ "||=", Advice{ .message = "`||=` is not an operator here", .hint = "write `x = x ?? value` for a default, or `x = x || y`" } },
    .{ "&&=", Advice{ .message = "`&&=` is not an operator here", .hint = "write `x = x && y`" } },
    .{ "&", Advice{ .message = "there are no bit operators", .hint = "for a logical and write `a && b`" } },
    .{ "|", Advice{ .message = "there are no bit operators or pipes", .hint = "for a logical or write `a || b`; for a function write `x => ...`" } },
    .{ "|>", Advice{ .message = "there is no pipe operator", .hint = "chain calls with dots, as in `xs.filter(f).map(g)`" } },
    .{ "@", Advice{ .message = "there are no decorators", .hint = "remove the `@` line" } },
    .{ "$", Advice{ .message = "names do not start with `$`", .hint = "write the name alone; inside a template use `${name}`" } },
});

/// Words of other languages that are reported when another word or a value
/// follows them. The ones with `always` cannot be used as a name at all.
const ForeignWord = struct { hint: []const u8, always: bool = false };
const foreign_words = std.StaticStringMap(ForeignWord).initComptime(.{
    .{ "var", ForeignWord{ .hint = "declare variables with `let x = ...`", .always = true } },
    .{ "function", ForeignWord{ .hint = "write `fn name(a, b) { ... }`, or `(a, b) => ...`", .always = true } },
    .{ "def", ForeignWord{ .hint = "write `fn name(a, b) { ... }`", .always = true } },
    .{ "func", ForeignWord{ .hint = "write `fn name(a, b) { ... }`, or `(a, b) => ...`" } },
    .{ "fun", ForeignWord{ .hint = "write `fn name(a, b) { ... }`, or `(a, b) => ...`" } },
    .{ "lambda", ForeignWord{ .hint = "write `x => x + 1` or `(a, b) => a + b`", .always = true } },
    .{ "async", ForeignWord{ .hint = "remove `async`; every call waits for its result", .always = true } },
    .{ "await", ForeignWord{ .hint = "remove `await`; every call waits for its result", .always = true } },
    .{ "elif", ForeignWord{ .hint = "write `else if`", .always = true } },
    .{ "elsif", ForeignWord{ .hint = "write `else if`", .always = true } },
    .{ "elseif", ForeignWord{ .hint = "write `else if`", .always = true } },
    .{ "unless", ForeignWord{ .hint = "write `if !(condition) { ... }`" } },
    .{ "until", ForeignWord{ .hint = "write `while !(condition) { ... }`" } },
    .{ "switch", ForeignWord{ .hint = "use `if x == 1 { ... } else if x == 2 { ... } else { ... }`", .always = true } },
    .{ "match", ForeignWord{ .hint = "use `if x == 1 { ... } else if x == 2 { ... } else { ... }`" } },
    .{ "case", ForeignWord{ .hint = "use `if x == 1 { ... } else if x == 2 { ... } else { ... }`" } },
    .{ "throw", ForeignWord{ .hint = "write `fail(\"message\")`", .always = true } },
    .{ "raise", ForeignWord{ .hint = "write `fail(\"message\")`", .always = true } },
    .{ "assert", ForeignWord{ .hint = "write `if !condition { fail(\"message\") }`" } },
    .{ "except", ForeignWord{ .hint = "write `try { ... } catch e { ... }`" } },
    .{ "finally", ForeignWord{ .hint = "put the code after the `try { ... } catch e { ... }` statement" } },
    .{ "class", ForeignWord{ .hint = "there are no classes; use records, as in `{ name: \"a\", size: 1 }`, and functions", .always = true } },
    .{ "struct", ForeignWord{ .hint = "there are no type declarations; use records, as in `{ name: \"a\", size: 1 }`" } },
    .{ "enum", ForeignWord{ .hint = "there are no type declarations; use strings" } },
    .{ "interface", ForeignWord{ .hint = "there are no type declarations; remove it" } },
    .{ "type", ForeignWord{ .hint = "there are no type declarations; remove it" } },
    .{ "import", ForeignWord{ .hint = "there are no modules; every builtin and tool is already available, so remove the line", .always = true } },
    .{ "from", ForeignWord{ .hint = "there are no modules; every builtin and tool is already available, so remove the line" } },
    .{ "use", ForeignWord{ .hint = "there are no modules; every builtin and tool is already available, so remove the line" } },
    .{ "export", ForeignWord{ .hint = "there are no modules; end the script with `return value`", .always = true } },
    .{ "new", ForeignWord{ .hint = "there are no constructors; use `{ ... }` for a record or map, `[ ... ]` for a list or set, `fail(\"message\")` for an error" } },
    .{ "typeof", ForeignWord{ .hint = "write `type(x)`", .always = true } },
    .{ "delete", ForeignWord{ .hint = "write `remove(record, \"field\")`" } },
    .{ "del", ForeignWord{ .hint = "write `remove(record, \"field\")` or `remove(list, index)`" } },
    .{ "yield", ForeignWord{ .hint = "collect the results in a list with `push(out, x)`" } },
    .{ "do", ForeignWord{ .hint = "write `while true { ... if done { break } }`" } },
    .{ "loop", ForeignWord{ .hint = "write `while true { ... }`" } },
    .{ "with", ForeignWord{ .hint = "there is nothing to open or close; call the tool directly" } },
    .{ "print", ForeignWord{ .hint = "write `log(x)`" } },
    .{ "echo", ForeignWord{ .hint = "write `log(x)`" } },
    .{ "global", ForeignWord{ .hint = "remove it; functions can assign to outer variables" } },
    .{ "nonlocal", ForeignWord{ .hint = "remove it; functions can assign to outer variables" } },
    .{ "pub", ForeignWord{ .hint = "remove it" } },
    .{ "static", ForeignWord{ .hint = "remove it; declare variables with `let x = ...`" } },
    .{ "local", ForeignWord{ .hint = "declare variables with `let x = ...`" } },
    .{ "val", ForeignWord{ .hint = "declare variables with `let x = ...`" } },
    .{ "mut", ForeignWord{ .hint = "remove `mut`; every `let` variable can be assigned" } },
});

/// Words that are operators elsewhere, found after a complete expression.
const foreign_infix = std.StaticStringMap(Advice).initComptime(.{
    .{ "is", Advice{ .message = "`is` is not an operator here", .hint = "use `==` or `!=`, as in `x == null` or `type(x) == \"list\"`" } },
    .{ "instanceof", Advice{ .message = "`instanceof` is not an operator here", .hint = "use `type(x) == \"list\"`" } },
    .{ "as", Advice{ .message = "there are no type casts", .hint = "remove it, or convert with `num(x)` or `str(x)`" } },
    .{ "then", Advice{ .message = "`then` is not used here", .hint = "write `if condition { ... } else { ... }`" } },
    .{ "div", Advice{ .message = "`div` is not an operator here", .hint = "use `floor(a / b)`" } },
    .{ "mod", Advice{ .message = "`mod` is not an operator here", .hint = "use `a % b`" } },
    .{ "step", Advice{ .message = "a range has no step here", .hint = "use `for i in range(start, end, step) { ... }`" } },
    .{ "of", Advice{ .message = "`of` is not used here", .hint = "write `for x in xs { ... }`" } },
    .{ "unless", Advice{ .message = "`unless` is not used here", .hint = "write `if !(condition) { ... }`" } },
});

const BRACES = "blocks use braces: `if x > 1 { ... } else { ... }`, `for x in xs { ... }`, `while c { ... }`";

const Parser = struct {
    arena: Allocator,
    reporter: *Reporter,
    source: []const u8,
    tokens: lexer.Tokens,
    index: u32 = 0,
    nesting: u32 = 0,
    /// Open brackets since the innermost block. Line breaks mean nothing
    /// inside them.
    brackets: u32 = 0,
    in_loop: bool = false,
    /// Collects the declarations of the innermost block.
    bindings: std.ArrayList(*ast.Binding) = .empty,

    // Tokens

    fn peekAt(p: *const Parser, offset: u32) Token {
        const list = p.tokens.list;
        return list[@min(p.index + offset, list.len - 1)];
    }

    fn peek(p: *const Parser) Token {
        return p.peekAt(0);
    }

    fn is(p: *const Parser, tag: Tag) bool {
        return p.peek().tag == tag;
    }

    fn next(p: *Parser) Token {
        const token = p.peek();
        if (p.index + 1 < p.tokens.list.len) p.index += 1;
        return token;
    }

    fn take(p: *Parser, tag: Tag) bool {
        if (!p.is(tag)) return false;
        _ = p.next();
        return true;
    }

    fn text(p: *const Parser, token: Token) []const u8 {
        const full = token.text(p.source);
        return full[0..clip(full)];
    }

    fn isWord(p: *const Parser, token: Token, word: []const u8) bool {
        return token.tag == .name and std.mem.eql(u8, token.text(p.source), word);
    }

    /// End of the last token taken.
    fn lastEnd(p: *const Parser) u32 {
        return if (p.index == 0) 0 else p.tokens.list[p.index - 1].end;
    }

    // Errors

    fn failAt(p: *Parser, token: Token, message: []const u8, hint: ?[]const u8) Error {
        // The malformed token explains itself better.
        if (p.is(.invalid)) {
            p.reporter.diagnostic = p.tokens.problem;
            return error.Failed;
        }
        return p.reporter.fail("SyntaxError", token.start, token.end, message, try p.commentHint() orelse hint);
    }

    /// `[a // b, c]` leaves a bracket open, as the rest of its line is a
    /// comment. Looks for one that hides code right before this token.
    fn commentHint(p: *Parser) Allocator.Error!?[]const u8 {
        if (p.index == 0 or p.brackets == 0) return null;
        const gap = p.source[p.tokens.list[p.index - 1].end..p.peek().start];
        const start = std.mem.find(u8, gap, "//") orelse return null;
        const comment = std.mem.sliceTo(gap[start..], '\n');
        if (std.mem.findAny(u8, comment, ")]}") == null) return null;
        return try p.format("`{s}` is a comment; for whole-number division write `floor(a / b)`", .{comment[0..clip(comment)]});
    }

    fn format(p: *Parser, comptime fmt: []const u8, args: anytype) Allocator.Error![]const u8 {
        return p.reporter.text(fmt, args);
    }

    /// Fails at the next token, which is not `expected`.
    fn unexpected(p: *Parser, expected: []const u8, hint: ?[]const u8) Error {
        const token = p.peek();
        const word = p.text(token);
        if (token.tag == .foreign) {
            if (foreign_operators.get(word)) |advice| return p.failAt(token, advice.message, advice.hint);
            return p.failAt(token, try p.format("`{s}` is not an operator here", .{word}), hint);
        }
        if (token.tag == .eof) return p.failAt(token, try p.format("the script ends where {s} is expected", .{expected}), hint);
        const found = if (token.tag == .template_start or token.tag == .template_text) "a template" else try p.format("`{s}`", .{word});
        return p.failAt(token, try p.format("expected {s}, found {s}", .{ expected, found }), hint);
    }

    fn expect(p: *Parser, tag: Tag, expected: []const u8, hint: ?[]const u8) Error!Token {
        if (!p.is(tag)) return p.unexpected(expected, hint);
        return p.next();
    }

    /// Takes the bracket that closes `open`.
    fn close(p: *Parser, open: Token, tag: Tag, expected: []const u8, hint: ?[]const u8) Error!Token {
        if (p.is(.eof)) return p.failAt(open, try p.format("this `{s}` is never closed", .{p.text(open)}), hint);
        return p.expect(tag, expected, hint);
    }

    /// Fails at the token after a complete expression, which must be the end
    /// of a statement or something else that is not here.
    fn unexpectedAfter(p: *Parser, expected: []const u8, hint: ?[]const u8) Error {
        const token = p.peek();
        const previous = if (p.index == 0) token else p.tokens.list[p.index - 1];
        const word = token.text(p.source);
        if (token.tag == .name) {
            if (foreign_infix.get(word)) |advice| return p.failAt(token, advice.message, advice.hint);
            if (previous.tag == .string and previous.end == token.start)
                return p.failAt(token, "the text already ended before this", "for a quote inside text use the other kind around it, as in \"it's\", or write `\\'`");
        }
        switch (token.tag) {
            .kw_if => return p.failAt(token, "`if` cannot follow a value", "for a choice between values write `condition ? a : b`; for a statement write `if condition { ... }`"),
            .kw_for => return p.failAt(token, "there are no comprehensions", "write `xs.filter(x => x > 1).map(x => x * 2)`"),
            .kw_in => return p.failAt(token, "`in` is only used in `for`", "write `contains(list, x)` or `has(record, \"key\")`"),
            .kw_not => return p.failAt(token, "`not` cannot follow a value", "write `!contains(list, x)` or `a != b`"),
            .kw_catch => return p.failAt(token, "`catch` belongs to `try { ... } catch e { ... }`", null),
            .assign => return p.failAt(token, "`=` assigns, and an assignment is a statement of its own", "use `==` to compare"),
            .arrow => return p.failAt(token, "the parameters of a function must be plain names", "write `x => ...` or `(a, b) => ...`, and read fields inside, as in `x.name`"),
            .range, .range_inclusive => return p.failAt(token, "a range like `a..b` only works in `for i in a..b`", "use `range(a, b)` for a list of numbers, and `slice(x, a, b)` for a part"),
            .string, .template_start => if (previous.tag == .name and previous.end == token.start and token.start - previous.start <= 2) {
                return p.failAt(previous, try p.format("strings have no `{s}` prefix", .{p.text(previous)}), "put values into text with a template: `total: ${x}`");
            },
            .l_brace => if (previous.tag == .r_paren) {
                return p.failAt(token, "a `{` cannot follow this call", "define a function with `fn name(a, b) { ... }` or `(a, b) => { ... }`; for a choice use `if`");
            } else if (previous.tag == .name) {
                return p.failAt(token, try p.format("a `{{` cannot follow `{s}`", .{p.text(previous)}), BRACES);
            },
            else => {},
        }
        return p.unexpected(expected, hint);
    }

    fn enter(p: *Parser) Error!void {
        if (p.nesting == MAX_NESTING)
            return p.failAt(p.peek(), "the code is nested too deeply here", "store inner parts in variables, or move them into functions");
        p.nesting += 1;
    }

    fn leave(p: *Parser) void {
        p.nesting -= 1;
    }

    fn box(p: *Parser, expr: Expr) Allocator.Error!*Expr {
        const result = try p.arena.create(Expr);
        result.* = expr;
        return result;
    }

    // Statements

    /// Parses up to `end`, which is not taken.
    fn statements(p: *Parser, end: Tag) Error!ast.Block {
        const outer = p.bindings;
        const brackets = p.brackets;
        p.bindings = .empty;
        p.brackets = 0;
        defer p.bindings = outer;
        defer p.brackets = brackets;
        var list: std.ArrayList(Stmt) = .empty;
        while (true) {
            while (p.take(.semicolon)) {}
            if (p.is(end) or p.is(.eof)) break;
            const start = p.peek().start;
            const kind = try p.statement();
            try list.append(p.arena, .{ .start = start, .kind = kind });
            const token = p.peek();
            if (token.newline or token.tag == .r_brace or token.tag == .semicolon or token.tag == .eof) continue;
            // `}` ends a statement by itself.
            const block_like = switch (kind) {
                .function, .@"if", .@"while", .@"for", .@"try", .block => true,
                else => false,
            };
            if (!block_like) return p.unexpectedAfter("the end of the statement", "put each statement on its own line, or separate them with `;`");
        }
        return .{ .statements = list.items, .bindings = p.bindings.items };
    }

    fn block(p: *Parser) Error!ast.Block {
        if (!p.is(.l_brace)) return p.unexpectedAfter("`{`", BRACES);
        try p.enter();
        defer p.leave();
        const open = p.next();
        const body = try p.statements(.r_brace);
        _ = try p.close(open, .r_brace, "`}`", null);
        return body;
    }

    fn functionBody(p: *Parser) Error!ast.Block {
        const in_loop = p.in_loop;
        p.in_loop = false;
        defer p.in_loop = in_loop;
        return p.block();
    }

    fn loopBody(p: *Parser) Error!ast.Block {
        const in_loop = p.in_loop;
        p.in_loop = true;
        defer p.in_loop = in_loop;
        return p.block();
    }

    fn statement(p: *Parser) Error!Stmt.Kind {
        const token = p.peek();
        switch (token.tag) {
            .kw_let, .kw_const => return p.declaration(),
            .kw_fn => if (p.peekAt(1).tag == .name) {
                _ = p.next();
                const name = p.next();
                const function = try p.functionRest(name.text(p.source), token.start);
                const binding = try p.bind(name, .function);
                binding.literal = function;
                try p.bindings.append(p.arena, binding);
                return .{ .function = .{ .binding = binding, .function = function } };
            },
            .kw_if => return p.ifStatement(),
            .kw_while => {
                _ = p.next();
                const cond = try p.condition();
                return .{ .@"while" = .{ .condition = cond, .body = try p.loopBody() } };
            },
            .kw_for => return .{ .@"for" = try p.forStatement() },
            .kw_break, .kw_continue => {
                _ = p.next();
                if (!p.in_loop) return p.failAt(token, try p.format("`{s}` is outside of a loop", .{p.text(token)}), "inside a function passed to `map` or `filter` use `return`; to stop early use a `for` loop");
                return if (token.tag == .kw_break) .@"break" else .@"continue";
            },
            .kw_return => {
                _ = p.next();
                const after = p.peek();
                if (after.newline or after.tag == .r_brace or after.tag == .semicolon or after.tag == .eof) return .{ .@"return" = null };
                const value = try p.expression();
                if (p.is(.comma)) return p.failAt(p.peek(), "`return` takes one value", "return a list `[a, b]` or a record `{ a, b }`");
                return .{ .@"return" = value };
            },
            .kw_try => return p.tryStatement(),
            .kw_else => return p.failAt(token, "this `else` has no `if`", "write `if c { ... } else { ... }`"),
            .r_brace => return p.failAt(token, "this `}` closes nothing", "remove it, or add the missing `{`"),
            .kw_catch => return p.failAt(token, "this `catch` has no `try`", "write `try { ... } catch e { ... }`"),
            .l_brace => if (!p.recordAhead(true)) return .{ .block = try p.block() },
            else => {},
        }
        return p.simpleStatement();
    }

    /// An expression or an assignment.
    fn simpleStatement(p: *Parser) Error!Stmt.Kind {
        const first = p.peek();
        const target = try p.expression();
        const token = p.peek();
        const op: ?Op = switch (token.tag) {
            .assign => null,
            .add_assign => .add,
            .sub_assign => .sub,
            .mul_assign => .mul,
            .div_assign => .div,
            .rem_assign => .rem,
            .comma => return p.failAt(token, "a statement cannot contain `,` here", "assign one variable per statement; for several values use a list `[a, b]`"),
            else => {
                if (token.tag == .foreign and std.mem.eql(u8, token.text(p.source), ":=") and target.kind == .name)
                    return p.failAt(token, "`:=` is not an operator here", try p.format("write `let {s} = ...`", .{p.text(first)}));
                if (token.tag == .foreign and !token.newline) return p.unexpected("the end of the statement", null);
                // `x: int = 1`
                if (token.tag == .colon and target.kind == .name and p.peekAt(1).tag == .name and p.peekAt(2).tag == .assign)
                    return p.failAt(token, "variables have no declared type", try p.format("write `let {s} = ...`", .{p.text(first)}));
                return .{ .expr = target };
            },
        };
        const assignable = switch (target.kind) {
            .name => true,
            .postfix => |postfix| switch (postfix.steps[postfix.steps.len - 1].kind) {
                .field => !postfix.steps[postfix.steps.len - 1].optional,
                .index => true,
                else => false,
            },
            else => false,
        };
        if (!assignable) return p.reporter.fail("SyntaxError", target.start, target.end, "this cannot be assigned to", "assign to a variable, a field `r.a`, or an item `xs[i]`; use `==` to compare");
        _ = p.next();
        const value = try p.expression();
        if (p.is(.assign)) return p.failAt(p.peek(), "assignments cannot be chained", "write one assignment per statement");
        if (p.is(.comma)) return p.failAt(p.peek(), "only one value can be assigned", "assign one variable per statement; for several values use a list `[a, b]`");
        return .{ .assign = .{ .target = target, .op = op, .at = token.start, .value = value } };
    }

    fn declaration(p: *Parser) Error!Stmt.Kind {
        const keyword = p.next();
        if (p.isWord(p.peek(), "mut") and p.peekAt(1).tag == .name)
            return p.failAt(p.peek(), "`mut` is not part of this language", foreign_words.get("mut").?.hint);
        if (p.is(.l_brace) or p.is(.l_bracket) or p.is(.l_paren))
            return p.failAt(p.peek(), "a declaration takes one name; there is no destructuring", "write `let r = ...`, then `let a = r.a` or `let a = r[0]`");
        const name = try p.declaredName();
        switch (p.peek().tag) {
            .assign => _ = p.next(),
            .colon => return p.failAt(p.peek(), "variables have no declared type", try p.format("write `{s} {s} = ...`", .{ p.text(keyword), p.text(name) })),
            .comma => return p.failAt(p.peek(), "a declaration takes one name", "write one `let` per variable, each on its own line"),
            else => {
                const token = p.peek();
                if (token.newline or token.tag == .semicolon or token.tag == .eof or token.tag == .r_brace)
                    return p.failAt(name, try p.format("`{s}` needs a first value", .{p.text(name)}), try p.format("write `let {s} = null`", .{p.text(name)}));
                return p.unexpected("`=`", try p.format("write `{s} {s} = ...`", .{ p.text(keyword), p.text(name) }));
            },
        }
        const value = try p.expression();
        if (p.is(.comma)) return p.failAt(p.peek(), "a declaration takes one name and one value", "write one `let` per variable, each on its own line; for several values use a list `[a, b]`");
        const binding = try p.bind(name, if (keyword.tag == .kw_let) .let else .@"const");
        switch (value.kind) {
            .function => |function| {
                binding.literal = function;
                function.name = binding.name;
            },
            else => {},
        }
        try p.bindings.append(p.arena, binding);
        return .{ .declare = .{ .binding = binding, .value = value } };
    }

    fn bind(p: *Parser, name: Token, kind: @FieldType(ast.Binding, "kind")) Error!*ast.Binding {
        const binding = try p.arena.create(ast.Binding);
        binding.* = .{ .name = name.text(p.source), .start = name.start, .end = name.end, .kind = kind };
        return binding;
    }

    /// Takes a name that the script gives to something.
    fn declaredName(p: *Parser) Error!Token {
        const token = p.peek();
        if (lexer.isKeyword(token.text(p.source)))
            return p.failAt(token, try p.format("`{s}` is a word of the language and cannot be a name", .{p.text(token)}), "choose another name");
        if (token.tag != .name) return p.unexpected("a name", null);
        const foreign = foreign_words.get(token.text(p.source));
        if (foreign != null and foreign.?.always)
            return p.failAt(token, try p.format("`{s}` cannot be used as a name", .{p.text(token)}), "choose another name");
        return p.next();
    }

    fn condition(p: *Parser) Error!Expr {
        const expr = try p.expression();
        if (p.is(.assign)) return p.failAt(p.peek(), "`=` assigns, it does not compare", "use `==`");
        return expr;
    }

    fn ifStatement(p: *Parser) Error!Stmt.Kind {
        var arms: std.ArrayList(ast.Arm) = .empty;
        var otherwise: ?ast.Block = null;
        while (true) {
            _ = p.next();
            if (p.is(.kw_let) or p.is(.kw_const)) return p.failAt(p.peek(), "a condition cannot declare a variable", "write `let x = ...` before the `if`, then `if x != null { ... }`");
            const cond = try p.condition();
            try arms.append(p.arena, .{ .condition = cond, .body = try p.block() });
            if (!p.take(.kw_else)) break;
            if (p.is(.kw_if)) continue;
            if (!p.is(.l_brace)) return p.unexpected("`{` or `if` after `else`", BRACES);
            otherwise = try p.block();
            break;
        }
        return .{ .@"if" = .{ .arms = arms.items, .otherwise = otherwise } };
    }

    fn tryStatement(p: *Parser) Error!Stmt.Kind {
        _ = p.next();
        if (!p.is(.l_brace)) return p.unexpected("`{` after `try`", "write `try { ... } catch e { ... }`");
        const body = try p.block();
        if (!p.is(.kw_catch)) return p.unexpected("`catch` after the `try` block", "write `try { ... } catch e { ... }`");
        _ = p.next();
        const open = p.peek();
        const parenthesised = p.take(.l_paren);
        const caught = if (p.is(.l_brace)) null else try p.bind(try p.declaredName(), .caught);
        if (parenthesised) _ = try p.close(open, .r_paren, "`)` after the name of the error", "write `catch e { ... }`");
        if (!p.is(.l_brace)) return p.unexpected("`{` after `catch`", "write `catch e { ... }`; the error is a record { code, message, line }");
        const handler = try p.block();
        if (p.isWord(p.peek(), "finally")) return p.failAt(p.peek(), "`finally` is not part of this language", foreign_words.get("finally").?.hint);
        return .{ .@"try" = .{ .body = body, .caught = caught, .handler = handler } };
    }

    fn forStatement(p: *Parser) Error!*ast.For {
        const header = p.next();
        const open = p.peek();
        if (open.tag == .l_brace) return p.failAt(header, "`for` needs a list, a record or a range", "write `for x in xs { ... }`, or `while true { ... }` to repeat");
        const parenthesised = p.take(.l_paren);
        if (p.is(.kw_let) or p.is(.kw_const) or p.isWord(p.peek(), "var")) {
            const keyword = p.next();
            if (!p.is(.name)) return p.failAt(p.peek(), "`for` takes plain names; there is no destructuring", "write `for key, value in record { ... }` or `for i, x in list { ... }`");
            const name = p.next();
            return switch (p.peek().tag) {
                .assign => p.failAt(keyword, "there is no three-part `for`", try p.format("write `for {s} in 0..n {{ ... }}`; for other steps use `range(start, end, step)` or `while`", .{p.text(name)})),
                else => p.failAt(keyword, try p.format("`{s}` is not used in `for`", .{p.text(keyword)}), try p.format("write `for {s} in xs {{ ... }}`", .{p.text(name)})),
            };
        }
        if (p.is(.l_paren) or p.is(.l_bracket) or p.is(.l_brace))
            return p.failAt(p.peek(), "`for` takes plain names; there is no destructuring", "write `for key, value in record { ... }` or `for i, x in list { ... }`");
        const first = try p.declaredName();
        const second = if (p.take(.comma)) try p.declaredName() else null;
        const names = if (second) |s| try p.format("{s}, {s}", .{ p.text(first), p.text(s) }) else p.text(first);
        if (parenthesised and p.is(.r_paren) and p.peekAt(1).tag == .kw_in)
            return p.failAt(open, "the names of `for` have no parentheses", try p.format("write `for {s} in xs {{ ... }}`", .{names}));
        const token = p.peek();
        if (token.tag != .kw_in) {
            const example = try p.format("write `for {s} in xs {{ ... }}`, or `for {s} in 0..n {{ ... }}`", .{ names, p.text(first) });
            if (p.isWord(token, "of")) return p.failAt(token, "`for` uses `in`, not `of`", example);
            if (token.tag == .assign) return p.failAt(token, "there is no three-part `for`", example);
            return p.unexpected("`in`", example);
        }
        _ = p.next();
        if (parenthesised) p.brackets += 1;
        const iterable = try p.expression();
        var at = iterable.start;
        var end: ?Expr = null;
        const inclusive = p.is(.range_inclusive);
        if (inclusive or p.is(.range)) {
            at = p.next().start;
            end = try p.expression();
            if (second) |s| return p.failAt(s, "a range gives one number at a time", try p.format("write `for {s} in a..b {{ ... }}`", .{p.text(first)}));
        }
        if (parenthesised) {
            p.brackets -= 1;
            _ = try p.close(open, .r_paren, "`)`", null);
        }
        const loop = try p.arena.create(ast.For);
        loop.* = .{
            .key = if (second != null) try p.bind(first, .loop) else null,
            .value = try p.bind(second orelse first, .loop),
            .iterable = iterable,
            .end = end,
            .inclusive = inclusive,
            .at = at,
            .body = try p.loopBody(),
        };
        return loop;
    }

    // Functions

    /// Parses `(a, b) { ... }`.
    fn functionRest(p: *Parser, name: []const u8, start: u32) Error!*ast.Function {
        const open = try p.expect(.l_paren, "`(`", "write `fn name(a, b) { ... }`");
        const params = try p.parameters(open);
        if (p.is(.arrow)) return p.failAt(p.peek(), "`fn` takes no `=>`", "write `fn(a, b) { ... }`, or `(a, b) => ...`");
        const function = try p.arena.create(ast.Function);
        function.* = .{ .name = name, .params = params, .body = try p.functionBody(), .start = start };
        return function;
    }

    fn parameters(p: *Parser, open: Token) Error![]*ast.Binding {
        var params: std.ArrayList(*ast.Binding) = .empty;
        while (!p.is(.r_paren)) {
            if (p.is(.eof)) break;
            if (p.is(.l_brace) or p.is(.l_bracket)) return p.failAt(p.peek(), "a parameter must be a plain name; there is no destructuring", "take one record and read its fields, as in `r.name`");
            if (p.is(.foreign) or p.is(.star)) return p.failAt(p.peek(), "a function takes a fixed number of arguments", "take one list instead");
            if (params.items.len == MAX_ARGUMENTS) return p.failAt(p.peek(), "a function takes at most 200 parameters", "take one record instead");
            try params.append(p.arena, try p.bind(try p.declaredName(), .parameter));
            if (p.is(.assign)) return p.failAt(p.peek(), "parameters have no default values", "take the value as `null` and write `let x = param ?? default`");
            if (p.is(.colon)) return p.failAt(p.peek(), "parameters have no declared type", "write only the names, as in `fn add(a, b) { ... }`");
            if (!p.take(.comma)) break;
        }
        _ = try p.close(open, .r_paren, "`,` or `)` after the parameter", null);
        return params.items;
    }

    /// Whether an arrow function starts here.
    fn arrowAhead(p: *Parser) Error!bool {
        if (p.is(.name)) return p.peekAt(1).tag == .arrow;
        if (!p.is(.l_paren)) return false;
        var i: u32 = 1;
        while (p.peekAt(i).tag == .name) {
            i += 1;
            switch (p.peekAt(i).tag) {
                .comma => i += 1,
                // `(a, b = 1) =>` cannot be anything else.
                .assign => return i > 2,
                else => break,
            }
        }
        return p.peekAt(i).tag == .r_paren and p.peekAt(i + 1).tag == .arrow;
    }

    fn arrowFunction(p: *Parser) Error!Expr {
        const start = p.peek();
        const params = if (start.tag == .l_paren) try p.parameters(p.next()) else single: {
            const params = try p.arena.alloc(*ast.Binding, 1);
            params[0] = try p.bind(try p.declaredName(), .parameter);
            break :single params;
        };
        _ = try p.expect(.arrow, "`=>`", null);
        const function = try p.arena.create(ast.Function);
        const body = if (p.is(.l_brace) and !p.recordAhead(false)) try p.functionBody() else value: {
            const at = p.peek().start;
            const result = try p.arena.alloc(Stmt, 1);
            const expr = try p.expression();
            if (p.is(.assign) or p.is(.add_assign) or p.is(.sub_assign)) return p.failAt(p.peek(), "an assignment is a statement", "put it in braces: `x => { total += x }`");
            result[0] = .{ .start = at, .kind = .{ .expr = expr } };
            break :value ast.Block{ .statements = result };
        };
        function.* = .{ .name = "anonymous", .params = params, .body = body, .start = start.start };
        return .{ .start = start.start, .end = p.lastEnd(), .kind = .{ .function = function } };
    }

    // Expressions

    fn expression(p: *Parser) Error!Expr {
        try p.enter();
        defer p.leave();
        if (try p.arrowAhead()) return p.arrowFunction();
        const first = try p.binary(0);
        if (!p.is(.question)) return first;
        var arms: std.ArrayList(ast.Choice) = .empty;
        var current = first;
        while (p.is(.question)) {
            const question = p.next();
            if (p.is(.colon)) return p.failAt(question, "`?:` is not an operator here", "use `x ?? default`");
            const value = try p.expression();
            _ = try p.expect(.colon, "`:` of `condition ? a : b`", null);
            try arms.append(p.arena, .{ .condition = current, .value = value });
            if (try p.arrowAhead()) {
                current = try p.arrowFunction();
                break;
            }
            current = try p.binary(0);
        }
        return .{ .start = first.start, .end = current.end, .kind = .{ .ternary = .{ .arms = arms.items, .otherwise = try p.box(current) } } };
    }

    /// The operator that continues the current expression, if any.
    fn infix(p: *Parser) Error!?Infix {
        const token = p.peek();
        if (token.newline and p.brackets == 0 and token.tag == .minus) return null;
        if (token.tag == .foreign and !token.newline) {
            const word = token.text(p.source);
            if (!std.mem.eql(u8, word, ":=")) return p.unexpected("an operator", null);
        }
        return infixOf(token.tag);
    }

    /// Parses operators of at least the precedence `min`.
    fn binary(p: *Parser, min: u8) Error!Expr {
        var left = if (p.is(.kw_not) and min <= EQUALITY) try p.notExpression() else try p.unary();
        while (try p.infix()) |first| {
            if (first.precedence < min) break;
            var links: std.ArrayList(ast.Link) = .empty;
            while (try p.infix()) |operator| {
                if (operator.precedence != first.precedence) break;
                const token = p.next();
                if (links.items.len == 1 and (first.precedence == COMPARISON or first.precedence == EQUALITY))
                    return p.failAt(token, "comparisons cannot be chained", "compare twice: `a < b && b < c`");
                if (p.is(.assign) or p.is(.equal)) return p.unexpected("a value after the operator", "use `==` to compare");
                const right = try p.binary(first.precedence + 1);
                try links.append(p.arena, .{ .op = operator.op, .start = token.start, .end = token.end, .right = right });
            }
            // Not assigned directly, because `left` is also read.
            const joined: Expr = .{ .start = left.start, .end = p.lastEnd(), .kind = .{ .chain = .{ .first = try p.box(left), .links = links.items } } };
            left = joined;
        }
        return left;
    }

    /// `not a == b` means `!(a == b)`, as where the word comes from.
    fn notExpression(p: *Parser) Error!Expr {
        try p.enter();
        defer p.leave();
        const token = p.next();
        const operand = try p.binary(EQUALITY);
        return .{ .start = token.start, .end = operand.end, .kind = .{ .unary = .{ .op = .not, .operand = try p.box(operand) } } };
    }

    fn unary(p: *Parser) Error!Expr {
        const token = p.peek();
        const op: Op = switch (token.tag) {
            .minus => .neg,
            .bang, .kw_not => .not,
            else => return p.postfixExpr(),
        };
        try p.enter();
        defer p.leave();
        _ = p.next();
        // The smallest integer has no positive counterpart.
        if (op == .neg and p.is(.number) and p.peekAt(1).tag != .dot and p.peekAt(1).tag != .question_dot) {
            var literal = try p.number(p.next(), true);
            literal.start = token.start;
            return literal;
        }
        const operand = try p.unary();
        return .{ .start = token.start, .end = operand.end, .kind = .{ .unary = .{ .op = op, .operand = try p.box(operand) } } };
    }

    fn postfixExpr(p: *Parser) Error!Expr {
        const base = try p.primary();
        var steps: std.ArrayList(ast.Step) = .empty;
        while (true) {
            const token = p.peek();
            // A bracket that starts a line begins a new statement.
            const attached = !token.newline or p.brackets != 0;
            switch (token.tag) {
                .dot, .question_dot => {
                    _ = p.next();
                    try steps.append(p.arena, try p.member(token));
                },
                .l_bracket => {
                    if (!attached) break;
                    try steps.append(p.arena, try p.indexStep());
                },
                .l_paren => {
                    if (!attached) break;
                    try steps.append(p.arena, .{ .start = token.start, .end = token.end, .kind = .{ .call = try p.arguments() } });
                },
                .bang => {
                    if (token.newline or token.start != p.lastEnd()) break;
                    return p.failAt(token, "`!` goes before a value, not after it", "remove it, or write `x ?? default` for a value that may be null");
                },
                else => break,
            }
        }
        if (steps.items.len == 0) return base;
        return .{ .start = base.start, .end = p.lastEnd(), .kind = .{ .postfix = .{ .base = try p.box(base), .steps = steps.items } } };
    }

    /// Parses what follows `.` or `?.`.
    fn member(p: *Parser, dot: Token) Error!ast.Step {
        const optional = dot.tag == .question_dot;
        const name = p.peek();
        const word = name.text(p.source);
        if (name.tag != .name and !lexer.isKeyword(word)) {
            if (optional and (name.tag == .l_bracket or name.tag == .l_paren))
                return p.failAt(dot, "`?.` needs a field name", "write `get(x, key)` for an item that may be missing");
            if (name.tag == .number) return p.failAt(name, "a field name cannot be a number", "write `x[0]` for the first item");
            return p.unexpected("a field name after `.`", null);
        }
        _ = p.next();
        const after = p.peek();
        if (after.tag == .l_paren and (!after.newline or p.brackets != 0))
            return .{ .start = name.start, .end = name.end, .optional = optional, .kind = .{ .method = .{ .name = word, .call = try p.arguments() } } };
        return .{ .start = name.start, .end = name.end, .optional = optional, .kind = .{ .field = word } };
    }

    fn indexStep(p: *Parser) Error!ast.Step {
        const open = p.next();
        p.brackets += 1;
        defer p.brackets -= 1;
        const slices = "write `slice(x, start, end)`; `slice(x, -2)` gives the last two items";
        if (p.is(.colon)) return p.failAt(p.peek(), "there are no slices in `[ ]`", slices);
        const key = try p.expression();
        if (p.is(.colon) or p.is(.range) or p.is(.range_inclusive)) return p.failAt(p.peek(), "there are no slices in `[ ]`", slices);
        const end = try p.close(open, .r_bracket, "`]`", null);
        return .{ .start = open.start, .end = end.end, .kind = .{ .index = try p.box(key) } };
    }

    fn arguments(p: *Parser) Error!ast.Call {
        const open = p.next();
        p.brackets += 1;
        defer p.brackets -= 1;
        var args: std.ArrayList(Expr) = .empty;
        while (!p.is(.r_paren) and !p.is(.eof)) {
            const token = p.peek();
            const after = p.peekAt(1);
            if (token.tag == .name and (after.tag == .assign or after.tag == .colon))
                return p.failAt(token, "there are no named arguments", try p.format("pass a record: `({{ {s}: ... }})`", .{p.text(token)}));
            if (args.items.len == MAX_ARGUMENTS) return p.failAt(token, "a call takes at most 200 arguments", "pass a list instead");
            try args.append(p.arena, try p.expression());
            if (!p.take(.comma)) break;
        }
        if (!p.is(.r_paren) and !p.is(.eof)) return p.unexpectedAfter("`,` or `)` after the argument", null);
        const end = try p.close(open, .r_paren, "`)`", null);
        return .{ .args = args.items, .end = end.end };
    }

    fn primary(p: *Parser) Error!Expr {
        const token = p.peek();
        const kind: Expr.Kind = switch (token.tag) {
            .kw_null => .null,
            .kw_true => .{ .bool = true },
            .kw_false => .{ .bool = false },
            .number => return p.number(p.next(), false),
            .string => .{ .string = try p.unescape(token.start + 1, token.end - 1) },
            .template_start => return p.template(),
            .name => {
                try p.checkForeignWord();
                _ = p.next();
                return .{ .start = token.start, .end = token.end, .kind = .{ .name = .{ .text = token.text(p.source) } } };
            },
            .l_paren => return p.group(),
            .l_bracket => return p.listLiteral(),
            .l_brace => return p.recordLiteral(),
            .kw_fn => {
                _ = p.next();
                if (p.is(.name)) return p.failAt(p.peek(), "a function inside an expression has no name", "write `fn(a) { ... }`, or declare it on its own line");
                const function = try p.functionRest("anonymous", token.start);
                return .{ .start = token.start, .end = p.lastEnd(), .kind = .{ .function = function } };
            },
            .kw_if => return p.failAt(token, "`if` is a statement, not a value", "for a choice between values write `condition ? a : b`"),
            .plus => return p.failAt(token, "there is no unary `+`", "remove it, or convert text with `num(x)`"),
            .slash => return p.failAt(token, "there are no regular expressions", "use `contains`, `starts_with`, `split`, `replace` or `slice`"),
            .dot => return p.failAt(token, "a value cannot start with `.`", "write `0.5`, or put the value before the dot"),
            .kw_let, .kw_const => return p.failAt(token, "a declaration is a statement, not a value", "put it on its own line"),
            .or_or => return p.failAt(token, "a value is missing before `||`", "a function without parameters is written `() => ...`"),
            .kw_try => return p.failAt(token, "`try` is a statement, not a value", "write `let x = null`, then `try { x = ... } catch e { ... }`"),
            .kw_return, .kw_break, .kw_continue, .kw_while, .kw_for => return p.failAt(token, try p.format("`{s}` is a statement, not a value", .{p.text(token)}), "put it on its own line; for a function body use braces: `x => { ... }`"),
            .foreign => if (std.mem.eql(u8, token.text(p.source), "|"))
                return p.failAt(token, "functions do not use `|x|`", "write `x => ...` or `(a, b) => ...`")
            else
                return p.unexpected("a value", null),
            else => return p.unexpected("a value", null),
        };
        _ = p.next();
        return .{ .start = token.start, .end = token.end, .kind = kind };
    }

    /// Fails if the name at the current token is really a keyword of another
    /// language.
    fn checkForeignWord(p: *Parser) Error!void {
        const token = p.peek();
        const word = token.text(p.source);
        const foreign = foreign_words.get(word) orelse return;
        const after = p.peekAt(1);
        const followed = !after.newline and switch (after.tag) {
            .name, .number, .string, .template_start, .kw_true, .kw_false, .kw_null, .kw_fn, .kw_let, .kw_const, .kw_not => foreign_infix.get(after.text(p.source)) == null,
            .colon, .l_brace => std.mem.eql(u8, word, "except") or std.mem.eql(u8, word, "finally") or std.mem.eql(u8, word, "do") or std.mem.eql(u8, word, "loop"),
            // `match (x) {`
            .l_paren => (std.mem.eql(u8, word, "match") or std.mem.eql(u8, word, "func") or std.mem.eql(u8, word, "fun") or std.mem.eql(u8, word, "until") or std.mem.eql(u8, word, "unless")) and p.braceAfterParentheses(1),
            else => false,
        };
        if (!foreign.always and !followed) return;
        return p.failAt(token, try p.format("`{s}` is not part of this language", .{word}), foreign.hint);
    }

    fn braceAfterParentheses(p: *const Parser, offset: u32) bool {
        var i = offset;
        var depth: u32 = 0;
        while (true) : (i += 1) switch (p.peekAt(i).tag) {
            .l_paren => depth += 1,
            .r_paren => {
                depth -= 1;
                if (depth == 0) return p.peekAt(i + 1).tag == .l_brace;
            },
            .eof, .invalid => return false,
            else => {},
        };
    }

    fn group(p: *Parser) Error!Expr {
        const open = p.next();
        p.brackets += 1;
        defer p.brackets -= 1;
        if (p.is(.r_paren)) return p.failAt(p.peek(), "there is nothing between the parentheses", "a function without parameters is written `() => ...`");
        const inner = try p.expression();
        if (p.is(.comma)) return p.failAt(p.peek(), "there are no tuples", "use a list `[a, b]`; a function is written `(a, b) => ...`");
        if (!p.is(.r_paren) and !p.is(.eof)) return p.unexpectedAfter("`)`", null);
        const end = try p.close(open, .r_paren, "`)`", null);
        return .{ .start = open.start, .end = end.end, .kind = inner.kind };
    }

    fn listLiteral(p: *Parser) Error!Expr {
        const open = p.next();
        p.brackets += 1;
        defer p.brackets -= 1;
        var items: std.ArrayList(Expr) = .empty;
        while (!p.is(.r_bracket) and !p.is(.eof)) {
            if (p.isSpread()) return p.failAt(p.peek(), "there is no spread operator", "join lists with `+`, as in `xs + [x]`");
            try items.append(p.arena, try p.expression());
            if (!p.take(.comma)) break;
        }
        if (!p.is(.r_bracket) and !p.is(.eof)) return p.unexpectedAfter("`,` or `]` after the item", null);
        const end = try p.close(open, .r_bracket, "`]`", null);
        return .{ .start = open.start, .end = end.end, .kind = .{ .list = items.items } };
    }

    fn isSpread(p: *const Parser) bool {
        return p.is(.foreign) and std.mem.eql(u8, p.peek().text(p.source), "...");
    }

    /// Whether the `{` here starts a record where a block could start too.
    /// `{ x }` is a record as a statement, because a block that only names a
    /// variable does nothing, and a block as the body of `x => { x }`.
    fn recordAhead(p: *const Parser, is_statement: bool) bool {
        const first = p.peekAt(1);
        const after = p.peekAt(2).tag;
        return switch (first.tag) {
            .r_brace => is_statement,
            .foreign => std.mem.eql(u8, first.text(p.source), "..."),
            .name => after == .colon or after == .comma or (is_statement and after == .r_brace),
            .string => after == .colon,
            else => after == .colon and lexer.isKeyword(first.text(p.source)),
        };
    }

    fn recordLiteral(p: *Parser) Error!Expr {
        const open = p.next();
        p.brackets += 1;
        defer p.brackets -= 1;
        var fields: std.ArrayList(ast.Field) = .empty;
        var seen: NameMap(void) = .init(p.reporter.seed);
        while (!p.is(.r_brace) and !p.is(.eof)) {
            const key = p.peek();
            const word = key.text(p.source);
            if (p.isSpread()) return p.failAt(key, "there is no spread operator", "write `merge(a, { b: 1 })`; later fields win");
            const name = switch (key.tag) {
                .string => try p.unescape(key.start + 1, key.end - 1),
                .l_bracket => return p.failAt(key, "a record literal has no computed keys", "write `let r = {}`, then `r[key] = value`"),
                .number => return p.failAt(key, "a field name must be a name or a string", try p.format("write `\"{s}\": ...`", .{p.text(key)})),
                else => if (key.tag == .name or lexer.isKeyword(word)) word else return p.unexpected("a field name", "write a record as `{ name: value, \"other name\": value }`"),
            };
            _ = p.next();
            const value: Expr = if (p.take(.colon)) try p.expression() else shorthand: {
                if (key.tag == .name and (p.is(.comma) or p.is(.r_brace)))
                    break :shorthand .{ .start = key.start, .end = key.end, .kind = .{ .name = .{ .text = word } } };
                if (p.is(.assign)) return p.failAt(p.peek(), "a field takes `:`, not `=`", try p.format("write `{s}: ...`", .{p.text(key)}));
                if (p.is(.l_paren)) return p.failAt(p.peek(), "a field takes `:` and a value", try p.format("write `{s}: (a, b) => ...`", .{p.text(key)}));
                return p.unexpected("`:` after the field name", null);
            };
            if ((try seen.getOrPut(p.arena, name)).found_existing)
                return p.failAt(key, try p.format("the field `{s}` is there twice", .{name[0..clip(name)]}), "remove one of them");
            try fields.append(p.arena, .{ .name = name, .start = key.start, .end = key.end, .value = value });
            if (!p.take(.comma)) break;
        }
        if (!p.is(.r_brace) and !p.is(.eof)) return p.unexpectedAfter("`,` or `}` after the field", null);
        const end = try p.close(open, .r_brace, "`}`", null);
        return .{ .start = open.start, .end = end.end, .kind = .{ .record = fields.items } };
    }

    // Literals

    fn number(p: *Parser, token: Token, negative: bool) Error!Expr {
        const digits = token.text(p.source);
        const literal = if (negative) try p.format("-{s}", .{digits}) else digits;
        const radix = digits.len > 1 and digits[0] == '0' and std.ascii.isAlphabetic(digits[1]) and (digits[1] | 0x20) != 'e';
        const whole = radix or std.mem.findAny(u8, digits, ".eE") == null;
        const kind: Expr.Kind = if (whole)
            .{ .int = std.fmt.parseInt(i64, literal, if (radix) 0 else 10) catch |err| return switch (err) {
                error.Overflow => p.failAt(token, "this whole number does not fit into 64 bits", "write an identifier as a string; write a large amount as `1.5e20`"),
                error.InvalidCharacter => p.badNumber(token),
            } }
        else
            .{ .float = std.fmt.parseFloat(f64, literal) catch return p.badNumber(token) };
        if (kind == .float and !std.math.isFinite(kind.float)) return p.failAt(token, "this number is too large", null);
        return .{ .start = token.start, .end = token.end, .kind = kind };
    }

    fn badNumber(p: *Parser, token: Token) Error {
        return p.failAt(token, try p.format("`{s}` is not a number", .{p.text(token)}), "write `12`, `1_000`, `1.5`, `1e3` or `0xff`; a name cannot start with a digit");
    }

    fn template(p: *Parser) Error!Expr {
        const start = p.next();
        const brackets = p.brackets;
        p.brackets += 1;
        defer p.brackets = brackets;
        var parts: std.ArrayList(Expr) = .empty;
        while (true) {
            const token = p.next();
            switch (token.tag) {
                .template_text => try parts.append(p.arena, .{ .start = token.start, .end = token.end, .kind = .{ .string = try p.unescape(token.start, token.end) } }),
                .template_open => {
                    if (p.is(.template_close)) return p.failAt(token, "there is no value between `${` and `}`", null);
                    try parts.append(p.arena, try p.expression());
                    if (!p.is(.template_close)) return p.unexpectedAfter("`}` after the value in the template", "keep format codes out; use `round(x, 2)`");
                    _ = p.next();
                },
                .template_end => return .{ .start = start.start, .end = token.end, .kind = switch (parts.items.len) {
                    0 => .{ .string = "" },
                    else => .{ .template = parts.items },
                } },
                else => return p.failAt(token, "this template is never closed", "end it with `"),
            }
        }
    }

    /// Decodes the escapes between two offsets of the source.
    fn unescape(p: *Parser, start: u32, end: u32) Error![]const u8 {
        const raw = p.source[start..end];
        var i = std.mem.findScalar(u8, raw, '\\') orelse return raw;
        var out: std.ArrayList(u8) = try .initCapacity(p.arena, raw.len);
        out.appendSliceAssumeCapacity(raw[0..i]);
        while (i < raw.len) {
            if (raw[i] != '\\') {
                out.appendAssumeCapacity(raw[i]);
                i += 1;
                continue;
            }
            const from = i;
            // The lexer made sure that something follows.
            const c = raw[i + 1];
            i += 2;
            switch (c) {
                'n' => out.appendAssumeCapacity('\n'),
                'r' => out.appendAssumeCapacity('\r'),
                't' => out.appendAssumeCapacity('\t'),
                '0' => out.appendAssumeCapacity(0),
                '\\', '"', '\'', '`', '$', '/' => out.appendAssumeCapacity(c),
                'u' => {
                    const code = unicodeEscape(raw, &i) orelse
                        return p.badEscape(start + from, start + @min(raw.len, i), "this is not a character", "write `\\u00e9` or `\\u{1F600}`");
                    var buffer: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(code, &buffer) catch unreachable;
                    out.appendSliceAssumeCapacity(buffer[0..len]);
                },
                else => {
                    const len = std.unicode.utf8ByteSequenceLength(c) catch 1;
                    const escape = raw[from..@min(raw.len, from + 1 + len)];
                    return p.badEscape(start + from, start + from + escape.len, try p.format("`{s}` is not an escape", .{escape}), "write `\\\\` for a backslash");
                },
            }
        }
        return out.items;
    }

    fn badEscape(p: *Parser, start: usize, end: usize, message: []const u8, hint: []const u8) Error {
        return p.reporter.fail("SyntaxError", @intCast(start), @intCast(end), message, hint);
    }
};

/// Reads what follows `\u`: four digits, a surrogate pair, or `{...}`.
fn unicodeEscape(raw: []const u8, i: *usize) ?u21 {
    if (i.* < raw.len and raw[i.*] == '{') {
        const end = std.mem.findScalarPos(u8, raw, i.*, '}') orelse return null;
        const digits = raw[i.* + 1 .. end];
        for (digits) |c| if (!std.ascii.isHex(c)) return null;
        const code = std.fmt.parseInt(u21, digits, 16) catch return null;
        i.* = end + 1;
        return if (std.unicode.utf8ValidCodepoint(code)) code else null;
    }
    const high = fourDigits(raw, i) orelse return null;
    if (high < 0xD800 or high >= 0xE000) return high;
    if (high >= 0xDC00 or !std.mem.startsWith(u8, raw[i.*..], "\\u")) return null;
    i.* += 2;
    const low = fourDigits(raw, i) orelse return null;
    if (low < 0xDC00 or low >= 0xE000) return null;
    return 0x10000 + ((high - 0xD800) << 10) + (low - 0xDC00);
}

fn fourDigits(raw: []const u8, i: *usize) ?u21 {
    if (raw.len - i.* < 4) return null;
    var code: u21 = 0;
    for (raw[i.*..][0..4]) |c| code = code * 16 + (std.fmt.charToDigit(c, 16) catch return null);
    i.* += 4;
    return code;
}

/// Parses `source` and returns the message, or an empty text.
fn problemOf(arena: Allocator, source: []const u8) ![]const u8 {
    var reporter: Reporter = .{ .arena = arena, .seed = @splat(0) };
    if (parse(&reporter, source)) |_| return "" else |err| if (err != error.Failed) return err;
    return reporter.diagnostic.message;
}

test "accepted forms" {
    const cases = [_][]const u8{
        "",                               ";;",                                      "let x = 1; let y = 2",
        "let x = [\n1\n, 2\n,]",          "let r = {\n a: 1,\n \"b c\": 2,\n x,\n}", "f(\n a,\n b,\n)",
        "let x = a\n  .b\n  ?.c\n  .d()", "let x = a +\n b\n && c\n || d",           "let x = c\n ? 1\n : 2",
        "x\n(y)\n[z]\n-w",                "if (a) { } else if b { } else { }",       "if a\n{ }\nelse\n{ }",
        "for (x in xs) { }",              "for i, x in xs { break }",                "for i in 0..n - 1 { continue }",
        "for i in 0..=n { }",             "try { } catch { }",                       "try { } catch (e) { }\ntry { }\ncatch e { }",
        "fn f(a, b) { return a }",        "let f = fn(a) { a }",                     "let f = () => { a: 1 }",
        "xs.map(x => { y: x })",          "{ a: 1 }",                                "{ let x = 1 }",
        "{ a, b }",                       "{ a }",                                   "{}",
        "let match = 1; match + 1",       "let from = 1\nlet to = from",             "r.class.new.if",
        "r.return = 1",                   "{ if: 1, new: 2 }",                       "return",
        "if a { return } b",              "not a == b and not c",                    "(r.f)(x)",
        "x => y => z",                    "a ? b : c ? d : e",                       "-1.abs()",
        "[a\n(b)\n-c]",                   "let type = 1\ntype",                      "return a ? x => 1 : y => 2",
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for (cases) |case| {
        errdefer std.log.err("{s}", .{case});
        try std.testing.expectEqualStrings("", try problemOf(arena.allocator(), case));
    }
}

test "escapes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var reporter: Reporter = .{ .arena = arena.allocator(), .seed = @splat(0) };
    const main = try parse(&reporter, "'a\\n\\t\\\\\\'\\u00e9\\u{1F600}\\ud83d\\ude00\\$'");
    try std.testing.expectEqualStrings("a\n\t\\'\u{e9}\u{1F600}\u{1F600}$", main.body.statements[0].kind.expr.kind.string);
    for ([_][]const u8{ "'\\ud800'", "'\\u12'", "'\\u{}'", "'\\u{110000}'", "'\\u{d800}'", "'\\u{+1}'", "'\\u{1'" }) |case| {
        try std.testing.expectEqualStrings("this is not a character", try problemOf(arena.allocator(), case));
    }
    try std.testing.expectEqualStrings("`\\d` is not an escape", try problemOf(arena.allocator(), "'\\d'"));
}
