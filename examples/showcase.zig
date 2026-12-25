//! Fifty mock tools of a software team: build, test, deploy, git, search,
//! storage and secrets. They answer from fixed tables and memory, so every run
//! gives the same result. The `turret` program serves them.
//!
//! Three of them take long and suspend the script: `build.run` waits for a CI
//! build, `test.run` for a remote job, and `deploy.request_approval` for a
//! person.

const std = @import("std");
const turret = @import("turret");
const Allocator = std.mem.Allocator;
const Call = turret.registry.Call;
const Data = turret.data.Data;
const Outcome = turret.registry.Outcome;
const Registry = turret.registry.Registry;
const SecretHandle = turret.data.SecretHandle;

pub const tools = Registry.init(.{
    .build = Build,
    .@"test" = Test,
    .deploy = Deploy,
    .git = Git,
    .search = Search,
    .storage = Storage,
    .secrets = Secret,
});

/// Demonstration values. A real host reads its secrets from a safe place.
const SECRETS = [_][2][]const u8{
    .{ "deploy-token", "demo-deploy-token-0001" },
    .{ "registry-password", "demo-registry-password-0002" },
    .{ "signing-key", "demo-signing-key-0003" },
};

pub fn secrets(gpa: Allocator) !turret.registry.Secrets {
    var store: turret.registry.Secrets = .init(gpa);
    errdefer store.deinit();
    for (SECRETS) |secret| _ = try store.put(secret[0], secret[1]);
    return store;
}

/// What the tools change.
pub const State = struct {
    gpa: Allocator,
    /// Long work is done at once, to compare with runs that wait for it.
    instant: bool = false,
    objects: std.StringArrayHashMapUnmanaged([]u8) = .empty,
    /// The release each environment runs.
    current: [ENVIRONMENTS.len]usize = .{ 2, 1, 0 },
    branches: u32 = 0,
    commits: u32 = 0,

    pub fn deinit(s: *State) void {
        for (s.objects.keys(), s.objects.values()) |key, bytes| {
            s.gpa.free(key);
            s.gpa.free(bytes);
        }
        s.objects.deinit(s.gpa);
    }

    fn put(s: *State, key: []const u8, text: []const u8) !void {
        const copy = try s.gpa.dupe(u8, text);
        errdefer s.gpa.free(copy);
        const entry = try s.objects.getOrPut(s.gpa, key);
        if (entry.found_existing) {
            s.gpa.free(entry.value_ptr.*);
        } else {
            errdefer _ = s.objects.swapRemove(key);
            entry.key_ptr.* = try s.gpa.dupe(u8, key);
        }
        entry.value_ptr.* = copy;
    }
};

fn contains(text: []const u8, part: []const u8) bool {
    return std.ascii.findIgnoreCase(text, part) != null;
}

/// The rows of `all` that `keep` accepts.
fn select(arena: Allocator, comptime T: type, all: []const T, context: anytype, keep: fn (@TypeOf(context), T) bool) ![]const T {
    var out: std.ArrayList(T) = .empty;
    for (all) |row| if (keep(context, row)) try out.append(arena, row);
    return out.items;
}

const TARGETS = [_][]const u8{ "api", "web", "worker" };

fn requireTarget(call: *Call, target: []const u8) !usize {
    for (TARGETS, 0..) |name, i| if (std.mem.eql(u8, name, target)) return i;
    return call.fail("no target `{s}`; the targets are api, web and worker", .{target});
}

const BuildResult = struct { id: []const u8, target: []const u8, status: enum { passed, failed }, seconds: u32, artifact: ?[]const u8 };

fn buildResult(arena: Allocator, index: usize) !BuildResult {
    const target = TARGETS[index];
    const passed = !std.mem.eql(u8, target, "worker");
    return .{
        .id = try std.fmt.allocPrint(arena, "build-{s}-1", .{target}),
        .target = target,
        .status = if (passed) .passed else .failed,
        .seconds = @intCast(90 + 35 * index),
        .artifact = if (passed) try std.fmt.allocPrint(arena, "{s}-1.tar.gz", .{target}) else null,
    };
}

