//! `submodule.add`, `setUrl` and `setBranch` against git 2.56's `git
//! submodule add`, `set-url` and `set-branch`: each run by git in one copy
//! of a superproject and by this package in the other, relic's own clone
//! behind it, and then the index, `.gitmodules` and `.git/config` compared to
//! the byte, and each submodule's settings, refs, logs and files with them.

const std = @import("std");
const expect = @import("shakedown").expect;
const Io = std.Io;
const builtin = @import("builtin");

const testgit = @import("git.zig");
const testnet = @import("net.zig");
const history = @import("history.zig");
const order = @import("../text.zig").order;
const hooks = @import("../hooks.zig");
const submodule = @import("../submodule/submodule.zig");
const add_submodule = @import("../stage/add_submodule.zig");
const clone = @import("../transport/clone.zig");
const checkout = @import("../checkout/checkout.zig");
const pathspec = @import("../patterns.zig").pathspec;
const Repository = @import("../repo/repo.zig").Repository;

const Pair = history.Pair;
const who = history.who;
const gpa = std.testing.allocator;
const io = std.testing.io;

/// A superproject with the file `a`, and two repositories in `up`, which it
/// ignores: `lib`, on `main` with the branch `topic` a commit further, and
/// `other`.
fn script(_: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "a", "a\n");
    try repo.exec(io, &.{ "add", "a" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    try repo.writeFile(io, ".git/info/exclude", "/up/\n/ignored/\n");
    for ([_][]const u8{ "up/lib", "up/other" }) |path| {
        try repo.exec(io, &.{ "init", "-q", "-b", "main", path });
        const file = try gpa.print("{s}/l", .{path});
        defer gpa.free(file);
        try repo.writeFile(io, file, path);
        try repo.exec(io, &.{ "-C", path, "add", "l" });
        try repo.exec(io, &.{ "-C", path, "commit", "-q", "-m", path });
    }
    try repo.exec(io, &.{ "-C", "up/lib", "checkout", "-q", "-b", "topic" });
    try repo.writeFile(io, "up/lib/t", "topic\n");
    try repo.exec(io, &.{ "-C", "up/lib", "add", "t" });
    try repo.exec(io, &.{ "-C", "up/lib", "commit", "-q", "-m", "topic" });
    try repo.exec(io, &.{ "-C", "up/lib", "checkout", "-q", "main" });
}

/// What a case does to both copies before the submodule is added.
const Setup = enum {
    none,
    /// `lib` added at `lib` by git, and committed.
    added,
    /// That, and taken out again: `modules/lib` stays.
    removed,
    /// `added`, and its working tree deleted.
    deleted,
    /// `added`, and `.gitmodules` deleted.
    no_gitmodules,
    /// A clone of `up/lib` at `here`.
    cloned_here,
    /// A repository with no commit at `here`.
    empty_here,
    /// One whose objects are named with SHA-256 at `here`.
    other_hash_here,
    /// The same at `up/other-hash`.
    other_hash,
    /// A file, a directory with one, and an empty directory, untracked.
    occupied,
    /// `submodule.active` names `vendor/*`.
    active,
    /// `extensions.submodulePathConfig`.
    path_config,
    /// Only `dir` is checked out.
    sparse,
    /// `kept/` is ignored by a `.gitignore` that only the index has.
    ignored_by_index,
};

fn prepare(repo: *testgit.Repo, setup: Setup) !void {
    switch (setup) {
        .none => {},
        .added, .removed, .deleted, .no_gitmodules => {
            try repo.exec(io, &.{ "submodule", "--quiet", "add", "./up/lib", "lib" });
            try repo.exec(io, &.{ "commit", "-q", "-m", "lib" });
            switch (setup) {
                .removed => {
                    try repo.exec(io, &.{ "rm", "-q", "lib" });
                    try repo.exec(io, &.{ "commit", "-q", "-m", "no lib" });
                },
                .deleted => try repo.dir.deleteTree(io, "lib"),
                .no_gitmodules => try repo.dir.deleteFile(io, ".gitmodules"),
                else => {},
            }
        },
        .cloned_here => try repo.exec(io, &.{ "clone", "-q", "up/lib", "here" }),
        .empty_here => try repo.exec(io, &.{ "init", "-q", "-b", "main", "here" }),
        .other_hash_here, .other_hash => {
            const at = if (setup == .other_hash) "up/other-hash" else "here";
            try repo.exec(io, &.{ "init", "-q", "-b", "main", "--object-format=sha256", at });
            try repo.exec(io, &.{ "-C", at, "commit", "-q", "--allow-empty", "-m", "one" });
        },
        .occupied => {
            try repo.writeFile(io, "loose", "loose\n");
            try repo.writeFile(io, "full/file", "file\n");
            try repo.dir.createDirPath(io, "empty");
        },
        .active => try repo.setConfig(io, "submodule.active", "vendor/*"),
        .path_config => {
            try repo.setConfig(io, "core.repositoryFormatVersion", "1");
            try repo.setConfig(io, "extensions.submodulePathConfig", "true");
        },
        .sparse => {
            try repo.writeFile(io, "dir/f", "f\n");
            try repo.exec(io, &.{ "add", "dir" });
            try repo.exec(io, &.{ "commit", "-q", "-m", "dir" });
            try repo.exec(io, &.{ "sparse-checkout", "set", "--cone", "dir" });
        },
        .ignored_by_index => {
            try repo.writeFile(io, ".gitignore", "/kept/\n");
            try repo.exec(io, &.{ "add", ".gitignore" });
            try repo.exec(io, &.{ "commit", "-q", "-m", "ignore" });
            try repo.exec(io, &.{ "update-index", "--skip-worktree", ".gitignore" });
            try repo.dir.deleteFile(io, ".gitignore");
        },
    }
}

/// The superproject's own path in `text` written `<top>`.
fn withoutTop(repo: *testgit.Repo, text: []const u8) ![]u8 {
    var buffer: [4096]u8 = undefined;
    const top = buffer[0..try repo.dir.realPath(io, &buffer)];
    if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, top, '\\', '/');
    return std.mem.replaceOwned(u8, gpa, text, top, "<top>");
}

