//! The builtin functions.
//!
//! Arguments stay on the stack while a function runs. Only `Vm.reserve`
//! collects, so each function first works out how much it will allocate, then
//! reserves that, and only then reads its arguments for good.

const std = @import("std");
const Writer = std.Io.Writer;
const Builtin = @import("builtins.zig").Builtin;
const host = @import("data.zig");
const value = @import("value.zig");
const machine = @import("vm.zig");
const Fault = machine.Fault;
const Heap = value.Heap;
const Value = value.Value;
const Vm = machine.Vm;
const isNumber = machine.isNumber;
const wholeNumber = @import("types.zig").wholeNumber;

/// Runs a builtin on the `count` arguments at stack index `at`.
pub fn call(vm: *Vm, builtin: Builtin, at: u32, count: u32) Fault!Value {
    const args = vm.stack[at..][0..count];
    switch (builtin) {
        .len => switch (args[0].tag) {
            .list, .record => return .fromInt(vm.heap.count(args[0])),
            .string => return .fromInt(try charCount(vm, args[0])),
            else => return expected(vm, "len", "a list, a record or a string", args[0]),
        },
        .str => return if (args[0].tag == .string) args[0] else buildString(vm, writeText, .{args}),
        .to_json => return buildString(vm, writeJson, .{ args, 0, 0 }),
        .from_json => return fromJson(vm, at),
        .num => {
            if (isNumber(args[0])) return args[0];
            const text = std.mem.trim(u8, try expectString(vm, "num", args[0]), " \t\r\n");
            try vm.charge(text.len / 4 + digitsCost(text));
            return parseNumber(text) orelse .null;
        },
        .type => return typeValue(args[0]),

        .floor => return roundWith(vm, "floor", args[0], .floor),
        .ceil => return roundWith(vm, "ceil", args[0], .ceil),
        .round => {
            const digits = if (count == 2) try vm.expectWhole(args[1], "the digits of round") else 0;
            if (digits == 0) return roundWith(vm, "round", args[0], .round);
            if (digits < 0 or digits > 15) return vm.raise("ValueError", "round takes 0 to 15 digits, got {d}", .{digits});
            if (args[0].tag == .int) return args[0];
            var scale: f64 = 1;
            for (0..@intCast(digits)) |_| scale *= 10;
            const scaled = try expectNumber(vm, "round", args[0]) * scale;
            // A number this large has no digits left to round.
            return if (@abs(scaled) < 0x1p52) vm.number(@round(scaled) / scale) else args[0];
        },
        .abs => {
            const f = try expectNumber(vm, "abs", args[0]);
            if (args[0].tag == .float) return .fromFloat(@abs(f));
            if (args[0].int() == std.math.minInt(i64)) return vm.raise("MathError", "the result does not fit into a 64-bit whole number", .{});
            return .fromInt(@intCast(@abs(args[0].int())));
        },
        .sqrt => {
            const f = try expectNumber(vm, "sqrt", args[0]);
            if (f < 0) return vm.raise("MathError", "sqrt of a negative number", .{});
            return .fromFloat(@sqrt(f));
        },
        .min => return extreme(vm, "min", args, .lt),
        .max => return extreme(vm, "max", args, .gt),
        .sum => {
            const n = try expectList(vm, "sum", args[0]);
            try vm.charge(n);
            var whole: i64 = 0;
            var fraction: f64 = 0;
            var exact = true;
            for (0..n) |i| {
                const item = vm.heap.item(args[0], @intCast(i));
                const f = try expectNumber(vm, "sum", item);
                fraction += f;
                if (item.tag != .int) exact = false;
                if (exact) whole = std.math.add(i64, whole, item.int()) catch return vm.raise("MathError", "the sum does not fit into a 64-bit whole number", .{});
            }
            return if (exact) .fromInt(whole) else vm.number(fraction);
        },

        .keys, .values => {
            const n = try expectRecord(vm, @tagName(builtin), args[0]);
            try vm.reserve(Heap.listWords(n));
            const list = try vm.heap.newList(.list, n);
            for (0..n) |i| vm.heap.append(list, vm.heap.item(args[0], @intCast(2 * i + @intFromBool(builtin == .values))));
            return list;
        },
        .entries => {
            const n = try expectRecord(vm, "entries", args[0]);
            try vm.reserve(Heap.listWords(n) + n * Heap.listWords(4));
            const list = try vm.heap.newList(.list, n);
            for (0..n) |i| {
                const entry = try vm.heap.newList(.record, 2);
                vm.heap.appendField(entry, .fromStatic("key"), vm.heap.item(args[0], @intCast(2 * i)));
                vm.heap.appendField(entry, .fromStatic("value"), vm.heap.item(args[0], @intCast(2 * i + 1)));
                vm.heap.append(list, entry);
            }
            return list;
        },
        .has => {
            _ = try expectRecord(vm, "has", args[0]);
            try vm.expectKey(args[1]);
            return .fromBool(try vm.find(args[0], args[1]) != null);
        },
        .get => {
            const default: Value = if (count == 3) args[2] else .null;
            switch (args[0].tag) {
                .record => {
                    try vm.expectKey(args[1]);
                    const i = try vm.find(args[0], args[1]) orelse return default;
                    return vm.heap.item(args[0], 2 * i + 1);
                },
                .list => {
                    const i = try vm.expectWhole(args[1], "an index");
                    return if (i >= 0 and i < vm.heap.count(args[0])) vm.heap.item(args[0], @intCast(i)) else default;
                },
                .null => return default,
                else => return expected(vm, "get", "a record or a list", args[0]),
            }
        },
        .merge => {
            var n: u64 = 0;
            for (args) |arg| n += try expectRecord(vm, "merge", arg);
            try vm.reserve(Heap.listWords(2 * n));
            const record = try vm.heap.newList(.record, n);
            for (args) |arg| for (0..vm.heap.count(arg)) |i| {
                try vm.charge(1);
                const key = vm.heap.item(arg, @intCast(2 * i));
                const v = vm.heap.item(arg, @intCast(2 * i + 1));
                if (try vm.find(record, key)) |old| vm.heap.setItem(record, 2 * old + 1, v) else vm.heap.appendField(record, key, v);
            };
            return record;
        },
        .remove => switch (args[0].tag) {
            .record => {
                try vm.expectKey(args[1]);
                const i = try vm.find(args[0], args[1]) orelse return .null;
                return removeAt(vm, args[0], i, 2);
            },
            .list => {
                const i = try vm.expectWhole(args[1], "an index");
                if (i < 0 or i >= vm.heap.count(args[0])) return vm.raise("IndexError", "index {d} is out of range, the length is {d}", .{ i, vm.heap.count(args[0]) });
                return removeAt(vm, args[0], @intCast(i), 1);
            },
            else => return expected(vm, "remove", "a record or a list", args[0]),
        },

        .push => {
            _ = try expectList(vm, "push", args[0]);
            try vm.makeRoom(at, 1);
            vm.heap.append(args[0], args[1]);
            return args[0];
        },
        .pop => {
            const n = try expectList(vm, "pop", args[0]);
            return if (n == 0) .null else removeAt(vm, args[0], n - 1, 1);
        },
        .contains => switch (args[0].tag) {
            .record => {
                try vm.expectKey(args[1]);
                return .fromBool(try vm.find(args[0], args[1]) != null);
            },
            else => return .fromBool(try indexOf(vm, "contains", args) != null),
        },
        .index_of => return .fromInt(try indexOf(vm, "index_of", args) orelse -1),
        .slice => {
            const n: i64 = switch (args[0].tag) {
                .list => vm.heap.count(args[0]),
                .string => try charCount(vm, args[0]),
                else => return expected(vm, "slice", "a list or a string", args[0]),
            };
            const start = clampIndex(try vm.expectWhole(args[1], "the start of slice"), n);
            const wanted_end = if (count == 3 and args[2].tag != .null) try vm.expectWhole(args[2], "the end of slice") else n;
            const end = @max(start, clampIndex(wanted_end, n));
            if (args[0].tag == .string) return substring(vm, at, start, end);
            try vm.reserve(Heap.listWords(end - start));
            const list = try vm.heap.newList(.list, end - start);
            for (start..end) |i| vm.heap.append(list, vm.heap.item(args[0], @intCast(i)));
            return list;
        },
        .join => {
            _ = try expectList(vm, "join", args[0]);
            if (count == 2) _ = try expectString(vm, "join", args[1]);
            return buildString(vm, writeJoined, .{args});
        },
        .split => return split(vm, at),
        .trim => {
            const text = try expectString(vm, "trim", args[0]);
            try vm.charge(text.len / 16);
            const kept = std.mem.trim(u8, text, " \t\r\n");
            return copyBytes(vm, at, @intCast(@intFromPtr(kept.ptr) - @intFromPtr(text.ptr)), @intCast(kept.len));
        },
        .upper, .lower => {
            const n = (try expectString(vm, @tagName(builtin), args[0])).len;
            try vm.reserve(Heap.stringWords(n));
            const ref = try vm.heap.newString(n);
            const from = vm.heap.string(args[0]);
            for (vm.heap.bytesOf(ref), from) |*to, c| to.* = if (builtin == .upper) std.ascii.toUpper(c) else std.ascii.toLower(c);
            return vm.heap.finishString(ref);
        },
        .replace => {
            for (args) |arg| _ = try expectString(vm, "replace", arg);
            if (vm.heap.string(args[1]).len == 0) return vm.raise("ValueError", "replace needs a non-empty text to look for", .{});
            return buildString(vm, writeReplaced, .{args});
        },
        .repeat => {
            const text = try expectString(vm, "repeat", args[0]);
            const times = try vm.expectWhole(args[1], "the count of repeat");
            if (times < 0) return vm.raise("ValueError", "the count of repeat is negative", .{});
            const total = @as(u64, @intCast(times)) *| text.len;
            if (total > std.math.maxInt(u32)) return error.OutOfMemory;
            try vm.reserve(Heap.stringWords(total));
            const ref = try vm.heap.newString(total);
            const from = vm.heap.string(args[0]);
            const to = vm.heap.bytesOf(ref);
            for (0..if (total == 0) 0 else @intCast(times)) |i| @memcpy(to[i * from.len ..][0..from.len], from);
            return vm.heap.finishString(ref);
        },
        .starts_with, .ends_with => {
            const text = try expectString(vm, @tagName(builtin), args[0]);
            const part = try expectString(vm, @tagName(builtin), args[1]);
            try vm.charge(part.len / 64);
            return .fromBool(if (builtin == .starts_with) std.mem.startsWith(u8, text, part) else std.mem.endsWith(u8, text, part));
        },

        .sort => {
            _ = try expectList(vm, "sort", args[0]);
            return sort(vm, at, at);
        },
        .sort_keys => {
            const n = try expectList(vm, "sort_by", args[0]);
            // A callback may have changed the list since the keys were made.
            if (try expectList(vm, "sort_by", args[1]) != n) return vm.raise("ValueError", "the list changed while it was being sorted", .{});
            return sort(vm, at, at + 1);
        },
        .reverse => {
            const n = try expectList(vm, "reverse", args[0]);
            try vm.reserve(Heap.listWords(n));
            const list = try vm.heap.newList(.list, n);
            for (0..n) |i| vm.heap.append(list, vm.heap.item(args[0], @intCast(n - 1 - i)));
            return list;
        },
        .unique => {
            const n = try expectList(vm, "unique", args[0]);
            try vm.reserve(Heap.listWords(n));
            const list = try vm.heap.newList(.list, n);
            for (0..n) |i| {
                const item = vm.heap.item(args[0], @intCast(i));
                if (try position(vm, list, item) == null) vm.heap.append(list, item);
            }
            return list;
        },
        .flat => {
            const n = try expectList(vm, "flat", args[0]);
            try vm.charge(n);
            var total: u64 = 0;
            for (0..n) |i| {
                const item = vm.heap.item(args[0], @intCast(i));
                total += if (item.tag == .list) vm.heap.count(item) else 1;
            }
            try vm.reserve(Heap.listWords(total));
            const list = try vm.heap.newList(.list, total);
            for (0..n) |i| {
                const item = vm.heap.item(args[0], @intCast(i));
                if (item.tag != .list) {
                    vm.heap.append(list, item);
                } else for (0..vm.heap.count(item)) |j| vm.heap.append(list, vm.heap.item(item, @intCast(j)));
            }
            return list;
        },
        .range => {
            const first = try vm.expectWhole(args[0], "an argument of range");
            const start = if (count == 1) 0 else first;
            const end = if (count == 1) first else try vm.expectWhole(args[1], "the end of range");
            const step = if (count == 3) try vm.expectWhole(args[2], "the step of range") else 1;
            if (step == 0) return vm.raise("ValueError", "the step of range is 0", .{});
            const span: i128 = if (step > 0) @as(i128, end) - start else @as(i128, start) - end;
            const wanted: u128 = if (span <= 0) 0 else @intCast(@divFloor(span - 1, @abs(step)) + 1);
            if (wanted > vm.heap.words.len) return error.OutOfMemory;
            const n: usize = @intCast(wanted);
            try vm.reserve(Heap.listWords(n));
            const list = try vm.heap.newList(.list, n);
            for (0..n) |i| vm.heap.append(list, .fromInt(@intCast(start + @as(i128, step) * i)));
            return list;
        },

        .log => {
            const line = try buildString(vm, writeSpaced, .{args});
            // The line takes the place of an argument while the log grows.
            args[0] = line;
            const n = vm.heap.count(vm.log);
            if (n == vm.heap.room(vm.log)) {
                const room = @max(4, 2 * n);
                try vm.reserve(Heap.itemsWords(room));
                try vm.heap.grow(vm.log, room);
            }
            vm.heap.append(vm.log, args[0]);
            return .null;
        },
        .fail => {
            const text = if (args[0].tag == .string) args[0] else try buildString(vm, writeText, .{args});
            return vm.raise("Error", "{s}", .{vm.heap.string(text)});
        },
    }
}

