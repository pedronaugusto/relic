//! LFS transfers against the in-test server, relic beside git-lfs: what one
//! uploads the other downloads, the credential helpers are asked what git-lfs
//! asks them, ssh is started as git-lfs starts it, and the endpoint is the one
//! `git lfs env` names.
//!
//! Every program these tests run starts from `testlfs.environ`, with a home
//! directory of the test's own and no system configuration, so nothing of
//! the person's — helpers, keychain, agents — is reached. The tests want
//! git-lfs as well as git, and stand aside without it.

const core = @import("relic_core");
const fs = core.fs.engine;
const progress_mod = core.report.progress;
const std = @import("std");
const expect = @import("shakedown").expect;
const gitdate = core.text.date;
const filter_mod = @import("filter.zig");
const suite = @import("../testing/helpers.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const repo_mod = core.repo;
const lfs = @import("lfs.zig");
const lfsapi = @import("api.zig");
const http = std.http;
const lfstransfer = @import("transfer.zig");
const object_walk = core.walk.object.walk;
const testgit = @import("../testing/git.zig");
const testlfs = @import("../testing/lfs.zig");
const testremote = @import("../testing/remote.zig");
const testing_io = @import("../testing/io.zig");
const shakedown = @import("shakedown");
const program = core.process.program;
const auth = core.wire.auth;
const worktree = core.checkout.engine;
const builtin = @import("builtin");
const order = core.text.order;

/// A server, a home, and a place for tools and repositories.
pub const Fixture = struct {
    gpa: Allocator,
    io: Io,
    tmp: testing.TmpDir,
    root: []u8,
    env: std.process.Environ.Map,
    tools: Io.Dir,
    served: Io.Dir,
    server: *testlfs.Server,

    pub fn init(gpa: Allocator, io: Io, options: testlfs.Server.Options) !*Fixture {
        const fx = try gpa.create(Fixture);
        errdefer gpa.destroy(fx);
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        const root = try testremote.absolutePath(gpa, io, tmp.dir);
        errdefer gpa.free(root);
        for ([_][]const u8{ "home", "tools", "served" }) |name| try tmp.dir.createDirPath(io, name);
        const home = try gpa.print("{s}/home", .{root});
        defer gpa.free(home);
        var env = try testlfs.environ(gpa, home);
        errdefer env.deinit();
        // git runs in the test's directory, inside the suite's checkout
        try testlfs.requireGitLfs(gpa, io, &env);
        // The stand-ins go first on the path: git-lfs-authenticate for the
        // stand-in ssh to find.
        const tools_path = try gpa.print("{s}/tools{c}{s}", .{ root, std.Io.Dir.path.delimiter, env.get("PATH").? });
        defer gpa.free(tools_path);
        try env.put("PATH", tools_path);
        var tools = try tmp.dir.openDir(io, "tools", .{});
        errdefer tools.close(io);
        var served = try tmp.dir.openDir(io, "served", .{});
        errdefer served.close(io);
        var opts = options;
        opts.git_root = served;
        const server = try testlfs.Server.start(gpa, io, opts);
        errdefer server.stop();
        fx.* = .{ .gpa = gpa, .io = io, .tmp = tmp, .root = root, .env = env, .tools = tools, .served = served, .server = server };
        try fx.gitIn(served, &.{ "init", "-q", "--bare", "-b", "main", "repo.git" });
        return fx;
    }

    pub fn deinit(fx: *Fixture) void {
        const gpa = fx.gpa;
        defer gpa.destroy(fx);
        fx.server.stop();
        fx.tools.close(fx.io);
        fx.served.close(fx.io);
        fx.env.deinit();
        gpa.free(fx.root);
        fx.tmp.cleanup();
        fx.* = undefined;
    }

    /// `http://127.0.0.1:<port>/repo.git`. The caller's.
    pub fn url(fx: *Fixture) ![]u8 {
        return fx.server.url(fx.gpa, "repo.git");
    }

    /// A directory under the fixture, made if it is not there.
    pub fn dir(fx: *Fixture, name: []const u8) !Io.Dir {
        try fx.tmp.dir.createDirPath(fx.io, name);
        return fx.tmp.dir.openDir(fx.io, name, .{ .iterate = true });
    }

    pub fn path(fx: *Fixture, name: []const u8) ![]u8 {
        return fx.gpa.print("{s}/{s}", .{ fx.root, name });
    }

    /// `git config <name> <value>` in the repository at `d`, written by
    /// relic's writer as git writes it: a setting the transfer under test
    /// reads, git and git-lfs reading the file as one git wrote, for no
    /// process start.
    pub fn config(fx: *Fixture, d: Io.Dir, name: []const u8, value: []const u8) !void {
        var repo = try repo_mod.Repository.open(fx.gpa, fx.io, d, .{ .discover = false });
        defer repo.deinit(fx.io);
        _ = try repo.writeConfig(fx.io, .local, &.{.{ .set = .{ .name = name, .value = value } }}, .{});
    }

    pub fn gitIn(fx: *Fixture, d: Io.Dir, args: []const []const u8) !void {
        const out = try testlfs.git(fx.gpa, fx.io, d, &fx.env, args, true);
        fx.gpa.free(out);
    }

    pub fn gitOut(fx: *Fixture, d: Io.Dir, args: []const []const u8) ![]u8 {
        return testlfs.git(fx.gpa, fx.io, d, &fx.env, args, true);
    }

    /// Run git with `name=value` set on top of the fixture's environment.
    pub fn gitWith(fx: *Fixture, d: Io.Dir, set: []const [2][]const u8, args: []const []const u8) !void {
        var env = try fx.env.clone(fx.gpa);
        defer env.deinit();
        for (set) |pair| try env.put(pair[0], pair[1]);
        const out = try testlfs.git(fx.gpa, fx.io, d, &env, args, true);
        fx.gpa.free(out);
    }

    /// A working repository with git-lfs's filters, `origin` at the server
    /// and `helper` as its only credential helper.
    pub fn workRepo(fx: *Fixture, name: []const u8, helper: []const u8) !Io.Dir {
        const d = try fx.dir(name);
        const u = try fx.url();
        defer fx.gpa.free(u);
        try fx.gitIn(d, &.{ "init", "-q", "-b", "main" });
        try fx.lfsFilters(d);
        // `git remote add origin <url>`'s settings.
        try fx.config(d, "remote.origin.url", u);
        try fx.config(d, "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*");
        try fx.config(d, "credential.helper", helper);
        try fx.config(d, "lfs.transfer.maxretrydelay", "0");
        return d;
    }

    /// A clone of the served repository, pointers left as they are.
    pub fn cloneRepo(fx: *Fixture, name: []const u8, helper: []const u8) !Io.Dir {
        const u = try fx.url();
        defer fx.gpa.free(u);
        const dest = try fx.path(name);
        defer fx.gpa.free(dest);
        try fx.gitWith(fx.tmp.dir, &.{.{ "GIT_LFS_SKIP_SMUDGE", "1" }}, &.{ "clone", "-q", u, dest });
        const d = try fx.tmp.dir.openDir(fx.io, name, .{ .iterate = true });
        try fx.lfsFilters(d);
        try fx.config(d, "credential.helper", helper);
        try fx.config(d, "lfs.transfer.maxretrydelay", "0");
        return d;
    }

    /// The filters `git lfs install` writes, in the repository's own
    /// configuration.
    pub fn lfsFilters(fx: *Fixture, d: Io.Dir) !void {
        try fx.config(d, "filter.lfs.clean", "git-lfs clean -- %f");
        try fx.config(d, "filter.lfs.smudge", "git-lfs smudge -- %f");
        try fx.config(d, "filter.lfs.process", "git-lfs filter-process");
        try fx.config(d, "filter.lfs.required", "true");
    }

    pub fn programs(fx: *Fixture) program.Programs {
        return .{ .environ = &fx.env };
    }
};

/// Bytes that do not compress, seeded so a test's objects are the same in
/// every run.
pub fn noise(gpa: Allocator, len: usize, seed: u64) ![]u8 {
    const bytes = try gpa.alloc(u8, len);
    var prng: std.Random.DefaultPrng = .init(seed);
    prng.random().bytes(bytes);
    return bytes;
}

pub const attributes = "*.bin filter=lfs diff=lfs merge=lfs -text\n";

/// Every object relic would push from `HEAD` of the repository at `d`,
/// uploaded as a push uploads them.
pub fn relicUploadHead(fx: *Fixture, d: Io.Dir, options: lfstransfer.Options) !lfstransfer.Outcome {
    var repo = try repo_mod.Repository.open(fx.gpa, fx.io, d, .{});
    defer repo.deinit(fx.io);
    const head = (try repo.head(fx.io)).?;
    defer fx.gpa.free(head.name);
    var collected = try object_walk.missing(fx.gpa, fx.io, repo.objectDatabase(), &.{head.oid}, .{ .exclude = &.{} });
    defer collected.deinit();
    const server = try lfsapi.Server.open(fx.gpa, fx.io, &repo, "origin", .{ .means = .{ .programs = fx.programs(), .network = &testlfs.network } });
    defer server.deinit(fx.io);
    return lfstransfer.pushObjects(std.testing.io, server, repo.objectDatabase(), collected.entries, options);
}

/// Fail with every failure's message printed.
pub fn expectNoFailures(outcome: *const lfstransfer.Outcome) !void {
    if (outcome.failures() == 0) return;
    for (outcome.results) |r| {
        if (r.isFailure()) std.debug.print("{s} {s}: {s}\n", .{ r.name, @tagName(r.status), r.message orelse "" });
    }
    return error.TestUnexpectedResult;
}

pub fn expectFile(fx: *Fixture, d: Io.Dir, name: []const u8, want: []const u8) !void {
    const have = try d.readFileAlloc(fx.io, name, fx.gpa, .limited(64 << 20));
    defer fx.gpa.free(have);
    try expect.equalSlices(u8, want, have);
}

test "what relic uploads git lfs pull downloads, what git-lfs pushes relic pulls, and the helpers hear the same" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{ .users = &.{
        .{ .name = "ada", .password = "secret" },
        .{ .name = "bob", .password = "hunter2" },
    } });
    defer fx.deinit();
    const ours_helper = try testlfs.credentialHelper(gpa, io, fx.tools, "ours-helper", "ada", "secret");
    defer gpa.free(ours_helper);
    const theirs_helper = try testlfs.credentialHelper(gpa, io, fx.tools, "theirs-helper", "bob", "hunter2");
    defer gpa.free(theirs_helper);

    var ours = try fx.workRepo("ours", ours_helper);
    defer ours.close(io);
    const big = try noise(gpa, 300 * 1024, 1);
    defer gpa.free(big);
    try ours.writeFile(io, .{ .sub_path = ".gitattributes", .data = attributes });
    try ours.writeFile(io, .{ .sub_path = "big.bin", .data = big });
    try ours.createDirPath(io, "art");
    try ours.writeFile(io, .{ .sub_path = "art/small.bin", .data = "small but tracked\n" });
    try fx.gitIn(ours, &.{ "add", "-A" });
    try fx.gitIn(ours, &.{ "commit", "-q", "-m", "one" });
    try fx.gitIn(ours, &.{ "push", "-q", "--no-verify", "origin", "main" });

    {
        var outcome = try relicUploadHead(fx, ours, .{ .ref = "refs/heads/main" });
        defer outcome.deinit();
        try expect.equal(@as(usize, 2), outcome.results.len);
        try expectNoFailures(&outcome);
        for (outcome.results) |r| try expect.equal(lfstransfer.Result.Status.transferred, r.status);
    }
    try expect.equal(@as(usize, 2), fx.server.objectCount());

    // git-lfs downloads what relic uploaded.
    var theirs = try fx.cloneRepo("theirs", theirs_helper);
    defer theirs.close(io);
    try fx.gitIn(theirs, &.{ "lfs", "pull" });
    try expectFile(fx, theirs, "big.bin", big);
    try expectFile(fx, theirs, "art/small.bin", "small but tracked\n");

    // Each asked its own helper the same things: get, then store once the
    // credential worked.
    {
        const a = try fx.tools.readFileAlloc(io, "ours-helper.log", gpa, .unlimited);
        defer gpa.free(a);
        const b = try fx.tools.readFileAlloc(io, "theirs-helper.log", gpa, .unlimited);
        defer gpa.free(b);
        const b_as_ada = try std.mem.replaceOwned(u8, gpa, b, "username=bob\npassword=hunter2", "username=ada\npassword=secret");
        defer gpa.free(b_as_ada);
        try testing.expectEqualStrings(b_as_ada, a);
        try testing.expect(std.mem.startsWith(u8, a, "== get\nprotocol=http\nhost=127.0.0.1:"));
    }

    // git-lfs pushes a new object, and relic pulls it into place.
    const newer = try noise(gpa, 120 * 1024, 2);
    defer gpa.free(newer);
    try theirs.writeFile(io, .{ .sub_path = "newer.bin", .data = newer });
    try fx.gitIn(theirs, &.{ "add", "-A" });
    try fx.gitIn(theirs, &.{ "commit", "-q", "-m", "two" });
    try fx.gitIn(theirs, &.{ "lfs", "push", "origin", "main" });
    try fx.gitIn(theirs, &.{ "push", "-q", "--no-verify", "origin", "main" });
    try expect.equal(@as(usize, 3), fx.server.objectCount());

    try fx.gitWith(ours, &.{.{ "GIT_LFS_SKIP_SMUDGE", "1" }}, &.{ "pull", "-q", "--no-rebase", "origin", "main" });
    {
        var repo = try repo_mod.Repository.open(gpa, io, ours, .{});
        defer repo.deinit(io);
        const server = try lfsapi.Server.open(gpa, io, &repo, "origin", .{ .means = .{ .programs = fx.programs(), .network = &testlfs.network } });
        defer server.deinit(io);
        var pulled = try lfstransfer.pull(io, server, &repo, .{});
        defer pulled.deinit();
        try expect.equal(@as(usize, 0), pulled.fetched.failures());
        try expect.equal(@as(u32, 1), pulled.replaced);
    }
    try expectFile(fx, ours, "newer.bin", newer);
    const status = try fx.gitOut(ours, &.{ "status", "--porcelain" });
    defer gpa.free(status);
    try testing.expectEqualStrings("", status);
}

/// Commit `files` in a fresh work repository `name`, with git-lfs's clean.
pub fn committed(fx: *Fixture, name: []const u8, helper: []const u8, files: []const [2][]const u8) !Io.Dir {
    var d = try fx.workRepo(name, helper);
    errdefer d.close(fx.io);
    try d.writeFile(fx.io, .{ .sub_path = ".gitattributes", .data = attributes });
    for (files) |f| {
        if (std.Io.Dir.path.dirnamePosix(f[0])) |parent| try d.createDirPath(fx.io, parent);
        try d.writeFile(fx.io, .{ .sub_path = f[0], .data = f[1] });
    }
    try fx.gitIn(d, &.{ "add", "-A" });
    try fx.gitIn(d, &.{ "commit", "-q", "-m", "files" });
    return d;
}

/// Delete the LFS store of the repository at `d`, so every object has to
/// come from somewhere else.
pub fn emptyStore(fx: *Fixture, d: Io.Dir) !void {
    try d.deleteTree(fx.io, ".git/lfs");
}

pub fn openServer(fx: *Fixture, repo: *repo_mod.Repository) !*lfsapi.Server {
    return lfsapi.Server.open(fx.gpa, fx.io, repo, "origin", .{ .means = .{ .programs = fx.programs(), .network = &testlfs.network } });
}

test "ssh is started for git-lfs-authenticate as git-lfs starts it, and its token is what the server takes" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{ .tokens = &.{.{ .token = "t0k3n", .user = "ada" }} });
    defer fx.deinit();
    const fake_ssh = try testremote.fakeSsh(gpa, io, fx.tools);
    defer gpa.free(fake_ssh);
    const href = try fx.server.url(gpa, "repo.git/info/lfs");
    defer gpa.free(href);
    const auth_script = try testlfs.authenticateScript(gpa, io, fx.tools, href, "t0k3n");
    defer gpa.free(auth_script);
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);

    const content = try noise(gpa, 64 * 1024, 3);
    defer gpa.free(content);
    var ours = try committed(fx, "ours", nobody, &.{.{ "a.bin", content }});
    defer ours.close(io);
    const ssh_url = "ssh://git@example.invalid:2222/org/repo.git";
    try fx.gitIn(ours, &.{ "remote", "set-url", "origin", ssh_url });
    try fx.config(ours, "core.sshCommand", fake_ssh);
    try fx.config(ours, "lfs.sshtransfer", "never");

    {
        var outcome = try relicUploadHead(fx, ours, .{});
        defer outcome.deinit();
        try expectNoFailures(&outcome);
    }
    try expect.equal(@as(usize, 1), fx.server.objectCount());

    // Two clones fetch it back, one with git-lfs and one with relic; ssh is
    // handed the same arguments by each.
    const ours_path = try fx.path("ours");
    defer gpa.free(ours_path);
    var logs: [2][]u8 = .{ &.{}, &.{} };
    defer for (logs) |l| gpa.free(l);
    for ([_][]const u8{ "by-git", "by-relic" }, 0..) |name, i| {
        const dest = try fx.path(name);
        defer gpa.free(dest);
        try fx.gitWith(fx.tmp.dir, &.{.{ "GIT_LFS_SKIP_SMUDGE", "1" }}, &.{ "clone", "-q", ours_path, dest });
        var d = try fx.tmp.dir.openDir(io, name, .{});
        defer d.close(io);
        try fx.lfsFilters(d);
        try fx.gitIn(d, &.{ "remote", "set-url", "origin", ssh_url });
        try fx.config(d, "core.sshCommand", fake_ssh);
        try fx.config(d, "lfs.sshtransfer", "never");
        fx.tools.deleteFile(io, "fake-ssh.log") catch |err| if (err != error.FileNotFound) return err;
        if (i == 0) {
            try fx.gitIn(d, &.{ "lfs", "pull" });
        } else {
            var repo = try repo_mod.Repository.open(gpa, io, d, .{});
            defer repo.deinit(io);
            const server = try openServer(fx, &repo);
            defer server.deinit(io);
            var pulled = try lfstransfer.pull(io, server, &repo, .{});
            defer pulled.deinit();
            try expect.equal(@as(usize, 0), pulled.fetched.failures());
        }
        try expectFile(fx, d, "a.bin", content);
        logs[i] = try fx.tools.readFileAlloc(io, "fake-ssh.log", gpa, .unlimited);
    }
    try testing.expectEqualStrings(logs[0], logs[1]);
    try testing.expect(std.mem.find(u8, logs[1], "[git-lfs-authenticate /org/repo.git download]") != null);
    // No request went out without the token.
    const seen = try fx.server.requests(gpa);
    defer gpa.free(seen);
    try testing.expect(std.mem.find(u8, seen, " ?\n") == null);
}

test "a retry's batch answered about another object leaves the object out, and it is not transferred" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const content = try noise(gpa, 8 * 1024, 63);
    defer gpa.free(content);
    var ours = try committed(fx, "ours", "!false", &.{.{ "a.bin", content }});
    defer ours.close(io);
    fx.server.setBatchesAnswered(1);
    try fx.server.fail(.{ .route = .upload, .status = 500 });
    var pushed = try relicUploadHead(fx, ours, .{});
    defer pushed.deinit();
    try expect.equal(@as(usize, 1), pushed.results.len);
    try expect.equal(lfstransfer.Result.Status.failed, pushed.results[0].status);
    try testing.expectEqualStrings("the server's answer left the object out", pushed.results[0].message.?);
    try expect.equal(@as(usize, 0), fx.server.objectCount());
}