const Build = struct {
    pub const docs = .{
        .targets = "List what can be built",
        .run = "Build a target in CI and wait for the result; takes minutes",
        .status = "Get the last build of a target",
        .logs = "Get the last lines of a build log",
        .artifacts = "List the files the builds produced",
        .cancel = "Cancel a running build",
        .cache_stats = "Show how well the build cache works",
        .dependencies = "List the packages a target depends on",
    };
    const Artifact = struct { name: []const u8, target: []const u8, bytes: u64 };
    const Package = struct { name: []const u8, version: []const u8, outdated: bool };

    pub fn targets(_: *Call) []const []const u8 {
        return &TARGETS;
    }
    pub fn run(call: *Call, args: struct { target: []const u8, clean: bool = false }) !Outcome(BuildResult) {
        const index = try requireTarget(call, args.target);
        if (call.context(State).instant) return .{ .value = try buildResult(call.arena, index) };
        return .{ .@"suspend" = try std.fmt.allocPrint(call.arena, "build:{s}", .{args.target}) };
    }
    pub fn status(call: *Call, args: struct { target: []const u8 }) !BuildResult {
        return buildResult(call.arena, try requireTarget(call, args.target));
    }
    pub fn logs(call: *Call, args: struct { target: []const u8, lines: u16 = 20 }) ![]const []const u8 {
        const all: []const []const u8 = if (try requireTarget(call, args.target) == 2)
            &.{ "compile queue", "compile retry", "error: `backoff` expects 2 arguments, found 1", "build failed" }
        else
            &.{ "compile sources", "link", "package", "build passed" };
        return all[all.len - @min(all.len, args.lines) ..];
    }
    pub fn artifacts(call: *Call, args: struct { target: ?[]const u8 = null }) ![]const Artifact {
        return select(call.arena, Artifact, &.{
            .{ .name = "api-1.tar.gz", .target = "api", .bytes = 18_400_000 },
            .{ .name = "web-1.tar.gz", .target = "web", .bytes = 4_200_000 },
        }, args.target, struct {
            fn keep(target: ?[]const u8, row: Artifact) bool {
                return target == null or std.mem.eql(u8, row.target, target.?);
            }
        }.keep);
    }
    pub fn cancel(call: *Call, args: struct { id: []const u8 }) !void {
        return call.fail("build `{s}` is not running", .{args.id});
    }
    pub fn cache_stats(_: *Call) struct { hits: u32, misses: u32, bytes: u64 } {
        return .{ .hits = 912, .misses = 88, .bytes = 2_500_000_000 };
    }
    pub fn dependencies(call: *Call, args: struct { target: []const u8 }) ![]const Package {
        _ = try requireTarget(call, args.target);
        return &.{
            .{ .name = "router", .version = "2.4.0", .outdated = false },
            .{ .name = "tls", .version = "1.9.2", .outdated = true },
            .{ .name = "queue", .version = "0.8.1", .outdated = true },
        };
    }
};

const Suite = enum { unit, integration, browser };
const TestResult = struct { suite: Suite, passed: u32, failed: u32, failures: []const []const u8 };

fn testResult(suite: Suite) TestResult {
    return switch (suite) {
        .unit => .{ .suite = suite, .passed = 412, .failed = 0, .failures = &.{} },
        .integration => .{ .suite = suite, .passed = 87, .failed = 2, .failures = &.{ "checkout retries", "login expires" } },
        .browser => .{ .suite = suite, .passed = 31, .failed = 1, .failures = &.{"menu opens"} },
    };
}