fn expected(vm: *Vm, name: []const u8, what: []const u8, got: Value) error{Raise} {
    if (got.tag == .secret) return vm.raise("SecretEscape", "{s} cannot look into a secret handle; pass it to a capability that accepts one", .{name});
    return vm.raise("TypeError", "{s} needs {s}, got {s}", .{ name, what, got.typeName() });
}

fn expectString(vm: *Vm, name: []const u8, v: Value) Fault![]const u8 {
    return if (v.tag == .string) vm.heap.string(v) else expected(vm, name, "a string", v);
}

fn expectNumber(vm: *Vm, name: []const u8, v: Value) Fault!f64 {
    return if (isNumber(v)) machine.toFloat(v) else expected(vm, name, "a number", v);
}

fn expectList(vm: *Vm, name: []const u8, v: Value) Fault!u32 {
    return if (v.tag == .list) vm.heap.count(v) else expected(vm, name, "a list", v);
}

fn expectRecord(vm: *Vm, name: []const u8, v: Value) Fault!u32 {
    return if (v.tag == .record) vm.heap.count(v) else expected(vm, name, "a record", v);
}

fn typeValue(v: Value) Value {
    return switch (v.tag) {
        .null => .fromStatic("null"),
        .bool => .fromStatic("bool"),
        .int, .float => .fromStatic("number"),
        .string => .fromStatic("string"),
        .list => .fromStatic("list"),
        .record => .fromStatic("record"),
        .function, .closure => .fromStatic("function"),
        .secret => .fromStatic("secret"),
        .unassigned, .cell => .fromStatic("nothing"),
    };
}