test "a failed transfer is retried with a fresh batch, a 429 is waited out, and one that keeps failing is named" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    const one = try noise(gpa, 40 * 1024, 4);
    defer gpa.free(one);
    const two = try noise(gpa, 50 * 1024, 5);
    defer gpa.free(two);
    var ours = try committed(fx, "ours", nobody, &.{ .{ "one.bin", one }, .{ "two.bin", two } });
    defer ours.close(io);
    try fx.config(ours, "lfs.transfer.maxretries", "2");

    try fx.server.fail(.{ .route = .batch, .status = 429, .retry_after = "0" });
    try fx.server.fail(.{ .route = .upload, .status = 500 });
    try fx.server.fail(.{ .route = .upload, .status = 503 });
    {
        var outcome = try relicUploadHead(fx, ours, .{});
        defer outcome.deinit();
        try expectNoFailures(&outcome);
    }
    try expect.equal(@as(usize, 2), fx.server.objectCount());
    {
        const seen = try fx.server.requests(gpa);
        defer gpa.free(seen);
        // The 429, the first batch, and one batch per retried object.
        try expect.equal(@as(usize, 4), std.mem.count(u8, seen, "POST /objects/batch"));
        try expect.equal(@as(usize, 4), std.mem.count(u8, seen, "PUT /objects/"));
    }

    try emptyStore(fx, ours);
    for (0..3) |_| try fx.server.fail(.{ .route = .download, .status = 500 });
    var repo = try repo_mod.Repository.open(gpa, io, ours, .{});
    defer repo.deinit(io);
    const server = try openServer(fx, &repo);
    defer server.deinit(io);
    var fetched = try lfstransfer.fetch(io, server, &repo, .{ .transfer = .{ .concurrency = 1 } });
    defer fetched.deinit();
    try expect.equal(@as(usize, 1), fetched.failures());
    var failed: ?lfstransfer.Result = null;
    for (fetched.results) |r| if (r.isFailure()) {
        failed = r;
    };
    try expect.equal(lfstransfer.Result.Status.failed, failed.?.status);
    try testing.expect(std.mem.find(u8, failed.?.message.?, "HTTP 500") != null);

    // An object the server does not have is refused by the server's words.
    try fx.server.putObject(&testlfs.sha256Hex("x"), "y");
    var missing = try lfstransfer.download(io, server, &.{.{ .oid = testlfs.sha256Hex("absent"), .size = 6, .name = "absent.bin" }}, .{});
    defer missing.deinit();
    try expect.equal(lfstransfer.Result.Status.refused, missing.results[0].status);
    try testing.expectEqualStrings("[404] Object does not exist", missing.results[0].message.?);
}

test "a remote on this machine has its objects copied store to store, and git-lfs reads what relic put there" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    const content = try noise(gpa, 90 * 1024, 6);
    defer gpa.free(content);
    var ours = try committed(fx, "ours", nobody, &.{.{ "art/a.bin", content }});
    defer ours.close(io);
    const bare = try fx.path("served/local.git");
    defer gpa.free(bare);
    try fx.gitIn(fx.served, &.{ "init", "-q", "--bare", "-b", "main", "local.git" });
    try fx.gitIn(ours, &.{ "remote", "set-url", "origin", bare });
    try fx.gitIn(ours, &.{ "push", "-q", "--no-verify", "origin", "main" });
    {
        var outcome = try relicUploadHead(fx, ours, .{});
        defer outcome.deinit();
        try expectNoFailures(&outcome);
        try expect.equal(lfstransfer.Result.Status.transferred, outcome.results[0].status);
    }
    const oid = testlfs.sha256Hex(content);
    var path_buf: [256]u8 = undefined;
    const stored = try std.mem.print(&path_buf, "served/local.git/lfs/objects/{s}/{s}/{s}", .{ oid[0..2], oid[2..4], &oid });
    try expectFile(fx, fx.tmp.dir, stored, content);

    // git-lfs pulls it from there.
    const dest = try fx.path("theirs");
    defer gpa.free(dest);
    try fx.gitWith(fx.tmp.dir, &.{.{ "GIT_LFS_SKIP_SMUDGE", "1" }}, &.{ "clone", "-q", bare, dest });
    var theirs = try fx.tmp.dir.openDir(io, "theirs", .{});
    defer theirs.close(io);
    try fx.lfsFilters(theirs);
    try fx.gitIn(theirs, &.{ "lfs", "pull" });
    try expectFile(fx, theirs, "art/a.bin", content);

    // And relic pulls what git-lfs pushed there.
    const more = try noise(gpa, 30 * 1024, 7);
    defer gpa.free(more);
    try theirs.writeFile(io, .{ .sub_path = "more.bin", .data = more });
    try fx.gitIn(theirs, &.{ "add", "-A" });
    try fx.gitIn(theirs, &.{ "commit", "-q", "-m", "more" });
    try fx.gitIn(theirs, &.{ "lfs", "push", "origin", "main" });
    try fx.gitIn(theirs, &.{ "push", "-q", "--no-verify", "origin", "main" });
    try fx.gitWith(ours, &.{.{ "GIT_LFS_SKIP_SMUDGE", "1" }}, &.{ "pull", "-q", "--no-rebase", "origin", "main" });
    var repo = try repo_mod.Repository.open(gpa, io, ours, .{});
    defer repo.deinit(io);
    const server = try openServer(fx, &repo);
    defer server.deinit(io);
    var pulled = try lfstransfer.pull(io, server, &repo, .{});
    defer pulled.deinit();
    try expect.equal(@as(usize, 0), pulled.fetched.failures());
    try expectFile(fx, ours, "more.bin", more);
}

test "a remote on this machine is reached by a URL with escapes, a host or a scheme in capitals, and by a path with a percent sign" {
    const gpa = testing.allocator;
    const io = testing.io;
    const windows = builtin.target.os.tag == .windows;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    var ours = try committed(fx, "ours", nobody, &.{.{ "a.bin", "copied\n" }});
    defer ours.close(io);
    const served = try fx.path("served");
    defer gpa.free(served);
    const slashed = try gpa.dupe(u8, served);
    defer gpa.free(slashed);
    std.mem.replaceScalar(u8, slashed, '\\', '/');
    const root = if (windows) "/" else "";
    const oid = testlfs.sha256Hex("copied\n");
    for ([_]struct { before: []const u8, name: []const u8, disk: []const u8 }{
        .{ .before = "file://" ++ root, .name = "my%20repo.git", .disk = "my repo.git" },
        .{ .before = "FILE://" ++ root, .name = "in%20capitals.git", .disk = "in capitals.git" },
        // Windows reads a host as a share's.
        .{ .before = if (windows) "file://" ++ root else "file://localhost", .name = "of%20a%20host.git", .disk = "of a host.git" },
        .{ .before = "", .name = "a%20b.git", .disk = "a%20b.git" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.disk});
        try fx.gitIn(fx.served, &.{ "init", "-q", "--bare", "-b", "main", case.disk });
        const url = try gpa.print("{s}{s}/{s}", .{ case.before, slashed, case.name });
        defer gpa.free(url);
        try fx.config(ours, "lfs.url", url);
        var outcome = try relicUploadHead(fx, ours, .{});
        defer outcome.deinit();
        try expectNoFailures(&outcome);
        try expect.equal(lfstransfer.Result.Status.transferred, outcome.results[0].status);
        var path_buf: [256]u8 = undefined;
        const stored = try std.mem.print(&path_buf, "{s}/lfs/objects/{s}/{s}/{s}", .{ case.disk, oid[0..2], oid[2..4], &oid });
        try expectFile(fx, fx.served, stored, "copied\n");
    }
}

test "a cancel that lands as a remote on this machine is opened is Canceled, not a remote that cannot be read" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    var ours = try committed(fx, "ours", nobody, &.{.{ "a.bin", "copied\n" }});
    defer ours.close(io);
    const bare = try fx.path("served/local.git");
    defer gpa.free(bare);
    try fx.gitIn(fx.served, &.{ "init", "-q", "--bare", "-b", "main", "local.git" });
    try fx.gitIn(ours, &.{ "remote", "set-url", "origin", bare });
    var repo = try repo_mod.Repository.open(gpa, io, ours, .{});
    defer repo.deinit(io);
    const server = try openServer(fx, &repo);
    defer server.deinit(io);
    const object: lfstransfer.Object = .{ .oid = testlfs.sha256Hex("copied\n"), .size = "copied\n".len };
    for ([_]struct { shakedown.IoFault, lfstransfer.Error }{
        .{ .cancel, error.Canceled },
        .{ .{ .fail = error.AccessDenied }, error.LfsLocalRemoteUnreadable },
    }) |case| {
        const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirOpenDir, .n = 1, .path = .{ .suffix = "local.git" } } }, .fault = case[0], .times = 1 }};
        const faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
        defer faults.deinit();
        try expect.failure(case[1], lfstransfer.upload(faults.io(), server, &.{object}, .{}));
        try expect.equal(@as(usize, 1), faults.fired().len);
    }
}

test "checkout fetches what the store lacks through the server, many at once, and says so on the calling task" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    var files: [12][2][]const u8 = undefined;
    var names: [12][16]u8 = undefined;
    var total: u64 = 0;
    for (&files, 0..) |*f, i| {
        f[0] = try std.mem.print(&names[i], "f{d:0>2}.bin", .{i});
        f[1] = try noise(gpa, 10 * 1024 + i * 1000, 100 + i);
        total += f[1].len;
    }
    defer for (files) |f| gpa.free(f[1]);
    var ours = try committed(fx, "ours", nobody, &files);
    defer ours.close(io);
    {
        var outcome = try relicUploadHead(fx, ours, .{});
        defer outcome.deinit();
        try expectNoFailures(&outcome);
    }
    try emptyStore(fx, ours);
    for (files) |f| try ours.deleteFile(io, f[0]);

    var repo = try repo_mod.Repository.open(gpa, io, ours, .{});
    defer repo.deinit(io);
    const server = try openServer(fx, &repo);
    defer server.deinit(io);
    const Heard = struct {
        const Self = @This();
        objects: u64 = 0,
        bytes: u64 = 0,
        total: u64 = 0,
        calls: usize = 0,
        thread: std.Thread.Id,
        wrong_thread: bool = false,
        interface: progress_mod.Reporter = .{ .vtable = &.{ .report = report } },
        fn report(reporter: *progress_mod.Reporter, event: progress_mod.Event) void {
            const h: *Self = @fieldParentPtr("interface", reporter);
            h.calls += 1;
            if (std.Thread.getCurrentId() != h.thread) h.wrong_thread = true;
            switch (event) {
                .lfs_objects => |c| h.objects = c.done,
                .lfs_bytes => |c| {
                    h.bytes = c.done;
                    h.total = c.total;
                },
                else => {},
            }
        }
    };
    var heard: Heard = .{ .thread = std.Thread.getCurrentId() };
    var fetcher: lfstransfer.Fetcher = .{ .server = server, .options = .{
        .concurrency = 4,
        .progress = .{ .reporter = &heard.interface },
    } };
    defer fetcher.deinit();

    var drivers = try filter_mod.load(gpa, io, &repo, .{ .fetch = fetcher.fetcher() });
    defer drivers.deinit(io);
    var state = try repo.loadWorktree(io, .{ .filters = .{ .drivers = &drivers } });
    defer state.deinit(io);
    const rules = state.rules();
    var index = try repo.openIndex(io);
    defer index.deinit();
    const tree = (try repo.headTree(io)).?;
    // Every file is written again, as `git checkout -f` writes it.
    const outcome = try worktree.checkout(gpa, io, ours, .{ .index = &index, .db = repo.objectDatabase(), .tree = tree, .mode = .force }, .{ .rules = rules, .programs = null });
    try expect.equal(@as(u32, 0), outcome.native_fallbacks);
    for (files) |f| try expectFile(fx, ours, f[0], f[1]);
    try expect.equal(@as(u64, files.len), heard.objects);
    try expect.equal(total, heard.bytes);
    try expect.equal(total, heard.total);
    try testing.expect(!heard.wrong_thread);
    try expect.equal(@as(usize, 0), fetcher.last.?.failures());
}

test "the endpoint and its access are the ones git lfs env names" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const Case = struct { config: []const []const u8, lfsconfig: ?[]const u8 = null };
    const cases = [_]Case{
        .{ .config = &.{ "remote.origin.url", "https://git.example.com/org/repo.git" } },
        .{ .config = &.{ "remote.origin.url", "https://git.example.com/org/repo" } },
        .{ .config = &.{ "remote.origin.url", "git@git.example.com:org/repo.git" } },
        .{ .config = &.{ "remote.origin.url", "ssh://ada@git.example.com:2222/org/repo" } },
        .{ .config = &.{ "remote.origin.url", "https://git.example.com/r.git", "remote.origin.lfsurl", "https://lfs.example.com/r" } },
        .{ .config = &.{ "remote.origin.url", "https://git.example.com/r.git", "lfs.url", "https://lfs.example.com/all", "lfs.https://lfs.example.com/.access", "basic" } },
        .{ .config = &.{ "remote.origin.url", "gh:org/r", "url.https://mirror.example.com/.insteadOf", "gh:" } },
        .{ .config = &.{ "remote.origin.url", "https://git.example.com/r.git" }, .lfsconfig = "[lfs]\n\turl = https://from-file.example.com/lfs\n" },
    };
    for (cases, 0..) |case, n| {
        var name_buf: [16]u8 = undefined;
        const name = try std.mem.print(&name_buf, "env{d}", .{n});
        var d = try fx.dir(name);
        defer d.close(io);
        try fx.gitIn(d, &.{ "init", "-q", "-b", "main" });
        var i: usize = 0;
        while (i < case.config.len) : (i += 2) try fx.config(d, case.config[i], case.config[i + 1]);
        if (case.lfsconfig) |text| try d.writeFile(io, .{ .sub_path = ".lfsconfig", .data = text });
        const env = try fx.gitOut(d, &.{ "lfs", "env" });
        defer gpa.free(env);
        const line_start = (std.mem.find(u8, env, "\nEndpoint=") orelse return error.TestUnexpectedResult) + 1;
        const line = env[line_start .. std.mem.findScalarPos(u8, env, line_start, '\n') orelse env.len];

        var repo = try repo_mod.Repository.open(gpa, io, d, .{});
        defer repo.deinit(io);
        const server = try openServer(fx, &repo);
        defer server.deinit(io);
        const e = try server.client.endpoint(io, .download);
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const access = try server.settings.urlGet(arena_state.allocator(), "lfs", e.url, "access");
        const ours = try gpa.print("Endpoint={s} (auth={s})", .{ e.url, access orelse "none" });
        defer gpa.free(ours);
        try testing.expectEqualStrings(line, ours);
        if (e.ssh) |ssh| {
            const ssh_line = try gpa.print("\n  SSH={s}:{s}\n", .{ ssh.user_and_host, ssh.path });
            defer gpa.free(ssh_line);
            try testing.expect(std.mem.find(u8, env, ssh_line) != null);
        }
    }
}

test "the user and the password of lfs.url and of the remote's URL are sent decoded, and no helper is asked" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{ .users = &.{.{ .name = "ada", .password = "p@ss" }} });
    defer fx.deinit();
    const helper = try testlfs.credentialHelper(gpa, io, fx.tools, "helper", "ada", "p@ss");
    defer gpa.free(helper);
    const content = try noise(gpa, 8 * 1024, 62);
    defer gpa.free(content);
    try fx.server.putObject(&testlfs.sha256Hex(content), content);
    var ours = try committed(fx, "ours", helper, &.{.{ "a.bin", content }});
    defer ours.close(io);
    const remote = try gpa.print("http://%61da:p%40ss@127.0.0.1:{d}/repo.git", .{fx.server.port});
    defer gpa.free(remote);
    const lfs_url = try gpa.print("{s}/info/lfs", .{remote});
    defer gpa.free(lfs_url);
    for ([_][2][]const u8{ .{ "remote.origin.url", remote }, .{ "lfs.url", lfs_url } }) |setting| {
        try fx.config(ours, setting[0], setting[1]);
        try emptyStore(fx, ours);
        var repo = try repo_mod.Repository.open(gpa, io, ours, .{});
        defer repo.deinit(io);
        const server = try openServer(fx, &repo);
        defer server.deinit(io);
        var fetched = try lfstransfer.fetch(io, server, &repo, .{});
        defer fetched.deinit();
        try expect.equal(@as(usize, 1), fetched.results.len);
        try expectNoFailures(&fetched);
    }
    try expect.failure(error.FileNotFound, fx.tools.access(io, "helper.log", .{}));
}

test "a refused credential is erased, as git-lfs erases it, and the transfer says so" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{ .users = &.{.{ .name = "ada", .password = "secret" }} });
    defer fx.deinit();
    const wrong_git = try testlfs.removableCredentialHelper(gpa, io, fx.tools, "wrong-git", "ada", "wrong");
    defer gpa.free(wrong_git);
    const wrong_relic = try testlfs.removableCredentialHelper(gpa, io, fx.tools, "wrong-relic", "ada", "wrong");
    defer gpa.free(wrong_relic);
    const content = try noise(gpa, 20 * 1024, 8);
    defer gpa.free(content);
    try fx.server.putObject(&testlfs.sha256Hex(content), content);
    var ours = try committed(fx, "ours", wrong_relic, &.{.{ "a.bin", content }});
    defer ours.close(io);
    try fx.gitIn(ours, &.{ "push", "-q", "--no-verify", "origin", "main" });
    try emptyStore(fx, ours);

    var theirs = try fx.cloneRepo("theirs", wrong_git);
    defer theirs.close(io);
    const out = testlfs.git(gpa, io, theirs, &fx.env, &.{ "lfs", "fetch" }, false);
    if (out) |o| {
        gpa.free(o);
        return error.TestUnexpectedResult;
    } else |_| {}

    var repo = try repo_mod.Repository.open(gpa, io, ours, .{});
    defer repo.deinit(io);
    const server = try openServer(fx, &repo);
    defer server.deinit(io);
    var fetched = try lfstransfer.fetch(io, server, &repo, .{});
    defer fetched.deinit();
    try expect.equal(@as(usize, 1), fetched.failures());
    try expect.equal(lfstransfer.Result.Status.failed, fetched.results[0].status);
    try testing.expect(std.mem.startsWith(u8, fetched.results[0].message.?, "no credential for "));
    _ = try fx.tools.statFile(io, "wrong-git.erased", .{});
    _ = try fx.tools.statFile(io, "wrong-relic.erased", .{});

    const theirs_log = try fx.tools.readFileAlloc(io, "wrong-git.log", gpa, .unlimited);
    defer gpa.free(theirs_log);
    const ours_log = try fx.tools.readFileAlloc(io, "wrong-relic.log", gpa, .unlimited);
    defer gpa.free(ours_log);
    try testing.expectEqualStrings(theirs_log, ours_log);
}

