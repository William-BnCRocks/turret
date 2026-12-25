//! The complete state of a waiting script as bytes.
//!
//! A snapshot holds the source of the script, not its bytecode. Resuming
//! compiles the source again, which gives the same program, and checks that by
//! hash. So a snapshot cannot carry code the compiler would not produce.
//!
//! Layout, with integers in little endian:
//!
//!     "TRTS"  u16 version  u8 flags  u8 reserved  u32 body length
//!     body: variable-length integers, see `freeze`
//!     32 bytes: SHA-256 of everything before, or HMAC-SHA-256 with a key
//!
//! The checksum finds damage. Only a key finds deliberate changes, so use one
//! if snapshots pass through hands you do not trust. Either way, `thaw` checks
//! every index, tag and length, and a snapshot it accepts is safe to run.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Sha256 = std.crypto.hash.sha2.Sha256;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const bytecode = @import("bytecode.zig");
const value = @import("value.zig");
const Limits = @import("vm.zig").Limits;
const Signature = @import("types.zig").Signature;
const Heap = value.Heap;
const Tag = value.Tag;
const Value = value.Value;
const Vm = @import("vm.zig").Vm;

pub const FORMAT_VERSION = 1;

const MAGIC = "TRTS";
const HEADER_LEN = 12;
const DIGEST_LEN = 32;
const KEYED: u8 = 1;

pub const Error = error{
    Truncated,
    BadMagic,
    UnsupportedVersion,
    ChecksumMismatch,
    WrongWaitKey,
    /// The source, the compiler or a capability it uses has changed.
    ProgramMismatch,
    /// The script was started with higher limits than the host now allows.
    LimitsExceeded,
    InvalidSnapshot,
    OutOfMemory,
};

pub const Key = [32]u8;

/// How a string value refers to its bytes.
const StringPlace = enum(u8) { heap, constant, static };