const Test = struct {
    pub const docs = .{
        .suites = "List the test suites",
        .run = "Run a test suite on a remote runner and wait for the result",
        .results = "Get the last results of a suite",
        .explain = "Show the error message of a failed test",
        .flaky = "List tests that fail now and then",
        .coverage = "Get line coverage by target, in percent",
        .history = "Get the number of failed tests in each of the last runs of a suite",
        .quarantine = "Exclude a flaky test from the results",
    };
    const Flaky = struct { name: []const u8, suite: Suite, fail_rate: f64 };
    const Coverage = struct { target: []const u8, percent: f64 };

    pub fn suites(_: *Call) []const Suite {
        return std.enums.values(Suite);
    }
    pub fn run(call: *Call, args: struct { suite: Suite, filter: ?[]const u8 = null }) !Outcome(TestResult) {
        if (call.context(State).instant) return .{ .value = testResult(args.suite) };
        return .{ .@"suspend" = try std.fmt.allocPrint(call.arena, "test:{t}", .{args.suite}) };
    }
    pub fn results(_: *Call, args: struct { suite: Suite }) TestResult {
        return testResult(args.suite);
    }
    pub fn explain(call: *Call, args: struct { name: []const u8 }) ![]const u8 {
        for ([_][2][]const u8{
            .{ "checkout retries", "expected 3 attempts, got 1" },
            .{ "login expires", "timeout after 30 s" },
            .{ "menu opens", "element `#menu` not found" },
        }) |row| if (std.mem.eql(u8, row[0], args.name)) return row[1];
        return call.fail("no failed test `{s}`", .{args.name});
    }
    pub fn flaky(call: *Call, args: struct { min_rate: f64 = 0 }) ![]const Flaky {
        return select(call.arena, Flaky, &.{
            .{ .name = "login expires", .suite = .integration, .fail_rate = 0.12 },
            .{ .name = "menu opens", .suite = .browser, .fail_rate = 0.03 },
        }, args.min_rate, struct {
            fn keep(min: f64, row: Flaky) bool {
                return row.fail_rate >= min;
            }
        }.keep);
    }
    pub fn coverage(_: *Call) []const Coverage {
        return &.{ .{ .target = "api", .percent = 84.5 }, .{ .target = "web", .percent = 71.25 }, .{ .target = "worker", .percent = 62 } };
    }
    pub fn history(_: *Call, args: struct { suite: Suite }) []const u32 {
        return switch (args.suite) {
            .unit => &.{ 0, 0, 1, 0 },
            .integration => &.{ 2, 3, 1, 2 },
            .browser => &.{ 1, 0, 0, 1 },
        };
    }
    pub fn quarantine(_: *Call, _: struct { name: []const u8, reason: []const u8 }) void {}
};

const Environment = enum { dev, staging, production };
const ENVIRONMENTS = std.enums.values(Environment);
const RELEASES = [_][]const u8{ "1.4.0", "1.5.0", "1.6.0" };
const Approval = struct { approved: bool, by: []const u8, comment: ?[]const u8 };
const APPROVAL: Approval = .{ .approved = true, .by = "release manager", .comment = null };

