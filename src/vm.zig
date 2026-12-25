//! The virtual machine.
//!
//! It is a state machine without host callbacks: `run` works until the script
//! ends or wants a capability, and then returns. The host answers with `reply`
//! when it has the result, in the same process or, through a snapshot, in
//! another one. No instruction reaches a file, a socket, a clock or an
//! environment variable, because the machine has no way to ask for them.
//!
//! All memory is allocated by `init`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const bytecode = @import("bytecode.zig");
const host = @import("data.zig");
const library = @import("library.zig");
const value = @import("value.zig");
const Closest = @import("diagnostic.zig").Closest;
const Data = host.Data;
const Heap = value.Heap;
const Value = value.Value;
const clip = @import("types.zig").clip;
const wholeNumber = @import("types.zig").wholeNumber;

pub const Limits = struct {
    /// Roughly one per instruction. Work on long data costs more.
    gas: u64 = 1_000_000,
    /// Bytes of live script data. Twice this is allocated.
    memory: u32 = 4 << 20,
    /// Calls that are active at once.
    frames: u16 = 200,
    /// Values on the stack.
    stack: u32 = 16 * 1024,
};

pub const Error = error{ OutOfGas, OutOfMemory, CallStackOverflow, ScriptError };

/// `Raise` is a script error on its way to a `catch`.
pub const Fault = error{ OutOfGas, OutOfMemory, CallStackOverflow, Raise };

pub const Event = union(enum) {
    done: Data,
    call: Call,
};

pub const Call = struct {
    /// Index into the signatures the program was compiled against.
    capability: u32,
    args: Data,
};

pub const Failure = struct {
    code: []const u8 = "",
    message: []const u8 = "",
    /// Offset in the source.
    position: u32 = 0,
};

pub const Frame = struct {
    function: u32,
    /// Next instruction.
    ip: u32,
    /// Stack index of the first local.
    base: u32,
};

