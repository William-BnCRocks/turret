//! The functions every script can call, as `name(x, ...)` or `x.name(...)`.

const std = @import("std");

pub const Builtin = enum(u8) {
    len,
    str,
    num,
    type,
    to_json,
    from_json,
    floor,
    ceil,
    round,
    abs,
    sqrt,
    min,
    max,
    sum,
    keys,
    values,
    entries,
    has,
    get,
    merge,
    remove,
    push,
    pop,
    contains,
    index_of,
    slice,
    join,
    split,
    trim,
    upper,
    lower,
    replace,
    repeat,
    starts_with,
    ends_with,
    sort,
    reverse,
    unique,
    flat,
    range,
    log,
    fail,
    /// Sorts the first list by the second. Only the prelude calls it.
    sort_keys,

    pub const Info = struct { min: u8, max: u8, signature: []const u8 };

    /// Upper bound of a variable number of arguments.
    pub const VARIADIC = 32;

    pub fn info(b: Builtin) Info {
        return switch (b) {
            .len => .{ .min = 1, .max = 1, .signature = "len(x) -> number of items, fields or characters" },
            .str => .{ .min = 1, .max = 1, .signature = "str(x) -> text of x, JSON for lists and records" },
            .num => .{ .min = 1, .max = 1, .signature = "num(text) -> number, or null if text is not a number" },
            .type => .{ .min = 1, .max = 1, .signature = "type(x) -> \"null\"|\"bool\"|\"number\"|\"string\"|\"list\"|\"record\"|\"function\"|\"secret\"" },
            .to_json => .{ .min = 1, .max = 1, .signature = "to_json(x) -> string" },
            .from_json => .{ .min = 1, .max = 1, .signature = "from_json(text) -> value" },
            .floor => .{ .min = 1, .max = 1, .signature = "floor(x) -> whole number" },
            .ceil => .{ .min = 1, .max = 1, .signature = "ceil(x) -> whole number" },
            .round => .{ .min = 1, .max = 2, .signature = "round(x, digits = 0) -> number" },
            .abs => .{ .min = 1, .max = 1, .signature = "abs(x) -> number" },
            .sqrt => .{ .min = 1, .max = 1, .signature = "sqrt(x) -> number" },
            .min => .{ .min = 1, .max = VARIADIC, .signature = "min(list) or min(a, b, ...) -> smallest" },
            .max => .{ .min = 1, .max = VARIADIC, .signature = "max(list) or max(a, b, ...) -> largest" },
            .sum => .{ .min = 1, .max = 1, .signature = "sum(list) -> number" },
            .keys => .{ .min = 1, .max = 1, .signature = "keys(record) -> list of strings" },
            .values => .{ .min = 1, .max = 1, .signature = "values(record) -> list" },
            .entries => .{ .min = 1, .max = 1, .signature = "entries(record) -> list of { key, value }" },
            .has => .{ .min = 2, .max = 2, .signature = "has(record, key) -> bool" },
            .get => .{ .min = 2, .max = 3, .signature = "get(record_or_list, key, default = null) -> value" },
            .merge => .{ .min = 2, .max = VARIADIC, .signature = "merge(a, b, ...) -> new record, later fields win" },
            .remove => .{ .min = 2, .max = 2, .signature = "remove(record_or_list, key_or_index) -> removed value" },
            .push => .{ .min = 2, .max = 2, .signature = "push(list, x) -> the same list" },
            .pop => .{ .min = 1, .max = 1, .signature = "pop(list) -> last item, or null if empty" },
            .contains => .{ .min = 2, .max = 2, .signature = "contains(list_or_string, x) -> bool" },
            .index_of => .{ .min = 2, .max = 2, .signature = "index_of(list_or_string, x) -> index, or -1" },
            .slice => .{ .min = 2, .max = 3, .signature = "slice(list_or_string, start, end = len) -> part; negative counts from the end" },
            .join => .{ .min = 1, .max = 2, .signature = "join(list, separator = \"\") -> string" },
            .split => .{ .min = 2, .max = 2, .signature = "split(text, separator) -> list of strings" },
            .trim => .{ .min = 1, .max = 1, .signature = "trim(text) -> string" },
            .upper => .{ .min = 1, .max = 1, .signature = "upper(text) -> string" },
            .lower => .{ .min = 1, .max = 1, .signature = "lower(text) -> string" },
            .replace => .{ .min = 3, .max = 3, .signature = "replace(text, old, new) -> string with every old replaced" },
            .repeat => .{ .min = 2, .max = 2, .signature = "repeat(text, count) -> string" },
            .starts_with => .{ .min = 2, .max = 2, .signature = "starts_with(text, prefix) -> bool" },
            .ends_with => .{ .min = 2, .max = 2, .signature = "ends_with(text, suffix) -> bool" },
            .sort => .{ .min = 1, .max = 1, .signature = "sort(list) -> new list; use sort_by(list, x => key) for records" },
            .reverse => .{ .min = 1, .max = 1, .signature = "reverse(list) -> new list" },
            .unique => .{ .min = 1, .max = 1, .signature = "unique(list) -> new list without repeats" },
            .flat => .{ .min = 1, .max = 1, .signature = "flat(list of lists) -> list" },
            .range => .{ .min = 1, .max = 3, .signature = "range(end) or range(start, end, step = 1) -> list" },
            .log => .{ .min = 1, .max = VARIADIC, .signature = "log(x, ...) -> null; adds a line to the output" },
            .fail => .{ .min = 1, .max = 1, .signature = "fail(message) -> stops with an error that `catch` can handle" },
            .sort_keys => .{ .min = 2, .max = 2, .signature = "" },
        };
    }

    /// Finds a builtin by the name a script uses.
    pub fn find(name: []const u8) ?Builtin {
        const b = std.meta.stringToEnum(Builtin, name) orelse return null;
        return if (b == .sort_keys) null else b;
    }
};

