//! Turns a script into a verified program, or into one error message.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const builtins = @import("builtins.zig");
const NameMap = @import("names.zig").NameMap;
const seedOf = @import("names.zig").seedOf;
const bytecode = @import("bytecode.zig");
const lexer = @import("lexer.zig");
const parser = @import("parser.zig");
const resolver = @import("resolver.zig");
const types = @import("types.zig");
const Builtin = builtins.Builtin;
const Error = ast.Error;
const Expr = ast.Expr;
const Op = bytecode.Op;
const Reporter = ast.Reporter;

pub const Diagnostic = @import("diagnostic.zig").Diagnostic;

pub const Result = union(enum) { module: bytecode.Module, failed: Diagnostic };

/// Most values that one expression keeps on the stack, such as the items of a
/// list literal.
const MAX_OPERANDS = 4000;
/// Each function takes a few kilobytes while it is compiled.
const MAX_FUNCTIONS = 4000;

/// Everything is allocated from `arena`. The same source and signatures always
/// give the same program. The program is verified.
pub fn compile(arena: Allocator, source: []const u8, signatures: []const types.Signature) error{OutOfMemory}!Result {
    var reporter: Reporter = .{ .arena = arena, .seed = seedOf(source) };
    const module = compileSource(&reporter, source, signatures) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Failed => return .{ .failed = reporter.diagnostic },
    };
    return .{ .module = module };
}

fn compileSource(reporter: *Reporter, source: []const u8, signatures: []const types.Signature) Error!bytecode.Module {
    const arena = reporter.arena;
    if (source.len > lexer.MAX_SOURCE) return reporter.fail("LimitExceeded", 0, 0, "the script is longer than 256 KiB", "pass large data through tools, not in the script");
    if (firstInvalidByte(source)) |i| return reporter.fail("SyntaxError", i, i + 1, "the script is not valid UTF-8 here", "send the script as UTF-8 text");

    const tools: resolver.Tools = try .init(arena, signatures);
    const main = try parser.parse(reporter, source);
    try resolver.resolve(reporter, main, .{ .source = source, .tools = &tools });

    var compiler: Compiler = .{ .arena = arena, .reporter = reporter, .signatures = signatures, .strings = .init(reporter.seed) };
    _ = try compiler.function(null, main, false);
    var module: bytecode.Module = .{
        .source = source,
        .functions = compiler.functions.items,
        .constants = compiler.constants.items,
        .capabilities = compiler.capabilities.items,
    };
    bytecode.verify(arena, &module) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidBytecode => return internalError(reporter),
    };
    return module;
}

fn internalError(reporter: *Reporter) error{Failed} {
    return reporter.fail("InternalError", 0, 0, "the compiler produced an invalid program", "this is a defect of the engine; write the script in another way");
}

fn firstInvalidByte(source: []const u8) ?u32 {
    if (std.unicode.utf8ValidateSlice(source)) return null;
    var i: usize = 0;
    while (i < source.len) {
        const len = std.unicode.utf8ByteSequenceLength(source[i]) catch break;
        if (i + len > source.len or !std.unicode.utf8ValidateSlice(source[i..][0..len])) break;
        i += len;
    }
    return @intCast(i);
}

const Loop = struct {
    outer: ?*Loop,
    start: u32,
    /// Jumps to the end of the loop.
    breaks: std.ArrayList(u32) = .empty,
};

/// A function being compiled.
const Frame = struct {
    outer: ?*Frame,
    node: *const ast.Function,
    /// Library code has no positions of its own.
    library: bool,
    code: std.ArrayList(bytecode.Instruction) = .empty,
    positions: std.ArrayList(u32) = .empty,
    handlers: std.ArrayList(bytecode.Handler) = .empty,
    captures: std.ArrayList(bytecode.Capture) = .empty,
    capture_of: std.AutoHashMapUnmanaged(*const ast.Binding, u16) = .empty,
    /// First free slot.
    slot: u16 = 0,
    locals: u16 = 0,
    /// Operands on the stack at this point.
    depth: usize = 0,
    loop: ?*Loop = null,
};