fn put(out: *std.ArrayList(u8), repo: *testgit.Repo, title: []const u8, text: []const u8) !void {
    const plain = try withoutTop(repo, text);
    defer gpa.free(plain);
    try out.print(gpa, "== {s}\n{s}", .{ title, plain });
}

fn putRun(out: *std.ArrayList(u8), repo: *testgit.Repo, args: []const []const u8) !void {
    const said = try repo.run(io, args);
    defer gpa.free(said);
    try put(out, repo, args[args.len - 1], said);
}

/// Everything an add changes, in the superproject and in the submodules at
/// `paths` that are there.
fn state(repo: *testgit.Repo, paths: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try putRun(&out, repo, &.{ "ls-files", "-s" });
    try putRun(&out, repo, &.{ "status", "--porcelain=v2" });
    for ([_][]const u8{ ".gitmodules", ".git/config" }) |path| {
        const text = try repo.readOptional(io, path) orelse continue;
        defer gpa.free(text);
        try put(&out, repo, path, text);
    }
    for (paths) |path| {
        const dot_git = try gpa.print("{s}/.git", .{path});
        defer gpa.free(dot_git);
        const found = repo.dir.statFile(io, dot_git, .{}) catch continue;
        if (found.kind == .file) {
            const text = try repo.readFile(io, dot_git);
            defer gpa.free(text);
            try put(&out, repo, dot_git, text);
        }
        try putRun(&out, repo, &.{ "-C", path, "ls-files", "-s" });
        try putRun(&out, repo, &.{ "-C", path, "status", "--porcelain=v2", "--branch" });
        try putRun(&out, repo, &.{ "-C", path, "for-each-ref", "--format=%(refname) %(objectname) %(symref) %(upstream)" });
        const branch = try repo.line(io, &.{ "-C", path, "symbolic-ref", "HEAD" });
        defer gpa.free(branch);
        var born = try repo.capture(io, &.{ "-C", path, "rev-parse", "-q", "--verify", "HEAD" });
        defer born.deinit(gpa);
        if (born.code == 0) for ([_][]const u8{ "HEAD", branch }) |ref| {
            try putRun(&out, repo, &.{ "-C", path, "reflog", "show", "--format=%H %gn <%ge> %gs", ref });
        };
        // In no order: a clone's settings are written as each clone goes.
        const listed = try repo.run(io, &.{ "-C", path, "config", "--local", "--get-regexp", "^(remote|branch|submodule|core\\.(bare|worktree))" });
        defer gpa.free(listed);
        var lines: std.ArrayList([]const u8) = .empty;
        defer lines.deinit(gpa);
        var each = std.mem.tokenizeScalar(u8, listed, '\n');
        while (each.next()) |line| try lines.append(gpa, line);
        order.bytes([]const u8, lines.items);
        for (lines.items) |line| {
            const plain = try withoutTop(repo, line);
            defer gpa.free(plain);
            try out.print(gpa, "{s}\n", .{plain});
        }
        const lenders = try repo.line(io, &.{ "-C", path, "rev-parse", "--path-format=absolute", "--git-path", "objects/info/alternates" });
        defer gpa.free(lenders);
        const lent = Io.Dir.cwd().readFileAlloc(io, lenders, gpa, .unlimited) catch continue;
        defer gpa.free(lent);
        try put(&out, repo, "alternates", lent);
    }
    return out.toOwnedSlice(gpa);
}

const Case = struct {
    setup: Setup = .none,
    url: []const u8 = "./up/lib",
    path: ?[]const u8 = null,
    name: ?[]const u8 = null,
    branch: ?[]const u8 = null,
    force: bool = false,
    /// `--reference up/lib`, and `--dissociate` with it.
    borrow: enum { no, reference, dissociate } = .no,
    how: add_submodule.How = .cloned,
    refused: ?anyerror = null,
    /// What somebody does while the clone runs.
    meanwhile: ?Deed = null,
    /// What the refusal says decided.
    setting: []const u8 = "",
    /// Run with no permission to run a program.
    hooks: ?hooks.Options = null,
};

const Deed = union(enum) {
    /// A file is written.
    file: []const u8,
    /// A link to the directory `outside` is made.
    link: []const u8,
};

/// A clone, and then what somebody does while it runs.
const Meanwhile = struct {
    interface: submodule.Transport = .{ .vtable = &.{ .clone = cloneFn, .fetch = fetchFn } },
    /// What clones.
    inner: *submodule.Transport,
    repo: *testgit.Repo,
    deed: ?Deed,

    fn cloneFn(seam: *submodule.Transport, allocator: std.mem.Allocator, task_io: Io, request: submodule.CloneRequest) submodule.TransportError!void {
        const m: *Meanwhile = @fieldParentPtr("interface", seam);
        try m.inner.clone(allocator, task_io, request);
        switch (m.deed orelse return) {
            .file => |path| m.repo.writeFile(task_io, path, "mine\n") catch return error.TransportFailed,
            .link => |path| m.repo.dir.symLink(task_io, "outside", path, .{ .is_directory = true }) catch return error.TransportFailed,
        }
    }

    fn fetchFn(seam: *submodule.Transport, allocator: std.mem.Allocator, task_io: Io, request: submodule.FetchRequest) submodule.TransportError!void {
        const m: *Meanwhile = @fieldParentPtr("interface", seam);
        return m.inner.fetch(allocator, task_io, request);
    }
};

/// `submodule.update` with relic's own clone, and `updating.deed` done while
/// it runs.
fn relicUpdate(pair: *Pair, updating: struct { init: bool = false, deed: ?Deed = null, hooks: ?hooks.Options = null }, refusal: *submodule.Refusal) !submodule.UpdateOutcome {
    var env = try testgit.programEnviron(gpa);
    defer env.deinit();
    try env.put("GIT_ALLOW_PROTOCOL", "file");
    var t: clone.SubmoduleTransport = .init(.{ .who = who, .means = .{ .programs = .{ .environ = &env }, .network = &testnet.network } });
    defer t.deinit();
    var meanwhile: Meanwhile = .{ .inner = t.transport(), .repo = &pair.ours, .deed = updating.deed };
    var repo = try pair.open(io);
    defer repo.deinit(io);
    return submodule.update(gpa, io, &repo, .{ .init = updating.init, .hooks = updating.hooks, .programs = null, .transport = &meanwhile.interface, .refusal = refusal });
}

