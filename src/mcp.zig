//! A Model Context Protocol server with three tools, however many
//! capabilities the registry has.
//!
//! `Server.handle` turns one line into at most one line and knows nothing of
//! transports. `serve` connects it to a reader and a writer, and `main` is a
//! complete program for a host:
//!
//! ```
//! pub fn main(init: std.process.Init) !u8 {
//!     return turret.mcp.main(init, .{
//!         .name = "files",
//!         .engine = .{ .gpa = init.gpa, .registry = .init(.{ .files = Files }) },
//!     });
//! }
//! ```

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Reader = Io.Reader;
const Writer = Io.Writer;
const data_module = @import("data.zig");
const Data = data_module.Data;
const engine_module = @import("engine.zig");
const Engine = engine_module.Engine;
const Limits = engine_module.Limits;
const registry_module = @import("registry.zig");

/// Longest accepted line. A script of the largest size fits, escapes included.
pub const MAX_LINE = 2 << 20;

/// Newest first. The first one is offered to clients that ask for others.
const PROTOCOL_VERSIONS = [_][]const u8{ "2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05" };

const INSTRUCTIONS = "Do multi-step work in one script: discover the tools, then exec a script that calls them and returns only what you need.";

const DISCOVER_DESCRIPTION = "Find tools that scripts can call. \"\" lists all names; a namespace, `ns.tool` or search words show signatures.";

/// Teaches the language, since a model sees nothing else of it. A host with a
/// server of its own puts this into the description of its exec tool.
pub const LANGUAGE =
    \\The language is JS-like, but synchronous:
    \\let x = 1; x += 1; fn f(a) { return a }; x => x.id; `n=${x}`; c ? a : b; a ?? b; r?.k
    \\if c { } else if d { } else { }; while c { }; for x in list { }; for k, v in record { }; for i in 0..9 { }
    \\try { } catch e { e.message }; fail("msg")
    \\Conditions must be bool. Reading a missing field is an error; use r?.k, r[k] ?? 0. `+` joins strings and lists. No classes, imports, regex or spread.
    \\Tools take one record: ns.tool({ k: 1 }). Functions, f(x) or x.f(): len str num to_json from_json keys values entries has get merge remove push pop slice index_of contains join split trim upper lower replace starts_with ends_with sort reverse unique flat range sum min max round map filter reduce find any all sort_by group_by log
;

const EXEC_DESCRIPTION = "Run a script that calls tools, and get its result as JSON. Look the tools up with discover first. " ++
    LANGUAGE ++ "\nExample:\n" ++ EXAMPLE;

const EXAMPLE =
    \\let bad = ci.runs({ branch: "main" }).filter(r => r.status == "failed")
    \\for r in bad { ci.retry({ id: r.id }) }
    \\return { count: len(bad), ids: bad.map(r => r.id) }
;

const RESUME_DESCRIPTION = "Continue a suspended script once the event it waits for has happened.";

const DiscoverArgs = struct { query: []const u8 = "" };
const ExecArgs = struct { script: []const u8, gas: ?u64 = null, memory: ?u32 = null };
const ResumeArgs = struct { snapshot: []const u8, wait_key: []const u8, value: Data = .null, @"error": ?[]const u8 = null };

const TOOLS = [_]struct {
    name: []const u8,
    description: []const u8,
    /// JSON, and the members of the tool that follow the schema.
    schema: []const u8,
}{
    .{ .name = "discover", .description = DISCOVER_DESCRIPTION, .schema =
    \\{"type":"object","properties":{"query":{"type":"string"}}},"annotations":{"readOnlyHint":true}
    },
    .{ .name = "exec", .description = EXEC_DESCRIPTION, .schema =
    \\{"type":"object","properties":{"script":{"type":"string"},"gas":{"type":"integer"},"memory":{"type":"integer"}},"required":["script"]}
    },
    .{ .name = "resume", .description = RESUME_DESCRIPTION, .schema =
    \\{"type":"object","properties":{"snapshot":{"type":"string"},"wait_key":{"type":"string"},"value":{"description":"Result of the awaited tool"},"error":{"type":"string","description":"Or why it failed"}},"required":["snapshot","wait_key"]}
    },
};

const Code = enum(i32) { parse = -32700, request = -32600, method = -32601, params = -32602, internal = -32603 };

const Error = error{ OutOfMemory, WriteFailed };

