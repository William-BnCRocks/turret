//! The syntax tree. The parser builds it, the resolver fills in what names
//! mean, and the compiler reads it.
//!
//! Chains of operators, postfix steps and `else if` are lists rather than
//! nested nodes, so the depth of the tree is bounded by the nesting limit.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Op = @import("bytecode.zig").Op;
const Builtin = @import("builtins.zig").Builtin;
const Diagnostic = @import("diagnostic.zig").Diagnostic;
const names = @import("names.zig");

pub const Expr = struct {
    start: u32,
    end: u32,
    kind: Kind,

    pub const Kind = union(enum) {
        null,
        bool: bool,
        int: i64,
        float: f64,
        string: []const u8,
        /// Strings and other expressions, joined.
        template: []Expr,
        list: []Expr,
        record: []Field,
        function: *Function,
        name: Name,
        unary: struct { op: Op, operand: *Expr },
        chain: struct { first: *Expr, links: []Link },
        ternary: struct { arms: []Choice, otherwise: *Expr },
        postfix: struct { base: *Expr, steps: []Step },
    };
};

pub const Field = struct { name: []const u8, start: u32, end: u32, value: Expr };

pub const Name = struct { text: []const u8, target: Target = .value };

/// What a name or a call means.
pub const Target = union(enum) {
    /// The value of the callee, which is computed.
    value,
    variable: *Binding,
    builtin: Builtin,
    /// Index into `builtins.prelude`.
    prelude: u8,
    /// Index into the signatures.
    capability: u32,
};

/// Operators of one precedence, applied from left to right. `&&`, `||` and
/// `??` are the matching jump instructions.
pub const Link = struct { op: Op, start: u32, end: u32, right: Expr };

pub const Choice = struct { condition: Expr, value: Expr };

pub const Step = struct {
    /// The field or method name, or the bracket.
    start: u32,
    end: u32,
    optional: bool = false,
    kind: union(enum) {
        field: []const u8,
        index: *Expr,
        call: Call,
        method: struct { name: []const u8, call: Call },
    },
};

pub const Call = struct {
    args: []Expr,
    target: Target = .value,
    /// The closing parenthesis.
    end: u32,
};

pub const Binding = struct {
    name: []const u8,
    start: u32,
    end: u32,
    kind: enum { let, @"const", function, parameter, loop, caught },
    /// The function literal or declaration it starts with.
    literal: ?*Function = null,
    /// It starts with a value that is certainly not a function.
    plain: bool = false,

    // Filled in by the resolver.
    owner: ?*const Function = null,
    scope: u32 = 0,
    shadowed: ?*Binding = null,
    state: enum { later, initializing, declared } = .later,
    captured: bool = false,
    reassigned: bool = false,

    // Filled in by the compiler.
    slot: u16 = 0,
};

pub const Function = struct {
    name: []const u8,
    params: []*Binding = &.{},
    body: Block,
    start: u32,
};

pub const Block = struct {
    statements: []Stmt = &.{},
    /// What `let`, `const` and `fn` declare directly in the block.
    bindings: []*Binding = &.{},
};

pub const Stmt = struct {
    start: u32,
    kind: Kind,

    pub const Kind = union(enum) {
        declare: struct { binding: *Binding, value: Expr },
        function: struct { binding: *Binding, function: *Function },
        /// The target is a name, or ends with a field or an index.
        assign: struct { target: Expr, op: ?Op, at: u32, value: Expr },
        expr: Expr,
        @"if": struct { arms: []Arm, otherwise: ?Block },
        @"while": Arm,
        @"for": *For,
        @"break",
        @"continue",
        @"return": ?Expr,
        @"try": struct { body: Block, caught: ?*Binding, handler: Block },
        block: Block,
    };
};

pub const Arm = struct { condition: Expr, body: Block };

pub const For = struct {
    key: ?*Binding,
    value: *Binding,
    iterable: Expr,
    /// The end of a range that starts at `iterable`.
    end: ?Expr,
    inclusive: bool,
    /// The range operator, or the start of `iterable`.
    at: u32,
    body: Block,
};

pub const Error = error{ OutOfMemory, Failed };

/// Holds the one error that is reported.
pub const Reporter = struct {
    arena: Allocator,
    /// For maps of names from the script.
    seed: names.Seed,
    diagnostic: Diagnostic = .{ .message = "" },

    pub fn text(r: *Reporter, comptime format: []const u8, args: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(r.arena, format, args);
    }

    pub fn fail(r: *Reporter, code: []const u8, start: u32, end: u32, message: []const u8, hint: ?[]const u8) error{Failed} {
        r.diagnostic = .{ .code = code, .start = start, .end = end, .message = message, .hint = hint };
        return error.Failed;
    }
};