const Deploy = struct {
    pub const docs = .{
        .environments = "List the environments",
        .current = "Get the version an environment runs",
        .plan = "Show what a deployment would change",
        .request_approval = "Ask a person to approve a deployment and wait for the answer",
        .release = "Deploy a version; needs the handle of `deploy-token`",
        .rollback = "Go back to the version before; needs the handle of `deploy-token`",
        .history = "List the known versions, oldest first",
        .health = "Check whether an environment works",
    };
    const Plan = struct { environment: Environment, from: []const u8, to: []const u8, steps: []const []const u8 };
    const Released = struct { environment: Environment, version: []const u8, previous: []const u8 };

    fn releaseIndex(call: *Call, version: []const u8) !usize {
        for (RELEASES, 0..) |name, i| if (std.mem.eql(u8, name, version)) return i;
        return call.fail("no version `{s}`; see deploy.history()", .{version});
    }
    fn authorize(call: *Call, token: SecretHandle) !void {
        if (!std.mem.eql(u8, try call.secret(token), SECRETS[0][1])) return call.fail("this secret does not allow deployments", .{});
    }

    pub fn environments(_: *Call) []const Environment {
        return ENVIRONMENTS;
    }
    pub fn current(call: *Call, args: struct { environment: Environment }) []const u8 {
        return RELEASES[call.context(State).current[@backingInt(args.environment)]];
    }
    pub fn plan(call: *Call, args: struct { environment: Environment, version: []const u8 }) !Plan {
        const to = try releaseIndex(call, args.version);
        return .{
            .environment = args.environment,
            .from = RELEASES[call.context(State).current[@backingInt(args.environment)]],
            .to = RELEASES[to],
            .steps = &.{ "migrate database", "replace servers", "check health" },
        };
    }
    pub fn request_approval(call: *Call, args: struct { environment: Environment, version: []const u8, reason: []const u8 }) !Outcome(Approval) {
        _ = try releaseIndex(call, args.version);
        if (call.context(State).instant) return .{ .value = APPROVAL };
        return .{ .@"suspend" = try std.fmt.allocPrint(call.arena, "approval:{t}:{s}", .{ args.environment, args.version }) };
    }
    pub fn release(call: *Call, args: struct { environment: Environment, version: []const u8, token: SecretHandle }) !Released {
        try authorize(call, args.token);
        const now = &call.context(State).current[@backingInt(args.environment)];
        const previous = RELEASES[now.*];
        now.* = try releaseIndex(call, args.version);
        return .{ .environment = args.environment, .version = RELEASES[now.*], .previous = previous };
    }
    pub fn rollback(call: *Call, args: struct { environment: Environment, token: SecretHandle }) !Released {
        try authorize(call, args.token);
        const now = &call.context(State).current[@backingInt(args.environment)];
        if (now.* == 0) return call.fail("{t} already runs the oldest version", .{args.environment});
        now.* -= 1;
        return .{ .environment = args.environment, .version = RELEASES[now.*], .previous = RELEASES[now.* + 1] };
    }
    pub fn history(_: *Call) []const []const u8 {
        return &RELEASES;
    }
    pub fn health(_: *Call, args: struct { environment: Environment }) struct { healthy: bool, latency_ms: f64, errors_per_minute: u32 } {
        return .{ .healthy = args.environment != .dev, .latency_ms = 12.5, .errors_per_minute = if (args.environment == .dev) 40 else 0 };
    }
};

const Commit = struct { sha: []const u8, author: []const u8, message: []const u8, files: []const []const u8 };
const COMMITS = [_]Commit{
    .{ .sha = "e41c09a", .author = "ana", .message = "worker: add backoff to the queue", .files = &.{ "worker/queue.zig", "worker/retry.zig" } },
    .{ .sha = "b7730d2", .author = "ben", .message = "web: fix the menu on small screens", .files = &.{"web/menu.zig"} },
    .{ .sha = "90fe1c5", .author = "ana", .message = "api: limit login attempts", .files = &.{ "api/login.zig", "api/limits.zig" } },
    .{ .sha = "5d2ab88", .author = "chris", .message = "api: update tls", .files = &.{"api/build.zon"} },
};

