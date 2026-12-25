//! The `turret` program. It serves the showcase, whose tools are mocks, so
//! that everything can be tried without an account anywhere. A host copies
//! this file and passes its own structs.

const std = @import("std");
const turret = @import("turret");
const showcase = @import("showcase");

pub fn main(init: std.process.Init) !u8 {
    var state: showcase.State = .{ .gpa = init.gpa };
    defer state.deinit();
    var secrets = try showcase.secrets(init.gpa);
    defer secrets.deinit();
    return turret.mcp.main(init, .{
        .name = "turret",
        .about =
        \\
        \\This build serves 50 mock tools that keep everything in memory: build, test, deploy,
        \\git, search, storage and secrets. To serve your own, see src/main.zig.
        \\
        ,
        .engine = .{
            .gpa = init.gpa,
            .registry = showcase.tools,
            .secrets = &secrets,
            .context = .of(&state),
        },
    });
}