/// Serializes a machine that waits for a capability. The machine stays usable.
/// Equal states give equal bytes.
pub fn freeze(arena: Allocator, vm: *Vm, signatures: []const Signature, wait_key: []const u8, key: ?*const Key) error{OutOfMemory}![]u8 {
    std.debug.assert(vm.pending != null);
    // Afterwards the heap holds only live objects, in the order in which they
    // are reached from the roots.
    vm.compact();
    var out: Writer.Allocating = .init(arena);
    encode(&out.writer, vm, signatures, wait_key) catch return error.OutOfMemory;
    const bytes = out.written();
    std.mem.writeInt(u32, bytes[8..12], @intCast(bytes.len - HEADER_LEN), .little);
    bytes[6] = if (key != null) KEYED else 0;
    const sum = digest(bytes, key);
    out.writer.writeAll(&sum) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn encode(w: *Writer, vm: *Vm, signatures: []const Signature, wait_key: []const u8) Writer.Error!void {
    const heap = &vm.heap;
    try w.writeAll(MAGIC);
    try w.writeInt(u16, FORMAT_VERSION, .little);
    try w.splatByteAll(0, 6);

    try writeBytes(w, vm.module.source);
    try writeBytes(w, wait_key);
    try w.writeAll(&programHash(vm.module, signatures));
    try w.writeUleb128(vm.pending.?);
    try w.writeUleb128(vm.limits.gas);
    try w.writeUleb128(vm.limits.memory);
    try w.writeUleb128(vm.limits.frames);
    try w.writeUleb128(vm.limits.stack);
    try w.writeUleb128(vm.gas);
    try w.writeUleb128(heap.logical);

    // Objects are numbered in heap order. The unused area maps words to
    // numbers. `items` belong to their list and have none.
    const numbers = heap.spare;
    var count: u32 = 0;
    var at: u32 = 1;
    while (at < heap.top) : (at += heap.sizeOf(at)) {
        if (heap.header(at).kind == .items) continue;
        numbers[at] = count;
        count += 1;
    }
    try w.writeUleb128(count);
    try w.writeUleb128(numbers[vm.log.ref()]);
    at = 1;
    while (at < heap.top) : (at += heap.sizeOf(at)) {
        const h = heap.header(at);
        if (h.kind == .items) continue;
        try w.writeByte(@backingInt(h.kind));
        switch (h.kind) {
            .string => try writeBytes(w, heap.bytesOf(at)),
            .list, .record => {
                const object: Value = .{ .tag = if (h.kind == .list) .list else .record, .bits = at };
                const width: u32 = if (h.kind == .list) 1 else 2;
                try w.writeUleb128(h.len);
                try w.writeUleb128(heap.room(object));
                for (0..width * h.len) |i| try writeValue(w, numbers, heap.item(object, @intCast(i)));
            },
            .closure => {
                try w.writeUleb128(heap.words[at + 1]);
                for (heap.words[at + 2 ..][0..h.len]) |cell| try w.writeUleb128(numbers[@intCast(cell)]);
            },
            .cell => try writeValue(w, numbers, heap.read(at + 1)),
            .items, .moved => unreachable,
        }
    }

    try w.writeUleb128(vm.depth);
    for (vm.frames[0..vm.depth]) |frame| {
        try w.writeUleb128(frame.function);
        try w.writeUleb128(frame.ip);
        try w.writeUleb128(frame.base);
    }
    try w.writeUleb128(vm.sp);
    for (vm.stack[0..vm.sp]) |v| try writeValue(w, numbers, v);
}

fn writeBytes(w: *Writer, bytes: []const u8) Writer.Error!void {
    try w.writeUleb128(bytes.len);
    try w.writeAll(bytes);
}

fn writeValue(w: *Writer, numbers: []const u64, v: Value) Writer.Error!void {
    try w.writeByte(@backingInt(v.tag));
    switch (v.tag) {
        .unassigned, .null => {},
        .bool => try w.writeByte(@intCast(v.bits)),
        .int => try w.writeSleb128(v.int()),
        .float, .secret => try w.writeInt(u64, v.bits, .little),
        .function => try w.writeUleb128(v.bits),
        .string => {
            const place: StringPlace = if (v.isReference()) .heap else if (v.bits & Value.CONSTANT != 0) .constant else .static;
            try w.writeByte(@backingInt(place));
            try w.writeUleb128(if (place == .heap) numbers[v.ref()] else @as(u32, @truncate(v.bits)));
        },
        .list, .record, .closure, .cell => try w.writeUleb128(numbers[v.ref()]),
    }
}

fn digest(bytes: []const u8, key: ?*const Key) [DIGEST_LEN]u8 {
    var sum: [DIGEST_LEN]u8 = undefined;
    if (key) |k| HmacSha256.create(&sum, bytes, k) else Sha256.hash(bytes, &sum, .{});
    return sum;
}

/// Covers everything that decides how the program behaves, including the
/// signatures of the capabilities it uses, but not of the others.
fn programHash(module: *const bytecode.Module, signatures: []const Signature) [32]u8 {
    var buffer: [256]u8 = undefined;
    var hashing: Writer.Hashing(Sha256) = .init(&buffer);
    writeProgram(&hashing.writer, module, signatures) catch unreachable;
    hashing.writer.flush() catch unreachable;
    return hashing.hasher.finalResult();
}

fn writeProgram(w: *Writer, module: *const bytecode.Module, signatures: []const Signature) Writer.Error!void {
    try w.writeUleb128(@as(u32, bytecode.ISA_VERSION));
    try w.writeUleb128(module.functions.len);
    for (module.functions) |function| {
        try w.writeUleb128(function.params);
        try w.writeUleb128(function.locals);
        try w.writeUleb128(function.captures.len);
        for (function.captures) |capture| switch (capture) {
            .slot => |slot| try w.print("s{d}", .{slot}),
            .capture => |index| try w.print("c{d}", .{index}),
        };
        try w.writeUleb128(function.handlers.len);
        for (function.handlers) |h| try w.print("{d},{d},{d},{d};", .{ h.start, h.end, h.target, h.depth });
        try w.writeUleb128(function.code.len);
        for (function.code) |instruction| {
            try w.writeByte(@backingInt(instruction.op));
            try w.writeInt(u24, instruction.a, .little);
        }
    }
    try w.writeUleb128(module.constants.len);
    for (module.constants) |constant| switch (constant) {
        .int => |i| try w.print("i{d};", .{i}),
        .float => |f| try w.print("f{d};", .{@as(u64, @bitCast(f))}),
        .string => |s| {
            try w.writeByte('s');
            try writeBytes(w, s);
        },
    };
    for (module.capabilities) |capability| try w.print("{f};", .{signatures[capability.index]});
}

/// A snapshot whose checksum is right.
pub const Opened = struct {
    source: []const u8,
    wait_key: []const u8,
    rest: []const u8,
};

pub fn open(bytes: []const u8, key: ?*const Key) Error!Opened {
    if (!std.mem.startsWith(u8, bytes, MAGIC[0..@min(bytes.len, MAGIC.len)])) return error.BadMagic;
    if (bytes.len < HEADER_LEN + DIGEST_LEN) return error.Truncated;
    if (std.mem.readInt(u16, bytes[4..6], .little) != FORMAT_VERSION) return error.UnsupportedVersion;
    const body_len = std.mem.readInt(u32, bytes[8..12], .little);
    const signed_len = bytes.len - DIGEST_LEN;
    if (body_len > signed_len - HEADER_LEN) return error.Truncated;
    if (body_len < signed_len - HEADER_LEN) return error.InvalidSnapshot;
    const keyed = bytes[6] == KEYED;
    if (keyed != (key != null)) return error.ChecksumMismatch;
    const sum = digest(bytes[0..signed_len], key);
    if (!std.crypto.timing_safe.eql([DIGEST_LEN]u8, sum, bytes[signed_len..][0..DIGEST_LEN].*)) return error.ChecksumMismatch;

    var in: In = .{ .bytes = bytes[HEADER_LEN..signed_len] };
    const source = try in.slice();
    const wait_key = try in.slice();
    return .{ .source = source, .wait_key = wait_key, .rest = in.bytes };
}

/// Restores the machine. `module` is the result of compiling `opened.source`.
/// The machine then waits for `Vm.reply`.
pub fn thaw(
    gpa: Allocator,
    opened: Opened,
    module: *const bytecode.Module,
    signatures: []const Signature,
    wait_key: []const u8,
    max: Limits,
) Error!Vm {
    if (!std.mem.eql(u8, opened.wait_key, wait_key)) return error.WrongWaitKey;
    var in: In = .{ .bytes = opened.rest };
    if (!std.mem.eql(u8, try in.take(32), &programHash(module, signatures))) return error.ProgramMismatch;

    const pending = try in.int(u32);
    const limits: Limits = .{
        .gas = try in.int(u64),
        .memory = try in.int(u32),
        .frames = try in.int(u16),
        .stack = try in.int(u32),
    };
    if (limits.gas > max.gas or limits.memory > max.memory or limits.frames > max.frames or limits.stack > max.stack) return error.LimitsExceeded;
    const gas = try in.int(u64);
    if (gas > limits.gas) return error.InvalidSnapshot;
    const logical = try in.int(u32);

    var vm: Vm = try .initEmpty(gpa, module, limits);
    errdefer vm.deinit();
    vm.gas = gas;
    var decoder: Decoder = .{ .in = &in, .heap = &vm.heap, .module = module };
    vm.log = try decodeHeap(&decoder);
    if (logical < vm.heap.top or logical > vm.heap.words.len) return error.InvalidSnapshot;
    vm.heap.logical = logical;

    for (0..vm.heap.count(vm.log)) |i| {
        if (vm.heap.item(vm.log, @intCast(i)).tag != .string) return error.InvalidSnapshot;
    }

    vm.depth = try in.int(u32);
    if (vm.depth == 0 or vm.depth > vm.frames.len) return error.InvalidSnapshot;
    for (vm.frames[0..vm.depth]) |*frame| frame.* = .{
        .function = try in.int(u32),
        .ip = try in.int(u32),
        .base = try in.int(u32),
    };
    vm.sp = try in.int(u32);
    if (vm.sp > vm.stack.len) return error.InvalidSnapshot;
    for (vm.stack[0..vm.sp]) |*v| v.* = try decoder.any();
    if (in.bytes.len != 0) return error.InvalidSnapshot;

    try checkFrames(&vm, pending);
    vm.pending = pending;
    return vm;
}

/// Each frame must have the exact shape that the verifier worked out for the
/// instruction it is at.
fn checkFrames(vm: *const Vm, pending: u32) Error!void {
    var base: u64 = 1;
    for (vm.frames[0..vm.depth], 0..) |frame, i| {
        if (frame.function >= vm.module.functions.len or frame.base != base) return error.InvalidSnapshot;
        const function = &vm.module.functions[frame.function];
        if (frame.ip == 0 or frame.ip >= function.code.len) return error.InvalidSnapshot;
        // The instruction before has been started, and left one operand.
        const operands = function.depths[frame.ip];
        if (function.depths[frame.ip - 1] == bytecode.Function.UNREACHABLE) return error.InvalidSnapshot;
        const running = function.code[frame.ip - 1];
        const last = i + 1 == vm.depth;
        const valid = if (last) running.op == .call_capability and running.a == pending else running.op == .call or running.op == .call_flex;
        if (!valid) return error.InvalidSnapshot;

        if (base + function.locals + function.max_depth > vm.stack.len) return error.InvalidSnapshot;
        const operands_start = base + function.locals;
        // For a caller, the slot of the result still holds the function.
        const end = operands_start + operands;
        if (if (last) end != vm.sp else end > vm.sp) return error.InvalidSnapshot;
        for (vm.stack[@intCast(operands_start)..@intCast(end)]) |v| {
            if (v.tag == .unassigned or v.tag == .cell) return error.InvalidSnapshot;
        }

        const callee = vm.stack[@intCast(base - 1)];
        const index = switch (callee.tag) {
            .function => callee.bits,
            .closure => vm.heap.words[callee.ref() + 1],
            else => return error.InvalidSnapshot,
        };
        if (index != frame.function or (i == 0 and index != 0)) return error.InvalidSnapshot;
        base = end;
    }
}

/// Reads the objects twice: first to give each its place, as objects can refer
/// to later ones, and then to fill them in. Returns the log.
fn decodeHeap(decoder: *Decoder) Error!Value {
    const in = decoder.in;
    const heap = decoder.heap;
    const count = try in.int(u32);
    const log = try in.int(u32);
    if (count >= heap.words.len) return error.InvalidSnapshot;
    const start = in.*;
    for (0..count) |i| {
        heap.spare[i] = heap.top;
        decoder.place() catch |err| return switch (err) {
            // A real heap of this size has room for all of its objects.
            error.OutOfMemory => error.InvalidSnapshot,
            else => |e| e,
        };
    }
    decoder.places = heap.spare[0..count];
    if (log >= count or heap.header(@intCast(heap.spare[log])).kind != .list) return error.InvalidSnapshot;
    decoder.log = log;
    in.* = start;
    for (heap.spare[0..count]) |ref| try decoder.fill(@intCast(ref));
    return .{ .tag = .list, .bits = heap.spare[log] };
}

const Decoder = struct {
    in: *In,
    heap: *Heap,
    module: *const bytecode.Module,
    /// Null while places are given out.
    places: ?[]const u64 = null,
    /// The number of the log. A script that could reach it could put values in
    /// it that are not strings.
    log: u32 = 0,

    fn kind(d: *Decoder) Error!value.Kind {
        return std.enums.fromInt(value.Kind, (try d.in.take(1))[0]) orelse error.InvalidSnapshot;
    }

    fn place(d: *Decoder) Error!void {
        const heap = d.heap;
        switch (try d.kind()) {
            .string => {
                const text = try d.in.slice();
                if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidSnapshot;
                _ = try heap.copyString(text);
            },
            .list, .record => |k| {
                const n = try d.in.int(u32);
                const room = try d.in.int(u32);
                const width: u64 = if (k == .list) 1 else 2;
                if (n * width > room or room % width != 0) return error.InvalidSnapshot;
                const object = try heap.newList(if (k == .list) .list else .record, room / width);
                heap.setCount(object, n);
                for (0..@intCast(width * n)) |_| try d.skip();
            },
            .closure => {
                const function = try d.in.int(u32);
                if (function >= d.module.functions.len) return error.InvalidSnapshot;
                const captures = d.module.functions[function].captures.len;
                _ = try heap.newClosure(function, captures);
                for (0..captures) |_| _ = try d.in.int(u32);
            },
            .cell => {
                _ = try heap.newCell();
                try d.skip();
            },
            .items, .moved => return error.InvalidSnapshot,
        }
    }

    fn skip(d: *Decoder) Error!void {
        _ = try d.any();
    }

    fn fill(d: *Decoder, ref: u32) Error!void {
        const heap = d.heap;
        switch (try d.kind()) {
            .string => _ = try d.in.slice(),
            .list, .record => |k| {
                const object: Value = .{ .tag = if (k == .list) .list else .record, .bits = ref };
                const n = try d.in.int(u32);
                _ = try d.in.int(u32);
                for (0..@as(usize, n) * @as(usize, if (k == .list) 1 else 2)) |i| {
                    const v = try d.any();
                    const is_key = k == .record and i % 2 == 0;
                    if (v.tag == .unassigned or v.tag == .cell or (is_key and v.tag != .string)) return error.InvalidSnapshot;
                    heap.setItem(object, @intCast(i), v);
                }
            },
            .closure => {
                _ = try d.in.int(u32);
                for (heap.words[ref + 2 ..][0..heap.header(ref).len]) |*cell| cell.* = try d.reference(.cell);
            },
            .cell => {
                const v = try d.any();
                if (v.tag == .cell) return error.InvalidSnapshot;
                heap.write(ref + 1, v);
            },
            .items, .moved => unreachable,
        }
    }

    fn reference(d: *Decoder, wanted: value.Kind) Error!u32 {
        const number = try d.in.int(u32);
        const places = d.places orelse return 0;
        if (number >= places.len or number == d.log) return error.InvalidSnapshot;
        const ref: u32 = @intCast(places[number]);
        if (d.heap.header(ref).kind != wanted) return error.InvalidSnapshot;
        return ref;
    }

    fn any(d: *Decoder) Error!Value {
        const tag = std.enums.fromInt(Tag, (try d.in.take(1))[0]) orelse return error.InvalidSnapshot;
        const bits: u64 = switch (tag) {
            .unassigned, .null => 0,
            .bool => bits: {
                const b = (try d.in.take(1))[0];
                if (b > 1) return error.InvalidSnapshot;
                break :bits b;
            },
            .int => @bitCast(try d.in.signed()),
            .float => bits: {
                const bits = std.mem.readInt(u64, (try d.in.take(8))[0..8], .little);
                if (!std.math.isFinite(@as(f64, @bitCast(bits)))) return error.InvalidSnapshot;
                break :bits bits;
            },
            .secret => std.mem.readInt(u64, (try d.in.take(8))[0..8], .little),
            .function => bits: {
                const index = try d.in.int(u32);
                if (index >= d.module.functions.len or d.module.functions[index].captures.len != 0) return error.InvalidSnapshot;
                break :bits index;
            },
            .string => switch (std.enums.fromInt(StringPlace, (try d.in.take(1))[0]) orelse return error.InvalidSnapshot) {
                .heap => try d.reference(.string),
                .constant => bits: {
                    const index = try d.in.int(u32);
                    if (index >= d.module.constants.len or d.module.constants[index] != .string) return error.InvalidSnapshot;
                    break :bits Value.CONSTANT | index;
                },
                .static => bits: {
                    const index = try d.in.int(u32);
                    if (index >= value.statics.len) return error.InvalidSnapshot;
                    break :bits Value.STATIC | index;
                },
            },
            .list => try d.reference(.list),
            .record => try d.reference(.record),
            .closure => try d.reference(.closure),
            .cell => try d.reference(.cell),
        };
        return .{ .tag = tag, .bits = bits };
    }
};

const In = struct {
    bytes: []const u8,

    fn take(in: *In, n: usize) Error![]const u8 {
        if (n > in.bytes.len) return error.InvalidSnapshot;
        defer in.bytes = in.bytes[n..];
        return in.bytes[0..n];
    }

    /// Accepts only the shortest form, so that equal states have equal bytes.
    fn int(in: *In, comptime T: type) Error!T {
        var result: u64 = 0;
        var shift: u32 = 0;
        while (true) : (shift += 7) {
            const byte = (try in.take(1))[0];
            if (shift == 63 and byte > 1) return error.InvalidSnapshot;
            result |= @as(u64, byte & 0x7F) << @intCast(shift);
            if (byte & 0x80 != 0) continue;
            if (byte == 0 and shift != 0) return error.InvalidSnapshot;
            return std.math.cast(T, result) orelse error.InvalidSnapshot;
        }
    }

    fn signed(in: *In) Error!i64 {
        var result: u64 = 0;
        var shift: u32 = 0;
        while (true) : (shift += 7) {
            const byte = (try in.take(1))[0];
            if (shift == 63 and byte != 0 and byte != 0x7F) return error.InvalidSnapshot;
            result |= @as(u64, byte & 0x7F) << @intCast(shift);
            if (byte & 0x80 != 0) continue;
            if (shift + 7 < 64 and byte & 0x40 != 0) result |= @as(u64, std.math.maxInt(u64)) << @intCast(shift + 7);
            return @bitCast(result);
        }
    }

    fn slice(in: *In) Error![]const u8 {
        return in.take(try in.int(u32));
    }
};

test "integers" {
    var buffer: [16]u8 = undefined;
    for ([_]i64{ 0, 1, -1, 63, 64, -64, -65, 1 << 40, std.math.maxInt(i64), std.math.minInt(i64) }) |i| {
        var w: Writer = .fixed(&buffer);
        try w.writeSleb128(i);
        var in: In = .{ .bytes = w.buffered() };
        try std.testing.expectEqual(i, try in.signed());
        try std.testing.expectEqual(0, in.bytes.len);
    }
    for ([_]u64{ 0, 127, 128, std.math.maxInt(u64) }) |i| {
        var w: Writer = .fixed(&buffer);
        try w.writeUleb128(i);
        var in: In = .{ .bytes = w.buffered() };
        try std.testing.expectEqual(i, try in.int(u64));
    }
    for ([_][]const u8{ "", "\x80", "\x80\x00", "\xff\xff\xff\xff\xff\xff\xff\xff\xff\x02" }) |bad| {
        var in: In = .{ .bytes = bad };
        try std.testing.expectError(error.InvalidSnapshot, in.int(u64));
    }
}
