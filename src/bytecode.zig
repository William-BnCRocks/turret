//! The instruction set, the program format, and the verifier.
//!
//! Every instruction is one 32-bit word, so every index into the code is an
//! instruction boundary. `verify` proves that no jump, slot, constant or stack
//! access of a program is out of range. The virtual machine runs only verified
//! programs, and checks the types of values itself.
//!
//! A call frame is a window of the value stack. The slot below the window
//! holds the function being run. The window starts with the parameters, then
//! the other locals, then the operands.
//!
//! A variable that an inner function uses lives in a heap cell, and its slot
//! holds a reference to the cell.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Builtin = @import("builtins.zig").Builtin;

/// Raised whenever compiled code changes meaning. Snapshots record it.
pub const ISA_VERSION = 1;

pub const Op = enum(u8) {
    push_null,
    push_true,
    push_false,
    /// a: signed 24-bit integer.
    push_int,
    /// a: constant.
    push_const,
    /// a: function without captures.
    push_fn,
    /// a: function. Captures cells from the running frame.
    closure,
    pop,

    /// a: slot. Fails if the slot was not assigned yet.
    get_local,
    /// a: slot. Pops the value.
    set_local,
    /// a: slot. Puts a new, unassigned cell into the slot.
    new_cell,
    /// a: slot that holds a cell. Fails if the cell was not assigned yet.
    get_cell,
    /// a: slot that holds a cell. Pops the value.
    set_cell,
    /// a: capture of the running function.
    get_capture,
    /// a: capture of the running function. Pops the value.
    set_capture,

    /// left right -> result
    add,
    sub,
    mul,
    div,
    rem,
    eq,
    ne,
    lt,
    le,
    gt,
    ge,
    /// value -> result
    neg,
    not,

    /// a: target.
    jump,
    /// a: target. Pops a bool.
    jump_if_false,
    /// a: target. `&&`: jumps on false and keeps it, otherwise pops it.
    jump_and,
    /// a: target. `||`: jumps on true and keeps it, otherwise pops it.
    jump_or,
    /// a: target. `??`: jumps on a value other than null and keeps it,
    /// otherwise pops the null.
    jump_not_null,
    /// Fails unless the value is a bool. Follows the right side of `&&` and `||`.
    /// value -> value
    check_bool,

    /// a: item count. items... -> list
    make_list,
    /// a: field count. (key value)... -> record. Keys are strings.
    make_record,
    /// a: part count. parts... -> string
    concat,
    /// object key -> value
    get_index,
    /// Like `get_index`, but null if the object is null or has no such item.
    get_index_opt,
    /// object key value -> (nothing)
    set_index,
    /// a: string constant. object -> value. A missing field is an error.
    get_field,
    /// a: string constant. object -> value, or null if the object is null or
    /// has no such field.
    get_field_opt,
    /// a: string constant. object value -> (nothing)
    set_field,

    /// a: slot, plus `SINGLE`. Slots: iterable, cursor (starts at 0), key,
    /// value. Pushes whether there was another item. With `SINGLE`, the value
    /// slot gets the key when the iterable is a record.
    iter_next,
    /// a: slot, plus `INCLUSIVE`. Slots: next number, end, value. Pushes
    /// whether there was another number.
    range_next,

    /// a: argument count. function args... -> result
    call,
    /// Like `call`, but drops arguments the function does not take.
    call_flex,
    /// a: builtin, plus the argument count << 8. args... -> result
    call_builtin,
    /// a: entry of `Module.capabilities`. args -> result. Leaves the virtual
    /// machine; the host resumes it with the result.
    call_capability,
    /// result -> (leaves the function)
    ret,
};

/// Flag in the operand of `iter_next`.
pub const SINGLE: u24 = 1 << 16;
/// Flag in the operand of `range_next`.
pub const INCLUSIVE: u24 = 1 << 16;

pub const Instruction = struct {
    op: Op,
    a: u24 = 0,

    pub fn signed(i: Instruction) i64 {
        return @as(i24, @bitCast(i.a));
    }

    pub fn fromWord(word: u32) ?Instruction {
        const op = std.enums.fromInt(Op, @as(u8, @truncate(word))) orelse return null;
        return .{ .op = op, .a = @intCast(word >> 8) };
    }
};

pub const Constant = union(enum) { int: i64, float: f64, string: []const u8 };

/// Where `closure` finds a cell: in a slot of the running frame, or among the
/// captures of the running function.
pub const Capture = union(enum) { slot: u16, capture: u16 };

/// An error raised by an instruction in `start..end` continues at `target`
/// with the locals kept, `depth` operands kept, and the error record pushed.
/// Inner handlers come first.
pub const Handler = struct { start: u32, end: u32, target: u32, depth: u16 };