pub const Server = struct {
    engine: Engine,
    store: Store,
    name: []const u8,
    version: []const u8,

    /// Answers one message, or returns null if it needs no answer. The answer
    /// is one line without its end, allocated from `arena`.
    pub fn handle(s: *Server, arena: Allocator, line: []const u8) error{OutOfMemory}!?[]const u8 {
        var out: Writer.Allocating = .init(arena);
        // The writer only fails when the arena does.
        const answered = s.respond(arena, line, &out.writer) catch return error.OutOfMemory;
        return if (answered) out.written() else null;
    }

    fn respond(s: *Server, arena: Allocator, line: []const u8, out: *Writer) Error!bool {
        const message = data_module.parseJson(arena, line) catch |err| return switch (err) {
            error.OutOfMemory => |oom| oom,
            error.InvalidJson => reject(out, .null, .parse, "the message is not valid JSON"),
            error.NestingTooDeep => reject(out, .null, .parse, "the message is nested too deeply"),
        };
        if (message == .list) return reject(out, .null, .request, "batches are not supported; send one message per line");
        if (message != .record) return reject(out, .null, .request, "a message must be an object");

        const given_id = message.get("id");
        const id = given_id orelse .null;
        const usable = switch (id) {
            .null, .string, .int => true,
            // Past this, the number would not come back the way it was sent.
            .float => |f| @abs(f) < 1 << 53,
            else => false,
        };
        if (!usable) return reject(out, .null, .request, "the id must be a string or a number");
        const version = message.get("jsonrpc") orelse .null;
        if (version != .string or !std.mem.eql(u8, version.string, "2.0")) return reject(out, id, .request, "`jsonrpc` must be \"2.0\"");
        const method = message.get("method") orelse {
            // An answer to a request this server never sent.
            if (message.get("result") != null or message.get("error") != null) return false;
            return reject(out, id, .request, "`method` is missing");
        };
        if (method != .string) return reject(out, id, .request, "`method` must be a string");
        if (given_id == null) return false;
        const params = message.get("params") orelse Data{ .record = &.{} };
        if (params != .record) return reject(out, id, .params, "`params` must be an object");

        const Method = enum { initialize, ping, @"tools/list", @"tools/call" };
        switch (std.meta.stringToEnum(Method, method.string) orelse return reject(out, id, .method, "this method does not exist")) {
            .initialize => {
                const wanted = params.get("protocolVersion") orelse .null;
                if (wanted != .string) return reject(out, id, .params, "`protocolVersion` must be a string");
                try begin(out, id);
                try s.initialize(wanted.string, out);
            },
            .ping => {
                try begin(out, id);
                try out.writeAll("{}");
            },
            .@"tools/list" => {
                try begin(out, id);
                try listTools(out);
            },
            .@"tools/call" => {
                const name = params.get("name") orelse .null;
                if (name != .string) return reject(out, id, .params, "`name` must be a string");
                const Tool = enum { discover, exec, @"resume" };
                const tool = std.meta.stringToEnum(Tool, name.string) orelse
                    return reject(out, id, .params, "unknown tool; the tools are discover, exec and resume");
                const args = params.get("arguments") orelse Data{ .record = &.{} };
                if (args != .record) return reject(out, id, .params, "`arguments` must be an object");
                try begin(out, id);
                // A model can correct wrong arguments only if it sees them as
                // the result of the tool.
                var problem: Writer.Allocating = .init(arena);
                const called = switch (tool) {
                    .discover => s.discover(arena, args, &problem.writer, out),
                    .exec => s.exec(arena, args, &problem.writer, out),
                    .@"resume" => s.@"resume"(arena, args, &problem.writer, out),
                };
                called catch |err| switch (err) {
                    error.TypeMismatch => try fail(out, problem.written()),
                    else => |e| return e,
                };
            },
        }
        try out.writeByte('}');
        return true;
    }

    fn initialize(s: *Server, wanted: []const u8, out: *Writer) Writer.Error!void {
        const version = for (PROTOCOL_VERSIONS) |known| {
            if (std.mem.eql(u8, known, wanted)) break known;
        } else PROTOCOL_VERSIONS[0];
        try out.print("{{\"protocolVersion\":\"{s}\",\"capabilities\":{{\"tools\":{{}}}},\"serverInfo\":{{\"name\":", .{version});
        try data_module.writeString(s.name, out);
        try out.writeAll(",\"version\":");
        try data_module.writeString(s.version, out);
        try out.writeAll("},\"instructions\":");
        try data_module.writeString(INSTRUCTIONS, out);
        try out.writeByte('}');
    }

    const CallError = Error || error{TypeMismatch};

    fn discover(s: *Server, arena: Allocator, data: Data, problem: *Writer, out: *Writer) CallError!void {
        const args = try registry_module.read(DiscoverArgs, arena, data, problem);
        var text: Writer.Allocating = .init(arena);
        try s.engine.registry.discover(args.query, &text.writer);
        try finish(out, &.{text.written()}, false, null);
    }

    fn exec(s: *Server, arena: Allocator, data: Data, problem: *Writer, out: *Writer) CallError!void {
        const args = try registry_module.read(ExecArgs, arena, data, problem);
        const default: Limits = .{};
        return s.report(arena, out, try s.engine.exec(arena, args.script, .{
            .gas = args.gas orelse default.gas,
            .memory = args.memory orelse default.memory,
        }));
    }

    fn @"resume"(s: *Server, arena: Allocator, data: Data, problem: *Writer, out: *Writer) CallError!void {
        const args = try registry_module.read(ResumeArgs, arena, data, problem);
        if (args.@"error" != null and args.value != .null) return fail(out, "pass either `value` or `error`, not both");
        const unknown = "no script is suspended under this snapshot; it was resumed already, has expired, or the handle is mistyped";
        const id = Store.parseId(args.snapshot) orelse return fail(out, unknown);
        const bytes = try s.store.load(arena, id) orelse return fail(out, unknown);
        const answer: engine_module.Answer = if (args.@"error") |reason| .{ .failed = reason } else .{ .value = args.value };
        var opened = try s.engine.open(arena, bytes, args.wait_key, answer);
        switch (opened) {
            .rejected => |reason| return fail(out, reason),
            .session => |*session| {
                defer session.deinit();
                // Before the script continues, so that nothing can run twice.
                if (!s.store.take(id)) return fail(out, unknown);
                return s.report(arena, out, try session.run(arena));
            },
        }
    }

    fn report(s: *Server, arena: Allocator, out: *Writer, result: engine_module.Report) Error!void {
        var texts: std.ArrayList([]const u8) = .empty;
        var is_error = false;
        switch (result.outcome) {
            .done => |json| try texts.append(arena, json),
            .failed => |text| {
                is_error = true;
                try texts.append(arena, text);
            },
            .suspended => |suspended| if (try s.store.put(suspended.snapshot)) |id| {
                var text: Writer.Allocating = .init(arena);
                try text.writer.print("{{\"suspended\":\"{s}\",\"snapshot\":\"{s}\",\"wait_key\":", .{ suspended.capability.name, &id });
                try data_module.writeString(suspended.wait_key, &text.writer);
                try text.writer.writeByte('}');
                try texts.append(arena, text.written());
                try texts.append(arena, try std.fmt.allocPrint(arena, "The script waits for `{s}`. When that is ready, call resume with this " ++
                    "snapshot and wait_key, and `value` of type {f}, or `error` if it failed.", .{ suspended.capability.name, suspended.capability.returns }));
            } else {
                is_error = true;
                try texts.append(arena, try std.fmt.allocPrint(arena, "The script waits for `{s}`, but its state could not be saved, so it cannot " ++
                    "be resumed. Everything before that call has run.", .{suspended.capability.name}));
            },
        }
        if (result.logs.len != 0) try texts.append(arena, try std.fmt.allocPrint(arena, "log:\n{s}", .{try std.mem.join(arena, "\n", result.logs)}));
        return finish(out, texts.items, is_error, result.gas_used);
    }
};