test "a failed transfer's message holds no user part of the action's URL" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{ .href_base = "http://ada:s3cret@objects.invalid" });
    defer fx.deinit();
    const content = try noise(gpa, 8 * 1024, 61);
    defer gpa.free(content);
    var ours = try committed(fx, "ours", "!false", &.{.{ "a.bin", content }});
    defer ours.close(io);
    const key = try gpa.print("url.http://127.0.0.1:{d}.insteadOf", .{fx.server.port});
    defer gpa.free(key);
    try fx.config(ours, key, "http://ada:s3cret@objects.invalid");
    try fx.config(ours, "lfs.transfer.enablehrefrewrite", "true");
    try fx.config(ours, "lfs.transfer.maxretries", "1");
    const want = try gpa.print("HTTP 403 from http://objects.invalid/repo.git/info/lfs/objects/{s}", .{&testlfs.sha256Hex(content)});
    defer gpa.free(want);

    for (0..2) |_| try fx.server.fail(.{ .route = .upload, .status = 403 });
    {
        var pushed = try relicUploadHead(fx, ours, .{});
        defer pushed.deinit();
        try expect.equal(@as(usize, 1), pushed.failures());
        try testing.expectEqualStrings(want, pushed.results[0].message.?);
    }

    try fx.server.putObject(&testlfs.sha256Hex(content), content);
    try emptyStore(fx, ours);
    for (0..2) |_| try fx.server.fail(.{ .route = .download, .status = 403 });
    var repo = try repo_mod.Repository.open(gpa, io, ours, .{});
    defer repo.deinit(io);
    const server = try openServer(fx, &repo);
    defer server.deinit(io);
    var fetched = try lfstransfer.fetch(io, server, &repo, .{});
    defer fetched.deinit();
    try expect.equal(@as(usize, 1), fetched.failures());
    try testing.expectEqualStrings(want, fetched.results[0].message.?);
}

test "an action's URL is rewritten by insteadOf when git-lfs's setting asks, and an adapter relic lacks is refused by name" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{ .href_base = "http://objects.invalid" });
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    const content = try noise(gpa, 8 * 1024, 9);
    defer gpa.free(content);
    try fx.server.putObject(&testlfs.sha256Hex(content), content);
    var ours = try committed(fx, "ours", nobody, &.{.{ "a.bin", content }});
    defer ours.close(io);
    try emptyStore(fx, ours);
    const real = try fx.server.url(gpa, "");
    defer gpa.free(real);
    const key = try gpa.print("url.{s}.insteadOf", .{real[0 .. real.len - 1]});
    defer gpa.free(key);
    try fx.config(ours, key, "http://objects.invalid");
    try fx.config(ours, "lfs.transfer.maxretries", "1");

    for ([_]bool{ false, true }) |rewrite| {
        try fx.config(ours, "lfs.transfer.enablehrefrewrite", if (rewrite) "true" else "false");
        var repo = try repo_mod.Repository.open(gpa, io, ours, .{});
        defer repo.deinit(io);
        const server = try openServer(fx, &repo);
        defer server.deinit(io);
        var fetched = try lfstransfer.fetch(io, server, &repo, .{});
        defer fetched.deinit();
        try expect.equal(@as(usize, if (rewrite) 0 else 1), fetched.failures());
    }

    fx.server.options.transfer = "tus";
    try emptyStore(fx, ours);
    var repo = try repo_mod.Repository.open(gpa, io, ours, .{});
    defer repo.deinit(io);
    const server = try openServer(fx, &repo);
    defer server.deinit(io);
    try expect.failure(error.LfsTransferUnsupported, lfstransfer.fetch(io, server, &repo, .{}));
}

test "an .lfsconfig missing from the working tree is read from the index, then from HEAD, as git-lfs reads it, by the server and by checkout" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    var d = try fx.dir("r");
    defer d.close(io);
    try fx.gitIn(d, &.{ "init", "-q", "-b", "main" });
    try fx.config(d, "remote.origin.url", "https://git.example.com/r.git");
    try d.writeFile(io, .{ .sub_path = ".lfsconfig", .data = "[lfs]\n\turl = https://from-head.example.com/lfs\n" });
    try fx.gitIn(d, &.{ "add", ".lfsconfig" });
    try fx.gitIn(d, &.{ "commit", "-q", "-m", "lfsconfig" });
    try d.writeFile(io, .{ .sub_path = ".lfsconfig", .data = "[lfs]\n\turl = https://from-index.example.com/lfs\n" });
    try fx.gitIn(d, &.{ "add", ".lfsconfig" });
    try d.writeFile(io, .{ .sub_path = ".lfsconfig", .data = "[lfs]\n\turl = https://from-tree.example.com/lfs\n" });

    const stages = [_]struct { step: ?[]const []const u8, want: []const u8 }{
        .{ .step = null, .want = "https://from-tree.example.com/lfs" },
        .{ .step = &.{"rm-file"}, .want = "https://from-index.example.com/lfs" },
        .{ .step = &.{ "rm", "-q", "--cached", ".lfsconfig" }, .want = "https://from-head.example.com/lfs" },
    };
    for (stages) |stage| {
        if (stage.step) |args| {
            if (args.len == 1) try d.deleteFile(io, ".lfsconfig") else try fx.gitIn(d, args);
        }
        const env = try fx.gitOut(d, &.{ "lfs", "env" });
        defer gpa.free(env);
        var want_buf: [128]u8 = undefined;
        const want = try std.mem.print(&want_buf, "\nEndpoint={s} (auth=none)\n", .{stage.want});
        try testing.expect(std.mem.find(u8, env, want) != null);
        var repo = try repo_mod.Repository.open(gpa, io, d, .{});
        defer repo.deinit(io);
        const server = try openServer(fx, &repo);
        defer server.deinit(io);
        try testing.expectEqualStrings(stage.want, (try server.client.endpoint(io, .download)).url);
        // Checkout's own LFS, which smudges with `lfs.fetchinclude` and
        // `lfs.fetchexclude` from there, finds the same file.
        var drivers = try filter_mod.load(gpa, io, &repo, .{});
        defer drivers.deinit(io);
        try testing.expectEqualStrings(stage.want, filter_mod.settings(&drivers).url.?);
    }
}

test "with no remote named, the remote and the endpoint are the ones git-lfs picks, FETCH_HEAD included" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    var seed = try committed(fx, "seed", nobody, &.{.{ "a.bin", "a\n" }});
    defer seed.close(io);
    try fx.gitIn(seed, &.{ "lfs", "push", "origin", "main" });
    try fx.gitIn(seed, &.{ "push", "-q", "--no-verify", "origin", "main" });
    const served = try fx.url();
    defer gpa.free(served);
    const served_lfs = try gpa.print("{s}/info/lfs", .{served});
    defer gpa.free(served_lfs);
    const dead = "http://127.0.0.1:1/dead.git";
    const oid = testlfs.sha256Hex("a\n");
    var object_buf: [128]u8 = undefined;
    const object_path = try std.mem.print(&object_buf, ".git/lfs/objects/{s}/{s}/{s}", .{ oid[0..2], oid[2..4], &oid });

    // The remote git-lfs picks is the one it fetches from: every other one
    // is a port nothing listens on.
    const Case = struct { name: []const u8, picked: []const u8, setup: []const []const []const u8 };
    const cases = [_]Case{
        .{ .name = "tracking", .picked = "other", .setup = &.{
            &.{ "remote", "add", "origin", dead },
            &.{ "remote", "add", "other", served },
            &.{ "config", "branch.main.remote", "other" },
        } },
        .{ .name = "lfsdefault", .picked = "second", .setup = &.{
            &.{ "remote", "add", "origin", dead },
            &.{ "remote", "add", "second", served },
            &.{ "config", "remote.lfsdefault", "second" },
        } },
        .{ .name = "single", .picked = "upstream", .setup = &.{
            &.{ "remote", "add", "upstream", served },
        } },
    };
    for (cases) |case| {
        var d = try fx.dir(case.name);
        defer d.close(io);
        try fx.gitIn(d, &.{ "init", "-q", "-b", "main" });
        for (case.setup) |args| try fx.gitIn(d, args);
        try fx.gitIn(d, &.{ "fetch", "-q", case.picked });
        var ref_buf: [64]u8 = undefined;
        try fx.gitIn(d, &.{ "reset", "-q", "--hard", try std.mem.print(&ref_buf, "{s}/main", .{case.picked}) });
        try fx.gitIn(d, &.{ "lfs", "fetch" });
        try d.access(io, object_path, .{});

        var repo = try repo_mod.Repository.open(gpa, io, d, .{});
        defer repo.deinit(io);
        const server = try lfsapi.Server.open(gpa, io, &repo, null, .{ .means = .{ .programs = fx.programs(), .network = &testlfs.network } });
        defer server.deinit(io);
        try testing.expectEqualStrings(case.picked, server.remote);
        try testing.expectEqualStrings(served_lfs, (try server.client.endpoint(io, .download)).url);
    }

    // With no branch yet, and with no remote at all but a FETCH_HEAD, the
    // endpoint is the one git lfs env names for origin.
    const EnvCase = struct { name: []const u8, setup: []const []const []const u8 };
    const env_cases = [_]EnvCase{
        .{ .name = "tracking-unborn", .setup = &.{
            &.{ "remote", "add", "origin", "https://origin.example.com/r.git" },
            &.{ "remote", "add", "other", "https://other.example.com/r.git" },
            &.{ "config", "branch.main.remote", "other" },
        } },
        .{ .name = "fetch-head", .setup = &.{
            &.{ "fetch", "-q", served, "main" },
        } },
    };
    for (env_cases) |case| {
        var d = try fx.dir(case.name);
        defer d.close(io);
        try fx.gitIn(d, &.{ "init", "-q", "-b", "main" });
        for (case.setup) |args| try fx.gitIn(d, args);
        const env = try fx.gitOut(d, &.{ "lfs", "env" });
        defer gpa.free(env);
        const line_start = (std.mem.find(u8, env, "\nEndpoint=") orelse return error.TestUnexpectedResult) + "\nEndpoint=".len;
        const line = env[line_start .. std.mem.findScalarPos(u8, env, line_start, ' ') orelse env.len];
        var repo = try repo_mod.Repository.open(gpa, io, d, .{});
        defer repo.deinit(io);
        const server = try lfsapi.Server.open(gpa, io, &repo, null, .{ .means = .{ .programs = fx.programs(), .network = &testlfs.network } });
        defer server.deinit(io);
        try testing.expectEqualStrings(line, (try server.client.endpoint(io, .download)).url);
    }
}

test "a .netrc in the home directory is used before any helper, as git-lfs uses it" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{ .users = &.{.{ .name = "ada", .password = "secret" }} });
    defer fx.deinit();
    const content = try noise(gpa, 12 * 1024, 13);
    defer gpa.free(content);
    try fx.server.putObject(&testlfs.sha256Hex(content), content);
    var files: [2]Io.Dir = undefined;
    for ([_][]const u8{ "by-git", "by-relic" }, &files) |name, *d| {
        var helper_name: [32]u8 = undefined;
        const helper = try testlfs.credentialHelper(gpa, io, fx.tools, try std.mem.print(&helper_name, "{s}-helper", .{name}), "ada", "wrong");
        defer gpa.free(helper);
        d.* = try committed(fx, name, helper, &.{.{ "a.bin", content }});
        try emptyStore(fx, d.*);
    }
    defer for (files) |d| d.close(io);
    var home = try fx.tmp.dir.openDir(io, "home", .{});
    defer home.close(io);
    try home.writeFile(io, .{ .sub_path = ".netrc", .data = "machine 127.0.0.1\n  login ada\n  password secret\n" });

    try fx.gitIn(files[0], &.{ "lfs", "fetch" });
    var repo = try repo_mod.Repository.open(gpa, io, files[1], .{});
    defer repo.deinit(io);
    const server = try openServer(fx, &repo);
    defer server.deinit(io);
    var fetched = try lfstransfer.fetch(io, server, &repo, .{});
    defer fetched.deinit();
    try expectNoFailures(&fetched);
    // Neither asked its helper, whose password is wrong.
    for ([_][]const u8{ "by-git-helper.log", "by-relic-helper.log" }) |log| {
        try expect.failure(error.FileNotFound, fx.tools.access(io, log, .{}));
    }

    // A .netrc the server refuses is passed over for the helpers, by both.
    try home.writeFile(io, .{ .sub_path = ".netrc", .data = "machine 127.0.0.1 login ada password stale\n" });
    for ([_][]const u8{ "by-git", "by-relic" }) |name| {
        var helper_name: [32]u8 = undefined;
        const helper = try testlfs.credentialHelper(gpa, io, fx.tools, try std.mem.print(&helper_name, "{s}-helper", .{name}), "ada", "secret");
        gpa.free(helper);
    }
    for (files) |d| try emptyStore(fx, d);
    try fx.gitIn(files[0], &.{ "lfs", "fetch" });
    const server2 = try openServer(fx, &repo);
    defer server2.deinit(io);
    var again = try lfstransfer.fetch(io, server2, &repo, .{});
    defer again.deinit();
    try expectNoFailures(&again);
    const theirs = try fx.tools.readFileAlloc(io, "by-git-helper.log", gpa, .unlimited);
    defer gpa.free(theirs);
    const ours = try fx.tools.readFileAlloc(io, "by-relic-helper.log", gpa, .unlimited);
    defer gpa.free(ours);
    try testing.expectEqualStrings(theirs, ours);
}

test "an Authorization from http.<url>.extraHeader is the only one sent, and no helper is asked, as with git-lfs" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{
        .users = &.{.{ .name = "ada", .password = "secret" }},
        .tokens = &.{.{ .token = "t0ken", .user = "bob" }},
    });
    defer fx.deinit();
    const content = try noise(gpa, 12 * 1024, 14);
    defer gpa.free(content);
    const oid = testlfs.sha256Hex(content);
    try fx.server.putObject(&oid, content);
    const site = try fx.server.url(gpa, "");
    defer gpa.free(site);
    const header_key = try gpa.print("http.{s}.extraHeader", .{site});
    defer gpa.free(header_key);
    const access_key = try gpa.print("lfs.{s}repo.git/info/lfs.access", .{site});
    defer gpa.free(access_key);
    var files: [2]Io.Dir = undefined;
    for ([_][]const u8{ "by-git", "by-relic" }, &files) |name, *d| {
        const helper = try testlfs.credentialHelper(gpa, io, fx.tools, name, "ada", "wrong");
        defer gpa.free(helper);
        d.* = try committed(fx, name, helper, &.{.{ "a.bin", content }});
        try emptyStore(fx, d.*);
        try fx.config(d.*, header_key, "Authorization: Basic YWRhOnNlY3JldA==");
        try fx.config(d.*, access_key, "basic");
    }
    defer for (files) |d| d.close(io);

    // The server refuses a request with two of them.
    try fx.gitIn(files[0], &.{ "lfs", "fetch" });
    var repo = try repo_mod.Repository.open(gpa, io, files[1], .{});
    defer repo.deinit(io);
    const server = try openServer(fx, &repo);
    defer server.deinit(io);
    var fetched = try lfstransfer.fetch(io, server, &repo, .{});
    defer fetched.deinit();
    try expectNoFailures(&fetched);
    for ([_][]const u8{ "by-git.log", "by-relic.log" }) |log| {
        try expect.failure(error.FileNotFound, fx.tools.access(io, log, .{}));
    }

    // One the server handed over for the request comes before it.
    const route = try gpa.print("repo.git/info/lfs/objects/{s}", .{&oid});
    defer gpa.free(route);
    const object_url = try fx.server.url(gpa, route);
    defer gpa.free(object_url);
    fx.server.clearLog();
    const ex = try server.client.send(io, .{
        .method = .GET,
        .url = object_url,
        .headers = &.{.{ .name = "Authorization", .value = "RemoteAuth t0ken" }},
    });
    defer ex.deinit(io);
    try expect.equal(http.Status.ok, ex.status());
    const asked = try fx.server.requests(gpa);
    defer gpa.free(asked);
    try testing.expect(std.mem.endsWith(u8, asked, " bob\n"));
}

test "a download that breaks off goes on from where it stopped, as git-lfs's does, and the name is checked over the whole" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    const content = try noise(gpa, 300 * 1024, 14);
    defer gpa.free(content);
    try fx.server.putObject(&testlfs.sha256Hex(content), content);
    var dirs: [2]Io.Dir = undefined;
    for ([_][]const u8{ "by-git", "by-relic" }, &dirs) |name, *d| {
        d.* = try committed(fx, name, nobody, &.{.{ "a.bin", content }});
        try emptyStore(fx, d.*);
    }
    defer for (dirs) |d| d.close(io);

    // Each download breaks off half way once, and the retry asks for the
    // rest with the same Range.
    var logs: [2][]u8 = .{ &.{}, &.{} };
    defer for (logs) |l| gpa.free(l);
    for (dirs, 0..) |d, i| {
        fx.server.clearLog();
        try fx.server.fail(.{ .route = .download, .cut = true });
        if (i == 0) {
            try fx.gitIn(d, &.{ "lfs", "fetch" });
        } else {
            var repo = try repo_mod.Repository.open(gpa, io, d, .{});
            defer repo.deinit(io);
            const server = try openServer(fx, &repo);
            defer server.deinit(io);
            var fetched = try lfstransfer.fetch(io, server, &repo, .{});
            defer fetched.deinit();
            try expectNoFailures(&fetched);
        }
        const oid = testlfs.sha256Hex(content);
        var path_buf: [128]u8 = undefined;
        try expectFile(fx, d, try std.mem.print(&path_buf, ".git/lfs/objects/{s}/{s}/{s}", .{ oid[0..2], oid[2..4], &oid }), content);
        const seen = try fx.server.requests(gpa);
        defer gpa.free(seen);
        const at = std.mem.find(u8, seen, "range=") orelse return error.TestUnexpectedResult;
        logs[i] = try gpa.dupe(u8, seen[at..std.mem.findScalarPos(u8, seen, at, '\n').?]);
    }
    try testing.expectEqualStrings(logs[0], logs[1]);
    try testing.expectEqualStrings("range=bytes=153600-307199", logs[1]);

    // A partial left by an earlier run is gone on from; one that is not
    // the object's beginning is thrown away and the object fetched whole.
    const oid = testlfs.sha256Hex(content);
    var part_buf: [160]u8 = undefined;
    const part = try std.mem.print(&part_buf, ".git/lfs/incomplete/{s}.part", .{&oid});
    for ([_][]const u8{ content[0 .. 100 * 1024], "not the beginning of it" }) |partial| {
        try emptyStore(fx, dirs[1]);
        try dirs[1].createDirPath(io, ".git/lfs/incomplete");
        try dirs[1].writeFile(io, .{ .sub_path = part, .data = partial });
        var repo = try repo_mod.Repository.open(gpa, io, dirs[1], .{});
        defer repo.deinit(io);
        const server = try openServer(fx, &repo);
        defer server.deinit(io);
        var fetched = try lfstransfer.fetch(io, server, &repo, .{});
        defer fetched.deinit();
        try expectNoFailures(&fetched);
        try expect.failure(error.FileNotFound, dirs[1].access(io, part, .{}));
    }
}