/// Every submodule's path a case leaves.
const places = [_][]const u8{ "lib", "here", "vendor/lib", "ignored/lib", "second" };

fn gitAdd(repo: *testgit.Repo, case: Case) !bool {
    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(gpa);
    try args.appendSlice(gpa, &.{ "submodule", "--quiet", "add" });
    if (case.force) try args.append(gpa, "--force");
    if (case.name) |name| try args.appendSlice(gpa, &.{ "--name", name });
    if (case.branch) |branch| try args.appendSlice(gpa, &.{ "--branch", branch });
    if (case.borrow != .no) try args.appendSlice(gpa, &.{ "--reference", "up/lib" });
    if (case.borrow == .dissociate) try args.append(gpa, "--dissociate");
    try args.appendSlice(gpa, &.{ "--", case.url });
    if (case.path) |path| try args.append(gpa, path);
    repo.report_failures = false;
    defer repo.report_failures = true;
    const said = repo.run(io, args.items) catch |err| switch (err) {
        error.GitFailed => return false,
        else => return err,
    };
    gpa.free(said);
    return true;
}

fn relicAdd(pair: *Pair, case: Case, refusal: *submodule.Refusal) !void {
    var env = try testgit.programEnviron(gpa);
    defer env.deinit();
    try env.put("GIT_ALLOW_PROTOCOL", "file");
    const lender = try pair.ours.dir.realPathFileAlloc(io, "up/lib", gpa);
    defer gpa.free(lender);
    if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, lender, '\\', '/');
    var t: clone.SubmoduleTransport = .init(.{
        .who = who,
        .means = .{ .programs = .{ .environ = &env }, .network = &testnet.network },
        .reference = if (case.borrow == .no) &.{} else &.{.{ .path = lender }},
        .dissociate = case.borrow == .dissociate,
    });
    defer t.deinit();
    var meanwhile: Meanwhile = .{ .inner = t.transport(), .repo = &pair.ours, .deed = case.meanwhile };
    var repo = try pair.open(io);
    defer repo.deinit(io);
    var added = add_submodule.add(gpa, io, &repo, case.url, .{
        .path = case.path,
        .name = case.name,
        .branch = case.branch,
        .force = case.force,
        .who = who,
        .grants = .none,
        .submodule_hooks = case.hooks,
        .transport = &meanwhile.interface,
        .refusal = refusal,
    }) catch |err| {
        if (case.refused == null) std.debug.print("refused {s}: {s}; the clone: {?}\n", .{ refusal.path(), refusal.setting(), t.take(io).failure });
        return err;
    };
    defer added.deinit();
    try expect.equal(case.how, added.how);
    const recorded = try pair.ours.line(io, &.{ "rev-parse", try std.mem.print(&revision_buffer, ":{s}", .{added.path}) });
    defer gpa.free(recorded);
    var hex: [@import("../hash/hash.zig").max_hex_len]u8 = undefined;
    try std.testing.expectEqualStrings(recorded, added.oid.hex(&hex));
    const configured = try pair.ours.line(io, &.{ "config", try std.mem.print(&revision_buffer, "submodule.{s}.url", .{added.name}) });
    defer gpa.free(configured);
    try std.testing.expectEqualStrings(configured, added.url);
}

var revision_buffer: [256]u8 = undefined;

fn compareAdds(cases: []const Case) !void {
    for (cases) |case| {
        errdefer std.debug.print("the case: {any}\n", .{case});
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, script);
        defer pair.deinit();
        try prepare(&pair.git, case.setup);
        try prepare(&pair.ours, case.setup);
        const before = try state(&pair.ours, &places);
        defer gpa.free(before);
        var refusal: submodule.Refusal = .{};
        const theirs = try gitAdd(&pair.git, case);
        try expect.equal(case.refused == null, theirs);
        if (case.refused) |err| {
            try expect.failure(err, relicAdd(&pair, case, &refusal));
            try std.testing.expectEqualStrings(case.setting, refusal.setting());
            const after = try state(&pair.ours, &places);
            defer gpa.free(after);
            // A branch that is not there, or another hash than this
            // repository's, is found out once it is cloned.
            if (case.setup == .other_hash) {
                // git leaves the URL in `.git/config` of a submodule it has
                // not added.
                try pair.git.exec(io, &.{ "config", "--remove-section", "submodule.second" });
                const left = try state(&pair.git, &places);
                defer gpa.free(left);
                try std.testing.expectEqualStrings(left, after);
            } else if (err != error.NoRemoteRevision) try std.testing.expectEqualStrings(before, after);
            continue;
        }
        try relicAdd(&pair, case, &refusal);
        const git_state = try state(&pair.git, &places);
        defer gpa.free(git_state);
        const our_state = try state(&pair.ours, &places);
        defer gpa.free(our_state);
        try std.testing.expectEqualStrings(git_state, our_state);
    }
}

test "a submodule is added as git submodule add adds it: by path, name and branch" {
    try compareAdds(&.{
        .{ .path = "lib" },
        .{},
        .{ .path = "./vendor//lib/", .name = "other" },
        .{ .path = "vendor/lib", .branch = "topic" },
        .{ .path = "lib", .branch = "main" },
        .{ .setup = .path_config, .path = "vendor/lib" },
    });
}

test "a submodule is added over what is there as git submodule add adds it" {
    try compareAdds(&.{
        .{ .setup = .cloned_here, .path = "here", .how = .existing },
        // The branch is written down, and nothing is checked out.
        .{ .setup = .cloned_here, .path = "here", .branch = "topic", .how = .existing },
        .{ .path = "ignored/lib", .force = true },
        .{ .setup = .removed, .path = "lib", .force = true, .how = .reactivated },
        .{ .setup = .removed, .path = "lib", .branch = "topic", .force = true, .how = .reactivated },
        .{ .setup = .deleted, .path = "lib", .force = true, .how = .reactivated },
        .{ .setup = .added, .url = "./up/other", .path = "second", .name = "lib", .force = true },
        .{ .setup = .added, .url = "./up/other", .path = "second" },
    });
}