const Git = struct {
    pub const docs = .{
        .log = "List recent commits, newest first",
        .show = "Get one commit",
        .diff = "Show how many lines a commit changed in each file",
        .status = "List files with uncommitted changes",
        .branches = "List the branches",
        .create_branch = "Create a branch",
        .commit = "Commit the changed files",
        .merge = "Merge a branch into main",
        .blame = "Find who changed a file last",
    };
    const Change = struct { file: []const u8, added: u32, removed: u32 };

    fn find(call: *Call, sha: []const u8) !Commit {
        for (COMMITS) |row| if (sha.len >= 4 and std.mem.startsWith(u8, row.sha, sha)) return row;
        return call.fail("no commit `{s}`", .{sha});
    }

    pub fn log(call: *Call, args: struct { limit: u32 = 10, author: ?[]const u8 = null }) ![]const Commit {
        const found = try select(call.arena, Commit, &COMMITS, args.author, struct {
            fn keep(author: ?[]const u8, row: Commit) bool {
                return author == null or std.mem.eql(u8, row.author, author.?);
            }
        }.keep);
        return found[0..@min(found.len, args.limit)];
    }
    pub fn show(call: *Call, args: struct { sha: []const u8 }) !Commit {
        return find(call, args.sha);
    }
    pub fn diff(call: *Call, args: struct { sha: []const u8 }) ![]const Change {
        const files = (try find(call, args.sha)).files;
        const changes = try call.arena.alloc(Change, files.len);
        for (changes, files, 0..) |*change, file, i| change.* = .{
            .file = file,
            .added = @intCast(file.len + 7 * i),
            .removed = @intCast(3 * i),
        };
        return changes;
    }
    pub fn status(_: *Call) []const []const u8 {
        return &.{"worker/retry.zig"};
    }
    pub fn branches(_: *Call) []const []const u8 {
        return &.{ "main", "queue-backoff", "small-screens" };
    }
    pub fn create_branch(call: *Call, args: struct { name: []const u8, from: []const u8 = "main" }) !void {
        if (args.name.len == 0) return call.fail("the name is empty", .{});
        call.context(State).branches += 1;
    }
    pub fn commit(call: *Call, args: struct { message: []const u8 }) !struct { sha: []const u8, message: []const u8 } {
        const state = call.context(State);
        state.commits += 1;
        return .{ .sha = try std.fmt.allocPrint(call.arena, "{x:0>7}", .{0xc0de000 + state.commits}), .message = args.message };
    }
    pub fn merge(call: *Call, args: struct { branch: []const u8 }) !struct { sha: []const u8 } {
        for (branches(call)[1..]) |name| if (std.mem.eql(u8, name, args.branch)) return .{ .sha = "aa17e60" };
        return call.fail("no branch `{s}` to merge", .{args.branch});
    }
    pub fn blame(call: *Call, args: struct { file: []const u8 }) !struct { author: []const u8, sha: []const u8 } {
        for (COMMITS) |row| for (row.files) |file| {
            if (std.mem.eql(u8, file, args.file)) return .{ .author = row.author, .sha = row.sha };
        };
        return call.fail("no history for `{s}`", .{args.file});
    }
};

const Search = struct {
    pub const docs = .{
        .code = "Search file contents",
        .files = "Search file names",
        .symbols = "Find functions by name",
        .references = "Find the callers of a function",
        .issues = "Search the issue tracker",
        .handbook = "Search the handbook of the team",
    };
    const Hit = struct { file: []const u8, line: u32, text: []const u8 };
    const Issue = struct { id: u32, title: []const u8, open: bool, labels: []const []const u8 };
    const Page = struct { title: []const u8, text: []const u8 };
    const LINES = [_]Hit{
        .{ .file = "worker/retry.zig", .line = 12, .text = "pub fn backoff(attempt: u32, limit: u32) u64 {" },
        .{ .file = "worker/queue.zig", .line = 48, .text = "const wait = backoff(attempt);" },
        .{ .file = "api/login.zig", .line = 30, .text = "pub fn login(user: User) !Session {" },
        .{ .file = "web/menu.zig", .line = 9, .text = "pub fn openMenu(page: *Page) void {" },
    };

    fn lines(call: *Call, needle: []const u8, keep: fn ([]const u8, Hit) bool) ![]const Hit {
        return select(call.arena, Hit, &LINES, needle, keep);
    }

    pub fn code(call: *Call, args: struct { text: []const u8 }) ![]const Hit {
        return lines(call, args.text, struct {
            fn keep(text: []const u8, row: Hit) bool {
                return contains(row.text, text);
            }
        }.keep);
    }
    pub fn files(call: *Call, args: struct { name: []const u8 }) ![]const []const u8 {
        const hits = try lines(call, args.name, struct {
            fn keep(name: []const u8, row: Hit) bool {
                return contains(row.file, name);
            }
        }.keep);
        const names = try call.arena.alloc([]const u8, hits.len);
        for (names, hits) |*name, hit| name.* = hit.file;
        return names;
    }
    pub fn symbols(call: *Call, args: struct { name: []const u8 }) ![]const Hit {
        return lines(call, args.name, struct {
            fn keep(name: []const u8, row: Hit) bool {
                return contains(row.text, "pub fn ") and contains(row.text, name);
            }
        }.keep);
    }
    pub fn references(call: *Call, args: struct { name: []const u8 }) ![]const Hit {
        return lines(call, args.name, struct {
            fn keep(name: []const u8, row: Hit) bool {
                return !contains(row.text, "pub fn ") and contains(row.text, name);
            }
        }.keep);
    }
    pub fn issues(call: *Call, args: struct { text: []const u8 = "", open: bool = true }) ![]const Issue {
        return select(call.arena, Issue, &.{
            .{ .id = 101, .title = "Worker stops after a failed job", .open = true, .labels = &.{ "bug", "worker" } },
            .{ .id = 102, .title = "Menu hidden on phones", .open = false, .labels = &.{ "bug", "web" } },
            .{ .id = 103, .title = "Document the login limits", .open = true, .labels = &.{"docs"} },
        }, args, struct {
            fn keep(wanted: @TypeOf(args), row: Issue) bool {
                return row.open == wanted.open and contains(row.title, wanted.text);
            }
        }.keep);
    }
    pub fn handbook(call: *Call, args: struct { text: []const u8 }) ![]const Page {
        return select(call.arena, Page, &.{
            .{ .title = "Releases", .text = "Production needs an approval. Deploy to staging first." },
            .{ .title = "On call", .text = "Roll back first, then look for the cause." },
        }, args.text, struct {
            fn keep(text: []const u8, row: Page) bool {
                return contains(row.title, text) or contains(row.text, text);
            }
        }.keep);
    }
};

