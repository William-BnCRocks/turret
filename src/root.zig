//! turret: a confined, resumable script engine for tool-calling agents.

pub const data = @import("data.zig");
pub const names = @import("names.zig");
pub const diagnostic = @import("diagnostic.zig");
pub const types = @import("types.zig");
pub const builtins = @import("builtins.zig");
pub const bytecode = @import("bytecode.zig");
pub const value = @import("value.zig");
pub const compiler = @import("compiler.zig");
pub const vm = @import("vm.zig");
pub const snapshot = @import("snapshot.zig");
pub const registry = @import("registry.zig");
pub const engine = @import("engine.zig");
pub const mcp = @import("mcp.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