// Numbers

fn roundWith(vm: *Vm, name: []const u8, v: Value, comptime how: enum { floor, ceil, round }) Fault!Value {
    const f = try expectNumber(vm, name, v);
    if (v.tag == .int) return v;
    const whole = switch (how) {
        .floor => @floor(f),
        .ceil => @ceil(f),
        .round => @round(f),
    };
    return if (wholeNumber(whole)) |i| .fromInt(i) else .fromFloat(whole);
}

/// Rounding a number correctly is slow if it has more digits than fit into 64
/// bits.
fn digitsCost(text: []const u8) u64 {
    var cost: u64 = 0;
    var run: usize = 0;
    for (text) |c| {
        run = if (std.ascii.isDigit(c) or c == '.') run + 1 else 0;
        if (run == 20) cost += 100;
    }
    return cost;
}

fn parseNumber(text: []const u8) ?Value {
    // The parsers of the standard library also take hex, `_`, `inf` and `nan`.
    if (text.len == 0) return null;
    for (text) |c| switch (c) {
        '0'...'9', '+', '-', '.', 'e', 'E' => {},
        else => return null,
    };
    if (std.fmt.parseInt(i64, text, 10)) |i| return .fromInt(i) else |_| {}
    const f = std.fmt.parseFloat(f64, text) catch return null;
    return if (std.math.isFinite(f)) .fromFloat(f) else null;
}