test "a submodule added is made active where submodule.active does not name it, and borrows what it is told to" {
    try compareAdds(&.{
        .{ .setup = .active, .path = "vendor/lib" },
        .{ .setup = .active, .path = "lib" },
        .{ .path = "lib", .borrow = .reference },
        .{ .path = "lib", .borrow = .dissociate },
    });
}

test "what git submodule add refuses is refused, and nothing is changed" {
    try compareAdds(&.{
        .{ .url = "up/lib", .refused = error.UrlNotAbsolute, .setting = "up/lib" },
        .{ .url = "/", .refused = error.NoDirectoryName },
        .{ .path = "../lib", .refused = error.PathspecOutsideRepository },
        .{ .path = "lib", .name = "../lib", .refused = error.InvalidSubmoduleName, .setting = "../lib" },
        .{ .path = "a", .refused = error.PathInIndex, .setting = "a" },
        .{ .path = "a", .force = true, .refused = error.PathInIndex, .setting = "a" },
        .{ .path = "ignored/lib", .refused = error.PathIgnored, .setting = "info/exclude" },
        .{ .setup = .ignored_by_index, .path = "kept/lib", .refused = error.PathIgnored, .setting = ".gitignore" },
        .{ .path = "lib", .branch = "gone", .refused = error.NoRemoteRevision, .setting = "refs/remotes/origin/gone" },
        .{ .setup = .added, .path = "lib", .refused = error.PathInIndex, .setting = "lib" },
        .{ .setup = .added, .path = "lib/inside", .refused = error.UnsafePath, .setting = "lib" },
        .{ .setup = .added, .path = "second", .name = "lib", .refused = error.NameTaken, .setting = "lib" },
        .{ .setup = .removed, .path = "lib", .refused = error.GitDirExists, .setting = "modules/lib" },
        .{ .setup = .no_gitmodules, .url = "./up/other", .path = "second", .refused = error.GitmodulesMissing },
        .{ .setup = .empty_here, .path = "here", .refused = error.NoCommitCheckedOut, .setting = "HEAD" },
        .{ .setup = .other_hash_here, .path = "here", .refused = error.ObjectFormatMismatch, .setting = "sha256" },
        .{ .setup = .other_hash, .url = "./up/other-hash", .path = "second", .refused = error.ObjectFormatMismatch, .setting = "sha256" },
        .{ .path = "-x", .refused = error.UnsafePath, .setting = "-x" },
        .{ .url = "./up/-lib", .refused = error.UnsafePath, .setting = "-lib" },
        // On Windows no directory has that name, whatever a key may be.
        if (builtin.target.os.tag == .windows)
            .{ .path = "a\nb", .refused = error.UnsafePath, .setting = "control_character" }
        else
            .{ .path = "a\nb", .refused = error.InvalidKey, .setting = "a\nb" },
        .{ .path = "lib", .branch = "a..b", .refused = error.InvalidRefName, .setting = "a..b" },
        .{ .setup = .occupied, .path = "loose", .refused = error.PathOccupied, .setting = "loose" },
        .{ .setup = .occupied, .path = "full", .refused = error.PathOccupied, .setting = "full" },
        .{ .setup = .occupied, .path = "empty", .refused = error.PathOccupied, .setting = "empty" },
        .{ .setup = .occupied, .path = "loose/lib", .refused = error.PathOccupied, .setting = "loose" },
        .{ .setup = .sparse, .path = "vendor/lib", .refused = error.OutsideSparseCheckout },
    });
}

test "a submodule that is not there needs a transport, and one that is does not" {
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    try prepare(&pair.ours, .cloned_here);
    var repo = try pair.open(io);
    defer repo.deinit(io);
    try expect.failure(error.NotCloned, add_submodule.add(gpa, io, &repo, "./up/lib", .{ .who = who, .grants = .none, .submodule_hooks = null }));
    var added = try add_submodule.add(gpa, io, &repo, "./up/lib", .{ .path = "here", .who = who, .grants = .none, .submodule_hooks = null });
    defer added.deinit();
    try expect.equal(add_submodule.How.existing, added.how);
}

test "what an add says of the submodule outlives the url it was given" {
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    try prepare(&pair.ours, .cloned_here);
    var repo = try pair.open(io);
    defer repo.deinit(io);
    const url = try gpa.dupe(u8, "https://example.com/lib");
    var added = added: {
        defer gpa.free(url);
        break :added try add_submodule.add(gpa, io, &repo, url, .{ .path = "here", .who = who, .grants = .none, .submodule_hooks = null });
    };
    defer added.deinit();
    try std.testing.expectEqualStrings("https://example.com/lib", added.url);
}

test "a repository named with SHA-1 is no submodule of one named with SHA-256" {
    var git = try testgit.Repo.init(gpa, io, &.{"--object-format=sha256"});
    defer git.deinit();
    try git.exec(io, &.{ "init", "-q", "-b", "main", "--object-format=sha1", "here" });
    try git.exec(io, &.{ "-C", "here", "commit", "-q", "--allow-empty", "-m", "one" });
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    try expect.failure(error.ObjectFormatMismatch, add_submodule.add(gpa, io, &repo, "https://example.com/lib", .{ .path = "here", .who = who, .grants = .none, .submodule_hooks = null }));
    try std.testing.expect(try git.readOptional(io, ".gitmodules") == null);
    try std.testing.expect(try git.readOptional(io, ".git/index.lock") == null);
}