test "what a partial download holds is kept wherever a cancel stops the one that goes on from it" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    const content = try noise(gpa, 300 * 1024, 21);
    defer gpa.free(content);
    const oid = testlfs.sha256Hex(content);
    try fx.server.putObject(&oid, content);
    const d = try committed(fx, "ours", nobody, &.{.{ "a.bin", content }});
    defer d.close(io);
    var part_buf: [160]u8 = undefined;
    var stored_buf: [128]u8 = undefined;
    const Fetch = struct {
        fx: *Fixture,
        d: Io.Dir,
        content: []const u8,
        part: []const u8,
        stored: []const u8,

        // A fetch that starts with half of the object left by an earlier one.
        pub fn run(f: *const @This(), run_io: Io) !void {
            try emptyStore(f.fx, f.d);
            try f.d.createDirPath(testing.io, ".git/lfs/incomplete");
            try f.d.writeFile(testing.io, .{ .sub_path = f.part, .data = f.content[0..half] });
            f.fetch(run_io) catch |err| {
                if (err == error.Canceled) try f.expectKept();
                return err;
            };
        }

        const half = 150 * 1024;

        fn fetch(f: *const @This(), run_io: Io) !void {
            var repo = try repo_mod.Repository.open(gpa, run_io, f.d, .{});
            defer repo.deinit(run_io);
            const server = try lfsapi.Server.open(gpa, run_io, &repo, "origin", .{ .means = .{ .programs = f.fx.programs(), .network = &testlfs.network } });
            defer server.deinit(run_io);
            var fetched = try lfstransfer.fetch(run_io, server, &repo, .{});
            defer fetched.deinit();
            try expectNoFailures(&fetched);
        }

        fn expectKept(f: *const @This()) !void {
            const held = f.d.readFileAlloc(testing.io, f.part, gpa, .unlimited) catch |err| switch (err) {
                // The cancel came once the object was in its place.
                error.FileNotFound => return f.d.access(testing.io, f.stored, .{}) catch error.PartialLost,
                else => |e| return e,
            };
            defer gpa.free(held);
            if (held.len < half or !std.mem.startsWith(u8, f.content, held)) return error.PartialLost;
        }
    };
    const fetch: Fetch = .{
        .fx = fx,
        .d = d,
        .content = content,
        .part = try std.mem.print(&part_buf, ".git/lfs/incomplete/{s}.part", .{&oid}),
        .stored = try std.mem.print(&stored_buf, ".git/lfs/objects/{s}/{s}/{s}", .{ oid[0..2], oid[2..4], &oid }),
    };
    for ([_]shakedown.IoCall{ .net_write, .net_read, .fileReadPositional, .fileWritePositional }) |call| {
        try testing_io.eachCallCanceled(gpa, io, &fetch, call);
    }
    // The opening of what is there, under the name it is written on by.
    {
        const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirOpenFile, .n = 1, .path = .{ .contains = "/dl-" } } }, .fault = .cancel, .times = 1 }};
        const faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
        defer faults.deinit();
        try expect.failure(error.Canceled, fetch.run(faults.io()));
        try expect.equal(@as(usize, 1), faults.fired().len);
    }

    // One that has all of the object only has its name checked.
    try emptyStore(fx, d);
    try d.createDirPath(io, ".git/lfs/incomplete");
    try d.writeFile(io, .{ .sub_path = fetch.part, .data = content });
    fx.server.clearLog();
    try fetch.fetch(io);
    try expectFile(fx, d, fetch.stored, content);
    const seen = try fx.server.requests(gpa);
    defer gpa.free(seen);
    try expect.equal(@as(usize, 0), std.mem.count(u8, seen, "GET /objects/"));
    try expect.failure(error.FileNotFound, d.access(io, fetch.part, .{}));
}

/// The object names in the store of the repository at `d`, sorted, one per
/// line. The caller's.
pub fn storeListing(fx: *Fixture, d: Io.Dir) ![]u8 {
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |n| fx.gpa.free(n);
        names.deinit(fx.gpa);
    }
    var objects = d.openDir(fx.io, ".git/lfs/objects", .{ .iterate = true }) catch return fx.gpa.dupe(u8, "");
    defer objects.close(fx.io);
    var walker = try objects.walk(fx.gpa);
    defer walker.deinit();
    while (try walker.next(fx.io)) |e| {
        if (e.kind == .file) try names.append(fx.gpa, try fx.gpa.dupe(u8, e.basename));
    }
    order.bytes([]const u8, names.items);
    var out: std.ArrayList(u8) = .empty;
    for (names.items) |n| {
        try out.appendSlice(fx.gpa, n);
        try out.append(fx.gpa, '\n');
    }
    return out.toOwnedSlice(fx.gpa);
}

test "a recent fetch brings what git lfs fetch --recent brings, counted from the time the caller gives" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    // The suite reads the clock; the library is handed it.
    const now: i64 = @intCast(@divTrunc(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
    const day = 86400;

    var seed = try fx.workRepo("seed", nobody);
    defer seed.close(io);
    try seed.writeFile(io, .{ .sub_path = ".gitattributes", .data = attributes });
    const Step = struct { days_ago: i64, path: []const u8, content: []const u8, branch: ?[]const []const u8 = null };
    const steps = [_]Step{
        .{ .days_ago = 20, .path = "big.bin", .content = "version one\n" },
        .{ .days_ago = 30, .path = "o.bin", .content = "an old branch's\n", .branch = &.{ "checkout", "-q", "-b", "old" } },
        .{ .days_ago = 10, .path = "big.bin", .content = "version two\n", .branch = &.{ "checkout", "-q", "main" } },
        .{ .days_ago = 3, .path = "big.bin", .content = "version three\n" },
        .{ .days_ago = 1, .path = "big.bin", .content = "version four\n" },
        .{ .days_ago = 2, .path = "r.bin", .content = "a recent branch's\n", .branch = &.{ "checkout", "-q", "-b", "recent" } },
    };
    for (steps) |step| {
        if (step.branch) |args| try fx.gitIn(seed, args);
        try seed.writeFile(io, .{ .sub_path = step.path, .data = step.content });
        try fx.gitIn(seed, &.{ "add", "-A" });
        var date_buf: [32]u8 = undefined;
        const date = try std.mem.print(&date_buf, "@{d} +0000", .{now - step.days_ago * day});
        try fx.gitWith(seed, &.{ .{ "GIT_AUTHOR_DATE", date }, .{ "GIT_COMMITTER_DATE", date } }, &.{ "commit", "-q", "-m", step.path });
    }
    try fx.gitIn(seed, &.{ "checkout", "-q", "main" });
    try fx.gitIn(seed, &.{ "lfs", "push", "--all", "origin" });
    try fx.gitIn(seed, &.{ "push", "-q", "--no-verify", "--all", "origin" });

    var listings: [2][]u8 = .{ &.{}, &.{} };
    defer for (listings) |l| gpa.free(l);
    for ([_][]const u8{ "by-git", "by-relic" }, 0..) |name, i| {
        var d = try fx.cloneRepo(name, nobody);
        defer d.close(io);
        try fx.config(d, "lfs.fetchrecentcommitsdays", "5");
        if (i == 0) {
            try fx.gitIn(d, &.{ "lfs", "fetch", "--recent" });
        } else {
            var repo = try repo_mod.Repository.open(gpa, io, d, .{});
            defer repo.deinit(io);
            const server = try openServer(fx, &repo);
            defer server.deinit(io);
            try expect.failure(error.LfsRecentNeedsTime, lfstransfer.fetch(io, server, &repo, .{ .recent = true }));
            var fetched = try lfstransfer.fetch(io, server, &repo, .{ .recent = true, .now = gitdate.timestamp(now) });
            defer fetched.deinit();
            try expectNoFailures(&fetched);
        }
        listings[i] = try storeListing(fx, d);
    }
    try testing.expectEqualStrings(listings[0], listings[1]);
    // The tips of main and of the recent branch, and the two versions the
    // last five days' commits replaced; nothing older.
    for ([_][]const u8{ "version four\n", "a recent branch's\n", "version three\n", "version two\n" }) |c| {
        try testing.expect(std.mem.find(u8, listings[1], &testlfs.sha256Hex(c)) != null);
    }
    for ([_][]const u8{ "version one\n", "an old branch's\n" }) |c| {
        try testing.expect(std.mem.find(u8, listings[1], &testlfs.sha256Hex(c)) == null);
    }
}

test "a clone made with --shared takes its objects from the other repository's store, linked, as git-lfs takes them" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    // The objects are only in the first repository's store: the server
    // has none, so an object asked of it fails.
    var seed = try committed(fx, "seed", nobody, &.{ .{ "a.bin", "shared once\n" }, .{ "b.bin", "shared twice\n" } });
    defer seed.close(io);
    const seed_path = try fx.path("seed");
    defer gpa.free(seed_path);
    const u = try fx.url();
    defer gpa.free(u);
    const oid = testlfs.sha256Hex("shared once\n");
    var path_buf: [128]u8 = undefined;
    const object_path = try std.mem.print(&path_buf, ".git/lfs/objects/{s}/{s}/{s}", .{ oid[0..2], oid[2..4], &oid });
    const seed_stat = try seed.statFile(io, object_path, .{});

    var listings: [2][]u8 = .{ &.{}, &.{} };
    defer for (listings) |l| gpa.free(l);
    var linked: [2]bool = undefined;
    for ([_][]const u8{ "by-git", "by-relic" }, 0..) |name, i| {
        const dest = try fx.path(name);
        defer gpa.free(dest);
        try fx.gitWith(fx.tmp.dir, &.{.{ "GIT_LFS_SKIP_SMUDGE", "1" }}, &.{ "clone", "-q", "--shared", seed_path, dest });
        var d = try fx.tmp.dir.openDir(io, name, .{ .iterate = true });
        defer d.close(io);
        try fx.lfsFilters(d);
        try fx.gitIn(d, &.{ "remote", "set-url", "origin", u });
        try fx.config(d, "credential.helper", nobody);
        fx.server.clearLog();
        if (i == 0) {
            try fx.gitIn(d, &.{ "lfs", "fetch" });
        } else {
            var repo = try repo_mod.Repository.open(gpa, io, d, .{});
            defer repo.deinit(io);
            const server = try openServer(fx, &repo);
            defer server.deinit(io);
            var fetched = try lfstransfer.fetch(io, server, &repo, .{});
            defer fetched.deinit();
            try expectNoFailures(&fetched);
        }
        const seen = try fx.server.requests(gpa);
        defer gpa.free(seen);
        try testing.expectEqualStrings("", seen);
        listings[i] = try storeListing(fx, d);
        try expectFile(fx, d, object_path, "shared once\n");
        linked[i] = seed_stat.inode == (try d.statFile(io, object_path, .{})).inode;
    }
    // A platform that permits Git LFS to hard-link gets a hard link from
    // relic too; on a platform where Git LFS copies, relic copies too.
    try expect.equal(linked[0], linked[1]);
    try testing.expectEqualStrings(listings[0], listings[1]);
    try testing.expect(std.mem.find(u8, listings[1], &oid) != null);
    try testing.expect(std.mem.find(u8, listings[1], &testlfs.sha256Hex("shared twice\n")) != null);
}

test "an upload is sent as the type its first bytes name, as git-lfs sends it, unless lfs.contenttype is false" {
    const gpa = testing.allocator;
    const io = testing.io;
    const binary = try noise(gpa, 2048, 21);
    defer gpa.free(binary);
    const files = [_][2][]const u8{
        .{ "image.bin", "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR" },
        .{ "doc.bin", "%PDF-1.7\n%\xe2\xe3\xcf\xd3\n" },
        .{ "page.bin", "\n  <html><body>hello</body></html>\n" },
        .{ "archive.bin", "PK\x03\x04\x14\x00\x00\x00" },
        .{ "words.bin", "just some words\n" },
        .{ "noise.bin", binary },
    };
    for ([_]?[]const u8{ null, "false" }) |setting| {
        var logs: [2][]u8 = .{ &.{}, &.{} };
        defer for (logs) |l| gpa.free(l);
        for (0..2) |i| {
            const fx = try Fixture.init(gpa, io, .{});
            defer fx.deinit();
            const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
            defer gpa.free(nobody);
            var d = try committed(fx, "work", nobody, &files);
            defer d.close(io);
            if (setting) |v| try fx.config(d, "lfs.contenttype", v);
            if (i == 0) {
                try fx.gitIn(d, &.{ "lfs", "push", "origin", "main" });
            } else {
                var outcome = try relicUploadHead(fx, d, .{});
                defer outcome.deinit();
                try expectNoFailures(&outcome);
            }
            logs[i] = try fx.server.objectHeaders(gpa);
        }
        try testing.expectEqualStrings(logs[0], logs[1]);
        const want: []const []const u8 = if (setting == null)
            &.{ "image/png", "application/pdf", "text/html; charset=utf-8", "application/zip", "text/plain; charset=utf-8", "application/octet-stream" }
        else
            &.{"application/octet-stream"};
        for (want) |t| {
            var buf: [64]u8 = undefined;
            try testing.expect(std.mem.find(u8, logs[1], try std.mem.print(&buf, "content-type={s}\n", .{t})) != null);
        }
    }
}

test "a download asks for gzip, or for zstd when lfs.transfer.httpDownloadEncoding says, as git-lfs's does, and comes out whole" {
    const gpa = testing.allocator;
    const io = testing.io;
    const content = try noise(gpa, 300 * 1024, 22);
    defer gpa.free(content);
    const oid = testlfs.sha256Hex(content);
    var path_buf: [128]u8 = undefined;
    const object_path = try std.mem.print(&path_buf, ".git/lfs/objects/{s}/{s}/{s}", .{ oid[0..2], oid[2..4], &oid });
    for ([_]?[]const u8{ null, "zstd", "brotli" }) |setting| {
        const fx = try Fixture.init(gpa, io, .{ .encode = true });
        defer fx.deinit();
        const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
        defer gpa.free(nobody);
        try fx.server.putObject(&oid, content);
        var logs: [2][]u8 = .{ &.{}, &.{} };
        defer for (logs) |l| gpa.free(l);
        for ([_][]const u8{ "by-git", "by-relic" }, 0..) |name, i| {
            var d = try committed(fx, name, nobody, &.{.{ "a.bin", content }});
            defer d.close(io);
            try emptyStore(fx, d);
            if (setting) |v| try fx.config(d, "lfs.transfer.httpDownloadEncoding", v);
            fx.server.clearLog();
            const refused = setting != null and std.mem.eql(u8, setting.?, "brotli");
            if (i == 0) {
                if (refused) {
                    try expect.failure(error.GitFailed, testlfs.git(gpa, io, d, &fx.env, &.{ "lfs", "fetch" }, false));
                } else try fx.gitIn(d, &.{ "lfs", "fetch" });
            } else {
                var repo = try repo_mod.Repository.open(gpa, io, d, .{});
                defer repo.deinit(io);
                const server = try openServer(fx, &repo);
                defer server.deinit(io);
                var fetched = try lfstransfer.fetch(io, server, &repo, .{});
                defer fetched.deinit();
                if (refused) {
                    try expect.equal(@as(usize, 1), fetched.failures());
                    try testing.expectEqualStrings("unsupported lfs.transfer.httpDownloadEncoding value \"brotli\": must be \"gzip\" or \"zstd\"", fetched.results[0].message.?);
                } else try expectNoFailures(&fetched);
            }
            if (!refused) try expectFile(fx, d, object_path, content);
            logs[i] = try fx.server.objectHeaders(gpa);
        }
        try testing.expectEqualStrings(logs[0], logs[1]);
        if (setting == null) try testing.expect(std.mem.find(u8, logs[1], "accept-encoding=gzip\n") != null);
        if (setting != null and std.mem.eql(u8, setting.?, "zstd")) try testing.expect(std.mem.find(u8, logs[1], "accept-encoding=zstd\n") != null);
    }
}

test "an object checkout cannot get fails it, as git-lfs's smudge does, unless download errors are skipped" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    // The server has the first object and not the second.
    const here = "on the server\n";
    const gone = "nowhere at all\n";
    try fx.server.putObject(&testlfs.sha256Hex(here), here);
    var pointer_buf: [lfs.Pointer.max_encoded_len]u8 = undefined;
    const gone_pointer: lfs.Pointer = .{ .oid = testlfs.sha256Hex(gone), .size = gone.len };
    const gone_text = try gone_pointer.encodeBuf(&pointer_buf);

    for ([_]bool{ false, true }) |skip| {
        for ([_][]const u8{ "by-git", "by-relic" }, 0..) |base, i| {
            var name_buf: [32]u8 = undefined;
            const name = try std.mem.print(&name_buf, "{s}-{}", .{ base, skip });
            var d = try committed(fx, name, nobody, &.{ .{ "a.bin", here }, .{ "b.bin", gone } });
            defer d.close(io);
            try emptyStore(fx, d);
            try d.deleteFile(io, "a.bin");
            try d.deleteFile(io, "b.bin");
            if (skip) try fx.config(d, "lfs.skipdownloaderrors", "true");
            if (i == 0) {
                const run = testlfs.git(gpa, io, d, &fx.env, &.{ "checkout", "--", "." }, false);
                if (skip) gpa.free(try run) else try expect.failure(error.GitFailed, run);
            } else {
                var repo = try repo_mod.Repository.open(gpa, io, d, .{});
                defer repo.deinit(io);
                const server = try openServer(fx, &repo);
                defer server.deinit(io);
                var fetcher: lfstransfer.Fetcher = .{ .server = server };
                defer fetcher.deinit();
                var drivers = try filter_mod.load(gpa, io, &repo, .{ .fetch = fetcher.fetcher() });
                defer drivers.deinit(io);
                var state = try repo.loadWorktree(io, .{ .filters = .{ .drivers = &drivers } });
                defer state.deinit(io);
                const rules = state.rules();
                var index = try repo.openIndex(io);
                defer index.deinit();
                const tree = (try repo.headTree(io)).?;
                // Every file is written again, as `git checkout -f` writes it.
                const done = worktree.checkout(gpa, io, d, .{ .index = &index, .db = repo.objectDatabase(), .tree = tree, .mode = .force }, .{ .rules = rules, .programs = null });
                if (skip) {
                    try expect.equal(@as(u32, 1), (try done).native_fallbacks);
                } else {
                    try expect.failure(error.NativeFilterFetchFailed, done);
                }
                try expect.equal(@as(usize, 1), fetcher.last.?.failures());
            }
            if (skip) {
                try expectFile(fx, d, "a.bin", here);
                try expectFile(fx, d, "b.bin", gone_text);
            }
        }
    }
}