fn extreme(vm: *Vm, name: []const u8, args: []const Value, wanted: std.math.Order) Fault!Value {
    const list = args.len == 1;
    const n = if (list) try expectList(vm, name, args[0]) else @as(u32, @intCast(args.len));
    if (n == 0) return vm.raise("ValueError", "{s} of an empty list; check len(xs) > 0 first", .{name});
    var best = if (list) vm.heap.item(args[0], 0) else args[0];
    // Also rejects a single value that has no order.
    _ = try vm.compare(best, best);
    for (1..n) |i| {
        try vm.charge(1);
        const v = if (list) vm.heap.item(args[0], @intCast(i)) else args[i];
        if (try vm.compare(v, best) == wanted) best = v;
    }
    return best;
}

// Lists

fn removeAt(vm: *Vm, object: Value, index: u32, width: u32) Fault!Value {
    const n = vm.heap.count(object);
    try vm.charge((n - index) / 8);
    const removed = vm.heap.item(object, width * index + width - 1);
    for (width * index..width * (n - 1)) |i| {
        vm.heap.setItem(object, @intCast(i), vm.heap.item(object, @intCast(i + width)));
    }
    // A stale copy would keep its data alive.
    for (width * (n - 1)..width * n) |i| vm.heap.setItem(object, @intCast(i), .none);
    vm.heap.setCount(object, n - 1);
    return removed;
}