fn begin(out: *Writer, id: Data) Writer.Error!void {
    try out.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    data_module.writeJson(id, out) catch return error.WriteFailed;
    try out.writeAll(",\"result\":");
}

/// Writes a protocol error. Returns true, since there is an answer.
fn reject(out: *Writer, id: Data, code: Code, message: []const u8) Writer.Error!bool {
    try out.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    data_module.writeJson(id, out) catch return error.WriteFailed;
    try out.print(",\"error\":{{\"code\":{d},\"message\":", .{@backingInt(code)});
    try data_module.writeString(message, out);
    try out.writeAll("}}");
    return true;
}

fn listTools(out: *Writer) Writer.Error!void {
    try out.writeAll("{\"tools\":[");
    for (TOOLS, 0..) |tool, i| {
        try out.print("{s}{{\"name\":\"{s}\",\"description\":", .{ if (i == 0) "" else ",", tool.name });
        try data_module.writeString(tool.description, out);
        try out.print(",\"inputSchema\":{s}}}", .{tool.schema});
    }
    try out.writeAll("]}");
}

fn fail(out: *Writer, text: []const u8) Writer.Error!void {
    return finish(out, &.{text}, true, null);
}

/// Writes the result of a tool.
fn finish(out: *Writer, texts: []const []const u8, is_error: bool, gas_used: ?u64) Writer.Error!void {
    try out.writeAll("{\"content\":[");
    for (texts, 0..) |text, i| {
        try out.print("{s}{{\"type\":\"text\",\"text\":", .{if (i == 0) "" else ","});
        try data_module.writeString(text, out);
        try out.writeByte('}');
    }
    try out.writeByte(']');
    if (is_error) try out.writeAll(",\"isError\":true");
    if (gas_used) |gas| try out.print(",\"_meta\":{{\"gas_used\":{d}}}", .{gas});
    try out.writeByte('}');
}