const Storage = struct {
    pub const docs = .{
        .list = "List the keys that start with a prefix",
        .get = "Read an object as text",
        .put = "Write an object, or replace it",
        .delete = "Delete an object",
        .copy = "Copy an object to another key",
        .stat = "Get the size and hash of an object, or null",
        .usage = "Get the number of objects and their total size",
    };

    fn read(call: *Call, key: []const u8) ![]const u8 {
        return call.context(State).objects.get(key) orelse call.fail("no object `{s}`", .{key});
    }

    pub fn list(call: *Call, args: struct { prefix: []const u8 = "" }) ![]const []const u8 {
        return select(call.arena, []const u8, call.context(State).objects.keys(), args.prefix, struct {
            fn keep(prefix: []const u8, key: []const u8) bool {
                return std.mem.startsWith(u8, key, prefix);
            }
        }.keep);
    }
    pub fn get(call: *Call, args: struct { key: []const u8 }) ![]const u8 {
        return read(call, args.key);
    }
    pub fn put(call: *Call, args: struct { key: []const u8, text: []const u8 }) !struct { key: []const u8, bytes: u64 } {
        const state = call.context(State);
        if (args.key.len == 0) return call.fail("the key is empty", .{});
        if (state.objects.count() >= 1000 or args.text.len > 64 * 1024) return call.fail("the storage takes 1000 objects of 64 KiB", .{});
        try state.put(args.key, args.text);
        return .{ .key = args.key, .bytes = args.text.len };
    }
    pub fn delete(call: *Call, args: struct { key: []const u8 }) bool {
        const state = call.context(State);
        const entry = state.objects.fetchOrderedRemove(args.key) orelse return false;
        state.gpa.free(entry.key);
        state.gpa.free(entry.value);
        return true;
    }
    pub fn copy(call: *Call, args: struct { from: []const u8, to: []const u8 }) !void {
        // The table may move while it grows, but the text stays in place.
        try call.context(State).put(args.to, try call.arena.dupe(u8, try read(call, args.from)));
    }
    pub fn stat(call: *Call, args: struct { key: []const u8 }) ?struct { bytes: u64, hash: []const u8 } {
        const text = call.context(State).objects.get(args.key) orelse return null;
        const hash = std.fmt.allocPrint(call.arena, "{x:0>8}", .{std.hash.Crc32.hash(text)}) catch return null;
        return .{ .bytes = text.len, .hash = hash };
    }
    pub fn usage(call: *Call) struct { objects: u32, bytes: u64 } {
        var bytes: u64 = 0;
        for (call.context(State).objects.values()) |text| bytes += text.len;
        return .{ .objects = @intCast(call.context(State).objects.count()), .bytes = bytes };
    }
};