test "every download's batch names the current branch's ref, as git-lfs's do, whatever is fetched" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    const content = "named by a ref\n";
    try fx.server.putObject(&testlfs.sha256Hex(content), content);
    const Stage = struct { step: []const []const u8, refs: []const []const u8, want: []const u8 };
    const stages = [_]Stage{
        .{ .step = &.{ "branch", "other" }, .refs = &.{}, .want = "download \"refs/heads/main\"\n" },
        .{ .step = &.{ "config", "branch.main.merge", "refs/heads/trunk" }, .refs = &.{}, .want = "download \"refs/heads/trunk\"\n" },
        .{ .step = &.{ "config", "branch.main.merge", "refs/heads/trunk" }, .refs = &.{"other"}, .want = "download \"refs/heads/trunk\"\n" },
        .{ .step = &.{ "checkout", "-q", "--detach" }, .refs = &.{}, .want = "download \"HEAD\"\n" },
    };
    var dirs: [2]Io.Dir = undefined;
    for ([_][]const u8{ "by-git", "by-relic" }, &dirs) |name, *d| d.* = try committed(fx, name, nobody, &.{.{ "a.bin", content }});
    defer for (dirs) |d| d.close(io);
    for (stages) |stage| {
        var logs: [2][]u8 = .{ &.{}, &.{} };
        defer for (logs) |l| gpa.free(l);
        for (dirs, 0..) |d, i| {
            try fx.gitIn(d, stage.step);
            try emptyStore(fx, d);
            fx.server.clearLog();
            if (i == 0) {
                var args: std.ArrayList([]const u8) = .empty;
                defer args.deinit(gpa);
                try args.appendSlice(gpa, &.{ "lfs", "fetch" });
                if (stage.refs.len != 0) try args.append(gpa, "origin");
                try args.appendSlice(gpa, stage.refs);
                try fx.gitIn(d, args.items);
            } else {
                var repo = try repo_mod.Repository.open(gpa, io, d, .{});
                defer repo.deinit(io);
                const server = try openServer(fx, &repo);
                defer server.deinit(io);
                var fetched = try lfstransfer.fetch(io, server, &repo, if (stage.refs.len != 0) .{ .refs = stage.refs } else .{});
                defer fetched.deinit();
                try expectNoFailures(&fetched);
            }
            logs[i] = try fx.server.batchRefs(gpa);
        }
        try testing.expectEqualStrings(logs[0], logs[1]);
        try testing.expectEqualStrings(stage.want, logs[1]);
    }
}

test "an upload whose action asks for chunks is sent in chunks, as git-lfs sends it" {
    const gpa = testing.allocator;
    const io = testing.io;
    const content = try noise(gpa, 200 * 1024, 23);
    defer gpa.free(content);
    var logs: [2][]u8 = .{ &.{}, &.{} };
    defer for (logs) |l| gpa.free(l);
    for (0..2) |i| {
        const fx = try Fixture.init(gpa, io, .{ .chunked_uploads = true });
        defer fx.deinit();
        const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
        defer gpa.free(nobody);
        var d = try committed(fx, "work", nobody, &.{.{ "a.bin", content }});
        defer d.close(io);
        if (i == 0) {
            try fx.gitIn(d, &.{ "lfs", "push", "origin", "main" });
        } else {
            var outcome = try relicUploadHead(fx, d, .{});
            defer outcome.deinit();
            try expectNoFailures(&outcome);
        }
        const stored = (try fx.server.object(gpa, &testlfs.sha256Hex(content))).?;
        defer gpa.free(stored);
        try expect.equalSlices(u8, content, stored);
        logs[i] = try fx.server.objectHeaders(gpa);
    }
    try testing.expectEqualStrings(logs[0], logs[1]);
    try testing.expect(std.mem.find(u8, logs[1], "transfer-encoding=chunked\n") != null);
    try testing.expect(std.mem.find(u8, logs[1], "content-length=-\n") != null);
}

test "a proxy is chosen by git-lfs's rules, HTTP_PROXY included, and never for a loopback address" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    testgit.withoutProxies(&fx.env);
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    const content = "fetched through a proxy\n";
    try fx.server.putObject(&testlfs.sha256Hex(content), content);
    // The API is on a host that only the proxy — the test server — can
    // reach; the actions it hands out are on 127.0.0.1, which goes direct.
    var proxy_buf: [64]u8 = undefined;
    const proxy = try std.mem.print(&proxy_buf, "http://127.0.0.1:{d}", .{fx.server.port});
    var logs: [2][]u8 = .{ &.{}, &.{} };
    defer for (logs) |l| gpa.free(l);
    for ([_][]const u8{ "by-git", "by-relic" }, 0..) |name, i| {
        var d = try committed(fx, name, nobody, &.{.{ "a.bin", content }});
        defer d.close(io);
        try emptyStore(fx, d);
        try fx.config(d, "lfs.url", "http://lfs.example.invalid/repo.git/info/lfs");
        fx.server.clearLog();
        if (i == 0) {
            try fx.gitWith(d, &.{.{ "HTTP_PROXY", proxy }}, &.{ "lfs", "fetch" });
        } else {
            var env = try fx.env.clone(gpa);
            defer env.deinit();
            try env.put("HTTP_PROXY", proxy);
            var repo = try repo_mod.Repository.open(gpa, io, d, .{});
            defer repo.deinit(io);
            const server = try lfsapi.Server.open(gpa, io, &repo, "origin", .{ .means = .{ .programs = .{ .environ = &env }, .network = &testlfs.network } });
            defer server.deinit(io);
            var fetched = try lfstransfer.fetch(io, server, &repo, .{});
            defer fetched.deinit();
            try expectNoFailures(&fetched);
        }
        logs[i] = try fx.server.requests(gpa);
    }
    try testing.expectEqualStrings(logs[0], logs[1]);
    try testing.expect(std.mem.find(u8, logs[1], "POST /objects/batch anonymous proxied-for=lfs.example.invalid\n") != null);
    try testing.expect(std.mem.find(u8, logs[1], "proxied-for=127.0.0.1") == null);
}

test "an unreadable client certificate, unreadable authorities and an unsupported proxy scheme are refused by name before anything is sent" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    testgit.withoutProxies(&fx.env);
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    var d = try committed(fx, "r", nobody, &.{.{ "a.bin", "never sent\n" }});
    defer d.close(io);
    try emptyStore(fx, d);
    try fx.config(d, "lfs.url", "https://lfs.example.invalid/repo.git/info/lfs");
    const Case = struct { config: ?[2][]const u8 = null, also: ?[2][]const u8 = null, env: ?[2][]const u8 = null, want: anyerror };
    for ([_]Case{
        .{ .config = .{ "http.sslCert", "/nowhere/cert.pem" }, .also = .{ "http.sslKey", "/nowhere/key.pem" }, .want = error.SslClientCertificateUnreadable },
        .{ .config = .{ "http.sslCAInfo", "/nowhere/ca.pem" }, .want = error.SslCertificateUnreadable },
        .{ .config = .{ "http.proxy", "unsupported://127.0.0.1:9" }, .want = error.InvalidProxy },
    }) |case| {
        if (case.config) |kv| try fx.config(d, kv[0], kv[1]);
        defer if (case.config) |kv| fx.gitIn(d, &.{ "config", "--unset", kv[0] }) catch {};
        if (case.also) |kv| try fx.config(d, kv[0], kv[1]);
        defer if (case.also) |kv| fx.gitIn(d, &.{ "config", "--unset", kv[0] }) catch {};
        var env = try fx.env.clone(gpa);
        defer env.deinit();
        if (case.env) |kv| try env.put(kv[0], kv[1]);
        var repo = try repo_mod.Repository.open(gpa, io, d, .{});
        defer repo.deinit(io);
        const server = try lfsapi.Server.open(gpa, io, &repo, "origin", .{ .means = .{ .programs = .{ .environ = &env }, .network = &testlfs.network } });
        defer server.deinit(io);
        try expect.failure(case.want, lfstransfer.fetch(io, server, &repo, .{}));
    }
    // A plain http URL through a proxy with an unsupported scheme.
    try fx.config(d, "lfs.url", "http://lfs.example.invalid/repo.git/info/lfs");
    try fx.config(d, "http.proxy", "unsupported://127.0.0.1:9");
    var repo = try repo_mod.Repository.open(gpa, io, d, .{});
    defer repo.deinit(io);
    const server = try openServer(fx, &repo);
    defer server.deinit(io);
    try expect.failure(error.InvalidProxy, lfstransfer.fetch(io, server, &repo, .{}));
}

/// Have `front` answer the download of `content` where the LFS test
/// server's actions put it.
fn answerObject(io: Io, front: *testremote.TlsFront, content: []const u8) !void {
    const gpa = testing.allocator;
    const oid = testlfs.sha256Hex(content);
    const target = try gpa.print("repo.git/info/lfs/objects/{s}", .{&oid});
    defer gpa.free(target);
    const response = try gpa.print("HTTP/1.0 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: {d}\r\n\r\n{s}", .{ content.len, content });
    defer gpa.free(response);
    try front.answer(io, target, response);
}

test "an https object is reached through a proxy's tunnel, and unchecked where the settings say, as git-lfs reaches it" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    testgit.withoutProxies(&fx.env);
    defer fx.deinit();
    // The objects are fetched over TLS from the front; the API, which is
    // asked with POST, stays plain.
    const front = try testremote.TlsFront.start(gpa, io, .{});
    defer front.stop(io);
    const proxy = try testremote.Proxy.start(gpa, io, null);
    defer proxy.stop();
    const proxy_url = try proxy.url(gpa);
    defer gpa.free(proxy_url);
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    const content = "fetched over TLS\n";
    try fx.server.putObject(&testlfs.sha256Hex(content), content);
    try answerObject(io, front, content);
    const lfs_url = try gpa.print("http://127.0.0.1:{d}/repo.git/info/lfs", .{fx.server.port});
    defer gpa.free(lfs_url);
    const named = try gpa.print("https://lfs.example.invalid:{d}", .{front.port});
    defer gpa.free(named);
    const direct = try gpa.print("https://127.0.0.1:{d}", .{front.port});
    defer gpa.free(direct);

    const Case = struct { base: []const u8, config: []const [2][]const u8 = &.{}, env: []const [2][]const u8 = &.{}, tunneled: bool };
    for ([_]Case{
        // A name only the proxy can reach, the front's authority trusted.
        .{ .base = named, .config = &.{.{ "http.sslCAInfo", front.cert_path }}, .env = &.{.{ "HTTPS_PROXY", proxy_url }}, .tunneled = true },
        .{ .base = direct, .config = &.{.{ "http.sslVerify", "false" }}, .tunneled = false },
        .{ .base = direct, .env = &.{.{ "GIT_SSL_NO_VERIFY", "1" }}, .tunneled = false },
    }, 0..) |case, n| {
        // The actions the server hands out are on the front.
        fx.server.options.href_base = case.base;
        var logs: [2][]u8 = .{ &.{}, &.{} };
        defer for (logs) |l| gpa.free(l);
        var connects: [2][]u8 = .{ &.{}, &.{} };
        defer for (connects) |l| gpa.free(l);
        for (0..2) |i| {
            var name_buf: [16]u8 = undefined;
            const name = try std.mem.print(&name_buf, "tls-{d}-{d}", .{ n, i });
            var d = try committed(fx, name, nobody, &.{.{ "a.bin", content }});
            defer d.close(io);
            try emptyStore(fx, d);
            try fx.config(d, "lfs.url", lfs_url);
            for (case.config) |kv| try fx.config(d, kv[0], kv[1]);
            fx.server.clearLog();
            if (i == 0) {
                try fx.gitWith(d, case.env, &.{ "lfs", "fetch" });
            } else {
                var env = try fx.env.clone(gpa);
                defer env.deinit();
                for (case.env) |kv| try env.put(kv[0], kv[1]);
                var repo = try repo_mod.Repository.open(gpa, io, d, .{});
                defer repo.deinit(io);
                const server = try lfsapi.Server.open(gpa, io, &repo, "origin", .{ .means = .{ .programs = .{ .environ = &env }, .network = &testlfs.network } });
                defer server.deinit(io);
                var fetched = try lfstransfer.fetch(io, server, &repo, .{});
                defer fetched.deinit();
                try expectNoFailures(&fetched);
            }
            const oid = testlfs.sha256Hex(content);
            var object_buf: [128]u8 = undefined;
            const object_path = try std.mem.print(&object_buf, ".git/lfs/objects/{s}/{s}/{s}", .{ oid[0..2], oid[2..4], &oid });
            try expectFile(fx, d, object_path, content);
            logs[i] = try fx.server.requests(gpa);
            const first_lines = try proxy.take(gpa);
            gpa.free(first_lines);
            connects[i] = try proxy.takeConnects(gpa);
            // git-lfs's requests and relic's go through the tunnel as TLS,
            // never in the clear.
            const tunnels = try proxy.expectTlsInTunnels();
            try expect.equal(case.tunneled, tunnels != 0);
        }
        try testing.expectEqualStrings(logs[0], logs[1]);
        // The tunnel is asked for in Go's words, as git-lfs asks for it.
        try expect.equal(case.tunneled, connects[0].len != 0);
        try testing.expectEqualStrings(connects[0], connects[1]);
    }
    fx.server.options.href_base = null;
}

test "a client certificate is presented as git-lfs presents it, an encrypted key opened with the helpers' passphrase and a wrong one refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const pki = try testremote.Pki.make(gpa, io);
    defer pki.destroy();
    const client_ca = try pki.path("ca.pem");
    defer gpa.free(client_ca);
    const front = try testremote.TlsFront.start(gpa, io, .{ .client_ca = client_ca });
    defer front.stop(io);
    const content = "fetched with a certificate\n";
    try fx.server.putObject(&testlfs.sha256Hex(content), content);
    try answerObject(io, front, content);
    // The object over TLS from the front; the API, asked with POST, plain.
    const base = try gpa.print("https://127.0.0.1:{d}", .{front.port});
    defer gpa.free(base);
    const lfs_url = try gpa.print("http://127.0.0.1:{d}/repo.git/info/lfs", .{fx.server.port});
    defer gpa.free(lfs_url);
    fx.server.options.href_base = base;
    defer fx.server.options.href_base = null;

    // A key that does not open fails the first request, to the API, as
    // git-lfs reads the host's certificate whatever the scheme; a server
    // that refuses fails the download, the one request over TLS.
    const Refusal = union(enum) { request: anyerror, download: []const u8 };
    const Case = struct { cert: []const u8, key: ?[]const u8, answer: []const u8 = "unused", refused: ?Refusal = null };
    for ([_]Case{
        .{ .cert = "p256.pem", .key = "p256.key" },
        .{ .cert = "p256.pem", .key = "p256.legacy.key", .answer = testremote.Pki.passphrase },
        .{ .cert = "p256.pem", .key = "p256.legacy.key", .answer = "battery-staple", .refused = .{ .request = error.SslClientKeyPassphraseWrong } },
        // Without a key git-lfs presents nothing, and the server refuses.
        .{ .cert = "p256.pem", .key = null, .refused = .{ .download = "the server refused the client certificate" } },
    }, 0..) |case, n| {
        var logs: [2][]u8 = .{ &.{}, &.{} };
        defer for (logs) |l| gpa.free(l);
        var helper_logs: [2][]u8 = .{ &.{}, &.{} };
        defer for (helper_logs) |l| gpa.free(l);
        for (0..2) |i| {
            var name_buf: [32]u8 = undefined;
            const name = try std.mem.print(&name_buf, "cert-{d}-{d}", .{ n, i });
            const helper = try testlfs.credentialHelper(gpa, io, fx.tools, name, "", case.answer);
            defer gpa.free(helper);
            var d = try committed(fx, name, helper, &.{.{ "a.bin", content }});
            defer d.close(io);
            try emptyStore(fx, d);
            try fx.config(d, "lfs.url", lfs_url);
            // A refused download is tried again, once here, quickly.
            try fx.config(d, "lfs.transfer.maxretries", "1");
            try fx.config(d, "lfs.transfer.maxretrydelay", "0");
            try fx.config(d, "http.sslCAInfo", front.cert_path);
            const cert = try pki.path(case.cert);
            defer gpa.free(cert);
            try fx.config(d, "http.sslCert", cert);
            if (case.key) |k| {
                const key = try pki.path(k);
                defer gpa.free(key);
                try fx.config(d, "http.sslKey", key);
            }
            fx.server.clearLog();
            if (i == 0) {
                const out = testlfs.git(gpa, io, d, &fx.env, &.{ "lfs", "fetch" }, case.refused == null);
                if (out) |o| {
                    gpa.free(o);
                    if (case.refused != null) return error.TestUnexpectedResult;
                } else |err| if (case.refused == null) return err;
            } else {
                var repo = try repo_mod.Repository.open(gpa, io, d, .{});
                defer repo.deinit(io);
                const server = try lfsapi.Server.open(gpa, io, &repo, "origin", .{ .means = .{ .programs = .{ .environ = &fx.env }, .network = &testlfs.network } });
                defer server.deinit(io);
                if (case.refused) |refused| switch (refused) {
                    .request => |want| try expect.failure(want, lfstransfer.fetch(io, server, &repo, .{})),
                    .download => |said| {
                        var fetched = try lfstransfer.fetch(io, server, &repo, .{});
                        defer fetched.deinit();
                        try expect.equal(@as(usize, 1), fetched.results.len);
                        try expect.equal(lfstransfer.Result.Status.failed, fetched.results[0].status);
                        const message = fetched.results[0].message.?;
                        testing.expect(std.mem.find(u8, message, said) != null) catch |err| {
                            std.debug.print("the download failed with: {s}\n", .{message});
                            return err;
                        };
                    },
                } else {
                    var fetched = try lfstransfer.fetch(io, server, &repo, .{});
                    defer fetched.deinit();
                    try expectNoFailures(&fetched);
                }
            }
            if (case.refused == null) {
                const oid = testlfs.sha256Hex(content);
                var object_buf: [128]u8 = undefined;
                const object_path = try std.mem.print(&object_buf, ".git/lfs/objects/{s}/{s}/{s}", .{ oid[0..2], oid[2..4], &oid });
                try expectFile(fx, d, object_path, content);
            }
            logs[i] = try fx.server.requests(gpa);
            var log_name_buf: [40]u8 = undefined;
            const log_name = try std.mem.print(&log_name_buf, "{s}.log", .{name});
            helper_logs[i] = fx.tools.readFileAlloc(io, log_name, gpa, .unlimited) catch |err| switch (err) {
                error.FileNotFound => try gpa.dupe(u8, ""),
                else => return err,
            };
        }
        try testing.expectEqualStrings(logs[0], logs[1]);
        // The helpers hear the same: nothing for a plain key, and for an
        // encrypted one only `get`, with the key's path.
        try testing.expectEqualStrings(helper_logs[0], helper_logs[1]);
    }
}