/// Keeps the snapshots of suspended scripts, each under a hash of its bytes.
/// Holds them in memory, or in a directory if there is one. When it is full,
/// the oldest snapshot makes room.
pub const Store = struct {
    gpa: Allocator,
    directory: ?Directory = null,
    entries: std.ArrayList(Entry) = .empty,
    size: usize = 0,
    max_snapshots: usize = 256,

    pub const Id = [32]u8;
    /// `dir` must be open for iteration.
    pub const Directory = struct { io: Io, dir: Io.Dir };
    const Entry = struct { id: Id, bytes: []u8 };

    pub const MAX_MEMORY = 64 << 20;
    const EXTENSION = ".snapshot";

    pub fn deinit(s: *Store) void {
        for (s.entries.items) |entry| s.gpa.free(entry.bytes);
        s.entries.deinit(s.gpa);
        s.* = undefined;
    }

    /// Only hex digits pass, so a handle can never name another file.
    pub fn parseId(text: []const u8) ?Id {
        if (text.len != @sizeOf(Id)) return null;
        for (text) |c| switch (c) {
            '0'...'9', 'a'...'f' => {},
            else => return null,
        };
        return text[0..@sizeOf(Id)].*;
    }

    fn idOf(bytes: []const u8) Id {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        return std.fmt.bytesToHex(digest[0..16], .lower);
    }

    /// Returns null if the snapshot cannot be kept.
    pub fn put(s: *Store, bytes: []const u8) error{OutOfMemory}!?Id {
        const id = idOf(bytes);
        if (s.directory) |d| {
            save(d, id, bytes) catch return null;
            s.prune(d, id);
            return id;
        }
        if (bytes.len > MAX_MEMORY) return null;
        // The same state again counts as new.
        _ = s.take(id);
        while (s.entries.items.len >= s.max_snapshots or s.size + bytes.len > MAX_MEMORY) s.drop(0);
        const copy = try s.gpa.dupe(u8, bytes);
        errdefer s.gpa.free(copy);
        try s.entries.append(s.gpa, .{ .id = id, .bytes = copy });
        s.size += bytes.len;
        return id;
    }

    pub fn load(s: *Store, arena: Allocator, id: Id) error{OutOfMemory}!?[]const u8 {
        if (s.directory) |d| {
            const bytes = d.dir.readFileAlloc(d.io, &fileName(id), arena, .limited(MAX_MEMORY)) catch |err| switch (err) {
                error.OutOfMemory => |oom| return oom,
                else => return null,
            };
            return if (std.mem.eql(u8, &idOf(bytes), &id)) bytes else null;
        }
        const index = s.indexOf(id) orelse return null;
        return try arena.dupe(u8, s.entries.items[index].bytes);
    }

    /// Removes a snapshot. Only one caller gets true, even if several
    /// processes share the directory.
    pub fn take(s: *Store, id: Id) bool {
        if (s.directory) |d| {
            d.dir.deleteFile(d.io, &fileName(id)) catch return false;
            return true;
        }
        s.drop(s.indexOf(id) orelse return false);
        return true;
    }

    fn indexOf(s: *const Store, id: Id) ?usize {
        for (s.entries.items, 0..) |entry, i| if (std.mem.eql(u8, &entry.id, &id)) return i;
        return null;
    }

    fn drop(s: *Store, index: usize) void {
        const entry = s.entries.orderedRemove(index);
        s.size -= entry.bytes.len;
        s.gpa.free(entry.bytes);
    }

    fn fileName(id: Id) [@sizeOf(Id) + EXTENSION.len]u8 {
        return id ++ EXTENSION.*;
    }

    /// Readable by the owner only, since a snapshot holds the script's data.
    fn save(d: Directory, id: Id, bytes: []const u8) !void {
        const Permissions = Io.File.Permissions;
        var file = try d.dir.createFileAtomic(d.io, &fileName(id), .{
            .replace = true,
            .permissions = if (@hasDecl(Permissions, "fromMode")) .fromMode(0o600) else .default_file,
        });
        defer file.deinit(d.io);
        try file.file.writeStreamingAll(d.io, bytes);
        try file.file.sync(d.io);
        try file.replace(d.io);
    }

    /// Deletes the oldest files beyond the limit, but never `newest`: its time
    /// may equal that of others, or be earlier if the clock was set back. A
    /// file that cannot be listed or deleted is left for the next time.
    fn prune(s: *const Store, d: Directory, newest: Id) void {
        while (true) {
            var count: usize = 0;
            var oldest: ?struct { id: Id, time: i96 } = null;
            var files = d.dir.iterate();
            while (files.next(d.io) catch return) |file| {
                if (!std.mem.endsWith(u8, file.name, EXTENSION)) continue;
                const id = parseId(file.name[0 .. file.name.len - EXTENSION.len]) orelse continue;
                const stat = d.dir.statFile(d.io, file.name, .{ .follow_symlinks = false }) catch continue;
                count += 1;
                if (std.mem.eql(u8, &id, &newest)) continue;
                if (oldest == null or stat.mtime.nanoseconds < oldest.?.time) oldest = .{ .id = id, .time = stat.mtime.nanoseconds };
            }
            if (count <= s.max_snapshots) return;
            const victim = oldest orelse return;
            d.dir.deleteFile(d.io, &fileName(victim.id)) catch return;
        }
    }
};