pub const Vm = struct {
    gpa: Allocator,
    module: *const bytecode.Module,
    limits: Limits,
    memory: []u64,
    heap: Heap,
    stack: []Value,
    sp: u32 = 0,
    frames: []Frame,
    depth: u32 = 0,
    gas: u64,
    log: Value = .none,
    /// The entry of `Module.capabilities` whose result is awaited.
    pending: ?u32 = null,
    /// Set after any error. The texts live in the machine.
    failure: Failure = .{},
    code_buffer: [64]u8 = undefined,
    message_buffer: [1024]u8 = undefined,

    /// `module` must be verified, and outlive the machine.
    pub fn init(gpa: Allocator, module: *const bytecode.Module, limits: Limits) error{OutOfMemory}!Vm {
        var vm = try initEmpty(gpa, module, limits);
        errdefer vm.deinit();
        const main = module.functions[0];
        vm.stack[0] = .{ .tag = .function, .bits = 0 };
        if (vm.stack.len < 1 + @as(usize, main.locals) + main.max_depth) return error.OutOfMemory;
        @memset(vm.stack[1..][0..main.locals], .none);
        vm.frames[0] = .{ .function = 0, .ip = 0, .base = 1 };
        vm.depth = 1;
        vm.sp = 1 + main.locals;
        vm.log = try vm.heap.newList(.list, 0);
        return vm;
    }

    /// A machine without any frame, for `snapshot` to fill in.
    pub fn initEmpty(gpa: Allocator, module: *const bytecode.Module, limits: Limits) error{OutOfMemory}!Vm {
        const area = @max(limits.memory / 8, 16);
        const memory = try gpa.alloc(u64, 2 * @as(usize, area));
        errdefer gpa.free(memory);
        const stack = try gpa.alloc(Value, @max(limits.stack, 2));
        errdefer gpa.free(stack);
        const frames = try gpa.alloc(Frame, @max(limits.frames, 1));
        return .{
            .gpa = gpa,
            .module = module,
            .limits = limits,
            .memory = memory,
            .heap = .{ .words = memory[0..area], .spare = memory[area..], .constants = module.constants },
            .stack = stack,
            .frames = frames,
            .gas = limits.gas,
        };
    }

    pub fn deinit(vm: *Vm) void {
        vm.gpa.free(vm.memory);
        vm.gpa.free(vm.stack);
        vm.gpa.free(vm.frames);
        vm.* = undefined;
    }

    /// Runs until the script ends or calls a capability. The event is
    /// allocated from `arena`.
    pub fn run(vm: *Vm, arena: Allocator) Error!Event {
        if (vm.depth == 0 or vm.pending != null) {
            vm.failure = .{ .code = "InvalidState", .message = "the script is not ready to run" };
            return error.ScriptError;
        }
        while (true) {
            if (vm.execute(arena)) |event| {
                if (event == .done) vm.depth = 0;
                return event;
            } else |fault| try vm.handle(fault);
        }
    }

    /// Gives the script the result of the capability it called.
    pub fn reply(vm: *Vm, data: Data) Error!void {
        if (vm.pending == null) return vm.notWaiting();
        vm.pending = null;
        vm.stack[vm.sp - 1] = vm.fromData(data) catch |fault| return vm.handle(fault);
    }

    /// Makes the capability call fail. The script can catch the error.
    pub fn replyError(vm: *Vm, code: []const u8, message: []const u8) Error!void {
        if (vm.pending == null) return vm.notWaiting();
        vm.pending = null;
        const text = if (std.unicode.utf8ValidateSlice(message)) message else "the tool failed with a message that is not UTF-8";
        const fault = vm.raise(if (std.unicode.utf8ValidateSlice(code)) code else "CapabilityError", "{s}", .{text});
        return vm.handle(fault);
    }

    fn notWaiting(vm: *Vm) Error {
        vm.failure = .{ .code = "InvalidState", .message = "the script is not waiting for a result" };
        return error.ScriptError;
    }

    /// The lines the script logged so far.
    pub fn logs(vm: *const Vm, arena: Allocator) error{OutOfMemory}![]const []const u8 {
        if (vm.log.tag != .list) return &.{};
        const lines = try arena.alloc([]const u8, vm.heap.count(vm.log));
        for (lines, 0..) |*line, i| line.* = try arena.dupe(u8, vm.heap.string(vm.heap.item(vm.log, @intCast(i))));
        return lines;
    }

    // Faults

    /// Records an error for the script. Returns the fault to pass on.
    pub fn raise(vm: *Vm, code: []const u8, comptime fmt: []const u8, args: anytype) error{Raise} {
        vm.fail(code, fmt, args);
        return error.Raise;
    }

    fn fail(vm: *Vm, code: []const u8, comptime fmt: []const u8, args: anytype) void {
        var writer: Writer = .fixed(&vm.message_buffer);
        writer.print(fmt, args) catch {};
        var message = writer.buffered();
        // A cut message must not end inside a character.
        while (!std.unicode.utf8ValidateSlice(message)) message.len -= 1;
        var kept = @min(code.len, vm.code_buffer.len);
        while (!std.unicode.utf8ValidateSlice(code[0..kept])) kept -= 1;
        @memcpy(vm.code_buffer[0..kept], code[0..kept]);
        vm.failure = .{ .code = vm.code_buffer[0..kept], .message = message, .position = vm.position() };
    }

    /// Where the script itself is, even if library code is running.
    fn position(vm: *const Vm) u32 {
        var i = vm.depth;
        while (i > 0) {
            i -= 1;
            const frame = vm.frames[i];
            const function = vm.module.functions[frame.function];
            if (!function.prelude) return function.positions[frame.ip -| 1];
        }
        return 0;
    }

    /// Continues at the closest `catch`, or ends the script.
    fn handle(vm: *Vm, fault: Fault) Error!void {
        switch (fault) {
            error.Raise => {},
            error.OutOfGas => {
                vm.fail("OutOfGas", "the script used its {d} units of gas; do less work, or raise the gas limit", .{vm.limits.gas});
                return vm.stop(error.OutOfGas);
            },
            error.OutOfMemory => {
                vm.fail("OutOfMemory", "the script needs more than its {d} bytes of memory; keep less data at once", .{vm.limits.memory});
                return vm.stop(error.OutOfMemory);
            },
            error.CallStackOverflow => {
                vm.fail("CallStackOverflow", "calls are nested deeper than {d}; use a loop, or check that the recursion ends", .{vm.depth});
                return vm.stop(error.CallStackOverflow);
            },
        }
        var i = vm.depth;
        while (i > 0) {
            i -= 1;
            const frame = &vm.frames[i];
            const function = &vm.module.functions[frame.function];
            vm.charge(function.handlers.len / 16) catch |e| return vm.handle(e);
            for (function.handlers) |h| {
                if (frame.ip <= h.start or frame.ip > h.end) continue;
                vm.depth = i + 1;
                vm.sp = frame.base + function.locals + h.depth;
                frame.ip = h.target;
                const record = vm.errorRecord() catch |e| return vm.handle(e);
                vm.push(record);
                return;
            }
        }
        return vm.stop(error.ScriptError);
    }

    fn stop(vm: *Vm, err: Error) Error {
        vm.depth = 0;
        return err;
    }

    fn errorRecord(vm: *Vm) Fault!Value {
        const code = vm.failure.code;
        const message = vm.failure.message;
        // Finding the line reads the source up to there.
        const before = vm.module.source[0..@min(vm.failure.position, vm.module.source.len)];
        try vm.charge(before.len / 1024);
        const line = 1 + std.mem.countScalar(u8, before, '\n');
        try vm.reserve(Heap.listWords(6) + Heap.stringWords(code.len) + Heap.stringWords(message.len));
        const record = try vm.heap.newList(.record, 3);
        vm.heap.appendField(record, .fromStatic("code"), try vm.heap.copyString(code));
        vm.heap.appendField(record, .fromStatic("message"), try vm.heap.copyString(message));
        vm.heap.appendField(record, .fromStatic("line"), .fromInt(@intCast(line)));
        return record;
    }

    // Resources

    pub fn charge(vm: *Vm, amount: u64) error{OutOfGas}!void {
        if (vm.gas < amount) {
            vm.gas = 0;
            return error.OutOfGas;
        }
        vm.gas -= amount;
    }

    /// Makes sure that `words` can be allocated. This is the only place that
    /// collects, so values held outside the stack are stale afterwards.
    pub fn reserve(vm: *Vm, words: u64) Fault!void {
        try vm.charge(words / 8);
        if (vm.heap.fits(words)) return;
        if (words > vm.heap.words.len) return error.OutOfMemory;
        vm.compact();
        vm.heap.logical = vm.heap.top;
        try vm.charge(vm.heap.top / 4);
        if (!vm.heap.fits(words)) return error.OutOfMemory;
    }

    /// Drops unreachable data. Has no effect that a script can observe.
    pub fn compact(vm: *Vm) void {
        vm.heap.compact(&.{ vm.stack[0..vm.sp], (&vm.log)[0..1] });
    }

    pub fn push(vm: *Vm, v: Value) void {
        vm.stack[vm.sp] = v;
        vm.sp += 1;
    }

    fn pop(vm: *Vm) Value {
        vm.sp -= 1;
        return vm.stack[vm.sp];
    }

    fn popBool(vm: *Vm, what: []const u8) Fault!bool {
        const v = vm.stack[vm.sp - 1];
        try vm.expectBool(v, what);
        vm.sp -= 1;
        return v.boolean();
    }

    fn expectBool(vm: *Vm, v: Value, what: []const u8) Fault!void {
        if (v.tag == .bool) return;
        const hint = switch (v.tag) {
            .null => "; null is not false, compare with `x != null`",
            .int, .float => "; compare with `x != 0`",
            .string, .list, .record => "; check `len(x) > 0` or `x != null`",
            else => "",
        };
        return vm.raise("TypeError", "{s} must be true or false, got {s}{s}", .{ what, v.typeName(), hint });
    }

    // The interpreter

    fn execute(vm: *Vm, arena: Allocator) Fault!Event {
        var frame = &vm.frames[vm.depth - 1];
        var function = &vm.module.functions[frame.function];
        while (true) {
            const instruction = function.code[frame.ip];
            frame.ip += 1;
            if (vm.gas == 0) return error.OutOfGas;
            vm.gas -= 1;
            const a: u32 = instruction.a;
            const locals = vm.stack[frame.base..];
            switch (instruction.op) {
                .push_null => vm.push(.null),
                .push_true => vm.push(.fromBool(true)),
                .push_false => vm.push(.fromBool(false)),
                .push_int => vm.push(.fromInt(instruction.signed())),
                .push_const => vm.push(switch (vm.module.constants[a]) {
                    .int => |i| .fromInt(i),
                    .float => |f| .fromFloat(f),
                    .string => .{ .tag = .string, .bits = Value.CONSTANT | a },
                }),
                .push_fn => vm.push(.{ .tag = .function, .bits = a }),
                .closure => try vm.makeClosure(frame, a),
                .pop => vm.sp -= 1,

                .get_local => {
                    const v = locals[a];
                    if (v.tag == .unassigned or v.tag == .cell) return vm.raiseUnassigned();
                    vm.push(v);
                },
                .set_local => locals[a] = vm.pop(),
                .new_cell => {
                    try vm.reserve(Heap.CELL_WORDS);
                    locals[a] = try vm.heap.newCell();
                },
                .get_cell => {
                    if (locals[a].tag != .cell) return vm.raiseUnassigned();
                    const v = vm.heap.read(locals[a].ref() + 1);
                    if (v.tag == .unassigned) return vm.raiseUnassigned();
                    vm.push(v);
                },
                .set_cell => {
                    if (locals[a].tag != .cell) return vm.raiseUnassigned();
                    vm.heap.write(locals[a].ref() + 1, vm.pop());
                },
                .get_capture => {
                    const v = vm.heap.read(vm.captured(frame, a) + 1);
                    if (v.tag == .unassigned) return vm.raiseUnassigned();
                    vm.push(v);
                },
                .set_capture => vm.heap.write(vm.captured(frame, a) + 1, vm.pop()),

                .add, .sub, .mul, .div, .rem => |op| {
                    const left = vm.stack[vm.sp - 2];
                    const right = vm.stack[vm.sp - 1];
                    const result = if (op == .add and !(isNumber(left) and isNumber(right)))
                        try library.plus(vm)
                    else
                        try vm.arithmetic(op, left, right);
                    vm.sp -= 1;
                    vm.stack[vm.sp - 1] = result;
                },
                .eq, .ne => |op| {
                    const same = try vm.equal(vm.stack[vm.sp - 2], vm.stack[vm.sp - 1], 0);
                    vm.sp -= 1;
                    vm.stack[vm.sp - 1] = .fromBool(same == (op == .eq));
                },
                .lt, .le, .gt, .ge => |op| {
                    const order = try vm.compare(vm.stack[vm.sp - 2], vm.stack[vm.sp - 1]);
                    vm.sp -= 1;
                    vm.stack[vm.sp - 1] = .fromBool(switch (op) {
                        .lt => order == .lt,
                        .le => order != .gt,
                        .gt => order == .gt,
                        else => order != .lt,
                    });
                },
                .neg => {
                    const v = vm.stack[vm.sp - 1];
                    vm.stack[vm.sp - 1] = switch (v.tag) {
                        .int => .fromInt(std.math.negate(v.int()) catch return vm.raiseOverflow()),
                        .float => .fromFloat(-v.float()),
                        else => return vm.raise("TypeError", "`-` needs a number, got {s}", .{v.typeName()}),
                    };
                },
                .not => {
                    try vm.expectBool(vm.stack[vm.sp - 1], "the operand of `!`");
                    vm.stack[vm.sp - 1] = .fromBool(!vm.stack[vm.sp - 1].boolean());
                },

                .jump => frame.ip = a,
                .jump_if_false => if (!try vm.popBool("the condition")) {
                    frame.ip = a;
                },
                .jump_and => {
                    try vm.expectBool(vm.stack[vm.sp - 1], "the left side of `&&`");
                    if (vm.stack[vm.sp - 1].boolean()) vm.sp -= 1 else frame.ip = a;
                },
                .jump_or => {
                    const v = vm.stack[vm.sp - 1];
                    if (v.tag != .bool) {
                        return vm.raise("TypeError", "the left side of `||` must be true or false, got {s}; for a default value write `x ?? default`", .{v.typeName()});
                    }
                    if (v.boolean()) frame.ip = a else vm.sp -= 1;
                },
                .jump_not_null => if (vm.stack[vm.sp - 1].tag == .null) {
                    vm.sp -= 1;
                } else {
                    frame.ip = a;
                },
                .check_bool => try vm.expectBool(vm.stack[vm.sp - 1], "the right side of `&&` or `||`"),

                .make_list => {
                    try vm.reserve(Heap.listWords(a));
                    const list = try vm.heap.newList(.list, a);
                    vm.sp -= a;
                    for (vm.stack[vm.sp..][0..a]) |v| vm.heap.append(list, v);
                    vm.push(list);
                },
                .make_record => try vm.makeRecord(a),
                .concat => try library.concat(vm, a),
                .get_index, .get_index_opt => |op| {
                    const v = try vm.getIndex(vm.stack[vm.sp - 2], vm.stack[vm.sp - 1], op == .get_index_opt);
                    vm.sp -= 1;
                    vm.stack[vm.sp - 1] = v;
                },
                .set_index => {
                    try vm.setIndex();
                    vm.sp -= 3;
                },
                .get_field => vm.stack[vm.sp - 1] = try vm.getField(vm.stack[vm.sp - 1], a),
                .get_field_opt => {
                    const object = vm.stack[vm.sp - 1];
                    vm.stack[vm.sp - 1] = switch (object.tag) {
                        .null => .null,
                        .record => if (try vm.find(object, .{ .tag = .string, .bits = Value.CONSTANT | a })) |i| vm.heap.item(object, 2 * i + 1) else .null,
                        else => try vm.getField(object, a),
                    };
                },
                .set_field => {
                    const v = vm.stack[vm.sp - 1];
                    vm.stack[vm.sp - 1] = .{ .tag = .string, .bits = Value.CONSTANT | a };
                    vm.push(v);
                    try vm.setIndex();
                    vm.sp -= 3;
                },

                .iter_next => try vm.iterate(locals[a & 0xFFFF ..][0..4], a & bytecode.SINGLE != 0),
                .range_next => try vm.advance(locals[a & 0xFFFF ..][0..3], a & bytecode.INCLUSIVE != 0),

                .call, .call_flex => |op| {
                    try vm.enter(a, op == .call_flex);
                    frame = &vm.frames[vm.depth - 1];
                    function = &vm.module.functions[frame.function];
                },
                .call_builtin => {
                    const count = a >> 8;
                    const result = try library.call(vm, @fromBackingInt(@as(u8, @truncate(a))), vm.sp - count, count);
                    vm.sp -= count;
                    vm.push(result);
                },
                .call_capability => {
                    const args = try vm.toData(arena, vm.stack[vm.sp - 1]);
                    vm.stack[vm.sp - 1] = .null;
                    vm.pending = a;
                    return .{ .call = .{ .capability = vm.module.capabilities[a].index, .args = args } };
                },
                .ret => {
                    const result = vm.stack[vm.sp - 1];
                    if (vm.depth == 1) {
                        const data = try vm.toData(arena, result);
                        if (hasSecret(data)) return vm.raise("SecretEscape", "a script cannot return a secret handle; pass it to a capability that accepts one", .{});
                        return .{ .done = data };
                    }
                    vm.sp = frame.base - 1;
                    vm.push(result);
                    vm.depth -= 1;
                    frame = &vm.frames[vm.depth - 1];
                    function = &vm.module.functions[frame.function];
                },
            }
        }
    }

    fn raiseUnassigned(vm: *Vm) error{Raise} {
        return vm.raise("NameError", "this variable is used before its `let` has run", .{});
    }

    fn raiseOverflow(vm: *Vm) error{Raise} {
        return vm.raise("MathError", "the result does not fit into a 64-bit whole number", .{});
    }

    /// The cell behind a capture of the running function. The function is in
    /// the slot below the frame.
    fn captured(vm: *const Vm, frame: *const Frame, index: u32) u32 {
        return @intCast(vm.heap.words[vm.stack[frame.base - 1].ref() + 2 + index]);
    }

    fn makeClosure(vm: *Vm, frame: *const Frame, index: u32) Fault!void {
        const captures = vm.module.functions[index].captures;
        try vm.reserve(Heap.closureWords(captures.len));
        for (captures) |capture| switch (capture) {
            .slot => |slot| if (vm.stack[frame.base + slot].tag != .cell) return vm.raiseUnassigned(),
            .capture => {},
        };
        const closure = try vm.heap.newClosure(index, captures.len);
        for (captures, 0..) |capture, i| {
            vm.heap.words[closure.ref() + 2 + i] = switch (capture) {
                .slot => |slot| vm.stack[frame.base + slot].ref(),
                .capture => |c| vm.captured(frame, c),
            };
        }
        vm.push(closure);
    }

    fn enter(vm: *Vm, given: u32, flexible: bool) Fault!void {
        const callee = vm.stack[vm.sp - given - 1];
        const index: u32 = switch (callee.tag) {
            .function => @intCast(callee.bits),
            .closure => @intCast(vm.heap.words[callee.ref() + 1]),
            else => return vm.raise("TypeError", "only functions can be called, this is {s}", .{callee.typeName()}),
        };
        const function = &vm.module.functions[index];
        var count = given;
        if (flexible and count > function.params) {
            vm.sp -= count - function.params;
            count = function.params;
        }
        if (count != function.params) {
            return vm.raise("TypeError", "`{s}` takes {d} argument{s}, got {d}", .{ function.name, function.params, if (function.params == 1) "" else "s", count });
        }
        const base = vm.sp - count;
        if (vm.depth == vm.frames.len) return error.CallStackOverflow;
        if (@as(u64, base) + function.locals + function.max_depth > vm.stack.len) return error.CallStackOverflow;
        try vm.charge(function.locals / 8);
        @memset(vm.stack[vm.sp..][0 .. function.locals - count], .none);
        vm.sp = base + function.locals;
        vm.frames[vm.depth] = .{ .function = index, .ip = 0, .base = base };
        vm.depth += 1;
    }

    fn iterate(vm: *Vm, slots: *[4]Value, single: bool) Fault!void {
        const over = slots[0];
        if (over.tag != .list and over.tag != .record) {
            return vm.raise("TypeError", "`for` needs a list or a record, got {s}{s}", .{ over.typeName(), @as([]const u8, switch (over.tag) {
                .int, .float => "; write `for i in 0..n`",
                .string => "; write `for c in split(text, \"\")`",
                .null => "; write `for x in (xs ?? [])` if it may be missing",
                else => "",
            }) });
        }
        const cursor = slots[1];
        if (cursor.tag != .int or cursor.int() < 0) return vm.raiseUnassigned();
        if (cursor.int() >= vm.heap.count(over)) return vm.push(.fromBool(false));
        const i: u32 = @intCast(cursor.int());
        slots[1] = .fromInt(cursor.int() + 1);
        if (over.tag == .list) {
            slots[2] = cursor;
            slots[3] = vm.heap.item(over, i);
        } else {
            slots[2] = vm.heap.item(over, 2 * i);
            slots[3] = if (single) slots[2] else vm.heap.item(over, 2 * i + 1);
        }
        vm.push(.fromBool(true));
    }

    fn advance(vm: *Vm, slots: *[3]Value, inclusive: bool) Fault!void {
        const next = try vm.expectWhole(slots[0], "the start of a range");
        const end = try vm.expectWhole(slots[1], "the end of a range");
        const more = next < end or (inclusive and next == end);
        if (more) {
            slots[2] = .fromInt(next);
            if (next == std.math.maxInt(i64)) {
                // Nothing comes after the largest number, so empty the range.
                slots[0] = .fromInt(0);
                slots[1] = .fromInt(-1);
            } else slots[0] = .fromInt(next + 1);
        }
        vm.push(.fromBool(more));
    }

    pub fn expectWhole(vm: *Vm, v: Value, what: []const u8) Fault!i64 {
        switch (v.tag) {
            .int => return v.int(),
            .float => {
                if (wholeNumber(v.float())) |i| return i;
                return vm.raise("TypeError", "{s} must be a whole number, got {d}; use floor(x)", .{ what, v.float() });
            },
            else => return vm.raise("TypeError", "{s} must be a whole number, got {s}", .{ what, v.typeName() }),
        }
    }

    // Numbers, equality and order

    fn arithmetic(vm: *Vm, op: bytecode.Op, left: Value, right: Value) Fault!Value {
        if (left.tag == .int and right.tag == .int) {
            const x = left.int();
            const y = right.int();
            const result, const overflow = switch (op) {
                .add => @addWithOverflow(x, y),
                .sub => @subWithOverflow(x, y),
                .mul => @mulWithOverflow(x, y),
                else => {
                    if (y == 0) return vm.raise("MathError", "division by zero", .{});
                    if (op == .rem) return .fromInt(if (y == -1) 0 else @rem(x, y));
                    if (y == -1) return .fromInt(std.math.negate(x) catch return vm.raiseOverflow());
                    if (@rem(x, y) == 0) return .fromInt(@divExact(x, y));
                    return .fromFloat(@as(f64, @floatFromInt(x)) / @as(f64, @floatFromInt(y)));
                },
            };
            return if (overflow != 0) vm.raiseOverflow() else .fromInt(result);
        }
        if (!isNumber(left) or !isNumber(right)) {
            const sign = switch (op) {
                .add => "+",
                .sub => "-",
                .mul => "*",
                .div => "/",
                else => "%",
            };
            return vm.raise("TypeError", "`{s}` needs two numbers, got {s} and {s}", .{ sign, left.typeName(), right.typeName() });
        }
        const x = toFloat(left);
        const y = toFloat(right);
        // The remainder of a large number by a tiny one takes thousands of steps.
        if (op == .rem) try vm.charge(16);
        if (y == 0 and (op == .div or op == .rem)) return vm.raise("MathError", "division by zero", .{});
        return vm.number(switch (op) {
            .add => x + y,
            .sub => x - y,
            .mul => x * y,
            .div => x / y,
            else => @rem(x, y),
        });
    }

    /// Keeps infinities and NaN out of the script.
    pub fn number(vm: *Vm, f: f64) Fault!Value {
        if (!std.math.isFinite(f)) return vm.raise("MathError", "the result is too large, or not a number", .{});
        return .fromFloat(f);
    }

    /// Structural equality. Costs gas for each value looked at.
    pub fn equal(vm: *Vm, left: Value, right: Value, depth: u32) Fault!bool {
        if (left.tag == .secret or right.tag == .secret) {
            if (left.tag == .null or right.tag == .null) return false;
            return vm.raise("SecretEscape", "a secret handle cannot be compared", .{});
        }
        if (isNumber(left) and isNumber(right)) return compareNumbers(left, right) == .eq;
        if (left.tag != right.tag) return false;
        switch (left.tag) {
            .string => {
                if (left.bits == right.bits) return true;
                const x = vm.heap.string(left);
                const y = vm.heap.string(right);
                if (x.len != y.len) return false;
                try vm.charge(x.len / 64);
                return std.mem.eql(u8, x, y);
            },
            .list, .record => {},
            else => return left.bits == right.bits,
        }
        if (vm.heap.count(left) != vm.heap.count(right)) return false;
        if (depth > host.MAX_DEPTH) return vm.raiseTooDeep();
        for (0..vm.heap.count(left)) |index| {
            const i: u32 = @intCast(index);
            try vm.charge(1);
            if (left.tag == .list) {
                if (!try vm.equal(vm.heap.item(left, i), vm.heap.item(right, i), depth + 1)) return false;
            } else {
                const other = try vm.find(right, vm.heap.item(left, 2 * i)) orelse return false;
                if (!try vm.equal(vm.heap.item(left, 2 * i + 1), vm.heap.item(right, 2 * other + 1), depth + 1)) return false;
            }
        }
        return true;
    }

    /// Order of two numbers or two strings.
    pub fn compare(vm: *Vm, left: Value, right: Value) Fault!std.math.Order {
        if (isNumber(left) and isNumber(right)) return compareNumbers(left, right);
        if (left.tag == .secret or right.tag == .secret) return vm.raise("SecretEscape", "a secret handle cannot be compared", .{});
        if (left.tag != .string or right.tag != .string) {
            return vm.raise("TypeError", "only two numbers or two strings have an order, got {s} and {s}", .{ left.typeName(), right.typeName() });
        }
        const x = vm.heap.string(left);
        const y = vm.heap.string(right);
        try vm.charge(@min(x.len, y.len) / 64);
        return std.mem.order(u8, x, y);
    }

    pub fn raiseTooDeep(vm: *Vm) error{Raise} {
        return vm.raise("ValueError", "the value is nested deeper than {d} levels, or contains itself", .{host.MAX_DEPTH});
    }

    // Lists and records

    /// Index of a field, or null.
    pub fn find(vm: *Vm, record: Value, key: Value) Fault!?u32 {
        const n = vm.heap.count(record);
        try vm.charge(n / 16);
        const name = vm.heap.string(key);
        for (0..n) |index| {
            const i: u32 = @intCast(index);
            const k = vm.heap.item(record, 2 * i);
            if (k.bits == key.bits) return i;
            const other = vm.heap.string(k);
            if (other.len != name.len) continue;
            try vm.charge(name.len / 64);
            if (std.mem.eql(u8, other, name)) return i;
        }
        return null;
    }

    fn getField(vm: *Vm, object: Value, constant: u32) Fault!Value {
        const key: Value = .{ .tag = .string, .bits = Value.CONSTANT | constant };
        if (object.tag == .record) {
            const i = try vm.find(object, key) orelse return vm.raiseMissing(object, key);
            return vm.heap.item(object, 2 * i + 1);
        }
        const name = vm.heap.string(key);
        const shown = name[0..clip(name)];
        if (object.tag == .null) return vm.raise("TypeError", "cannot read `{s}` of null; use `?.{s}` if it may be missing", .{ shown, shown });
        const is_length = std.mem.eql(u8, name, "length") or std.mem.eql(u8, name, "size") or std.mem.eql(u8, name, "count");
        if (is_length and (object.tag == .list or object.tag == .string)) {
            return vm.raise("TypeError", "a {s} has no field `{s}`; use len(x)", .{ object.typeName(), shown });
        }
        return vm.raise("TypeError", "cannot read `{s}` of a {s}", .{ shown, object.typeName() });
    }

    fn raiseMissing(vm: *Vm, record: Value, key: Value) Fault {
        const name = vm.heap.string(key);
        var closest: Closest = .init(name);
        const n = @min(vm.heap.count(record), 64);
        for (0..n) |i| {
            const field = vm.heap.string(vm.heap.item(record, @intCast(2 * i)));
            // The search for a similar name compares each letter with each.
            try vm.charge(1 + @as(u64, @min(name.len, 48)) * @min(field.len, 48) / 16);
            closest.offer(field);
        }
        const shown = name[0..clip(name)];
        if (closest.name) |best| return vm.raise("KeyError", "the record has no field `{s}`; did you mean `{s}`?", .{ shown, best });
        var list_buffer: [200]u8 = undefined;
        var writer: Writer = .fixed(&list_buffer);
        for (0..n) |i| {
            const text = vm.heap.string(vm.heap.item(record, @intCast(2 * i)));
            if (writer.unusedCapacityLen() < text.len + 9) {
                writer.writeAll(", ...") catch {};
                break;
            }
            writer.print("{s}{s}", .{ if (i == 0) "" else ", ", text }) catch {};
        }
        if (n == 0) return vm.raise("KeyError", "the record has no field `{s}`; it is empty. If the field may be missing, write `x ?? default`", .{shown});
        return vm.raise("KeyError", "the record has no field `{s}`; it has: {s}. If the field may be missing, write `x ?? default`", .{ shown, writer.buffered() });
    }

    fn inRange(index: i64, n: usize) bool {
        return index >= 0 and index < n;
    }

    /// Checks an index of a list or string with `n` items.
    fn checkIndex(vm: *Vm, index: Value, n: usize) Fault!u32 {
        const i = try vm.expectWhole(index, "an index");
        if (inRange(i, n)) return @intCast(i);
        if (i < 0) return vm.raise("IndexError", "index {d} is negative; the last item is xs[len(xs) - 1]", .{i});
        return vm.raise("IndexError", "index {d} is out of range, the length is {d}", .{ i, n });
    }

    /// With `optional`, a missing item is null instead of an error.
    fn getIndex(vm: *Vm, object: Value, index: Value, optional: bool) Fault!Value {
        switch (object.tag) {
            .list => {
                const n = vm.heap.count(object);
                if (optional and !inRange(try vm.expectWhole(index, "an index"), n)) return .null;
                return vm.heap.item(object, try vm.checkIndex(index, n));
            },
            .record => {
                try vm.expectKey(index);
                const i = try vm.find(object, index) orelse {
                    if (optional) return .null;
                    // The key was computed, so a misspelling is unlikely.
                    const name = vm.heap.string(index);
                    return vm.raise("KeyError", "the record has no field `{s}`; write `r[key] ?? default` if it may be missing", .{name[0..clip(name)]});
                };
                return vm.heap.item(object, 2 * i + 1);
            },
            .string => {
                const n = try library.charCount(vm, object);
                if (optional and !inRange(try vm.expectWhole(index, "an index"), n)) return .null;
                const i = try vm.checkIndex(index, n);
                return library.substring(vm, vm.sp - 2, i, i + 1);
            },
            .null => return if (optional) .null else vm.raise("TypeError", "cannot index null; check `x != null` first", .{}),
            else => return vm.raise("TypeError", "cannot index a {s}", .{object.typeName()}),
        }
    }

    pub fn expectKey(vm: *Vm, key: Value) Fault!void {
        if (key.tag != .string) return vm.raise("TypeError", "a record key must be a string, got {s}{s}", .{
            key.typeName(), if (isNumber(key)) "; use str(x)" else "",
        });
    }

    /// The top of the stack holds the object, the key and the new value.
    fn setIndex(vm: *Vm) Fault!void {
        const at = vm.sp - 3;
        switch (vm.stack[at].tag) {
            .list => {
                const list = vm.stack[at];
                const n = vm.heap.count(list);
                const index = vm.stack[at + 1];
                if (index.tag == .int and index.int() == n) return vm.raise("IndexError", "index {d} is one past the end; use push(xs, value) to add an item", .{n});
                vm.heap.setItem(list, try vm.checkIndex(index, n), vm.stack[at + 2]);
            },
            .record => {
                try vm.expectKey(vm.stack[at + 1]);
                try vm.setField(at, at + 1, at + 2);
            },
            .string => return vm.raise("TypeError", "strings cannot be changed; build a new one", .{}),
            else => return vm.raise("TypeError", "cannot assign into {s}", .{vm.stack[at].typeName()}),
        }
    }

    /// Sets a field. The arguments are stack indexes, because this may
    /// collect.
    pub fn setField(vm: *Vm, record: u32, key: u32, new: u32) Fault!void {
        if (try vm.find(vm.stack[record], vm.stack[key])) |i| {
            return vm.heap.setItem(vm.stack[record], 2 * i + 1, vm.stack[new]);
        }
        try vm.makeRoom(record, 2);
        vm.heap.appendField(vm.stack[record], vm.stack[key], vm.stack[new]);
    }

    /// Makes room for one more item, or field of `width` 2.
    pub fn makeRoom(vm: *Vm, object: u32, width: u32) Fault!void {
        const used = width * vm.heap.count(vm.stack[object]);
        if (used + width <= vm.heap.room(vm.stack[object])) return;
        const capacity = @max(4, 2 * used);
        try vm.reserve(Heap.itemsWords(capacity));
        try vm.heap.grow(vm.stack[object], capacity);
    }

    fn makeRecord(vm: *Vm, count: u32) Fault!void {
        try vm.reserve(Heap.listWords(2 * @as(u64, count)));
        const record = try vm.heap.newList(.record, count);
        const first = vm.sp - 2 * count;
        for (0..count) |i| {
            const key = vm.stack[first + 2 * i];
            const v = vm.stack[first + 2 * i + 1];
            try vm.expectKey(key);
            if (try vm.find(record, key)) |old| vm.heap.setItem(record, 2 * old + 1, v) else vm.heap.appendField(record, key, v);
        }
        vm.sp = first;
        vm.push(record);
    }

    // The host boundary

    /// Copies a value out of the machine.
    pub fn toData(vm: *Vm, arena: Allocator, v: Value) Fault!Data {
        // Shared data is copied once per reference, so the copy needs a limit
        // of its own.
        var room: u64 = 4 * @as(u64, vm.limits.memory);
        return vm.copyOut(arena, v, 0, &room);
    }

    fn copyOut(vm: *Vm, arena: Allocator, v: Value, depth: u32, room: *u64) Fault!Data {
        const size: u64 = 32 + @as(u64, switch (v.tag) {
            .string => vm.heap.string(v).len,
            .record => 16 * @as(u64, vm.heap.count(v)),
            else => 0,
        });
        try vm.charge(size / 32);
        if (size > room.*) return vm.raise("ValueError", "the value is too large to leave the script", .{});
        room.* -= size;
        if (depth > host.MAX_DEPTH) return vm.raiseTooDeep();
        switch (v.tag) {
            .null => return .null,
            .bool => return .{ .bool = v.boolean() },
            .int => return .{ .int = v.int() },
            .float => return .{ .float = v.float() },
            .string => return .{ .string = try arena.dupe(u8, vm.heap.string(v)) },
            .secret => return .{ .secret = @fromBackingInt(v.bits) },
            .list => {
                const n = vm.heap.count(v);
                if (32 * @as(u64, n) > room.*) return vm.raise("ValueError", "the value is too large to leave the script", .{});
                const items = try arena.alloc(Data, n);
                for (items, 0..) |*item, i| item.* = try vm.copyOut(arena, vm.heap.item(v, @intCast(i)), depth + 1, room);
                return .{ .list = items };
            },
            .record => {
                const fields = try arena.alloc(Data.Field, vm.heap.count(v));
                for (fields, 0..) |*field, index| {
                    const i: u32 = @intCast(index);
                    const name = try vm.copyOut(arena, vm.heap.item(v, 2 * i), depth, room);
                    field.* = .{ .name = name.string, .value = try vm.copyOut(arena, vm.heap.item(v, 2 * i + 1), depth + 1, room) };
                }
                return .{ .record = fields };
            },
            .function, .closure => return vm.raise("TypeError", "a function cannot leave the script; call it, or pass its result", .{}),
            .unassigned, .cell => return vm.raiseUnassigned(),
        }
    }

    /// Copies a host value into the machine.
    pub fn fromData(vm: *Vm, data: Data) Fault!Value {
        try vm.reserve(try vm.measure(data, 0));
        return vm.copyIn(data);
    }

    /// Heap words that `copyIn` will use.
    pub fn measure(vm: *Vm, data: Data, depth: u32) Fault!u64 {
        try vm.charge(1);
        if (depth > host.MAX_DEPTH) return vm.raiseTooDeep();
        switch (data) {
            .null, .bool, .int, .secret => return 0,
            .float => |f| {
                _ = try vm.number(f);
                return 0;
            },
            .string => |s| {
                if (!std.unicode.utf8ValidateSlice(s)) return vm.raise("ValueError", "the text is not UTF-8", .{});
                return Heap.stringWords(s.len);
            },
            .list => |items| {
                var words = Heap.listWords(items.len);
                for (items) |item| words += try vm.measure(item, depth + 1);
                return words;
            },
            .record => |fields| {
                var words = Heap.listWords(2 * fields.len);
                for (fields) |field| words += try vm.measure(.{ .string = field.name }, depth + 1) + try vm.measure(field.value, depth + 1);
                return words;
            },
        }
    }

    pub fn copyIn(vm: *Vm, data: Data) error{OutOfMemory}!Value {
        switch (data) {
            .null => return .null,
            .bool => |b| return .fromBool(b),
            .int => |i| return .fromInt(i),
            .float => |f| return .fromFloat(f),
            .string => |s| return vm.heap.copyString(s),
            .secret => |id| return .{ .tag = .secret, .bits = @backingInt(id) },
            .list => |items| {
                const list = try vm.heap.newList(.list, items.len);
                for (items) |item| vm.heap.append(list, try vm.copyIn(item));
                return list;
            },
            .record => |fields| {
                const record = try vm.heap.newList(.record, fields.len);
                for (fields) |field| vm.heap.appendField(record, try vm.heap.copyString(field.name), try vm.copyIn(field.value));
                return record;
            },
        }
    }
};