const Compiler = struct {
    arena: Allocator,
    reporter: *Reporter,
    signatures: []const types.Signature,
    functions: std.ArrayList(bytecode.Function) = .empty,
    constants: std.ArrayList(bytecode.Constant) = .empty,
    strings: NameMap(u32),
    /// Constants by type and bits.
    numbers: std.AutoHashMapUnmanaged(struct { bool, u64 }, u32) = .empty,
    capabilities: std.ArrayList(bytecode.Module.CapabilityRef) = .empty,
    capability_of: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// Functions that stand for a builtin used as a value, by parameter count.
    wrappers: std.AutoHashMapUnmanaged(struct { Builtin, u8 }, u32) = .empty,
    preludes: [builtins.prelude.len]?u32 = @splat(null),
    frame: *Frame = undefined,

    // Output

    fn here(c: *const Compiler) u32 {
        return @intCast(c.frame.code.items.len);
    }

    fn emit(c: *Compiler, op: Op, a: usize, position: u32) Error!void {
        const f = c.frame;
        const popped: usize, const pushed: usize = switch (op) {
            .push_null, .push_true, .push_false, .push_int, .push_const, .push_fn, .closure => .{ 0, 1 },
            .get_local, .get_cell, .get_capture, .iter_next, .range_next => .{ 0, 1 },
            .new_cell, .jump => .{ 0, 0 },
            .neg, .not, .check_bool, .get_field, .get_field_opt, .call_capability => .{ 1, 1 },
            .pop, .set_local, .set_cell, .set_capture, .ret => .{ 1, 0 },
            .jump_if_false, .jump_and, .jump_or, .jump_not_null => .{ 1, 0 },
            .add, .sub, .mul, .div, .rem, .eq, .ne, .lt, .le, .gt, .ge, .get_index, .get_index_opt => .{ 2, 1 },
            .set_index => .{ 3, 0 },
            .set_field => .{ 2, 0 },
            .make_list, .concat => .{ a, 1 },
            .make_record => .{ 2 * a, 1 },
            .call, .call_flex => .{ a + 1, 1 },
            .call_builtin => .{ a >> 8, 1 },
        };
        f.depth = f.depth - popped + pushed;
        if (f.depth > MAX_OPERANDS) return c.reporter.fail("LimitExceeded", position, position, "this expression has too many parts", "build a long list in steps with `push`, or get the data from a tool");
        const operand = std.math.cast(u24, a) orelse return c.reporter.fail("LimitExceeded", position, position, "the script is too large", "split it into several scripts");
        try f.code.append(c.arena, .{ .op = op, .a = operand });
        try f.positions.append(c.arena, if (f.library) 0 else position);
    }

    /// Emits a jump whose target `land` fills in.
    fn jump(c: *Compiler, op: Op, position: u32) Error!u32 {
        try c.emit(op, 0, position);
        return c.here() - 1;
    }

    /// Makes a jump continue here.
    fn land(c: *Compiler, at: u32) void {
        c.frame.code.items[at].a = @intCast(c.here());
    }

    fn reserve(c: *Compiler, count: u16, position: u32) Error!u16 {
        const f = c.frame;
        if (f.slot > std.math.maxInt(u16) - count) return c.reporter.fail("LimitExceeded", position, position, "there are too many variables", "keep the values in a list or a record");
        const first = f.slot;
        f.slot += count;
        f.locals = @max(f.locals, f.slot);
        return first;
    }

    fn stringConstant(c: *Compiler, string: []const u8) Error!u32 {
        const entry = try c.strings.getOrPut(c.arena, string);
        if (!entry.found_existing) {
            entry.value_ptr.* = @intCast(c.constants.items.len);
            try c.constants.append(c.arena, .{ .string = string });
        }
        return entry.value_ptr.*;
    }

    fn numberConstant(c: *Compiler, constant: bytecode.Constant) Error!u32 {
        const bits: u64 = switch (constant) {
            .int => |i| @bitCast(i),
            .float => |f| @bitCast(f),
            .string => unreachable,
        };
        const entry = try c.numbers.getOrPut(c.arena, .{ constant == .int, bits });
        if (!entry.found_existing) {
            entry.value_ptr.* = @intCast(c.constants.items.len);
            try c.constants.append(c.arena, constant);
        }
        return entry.value_ptr.*;
    }

    // Variables

    fn captureIndex(c: *Compiler, f: *Frame, binding: *const ast.Binding) Error!u16 {
        if (f.capture_of.get(binding)) |index| return index;
        const outer = f.outer.?;
        const capture: bytecode.Capture = if (outer.node == binding.owner)
            .{ .slot = binding.slot }
        else
            .{ .capture = try c.captureIndex(outer, binding) };
        const index = std.math.cast(u16, f.captures.items.len) orelse
            return c.reporter.fail("LimitExceeded", binding.start, binding.end, "a function uses too many outer variables", "keep the values in a list or a record");
        try f.captures.append(c.arena, capture);
        try f.capture_of.put(c.arena, binding, index);
        return index;
    }

    fn load(c: *Compiler, binding: *const ast.Binding, position: u32) Error!void {
        if (binding.owner != c.frame.node) return c.emit(.get_capture, try c.captureIndex(c.frame, binding), position);
        try c.emit(if (binding.captured) .get_cell else .get_local, binding.slot, position);
    }

    fn store(c: *Compiler, binding: *const ast.Binding, position: u32) Error!void {
        if (binding.owner != c.frame.node) return c.emit(.set_capture, try c.captureIndex(c.frame, binding), position);
        try c.emit(if (binding.captured) .set_cell else .set_local, binding.slot, position);
    }

    /// Gives the binding a slot, with an empty cell if functions share it.
    fn declare(c: *Compiler, binding: *ast.Binding) Error!void {
        binding.slot = try c.reserve(1, binding.start);
        if (binding.captured) try c.emit(.new_cell, binding.slot, binding.start);
    }

    /// Makes a loop variable of the value in `slot`.
    fn bindSlot(c: *Compiler, binding: *ast.Binding, slot: u16) Error!void {
        if (!binding.captured) {
            binding.slot = slot;
            return;
        }
        try c.declare(binding);
        try c.emit(.get_local, slot, binding.start);
        try c.store(binding, binding.start);
    }

    // Functions

    /// Compiles a function and returns its index.
    fn function(c: *Compiler, outer: ?*Frame, node: *const ast.Function, library: bool) Error!u32 {
        const index: u32 = @intCast(c.functions.items.len);
        if (index >= MAX_FUNCTIONS) return c.reporter.fail("LimitExceeded", node.start, node.start, "there are too many functions", "define a function once and call it with other arguments");
        try c.functions.append(c.arena, undefined);
        var frame: Frame = .{ .outer = outer, .node = node, .library = library };
        const previous = c.frame;
        c.frame = &frame;
        for (node.params) |param| param.slot = try c.reserve(1, param.start);
        for (node.params) |param| if (param.captured) {
            try c.emit(.get_local, param.slot, param.start);
            try c.emit(.new_cell, param.slot, param.start);
            try c.emit(.set_cell, param.slot, param.start);
        };
        try c.enterBlock(node.body);
        const statements = node.body.statements;
        // The value of the last statement is the result.
        const has_value = statements.len != 0 and statements[statements.len - 1].kind == .expr;
        for (statements[0 .. statements.len - @intFromBool(has_value)]) |*s| try c.statement(s);
        if (has_value) {
            const last = &statements[statements.len - 1];
            try c.expr(&last.kind.expr);
            try c.emit(.ret, 0, last.start);
        } else {
            try c.emit(.push_null, 0, node.start);
            try c.emit(.ret, 0, node.start);
        }
        c.frame = previous;
        c.functions.items[index] = .{
            .name = node.name[0..types.clip(node.name)],
            .params = @intCast(node.params.len),
            .locals = frame.locals,
            .captures = frame.captures.items,
            .handlers = frame.handlers.items,
            .code = frame.code.items,
            .positions = frame.positions.items,
            .prelude = library,
        };
        return index;
    }

    /// Pushes the function that `node` describes.
    fn closure(c: *Compiler, node: *const ast.Function) Error!void {
        const index = try c.function(c.frame, node, c.frame.library);
        const op: Op = if (c.functions.items[index].captures.len == 0) .push_fn else .closure;
        try c.emit(op, index, node.start);
    }

    fn preludeFunction(c: *Compiler, which: u8) Error!u32 {
        if (c.preludes[which]) |index| return index;
        // Its own reporter, so that its errors cannot look like the script's.
        var reporter: Reporter = .{ .arena = c.arena, .seed = c.reporter.seed };
        const source = builtins.prelude[which].source;
        const node = parsePrelude(&reporter, source) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Failed => internalError(c.reporter),
        };
        const index = try c.function(null, node, true);
        c.preludes[which] = index;
        return index;
    }

    fn parsePrelude(reporter: *Reporter, source: []const u8) Error!*const ast.Function {
        const main = try parser.parse(reporter, source);
        try resolver.resolve(reporter, main, .{ .source = source, .tools = &.{}, .library = true });
        return main.body.statements[0].kind.function.function;
    }

    /// A function that calls `builtin` with its `params` parameters.
    fn wrapper(c: *Compiler, builtin: Builtin, params: u8) Error!u32 {
        const entry = try c.wrappers.getOrPut(c.arena, .{ builtin, params });
        if (entry.found_existing) return entry.value_ptr.*;
        const index: u32 = @intCast(c.functions.items.len);
        entry.value_ptr.* = index;
        const code = try c.arena.alloc(bytecode.Instruction, params + 2);
        for (code[0..params], 0..) |*instruction, i| instruction.* = .{ .op = .get_local, .a = @intCast(i) };
        code[params] = .{ .op = .call_builtin, .a = builtinOperand(builtin, params) };
        code[params + 1] = .{ .op = .ret };
        const positions = try c.arena.alloc(u32, code.len);
        @memset(positions, 0);
        try c.functions.append(c.arena, .{ .name = @tagName(builtin), .params = params, .locals = params, .code = code, .positions = positions, .prelude = true });
        return index;
    }

    fn builtinOperand(builtin: Builtin, count: usize) u24 {
        return @intCast(@as(usize, @backingInt(builtin)) | count << 8);
    }

    // Statements

    /// Creates the variables of a block, and then its functions, which may use
    /// all of them.
    fn enterBlock(c: *Compiler, body: ast.Block) Error!void {
        for (body.bindings) |binding| try c.declare(binding);
        for (body.statements) |*s| if (s.kind == .function) {
            try c.closure(s.kind.function.function);
            try c.store(s.kind.function.binding, s.start);
        };
    }

    fn block(c: *Compiler, body: ast.Block) Error!void {
        const slot = c.frame.slot;
        try c.enterBlock(body);
        for (body.statements) |*s| try c.statement(s);
        c.frame.slot = slot;
    }

    fn statement(c: *Compiler, s: *const ast.Stmt) Error!void {
        switch (s.kind) {
            .function => {},
            .declare => |*d| {
                try c.expr(&d.value);
                try c.store(d.binding, d.binding.start);
            },
            .assign => |*a| try c.assign(&a.target, a.op, a.at, &a.value),
            .expr => |*e| {
                try c.expr(e);
                try c.emit(.pop, 0, s.start);
            },
            .@"return" => |*value| {
                if (value.*) |*e| try c.expr(e) else try c.emit(.push_null, 0, s.start);
                try c.emit(.ret, 0, s.start);
            },
            .@"if" => |i| {
                var ends: std.ArrayList(u32) = .empty;
                for (i.arms, 1..) |*arm, count| {
                    try c.expr(&arm.condition);
                    const skip = try c.jump(.jump_if_false, arm.condition.start);
                    try c.block(arm.body);
                    if (count != i.arms.len or i.otherwise != null) try ends.append(c.arena, try c.jump(.jump, s.start));
                    c.land(skip);
                }
                if (i.otherwise) |body| try c.block(body);
                for (ends.items) |end| c.land(end);
            },
            .@"while" => |*w| {
                var loop: Loop = .{ .outer = c.frame.loop, .start = c.here() };
                try c.expr(&w.condition);
                const end = try c.jump(.jump_if_false, w.condition.start);
                try c.loopBody(&loop, w.body, end, s.start);
            },
            .@"for" => |f| try c.forLoop(f),
            .@"break" => {
                const at = try c.jump(.jump, s.start);
                try c.frame.loop.?.breaks.append(c.arena, at);
            },
            .@"continue" => try c.emit(.jump, c.frame.loop.?.start, s.start),
            .@"try" => |t| {
                const start = c.here();
                try c.block(t.body);
                const end = c.here();
                // Nothing can fail in an empty block.
                if (start == end) return;
                const skip = try c.jump(.jump, s.start);
                try c.frame.handlers.append(c.arena, .{ .start = start, .end = end, .target = c.here(), .depth = 0 });
                const slot = c.frame.slot;
                c.frame.depth += 1;
                if (t.caught) |binding| {
                    try c.declare(binding);
                    try c.store(binding, binding.start);
                } else try c.emit(.pop, 0, s.start);
                try c.block(t.handler);
                c.frame.slot = slot;
                c.land(skip);
            },
            .block => |body| try c.block(body),
        }
    }

    /// Emits the body and the jump back. `end` is the jump that leaves.
    fn loopBody(c: *Compiler, loop: *Loop, body: ast.Block, end: u32, position: u32) Error!void {
        c.frame.loop = loop;
        try c.block(body);
        c.frame.loop = loop.outer;
        try c.emit(.jump, loop.start, position);
        c.land(end);
        for (loop.breaks.items) |at| c.land(at);
    }

    fn forLoop(c: *Compiler, f: *const ast.For) Error!void {
        const slot = c.frame.slot;
        defer c.frame.slot = slot;
        // {next, end, value} for a range, {iterable, cursor, key, value} else.
        const hidden = try c.reserve(if (f.end == null) 4 else 3, f.at);
        try c.expr(&f.iterable);
        try c.emit(.set_local, hidden, f.at);
        if (f.end) |*end| try c.expr(end) else try c.emit(.push_int, 0, f.at);
        try c.emit(.set_local, hidden + 1, f.at);

        var loop: Loop = .{ .outer = c.frame.loop, .start = c.here() };
        if (f.end != null) {
            try c.emit(.range_next, hidden | if (f.inclusive) bytecode.INCLUSIVE else 0, f.at);
        } else {
            try c.emit(.iter_next, hidden | if (f.key == null) bytecode.SINGLE else 0, f.at);
        }
        const end = try c.jump(.jump_if_false, f.at);
        if (f.key) |key| try c.bindSlot(key, hidden + 2);
        try c.bindSlot(f.value, if (f.end != null) hidden + 2 else hidden + 3);
        try c.loopBody(&loop, f.body, end, f.at);
    }

    fn assign(c: *Compiler, target: *const Expr, op: ?Op, at: u32, value: *const Expr) Error!void {
        if (target.kind == .name) {
            const binding = target.kind.name.target.variable;
            if (op != null) try c.load(binding, target.start);
            try c.expr(value);
            if (op) |operator| try c.emit(operator, 0, at);
            return c.store(binding, target.start);
        }
        const base = target.kind.postfix.base;
        const steps = target.kind.postfix.steps;
        const before = steps[0 .. steps.len - 1];
        const last = steps[steps.len - 1];
        const field: ?u32 = if (last.kind == .field) try c.stringConstant(last.kind.field) else null;
        if (op) |operator| {
            const slot = c.frame.slot;
            defer c.frame.slot = slot;
            // The object and the key are needed twice, but may only be
            // computed once.
            const object: ?u16 = if (before.len == 0 and base.kind == .name) null else try c.reserve(1, at);
            if (object) |s| {
                try c.postfix(base, before, false);
                try c.emit(.set_local, s, at);
            }
            const key: ?u16 = if (field != null or isSimple(last.kind.index)) null else try c.reserve(1, at);
            if (key) |s| {
                try c.expr(last.kind.index);
                try c.emit(.set_local, s, at);
            }
            for (0..2) |_| {
                if (object) |s| try c.emit(.get_local, s, at) else try c.expr(base);
                if (field == null) {
                    if (key) |s| try c.emit(.get_local, s, at) else try c.expr(last.kind.index);
                }
            }
            if (field) |name| try c.emit(.get_field, name, last.start) else try c.emit(.get_index, 0, last.start);
            try c.expr(value);
            try c.emit(operator, 0, at);
        } else {
            try c.postfix(base, before, false);
            if (field == null) try c.expr(last.kind.index);
            try c.expr(value);
        }
        if (field) |name| try c.emit(.set_field, name, last.start) else try c.emit(.set_index, 0, last.start);
    }

    /// Whether computing the expression twice costs and changes nothing.
    fn isSimple(e: *const Expr) bool {
        return switch (e.kind) {
            .int, .string, .name => true,
            else => false,
        };
    }

    // Expressions

    fn expr(c: *Compiler, e: *const Expr) Error!void {
        switch (e.kind) {
            .null => try c.emit(.push_null, 0, e.start),
            .bool => |b| try c.emit(if (b) .push_true else .push_false, 0, e.start),
            .int => |i| if (std.math.cast(i24, i)) |small|
                try c.emit(.push_int, @as(u24, @bitCast(small)), e.start)
            else
                try c.emit(.push_const, try c.numberConstant(.{ .int = i }), e.start),
            .float => |f| try c.emit(.push_const, try c.numberConstant(.{ .float = f }), e.start),
            .string => |s| try c.emit(.push_const, try c.stringConstant(s), e.start),
            .template => |parts| {
                for (parts) |*part| try c.expr(part);
                try c.emit(.concat, parts.len, e.start);
            },
            .list => |items| {
                for (items) |*item| try c.expr(item);
                try c.emit(.make_list, items.len, e.start);
            },
            .record => |fields| {
                for (fields) |*field| {
                    try c.emit(.push_const, try c.stringConstant(field.name), field.start);
                    try c.expr(&field.value);
                }
                try c.emit(.make_record, fields.len, e.start);
            },
            .function => |node| try c.closure(node),
            .name => |name| switch (name.target) {
                .variable => |binding| try c.load(binding, e.start),
                .builtin => |builtin| try c.emit(.push_fn, try c.wrapper(builtin, builtin.info().min), e.start),
                .prelude => |which| try c.emit(.push_fn, try c.preludeFunction(which), e.start),
                .value, .capability => unreachable,
            },
            .unary => |u| {
                try c.expr(u.operand);
                try c.emit(u.op, 0, e.start);
            },
            .chain => |chain| {
                const defaults = chain.links[0].op == .jump_not_null;
                try if (defaults) c.optional(chain.first) else c.expr(chain.first);
                switch (chain.links[0].op) {
                    .jump_and, .jump_or, .jump_not_null => {
                        // All jump to the end, because the value that made one
                        // of them jump also decides the ones after it.
                        const jumps = try c.arena.alloc(u32, chain.links.len);
                        for (chain.links, jumps, 1..) |*link, *at, n| {
                            at.* = try c.jump(link.op, link.start);
                            try if (defaults and n < jumps.len) c.optional(&link.right) else c.expr(&link.right);
                        }
                        const last = chain.links[chain.links.len - 1];
                        if (!defaults) try c.emit(.check_bool, 0, last.start);
                        for (jumps) |at| c.land(at);
                    },
                    else => for (chain.links) |*link| {
                        try c.expr(&link.right);
                        try c.emit(link.op, 0, link.start);
                    },
                }
            },
            .ternary => |t| {
                const ends = try c.arena.alloc(u32, t.arms.len);
                for (t.arms, ends) |*arm, *end| {
                    try c.expr(&arm.condition);
                    const skip = try c.jump(.jump_if_false, arm.condition.start);
                    try c.expr(&arm.value);
                    end.* = try c.jump(.jump, arm.value.start);
                    c.frame.depth -= 1;
                    c.land(skip);
                }
                try c.expr(t.otherwise);
                for (ends) |end| c.land(end);
            },
            .postfix => |p| try c.postfix(p.base, p.steps, false),
        }
    }

    /// The left side of `??`. In `r.a.b ?? x`, `b` may be missing, but not `a`.
    fn optional(c: *Compiler, e: *const Expr) Error!void {
        return if (e.kind == .postfix) c.postfix(e.kind.postfix.base, e.kind.postfix.steps, true) else c.expr(e);
    }

    fn postfix(c: *Compiler, base: *const Expr, steps: []const ast.Step, last_optional: bool) Error!void {
        // A function goes below its arguments, so the library functions of a
        // chain like `xs.map(f).filter(g)` go first, the last one deepest.
        var i = steps.len;
        while (i > 0) {
            i -= 1;
            if (steps[i].kind != .method or steps[i].kind.method.call.target != .prelude) continue;
            try c.emit(.push_fn, try c.preludeFunction(steps[i].kind.method.call.target.prelude), steps[i].start);
        }
        // `len(x)` and `git.log({})` have no value before the call.
        const direct = steps.len != 0 and switch (steps[0].kind) {
            .call => |call| call.target != .value,
            .method => |method| method.call.target == .capability,
            else => false,
        };
        if (!direct) try c.expr(base);
        for (steps, 0..) |*step, n| {
            // The most telling place of a call is the name of the function.
            const position = if (n == 0 and step.kind == .call) base.start else step.start;
            const may_miss = step.optional or (last_optional and n + 1 == steps.len);
            switch (step.kind) {
                .field => |name| try c.emit(if (may_miss) .get_field_opt else .get_field, try c.stringConstant(name), position),
                .index => |key| {
                    try c.expr(key);
                    try c.emit(if (may_miss) .get_index_opt else .get_index, 0, position);
                },
                .call => |call| try c.callWith(call, 0, position),
                .method => |method| {
                    if (!step.optional) {
                        try c.callWith(method.call, 1, position);
                        continue;
                    }
                    // `x?.name()` is null when `x` is.
                    const is_prelude = method.call.target == .prelude;
                    const depth = c.frame.depth;
                    const proceed = try c.jump(.jump_not_null, position);
                    if (is_prelude) try c.emit(.pop, 0, position);
                    try c.emit(.push_null, 0, position);
                    const end = try c.jump(.jump, position);
                    c.land(proceed);
                    c.frame.depth = depth;
                    try c.callWith(method.call, 1, position);
                    c.land(end);
                },
            }
        }
    }

    /// Calls with `given` arguments already on the stack.
    fn callWith(c: *Compiler, node: ast.Call, given: u8, position: u32) Error!void {
        const count = node.args.len + given;
        switch (node.target) {
            .value => {
                for (node.args) |*arg| try c.expr(arg);
                // `map` passes an index that a callback may leave out.
                try c.emit(if (c.frame.library) .call_flex else .call, count, position);
            },
            .builtin => |builtin| {
                for (node.args) |*arg| try c.expr(arg);
                try c.emit(.call_builtin, builtinOperand(builtin, count), position);
            },
            .prelude => |which| {
                if (given == 0) try c.emit(.push_fn, try c.preludeFunction(which), position);
                for (node.args) |*arg| try c.callback(arg, which);
                try c.emit(.call, count, position);
            },
            .capability => |index| {
                if (node.args.len == 0) try c.emit(.make_record, 0, position) else try c.expr(&node.args[0]);
                const entry = try c.capability_of.getOrPut(c.arena, index);
                if (!entry.found_existing) {
                    entry.value_ptr.* = @intCast(c.capabilities.items.len);
                    try c.capabilities.append(c.arena, .{ .name = c.signatures[index].name, .index = index });
                }
                try c.emit(.call_capability, entry.value_ptr.*, position);
            },
            .variable => unreachable,
        }
    }

    /// An argument of a library function. `xs.reduce(max, 0)` needs a `max` of
    /// two numbers, not the one of a list.
    fn callback(c: *Compiler, arg: *const Expr, which: u8) Error!void {
        if (arg.kind == .name and arg.kind.name.target == .builtin and std.mem.eql(u8, builtins.prelude[which].name, "reduce")) {
            const builtin = arg.kind.name.target.builtin;
            if (builtin.info().max >= 2) return c.emit(.push_fn, try c.wrapper(builtin, @max(2, builtin.info().min)), arg.start);
        }
        return c.expr(arg);
    }
};