test "a refused credential is described as git-lfs's helpers hear it, with the server's challenge" {
    const gpa = testing.allocator;
    const io = testing.io;
    // Git's helper protocol gained authtype and state capabilities in 2.46.
    const fx = try Fixture.init(gpa, io, .{ .users = &.{.{ .name = "ada", .password = "secret" }} });
    defer fx.deinit();
    const content = "behind a password\n";
    try fx.server.putObject(&testlfs.sha256Hex(content), content);
    var logs: [2][]u8 = .{ &.{}, &.{} };
    defer for (logs) |l| gpa.free(l);
    for ([_][]const u8{ "git-helper", "relic-helper" }, 0..) |helper_name, i| {
        const helper = try testlfs.removableCredentialHelperVerbatim(gpa, io, fx.tools, helper_name, "ada", "wrong");
        defer gpa.free(helper);
        var d = try committed(fx, helper_name, helper, &.{.{ "a.bin", content }});
        defer d.close(io);
        try emptyStore(fx, d);
        if (i == 0) {
            try expect.failure(error.GitFailed, testlfs.git(gpa, io, d, &fx.env, &.{ "lfs", "fetch" }, false));
        } else {
            var failure: auth.Failure = .{};
            defer failure.deinit();
            var repo = try repo_mod.Repository.open(gpa, io, d, .{});
            defer repo.deinit(io);
            const server = try lfsapi.Server.open(gpa, io, &repo, "origin", .{ .means = .{ .programs = fx.programs(), .network = &testlfs.network }, .auth_failure = &failure });
            defer server.deinit(io);
            var fetched = try lfstransfer.fetch(io, server, &repo, .{});
            defer fetched.deinit();
            try expect.equal(@as(usize, 1), fetched.failures());
            try expect.equal(.refused, failure.reason);
            try expect.equal(@as(?u16, 401), failure.status);
            try testing.expectEqualStrings("ada", failure.username.?);
            try testing.expectEqualStrings("Credentials needed", failure.server_message);
            try expect.equal(@as(usize, 1), failure.challenges.len);
            try testing.expectEqualStrings("Basic realm=\"relic-lfs\"", failure.challenges[0]);
            try testing.expect(failure.helpers.len != 0);
            try expect.equal(.credential, failure.helpers[0].answer);
        }
        var log_name: [64]u8 = undefined;
        const log = try fx.tools.readFileAlloc(io, try std.mem.print(&log_name, "{s}.log", .{helper_name}), gpa, .unlimited);
        defer gpa.free(log);
        // What each `get` was told: the lines of every `get`, in order.
        var gets: std.ArrayList(u8) = .empty;
        errdefer gets.deinit(gpa);
        var blocks = std.mem.splitSequence(u8, log, "== ");
        while (blocks.next()) |block| {
            if (!std.mem.startsWith(u8, block, "get\n")) continue;
            try gets.appendSlice(gpa, "== ");
            try gets.appendSlice(gpa, block);
        }
        logs[i] = try gets.toOwnedSlice(gpa);
    }
    try testing.expectEqualStrings(logs[0], logs[1]);
    try testing.expect(std.mem.find(u8, logs[1], "wwwauth[]=Basic realm=\"relic-lfs\"\n") != null);
}

test "a zstd body is decoded with the window its frame asks for, up to git-lfs's limit, as git-lfs decodes it" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{ .encode = true });
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    // Ten MiB in one segment is a ten MiB window; 128 MiB is declared by a
    // window descriptor; 1 GiB is past git-lfs's limit.
    const big = try noise(gpa, 10 << 20, 31);
    defer gpa.free(big);
    const Case = struct { content: []const u8, window_log: ?u6, ok: bool };
    for ([_]Case{
        .{ .content = big, .window_log = null, .ok = true },
        .{ .content = "declared wide\n", .window_log = 27, .ok = true },
        .{ .content = "declared too wide\n", .window_log = 30, .ok = false },
    }, 0..) |case, n| {
        fx.server.setZstdWindowLog(case.window_log);
        const oid = testlfs.sha256Hex(case.content);
        try fx.server.putObject(&oid, case.content);
        var path_buf: [128]u8 = undefined;
        const object_path = try std.mem.print(&path_buf, ".git/lfs/objects/{s}/{s}/{s}", .{ oid[0..2], oid[2..4], &oid });
        for ([_][]const u8{ "by-git", "by-relic" }, 0..) |base, i| {
            var name_buf: [32]u8 = undefined;
            const name = try std.mem.print(&name_buf, "{s}-{d}", .{ base, n });
            var d = try committed(fx, name, nobody, &.{.{ "a.bin", case.content }});
            defer d.close(io);
            try emptyStore(fx, d);
            try fx.config(d, "lfs.transfer.httpDownloadEncoding", "zstd");
            try fx.config(d, "lfs.transfer.maxretries", "1");
            if (i == 0) {
                const run = testlfs.git(gpa, io, d, &fx.env, &.{ "lfs", "fetch" }, false);
                if (case.ok) gpa.free(try run) else try expect.failure(error.GitFailed, run);
            } else {
                var repo = try repo_mod.Repository.open(gpa, io, d, .{});
                defer repo.deinit(io);
                const server = try openServer(fx, &repo);
                defer server.deinit(io);
                var fetched = try lfstransfer.fetch(io, server, &repo, .{});
                defer fetched.deinit();
                if (case.ok) try expectNoFailures(&fetched) else {
                    try expect.equal(@as(usize, 1), fetched.failures());
                    try testing.expectEqualStrings("the server's zstd frame asks for a window wider than 512 MiB", fetched.results[0].message.?);
                }
            }
            if (case.ok) try expectFile(fx, d, object_path, case.content) else try expect.failure(error.FileNotFound, d.access(io, object_path, .{}));
        }
    }
}

test "an object longer than its pointer says is refused as it comes in zstd, once and with nothing kept, as it is uncoded" {
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_]struct { encode: bool, window_log: ?u6 = null }{
        .{ .encode = false },
        // The frame states its size, or a window alone.
        .{ .encode = true },
        .{ .encode = true, .window_log = 27 },
    }, 0..) |case, n| {
        errdefer std.debug.print("encoded {}, window {?d}\n", .{ case.encode, case.window_log });
        const fx = try Fixture.init(gpa, io, .{ .encode = case.encode, .trailing = "x" });
        defer fx.deinit();
        const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
        defer gpa.free(nobody);
        fx.server.setZstdWindowLog(case.window_log);
        // Two blocks of zstd: the byte after the object is a third.
        const content = try noise(gpa, 256 << 10, 47 + n);
        defer gpa.free(content);
        const oid = testlfs.sha256Hex(content);
        try fx.server.putObject(&oid, content);
        var d = try committed(fx, "by-relic", nobody, &.{.{ "a.bin", content }});
        defer d.close(io);
        try emptyStore(fx, d);
        if (case.encode) try fx.config(d, "lfs.transfer.httpDownloadEncoding", "zstd");
        fx.server.clearLog();
        var repo = try repo_mod.Repository.open(gpa, io, d, .{});
        defer repo.deinit(io);
        const server = try openServer(fx, &repo);
        defer server.deinit(io);
        var fetched = try lfstransfer.fetch(io, server, &repo, .{});
        defer fetched.deinit();
        try expect.equal(@as(usize, 1), fetched.failures());
        try testing.expectEqualStrings("the server sent more than the object's size", fetched.results[0].message.?);
        const asked = try fx.server.requests(gpa);
        defer gpa.free(asked);
        try expect.equal(@as(usize, 1), std.mem.count(u8, asked, "GET /objects/"));
        var part_buf: [160]u8 = undefined;
        try expect.failure(error.FileNotFound, d.access(io, try std.mem.print(&part_buf, ".git/lfs/incomplete/{s}.part", .{&oid}), .{}));
    }
}

test "the rest of a download that broke off is taken in zstd too, whole" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{ .encode_ranges = true });
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    fx.server.setZstdWindowLog(27);
    const content = try noise(gpa, 300 * 1024, 53);
    defer gpa.free(content);
    const oid = testlfs.sha256Hex(content);
    try fx.server.putObject(&oid, content);
    var d = try committed(fx, "by-relic", nobody, &.{.{ "a.bin", content }});
    defer d.close(io);
    try emptyStore(fx, d);
    fx.server.clearLog();
    try fx.server.fail(.{ .route = .download, .cut = true });
    var repo = try repo_mod.Repository.open(gpa, io, d, .{});
    defer repo.deinit(io);
    const server = try openServer(fx, &repo);
    defer server.deinit(io);
    var fetched = try lfstransfer.fetch(io, server, &repo, .{});
    defer fetched.deinit();
    try expectNoFailures(&fetched);
    var path_buf: [128]u8 = undefined;
    try expectFile(fx, d, try std.mem.print(&path_buf, ".git/lfs/objects/{s}/{s}/{s}", .{ oid[0..2], oid[2..4], &oid }), content);
    const asked = try fx.server.requests(gpa);
    defer gpa.free(asked);
    try testing.expect(std.mem.find(u8, asked, "range=bytes=153600-307199") != null);
}

pub fn nowSeconds(io: Io) i64 {
    return Io.Clock.real.now(io).toSeconds();
}

test "an action that expires within five seconds of the time given is not used, as git-lfs does not use it" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    const content = "handed out expiring\n";
    try fx.server.putObject(&testlfs.sha256Hex(content), content);
    for ([_]testlfs.Server.Expiring{ .in, .at }, 0..) |kind, k| {
        var logs: [3][]u8 = .{ &.{}, &.{}, &.{} };
        defer for (logs) |l| gpa.free(l);
        for ([_][]const u8{ "by-git", "by-relic", "by-relic-untimed" }, 0..) |base, i| {
            var name_buf: [32]u8 = undefined;
            const name = try std.mem.print(&name_buf, "{s}-{d}", .{ base, k });
            var d = try committed(fx, name, nobody, &.{.{ "a.bin", content }});
            defer d.close(io);
            try emptyStore(fx, d);
            fx.server.setExpiring(1, kind);
            fx.server.clearLog();
            if (i == 0) {
                try fx.gitIn(d, &.{ "lfs", "fetch" });
            } else {
                var repo = try repo_mod.Repository.open(gpa, io, d, .{});
                defer repo.deinit(io);
                const server = try lfsapi.Server.open(gpa, io, &repo, "origin", .{ .means = .{ .programs = fx.programs(), .network = &testlfs.network }, .now = if (i == 1) Io.Clock.real.now(io) else null });
                defer server.deinit(io);
                var fetched = try lfstransfer.fetch(io, server, &repo, .{});
                defer fetched.deinit();
                try expectNoFailures(&fetched);
            }
            logs[i] = try fx.server.requests(gpa);
        }
        // git-lfs and relic with the time ask again for a fresh action;
        // relic without it uses the one it was given.
        try testing.expectEqualStrings(logs[0], logs[1]);
        try expect.equal(@as(usize, 2), std.mem.count(u8, logs[1], "POST /objects/batch"));
        try expect.equal(@as(usize, 1), std.mem.count(u8, logs[2], "POST /objects/batch"));
    }
}

test "a git-lfs-authenticate token is asked for again when it expires, lfs.defaulttokenttl included, as git-lfs asks" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{ .tokens = &.{.{ .token = "t0k3n", .user = "ada" }} });
    defer fx.deinit();
    const fake_ssh = try testremote.fakeSsh(gpa, io, fx.tools);
    defer gpa.free(fake_ssh);
    const href = try fx.server.url(gpa, "repo.git/info/lfs");
    defer gpa.free(href);
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    const files = [_][2][]const u8{ .{ "a.bin", "first\n" }, .{ "b.bin", "second\n" }, .{ "c.bin", "third\n" } };
    for (files) |f| try fx.server.putObject(&testlfs.sha256Hex(f[1]), f[1]);
    const Case = struct { expiry: []const u8, ttl: ?[]const u8 = null, calls: usize };
    for ([_]Case{
        .{ .expiry = ",\"expires_in\":1", .calls = 3 },
        .{ .expiry = ",\"expires_at\":\"2000-01-01T00:00:00Z\"", .calls = 3 },
        .{ .expiry = "", .ttl = "1", .calls = 3 },
        .{ .expiry = "", .calls = 1 },
    }, 0..) |case, n| {
        const script = try testlfs.authenticateScriptExpiring(gpa, io, fx.tools, href, "t0k3n", case.expiry);
        gpa.free(script);
        var logs: [2][]u8 = .{ &.{}, &.{} };
        defer for (logs) |l| gpa.free(l);
        for ([_][]const u8{ "by-git", "by-relic" }, 0..) |base, i| {
            var name_buf: [32]u8 = undefined;
            const name = try std.mem.print(&name_buf, "{s}-{d}", .{ base, n });
            var d = try committed(fx, name, nobody, &files);
            defer d.close(io);
            try emptyStore(fx, d);
            try fx.gitIn(d, &.{ "remote", "set-url", "origin", "ssh://git@example.invalid:2222/org/repo.git" });
            try fx.config(d, "core.sshCommand", fake_ssh);
            try fx.config(d, "lfs.sshtransfer", "never");
            try fx.config(d, "lfs.transfer.batchSize", "1");
            try fx.config(d, "lfs.concurrenttransfers", "1");
            if (case.ttl) |ttl| try fx.config(d, "lfs.defaulttokenttl", ttl);
            fx.tools.deleteFile(io, "git-lfs-authenticate.log") catch |err| if (err != error.FileNotFound) return err;
            if (i == 0) {
                try fx.gitIn(d, &.{ "lfs", "fetch" });
            } else {
                var repo = try repo_mod.Repository.open(gpa, io, d, .{});
                defer repo.deinit(io);
                const server = try lfsapi.Server.open(gpa, io, &repo, "origin", .{ .means = .{ .programs = fx.programs(), .network = &testlfs.network }, .now = Io.Clock.real.now(io) });
                defer server.deinit(io);
                var fetched = try lfstransfer.fetch(io, server, &repo, .{});
                defer fetched.deinit();
                try expectNoFailures(&fetched);
            }
            logs[i] = try fx.tools.readFileAlloc(io, "git-lfs-authenticate.log", gpa, .unlimited);
        }
        try testing.expectEqualStrings(logs[0], logs[1]);
        try expect.equal(case.calls, std.mem.count(u8, logs[1], "/org/repo.git download\n"));
    }
}

/// The bytes a transfer reports: what it said last, and the most it said.
const BytesHeard = struct {
    bytes: u64 = 0,
    most: u64 = 0,
    interface: progress_mod.Reporter = .{ .vtable = &.{ .report = report } },

    fn report(reporter: *progress_mod.Reporter, event: progress_mod.Event) void {
        const h: *BytesHeard = @fieldParentPtr("interface", reporter);
        switch (event) {
            .lfs_bytes => |c| {
                h.bytes = c.done;
                h.most = @max(h.most, c.done);
            },
            else => {},
        }
    }
};

test "a download that breaks off and goes on adds up to the object's size, and one that fails to nothing" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    const content = try noise(gpa, 600 * 1024, 22);
    defer gpa.free(content);
    try fx.server.putObject(&testlfs.sha256Hex(content), content);
    var ours = try committed(fx, "ours", nobody, &.{.{ "a.bin", content }});
    defer ours.close(io);
    try fx.config(ours, "lfs.transfer.maxretries", "1");
    // Broken off at every attempt, then at the first alone.
    for ([_]usize{ 2, 1 }, [_]usize{ 1, 0 }) |broken, failures| {
        try emptyStore(fx, ours);
        for (0..broken) |_| try fx.server.fail(.{ .route = .download, .cut = true });
        var repo = try repo_mod.Repository.open(gpa, io, ours, .{});
        defer repo.deinit(io);
        const server = try openServer(fx, &repo);
        defer server.deinit(io);
        var heard: BytesHeard = .{};
        var fetched = try lfstransfer.fetch(io, server, &repo, .{ .transfer = .{ .progress = .{ .reporter = &heard.interface } } });
        defer fetched.deinit();
        try expect.equal(failures, fetched.failures());
        try testing.expect(heard.most != 0 and heard.most <= content.len);
        try expect.equal(if (failures == 0) @as(u64, content.len) else 0, heard.bytes);
    }
}

test "an upload the server refuses, then sends elsewhere, adds up to the object's size" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    const content = try noise(gpa, 200 * 1024, 21);
    defer gpa.free(content);
    var ours = try committed(fx, "ours", nobody, &.{.{ "a.bin", content }});
    defer ours.close(io);
    const route = try gpa.print("repo.git/info/lfs/objects/{s}", .{&testlfs.sha256Hex(content)});
    defer gpa.free(route);
    const elsewhere = try fx.server.url(gpa, route);
    defer gpa.free(elsewhere);
    try fx.server.fail(.{ .route = .upload, .status = 401 });
    try fx.server.fail(.{ .route = .upload, .status = 307, .location = elsewhere });
    var heard: BytesHeard = .{};
    var outcome = try relicUploadHead(fx, ours, .{ .progress = .{ .reporter = &heard.interface } });
    defer outcome.deinit();
    try expectNoFailures(&outcome);
    try expect.equal(@as(usize, 1), fx.server.objectCount());
    try expect.equal(@as(u64, content.len), heard.bytes);
    try expect.equal(@as(u64, content.len), heard.most);
}

test "an upload the server answers before the object is whole ends with that answer: a 413 by its status, a 401 with a credential" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const helper = try testlfs.credentialHelper(gpa, io, fx.tools, "helper", "ada", "secret");
    defer gpa.free(helper);
    // More than the sockets take from a client whose server reads nothing.
    const content = try noise(gpa, 4 << 20, 24);
    defer gpa.free(content);
    var ours = try committed(fx, "ours", helper, &.{.{ "a.bin", content }});
    defer ours.close(io);
    // One retry, refused as the first is.
    try fx.config(ours, "lfs.transfer.maxretries", "1");
    for (0..2) |_| try fx.server.fail(.{ .route = .upload, .status = 413, .after = 256 << 10 });
    {
        var outcome = try relicUploadHead(fx, ours, .{});
        defer outcome.deinit();
        try expect.equal(lfstransfer.Result.Status.failed, outcome.results[0].status);
        try testing.expect(std.mem.startsWith(u8, outcome.results[0].message.?, "HTTP 413 from "));
    }
    try expect.equal(@as(usize, 0), fx.server.objectCount());

    try fx.server.fail(.{ .route = .upload, .status = 401, .after = 256 << 10 });
    var heard: BytesHeard = .{};
    var outcome = try relicUploadHead(fx, ours, .{ .progress = .{ .reporter = &heard.interface } });
    defer outcome.deinit();
    try expectNoFailures(&outcome);
    try expect.equal(@as(usize, 1), fx.server.objectCount());
    try expect.equal(@as(u64, content.len), heard.bytes);
    const asked = try fx.tools.readFileAlloc(io, "helper.log", gpa, .unlimited);
    defer gpa.free(asked);
    try expect.equal(@as(usize, 1), std.mem.count(u8, asked, "== get\n"));
}

test "a git-lfs-authenticate token a batch is refused with is asked for again for the operation it was for" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{ .tokens = &.{.{ .token = "t0k3n", .user = "ada" }} });
    defer fx.deinit();
    const fake_ssh = try testremote.fakeSsh(gpa, io, fx.tools);
    defer gpa.free(fake_ssh);
    const href = try fx.server.url(gpa, "repo.git/info/lfs");
    defer gpa.free(href);
    const script = try testlfs.authenticateScript(gpa, io, fx.tools, href, "t0k3n");
    defer gpa.free(script);
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    var d = try committed(fx, "ours", nobody, &.{.{ "a.bin", "first\n" }});
    defer d.close(io);
    try fx.gitIn(d, &.{ "remote", "set-url", "origin", "ssh://git@example.invalid:2222/org/repo.git" });
    try fx.config(d, "core.sshCommand", fake_ssh);
    try fx.config(d, "lfs.sshtransfer", "never");
    // The server takes no token once for each operation, as when the one it
    // was sent has run out; both batches are POSTs.
    for ([_][]const u8{ "upload", "download" }) |operation| {
        fx.tools.deleteFile(io, "git-lfs-authenticate.log") catch |err| if (err != error.FileNotFound) return err;
        try fx.server.fail(.{ .route = .batch, .status = 401 });
        if (std.mem.eql(u8, operation, "upload")) {
            var outcome = try relicUploadHead(fx, d, .{});
            defer outcome.deinit();
            try expectNoFailures(&outcome);
        } else {
            try emptyStore(fx, d);
            var repo = try repo_mod.Repository.open(gpa, io, d, .{});
            defer repo.deinit(io);
            const server = try openServer(fx, &repo);
            defer server.deinit(io);
            var fetched = try lfstransfer.fetch(io, server, &repo, .{});
            defer fetched.deinit();
            try expectNoFailures(&fetched);
        }
        const log = try fx.tools.readFileAlloc(io, "git-lfs-authenticate.log", gpa, .unlimited);
        defer gpa.free(log);
        const line = try gpa.print("/org/repo.git {s}\n", .{operation});
        defer gpa.free(line);
        try expect.equal(@as(usize, 2), std.mem.count(u8, log, line));
        try expect.equal(@as(usize, 2), std.mem.count(u8, log, "\n"));
    }
}