pub fn isNumber(v: Value) bool {
    return v.tag == .int or v.tag == .float;
}

pub fn toFloat(v: Value) f64 {
    return if (v.tag == .int) @floatFromInt(v.int()) else v.float();
}

/// Exact, also for whole numbers that a float cannot represent.
fn compareNumbers(left: Value, right: Value) std.math.Order {
    if (left.tag == right.tag) {
        return if (left.tag == .int) std.math.order(left.int(), right.int()) else std.math.order(left.float(), right.float());
    }
    if (left.tag == .float) return compareNumbers(right, left).invert();
    const f = right.float();
    if (f >= 0x1p63) return .lt;
    if (f < -0x1p63) return .gt;
    const whole: i64 = @trunc(f);
    const order = std.math.order(left.int(), whole);
    return if (order != .eq) order else std.math.order(0, f - @trunc(f));
}

fn hasSecret(data: Data) bool {
    switch (data) {
        .secret => return true,
        .list => |items| for (items) |item| {
            if (hasSecret(item)) return true;
        },
        .record => |fields| for (fields) |field| {
            if (hasSecret(field.value)) return true;
        },
        else => {},
    }
    return false;
}

test compareNumbers {
    const big: Value = .fromInt((1 << 53) + 1);
    try std.testing.expectEqual(.gt, compareNumbers(big, .fromFloat(1 << 53)));
    try std.testing.expectEqual(.lt, compareNumbers(.fromFloat(1 << 53), big));
    try std.testing.expectEqual(.lt, compareNumbers(.fromInt(1), .fromFloat(1.5)));
    try std.testing.expectEqual(.gt, compareNumbers(.fromInt(-1), .fromFloat(-1.5)));
    try std.testing.expectEqual(.eq, compareNumbers(.fromInt(2), .fromFloat(2)));
    try std.testing.expectEqual(.lt, compareNumbers(.fromInt(std.math.maxInt(i64)), .fromFloat(0x1p63)));
}