test "an add that found no such branch is finished with force, and an empty working tree is never added" {
    // `submodule.lib.gitdir` outside the superproject's git directory too.
    for ([_]bool{ false, true }) |elsewhere| for ([_]?[]const u8{ null, "other" }) |name| {
        errdefer std.debug.print("named {?s}, elsewhere {}\n", .{ name, elsewhere });
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, script);
        defer pair.deinit();
        if (elsewhere) for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |repo| {
            try prepare(repo, .path_config);
            try repo.setConfig(io, "submodule.lib.gitdir", "up/kept/modules/lib");
        };
        var refusal: submodule.Refusal = .{};
        try expect.failure(error.NoRemoteRevision, relicAdd(&pair, .{ .path = "lib", .branch = "gone", .refused = error.NoRemoteRevision }, &refusal));
        const left = try state(&pair.ours, &places);
        defer gpa.free(left);
        const again: Case = .{ .path = "lib", .name = name, .branch = "topic", .refused = error.GitDirExists, .how = if (name == null) .reactivated else .cloned };
        try expect.failure(error.GitDirExists, relicAdd(&pair, again, &refusal));
        if (elsewhere)
            try std.testing.expectStringEndsWith(refusal.setting(), "/up/kept/modules/lib")
        else
            try std.testing.expectEqualStrings("modules/lib", refusal.setting());
        const after = try state(&pair.ours, &places);
        defer gpa.free(after);
        try std.testing.expectEqualStrings(left, after);

        var forced = again;
        forced.force = true;
        forced.refused = null;
        try relicAdd(&pair, forced, &refusal);
        // What git has where the branch was right at once.
        try std.testing.expect(try gitAdd(&pair.git, again));
        const theirs = try state(&pair.git, &places);
        defer gpa.free(theirs);
        const ours = try state(&pair.ours, &places);
        defer gpa.free(ours);
        try std.testing.expectEqualStrings(theirs, ours);
    };
}

test "an add whose branch a hook refuses is finished with force, at the branch's commit" {
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    // `modules/lib` is on `main`, a commit behind `topic`.
    try prepare(&pair.ours, .removed);
    try testgit.fixtureHook(gpa, io, pair.ours.dir, ".git/modules/lib/hooks/reference-transaction", "status", "1");
    var refusal: submodule.Refusal = .{};
    {
        var env = try testgit.programEnviron(gpa);
        defer env.deinit();
        var repo = try pair.open(io);
        defer repo.deinit(io);
        try expect.failure(error.HookRejected, add_submodule.add(gpa, io, &repo, "./up/lib", .{
            .path = "lib",
            .branch = "topic",
            .force = true,
            .who = who,
            .grants = .{ .programs = .{ .environ = &env }, .hooks = null, .filters = .none },
            .submodule_hooks = .{},
            .refusal = &refusal,
        }));
        try std.testing.expectEqualStrings("reference-transaction", refusal.setting());
    }
    const case: Case = .{ .path = "lib", .branch = "topic", .refused = error.GitDirExists };
    try expect.failure(error.GitDirExists, relicAdd(&pair, case, &refusal));
    try std.testing.expectEqualStrings("modules/lib", refusal.setting());

    try relicAdd(&pair, .{ .path = "lib", .branch = "topic", .force = true, .how = .reactivated }, &refusal);
    const wanted = try pair.ours.line(io, &.{ "-C", "up/lib", "rev-parse", "refs/heads/topic" });
    defer gpa.free(wanted);
    const recorded = try pair.ours.line(io, &.{ "rev-parse", ":lib" });
    defer gpa.free(recorded);
    try std.testing.expectEqualStrings(wanted, recorded);
    const branch = try pair.ours.line(io, &.{ "-C", "lib", "symbolic-ref", "HEAD" });
    defer gpa.free(branch);
    try std.testing.expectEqualStrings("refs/heads/topic", branch);
    const changed = try pair.ours.run(io, &.{ "-C", "lib", "status", "--porcelain" });
    defer gpa.free(changed);
    try std.testing.expectEqualStrings("", changed);
}

test "an add with force writes over no file in a clone that has no index" {
    for ([_]bool{ true, false }) |failed| {
        errdefer std.debug.print("after a failed add: {}\n", .{failed});
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, script);
        defer pair.deinit();
        var refusal: submodule.Refusal = .{};
        if (failed) {
            try expect.failure(error.NoRemoteRevision, relicAdd(&pair, .{ .path = "lib", .branch = "gone", .refused = error.NoRemoteRevision }, &refusal));
        } else {
            try prepare(&pair.ours, .added);
            try pair.ours.dir.deleteFile(io, ".git/modules/lib/index");
        }
        // `l` is a file of the commit's.
        try pair.ours.writeFile(io, "lib/l", "mine\n");
        for ([_]bool{ true, false }) |force| {
            // Without it, one the index has is refused for that.
            if (!force and !failed) continue;
            try expect.failure(error.DirectoryNotEmpty, relicAdd(&pair, .{ .path = "lib", .branch = "topic", .force = force, .refused = error.DirectoryNotEmpty }, &refusal));
            try std.testing.expectEqualStrings("l", refusal.setting());
            const kept = try pair.ours.readFile(io, "lib/l");
            defer gpa.free(kept);
            try std.testing.expectEqualStrings("mine\n", kept);
        }
        // What the refusal's doc says to do.
        try pair.ours.dir.rename("lib", pair.ours.dir, "moved", io);
        try relicAdd(&pair, .{ .path = "lib", .branch = "topic", .force = true, .how = .reactivated }, &refusal);
        const made = try pair.ours.readFile(io, "lib/t");
        defer gpa.free(made);
        try std.testing.expectEqualStrings("topic\n", made);
    }
}

test "a file put at the path while the submodule is cloned is not written over" {
    for ([_]bool{ false, true }) |force| {
        errdefer std.debug.print("force {}\n", .{force});
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, script);
        defer pair.deinit();
        var refusal: submodule.Refusal = .{};
        // `l` is a file of the commit's.
        try expect.failure(error.DirectoryNotEmpty, relicAdd(&pair, .{ .path = "lib", .force = force, .meanwhile = .{ .file = "lib/l" }, .refused = error.DirectoryNotEmpty }, &refusal));
        try std.testing.expectEqualStrings("l", refusal.setting());
        const kept = try pair.ours.readFile(io, "lib/l");
        defer gpa.free(kept);
        try std.testing.expectEqualStrings("mine\n", kept);
        try std.testing.expect(try pair.ours.readOptional(io, ".gitmodules") == null);
        // With the file moved away, an add with force ends it.
        try pair.ours.dir.rename("lib", pair.ours.dir, "moved", io);
        try relicAdd(&pair, .{ .path = "lib", .force = true, .how = .reactivated }, &refusal);
        const made = try pair.ours.readFile(io, "lib/l");
        defer gpa.free(made);
        try std.testing.expectEqualStrings("up/lib", made);
    }
}