const test_signatures = [_]types.Signature{
    .{
        .name = "git.log",
        .params = &.{
            .{ .name = "limit", .type = .{ .int = .{ .min = 1, .max = 100 } }, .required = false, .default = "10" },
            .{ .name = "order", .type = .{ .choice = &.{ "newest", "oldest" } }, .required = false },
        },
        .returns = .{ .list = &.{ .record = &.{.{ .name = "sha", .type = .string }} } },
    },
    .{ .name = "git.show", .params = &.{.{ .name = "sha", .type = .string }}, .returns = .string },
    .{ .name = "web.search", .params = &.{
        .{ .name = "query", .type = .string },
        .{ .name = "tags", .type = .{ .list = &.string }, .required = false },
        .{ .name = "options", .type = .{ .optional = &.{ .record = &.{.{ .name = "deep", .type = .bool }} } }, .required = false },
    }, .returns = .any },
};

fn testMessage(arena: Allocator, source: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    switch (try compile(arena, source, &test_signatures)) {
        .module => return "",
        .failed => |diagnostic| try diagnostic.render(source, &out.writer),
    }
    return out.written();
}

fn expectMessage(source: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings(expected, try testMessage(arena.allocator(), source));
}

test "messages show the place and the fix" {
    try expectMessage("let commits = git.lgo({ limit: 5 })",
        \\UnknownTool at 1:19: the namespace `git` has no tool `lgo`
        \\  1 | let commits = git.lgo({ limit: 5 })
        \\    |                   ^^^
        \\hint: did you mean `git.log`? git.log({ limit?: int = 10, order?: "newest"|"oldest" }) -> [{ sha: string }]
    );
    try expectMessage("let xs = [1, 2]\nxs.forEach(x => log(x))",
        \\UnknownFunction at 2:4: there is no function `forEach`
        \\  2 | xs.forEach(x => log(x))
        \\    |    ^^^^^^^
        \\hint: use a loop: `for x in xs { ... }`
    );
    try expectMessage("git.show({ sha: 12 })",
        \\InvalidArguments at 1:17: `args.sha` must be string, got number
        \\  1 | git.show({ sha: 12 })
        \\    |                 ^^
        \\hint: git.show({ sha: string }) -> string
    );
    try expectMessage("let git = 1\ngit.log({})",
        \\UnknownFunction at 1:5: the variable `git` hides the tools of the namespace `git`, so `git.log` is not reachable on line 2
        \\  1 | let git = 1
        \\    |     ^^^
        \\hint: rename the variable
    );
    try expectMessage("if x === 1 { }",
        \\SyntaxError at 1:6: `===` is not an operator here
        \\  1 | if x === 1 { }
        \\    |      ^^^
        \\hint: use `==`; it never converts types
    );
}