/// Runs `code` as a program with two locals and returns the result as JSON.
fn runCode(arena: Allocator, limits: Limits, constants: []const bytecode.Constant, code: []const bytecode.Instruction) ![]const u8 {
    const positions = try arena.alloc(u32, code.len);
    @memset(positions, 0);
    const functions = try arena.dupe(bytecode.Function, &.{.{ .name = "main", .locals = 4, .code = code, .positions = positions }});
    const module = try arena.create(bytecode.Module);
    module.* = .{ .functions = functions, .constants = constants };
    try bytecode.verify(arena, module);
    var vm: Vm = try .init(std.testing.allocator, module, limits);
    defer vm.deinit();
    const event = try vm.run(arena);
    var out: Writer.Allocating = .init(arena);
    try host.writeJson(event.done, &out.writer);
    return out.written();
}

test "runs bytecode" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text: []const bytecode.Constant = &.{ .{ .string = "a" }, .{ .float = 0.5 } };
    try std.testing.expectEqualStrings("[{\"a\":7.5},\"a\"]", try runCode(a, .{}, text, &.{
        .{ .op = .push_const, .a = 0 },
        .{ .op = .push_int, .a = 7 },
        .{ .op = .push_const, .a = 1 },
        .{ .op = .add },
        .{ .op = .make_record, .a = 1 },
        .{ .op = .push_const, .a = 0 },
        .{ .op = .make_list, .a = 2 },
        .{ .op = .ret },
    }));
    try std.testing.expectError(error.OutOfGas, runCode(a, .{ .gas = 1000 }, &.{}, &.{.{ .op = .jump }}));
    // Garbage does not count against the memory limit, live data does.
    const push = @backingInt(@import("builtins.zig").Builtin.push);
    try std.testing.expectError(error.OutOfGas, runCode(a, .{ .memory = 1024 }, &.{}, &.{
        .{ .op = .make_list },
        .{ .op = .set_local },
        .{ .op = .jump },
    }));
    try std.testing.expectError(error.OutOfMemory, runCode(a, .{ .memory = 1024 }, &.{}, &.{
        .{ .op = .make_list },
        .{ .op = .push_null },
        .{ .op = .call_builtin, .a = 2 << 8 | @as(u24, push) },
        .{ .op = .jump, .a = 1 },
    }));
}