test "a .git put at the path while the submodule is cloned stays as it is, and nothing is added" {
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    var refusal: submodule.Refusal = .{};
    try expect.failure(error.DirectoryNotEmpty, relicAdd(&pair, .{ .path = "lib", .meanwhile = .{ .file = "lib/.git" }, .refused = error.DirectoryNotEmpty }, &refusal));
    try std.testing.expectEqualStrings(".git", refusal.setting());
    const kept = try pair.ours.readFile(io, "lib/.git");
    defer gpa.free(kept);
    try std.testing.expectEqualStrings("mine\n", kept);
    try std.testing.expect(try pair.ours.readOptional(io, ".gitmodules") == null);
    // With it moved away, an add with force ends it.
    try pair.ours.dir.rename("lib", pair.ours.dir, "moved", io);
    try relicAdd(&pair, .{ .path = "lib", .force = true, .how = .reactivated }, &refusal);
}

test "a link put above the path while the submodule is cloned is not followed" {
    // A link needs a privilege Windows may not grant.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    try pair.ours.dir.createDirPath(io, "outside");
    var refusal: submodule.Refusal = .{};
    try expect.failure(error.SymlinkInPath, relicAdd(&pair, .{ .path = "vendor/lib", .meanwhile = .{ .link = "vendor" }, .refused = error.SymlinkInPath }, &refusal));
    try std.testing.expectEqualStrings("vendor", refusal.setting());
    try expect.failure(error.FileNotFound, pair.ours.dir.access(io, "outside/lib", .{}));
    try std.testing.expect(try pair.ours.readOptional(io, ".gitmodules") == null);
}

test "an update leaves what came to a submodule's path while it was cloned, and the next one ends it" {
    // Without `--init` files at the path are checked out over, as git's
    // update does it, so there only a `.git` is refused.
    for ([_]struct { init: bool, path: []const u8, name: []const u8 }{
        .{ .init = false, .path = "lib/.git", .name = ".git" },
        .{ .init = true, .path = "lib/.git", .name = ".git" },
        .{ .init = true, .path = "lib/l", .name = "l" },
    }) |case| {
        errdefer std.debug.print("the case: {s}, init {}\n", .{ case.path, case.init });
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, script);
        defer pair.deinit();
        try prepare(&pair.ours, .added);
        for ([_][]const u8{ "lib", ".git/modules/lib" }) |path| try pair.ours.dir.deleteTree(io, path);
        var refusal: submodule.Refusal = .{};
        try expect.failure(error.DirectoryNotEmpty, relicUpdate(&pair, .{ .init = case.init, .deed = .{ .file = case.path } }, &refusal));
        try std.testing.expectEqualStrings("lib", refusal.path());
        try std.testing.expectEqualStrings(case.name, refusal.setting());
        const kept = try pair.ours.readFile(io, case.path);
        defer gpa.free(kept);
        try std.testing.expectEqualStrings("mine\n", kept);

        try pair.ours.dir.deleteTree(io, "lib");
        const outcome = try relicUpdate(&pair, .{ .init = case.init }, &refusal);
        try expect.equal(@as(u32, 1), outcome.reconnected);
        const made = try pair.ours.readFile(io, "lib/l");
        defer gpa.free(made);
        try std.testing.expectEqualStrings("up/lib", made);
    }
}

test "hooks with no permission to run programs are refused before the submodule is cloned" {
    // Under `extensions.submodulePathConfig` a setting names the clone.
    for ([_]Setup{ .none, .path_config }) |setup| {
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, script);
        defer pair.deinit();
        try prepare(&pair.ours, setup);
        const before = try state(&pair.ours, &places);
        defer gpa.free(before);
        var refusal: submodule.Refusal = .{};
        try expect.failure(error.ProgramsNotGranted, relicAdd(&pair, .{ .path = "lib", .hooks = .{}, .refused = error.ProgramsNotGranted }, &refusal));
        const after = try state(&pair.ours, &places);
        defer gpa.free(after);
        try std.testing.expectEqualStrings(before, after);
        try expect.failure(error.FileNotFound, pair.ours.dir.access(io, ".git/modules/lib", .{}));
        try relicAdd(&pair, .{ .path = "lib" }, &refusal);
    }
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    try prepare(&pair.ours, .added);
    for ([_][]const u8{ "lib", ".git/modules/lib" }) |path| try pair.ours.dir.deleteTree(io, path);
    var refusal: submodule.Refusal = .{};
    try expect.failure(error.ProgramsNotGranted, relicUpdate(&pair, .{ .hooks = .{} }, &refusal));
    try expect.failure(error.FileNotFound, pair.ours.dir.access(io, ".git/modules/lib", .{}));
}

/// Whether the disk takes two names that differ in case for one.
fn folds(pair: *Pair) bool {
    pair.ours.dir.access(io, ".GIT", .{}) catch return false;
    return true;
}

/// A repository with a commit at `path`, which the superproject does not track.
fn untrackedAt(repo: *testgit.Repo, path: []const u8) !void {
    try repo.exec(io, &.{ "init", "-q", "-b", "main", path });
    try repo.exec(io, &.{ "-C", path, "commit", "-q", "--allow-empty", "-m", "one" });
}

/// That the index has a submodule at `path`, and `.gitmodules` its section.
fn expectAddedAt(repo: *testgit.Repo, path: []const u8) !void {
    const listed = try repo.run(io, &.{ "ls-files", "-s", "--", path });
    defer gpa.free(listed);
    try std.testing.expectStringStartsWith(listed, "160000 ");
    const ending = try gpa.print("\t{s}\n", .{path});
    defer gpa.free(ending);
    try std.testing.expectStringEndsWith(listed, ending);
    const setting = try gpa.print("submodule.{s}.path", .{path});
    defer gpa.free(setting);
    const named = try repo.line(io, &.{ "config", "-f", ".gitmodules", setting });
    defer gpa.free(named);
    try std.testing.expectEqualStrings(path, named);
}