/// Answers lines until the input ends. The buffer of `in` is the longest line
/// that is accepted.
pub fn serve(server: *Server, gpa: Allocator, in: *Reader, out: *Writer) error{ ReadFailed, WriteFailed }!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    while (true) {
        _ = arena.reset(.{ .retain_with_limit = 1 << 20 });
        const line = in.takeDelimiter('\n') catch |err| switch (err) {
            error.ReadFailed => |e| return e,
            error.StreamTooLong => {
                _ = try reject(out, .null, .request, "the line is too long");
                try end(out);
                _ = in.discardDelimiterInclusive('\n') catch |e| switch (e) {
                    error.EndOfStream => return,
                    error.ReadFailed => |failed| return failed,
                };
                continue;
            },
        } orelse return;
        const text = std.mem.trim(u8, line, " \t\r");
        if (text.len == 0) continue;
        const answer = server.handle(arena.allocator(), text) catch {
            _ = try reject(out, .null, .internal, "the server is out of memory");
            try end(out);
            continue;
        };
        try out.writeAll(answer orelse continue);
        try end(out);
    }
}

fn end(out: *Writer) Writer.Error!void {
    try out.writeByte('\n');
    try out.flush();
}

pub const Options = struct {
    engine: Engine,
    name: []const u8,
    version: []const u8 = "0.1.0",
    /// Added to the text of `--help`.
    about: []const u8 = "",
};