test "messages for common mistakes" {
    // Script, a part of the message, a part of the hint.
    const cases = [_][3][]const u8{
        // Statements of other languages
        .{ "var x = 1", "`var` is not part", "let x" },
        .{ "function f(a) { }", "`function` is not part", "fn name" },
        .{ "let f = function(a) { }", "`function` is not part", "=>" },
        .{ "def f(a):\n  return a", "`def` is not part", "fn name" },
        .{ "func f(a) { }", "`func` is not part", "fn name" },
        .{ "let f = lambda x: x", "`lambda` is not part", "x => x + 1" },
        .{ "let x = await git.log()", "`await` is not part", "waits for its result" },
        .{ "async fn f() { }", "`async` is not part", "remove" },
        .{ "let f = async () => 1", "`async` is not part", "remove" },
        .{ "if true { } elif false { }", "`elif` is not part", "else if" },
        .{ "switch (x) { }", "`switch` is not part", "else if" },
        .{ "match x { }", "`match` is not part", "else if" },
        .{ "match (x) { }", "`match` is not part", "else if" },
        .{ "throw new Error('x')", "`throw` is not part", "fail(" },
        .{ "raise ValueError('x')", "`raise` is not part", "fail(" },
        .{ "class A { }", "`class` is not part", "records" },
        .{ "import os", "`import` is not part", "remove the line" },
        .{ "from os import path", "`from` is not part", "remove the line" },
        .{ "export default 1", "`export` is not part", "return" },
        .{ "let m = new Map()", "`new` is not part", "{ ... }" },
        .{ "if typeof x == 'string' { }", "`typeof` is not part", "type(x)" },
        .{ "delete r.a", "`delete` is not part", "remove(record" },
        .{ "do { } while (x)", "`do` is not part", "while true" },
        .{ "loop { }", "`loop` is not part", "while true" },
        .{ "print 'x'", "`print` is not part", "log(x)" },
        .{ "try { } catch e { } finally { }", "`finally` is not part", "after the `try" },
        .{ "let mut x = 1", "`mut` is not part", "remove" },
        .{ "for (let i = 0; i < 3; i++) { }", "no three-part `for`", "for i in 0..n" },
        .{ "for (const x of [1]) { }", "`const` is not used in `for`", "for x in xs" },
        .{ "for x of [1] { }", "not `of`", "for x in xs" },
        .{ "for (const [k, v] of Object.entries(r)) { }", "no destructuring", "for key, value in record" },
        .{ "for (i, x) in [1] { }", "no parentheses", "for i, x in xs" },
        .{ "if x > 1:\n  y", "expected `{`", "braces" },
        .{ "if (true) return 1", "expected `{`", "braces" },
        .{ "if true { } else: 1", "after `else`", "braces" },
        .{ "let {a, b} = r", "no destructuring", "r.a" },
        .{ "xs.map(({a}) => a)", "must be plain names", "x.name" },
        .{ "let f = (a, b = 1) => a", "no default values", "param ?? default" },
        .{ "fn f(a: int) { }", "no declared type", "only the names" },
        .{ "fn f(a) -> int { }", "`->` is not used", "without types" },
        .{ "let x: int = 1", "no declared type", "let x = ..." },
        .{ "let x", "needs a first value", "let x = null" },
        .{ "let a = 1, b = 2", "one name and one value", "one `let` per variable" },
        .{ "x := 1", "`:=` is not an operator", "let x = ..." },
        .{ "let a = 1\na++", "`++` is not an operator", "x += 1" },
        .{ "let a = 1\nlet b = a = 2", "`=` assigns", "==" },
        .{ "let a = 1\nif a = 2 { }", "it does not compare", "==" },
        .{ "break", "outside of a loop", "for" },
        .{ "for x in [1] { [1].map(y => { continue }) }", "outside of a loop", "return" },
        .{ "return 1, 2", "takes one value", "[a, b]" },
        // Expressions of other languages
        .{ "let y = 1 if true else 2", "`if` cannot follow", "condition ? a : b" },
        .{ "let y = if true { 1 } else { 2 }", "`if` is a statement", "condition ? a : b" },
        .{ "let y = [x * 2 for x in xs]", "no comprehensions", "filter" },
        .{ "let y = 2 ** 3", "no power operator", "multiply" },
        .{ "let y = 7 // 2", "`//` starts a comment", "floor(a / b)" },
        .{ "let a = 7\nlet r = { q: a // a, r: 1 }\na", "expected", "`// a, r: 1 }` is a comment" },
        .{ "let xs = [2, 1]\nxs.sort()\nxs", "`sort` returns a new value", "x = sort(x)" },
        .{ "let xs = [2, 1]\nsort_by(xs, x => x)\nxs", "`sort_by` returns a new value", "x = sort_by(x)" },
        .{ "let a = 7\nlet y = floor(a // a)", "`//` starts a comment", "floor(a / b)" },
        .{ "let y = 1 in [1]", "`in` is only used in `for`", "contains(list, x)" },
        .{ "let y = 1 is null", "`is` is not", "==" },
        .{ "let y = 1 as string", "no type casts", "str(x)" },
        .{ "let y = 1 < 2 < 3", "cannot be chained", "&&" },
        .{ "let y = {...r, a: 1}", "no spread operator", "merge(a" },
        .{ "let y = [...xs, 1]", "no spread operator", "xs + [x]" },
        .{ "let y = f(...xs)", "no spread operator", "merge(a, b)" },
        .{ "let y = { [k]: 1 }", "no computed keys", "r[key] = value" },
        .{ "let y = { a = 1 }", "takes `:`", "a: ..." },
        .{ "let xs = [1]\nxs[0:1]", "no slices", "slice(x, start, end)" },
        .{ "let xs = [1]\nxs?.[0]", "needs a field name", "get(x, key)" },
        .{ "let x = f\"a {b}\"", "no `f` prefix", "template" },
        .{ "let y = /a+/", "no regular expressions", "contains" },
        .{ "let y = 1 & 2", "no bit operators", "&&" },
        .{ "let y = |x| x + 1", "do not use `|x|`", "x => ..." },
        .{ "git.log(limit=5)", "no named arguments", "({ limit: ... })" },
        .{ "let x = 1\nx!.a", "goes before a value", "??" },
        .{ "let y = .5", "cannot start with `.`", "0.5" },
        .{ "let y = 12345678901234567890", "64 bits", "string" },
        .{ "let y = 1e999", "too large", "" },
        .{ "let y = 5px", "is not a number", "" },
        .{ "let y = (1, 2)", "no tuples", "[a, b]" },
        .{ "let y = \"a", "not closed", "`...`" },
        .{ "let y = [1, 2", "this `[` is never closed", "" },
        .{ "fn f() {\n  return 1\n", "this `{` is never closed", "" },
        .{ "let y = [1 2]", "expected `,` or `]`", "" },
        .{ "```js\n1\n```", "code fence", "only the code" },
        .{ "let y = `a ${1:.2f}`", "expected `}`", "round(x, 2)" },
        // Names
        .{ "let y = None", "`None` is not defined", "null" },
        .{ "let y = True", "`True` is not defined", "true" },
        .{ "let y = undefined", "`undefined` is not defined", "null" },
        .{ "console.log(1)", "`console.log` is not defined", "use `log`" },
        .{ "let y = Object.keys({})", "`Object.keys` is not defined", "use `keys`" },
        .{ "let y = Math.floor(1.5)", "`Math.floor` is not defined", "use `floor`" },
        .{ "let y = [1.5].map(Math.floor)", "`Math.floor` is not defined", "use `floor`" },
        .{ "let y = JSON.stringify(1)", "`JSON.stringify` is not defined", "use `to_json`" },
        .{ "let y = json.dumps(1)", "`json.dumps` is not defined", "use `to_json`" },
        .{ "let y = Promise.all([])", "`Promise.all` is not defined", "xs.map" },
        .{ "let y = parseInt('1')", "`parseInt` is not defined", "use `num`" },
        .{ "let y = [1].includes(1)", "no function `includes`", "use `contains`" },
        .{ "let y = 'a'.toUpperCase()", "no function `toUpperCase`", "use `upper`" },
        .{ "let y = [1].some(x => x > 0)", "no function `some`", "use `any`" },
        .{ "let y = 'a'.length()", "no function `length`", "use `len`" },
        .{ "let r = {}\nr.run(1)", "no function `run`", "(x.run)(...)" },
        .{ "fn twice(x) { x * 2 }\nlet y = (1).twice()", "`twice` is a variable", "twice(x)" },
        .{ "let total = 1\nlet y = totl", "`totl` is not defined", "did you mean `total`?" },
        .{ "let y = lenn([])", "`lenn` is not defined", "did you mean `len`? len(x)" },
        .{ "let y = gti.log()", "`gti` is not defined", "did you mean `git.log`? git.log(" },
        .{ "prnt(1)", "`prnt` is not defined", "use `log`" },
        .{ "let y = [1].lenght()", "no function `lenght`", "use `len`" },
        .{ "xs.map(x => x)", "`xs` is not defined", "let xs = ...`; tools are called as" },
        .{ "let s = 'it's'", "already ended", "other kind" },
        .{ "let x = try git.log()", "`try` is a statement", "x = ..." },
        .{ "let x = 1 }\n}", "closes nothing", "remove it" },
        .{ "let y = search({ query: 'a' })", "`search` is not defined", "web.search({ query: string" },
        .{ "let y = git", "is a namespace of tools", "git.log(" },
        .{ "let y = git.log", "must be called", "x => git.log({ ... })" },
        .{ "x = 1", "`x` is not declared", "let x = ..." },
        .{ "let count = 1\ncuont = 2", "`cuont` is not declared", "did you mean `count`?" },
        .{ "let a = 1\nlet a = 2", "already declared on line 1", "without `let`" },
        .{ "const a = 1\na = 2", "is a `const`", "let a = ..." },
        .{ "if true { let y = 1 }\ny", "only inside the block on line 1", "let y = null" },
        .{ "let y = y + 1", "before its declaration", "itself" },
        .{ "log(z)\nlet z = 1", "before its declaration on line 2", "move" },
        .{ "let sum = 1\nlet y = sum([1])", "hides the builtin", "rename" },
        .{ "let sum = [1].sum()\nlet y = sum([1])", "hides the builtin", "rename" },
        .{ "type(1) == 'array'", "never returns \"array\"", "\"list\"" },
        // Arguments
        .{ "let y = len()", "takes 1 argument, got 0", "len(x)" },
        .{ "let y = 'a'.slice()", "takes 2 or 3 arguments, got 1, counting", "slice(" },
        .{ "let y = [1].sort((a, b) => a - b)", "takes 1 argument, got 2", "sort_by(xs" },
        .{ "let y = [1].reduce((a, b) => a + b)", "takes 3 arguments, got 2", "start" },
        .{ "let y = map(x => x, [1])", "takes the list first", "map(list" },
        .{ "let y = [1].sort_by('size')", "needs a function", "x => x.size" },
        .{ "let y = ', '.join(['a'])", "takes the list first", "xs.join(" },
        .{ "fn add(a, b) { a + b }\nadd(1)", "takes 2 arguments, got 1", "line 1 as `add(a, b)`" },
        .{ "git.show('abc')", "takes one record", "git.show({ sha: string })" },
        .{ "git.show()", "missing required field `sha: string`", "git.show(" },
        .{ "git.show({ sah: 'a' })", "no field `sah`; did you mean `sha`?", "git.show(" },
        .{ "git.log({ limit: 500 })", "between 1 and 100, got 500", "git.log(" },
        .{ "git.log({ limit: -1 })", "between 1 and 100, got -1", "git.log(" },
        .{ "git.log({ order: 'newst' })", "did you mean \"newest\"?", "git.log(" },
        .{ "web.search({ query: 'a', tags: ['x', 1] })", "`args.tags[1]` must be string", "" },
        .{ "web.search({ query: 'a', options: { deep: 1 } })", "`args.options.deep` must be bool", "" },
        .{ "web.search({ query: [1] })", "`args.query` must be string, got list", "" },
        .{ "let git = {}\ngit.shwo()", "hides the tools", "rename" },
        // Bytes that are no script
        .{ "let a = 1\n\xff", "not valid UTF-8", "" },
        .{ "a\x00", "control character", "" },
        .{ "let s = \u{201c}hi\u{201d}", "typographic quotes", "plain" },
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var failures: usize = 0;
    for (cases) |case| {
        _ = arena.reset(.retain_capacity);
        const failed: Diagnostic = switch (try compile(arena.allocator(), case[0], &test_signatures)) {
            .module => .{ .message = "(accepted)" },
            .failed => |diagnostic| diagnostic,
        };
        const hint = failed.hint orelse "";
        if (std.mem.find(u8, failed.message, case[1]) != null and std.mem.find(u8, hint, case[2]) != null) continue;
        failures += 1;
        std.debug.print("\n{s}\n  wanted: {s} / {s}\n  got:    {s} / {s}\n", .{ case[0], case[1], case[2], failed.message, hint });
    }
    try std.testing.expectEqual(0, failures);
}

test "programs that must compile" {
    const cases = [_][]const u8{
        "let keys = keys({ a: 1 })\nkeys",
        "let rs = [{}]\nlet keys = rs.map(r => keys(r))\nkeys",
        "fn f(r) { return keys(r) }\nlet keys = f({})",
        "let fact = n => n <= 1 ? 1 : n * fact(n - 1)\nfact(3)",
        "fn a() { return b() }\nfn b() { return c }\nlet c = 1\na()",
        "let git = git.log()\ngit.len()",
        "for _, x in [1] { }\n[1].map((_, i) => i)",
        "let x = 1\n{ let x = x + 1 }",
        "fn f(a) { let a = a ?? 1; return a }",
        "let match = 1\nif match == 1 { }",
        "xs?.a ?? 1\nlet y = 2"[11..],
        "web.search({ query: `a ${1}`, options: null })",
        "let tags = ['a']\nweb.search({ query: str(1), tags })",
        "return -9223372036854775808",
        "fn f(x) { x * 2 + 1 < 3 }\nf(1)",
        "let total = 0 // 5 items\nlet x = 1 // one",
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case});
        try expectMessage(case, "");
    }
}