test "lfs/tmp is swept of what git-lfs sweeps from it, counted from the time given" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    const present = testlfs.sha256Hex("in the store\n");
    const absent = testlfs.sha256Hex("not in the store\n");
    var listings: [3][]u8 = .{ &.{}, &.{}, &.{} };
    defer for (listings) |l| gpa.free(l);
    for ([_][]const u8{ "by-git", "by-relic", "by-relic-untimed" }, 0..) |name, i| {
        var d = try committed(fx, name, nobody, &.{.{ "a.bin", "in the store\n" }});
        defer d.close(io);
        const now = nowSeconds(io);
        const Entry = struct { path: []const u8, age_s: i64 };
        var present_name: [80]u8 = undefined;
        var absent_name: [80]u8 = undefined;
        const entries = [_]Entry{
            .{ .path = "old.tmp", .age_s = 7200 },
            .{ .path = "young.tmp", .age_s = 600 },
            .{ .path = try std.mem.print(&present_name, "{s}-partial", .{&present}), .age_s = 600 },
            .{ .path = try std.mem.print(&absent_name, "{s}-partial", .{&absent}), .age_s = 600 },
            .{ .path = "young-dir/old.tmp", .age_s = 7200 },
            .{ .path = "old-dir/old.tmp", .age_s = 7200 },
        };
        var tmp = try d.createDirPathOpen(io, ".git/lfs/tmp", .{ .open_options = .{ .iterate = true } });
        defer tmp.close(io);
        for (entries) |e| {
            if (std.Io.Dir.path.dirnamePosix(e.path)) |parent| try tmp.createDirPath(io, parent);
            try tmp.writeFile(io, .{ .sub_path = e.path, .data = "x" });
            try fs.setTimestamps(io, tmp, e.path, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = @as(i96, now - e.age_s) * std.time.ns_per_s } } });
        }
        try fs.setTimestamps(io, tmp, "young-dir", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = @as(i96, now - 600) * std.time.ns_per_s } } });
        try fs.setTimestamps(io, tmp, "old-dir", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = @as(i96, now - 7200) * std.time.ns_per_s } } });
        if (i == 0) {
            try fx.gitIn(d, &.{ "lfs", "fetch" });
        } else {
            var repo = try repo_mod.Repository.open(gpa, io, d, .{});
            defer repo.deinit(io);
            const server = try lfsapi.Server.open(gpa, io, &repo, "origin", .{ .means = .{ .programs = fx.programs(), .network = &testlfs.network }, .now = if (i == 1) gitdate.timestamp(now) else null });
            defer server.deinit(io);
            var fetched = try lfstransfer.fetch(io, server, &repo, .{});
            defer fetched.deinit();
            try expectNoFailures(&fetched);
            try testing.expect(fetched.sweep_failed == null);
        }
        var names: std.ArrayList(u8) = .empty;
        errdefer names.deinit(gpa);
        var walker = try tmp.walk(gpa);
        defer walker.deinit();
        var found: std.ArrayList([]const u8) = .empty;
        defer {
            for (found.items) |f| gpa.free(f);
            found.deinit(gpa);
        }
        while (try walker.next(io)) |e| {
            const path = try gpa.dupe(u8, e.path);
            if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, path, '\\', '/');
            try found.append(gpa, path);
        }
        order.bytes([]const u8, found.items);
        for (found.items) |f| {
            try names.appendSlice(gpa, f);
            try names.append(gpa, '\n');
        }
        listings[i] = try names.toOwnedSlice(gpa);
    }
    try testing.expectEqualStrings(listings[0], listings[1]);
    var want_buf: [256]u8 = undefined;
    const want = try std.mem.print(&want_buf, "{s}-partial\nold-dir\nyoung-dir\nyoung-dir/old.tmp\nyoung.tmp\n", .{&absent});
    try testing.expectEqualStrings(want, listings[1]);
    // Without the time nothing is swept.
    try expect.equal(@as(usize, 8), std.mem.count(u8, listings[2], "\n"));
}

test "a repeated .lfsconfig lookup is answered from what it was found from, and a change to any of that is seen" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    var d = try fx.dir("r");
    defer d.close(io);
    try fx.gitIn(d, &.{ "init", "-q", "-b", "main" });
    var repo = try repo_mod.Repository.open(gpa, io, d, .{});
    defer repo.deinit(io);
    const Step = struct { run: ?[]const []const u8 = null, write: ?[]const u8 = null, remove: bool = false, want: ?[]const u8 };
    const steps = [_]Step{
        .{ .want = null },
        .{ .write = "[lfs]\n\turl = https://one/\n", .want = "[lfs]\n\turl = https://one/\n" },
        // The same size, written again: its times change.
        .{ .write = "[lfs]\n\turl = https://two/\n", .want = "[lfs]\n\turl = https://two/\n" },
        .{ .run = &.{ "add", ".lfsconfig" }, .want = "[lfs]\n\turl = https://two/\n" },
        .{ .remove = true, .want = "[lfs]\n\turl = https://two/\n" },
        .{ .run = &.{ "commit", "-q", "-m", "lfsconfig" }, .want = "[lfs]\n\turl = https://two/\n" },
        .{ .run = &.{ "rm", "-q", "--cached", ".lfsconfig" }, .want = "[lfs]\n\turl = https://two/\n" },
        .{ .run = &.{ "commit", "-q", "-m", "gone" }, .want = null },
    };
    for (steps) |step| {
        if (step.write) |text| try d.writeFile(io, .{ .sub_path = ".lfsconfig", .data = text });
        if (step.remove) try d.deleteFile(io, ".lfsconfig");
        if (step.run) |args| try fx.gitIn(d, args);
        // Twice: found, then handed out again.
        for (0..2) |_| {
            const text = try repo.lfsconfigText(io);
            defer if (text) |t| gpa.free(t);
            if (step.want) |w| try testing.expectEqualStrings(w, text.?) else try testing.expect(text == null);
        }
    }
    // A change the index alone shows: a new version staged over the file's.
    try d.writeFile(io, .{ .sub_path = ".lfsconfig", .data = "[lfs]\n\turl = https://staged/\n" });
    try fx.gitIn(d, &.{ "add", ".lfsconfig" });
    try d.deleteFile(io, ".lfsconfig");
    const staged = (try repo.lfsconfigText(io)).?;
    defer gpa.free(staged);
    try testing.expectEqualStrings("[lfs]\n\turl = https://staged/\n", staged);
}

test "LFS uploads and downloads through each SOCKS scheme, and downloads with TLS inside secure tunnels" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    testgit.withoutProxies(&fx.env);
    defer fx.deinit();
    // Secure objects come from the front, which answers only downloads.
    const front = try testremote.TlsFront.start(gpa, io, .{});
    defer front.stop(io);
    const proxy = try testremote.SocksProxy.start(gpa, io, .{ .credential = .{ .user = "ada", .password = "secret" } });
    defer proxy.stop();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    for ([_][]const u8{ "socks4", "socks4a", "socks5", "socks5h" }) |scheme| {
        for ([_]bool{ false, true }) |secure| {
            errdefer std.debug.print("SOCKS transfer case: {s} over {s}\n", .{ scheme, if (secure) "https" else "http" });
            const remote_dns = std.mem.eql(u8, scheme, "socks4a") or std.mem.eql(u8, scheme, "socks5h");
            // localhost. resolves locally and is allowed by the unchanged
            // Go proxy rules; .invalid is reachable only by our proxy.
            const host = if (remote_dns) "lfs.example.invalid" else "localhost.";
            const base = try gpa.print("{s}://{s}:{d}", .{ if (secure) "https" else "http", host, if (secure) front.port else fx.server.port });
            defer gpa.free(base);
            fx.server.options.href_base = base;
            const endpoint = try gpa.print("http://{s}:{d}/repo.git/info/lfs", .{ host, fx.server.port });
            defer gpa.free(endpoint);
            const name = try gpa.print("{s}-{s}", .{ scheme, if (secure) "https" else "http" });
            defer gpa.free(name);
            const content = try gpa.print("LFS through {s}\n", .{name});
            defer gpa.free(content);
            var d = try committed(fx, name, nobody, &.{.{ "a.bin", content }});
            defer d.close(io);
            const proxy_url = try proxy.url(gpa, scheme, "ada:secret@");
            defer gpa.free(proxy_url);
            try fx.config(d, "lfs.url", endpoint);
            try fx.config(d, "http.proxy", "http://127.0.0.1:9");
            try fx.config(d, "remote.origin.proxy", proxy_url);
            try fx.config(d, "http.sslVerify", "false");
            const object: lfstransfer.Object = .{ .oid = testlfs.sha256Hex(content), .size = content.len, .name = "a.bin" };
            if (secure) {
                try fx.server.putObject(&object.oid, content);
                try answerObject(io, front, content);
            } else {
                var repo = try repo_mod.Repository.open(gpa, io, d, .{});
                defer repo.deinit(io);
                const server = try openServer(fx, &repo);
                defer server.deinit(io);
                var uploaded = try lfstransfer.upload(io, server, &.{object}, .{});
                defer uploaded.deinit();
                try expectNoFailures(&uploaded);
            }
            try emptyStore(fx, d);
            {
                var repo = try repo_mod.Repository.open(gpa, io, d, .{});
                defer repo.deinit(io);
                const server = try openServer(fx, &repo);
                defer server.deinit(io);
                var fetched = try lfstransfer.fetch(io, server, &repo, .{});
                defer fetched.deinit();
                try expectNoFailures(&fetched);
                var owned = (try server.store().open(io, &.{ .oid = object.oid, .size = object.size })).?;
                defer owned.deinit(io);
                const file = owned.borrow().*;
                const bytes = try gpa.alloc(u8, content.len);
                defer gpa.free(bytes);
                try expect.equal(content.len, try file.readPositionalAll(io, bytes, 0));
                try testing.expectEqualStrings(content, bytes);
            }
            const log = try proxy.take(gpa);
            defer gpa.free(log);
            try testing.expect(std.mem.find(u8, log, if (remote_dns) " name lfs.example.invalid:" else " ipv") != null);
        }
    }
    fx.server.options.href_base = null;
    const counts = proxy.tunnelCounts();
    try testing.expect(counts.tls > 0 and counts.plain > 0);
}

/// Every line the agents logging to `logs` were sent, sorted.
fn agentLines(fx: *Fixture, logs: []const u8) ![]u8 {
    const gpa = fx.gpa;
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(gpa);
    var texts: std.ArrayList([]u8) = .empty;
    defer {
        for (texts.items) |t| gpa.free(t);
        texts.deinit(gpa);
    }
    var dir = try fx.tmp.dir.openDir(fx.io, logs, .{ .iterate = true });
    defer dir.close(fx.io);
    var it = dir.iterate();
    while (try it.next(fx.io)) |entry| {
        const text = try dir.readFileAlloc(fx.io, entry.name, gpa, .unlimited);
        try texts.append(gpa, text);
        var split = std.mem.splitScalar(u8, text, '\n');
        while (split.next()) |l| if (l.len != 0) try lines.append(gpa, l);
    }
    order.bytes([]const u8, lines.items);
    return std.mem.join(gpa, "\n", lines.items);
}

test "a custom adapter the batch answer names moves the objects, handed the actions as git-lfs hands them" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{ .transfer = "agent" });
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    const content = try noise(gpa, 24 * 1024, 11);
    defer gpa.free(content);
    const oid = testlfs.sha256Hex(content);
    try fx.server.putObject(&oid, content);
    try fx.tmp.dir.createDirPath(io, "agent objects");
    {
        var name_buf: [96]u8 = undefined;
        const name = try std.mem.print(&name_buf, "agent objects/{s}", .{&oid});
        try fx.tmp.dir.writeFile(io, .{ .sub_path = name, .data = content });
    }
    const objects = try fx.path("agent objects");
    defer gpa.free(objects);
    var dirs: [2]Io.Dir = undefined;
    for ([_][]const u8{ "theirs", "ours" }, 0..) |name, i| {
        dirs[i] = try committed(fx, name, nobody, &.{.{ "a.bin", content }});
        try emptyStore(fx, dirs[i]);
        const logs = try gpa.print("logs-{s}", .{name});
        defer gpa.free(logs);
        try fx.tmp.dir.createDirPath(io, logs);
        const log_dir = try fx.path(logs);
        defer gpa.free(log_dir);
        const args = try gpa.print("'{s}' '{s}'", .{ objects, log_dir });
        defer gpa.free(args);
        try fx.config(dirs[i], "lfs.customtransfer.agent.path", suite.path(.lfs_agent));
        try fx.config(dirs[i], "lfs.customtransfer.agent.args", args);
        try fx.config(dirs[i], "lfs.concurrenttransfers", "1");
    }
    defer for (dirs) |d| d.close(io);

    try fx.gitIn(dirs[0], &.{ "lfs", "fetch", "origin", "main" });
    {
        var repo = try repo_mod.Repository.open(gpa, io, dirs[1], .{});
        defer repo.deinit(io);
        const server = try openServer(fx, &repo);
        defer server.deinit(io);
        var fetched = try lfstransfer.fetch(io, server, &repo, .{});
        defer fetched.deinit();
        try expectNoFailures(&fetched);
        try expect.equal(lfstransfer.Result.Status.transferred, fetched.results[0].status);
    }
    const theirs = try agentLines(fx, "logs-theirs");
    defer gpa.free(theirs);
    const ours = try agentLines(fx, "logs-ours");
    defer gpa.free(ours);
    try testing.expectEqualStrings(theirs, ours);
    try testing.expect(std.mem.find(u8, ours, "\"action\":{\"href\":\"http://") != null);
}

test "a redirect to another host leaves the request's own Authorization behind, as git-lfs's does, and one to the same host keeps it" {
    const gpa = testing.allocator;
    const io = testing.io;
    const tokens: []const testlfs.Token = &.{.{ .token = "t0ken", .user = "ada" }};
    const fx = try Fixture.init(gpa, io, .{ .tokens = tokens });
    defer fx.deinit();
    const other = try testlfs.Server.start(gpa, io, .{ .tokens = tokens });
    defer other.stop();
    const oid = testlfs.sha256Hex("moved\n");
    try fx.server.putObject(&oid, "moved\n");
    try other.putObject(&oid, "moved\n");

    var work = try fx.workRepo("work", "!false");
    defer work.close(io);
    var repo = try repo_mod.Repository.open(gpa, io, work, .{});
    defer repo.deinit(io);
    const server = try lfsapi.Server.open(gpa, io, &repo, "origin", .{ .means = .{ .programs = fx.programs(), .network = &testlfs.network } });
    defer server.deinit(io);

    const route = try gpa.print("repo.git/info/lfs/objects/{s}", .{&oid});
    defer gpa.free(route);
    const from = try fx.server.url(gpa, route);
    defer gpa.free(from);
    const headers: []const http.Header = &.{.{ .name = "Authorization", .value = "RemoteAuth t0ken" }};
    for ([_]*testlfs.Server{ fx.server, other }) |to| {
        const location = try to.url(gpa, route);
        defer gpa.free(location);
        try fx.server.fail(.{ .route = .download, .status = 307, .location = location });
        if (server.client.send(io, .{ .method = .GET, .url = from, .headers = headers, .authenticated = true })) |ex| {
            ex.deinit(io);
        } else |_| {}
    }
    const here = try fx.server.requests(gpa);
    defer gpa.free(here);
    const there = try other.requests(gpa);
    defer gpa.free(there);
    const line = try gpa.print("GET /objects/{s} ", .{&oid});
    defer gpa.free(line);
    // The same host: the first request and the one it was sent on to, both
    // with the token; the other host: no token at all.
    const with_token = try gpa.print("{s}ada\n", .{line});
    defer gpa.free(with_token);
    try expect.equal(@as(usize, 3), std.mem.count(u8, here, with_token));
    try testing.expect(std.mem.find(u8, there, "ada") == null);
    try testing.expect(std.mem.find(u8, there, line) != null);
}

test "a cancel that stops any read or write of an upload or a download is Canceled, not a failed object or a retry" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    // Large enough that its body takes reads and writes of its own.
    const content = try noise(gpa, 300 * 1024, 15);
    defer gpa.free(content);
    const ours = try committed(fx, "ours", nobody, &.{.{ "a.bin", content }});
    defer ours.close(io);
    const theirs = try committed(fx, "theirs", nobody, &.{.{ "a.bin", content }});
    defer theirs.close(io);
    const Move = struct {
        fx: *Fixture,
        ours: Io.Dir,
        theirs: Io.Dir,
        object: lfstransfer.Object,
        // The object uploaded from `ours`, then downloaded into `theirs`;
        // each run starts with the server and `theirs` without it.
        pub fn run(m: *const @This(), run_io: Io) !void {
            m.fx.server.removeObject(&m.object.oid);
            try emptyStore(m.fx, m.theirs);
            {
                var repo = try repo_mod.Repository.open(gpa, run_io, m.ours, .{});
                defer repo.deinit(run_io);
                const server = try lfsapi.Server.open(gpa, run_io, &repo, "origin", .{ .means = .{ .programs = m.fx.programs(), .network = &testlfs.network } });
                defer server.deinit(run_io);
                var uploaded = try lfstransfer.upload(run_io, server, &.{m.object}, .{});
                defer uploaded.deinit();
                try expectNoFailures(&uploaded);
            }
            var repo = try repo_mod.Repository.open(gpa, run_io, m.theirs, .{});
            defer repo.deinit(run_io);
            const server = try lfsapi.Server.open(gpa, run_io, &repo, "origin", .{ .means = .{ .programs = m.fx.programs(), .network = &testlfs.network } });
            defer server.deinit(run_io);
            var fetched = try lfstransfer.fetch(run_io, server, &repo, .{});
            defer fetched.deinit();
            try expectNoFailures(&fetched);
        }
    };
    const move: Move = .{ .fx = fx, .ours = ours, .theirs = theirs, .object = .{ .oid = testlfs.sha256Hex(content), .size = content.len, .name = "a.bin" } };
    for ([_]shakedown.IoCall{ .net_read, .net_write, .fileReadPositional }) |call| {
        try testing_io.eachCallCanceled(gpa, io, &move, call);
    }
}