fn position(vm: *Vm, list: Value, wanted: Value) Fault!?u32 {
    for (0..vm.heap.count(list)) |i| {
        try vm.charge(1);
        if (try vm.equal(vm.heap.item(list, @intCast(i)), wanted, 0)) return @intCast(i);
    }
    return null;
}

fn indexOf(vm: *Vm, name: []const u8, args: []const Value) Fault!?u32 {
    if (args[0].tag == .list) return position(vm, args[0], args[1]);
    if (args[0].tag != .string) return expected(vm, name, "a list or a string", args[0]);
    const text = vm.heap.string(args[0]);
    const part = try expectString(vm, name, args[1]);
    try vm.charge(searchCost(text.len, part.len));
    const at = std.mem.find(u8, text, part) orelse return null;
    return if (vm.heap.stringIsAscii(args[0])) @intCast(at) else @intCast(std.unicode.utf8CountCodepoints(text[0..at]) catch unreachable);
}

/// The search of the standard library compares the whole part at each place in
/// the worst case, and prepares a table for each search.
fn searchCost(text: u64, part: u64) u64 {
    return text / 16 + (text -| part) *| part / 256;
}

/// Turns a script index, which may be negative, into one within `0..n`.
fn clampIndex(index: i64, n: i64) u32 {
    const i = if (index < 0) index +| n else index;
    return @intCast(std.math.clamp(i, 0, n));
}