pub const Function = struct {
    name: []const u8,
    params: u8 = 0,
    /// Slots for parameters and other locals.
    locals: u16 = 0,
    captures: []const Capture = &.{},
    handlers: []const Handler = &.{},
    code: []const Instruction,
    /// Offset in the source for each instruction.
    positions: []const u32,
    /// Errors in library code are reported at the call that led to it.
    prelude: bool = false,

    /// Operand count before each instruction, or `UNREACHABLE`. Set by
    /// `verify`.
    depths: []const u16 = &.{},
    /// Largest operand count. Set by `verify`.
    max_depth: u16 = 0,

    pub const UNREACHABLE = std.math.maxInt(u16);
};

pub const Module = struct {
    source: []const u8 = "",
    /// The first function is the program itself.
    functions: []Function,
    constants: []const Constant = &.{},
    capabilities: []const CapabilityRef = &.{},

    pub const CapabilityRef = struct {
        name: []const u8,
        /// Index into the signatures the program was compiled against.
        index: u32,
    };
};

pub const Error = Allocator.Error || error{InvalidBytecode};

const MAX_OPERANDS = 4096;

/// Checks a program and fills in the operand depths. They are allocated from
/// `arena`, and so is scratch memory.
pub fn verify(arena: Allocator, module: *Module) Error!void {
    if (module.functions.len == 0) return error.InvalidBytecode;
    const main = module.functions[0];
    if (main.params != 0 or main.captures.len != 0) return error.InvalidBytecode;
    for (module.constants) |constant| switch (constant) {
        .int => {},
        .float => |f| if (!std.math.isFinite(f)) return error.InvalidBytecode,
        .string => |s| if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidBytecode,
    };
    for (module.functions) |*function| try verifyFunction(arena, module, function);
}

fn verifyFunction(arena: Allocator, module: *const Module, function: *Function) Error!void {
    const code = function.code;
    if (code.len == 0 or code.len > std.math.maxInt(u24)) return error.InvalidBytecode;
    if (function.positions.len != code.len) return error.InvalidBytecode;
    if (function.params > function.locals) return error.InvalidBytecode;
    for (function.handlers) |h| {
        if (h.start >= h.end or h.end > code.len or h.target >= code.len) return error.InvalidBytecode;
        if (h.depth >= MAX_OPERANDS) return error.InvalidBytecode;
    }

    const depths = try arena.alloc(u16, code.len);
    @memset(depths, Function.UNREACHABLE);
    var pending: std.ArrayList(u32) = .empty;
    var walk: Walk = .{ .arena = arena, .depths = depths, .pending = &pending };
    try walk.visit(0, 0);
    // A handler is reachable once an instruction it covers is.
    var progress = true;
    while (progress) {
        while (pending.pop()) |ip| try verifyInstruction(module, function, ip, &walk);
        progress = false;
        for (function.handlers) |h| {
            if (depths[h.target] != Function.UNREACHABLE) continue;
            const covered = for (depths[h.start..h.end]) |d| {
                if (d != Function.UNREACHABLE) break true;
            } else false;
            if (!covered) continue;
            try walk.visit(h.target, h.depth + 1);
            // At once, so that a row of handlers needs one round, not one each.
            while (pending.pop()) |ip| try verifyInstruction(module, function, ip, &walk);
            progress = true;
        }
    }
    for (function.handlers) |h| {
        var covered = false;
        for (depths[h.start..h.end]) |d| {
            if (d < h.depth) return error.InvalidBytecode;
            covered = covered or d != Function.UNREACHABLE;
        }
        if (covered and depths[h.target] != h.depth + 1) return error.InvalidBytecode;
    }
    function.depths = depths;
    function.max_depth = walk.max;
}

const Walk = struct {
    arena: Allocator,
    depths: []u16,
    pending: *std.ArrayList(u32),
    max: u16 = 0,

    fn visit(walk: *Walk, ip: usize, depth: usize) Error!void {
        if (ip >= walk.depths.len or depth > MAX_OPERANDS) return error.InvalidBytecode;
        walk.max = @max(walk.max, @as(u16, @intCast(depth)));
        if (walk.depths[ip] == Function.UNREACHABLE) {
            walk.depths[ip] = @intCast(depth);
            try walk.pending.append(walk.arena, @intCast(ip));
        } else if (walk.depths[ip] != depth) return error.InvalidBytecode;
    }
};