fn expectCode(source: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const result = try compile(arena.allocator(), source, &test_signatures);
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    try bytecode.disassemble(&result.module, &out.writer);
    try std.testing.expectEqualStrings(expected, out.written());
}

test "program shape" {
    try expectCode("let x = 1\nif x > 0 { x = 2 }\nx ?? 3",
        \\fn 0 main params=0 locals=1 captures=0
        \\  0 push_int 1
        \\  1 set_local 0
        \\  2 get_local 0
        \\  3 push_int 0
        \\  4 gt 0
        \\  5 jump_if_false 8
        \\  6 push_int 2
        \\  7 set_local 0
        \\  8 get_local 0
        \\  9 jump_not_null 11
        \\  10 push_int 3
        \\  11 ret 0
        \\
    );
    // A shared variable lives in a cell; the loop variable needs no copy.
    try expectCode("let n = 0\nlet f = () => n\nfor x in [1] { n += x }",
        \\fn 0 main params=0 locals=6 captures=0
        \\  0 new_cell 0
        \\  1 push_int 0
        \\  2 set_cell 0
        \\  3 closure 1
        \\  4 set_local 1
        \\  5 push_int 1
        \\  6 make_list 1
        \\  7 set_local 2
        \\  8 push_int 0
        \\  9 set_local 3
        \\  10 iter_next 65538
        \\  11 jump_if_false 17
        \\  12 get_cell 0
        \\  13 get_local 5
        \\  14 add 0
        \\  15 set_cell 0
        \\  16 jump 10
        \\  17 push_null 0
        \\  18 ret 0
        \\fn 1 f params=0 locals=0 captures=1
        \\  0 get_capture 0
        \\  1 ret 0
        \\
    );
    try expectCode("try { git.show({ sha: 'a' }) } catch e { e }",
        \\fn 0 main params=0 locals=1 captures=0
        \\  0 push_const 0
        \\  1 push_const 1
        \\  2 make_record 1
        \\  3 call_capability 0
        \\  4 pop 0
        \\  5 jump 9
        \\  6 set_local 0
        \\  7 get_local 0
        \\  8 pop 0
        \\  9 push_null 0
        \\  10 ret 0
        \\  catch 0..5 -> 6 depth=0
        \\
    );
}