/// A whole program: reads the command line, then serves stdin and stdout.
/// Returns the exit code.
pub fn main(init: std.process.Init, options: Options) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    var error_buffer: [256]u8 = undefined;
    var error_file = Io.File.stderr().writerStreaming(io, &error_buffer);
    const errors = &error_file.interface;
    defer errors.flush() catch {};
    var out_buffer: [16 * 1024]u8 = undefined;
    var out_file = Io.File.stdout().writerStreaming(io, &out_buffer);
    const out = &out_file.interface;

    var server: Server = .{ .engine = options.engine, .store = .{ .gpa = init.gpa }, .name = options.name, .version = options.version };
    defer server.store.deinit();
    var key: [32]u8 = undefined;

    const args = try init.minimal.args.toSlice(arena);
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const Flag = enum { @"--help", @"--version", @"--state-dir", @"--key-file" };
        const flag = std.meta.stringToEnum(Flag, args[i]) orelse {
            try errors.print("unknown option `{s}`; see --help\n", .{args[i]});
            return 2;
        };
        switch (flag) {
            .@"--help" => {
                try out.print(
                    \\{s} {s}: an MCP server on stdin and stdout with the tools discover, exec and resume.
                    \\
                    \\  --state-dir DIR   keep suspended scripts in DIR, so that they survive a restart
                    \\  --key-file FILE   authenticate them with the 32 bytes in FILE
                    \\  --version         print the version
                    \\{s}
                , .{ options.name, options.version, options.about });
                try out.flush();
                return 0;
            },
            .@"--version" => {
                try out.print("{s} {s}\n", .{ options.name, options.version });
                try out.flush();
                return 0;
            },
            .@"--state-dir", .@"--key-file" => {
                i += 1;
                if (i == args.len) {
                    try errors.print("{s} needs a value\n", .{@tagName(flag)});
                    return 2;
                }
                if (flag == .@"--state-dir") {
                    const dir = Io.Dir.cwd().createDirPathOpen(io, args[i], .{ .open_options = .{ .iterate = true } }) catch |err| {
                        try errors.print("cannot open the directory `{s}`: {s}\n", .{ args[i], @errorName(err) });
                        return 1;
                    };
                    server.store.directory = .{ .io = io, .dir = dir };
                } else {
                    var bytes: [33]u8 = undefined;
                    const read = Io.Dir.cwd().readFile(io, args[i], &bytes) catch |err| {
                        try errors.print("cannot read the key file `{s}`: {s}\n", .{ args[i], @errorName(err) });
                        return 1;
                    };
                    if (read.len != key.len) {
                        try errors.writeAll("the key file must have exactly 32 bytes\n");
                        return 1;
                    }
                    key = read[0..32].*;
                    server.engine.key = &key;
                }
            },
        }
    }

    const line_buffer = try init.gpa.alloc(u8, MAX_LINE);
    defer init.gpa.free(line_buffer);
    var in = Io.File.stdin().readerStreaming(io, line_buffer);
    serve(&server, init.gpa, &in.interface, out) catch |err| {
        try errors.print("the connection broke: {s}\n", .{@errorName(err)});
        return 1;
    };
    return 0;
}

const testing = std.testing;

/// The tools that the example in the description uses.
const Ci = struct {
    pub const docs = .{ .runs = "List runs", .retry = "Run again", .wait = "Wait for a run" };
    const Run = struct { id: u32, status: enum { passed, failed } };
    pub fn runs(_: *registry_module.Call, _: struct { branch: []const u8 }) []const Run {
        return &.{ .{ .id = 1, .status = .passed }, .{ .id = 2, .status = .failed }, .{ .id = 3, .status = .failed } };
    }
    pub fn retry(_: *registry_module.Call, _: struct { id: u32 }) void {}
    pub fn wait(_: *registry_module.Call, args: struct { id: u32 }) registry_module.Outcome([]const u8) {
        return if (args.id == 0) .{ .@"suspend" = "never" } else .{ .@"suspend" = "run \"7\"" };
    }
};

const Fixture = struct {
    arena: std.heap.ArenaAllocator = .init(testing.allocator),
    server: Server = .{
        .engine = .{ .gpa = testing.allocator, .registry = .init(.{ .ci = Ci }) },
        .store = .{ .gpa = testing.allocator },
        .name = "test",
        .version = "1",
    },

    fn deinit(f: *Fixture) void {
        f.server.store.deinit();
        f.arena.deinit();
    }

    fn expect(f: *Fixture, line: []const u8, expected: ?[]const u8) !void {
        const answer = try f.server.handle(f.arena.allocator(), line);
        if (expected) |text| try testing.expectEqualStrings(text, answer.?) else try testing.expectEqual(null, answer);
    }

    /// Calls a tool. Returns its texts, one per line, after `error: ` for an
    /// error.
    fn call(f: *Fixture, tool: []const u8, args: []const Data.Field) ![]const u8 {
        const a = f.arena.allocator();
        var line: Writer.Allocating = .init(a);
        try data_module.writeJson(.{ .record = &.{
            .{ .name = "jsonrpc", .value = .{ .string = "2.0" } },
            .{ .name = "id", .value = .{ .int = 1 } },
            .{ .name = "method", .value = .{ .string = "tools/call" } },
            .{ .name = "params", .value = .{ .record = &.{
                .{ .name = "name", .value = .{ .string = tool } },
                .{ .name = "arguments", .value = .{ .record = args } },
            } } },
        } }, &line.writer);
        const answer = try data_module.parseJson(a, (try f.server.handle(a, line.written())).?);
        const result = answer.get("result").?;
        var out: Writer.Allocating = .init(a);
        if (result.get("isError") != null) try out.writer.writeAll("error: ");
        for (result.get("content").?.list, 0..) |item, i| {
            try out.writer.print("{s}{s}", .{ if (i == 0) "" else "\n", item.get("text").?.string });
        }
        return out.written();
    }

    fn exec(f: *Fixture, script: []const u8) ![]const u8 {
        return f.call("exec", &.{.{ .name = "script", .value = .{ .string = script } }});
    }

    fn resumeWith(f: *Fixture, handle: []const u8, wait_key: []const u8, value: Data) ![]const u8 {
        return f.call("resume", &.{
            .{ .name = "snapshot", .value = .{ .string = handle } },
            .{ .name = "wait_key", .value = .{ .string = wait_key } },
            .{ .name = "value", .value = value },
        });
    }

    fn handleIn(f: *Fixture, text: []const u8) ![]const u8 {
        const first = text[0..std.mem.findScalar(u8, text, '\n').?];
        return (try data_module.parseJson(f.arena.allocator(), first)).get("snapshot").?.string;
    }
};