/// Stable merge sort of the list at `at`, by the keys at `keys_at`.
fn sort(vm: *Vm, at: u32, keys_at: u32) Fault!Value {
    const n = vm.heap.count(vm.stack[at]);
    // Two orders of 32-bit indexes share one scratch object.
    const scratch_words = Heap.itemsWords(n);
    try vm.reserve(Heap.listWords(n) + scratch_words);
    const list = try vm.heap.newList(.list, n);
    if (n == 0) return list;
    const scratch = try vm.heap.newItems(n);
    const indexes = std.mem.bytesAsSlice(u32, std.mem.sliceAsBytes(vm.heap.words[scratch + 1 ..][0 .. 2 * n]));
    var from: []u32 = indexes[0..n];
    var to: []u32 = indexes[n..][0..n];
    for (from, 0..) |*index, i| index.* = @intCast(i);
    const keys = vm.stack[keys_at];
    _ = try vm.compare(vm.heap.item(keys, 0), vm.heap.item(keys, 0));
    var width: usize = 1;
    while (width < n) : (width *= 2) {
        var start: usize = 0;
        while (start < n) : (start += 2 * width) {
            const middle = @min(start + width, n);
            const end = @min(start + 2 * width, n);
            var left = start;
            var right = middle;
            for (to[start..end]) |*slot| {
                try vm.charge(1);
                const take_left = left < middle and (right == end or
                    try vm.compare(vm.heap.item(keys, from[left]), vm.heap.item(keys, from[right])) != .gt);
                slot.* = if (take_left) from[left] else from[right];
                if (take_left) left += 1 else right += 1;
            }
        }
        std.mem.swap([]u32, &from, &to);
    }
    for (from) |index| vm.heap.append(list, vm.heap.item(vm.stack[at], index));
    return list;
}

// Strings

/// Characters are Unicode code points.
pub fn charCount(vm: *Vm, v: Value) Fault!u32 {
    const text = vm.heap.string(v);
    if (v.isReference() and vm.heap.stringIsAscii(v)) return @intCast(text.len);
    try vm.charge(text.len / 16);
    return @intCast(std.unicode.utf8CountCodepoints(text) catch unreachable);
}

fn byteOffset(text: []const u8, char: u32) u32 {
    var seen: u32 = 0;
    for (text, 0..) |c, i| {
        if (c & 0xC0 == 0x80) continue;
        if (seen == char) return @intCast(i);
        seen += 1;
    }
    return @intCast(text.len);
}

/// Characters `start..end` of the string at stack index `at`.
pub fn substring(vm: *Vm, at: u32, start: u32, end: u32) Fault!Value {
    const text = vm.heap.string(vm.stack[at]);
    if (vm.stack[at].isReference() and vm.heap.stringIsAscii(vm.stack[at])) return copyBytes(vm, at, start, end - start);
    try vm.charge(text.len / 16);
    const first = byteOffset(text, start);
    return copyBytes(vm, at, first, byteOffset(text[first..], end - start));
}

fn copyBytes(vm: *Vm, at: u32, start: u32, len: u32) Fault!Value {
    try vm.reserve(Heap.stringWords(len));
    const ref = try vm.heap.newString(len);
    @memcpy(vm.heap.bytesOf(ref), vm.heap.string(vm.stack[at])[start..][0..len]);
    return vm.heap.finishString(ref);
}

fn split(vm: *Vm, at: u32) Fault!Value {
    const args = vm.stack[at..][0..2];
    const text = try expectString(vm, "split", args[0]);
    const separator = try expectString(vm, "split", args[1]);
    try vm.charge(searchCost(text.len, separator.len));
    var words: u64 = 0;
    var n: u64 = 0;
    var parts: Parts = .{ .text = text, .separator = separator };
    while (parts.next()) |part| {
        words += Heap.stringWords(part.len);
        n += 1;
        if (separator.len > 4) try vm.charge(8);
    }
    try vm.reserve(words + Heap.listWords(n));
    const list = try vm.heap.newList(.list, n);
    parts = .{ .text = vm.heap.string(args[0]), .separator = vm.heap.string(args[1]) };
    while (parts.next()) |part| {
        const ref = try vm.heap.newString(part.len);
        @memcpy(vm.heap.bytesOf(ref), part);
        vm.heap.append(list, vm.heap.finishString(ref));
    }
    return list;
}