/// `head`, then `part` as often as it fits, then `tail`.
fn repeated(arena: Allocator, head: []const u8, part: []const u8, tail: []const u8) ![]const u8 {
    const count = (lexer.MAX_SOURCE - head.len - tail.len) / part.len;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, head);
    for (0..count) |_| try out.appendSlice(arena, part);
    try out.appendSlice(arena, tail);
    return out.items;
}

/// Compiles without a panic. A program or a message are both fine.
fn survive(source: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    switch (try compile(arena.allocator(), source, &test_signatures)) {
        .module => {},
        .failed => |failed| {
            errdefer std.debug.print("{s}\n", .{source[0..@min(80, source.len)]});
            try std.testing.expect(!std.mem.eql(u8, failed.code, "InternalError"));
            try std.testing.expect(failed.start <= failed.end and failed.end <= source.len);
            try std.testing.expect(failed.message.len != 0 and failed.message.len < 4096);
        },
    }
}

test "hostile scripts" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const patterns = [_][3][]const u8{
        .{ "", "(", "" },
        .{ "", "[", "" },
        .{ "", "{", "" },
        .{ "", "{a:", "" },
        .{ "", "-", "1" },
        .{ "", "!", "a" },
        .{ "", "not ", "a" },
        .{ "", "`${", "" },
        .{ "", "x=>", "1" },
        .{ "", "fn(){", "" },
        .{ "", "if a {", "" },
        .{ "", "match(", "" },
        .{ "1", "+1", "" },
        .{ "1", " ?? 1", "" },
        .{ "true", "&&true", "" },
        .{ "let a = {}\na", ".a", "" },
        .{ "let a = {}\na", "?.a", "" },
        .{ "let a = {}\na", "(1)", "" },
        .{ "let a = {}\na", "[1]", "" },
        .{ "let a = {}\na", ".map(a)", "" },
        .{ "let a = {}\na", "?.len()", "" },
        .{ "true?1:", "true?1:", "1" },
        .{ "if true {}", " else if true {}", "" },
        .{ "", "try{return 0}catch{}\n", "" },
        .{ "", "try{log(1)}catch{}\n", "" },
        .{ "", "fn(){return 0}\n", "" },
        .{ "", "{let a=1}\n", "" },
        .{ "[", "1,", "]" },
        .{ "let r={", "a:1,", "}" },
        .{ "`", "${1}", "`" },
        .{ "f(", "a,", ")" },
        .{ "", "a;", "" },
        .{ "", "let a=1;", "" },
        .{ "", "git.log();", "" },
        .{ "", "\\", "" },
        .{ "'", "\\n", "'" },
        .{ "", "a", "" },
        .{ "", "9", "" },
        .{ "", "\xff", "" },
        .{ "", "/*", "" },
        .{ "", "\n", "x" },
        .{ "git.", "a", "()" },
        .{ "let ", "a", " = 1; aa" },
        .{ "while true { ", "while true {} ", "break }" },
    };
    for (patterns) |pattern| try survive(try repeated(a, pattern[0], pattern[1], pattern[2]));

    // Many different names.
    inline for (.{
        "let v{0d} = {0d}\n",
        "fn f{0d}() {{ return f{0d}() }}\n",
        "for a{0d}, b{0d} in [] {{}}\n",
        "x{d};",
    }) |format| {
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (out.items.len < lexer.MAX_SOURCE - 64) : (i += 1) try out.print(a, format, .{i});
        try survive(out.items);
    }
}

test "random scripts" {
    const words = [_][]const u8{
        "let ",        "const ",          "fn ",    "if ",          "else ",      "while ",       "for ", "in ", "break", "continue", "return ", "try ", "catch ", "x",
        "y",           "f",               "git",    ".log",         "(",          ")",            "[",    "]",   "{",     "}",        ",",       ";",    ":",      "\n",
        "=",           "==",              "=>",     "+",            "-",          "&&",           "??",   "?.",  "?",     "..",       "1",       "2.5",  "'a'",    "`a ${",
        "}`",          ".map",            "null",   "true",         "!",          "+=",           " ",    "len", ".a",    "x => ",    "{ a: ",   "\xc3", "not ",   "map",
        "let x = 1\n", "for x in [1] { ", "try { ", "} catch e { ", "fn f(x) { ", "return x }\n",
    };
    var random: std.Random.DefaultPrng = .init(1);
    var buffer: [512]u8 = undefined;
    for (0..20_000) |_| {
        var out: std.Io.Writer = .fixed(&buffer);
        for (0..random.random().uintLessThan(usize, 40)) |_| {
            out.writeAll(words[random.random().uintLessThan(usize, words.len)]) catch break;
        }
        try survive(out.buffered());
    }
}