test "an upload goes through while another connection holds the test server with a body it never finishes" {
    // The connection a child started elsewhere in the test process keeps
    // open after the client closes its own copy, which on Darwin is any
    // socket made in the moment before close-on-exec is set: its request is
    // unfinished, so the server's read of it never ends. A server that took
    // one connection at a time stopped for good there, and each later request
    // waited out `lfs.activitytimeout` -- 30 seconds, nine tries a batch -- so
    // a cancel sweep ran past its watchdog. Each connection is its own task.
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    const content = "held\n";
    const ours = try committed(fx, "ours", nobody, &.{.{ "a.bin", content }});
    defer ours.close(io);
    // A server that stops would fail this in seconds, not minutes.
    try fx.config(ours, "lfs.activitytimeout", "2");
    const address = try Io.net.IpAddress.parse("127.0.0.1", fx.server.port);
    const held = try address.connect(io, .{ .mode = .stream });
    defer held.close(io);
    var head_buffer: [256]u8 = undefined;
    var head = held.writer(io, &head_buffer);
    const unknown: [64]u8 = @splat('0');
    try head.interface.writeAll("PUT /repo.git/info/lfs/objects/" ++ &unknown ++ " HTTP/1.1\r\nHost: x\r\nContent-Length: 1000\r\n\r\nabc");
    try head.interface.flush();

    var repo = try repo_mod.Repository.open(gpa, io, ours, .{});
    defer repo.deinit(io);
    const server = try openServer(fx, &repo);
    defer server.deinit(io);
    const object: lfstransfer.Object = .{ .oid = testlfs.sha256Hex(content), .size = content.len, .name = "a.bin" };
    var uploaded = try lfstransfer.upload(io, server, &.{object}, .{});
    defer uploaded.deinit();
    try expectNoFailures(&uploaded);
    try expect.equal(lfstransfer.Result.Status.transferred, uploaded.results[0].status);
}

test "an object at an excluded path and at a fetched one is fetched, as git-lfs fetches it, and its pointer replaced" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    const logo = "one logo, two places\n";
    var seed = try committed(fx, "seed", nobody, &.{
        .{ "archive/logo.bin", logo },
        .{ "archive/old.bin", "only in the archive\n" },
        .{ "site/logo.bin", logo },
    });
    defer seed.close(io);
    try fx.gitIn(seed, &.{ "lfs", "push", "--all", "origin" });
    try fx.gitIn(seed, &.{ "push", "-q", "--no-verify", "origin", "main" });
    const want = try gpa.print("{s}\n", .{&testlfs.sha256Hex(logo)});
    defer gpa.free(want);

    for ([_][2][]const u8{ .{ "lfs.fetchexclude", "archive" }, .{ "lfs.fetchinclude", "site" } }, 0..) |setting, i| {
        for ([_][]const u8{ "by-git", "by-relic", "by-history" }, 0..) |by, how| {
            var name_buf: [32]u8 = undefined;
            var d = try fx.cloneRepo(try std.mem.print(&name_buf, "{s}-{d}", .{ by, i }), nobody);
            defer d.close(io);
            try fx.config(d, setting[0], setting[1]);
            if (how == 0) {
                try fx.gitIn(d, &.{ "lfs", "pull" });
            } else {
                // A bitmap answers for the history without its paths.
                if (how == 2) try fx.gitIn(d, &.{ "repack", "-q", "-a", "-d", "-b" });
                var repo = try repo_mod.Repository.open(gpa, io, d, .{});
                defer repo.deinit(io);
                const server = try openServer(fx, &repo);
                defer server.deinit(io);
                var pulled = try lfstransfer.pull(io, server, &repo, .{ .history = how == 2 });
                defer pulled.deinit();
                try expectNoFailures(&pulled.fetched);
                try expect.equal(@as(usize, 1), pulled.fetched.results.len);
                try testing.expectEqualStrings("site/logo.bin", pulled.fetched.results[0].name);
            }
            const listing = try storeListing(fx, d);
            defer gpa.free(listing);
            try testing.expectEqualStrings(want, listing);
            try expectFile(fx, d, "site/logo.bin", logo);
        }
    }
}

test "a history whose walk names an object at an excluded path finds it at the fetched one, from a commit and from a tree" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    const logo = "one logo, two places\n";
    var seed = try committed(fx, "seed", nobody, &.{ .{ "archive/logo.bin", logo }, .{ "site/logo.bin", logo } });
    defer seed.close(io);
    try fx.gitIn(seed, &.{ "lfs", "push", "--all", "origin" });
    try fx.gitIn(seed, &.{ "push", "-q", "--no-verify", "origin", "main" });
    const line = try fx.gitOut(seed, &.{ "rev-parse", "HEAD^{tree}" });
    defer gpa.free(line);
    const tree = std.mem.trim(u8, line, " \r\n");

    // Each of the two left out in turn: the walk comes to one of them first.
    for ([_][2][]const u8{ .{ "site", "archive/logo.bin" }, .{ "archive", "site/logo.bin" } }, 0..) |setting, i| {
        for ([_][]const u8{ "HEAD", tree }, 0..) |ref, j| {
            var name_buf: [32]u8 = undefined;
            var d = try fx.cloneRepo(try std.mem.print(&name_buf, "from-{d}-{d}", .{ i, j }), nobody);
            defer d.close(io);
            try fx.config(d, "lfs.fetchexclude", setting[0]);
            var repo = try repo_mod.Repository.open(gpa, io, d, .{});
            defer repo.deinit(io);
            const server = try openServer(fx, &repo);
            defer server.deinit(io);
            var fetched = try lfstransfer.fetch(io, server, &repo, .{ .refs = &.{ref}, .history = true });
            defer fetched.deinit();
            try expectNoFailures(&fetched);
            try expect.equal(@as(usize, 1), fetched.results.len);
            try testing.expectEqualStrings(setting[1], fetched.results[0].name);
        }
    }
}

/// Whether the group may read and write what is at `path`, and search it
/// when it is a directory.
fn groupHas(io: Io, d: Io.Dir, path: []const u8) !bool {
    if (comptime !Io.File.Permissions.has_executable_bit) return true;
    const found = (try fs.permissionsAt(io, d, path)) orelse return error.FileNotFound;
    const wanted: u32 = if (found.kind == .directory) 0o070 else 0o060;
    return @as(u32, @intCast(found.permissions.toMode())) & wanted == wanted;
}

test "core.sharedRepository gives the group what a download makes: the object, its directories, and what one that broke off left" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    const content = "for the group\n";
    const oid = testlfs.sha256Hex(content);
    var ours = try committed(fx, "ours", nobody, &.{.{ "a.bin", content }});
    defer ours.close(io);
    try fx.config(ours, "core.sharedRepository", "group");
    try fx.config(ours, "lfs.transfer.maxretries", "1");
    try emptyStore(fx, ours);
    try fx.server.putObject(&oid, content);
    var buf: [160]u8 = undefined;

    // Broken off at each attempt, then whole.
    for (0..2) |_| try fx.server.fail(.{ .route = .download, .cut = true });
    for (0..2) |run| {
        var repo = try repo_mod.Repository.open(gpa, io, ours, .{});
        defer repo.deinit(io);
        const server = try openServer(fx, &repo);
        defer server.deinit(io);
        var fetched = try lfstransfer.fetch(io, server, &repo, .{});
        defer fetched.deinit();
        try expect.equal(1 - run, fetched.failures());
        try testing.expect(try groupHas(io, ours, ".git/lfs/incomplete"));
        if (run == 0) try testing.expect(try groupHas(io, ours, try std.mem.print(&buf, ".git/lfs/incomplete/{s}.part", .{&oid})));
    }
    const object_path = try std.mem.print(&buf, ".git/lfs/objects/{s}/{s}/{s}", .{ oid[0..2], oid[2..4], &oid });
    try testing.expect(try groupHas(io, ours, object_path));
    const dir = Io.Dir.path.dirnamePosix(object_path).?;
    try testing.expect(try groupHas(io, ours, dir));
    try testing.expect(try groupHas(io, ours, Io.Dir.path.dirnamePosix(dir).?));

    // One linked from the store of the repository this one borrows from.
    const from = try fx.path("ours");
    defer gpa.free(from);
    const dest = try fx.path("borrower");
    defer gpa.free(dest);
    try fx.gitWith(fx.tmp.dir, &.{.{ "GIT_LFS_SKIP_SMUDGE", "1" }}, &.{ "clone", "-q", "--shared", from, dest });
    var borrower = try fx.tmp.dir.openDir(io, "borrower", .{ .iterate = true });
    defer borrower.close(io);
    const u = try fx.url();
    defer gpa.free(u);
    try fx.gitIn(borrower, &.{ "remote", "set-url", "origin", u });
    try fx.config(borrower, "core.sharedRepository", "group");
    var repo = try repo_mod.Repository.open(gpa, io, borrower, .{});
    defer repo.deinit(io);
    const server = try openServer(fx, &repo);
    defer server.deinit(io);
    var fetched = try lfstransfer.fetch(io, server, &repo, .{});
    defer fetched.deinit();
    try expectNoFailures(&fetched);
    try testing.expect(try groupHas(io, borrower, dir));
}

test "a 429 to an upload or a download is waited out as long as it asks, and one that asks too long is not tried again" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    var ours = try committed(fx, "ours", nobody, &.{.{ "a.bin", "limited\n" }});
    defer ours.close(io);
    // Past `lfs.transfer.maxretrytime`, which is 300 seconds unless set.
    for ([_]testlfs.Fault.Route{ .upload, .download }) |route| {
        fx.server.clearLog();
        if (route == .download) try emptyStore(fx, ours);
        try fx.server.fail(.{ .route = route, .status = 429, .retry_after = "301" });
        var repo = try repo_mod.Repository.open(gpa, io, ours, .{});
        defer repo.deinit(io);
        const server = try openServer(fx, &repo);
        defer server.deinit(io);
        for ([_]lfstransfer.Result.Status{ .failed, .transferred }) |want| {
            var outcome = if (route == .upload) try relicUploadHead(fx, ours, .{}) else try lfstransfer.fetch(io, server, &repo, .{});
            defer outcome.deinit();
            try expect.equal(want, outcome.results[0].status);
            if (want == .failed) try testing.expect(std.mem.startsWith(u8, outcome.results[0].message.?, "HTTP 429"));
        }
        const seen = try fx.server.requests(gpa);
        defer gpa.free(seen);
        // One request each time it was asked to move.
        try expect.equal(@as(usize, 2), std.mem.count(u8, seen, if (route == .upload) "PUT /objects/" else "GET /objects/"));
    }
}

test "a pull leaves a read-only pointer's file read-only, as git-lfs's does" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    var ours = try committed(fx, "ours", nobody, &.{ .{ "held.bin", "nobody's to edit\n" }, .{ "free.bin", "anybody's to edit\n" } });
    defer ours.close(io);
    {
        var outcome = try relicUploadHead(fx, ours, .{});
        defer outcome.deinit();
        try expectNoFailures(&outcome);
    }
    try emptyStore(fx, ours);
    for ([_][]const u8{ "held.bin", "free.bin" }) |name| try ours.deleteFile(io, name);
    try fx.gitWith(ours, &.{.{ "GIT_LFS_SKIP_SMUDGE", "1" }}, &.{ "checkout", "-q", "--", "." });
    const was = (try fs.permissionsAt(io, ours, "held.bin")).?;
    try fs.setFilePermissions(io, ours, "held.bin", fs.withReadOnly(was.permissions, true));

    var repo = try repo_mod.Repository.open(gpa, io, ours, .{});
    defer repo.deinit(io);
    const server = try openServer(fx, &repo);
    defer server.deinit(io);
    var pulled = try lfstransfer.pull(io, server, &repo, .{});
    defer pulled.deinit();
    try expectNoFailures(&pulled.fetched);
    try expect.equal(@as(u32, 2), pulled.replaced);
    try expectFile(fx, ours, "held.bin", "nobody's to edit\n");
    try expectFile(fx, ours, "free.bin", "anybody's to edit\n");
    try testing.expect(fs.isReadOnly((try fs.permissionsAt(io, ours, "held.bin")).?.permissions));
    try testing.expect(!fs.isReadOnly((try fs.permissionsAt(io, ours, "free.bin")).?.permissions));
    const status = try fx.gitOut(ours, &.{ "status", "--porcelain" });
    defer gpa.free(status);
    try testing.expectEqualStrings("", status);
}

test "a pointer behind a symbolic link is not the working tree's, and is left as it is" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    var ours = try committed(fx, "ours", nobody, &.{ .{ "assets/a.bin", "an asset\n" }, .{ "b.bin", "beside it\n" } });
    defer ours.close(io);
    // The files as their pointers, and `assets` moved out of the tree with a
    // link left in its place.
    for ([_][]const u8{ "assets/a.bin", "b.bin" }) |name| try ours.deleteFile(io, name);
    try fx.gitWith(ours, &.{.{ "GIT_LFS_SKIP_SMUDGE", "1" }}, &.{ "checkout", "-q", "--", "." });
    const pointer = try ours.readFileAlloc(io, "assets/a.bin", gpa, .limited(1024));
    defer gpa.free(pointer);
    try testing.expect(std.mem.startsWith(u8, pointer, "version https://git-lfs"));
    try fx.tmp.dir.createDir(io, "elsewhere", .default_dir);
    try ours.deleteTree(io, "assets");
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "elsewhere/a.bin", .data = pointer });
    const elsewhere = try fx.path("elsewhere");
    defer gpa.free(elsewhere);
    ours.symLink(io, elsewhere, "assets", .{ .is_directory = true }) catch |err| switch (err) {
        // Windows gives links to those who may make them.
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => |e| return e,
    };

    var repo = try repo_mod.Repository.open(gpa, io, ours, .{});
    defer repo.deinit(io);
    const server = try openServer(fx, &repo);
    defer server.deinit(io);
    const counts = try lfstransfer.checkoutPointers(gpa, io, &repo, server.store());
    try expect.equal(@as(u32, 1), counts.replaced);
    try expectFile(fx, ours, "b.bin", "beside it\n");
    try expectFile(fx, fx.tmp.dir, "elsewhere/a.bin", pointer);
    var there = try fx.dir("elsewhere");
    defer there.close(io);
    var it = there.iterate();
    var names: usize = 0;
    while (try it.next(io)) |_| names += 1;
    try expect.equal(@as(usize, 1), names);
}

test "a recent fetch reads the recent commits, not the history before them, and what two refs share once" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    // The suite reads the clock; the library is handed it.
    const now: i64 = @intCast(@divTrunc(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
    const day = 86400;
    const Recent = struct {
        fn commit(f: *Fixture, d: Io.Dir, when: i64) !void {
            var date_buf: [32]u8 = undefined;
            const date = try std.mem.print(&date_buf, "@{d} +0000", .{when});
            try f.gitWith(d, &.{ .{ "GIT_AUTHOR_DATE", date }, .{ "GIT_COMMITTER_DATE", date } }, &.{ "commit", "-q", "--allow-empty", "-m", "one more" });
        }

        /// How many files a recent fetch opens: one for each read of an
        /// object, all of them loose.
        fn opens(f: *Fixture, d: Io.Dir, at: i64) !u64 {
            const faults = try shakedown.FaultIo.init(f.gpa, f.io, .{});
            defer faults.deinit();
            var repo = try repo_mod.Repository.open(f.gpa, f.io, d, .{});
            defer repo.deinit(f.io);
            const server = try openServer(f, &repo);
            defer server.deinit(f.io);
            var fetched = try lfstransfer.fetch(faults.io(), server, &repo, .{ .recent = true, .now = gitdate.timestamp(at) });
            defer fetched.deinit();
            return faults.count(.dirOpenFile);
        }
    };
    const files = 40;
    var seen: [2]u64 = undefined;
    for ([_]usize{ 5, 45 }, [_][]const u8{ "short", "long" }, &seen) |old, name, *opened| {
        var d = try fx.workRepo(name, nobody);
        defer d.close(io);
        try fx.config(d, "gc.auto", "0");
        try fx.config(d, "lfs.fetchrecentcommitsdays", "1");
        for (0..files) |i| {
            var name_buf: [16]u8 = undefined;
            const path = try std.mem.print(&name_buf, "{d}.txt", .{i});
            try d.writeFile(io, .{ .sub_path = path, .data = path });
        }
        try fx.gitIn(d, &.{ "add", "-A" });
        for (0..old) |i| try Recent.commit(fx, d, now - 100 * day + @as(i64, @intCast(i)));
        for (0..2) |i| try Recent.commit(fx, d, now - 60 + @as(i64, @intCast(i)));
        opened.* = try Recent.opens(fx, d, now);
        // Another branch with a commit of its own and the same files.
        try fx.gitIn(d, &.{ "checkout", "-q", "-b", "also" });
        try Recent.commit(fx, d, now - 30);
        try fx.gitIn(d, &.{ "checkout", "-q", "main" });
        const both = try Recent.opens(fx, d, now);
        try testing.expect(both < opened.* + files);
    }
    try testing.expect(seen[1] < seen[0] + 20);
}

test "a recent ref whose commit cannot be read ends the fetch, and one that is not here is passed over" {
    const gpa = testing.allocator;
    const io = testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "first" });
    try git.exec(io, &.{ "branch", "other" });
    try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "second" });
    const tip = try git.run(io, &.{ "rev-parse", "other" });
    defer gpa.free(tip);
    const loose = try gpa.print("{s}/{s}", .{ tip[0..2], std.mem.trimEnd(u8, tip[2..], "\r\n") });
    defer gpa.free(loose);
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    const server = try lfsapi.Server.open(gpa, io, &repo, "origin", .{ .means = .none });
    defer server.deinit(io);
    // The suite reads the clock; the library is handed it.
    const now = Io.Clock.real.now(io);
    for ([_]struct { shakedown.IoFault, anyerror }{
        .{ .cancel, error.Canceled },
        .{ .{ .fail = error.AccessDenied }, error.AccessDenied },
    }) |case| {
        const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirOpenFile, .n = 1, .path = .{ .suffix = loose[3..] } } }, .fault = case[0], .times = 1 }};
        const faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
        defer faults.deinit();
        try expect.failure(case[1], lfstransfer.fetch(faults.io(), server, &repo, .{ .recent = true, .now = now }));
        try expect.equal(@as(usize, 1), faults.fired().len);
    }
    const path = try gpa.print(".git/objects/{s}", .{loose});
    defer gpa.free(path);
    try git.dir.deleteFile(io, path);
    var fetched = try lfstransfer.fetch(io, server, &repo, .{ .recent = true, .now = now });
    defer fetched.deinit();
    try expect.equal(@as(usize, 0), fetched.results.len);
}

test "an LFS fetch goes through a tree within core.maxTreeDepth, and one past it is TreeTooDeep" {
    const gpa = testing.allocator;
    const io = testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "a/a/a/a/a/f", "no pointer\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "deep" });
    for ([_][]const u8{ "64", "3" }, [_]bool{ true, false }) |depth, goes_through| {
        try git.exec(io, &.{ "config", "core.maxTreeDepth", depth });
        var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        const server = try lfsapi.Server.open(gpa, io, &repo, "origin", .{ .means = .none });
        defer server.deinit(io);
        const fetched = lfstransfer.fetch(io, server, &repo, .{});
        if (goes_through) {
            var outcome = try fetched;
            defer outcome.deinit();
            try expect.equal(@as(usize, 0), outcome.results.len);
        } else try expect.failure(error.TreeTooDeep, fetched);
    }
}