fn verifyInstruction(module: *const Module, function: *const Function, ip: u32, walk: *Walk) Error!void {
    const instruction = function.code[ip];
    const a: usize = instruction.a;
    const slot: usize = instruction.a & 0xFFFF;
    const flags = instruction.a >> 16;
    const depth: usize = walk.depths[ip];

    // Operands taken and left.
    const pop: usize, const push: usize = switch (instruction.op) {
        .push_null, .push_true, .push_false, .push_int, .push_const, .push_fn, .closure => .{ 0, 1 },
        .get_local, .get_cell, .get_capture => .{ 0, 1 },
        .new_cell => .{ 0, 0 },
        .pop, .set_local, .set_cell, .set_capture, .jump_if_false => .{ 1, 0 },
        .add, .sub, .mul, .div, .rem, .eq, .ne, .lt, .le, .gt, .ge => .{ 2, 1 },
        .neg, .not, .check_bool => .{ 1, 1 },
        .jump => .{ 0, 0 },
        .jump_and, .jump_or, .jump_not_null => .{ 1, 0 },
        .make_list, .concat => .{ a, 1 },
        .make_record => .{ 2 * a, 1 },
        .get_index, .get_index_opt => .{ 2, 1 },
        .set_index => .{ 3, 0 },
        .get_field, .get_field_opt => .{ 1, 1 },
        .set_field => .{ 2, 0 },
        .iter_next, .range_next => .{ 0, 1 },
        .call, .call_flex => .{ a + 1, 1 },
        .call_builtin => .{ a >> 8, 1 },
        .call_capability => .{ 1, 1 },
        .ret => .{ 1, 0 },
    };
    if (depth < pop) return error.InvalidBytecode;

    const valid = switch (instruction.op) {
        .push_const => a < module.constants.len,
        .get_field, .get_field_opt, .set_field => a < module.constants.len and module.constants[a] == .string,
        .push_fn => a < module.functions.len and module.functions[a].captures.len == 0,
        .closure => valid: {
            if (a >= module.functions.len) break :valid false;
            for (module.functions[a].captures) |capture| switch (capture) {
                .slot => |s| if (s >= function.locals) break :valid false,
                .capture => |c| if (c >= function.captures.len) break :valid false,
            };
            break :valid true;
        },
        .get_local, .set_local, .new_cell, .get_cell, .set_cell => a < function.locals,
        .get_capture, .set_capture => a < function.captures.len,
        .iter_next => slot + 4 <= function.locals and flags <= 1,
        .range_next => slot + 3 <= function.locals and flags <= 1,
        .call, .call_flex => a <= std.math.maxInt(u8),
        .call_builtin => valid: {
            const builtin = std.enums.fromInt(Builtin, @as(u8, @truncate(a))) orelse break :valid false;
            const info = builtin.info();
            break :valid a >> 8 >= info.min and a >> 8 <= info.max;
        },
        .call_capability => a < module.capabilities.len,
        else => true,
    };
    if (!valid) return error.InvalidBytecode;

    // `set_field` needs one more operand for the name while it runs.
    if (instruction.op == .set_field) walk.max = @max(walk.max, @as(u16, @intCast(depth + 1)));
    const after = depth - pop + push;
    switch (instruction.op) {
        .ret => return,
        .jump => return walk.visit(a, after),
        .jump_if_false => try walk.visit(a, after),
        .jump_and, .jump_or, .jump_not_null => try walk.visit(a, depth),
        else => {},
    }
    try walk.visit(ip + 1, after);
}

/// Prints a program, one instruction per line. For tests and debugging.
pub fn disassemble(module: *const Module, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    for (module.functions, 0..) |function, i| {
        try writer.print("fn {d} {s} params={d} locals={d} captures={d}\n", .{
            i, function.name, function.params, function.locals, function.captures.len,
        });
        for (function.code, 0..) |instruction, ip| {
            try writer.print("  {d} {s} {d}\n", .{ ip, @tagName(instruction.op), instruction.signed() });
        }
        for (function.handlers) |h| {
            try writer.print("  catch {d}..{d} -> {d} depth={d}\n", .{ h.start, h.end, h.target, h.depth });
        }
    }
}

fn verifyCode(arena: Allocator, locals: u16, code: []const Instruction) Error!Function {
    const positions = try arena.alloc(u32, code.len);
    @memset(positions, 0);
    var functions = [_]Function{.{ .name = "main", .locals = locals, .code = code, .positions = positions }};
    var module: Module = .{ .functions = &functions, .constants = &.{.{ .int = 1 }} };
    try verify(arena, &module);
    return functions[0];
}

test verify {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try verifyCode(a, 1, &.{
        .{ .op = .push_int, .a = 5 },
        .{ .op = .set_local },
        .{ .op = .get_local },
        .{ .op = .jump_not_null, .a = 5 },
        .{ .op = .push_const },
        .{ .op = .ret },
    });
    try std.testing.expectEqual(1, good.max_depth);
    try std.testing.expectEqualSlices(u16, &.{ 0, 1, 0, 1, 0, 1 }, good.depths);

    const bad = [_][]const Instruction{
        &.{},
        &.{.{ .op = .ret }}, // underflow
        &.{.{ .op = .push_null }}, // runs off the end
        &.{.{ .op = .jump, .a = 9 }},
        &.{ .{ .op = .get_local, .a = 1 }, .{ .op = .ret } },
        &.{ .{ .op = .push_const, .a = 1 }, .{ .op = .ret } },
        &.{ .{ .op = .push_null }, .{ .op = .get_field }, .{ .op = .ret } }, // not a string
        &.{ .{ .op = .push_true }, .{ .op = .jump, .a = 0 } }, // depth grows
        &.{ .{ .op = .push_null }, .{ .op = .call_builtin, .a = 0xFF | 1 << 8 }, .{ .op = .ret } },
    };
    for (bad) |code| try std.testing.expectError(error.InvalidBytecode, verifyCode(a, 1, code));
}