test "protocol" {
    var f: Fixture = .{};
    defer f.deinit();
    const cases = .{
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}", "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}" },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":\"a\\\"b\",\"method\":\"ping\"}", "{\"jsonrpc\":\"2.0\",\"id\":\"a\\\"b\",\"result\":{}}" },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"ping\"}", "{\"jsonrpc\":\"2.0\",\"id\":null,\"result\":{}}" },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":-1.5,\"method\":\"ping\"}", "{\"jsonrpc\":\"2.0\",\"id\":-1.5,\"result\":{}}" },
        .{ "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}", null },
        .{ "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"params\":3}", null },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}", null },
        .{ "{", "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"the message is not valid JSON\"}}" },
        .{ "[]", "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"batches are not supported; send one message per line\"}}" },
        .{ "3", "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"a message must be an object\"}}" },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":{},\"method\":\"ping\"}", "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"the id must be a string or a number\"}}" },
        .{ "{\"id\":1,\"method\":\"ping\"}", "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32600,\"message\":\"`jsonrpc` must be \\\"2.0\\\"\"}}" },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1}", "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32600,\"message\":\"`method` is missing\"}}" },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"nope\"}", "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32601,\"message\":\"this method does not exist\"}}" },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\",\"params\":[]}", "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32602,\"message\":\"`params` must be an object\"}}" },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"rm\"}}", "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32602,\"message\":\"unknown tool; the tools are discover, exec and resume\"}}" },
    };
    inline for (cases) |case| try f.expect(case[0], case[1]);
}

test "initialize negotiates the version" {
    var f: Fixture = .{};
    defer f.deinit();
    const a = f.arena.allocator();
    const cases = .{ .{ "2025-06-18", "2025-06-18" }, .{ "1999-01-01", "2025-11-25" } };
    inline for (cases) |case| {
        const line = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"" ++ case[0] ++ "\"}}";
        const result = (try data_module.parseJson(a, (try f.server.handle(a, line)).?)).get("result").?;
        try testing.expectEqualStrings(case[1], result.get("protocolVersion").?.string);
        try testing.expectEqual(0, result.get("capabilities").?.get("tools").?.record.len);
        try testing.expectEqualStrings("test", result.get("serverInfo").?.get("name").?.string);
    }
}