const Secret = struct {
    pub const docs = .{
        .names = "List the names of the secrets",
        .handle = "Get a handle that tools accept instead of the secret itself",
        .check = "Test whether a secret is still valid",
        .sign = "Sign a text with a secret (HMAC-SHA-256, hex)",
    };

    pub fn names(_: *Call) []const []const u8 {
        return comptime &.{ SECRETS[0][0], SECRETS[1][0], SECRETS[2][0] };
    }
    pub fn handle(call: *Call, args: struct { name: []const u8 }) !SecretHandle {
        for (names(call)) |name| if (std.mem.eql(u8, name, args.name)) return .fromName(name);
        return call.fail("no secret `{s}`; see secrets.names()", .{args.name});
    }
    pub fn check(call: *Call, args: struct { secret: SecretHandle }) !bool {
        return (try call.secret(args.secret)).len != 0;
    }
    pub fn sign(call: *Call, args: struct { secret: SecretHandle, text: []const u8 }) ![]const u8 {
        const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
        var mac: [Hmac.mac_length]u8 = undefined;
        Hmac.create(&mac, args.text, try call.secret(args.secret));
        return call.arena.dupe(u8, &std.fmt.bytesToHex(mac, .lower));
    }
};

/// Plays the outside world: the result of the event behind a wait key.
pub fn answer(arena: Allocator, wait_key: []const u8) !Data {
    var parts = std.mem.splitScalar(u8, wait_key, ':');
    const kind = parts.first();
    const what = parts.next() orelse return error.UnknownWaitKey;
    if (std.mem.eql(u8, kind, "build")) {
        for (TARGETS, 0..) |target, i| if (std.mem.eql(u8, target, what)) {
            return turret.registry.encode(arena, try buildResult(arena, i));
        };
    } else if (std.mem.eql(u8, kind, "test")) {
        if (std.meta.stringToEnum(Suite, what)) |suite| return turret.registry.encode(arena, testResult(suite));
    } else if (std.mem.eql(u8, kind, "approval")) {
        return turret.registry.encode(arena, APPROVAL);
    }
    return error.UnknownWaitKey;
}

const testing = std.testing;
const Engine = turret.engine.Engine;

/// A host with nothing left from any earlier one.
const Host = struct {
    state: State = .{ .gpa = testing.allocator },
    secrets: turret.registry.Secrets,

    fn init() !Host {
        return .{ .secrets = try secrets(testing.allocator) };
    }

    fn deinit(h: *Host) void {
        h.state.deinit();
        h.secrets.deinit();
    }

    fn engine(h: *Host) Engine {
        return .{ .gpa = testing.allocator, .registry = tools, .secrets = &h.secrets, .context = .of(&h.state) };
    }
};

test "fifty tools fit in a small list" {
    try testing.expectEqual(50, tools.signatures.len);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var host: Host = try .init();
    defer host.deinit();
    var server: turret.mcp.Server = .{ .engine = host.engine(), .store = .{ .gpa = testing.allocator }, .name = "turret", .version = "1" };
    defer server.store.deinit();
    const list = (try server.handle(arena.allocator(), "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}")).?;
    try testing.expect(list.len < 2000);
}

test "one script chains many tools" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var host: Host = try .init();
    defer host.deinit();
    const script =
        \\let commit = git.log({ limit: 1 })[0]
        \\let changes = git.diff({ sha: commit.sha })
        \\let broken = build.status({ target: "worker" })
        \\let errors = build.logs({ target: broken.target }).filter(l => l.starts_with("error"))
        \\let callers = search.references({ name: "backoff" })
        \\let issue = search.issues({ text: "worker" }).find(i => i.labels.contains("bug"))
        \\let token = secrets.handle({ name: "deploy-token" })
        \\let back = deploy.rollback({ environment: "staging", token })
        \\storage.put({ key: `reports/${commit.sha}`, text: errors.join("\n") })
        \\return {
        \\  sha: commit.sha, author: commit.author, added: changes.map(c => c.added).sum(),
        \\  status: broken.status, errors: len(errors), fix: callers.map(c => `${c.file}:${c.line}`),
        \\  issue: issue.id, staging: back.version, saved: storage.usage().objects, valid: secrets.check({ secret: token })
        \\}
    ;
    const report = try host.engine().exec(arena.allocator(), script, .{});
    const json = switch (report.outcome) {
        .done => |json| json,
        .failed => |text| {
            std.debug.print("{s}\n", .{text});
            return error.ScriptFailed;
        },
        .suspended => return error.Suspended,
    };
    try testing.expectEqualStrings(
        \\{"sha":"e41c09a","author":"ana","added":39,"status":"failed","errors":1,"fix":["worker/queue.zig:48"],"issue":101,"staging":"1.4.0","saved":1,"valid":true}
    , json);
}