/// Functions written in the language itself, so that a callback may suspend.
/// Only the ones a script uses become part of its program.
pub const prelude = [_]Prelude{
    .{ .name = "map", .signature = "map(list, x => ...) -> new list", .params = 2, .source =
    \\fn map(xs, f) { let out = []; for i, x in xs { push(out, f(x, i)) } return out }
    },
    .{ .name = "filter", .signature = "filter(list, x => bool) -> new list", .params = 2, .source =
    \\fn filter(xs, f) { let out = []; for i, x in xs { if f(x, i) { push(out, x) } } return out }
    },
    .{ .name = "reduce", .signature = "reduce(list, (total, x) => ..., start) -> value", .params = 3, .source =
    \\fn reduce(xs, f, start) { let total = start; for i, x in xs { total = f(total, x, i) } return total }
    },
    .{ .name = "find", .signature = "find(list, x => bool) -> first match, or null", .params = 2, .source =
    \\fn find(xs, f) { for i, x in xs { if f(x, i) { return x } } return null }
    },
    .{ .name = "any", .signature = "any(list, x => bool) -> bool", .params = 2, .source =
    \\fn any(xs, f) { for i, x in xs { if f(x, i) { return true } } return false }
    },
    .{ .name = "all", .signature = "all(list, x => bool) -> bool", .params = 2, .source =
    \\fn all(xs, f) { for i, x in xs { if !f(x, i) { return false } } return true }
    },
    .{ .name = "sort_by", .signature = "sort_by(list, x => key) -> new list, smallest key first", .params = 2, .source =
    \\fn sort_by(xs, f) { let keys = []; for i, x in xs { push(keys, f(x, i)) } return sort_keys(xs, keys) }
    },
    .{ .name = "group_by", .signature = "group_by(list, x => key) -> record of lists", .params = 2, .source =
    \\fn group_by(xs, f) { let out = {}; for i, x in xs { let k = str(f(x, i)); if !has(out, k) { out[k] = [] } push(out[k], x) } return out }
    },
};

pub const Prelude = struct { name: []const u8, signature: []const u8, params: u8, source: []const u8 };

pub fn findPrelude(name: []const u8) ?*const Prelude {
    for (&prelude) |*p| if (std.mem.eql(u8, p.name, name)) return p;
    return null;
}