test "a submodule is added in the case its directories have in the index, or else on the disk" {
    for ([_]struct { disk: []const u8, given: []const u8, path: []const u8 }{
        .{ .disk = "libs", .given = "Libs/new", .path = "libs/new" },
        // The disk has it in another case than the index by now.
        .{ .disk = "Libs", .given = "Libs/new", .path = "libs/new" },
        .{ .disk = "libs", .given = "LIBS/Loose/New", .path = "libs/loose/New" },
    }) |case| {
        errdefer std.debug.print("{s} on a disk with {s}\n", .{ case.given, case.disk });
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, script);
        defer pair.deinit();
        if (!folds(&pair)) return error.SkipZigTest;
        try pair.ours.setConfig(io, "core.ignoreCase", "true");
        try pair.ours.writeFile(io, "libs/a", "a\n");
        try pair.ours.exec(io, &.{ "add", "libs" });
        try pair.ours.writeFile(io, "libs/loose/file", "untracked\n");
        if (!std.mem.eql(u8, case.disk, "libs")) try pair.ours.dir.rename("libs", pair.ours.dir, case.disk, io);
        var refusal: submodule.Refusal = .{};
        try relicAdd(&pair, .{ .path = case.given }, &refusal);
        try expectAddedAt(&pair.ours, case.path);
    }
}

test "a repository at the path in another case is added in the case the disk has it" {
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    if (!folds(&pair)) return error.SkipZigTest;
    try pair.ours.setConfig(io, "core.ignoreCase", "true");
    try untrackedAt(&pair.ours, "Here");
    var refusal: submodule.Refusal = .{};
    try relicAdd(&pair, .{ .path = "here", .how = .existing }, &refusal);
    try expectAddedAt(&pair.ours, "Here");
}

