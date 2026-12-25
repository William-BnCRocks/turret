//! Script values and the heap they live in.
//!
//! The heap is two equal areas of 64-bit words. References are word indexes,
//! never pointers, so live data can move. A collection copies what is
//! reachable into the other area.
//!
//! Collections happen when `logical`, the size the heap would have without
//! extra compaction, reaches the limit. A snapshot compacts the heap but keeps
//! `logical`, so a resumed script collects, pays gas and runs out of memory at
//! the same points as one that never stopped.

const std = @import("std");
const assert = std.debug.assert;
const Constant = @import("bytecode.zig").Constant;

pub const Tag = enum(u8) {
    /// A variable before its first assignment.
    unassigned,
    null,
    bool,
    int,
    float,
    string,
    list,
    record,
    /// A function without captures. The bits are its index.
    function,
    closure,
    secret,
    /// The shared home of a captured variable. Scripts never see one.
    cell,
};

pub const Value = struct {
    tag: Tag,
    bits: u64 = 0,

    pub const none: Value = .{ .tag = .unassigned };
    pub const @"null": Value = .{ .tag = .null };

    /// A string constant of the program: the low bits are its index.
    pub const CONSTANT: u64 = 1 << 63;
    /// A name the virtual machine itself uses: the low bits are its index.
    pub const STATIC: u64 = 1 << 62;

    pub fn fromBool(b: bool) Value {
        return .{ .tag = .bool, .bits = @intFromBool(b) };
    }

    pub fn fromInt(i: i64) Value {
        return .{ .tag = .int, .bits = @bitCast(i) };
    }

    pub fn fromFloat(f: f64) Value {
        assert(std.math.isFinite(f));
        return .{ .tag = .float, .bits = @bitCast(f) };
    }

    pub fn fromStatic(comptime name: []const u8) Value {
        const index = comptime for (statics, 0..) |s, i| {
            if (std.mem.eql(u8, s, name)) break i;
        } else unreachable;
        return .{ .tag = .string, .bits = STATIC | index };
    }

    pub fn boolean(v: Value) bool {
        return v.bits != 0;
    }

    pub fn int(v: Value) i64 {
        return @bitCast(v.bits);
    }

    pub fn float(v: Value) f64 {
        return @bitCast(v.bits);
    }

    pub fn ref(v: Value) u32 {
        return @intCast(v.bits);
    }

    pub fn isReference(v: Value) bool {
        return switch (v.tag) {
            .string => v.bits & (CONSTANT | STATIC) == 0,
            .list, .record, .closure, .cell => true,
            else => false,
        };
    }

    pub fn typeName(v: Value) []const u8 {
        return switch (v.tag) {
            .unassigned, .cell => "nothing",
            .int, .float => "number",
            .function, .closure => "function",
            else => @tagName(v.tag),
        };
    }
};

pub const statics = [_][]const u8{
    "key",    "value",    "code",   "message", "line", "null", "bool", "number", "string", "list",
    "record", "function", "secret", "nothing", "",
};

pub const Kind = enum(u8) {
    /// Header length: bytes.
    string,
    /// Header length: items. One word follows: the `items` object, or 0.
    list,
    /// Header length: fields. One word follows, as in a list.
    record,
    /// Header length: capacity in values of two words each.
    items,
    /// Header length: captures. The function index and the cells follow.
    closure,
    /// One value follows.
    cell,
    /// Header length: new place of an object that was copied.
    moved,
};

pub const Header = packed struct(u64) {
    kind: Kind,
    /// For strings: whether every character is one byte.
    ascii: bool = false,
    unused: u23 = 0,
    len: u32,
};