/// Splits into characters if the separator is empty.
const Parts = struct {
    text: ?[]const u8,
    separator: []const u8,

    fn next(parts: *Parts) ?[]const u8 {
        const text = parts.text orelse return null;
        if (parts.separator.len == 0) {
            if (text.len == 0) return null;
            const n = std.unicode.utf8ByteSequenceLength(text[0]) catch unreachable;
            parts.text = text[n..];
            return text[0..n];
        }
        const at = std.mem.find(u8, text, parts.separator) orelse {
            parts.text = null;
            return text;
        };
        parts.text = text[at + parts.separator.len ..];
        return text[0..at];
    }
};

/// `+` on operands that are not both numbers.
pub fn plus(vm: *Vm) Fault!Value {
    const args = vm.stack[vm.sp - 2 ..][0..2];
    if (args[0].tag == .list and args[1].tag == .list) {
        const n = @as(u64, vm.heap.count(args[0])) + vm.heap.count(args[1]);
        try vm.reserve(Heap.listWords(n));
        const list = try vm.heap.newList(.list, n);
        for (args) |arg| for (0..vm.heap.count(arg)) |i| vm.heap.append(list, vm.heap.item(arg, @intCast(i)));
        return list;
    }
    for (args, 0..) |arg, i| {
        const other = args[1 - i];
        if (arg.tag == .secret) return raiseSecretText(vm);
        if (arg.tag == .string and (other.tag == .string or other.tag == .bool or isNumber(other))) return buildString(vm, writeParts, .{args});
    }
    const hint = if (args[0].tag == .string or args[1].tag == .string)
        "; write `text ${x}` in backticks, or str(x)"
    else if (args[0].tag == .record and args[1].tag == .record)
        "; use merge(a, b)"
    else if (args[0].tag == .list)
        "; use push(xs, x) or xs + [x]"
    else
        "";
    return vm.raise("TypeError", "`+` cannot join {s} and {s}{s}", .{ args[0].typeName(), args[1].typeName(), hint });
}

/// Joins the parts of a template on top of the stack.
pub fn concat(vm: *Vm, count: u32) Fault!void {
    const result = try buildString(vm, writeParts, .{vm.stack[vm.sp - count ..][0..count]});
    vm.sp -= count;
    vm.push(result);
}

fn raiseSecretText(vm: *Vm) error{Raise} {
    return vm.raise("SecretEscape", "a secret handle cannot become text; pass it to a capability that accepts one", .{});
}

const TextError = Fault || Writer.Error;

/// Runs `write` twice: to measure the text, and to write it into the heap.
/// `args` must point into the stack, not hold values, as the heap may move in
/// between.
fn buildString(vm: *Vm, comptime write: anytype, args: anytype) Fault!Value {
    var buffer: [64]u8 = undefined;
    var counter: Writer.Discarding = .init(&buffer);
    @call(.auto, write, .{ vm, &counter.writer } ++ args) catch |err| return textFault(err);
    const n = counter.fullCount();
    try vm.reserve(Heap.stringWords(n));
    const ref = try vm.heap.newString(n);
    var writer: Writer = .fixed(vm.heap.bytesOf(ref));
    @call(.auto, write, .{ vm, &writer } ++ args) catch |err| return textFault(err);
    return vm.heap.finishString(ref);
}

fn textFault(err: TextError) Fault {
    return switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => |fault| fault,
    };
}

/// The one value in `args` as text.
fn writeText(vm: *Vm, writer: *Writer, args: []const Value) TextError!void {
    if (args[0].tag != .string) return writeJson(vm, writer, args, 0, 0);
    const text = vm.heap.string(args[0]);
    try vm.charge(text.len / 32);
    try writer.writeAll(text);
}