test "the list of tools is small" {
    var f: Fixture = .{};
    defer f.deinit();
    const a = f.arena.allocator();
    const answer = (try f.server.handle(a, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}")).?;
    try testing.expect(answer.len < 2000);
    const tools = (try data_module.parseJson(a, answer)).get("result").?.get("tools").?.list;
    try testing.expectEqual(3, tools.len);
}

test "the example in the description works" {
    var f: Fixture = .{};
    defer f.deinit();
    try testing.expectEqualStrings("{\"count\":2,\"ids\":[2,3]}", try f.exec(EXAMPLE));
}

test "arguments and script errors are results" {
    var f: Fixture = .{};
    defer f.deinit();
    try testing.expectEqualStrings("error: `arguments` is missing required field `script: string`", try f.call("exec", &.{}));
    try testing.expect(std.mem.startsWith(u8, try f.exec("ci.run({})"), "error: "));
    const limited = try f.call("exec", &.{
        .{ .name = "script", .value = .{ .string = "while true { }" } },
        .{ .name = "gas", .value = .{ .int = 100 } },
    });
    try testing.expect(std.mem.startsWith(u8, limited, "error: OutOfGas"));
    try testing.expectEqualStrings("3\nlog:\na\nb", try f.exec("log(\"a\")\nlog(\"b\")\n3"));
    try testing.expect(std.mem.startsWith(u8, try f.call("discover", &.{}), "ci: runs, retry, wait"));
}

fn checkResume(f: *Fixture) !void {
    const suspended = try f.exec("ci.wait({ id: 7 }) + \"!\"");
    const handle = try f.handleIn(suspended);
    try testing.expect(std.mem.find(u8, suspended, "`value` of type string") != null);

    const unknown = "error: no script is suspended under this snapshot; it was resumed already, has expired, or the handle is mistyped";
    try testing.expectEqualStrings(unknown, try f.resumeWith("../../etc/passwd", "run \"7\"", .null));
    try testing.expectEqualStrings(unknown, try f.resumeWith("00000000000000000000000000000000", "run \"7\"", .null));
    try testing.expect(std.mem.find(u8, try f.resumeWith(handle, "run 7", .{ .string = "ok" }), "wait key") != null);
    try testing.expect(std.mem.startsWith(u8, try f.resumeWith(handle, "run \"7\"", .{ .int = 1 }), "error: `value` must be string"));
    try testing.expectEqualStrings("\"ok!\"", try f.resumeWith(handle, "run \"7\"", .{ .string = "ok" }));
    try testing.expectEqualStrings(unknown, try f.resumeWith(handle, "run \"7\"", .{ .string = "ok" }));
}

test "a snapshot resumes once" {
    var f: Fixture = .{};
    defer f.deinit();
    try checkResume(&f);
    try testing.expectEqual(0, f.server.store.size);
}

test "a snapshot resumes once from a directory" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var f: Fixture = .{};
    defer f.deinit();
    f.server.store.directory = .{ .io = testing.io, .dir = tmp.dir };
    try checkResume(&f);

    const handle = try f.handleIn(try f.exec("ci.wait({ id: 7 })"));
    const name = Store.fileName(Store.parseId(handle).?);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = &name, .data = "changed" });
    try testing.expect(std.mem.startsWith(u8, try f.resumeWith(handle, "run \"7\"", .{ .string = "ok" }), "error: no script"));
}

test "a full store drops the oldest" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_]?Store.Directory{ null, .{ .io = testing.io, .dir = tmp.dir } }) |directory| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var store: Store = .{ .gpa = testing.allocator, .directory = directory, .max_snapshots = 5 };
        defer store.deinit();
        const first = (try store.put("first")).?;
        if (directory) |d| try setTime(d, first, 1);
        for (0..5) |i| {
            var buffer: [16]u8 = undefined;
            const id = (try store.put(try std.fmt.bufPrint(&buffer, "{d}", .{i}))).?;
            if (directory) |d| try setTime(d, id, @intCast(i + 2));
        }
        try testing.expectEqual(null, try store.load(arena.allocator(), first));
        try testing.expectEqualStrings("4", (try store.load(arena.allocator(), Store.idOf("4"))).?);
    }
}

/// Files written in a row can get the same time from a coarse clock.
fn setTime(d: Store.Directory, id: Store.Id, seconds: i64) !void {
    const file = try d.dir.openFile(d.io, &Store.fileName(id), .{ .mode = .read_write });
    defer file.close(d.io);
    try file.setTimestamps(d.io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(@as(i96, seconds) * std.time.ns_per_s) } });
}

test "a full directory keeps the snapshot it just saved" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const directory: Store.Directory = .{ .io = testing.io, .dir = tmp.dir };
    var store: Store = .{ .gpa = testing.allocator, .directory = directory, .max_snapshots = 1 };
    defer store.deinit();
    const other = (try store.put("other")).?;
    // The year 2100, so that the next snapshot looks older.
    try setTime(directory, other, 4_102_444_800);
    const saved = (try store.put("saved")).?;
    try testing.expectEqualStrings("saved", (try store.load(arena.allocator(), saved)).?);
    try testing.expectEqual(null, try store.load(arena.allocator(), other));
}

test "serve survives bad lines" {
    var f: Fixture = .{};
    defer f.deinit();
    const ping = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}";
    const input = "\n" ++ ping ++ "\r\n" ++ @as([200]u8, @splat('x')) ++ "\n{\n" ++ ping;
    var source: Reader = .fixed(input);
    var buffer: [64]u8 = undefined;
    var limited = source.limited(.unlimited, &buffer);
    var out: Writer.Allocating = .init(f.arena.allocator());
    try serve(&f.server, testing.allocator, &limited.interface, &out.writer);
    var lines = std.mem.splitScalar(u8, out.written(), '\n');
    for ([_][]const u8{ "\"result\"", "-32600", "-32700", "\"result\"" }) |expected| {
        try testing.expect(std.mem.find(u8, lines.next().?, expected) != null);
    }
    try testing.expectEqualStrings("", lines.rest());
}