pub const Heap = struct {
    words: []u64,
    spare: []u64,
    /// First free word. Word 0 is never used, so 0 can mean "none".
    top: u32 = 1,
    logical: u32 = 1,
    constants: []const Constant,

    pub fn stringWords(len: u64) u64 {
        return 1 + (len + 7) / 8;
    }

    pub fn itemsWords(capacity: u64) u64 {
        return if (capacity == 0) 0 else 1 + 2 * capacity;
    }

    /// Words of a list or record together with its items.
    pub fn listWords(capacity: u64) u64 {
        return 2 + itemsWords(capacity);
    }

    pub const CELL_WORDS = 3;

    pub fn closureWords(captures: u64) u64 {
        return 2 + captures;
    }

    pub fn fits(heap: *const Heap, words: u64) bool {
        return heap.logical +| words <= heap.words.len;
    }

    pub fn header(heap: *const Heap, ref: u32) Header {
        return @bitCast(heap.words[ref]);
    }

    fn setHeader(heap: *Heap, ref: u32, h: Header) void {
        heap.words[ref] = @bitCast(h);
    }

    /// Never collects. Callers reserve room first.
    fn allocate(heap: *Heap, words: u64, h: Header) error{OutOfMemory}!u32 {
        if (heap.top + words > heap.words.len or !heap.fits(words)) return error.OutOfMemory;
        const ref = heap.top;
        heap.top += @intCast(words);
        heap.logical += @intCast(words);
        heap.setHeader(ref, h);
        return ref;
    }

    /// A string whose bytes the caller fills in, and then passes to
    /// `finishString`.
    pub fn newString(heap: *Heap, len: u64) error{OutOfMemory}!u32 {
        if (len > std.math.maxInt(u32)) return error.OutOfMemory;
        return heap.allocate(stringWords(len), .{ .kind = .string, .len = @intCast(len) });
    }

    pub fn finishString(heap: *Heap, ref: u32) Value {
        var h = heap.header(ref);
        h.ascii = isAscii(heap.bytesOf(ref));
        heap.setHeader(ref, h);
        return .{ .tag = .string, .bits = ref };
    }

    /// `text` must not be in the heap.
    pub fn copyString(heap: *Heap, text: []const u8) error{OutOfMemory}!Value {
        const ref = try heap.newString(text.len);
        @memcpy(heap.bytesOf(ref), text);
        return heap.finishString(ref);
    }

    pub fn bytesOf(heap: *const Heap, ref: u32) []u8 {
        return std.mem.sliceAsBytes(heap.words[ref + 1 ..])[0..heap.header(ref).len];
    }

    /// The bytes stay valid until the next collection.
    pub fn string(heap: *const Heap, v: Value) []const u8 {
        assert(v.tag == .string);
        if (v.bits & Value.CONSTANT != 0) return heap.constants[@as(u32, @truncate(v.bits))].string;
        if (v.bits & Value.STATIC != 0) return statics[@as(u32, @truncate(v.bits))];
        return heap.bytesOf(v.ref());
    }

    pub fn stringIsAscii(heap: *const Heap, v: Value) bool {
        return if (v.isReference()) heap.header(v.ref()).ascii else isAscii(heap.string(v));
    }

    pub fn newList(heap: *Heap, tag: Tag, capacity: u64) error{OutOfMemory}!Value {
        const kind: Kind = if (tag == .list) .list else .record;
        const width: u64 = if (tag == .list) 1 else 2;
        const ref = try heap.allocate(2, .{ .kind = kind, .len = 0 });
        heap.words[ref + 1] = 0;
        if (capacity != 0) heap.words[ref + 1] = try heap.newItems(width * capacity);
        return .{ .tag = tag, .bits = ref };
    }

    pub fn newItems(heap: *Heap, capacity: u64) error{OutOfMemory}!u32 {
        if (capacity > std.math.maxInt(u32) / 2) return error.OutOfMemory;
        const ref = try heap.allocate(itemsWords(capacity), .{ .kind = .items, .len = @intCast(capacity) });
        @memset(heap.words[ref + 1 ..][0..@intCast(2 * capacity)], 0);
        return ref;
    }

    pub fn newCell(heap: *Heap) error{OutOfMemory}!Value {
        const ref = try heap.allocate(CELL_WORDS, .{ .kind = .cell, .len = 1 });
        heap.write(ref + 1, .none);
        return .{ .tag = .cell, .bits = ref };
    }

    pub fn newClosure(heap: *Heap, function: u32, captures: u64) error{OutOfMemory}!Value {
        const ref = try heap.allocate(closureWords(captures), .{ .kind = .closure, .len = @intCast(captures) });
        heap.words[ref + 1] = function;
        return .{ .tag = .closure, .bits = ref };
    }

    /// Items of a list, or fields of a record.
    pub fn count(heap: *const Heap, v: Value) u32 {
        return heap.header(v.ref()).len;
    }

    pub fn setCount(heap: *Heap, v: Value, new: u32) void {
        var h = heap.header(v.ref());
        h.len = new;
        heap.setHeader(v.ref(), h);
    }

    /// Room of a list in items, or of a record in twice its fields.
    pub fn room(heap: *const Heap, v: Value) u32 {
        const items: u32 = @intCast(heap.words[v.ref() + 1]);
        return if (items == 0) 0 else heap.header(items).len;
    }

    pub fn read(heap: *const Heap, at: u32) Value {
        return .{ .tag = @fromBackingInt(@as(u8, @truncate(heap.words[at]))), .bits = heap.words[at + 1] };
    }

    pub fn write(heap: *Heap, at: u32, v: Value) void {
        heap.words[at] = @backingInt(v.tag);
        heap.words[at + 1] = v.bits;
    }

    fn itemPlace(heap: *const Heap, v: Value, index: u32) u32 {
        const items: u32 = @intCast(heap.words[v.ref() + 1]);
        assert(items != 0 and index < heap.header(items).len);
        return items + 1 + 2 * index;
    }

    /// Item of a list. In a record, field `i` has its key at `2 * i` and its
    /// value after that.
    pub fn item(heap: *const Heap, v: Value, index: u32) Value {
        return heap.read(heap.itemPlace(v, index));
    }

    pub fn setItem(heap: *Heap, v: Value, index: u32, new: Value) void {
        heap.write(heap.itemPlace(v, index), new);
    }

    /// Moves the items to a new place with more room.
    pub fn grow(heap: *Heap, v: Value, new_capacity: u32) error{OutOfMemory}!void {
        const old: u32 = @intCast(heap.words[v.ref() + 1]);
        const new = try heap.newItems(new_capacity);
        if (old != 0) {
            const words = 2 * heap.header(old).len;
            @memcpy(heap.words[new + 1 ..][0..words], heap.words[old + 1 ..][0..words]);
        }
        heap.words[v.ref() + 1] = new;
    }

    /// Appends to a list that has room.
    pub fn append(heap: *Heap, v: Value, new: Value) void {
        const n = heap.count(v);
        heap.setItem(v, n, new);
        heap.setCount(v, n + 1);
    }

    /// Appends a field to a record that has room and lacks the key.
    pub fn appendField(heap: *Heap, v: Value, key: Value, new: Value) void {
        const n = heap.count(v);
        heap.setItem(v, 2 * n, key);
        heap.setItem(v, 2 * n + 1, new);
        heap.setCount(v, n + 1);
    }

    /// Words of the object at `ref`.
    pub fn sizeOf(heap: *const Heap, ref: u32) u32 {
        const h = heap.header(ref);
        return @intCast(switch (h.kind) {
            .string => stringWords(h.len),
            .list, .record => 2,
            .items => itemsWords(h.len),
            .closure => closureWords(h.len),
            .cell => CELL_WORDS,
            .moved => unreachable,
        });
    }

    /// Copies everything reachable from `roots` to the other area and updates
    /// the roots. Does not change `logical`.
    pub fn compact(heap: *Heap, roots: []const []Value) void {
        var copy: Copy = .{ .heap = heap, .top = 1 };
        for (roots) |values| for (values) |*v| {
            if (v.isReference()) v.bits = copy.move(v.ref());
        };
        var at: u32 = 1;
        while (at < copy.top) {
            const to = heap.spare;
            const h: Header = @bitCast(to[at]);
            switch (h.kind) {
                .string => at += @intCast(stringWords(h.len)),
                .list, .record => {
                    if (to[at + 1] != 0) to[at + 1] = copy.move(@intCast(to[at + 1]));
                    at += 2;
                },
                .items, .cell => {
                    for (0..h.len) |i| {
                        const v: Value = .{ .tag = @fromBackingInt(@as(u8, @truncate(to[at + 1 + 2 * i]))), .bits = to[at + 2 + 2 * i] };
                        if (v.isReference()) to[at + 2 + 2 * i] = copy.move(v.ref());
                    }
                    at += 1 + 2 * h.len;
                },
                .closure => {
                    for (to[at + 2 ..][0..h.len]) |*cell| cell.* = copy.move(@intCast(cell.*));
                    at += 2 + h.len;
                },
                .moved => unreachable,
            }
        }
        std.mem.swap([]u64, &heap.words, &heap.spare);
        heap.top = copy.top;
    }

    const Copy = struct {
        heap: *Heap,
        top: u32,

        fn move(copy: *Copy, ref: u32) u32 {
            const heap = copy.heap;
            const h = heap.header(ref);
            if (h.kind == .moved) return h.len;
            const size = heap.sizeOf(ref);
            const new = copy.top;
            @memcpy(heap.spare[new..][0..size], heap.words[ref..][0..size]);
            copy.top += size;
            heap.setHeader(ref, .{ .kind = .moved, .len = new });
            return new;
        }
    };
};

pub fn isAscii(text: []const u8) bool {
    for (text) |c| if (c >= 0x80) return false;
    return true;
}

test "compaction keeps shared and cyclic data" {
    var areas: [2][64]u64 = undefined;
    var heap: Heap = .{ .words = &areas[0], .spare = &areas[1], .constants = &.{} };
    _ = try heap.copyString("garbage that goes away");
    const list = try heap.newList(.list, 3);
    const text = try heap.copyString("h\u{e9}llo");
    heap.append(list, text);
    heap.append(list, list);
    const before = heap.logical;
    var roots = [_]Value{ list, text };
    heap.compact(&.{&roots});
    try std.testing.expectEqual(before, heap.logical);
    try std.testing.expect(heap.top < before);
    try std.testing.expectEqual(roots[0].bits, heap.item(roots[0], 1).bits);
    try std.testing.expectEqual(roots[1].bits, heap.item(roots[0], 0).bits);
    try std.testing.expectEqualStrings("h\u{e9}llo", heap.string(roots[1]));
    try std.testing.expect(!heap.stringIsAscii(roots[1]));
    try std.testing.expectError(error.OutOfMemory, heap.newItems(100));
}
