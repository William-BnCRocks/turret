//! Compiles and runs a script without an operating system. Build it with
//! `zig build check-wasm`.

const std = @import("std");
const turret = @import("turret");

const signatures = [_]turret.types.Signature{.{
    .name = "host.ask",
    .params = &.{.{ .name = "question", .type = .string }},
    .returns = .string,
}};

var memory: [4 << 20]u8 = undefined;
var input: [64 << 10]u8 = undefined;
var output: [64 << 10]u8 = undefined;

export fn inputPointer() [*]u8 {
    return &input;
}

export fn outputPointer() [*]u8 {
    return &output;
}

/// Runs the script in `input` until it ends or calls `host.ask`. Returns the
/// size of the result, or of the snapshot, in `output`; or 0 on failure.
export fn run(len: usize) usize {
    return runScript(len) catch 0;
}

/// Continues a snapshot in `input` with the text after it as the answer.
export fn answer(snapshot_len: usize, text_len: usize) usize {
    return resumeScript(snapshot_len, text_len) catch 0;
}

const limits: turret.vm.Limits = .{ .memory = 256 << 10, .stack = 1024, .frames = 64 };

fn compile(arena: std.mem.Allocator, source: []const u8) !*const turret.bytecode.Module {
    const module = try arena.create(turret.bytecode.Module);
    module.* = switch (try turret.compiler.compile(arena, source, &signatures)) {
        .module => |m| m,
        .failed => return error.InvalidScript,
    };
    return module;
}

fn runScript(len: usize) !usize {
    var buffer: std.heap.FixedBufferAllocator = .init(&memory);
    const arena = buffer.allocator();
    if (len > input.len) return error.TooLong;
    var vm: turret.vm.Vm = try .init(arena, try compile(arena, input[0..len]), limits);
    return advance(arena, &vm);
}

fn resumeScript(snapshot_len: usize, text_len: usize) !usize {
    var buffer: std.heap.FixedBufferAllocator = .init(&memory);
    const arena = buffer.allocator();
    if (snapshot_len > input.len or text_len > input.len - snapshot_len) return error.TooLong;
    const opened = try turret.snapshot.open(input[0..snapshot_len], null);
    const module = try compile(arena, opened.source);
    var vm = try turret.snapshot.thaw(arena, opened, module, &signatures, "answer", limits);
    try vm.reply(.{ .string = input[snapshot_len..][0..text_len] });
    return advance(arena, &vm);
}

fn advance(arena: std.mem.Allocator, vm: *turret.vm.Vm) !usize {
    var writer: std.Io.Writer = .fixed(&output);
    switch (try vm.run(arena)) {
        .done => |data| try turret.data.writeJson(data, &writer),
        .call => try writer.writeAll(try turret.snapshot.freeze(arena, vm, &signatures, "answer", null)),
    }
    return writer.buffered().len;
}