test "what the index has in another case is refused as what it has at the path" {
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    if (!folds(&pair)) return error.SkipZigTest;
    try pair.ours.setConfig(io, "core.ignoreCase", "true");
    try prepare(&pair.ours, .added);
    const before = try state(&pair.ours, &places);
    defer gpa.free(before);
    var refusal: submodule.Refusal = .{};
    for ([_]Case{
        .{ .path = "LIB", .refused = error.PathInIndex, .setting = "lib" },
        .{ .path = "A", .force = true, .refused = error.PathInIndex, .setting = "a" },
        .{ .path = "LIB/inside", .refused = error.UnsafePath, .setting = "lib" },
    }) |case| {
        try expect.failure(case.refused.?, relicAdd(&pair, case, &refusal));
        try std.testing.expectEqualStrings(case.setting, refusal.setting());
    }
    const after = try state(&pair.ours, &places);
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "a path inside an untracked repository is refused, and nothing is changed" {
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    try untrackedAt(&pair.ours, "vendor");
    const before = try state(&pair.ours, &places);
    defer gpa.free(before);
    var refusal: submodule.Refusal = .{};
    try expect.failure(error.UnsafePath, relicAdd(&pair, .{ .path = "vendor/new", .refused = error.UnsafePath }, &refusal));
    try std.testing.expectEqualStrings("vendor", refusal.setting());
    const after = try state(&pair.ours, &places);
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
    for ([_][]const u8{ "vendor/new", ".git/modules/vendor" }) |path| try expect.failure(error.FileNotFound, pair.ours.dir.access(io, path, .{}));
}

test "a decomposed path is taken as it is given under core.precomposeUnicode, a submodule's as a file's" {
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    try pair.ours.setConfig(io, "core.precomposeUnicode", "true");
    try pair.ours.writeFile(io, "cafe\u{301}/file", "x\n");
    try untrackedAt(&pair.ours, "cafe\u{301}/lib");
    var repo = try pair.open(io);
    defer repo.deinit(io);
    {
        var locked = try repo.lockIndex(io);
        defer locked.deinit(io);
        var worktree = try repo.loadWorktree(io, .{ .filters = .none });
        defer worktree.deinit(io);
        var paths = try pathspec.parse(gpa, &.{"cafe\u{301}/file"});
        defer paths.deinit();
        _ = try checkout.addAll(gpa, io, repo.workDirectory().?, .{ .index = &locked.index, .db = repo.objectDatabase() }, .{ .rules = worktree.rules(), .programs = null, .paths = &paths });
        try locked.commit(io);
    }
    var added = try add_submodule.add(gpa, io, &repo, "./up/lib", .{ .path = "cafe\u{301}/lib", .who = who, .grants = .none, .submodule_hooks = null });
    defer added.deinit();
    var index = try repo.openIndex(io);
    defer index.deinit();
    for ([_][]const u8{ "cafe\u{301}/file", "cafe\u{301}/lib" }) |path| try std.testing.expect(index.find(path) != null);
}

test "an add that cannot write the index is ended by a second one" {
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    // The settings are the last thing before the index is written.
    try pair.ours.writeFile(io, ".git/config.lock", "");
    var refusal: submodule.Refusal = .{};
    try expect.failure(error.LockHeld, relicAdd(&pair, .{ .path = "lib", .refused = error.LockHeld }, &refusal));
    try pair.ours.dir.deleteFile(io, ".git/config.lock");
    try relicAdd(&pair, .{ .path = "lib", .how = .existing }, &refusal);
    try expectAddedAt(&pair.ours, "lib");
}

test "a tag named as the remote's branch does not keep a submodule's branch from being made" {
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |repo| try repo.exec(io, &.{ "-C", "up/lib", "tag", "origin/topic", "main" });
    const case: Case = .{ .path = "lib", .branch = "topic" };
    // git says that the name is ambiguous, and dies.
    try expect.equal(false, try gitAdd(&pair.git, case));
    var refusal: submodule.Refusal = .{};
    try relicAdd(&pair, case, &refusal);
    const wanted = try pair.ours.line(io, &.{ "-C", "up/lib", "rev-parse", "refs/heads/topic" });
    defer gpa.free(wanted);
    const made = try pair.ours.line(io, &.{ "-C", "lib", "rev-parse", "refs/heads/topic" });
    defer gpa.free(made);
    try std.testing.expectEqualStrings(wanted, made);
    const said = try pair.ours.line(io, &.{ "-C", "lib", "reflog", "show", "-1", "--format=%gs", "refs/heads/topic" });
    defer gpa.free(said);
    try std.testing.expectEqualStrings("branch: Created from origin/topic", said);
}

test "a submodule added where the sparse patterns leave .gitmodules out has it staged" {
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |repo| try repo.exec(io, &.{ "sparse-checkout", "set", "--no-cone", "/lib/" });
    const case: Case = .{ .path = "lib" };
    // git stages the submodule and dies on `.gitmodules`.
    try expect.equal(false, try gitAdd(&pair.git, case));
    var refusal: submodule.Refusal = .{};
    try relicAdd(&pair, case, &refusal);
    const staged = try pair.ours.line(io, &.{ "config", "--blob", ":.gitmodules", "submodule.lib.path" });
    defer gpa.free(staged);
    try std.testing.expectEqualStrings("lib", staged);
}

test "a post-checkout hook that fails leaves the submodule cloned and not added, as with git" {
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |repo| {
        try prepare(repo, .removed);
        try testgit.fixtureHook(gpa, io, repo.dir, ".git/modules/lib/hooks/post-checkout", "status", "3");
    }
    const top = try pair.git.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(top);
    const setting = try gpa.print("core.hooksPath={s}/.git/modules/lib/hooks", .{top});
    defer gpa.free(setting);
    const settings = try std.mem.concat(gpa, []const u8, &.{ pair.git.defaults, &.{ "-c", setting } });
    defer gpa.free(settings);
    const defaults = pair.git.defaults;
    pair.git.defaults = settings;
    defer pair.git.defaults = defaults;
    try expect.equal(false, try gitAdd(&pair.git, .{ .path = "lib", .force = true }));
    var env = try testgit.programEnviron(gpa);
    defer env.deinit();
    var repo = try pair.open(io);
    defer repo.deinit(io);
    var failure: hooks.Failure = .{};
    var refusal: submodule.Refusal = .{};
    try expect.failure(error.HookRejected, add_submodule.add(gpa, io, &repo, "./up/lib", .{
        .path = "lib",
        .force = true,
        .who = who,
        .grants = .{ .programs = .{ .environ = &env }, .hooks = null, .filters = .none },
        .submodule_hooks = .{},
        .hook_failure = &failure,
        .refusal = &refusal,
    }));
    try std.testing.expectEqualStrings("post-checkout", failure.event());
    try std.testing.expectEqualStrings("post-checkout", refusal.setting());
    const theirs = try state(&pair.git, &places);
    defer gpa.free(theirs);
    const ours = try state(&pair.ours, &places);
    defer gpa.free(ours);
    try std.testing.expectEqualStrings(theirs, ours);
}

test "a submodule's url and branch are set as git submodule set-url and set-branch set them" {
    const Edit = union(enum) { url: []const u8, branch: ?[]const u8 };
    const cases = [_]struct { path: []const u8 = "lib", edits: []const Edit, inactive: bool = false, refused: ?anyerror = null }{
        .{ .edits = &.{.{ .url = "./up/other" }} },
        .{ .edits = &.{.{ .url = "https://example.invalid/lib.git" }} },
        .{ .edits = &.{.{ .url = "./up/other" }}, .inactive = true },
        .{ .edits = &.{.{ .branch = "topic" }} },
        .{ .edits = &.{ .{ .branch = "topic" }, .{ .branch = "." }, .{ .branch = null } } },
        // None to take out: git exits 1 and changes nothing.
        .{ .edits = &.{.{ .branch = null }} },
        .{ .path = "elsewhere", .edits = &.{.{ .url = "./up/other" }}, .refused = error.NoSubmoduleMapping },
        .{ .path = "elsewhere", .edits = &.{.{ .branch = "topic" }}, .refused = error.NoSubmoduleMapping },
    };
    for (cases) |case| {
        errdefer std.debug.print("the case: {any}\n", .{case});
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, script);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |repo| {
            try prepare(repo, .added);
            if (case.inactive) try repo.setConfig(io, "submodule.lib.active", "false");
        }
        for (case.edits) |edit| {
            pair.git.report_failures = false;
            defer pair.git.report_failures = true;
            const args: []const []const u8 = switch (edit) {
                .url => |url| &.{ "submodule", "--quiet", "set-url", "--", case.path, url },
                .branch => |branch| if (branch) |name| &.{ "submodule", "set-branch", "--branch", name, "--", case.path } else &.{ "submodule", "set-branch", "--default", "--", case.path },
            };
            const done = if (pair.git.run(io, args)) |said| done: {
                gpa.free(said);
                break :done true;
            } else |err| switch (err) {
                error.GitFailed => false,
                else => return err,
            };
            var repo = try pair.open(io);
            defer repo.deinit(io);
            var refusal: submodule.Refusal = .{};
            const ours: anyerror!bool = switch (edit) {
                .url => |url| if (submodule.setUrl(gpa, io, &repo, .{ .path = case.path, .url = url }, .{ .refusal = &refusal })) |synced| synced: {
                    try expect.equal(@as(u32, if (case.inactive) 0 else 1), synced.synced);
                    break :synced true;
                } else |err| err,
                .branch => |branch| submodule.setBranch(gpa, io, &repo, .{ .path = case.path, .branch = branch }, &refusal),
            };
            if (case.refused) |err| {
                try expect.failure(err, ours);
                try std.testing.expectEqualStrings(case.path, refusal.path());
                try expect.equal(false, done);
            } else try expect.equal(done, try ours);
        }
        const theirs = try state(&pair.git, &places);
        defer gpa.free(theirs);
        const ours = try state(&pair.ours, &places);
        defer gpa.free(ours);
        try std.testing.expectEqualStrings(theirs, ours);
    }
}

test "a url .gitmodules cannot hold is not written, nor a file the working tree has lost" {
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    try prepare(&pair.ours, .added);
    var repo = try pair.open(io);
    defer repo.deinit(io);
    try expect.failure(error.DisallowedUrl, submodule.setUrl(gpa, io, &repo, .{ .path = "lib", .url = "-u/x:y" }, .{}));
    try expect.failure(error.DisallowedUrl, add_submodule.add(gpa, io, &repo, "-u/x:y", .{ .path = "second", .who = who, .grants = .none, .submodule_hooks = null }));
    try pair.ours.dir.deleteFile(io, ".gitmodules");
    try expect.failure(error.NoSubmoduleMapping, submodule.setUrl(gpa, io, &repo, .{ .path = "lib", .url = "./up/other" }, .{}));
    try expect.failure(error.NoSubmoduleMapping, submodule.setBranch(gpa, io, &repo, .{ .path = "lib", .branch = "topic" }, null));
    try expect.failure(error.FileNotFound, pair.ours.dir.access(io, ".gitmodules", .{}));
}