fn writeParts(vm: *Vm, writer: *Writer, args: []const Value) TextError!void {
    for (0..args.len) |i| try writeText(vm, writer, args[i..]);
}

fn writeSpaced(vm: *Vm, writer: *Writer, args: []const Value) TextError!void {
    for (0..args.len) |i| {
        if (i != 0) try writer.writeByte(' ');
        try writeText(vm, writer, args[i..]);
    }
}

fn writeJoined(vm: *Vm, writer: *Writer, args: []const Value) TextError!void {
    for (0..vm.heap.count(args[0])) |i| {
        try vm.charge(1);
        if (i != 0 and args.len == 2) try writeText(vm, writer, args[1..]);
        const item = vm.heap.item(args[0], @intCast(i));
        try writeText(vm, writer, &.{item});
    }
}

fn writeReplaced(vm: *Vm, writer: *Writer, args: []const Value) TextError!void {
    const old = vm.heap.string(args[1]);
    const new = vm.heap.string(args[2]);
    var rest = vm.heap.string(args[0]);
    try vm.charge(searchCost(rest.len, old.len));
    while (std.mem.find(u8, rest, old)) |at| {
        try vm.charge((if (old.len > 4) @as(u64, 8) else 1) + new.len / 32);
        try writer.writeAll(rest[0..at]);
        try writer.writeAll(new);
        rest = rest[at + old.len ..];
    }
    try writer.writeAll(rest);
}

/// Writes `args[index]` as JSON.
fn writeJson(vm: *Vm, writer: *Writer, args: []const Value, index: usize, depth: u32) TextError!void {
    const v = args[index];
    try vm.charge(1);
    if (depth > host.MAX_DEPTH) return vm.raiseTooDeep();
    switch (v.tag) {
        .null => try writer.writeAll("null"),
        .bool => try writer.writeAll(if (v.boolean()) "true" else "false"),
        .int => try writer.print("{d}", .{v.int()}),
        .float => try host.writeFloat(v.float(), writer),
        .string => {
            const text = vm.heap.string(v);
            try vm.charge(text.len / 16);
            try host.writeString(text, writer);
        },
        .list => {
            try writer.writeByte('[');
            for (0..vm.heap.count(v)) |i| {
                if (i != 0) try writer.writeByte(',');
                try writeJson(vm, writer, &.{vm.heap.item(v, @intCast(i))}, 0, depth + 1);
            }
            try writer.writeByte(']');
        },
        .record => {
            try writer.writeByte('{');
            for (0..vm.heap.count(v)) |i| {
                if (i != 0) try writer.writeByte(',');
                const key = vm.heap.string(vm.heap.item(v, @intCast(2 * i)));
                try vm.charge(key.len / 16);
                try host.writeString(key, writer);
                try writer.writeByte(':');
                try writeJson(vm, writer, &.{vm.heap.item(v, @intCast(2 * i + 1))}, 0, depth + 1);
            }
            try writer.writeByte('}');
        },
        .secret => return raiseSecretText(vm),
        .function, .closure => return vm.raise("TypeError", "a function has no text form; call it, or use its result", .{}),
        .unassigned, .cell => return vm.raise("NameError", "this value was never set", .{}),
    }
}

fn fromJson(vm: *Vm, at: u32) Fault!Value {
    _ = try expectString(vm, "from_json", vm.stack[at]);
    // The parsed tree is built in the unused half of the heap. A collection
    // needs that half, and then the text is parsed again.
    while (true) {
        const text = vm.heap.string(vm.stack[at]);
        try vm.charge(text.len / 4 + digitsCost(text));
        var scratch: std.heap.FixedBufferAllocator = .init(std.mem.sliceAsBytes(vm.heap.spare));
        const data = host.parseJson(scratch.allocator(), text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NestingTooDeep => return vm.raiseTooDeep(),
            error.InvalidJson => return vm.raise("ValueError", "from_json got text that is not valid JSON", .{}),
        };
        const words = try vm.measure(data, 0);
        const ready = vm.heap.fits(words);
        try vm.reserve(words);
        if (ready) return vm.copyIn(data);
    }
}
