//! A map from names that a script or a caller chose.
//!
//! With a fixed hash seed, an author could pick names that all collide, and
//! every lookup would become a search. Nothing random is available here, and
//! results must not vary, so the seed is a digest of the whole text that the
//! names come from. Changing a name to make it collide changes the seed.

const std = @import("std");
const Allocator = std.mem.Allocator;
const SipHash = std.hash.SipHash64(1, 3);

pub const Seed = [SipHash.key_length]u8;

pub fn seedOf(text: []const u8) Seed {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
    return digest[0..SipHash.key_length].*;
}

pub fn NameMap(comptime V: type) type {
    return struct {
        map: Map = .empty,
        context: Context,

        const Self = @This();
        const Map = std.HashMapUnmanaged([]const u8, V, Context, 80);
        const Context = struct {
            seed: Seed,

            pub fn hash(context: Context, name: []const u8) u64 {
                return SipHash.toInt(name, &context.seed);
            }

            pub fn eql(_: Context, a: []const u8, b: []const u8) bool {
                return std.mem.eql(u8, a, b);
            }
        };

        pub fn init(seed: Seed) Self {
            return .{ .context = .{ .seed = seed } };
        }

        pub fn getOrPut(self: *Self, gpa: Allocator, name: []const u8) Allocator.Error!Map.GetOrPutResult {
            return self.map.getOrPutContext(gpa, name, self.context);
        }

        pub fn put(self: *Self, gpa: Allocator, name: []const u8, value: V) Allocator.Error!void {
            return self.map.putContext(gpa, name, value, self.context);
        }

        pub fn get(self: *const Self, name: []const u8) ?V {
            return self.map.getContext(name, self.context);
        }

        pub fn getPtr(self: *const Self, name: []const u8) ?*V {
            return self.map.getPtrContext(name, self.context);
        }

        pub fn contains(self: *const Self, name: []const u8) bool {
            return self.map.containsContext(name, self.context);
        }

        pub fn remove(self: *Self, name: []const u8) bool {
            return self.map.removeContext(name, self.context);
        }
    };
}

test NameMap {
    const gpa = std.testing.allocator;
    var names: NameMap(u32) = .init(seedOf("text"));
    defer names.map.deinit(gpa);
    try names.put(gpa, "a", 1);
    try std.testing.expect(!(try names.getOrPut(gpa, "b")).found_existing);
    names.getPtr("b").?.* = 2;
    try std.testing.expectEqual(2, names.get("b"));
    try std.testing.expect(names.remove("a") and !names.contains("a"));
}
