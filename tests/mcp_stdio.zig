//! Drives the real program over pipes, the way a client does.

const std = @import("std");
const turret = @import("turret");
const Data = turret.data.Data;
const Io = std.Io;
const testing = std.testing;
const io = testing.io;

const Client = struct {
    arena: std.mem.Allocator,
    child: std.process.Child,
    reader: Io.File.Reader,

    fn start(arena: std.mem.Allocator, state_dir: []const u8) !Client {
        const child = try std.process.spawn(io, .{
            .argv = &.{ @import("options").exe, "--state-dir", state_dir },
            .stdin = .pipe,
            .stdout = .pipe,
        });
        return .{
            .arena = arena,
            .child = child,
            .reader = child.stdout.?.readerStreaming(io, try arena.alloc(u8, 1 << 20)),
        };
    }

    fn send(c: *Client, line: []const u8) !void {
        try c.child.stdin.?.writeStreamingAll(io, line);
        try c.child.stdin.?.writeStreamingAll(io, "\n");
    }

    fn receive(c: *Client) ![]const u8 {
        return c.arena.dupe(u8, (try c.reader.interface.takeDelimiter('\n')).?);
    }

    fn request(c: *Client, method: []const u8, params: Data) !Data {
        var line: Io.Writer.Allocating = .init(c.arena);
        try turret.data.writeJson(.{ .record = &.{
            .{ .name = "jsonrpc", .value = .{ .string = "2.0" } },
            .{ .name = "id", .value = .{ .string = method } },
            .{ .name = "method", .value = .{ .string = method } },
            .{ .name = "params", .value = params },
        } }, &line.writer);
        try c.send(line.written());
        const answer = try turret.data.parseJson(c.arena, try c.receive());
        try testing.expectEqualStrings(method, answer.get("id").?.string);
        return answer.get("result").?;
    }

    /// Returns the first text of the result.
    fn call(c: *Client, tool: []const u8, args: []const Data.Field, is_error: bool) ![]const u8 {
        const result = try c.request("tools/call", .{ .record = &.{
            .{ .name = "name", .value = .{ .string = tool } },
            .{ .name = "arguments", .value = .{ .record = args } },
        } });
        const text = result.get("content").?.list[0].get("text").?.string;
        if ((result.get("isError") != null) != is_error) {
            std.debug.print("{s}\n", .{text});
            return error.UnexpectedResult;
        }
        return text;
    }
};

test "a session over stdio, with a restart in the middle" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const state_dir = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/state", .{&tmp.sub_path});

    var handle: []const u8 = undefined;
    {
        var client: Client = try .start(arena, state_dir);
        // The process is killed while a script is suspended.
        defer client.child.kill(io);

        const hello = try client.request("initialize", .{ .record = &.{
            .{ .name = "protocolVersion", .value = .{ .string = "2025-06-18" } },
            .{ .name = "capabilities", .value = .{ .record = &.{} } },
        } });
        try testing.expectEqualStrings("2025-06-18", hello.get("protocolVersion").?.string);
        try testing.expectEqualStrings("turret", hello.get("serverInfo").?.get("name").?.string);
        try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");

        try client.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}");
        const list = try client.receive();
        try testing.expect(list.len < 2000);

        const found = try client.call("discover", &.{.{ .name = "query", .value = .{ .string = "deploy.release" } }}, false);
        try testing.expect(std.mem.startsWith(u8, found, "deploy.release({ environment: \"dev\"|\"staging\"|\"production\", version: string, token: secret })"));

        // Bad lines get an error each, and the server goes on.
        const long = try arena.alloc(u8, turret.mcp.MAX_LINE + 10);
        @memset(long, ' ');
        long[0] = '{';
        for ([_][2][]const u8{
            .{ "not json", "-32700" },
            .{ "[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}]", "-32600" },
            .{ "\xff\xfe", "-32700" },
            .{ long, "-32600" },
            .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/run\"}", "-32601" },
        }) |bad| {
            try client.send(bad[0]);
            try testing.expect(std.mem.find(u8, try client.receive(), bad[1]) != null);
        }

        const chained = try client.call("exec", &.{.{ .name = "script", .value = .{
            .string =
            \\let failed = test.results({ suite: "integration" }).failures
            \\let why = failed.map(name => test.explain({ name }))
            \\let commit = git.show({ sha: "90fe1c5" })
            \\let owner = git.blame({ file: commit.files[0] }).author
            \\let hits = search.code({ text: "login" })
            \\storage.put({ key: "why", text: why.join("; ") })
            \\let health = deploy.health({ environment: "production" })
            \\return { owner, hits: len(hits), why: storage.get({ key: "why" }), healthy: health.healthy }
            ,
        } }}, false);
        try testing.expectEqualStrings("{\"owner\":\"ana\",\"hits\":1,\"why\":\"expected 3 attempts, got 1; timeout after 30 s\",\"healthy\":true}", chained);

        const wrong = try client.call("exec", &.{.{ .name = "script", .value = .{ .string = "git.lgo()" } }}, true);
        try testing.expect(std.mem.find(u8, wrong, "git.log") != null);

        const suspended = try client.call("exec", &.{.{ .name = "script", .value = .{
            .string =
            \\let done = []
            \\for target in ["api", "web"] {
            \\  if target == "web" { push(done, build.run({ target }).artifact) } else { push(done, target) }
            \\}
            \\done
            ,
        } }}, false);
        const event = try turret.data.parseJson(arena, suspended);
        try testing.expectEqualStrings("build.run", event.get("suspended").?.string);
        try testing.expectEqualStrings("build:web", event.get("wait_key").?.string);
        handle = event.get("snapshot").?.string;
    }

    var client: Client = try .start(arena, state_dir);
    defer client.child.kill(io);
    const value = try turret.data.parseJson(arena,
        \\{"id":"build-web-1","target":"web","status":"passed","seconds":1,"artifact":"web-1.tar.gz"}
    );
    const good = [_]Data.Field{
        .{ .name = "snapshot", .value = .{ .string = handle } },
        .{ .name = "wait_key", .value = .{ .string = "build:web" } },
        .{ .name = "value", .value = value },
    };
    var bad = good;
    bad[1].value = .{ .string = "build:api" };
    _ = try client.call("resume", &bad, true);
    bad = good;
    bad[2].value = .{ .string = "passed" };
    _ = try client.call("resume", &bad, true);
    try testing.expectEqualStrings("[\"api\",\"web-1.tar.gz\"]", try client.call("resume", &good, false));
    _ = try client.call("resume", &good, true);
}