test "a resumed script gives the same bytes as one that never stopped" {
    const script =
        \\let seen = 0
        \\fn check(target, depth) {
        \\  if depth > 0 { return check(target, depth - 1) }
        \\  let out = []
        \\  for i in 0..2 {
        \\    for suite in test.suites() {
        \\      let b = build.run({ target })
        \\      let t = test.run({ suite: suite })
        \\      seen += 1
        \\      push(out, { target, suite, ok: b.status == "passed" && t.failed == 0, n: seen, round: i, seconds: b.seconds / 7 })
        \\    }
        \\  }
        \\  return out
        \\}
        \\let report = []
        \\for i, target in build.targets() {
        \\  report = report + check(target, i * 3)
        \\  log(`${target} done after ${seen} runs`)
        \\}
        \\let approved = deploy.history().map(version => {
        \\  let a = deploy.request_approval({ environment: "staging", version, reason: `${seen} runs` })
        \\  { version, by: a.by, comment: a.comment }
        \\})
        \\return { seen, approved, report }
    ;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var logs: std.ArrayList([]const u8) = .empty;

    var direct: Host = try .init();
    defer direct.deinit();
    direct.state.instant = true;
    const expected = try direct.engine().exec(arena.allocator(), script, .{});
    try testing.expect(expected.outcome == .done);

    var saved: []u8 = &.{};
    defer testing.allocator.free(saved);
    var wait_key: []u8 = &.{};
    defer testing.allocator.free(wait_key);
    var stops: usize = 0;
    const result = while (true) : (stops += 1) {
        // Everything but the two byte strings is made anew for each step.
        var step: std.heap.ArenaAllocator = .init(testing.allocator);
        defer step.deinit();
        const a = step.allocator();
        var host: Host = try .init();
        defer host.deinit();
        const engine = host.engine();
        const report = if (stops == 0)
            try engine.exec(a, script, .{})
        else
            try engine.@"resume"(a, saved, wait_key, .{ .value = try answer(a, wait_key) });
        for (report.logs) |line| try logs.append(arena.allocator(), try arena.allocator().dupe(u8, line));
        switch (report.outcome) {
            .done => |json| break try arena.allocator().dupe(u8, json),
            .failed => |text| {
                std.debug.print("{s}\n", .{text});
                return error.ScriptFailed;
            },
            .suspended => |suspended| {
                testing.allocator.free(saved);
                saved = &.{};
                saved = try testing.allocator.dupe(u8, suspended.snapshot);
                testing.allocator.free(wait_key);
                wait_key = &.{};
                wait_key = try testing.allocator.dupe(u8, suspended.wait_key);
            },
        }
    };
    try testing.expectEqual(2 * 18 + 3, stops);
    try testing.expectEqualStrings(expected.outcome.done, result);
    try testing.expectEqual(expected.logs.len, logs.items.len);
    for (expected.logs, logs.items) |a, b| try testing.expectEqualStrings(a, b);
}

test "a failed job can be caught" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var host: Host = try .init();
    defer host.deinit();
    const engine = host.engine();
    const a = arena.allocator();
    const first = try engine.exec(a, "try { build.run({ target: \"api\" }).status } catch e { `gave up: ${e.message}` }", .{});
    const suspended = first.outcome.suspended;
    const report = try engine.@"resume"(a, suspended.snapshot, suspended.wait_key, .{ .failed = "the runner went away" });
    try testing.expect(report.outcome == .done);
    // The value of a block is not the value of the script.
    try testing.expectEqualStrings("null", report.outcome.done);
}
