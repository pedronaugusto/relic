//! `transport.remotes` against git 2.56's `git remote`: each change made by
//! git in one copy and by this package in the other, in both ref formats,
//! and then `.git/config` compared to the byte, and every ref, symbolic ref
//! and log with it.

const std = @import("std");
const expect = @import("shakedown").expect;
const Io = std.Io;

const testgit = @import("git.zig");
const history = @import("history.zig");
const shakedown = @import("shakedown");
const testing_io = @import("io.zig");
const remotes = @import("../transport/remotes.zig");
const Repository = @import("../repo/repo.zig").Repository;

const Pair = history.Pair;
const WrittenMeanwhile = history.WrittenMeanwhile;
const who = history.who;

/// `main` and `topic/one` in `origin`, a bare copy, fetched, its `HEAD`
/// set; `main` and `side` track it, and `side` pushes to `second`, whose
/// refspec lands beside `origin`'s.
fn script(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "a", "a\n");
    try repo.exec(io, &.{ "add", "a" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    try repo.exec(io, &.{ "branch", "topic/one" });
    try repo.exec(io, &.{ "clone", "-q", "--bare", ".", ".git/origin.git" });
    try repo.exec(io, &.{ "remote", "add", "origin", ".git/origin.git" });
    try repo.exec(io, &.{ "remote", "add", "second", ".git/origin.git" });
    try repo.exec(io, &.{ "fetch", "-q", "origin" });
    try repo.exec(io, &.{ "fetch", "-q", "second" });
    try repo.exec(io, &.{ "remote", "set-head", "origin", "topic/one" });
    try repo.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "two" });
    try repo.exec(io, &.{ "push", "-q", "origin", "main" });
    try repo.exec(io, &.{ "branch", "-q", "-u", "origin/main", "main" });
    try repo.exec(io, &.{ "branch", "-q", "--track", "side", "origin/topic/one" });
    for ([_][2][]const u8{ .{ "branch.side.pushRemote", "second" }, .{ "remote.pushDefault", "origin" } }) |setting| {
        try repo.exec(io, &.{ "config", setting[0], setting[1] });
    }
}

/// Whether `lines` has `line`.
fn has(lines: []const u8, line: []const u8) bool {
    var each = std.mem.tokenizeScalar(u8, lines, '\n');
    while (each.next()) |one| if (std.mem.eql(u8, one, line)) return true;
    return false;
}

/// The logs of `repo` that `but` does not name, a line each.
fn logsBut(io: Io, repo: *testgit.Repo, but: []const u8) ![]u8 {
    const gpa = repo.gpa;
    const listed = try repo.run(io, &.{ "reflog", "list" });
    defer gpa.free(listed);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var each = std.mem.tokenizeScalar(u8, listed, '\n');
    while (each.next()) |name| if (!has(but, name)) try out.print(gpa, "{s}\n", .{name});
    return out.toOwnedSlice(gpa);
}

/// The logs of `repo` whose name has no ref: git leaves the log of a
/// symbolic ref it deletes from a reftable.
fn logsOfNoRef(io: Io, repo: *testgit.Repo) ![]u8 {
    const refs = try repo.run(io, &.{ "for-each-ref", "--format=%(refname)" });
    defer repo.gpa.free(refs);
    const standing = try std.mem.concat(repo.gpa, u8, &.{ "HEAD\n", refs });
    defer repo.gpa.free(standing);
    return logsBut(io, repo, standing);
}

/// Both copies have one configuration, the same refs and the same logs.
fn expectSame(pair: *Pair, io: Io) !void {
    return expectSameBut(pair, io, "");
}

/// `expectSame`, but for the logs `left_there` names: those of no ref that
/// git left in this package's copy itself.
fn expectSameBut(pair: *Pair, io: Io, left_there: []const u8) !void {
    const gpa = pair.gpa;
    const theirs = try pair.git.readFile(io, ".git/config");
    defer gpa.free(theirs);
    const mine = try pair.ours.readFile(io, ".git/config");
    defer gpa.free(mine);
    try std.testing.expectEqualStrings(theirs, mine);
    const format = "--format=%(refname) %(objectname) %(symref)";
    const left = try pair.git.run(io, &.{ "for-each-ref", format });
    defer gpa.free(left);
    const right = try pair.ours.run(io, &.{ "for-each-ref", format });
    defer gpa.free(right);
    try std.testing.expectEqualStrings(left, right);
    // Every ref's log, and none for a name that has no ref.
    const of_no_ref = try logsOfNoRef(io, &pair.git);
    defer gpa.free(of_no_ref);
    const logged = try logsBut(io, &pair.git, of_no_ref);
    defer gpa.free(logged);
    const ours_logged = try logsBut(io, &pair.ours, left_there);
    defer gpa.free(ours_logged);
    try std.testing.expectEqualStrings(logged, ours_logged);
    var names = std.mem.tokenizeScalar(u8, logged, '\n');
    while (names.next()) |name| {
        const args = [_][]const u8{ "reflog", "show", "--format=%H %gn <%ge> %gs", name, "--" };
        const log = try pair.git.run(io, &args);
        defer gpa.free(log);
        const ours_log = try pair.ours.run(io, &args);
        defer gpa.free(ours_log);
        std.testing.expectEqualStrings(log, ours_log) catch |err| {
            std.debug.print("the log of {s} differs\n", .{name});
            return err;
        };
    }
}

const Step = struct {
    /// Settings both copies are given before, each a `git config` command's
    /// arguments.
    before: []const []const []const u8 = &.{},
    args: []const []const u8,
    do: *const fn (gpa: std.mem.Allocator, io: Io, repo: *Repository) anyerror!void,
    err: ?anyerror = null,
};

/// Run `steps` one after another in both copies of `script`'s repository,
/// which must be the same after each.
fn run(steps: []const Step) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for (try testgit.refFormats(gpa, io)) |format| {
        errdefer std.debug.print("in the {t} ref format\n", .{format});
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, format, script);
        defer pair.deinit();
        // `git remote` reads no `user.name`, and signs its logs as the
        // machine would.
        try pair.env.put("GIT_COMMITTER_NAME", who.name);
        try pair.env.put("GIT_COMMITTER_EMAIL", who.email);
        for (steps) |step| {
            errdefer std.debug.print("git remote {s} {s}\n", .{ step.args[0], step.args[1] });
            for (step.before) |setting| for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                var args: [6][]const u8 = undefined;
                args[0] = "config";
                @memcpy(args[1..][0..setting.len], setting);
                try r.exec(io, args[0 .. 1 + setting.len]);
            };
            var args: [10][]const u8 = undefined;
            args[0] = "remote";
            @memcpy(args[1..][0..step.args.len], step.args);
            var repo = try pair.open(io);
            defer repo.deinit(io);
            if (step.err) |want| {
                pair.git.report_failures = false;
                try expect.failure(error.GitFailed, pair.git.exec(io, args[0 .. 1 + step.args.len]));
                pair.git.report_failures = true;
                try expect.failure(want, step.do(gpa, io, &repo));
            } else {
                try pair.git.exec(io, args[0 .. 1 + step.args.len]);
                try step.do(gpa, io, &repo);
                // What the call wrote is what the repository now says.
                try std.testing.expect(!try repo.configuration().isStale(io));
            }
            try expectSame(&pair, io);
        }
    }
}

fn adds(comptime name: []const u8, comptime url: []const u8, comptime options: remotes.AddOptions) *const fn (std.mem.Allocator, Io, *Repository) anyerror!void {
    return struct {
        fn do(gpa: std.mem.Allocator, io: Io, repo: *Repository) anyerror!void {
            try remotes.add(gpa, io, repo, .{ .name = name, .url = url }, options);
        }
    }.do;
}

test "a remote is added as git adds it: its refspecs, tags, mirror and HEAD, and what git refuses" {
    try run(&.{
        .{ .args = &.{ "add", "plain", "https://example.com/a b.git" }, .do = adds("plain", "https://example.com/a b.git", .{}) },
        .{ .args = &.{ "add", "-t", "main", "-t", "topic/*", "some", "../x" }, .do = adds("some", "../x", .{ .track = &.{ "main", "topic/*" } }) },
        .{ .args = &.{ "add", "--tags", "tagged", "u" }, .do = adds("tagged", "u", .{ .tags = .all }) },
        .{ .args = &.{ "add", "--no-tags", "untagged", "u" }, .do = adds("untagged", "u", .{ .tags = .none }) },
        .{ .args = &.{ "add", "--mirror=fetch", "fm", "u" }, .do = adds("fm", "u", .{ .mirror = .fetch }) },
        .{ .args = &.{ "add", "--mirror=fetch", "-t", "heads/main", "fmt", "u" }, .do = adds("fmt", "u", .{ .mirror = .fetch, .track = &.{"heads/main"} }) },
        .{ .args = &.{ "add", "--mirror=push", "pm", "u" }, .do = adds("pm", "u", .{ .mirror = .push }) },
        .{ .args = &.{ "add", "-m", "trunk", "headed", "u" }, .do = adds("headed", "u", .{ .head = .{ .branch = "trunk", .who = who, .hooks = null } }) },
        .{ .args = &.{ "add", "a.b", "u" }, .do = adds("a.b", "u", .{}) },
        .{ .args = &.{ "add", "origin", "u" }, .do = adds("origin", "u", .{}), .err = error.RemoteExists },
        .{ .args = &.{ "add", "or..igin", "u" }, .do = adds("or..igin", "u", .{}), .err = error.InvalidRemoteName },
        .{ .args = &.{ "add", "origin/x", "u" }, .do = adds("origin/x", "u", .{}), .err = error.RemoteNamesOverlap },
        .{ .before = &.{&.{ "remote.deep/one.url", "u" }}, .args = &.{ "add", "deep", "u" }, .do = adds("deep", "u", .{}), .err = error.RemoteNamesOverlap },
        .{ .args = &.{ "add", "--mirror=push", "-t", "main", "no", "u" }, .do = adds("no", "u", .{ .mirror = .push, .track = &.{"main"} }), .err = error.InvalidMirror },
        .{ .args = &.{ "add", "--mirror=fetch", "-m", "main", "no", "u" }, .do = adds("no", "u", .{ .mirror = .fetch, .head = .{ .branch = "main", .who = who, .hooks = null } }), .err = error.InvalidMirror },
    });
}

fn renames(comptime old: []const u8, comptime new: []const u8, comptime refs: usize, comptime kept: []const []const u8) *const fn (std.mem.Allocator, Io, *Repository) anyerror!void {
    return struct {
        fn do(gpa: std.mem.Allocator, io: Io, repo: *Repository) anyerror!void {
            var renamed = try remotes.rename(gpa, io, repo, .{ .old = old, .new = new }, .{ .who = who, .hooks = null });
            defer renamed.deinit();
            try expect.equal(refs, renamed.refs);
            try expect.equal(kept.len, renamed.refspecs_kept.len);
            for (kept, renamed.refspecs_kept) |want, got| try std.testing.expectEqualStrings(want, got);
        }
    }.do;
}

test "a remote is renamed as git renames it: its refs with their logs, its refspecs, and every setting that names it" {
    try run(&.{
        .{ .args = &.{ "rename", "origin", "up.stream" }, .do = renames("origin", "up.stream", 3, &.{}) },
        // One refspec lands elsewhere, and stays; the logs go on.
        .{
            .before = &.{&.{ "--add", "remote.up.stream.fetch", "+refs/tags/*:refs/theirs/*" }},
            .args = &.{ "rename", "up.stream", "origin" },
            .do = renames("up.stream", "origin", 3, &.{"+refs/tags/*:refs/theirs/*"}),
        },
        // None lands under the remote's own name: no ref moves.
        .{
            .before = &.{&.{ "remote.apart.url", "u" }},
            .args = &.{ "rename", "apart", "aside" },
            .do = renames("apart", "aside", 0, &.{}),
        },
        .{ .args = &.{ "rename", "missing", "x" }, .do = renames("missing", "x", 0, &.{}), .err = error.NoSuchRemote },
        .{ .args = &.{ "rename", "origin", "second" }, .do = renames("origin", "second", 0, &.{}), .err = error.RemoteExists },
        .{ .args = &.{ "rename", "origin", "origin" }, .do = renames("origin", "origin", 0, &.{}), .err = error.RemoteExists },
        .{ .args = &.{ "rename", "origin", "a b" }, .do = renames("origin", "a b", 0, &.{}), .err = error.InvalidRemoteName },
    });
}

fn removes(comptime name: []const u8, comptime refs: usize, comptime kept: []const []const u8) *const fn (std.mem.Allocator, Io, *Repository) anyerror!void {
    return struct {
        fn do(gpa: std.mem.Allocator, io: Io, repo: *Repository) anyerror!void {
            var removed = try remotes.remove(gpa, io, repo, name, .{ .hooks = null });
            defer removed.deinit();
            try expect.equal(refs, removed.refs.len);
            try expect.equal(kept.len, removed.branches_kept.len);
            for (kept, removed.branches_kept) |want, got| try std.testing.expectEqualStrings(want, got);
        }
    }.do;
}

test "a remote is removed as git removes it: its refs but those another remote keeps, and every setting that names it" {
    try run(&.{
        // `twin` lands where `second` does, so `second`'s refs stay.
        .{
            .before = &.{ &.{ "remote.twin.url", "u" }, &.{ "remote.twin.fetch", "+refs/heads/*:refs/remotes/second/*" } },
            .args = &.{ "remove", "second" },
            .do = removes("second", 0, &.{}),
        },
        .{ .args = &.{ "remove", "twin" }, .do = removes("twin", 3, &.{}) },
        // A refspec onto local branches, which stay.
        .{
            .before = &.{&.{ "--add", "remote.origin.fetch", "refs/heads/m*:refs/heads/m*" }},
            .args = &.{ "remove", "origin" },
            .do = removes("origin", 3, &.{"main"}),
        },
        .{ .args = &.{ "remove", "origin" }, .do = removes("origin", 0, &.{}), .err = error.NoSuchRemote },
    });
}

fn urls(comptime name: []const u8, comptime change: remotes.UrlChange, comptime options: remotes.UrlOptions) *const fn (std.mem.Allocator, Io, *Repository) anyerror!void {
    return struct {
        fn do(gpa: std.mem.Allocator, io: Io, repo: *Repository) anyerror!void {
            try remotes.setUrl(gpa, io, repo, .{ .name = name, .change = change }, options);
        }
    }.do;
}

test "a remote's URLs are set, added, replaced and removed as git does each" {
    try run(&.{
        .{ .args = &.{ "set-url", "origin", "https://one" }, .do = urls("origin", .{ .set = "https://one" }, .{}) },
        .{ .args = &.{ "set-url", "--add", "origin", "https://two#x" }, .do = urls("origin", .{ .add = "https://two#x" }, .{}) },
        .{ .args = &.{ "set-url", "origin", "https://three" }, .do = urls("origin", .{ .set = "https://three" }, .{}), .err = error.SeveralUrls },
        .{ .args = &.{ "set-url", "origin", "https://first ", "^https://one$" }, .do = urls("origin", .{ .replace = .{ .old = "https://one", .new = "https://first " } }, .{}) },
        .{ .args = &.{ "set-url", "origin", "x", "^https://one$" }, .do = urls("origin", .{ .replace = .{ .old = "https://one", .new = "x" } }, .{}), .err = error.NoSuchUrl },
        .{ .args = &.{ "set-url", "--delete", "origin", "^https://two#x$" }, .do = urls("origin", .{ .remove = "https://two#x" }, .{}) },
        .{ .args = &.{ "set-url", "--delete", "origin", "^https://first $" }, .do = urls("origin", .{ .remove = "https://first " }, .{}), .err = error.LastUrl },
        .{ .args = &.{ "set-url", "--push", "origin", "ssh://p" }, .do = urls("origin", .{ .set = "ssh://p" }, .{ .push = true }) },
        .{ .args = &.{ "set-url", "--push", "--delete", "origin", "^ssh://p$" }, .do = urls("origin", .{ .remove = "ssh://p" }, .{ .push = true }) },
        .{ .args = &.{ "set-url", "nobody", "x" }, .do = urls("nobody", .{ .set = "x" }, .{}), .err = error.NoSuchRemote },
    });
}

test "a rename that cannot be made changes nothing, refs, logs and configuration alike" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for (try testgit.refFormats(gpa, io)) |format| {
        errdefer std.debug.print("in the {t} ref format\n", .{format});
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, format, script);
        defer pair.deinit();
        const options: remotes.RenameOptions = .{ .who = who, .hooks = null };
        // Nested in itself, where `origin` has a ref in the way.
        {
            var repo = try pair.open(io);
            defer repo.deinit(io);
            try expect.failure(error.RefNameConflict, remotes.rename(gpa, io, &repo, .{ .old = "origin", .new = "origin/main" }, options));
        }
        try expectSame(&pair, io);
        // A ref left under the new name, whose value nothing else may have.
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try r.exec(io, &.{ "update-ref", "--create-reflog", "refs/remotes/left/main", "HEAD~1" });
        }
        {
            var repo = try pair.open(io);
            defer repo.deinit(io);
            try expect.failure(error.RefAlreadyExists, remotes.rename(gpa, io, &repo, .{ .old = "origin", .new = "left" }, options));
        }
        try expectSame(&pair, io);
        // The configuration held by another writer, found once the refs are
        // locked and their logs written.
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "config", "core.configLockTimeout", "1" });
        var git_dir = try pair.ours.gitDir(io);
        defer git_dir.close(io);
        try git_dir.writeFile(io, .{ .sub_path = "config.lock", .data = "" });
        {
            var repo = try pair.open(io);
            defer repo.deinit(io);
            try expect.failure(error.LockHeld, remotes.rename(gpa, io, &repo, .{ .old = "origin", .new = "other" }, options));
        }
        try git_dir.deleteFile(io, "config.lock");
        try expectSame(&pair, io);
        // git refuses the ref left there too, its configuration written.
        pair.git.report_failures = false;
        try expect.failure(error.GitFailed, pair.git.exec(io, &.{ "remote", "rename", "origin", "left" }));
    }
}

test "a remote is not renamed into another's name, nor over it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "remote", "add", "up/one", "u" });
    var repo = try pair.open(io);
    defer repo.deinit(io);
    const options: remotes.RenameOptions = .{ .who = who, .hooks = null };
    for ([_][]const u8{ "up", "up/one/two" }) |new| {
        try expect.failure(error.RemoteNamesOverlap, remotes.rename(gpa, io, &repo, .{ .old = "origin", .new = new }, options));
        try expect.failure(error.RemoteNamesOverlap, remotes.add(gpa, io, &repo, .{ .name = new, .url = "v" }, .{}));
    }
    try expectSame(&pair, io);
    // Its own old name is no other's.
    var renamed = try remotes.rename(gpa, io, &repo, .{ .old = "up/one", .new = "up" }, options);
    renamed.deinit();
    try pair.git.exec(io, &.{ "remote", "rename", "up/one", "up" });
    try expectSame(&pair, io);
}

test "a remote another file configures is neither renamed nor removed, and a new one may take its name from a person's" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, ".git/more", "[remote \"kept\"]\n\turl = u\n");
    try git.exec(io, &.{ "config", "include.path", "more" });
    try git.writeFile(io, "person", "[remote \"mine\"]\n\turl = u\n[remote]\n\tpushDefault = origin\n");
    var repo = try Repository.open(gpa, io, git.dir, .{ .user_config = .{ .global = .{ .dir = .of(git.dir), .sub_path = "person" } } });
    defer repo.deinit(io);
    git.report_failures = false;
    try expect.failure(error.GitFailed, git.exec(io, &.{ "remote", "rename", "kept", "x" }));
    try expect.failure(error.RemoteNotInConfig, remotes.rename(gpa, io, &repo, .{ .old = "kept", .new = "x" }, .{ .who = who, .hooks = null }));
    try expect.failure(error.RemoteNotInConfig, remotes.remove(gpa, io, &repo, "kept", .{ .hooks = null }));
    try expect.failure(error.RemoteExists, remotes.add(gpa, io, &repo, .{ .name = "kept", .url = "v" }, .{}));
    // The person's is theirs: not here to rename, and no bar to one here.
    try expect.failure(error.NoSuchRemote, remotes.rename(gpa, io, &repo, .{ .old = "mine", .new = "x" }, .{ .who = who, .hooks = null }));
    try remotes.add(gpa, io, &repo, .{ .name = "mine", .url = "v" }, .{});
    try remotes.add(gpa, io, &repo, .{ .name = "origin", .url = "v" }, .{});
    var renamed = try remotes.rename(gpa, io, &repo, .{ .old = "origin", .new = "other" }, .{ .who = who, .hooks = null });
    defer renamed.deinit();
    try expectKept(&.{.{ .name = "remote.pushDefault", .level = .global, .path = "person" }}, renamed.settings_kept);
}

/// The settings a change left naming the remote, each file by its last name.
fn expectKept(want: []const remotes.Setting, got: []const remotes.Setting) !void {
    try expect.equal(want.len, got.len);
    for (want, got) |w, g| {
        try std.testing.expectEqualStrings(w.name, g.name);
        try expect.equal(w.level, g.level);
        try std.testing.expectEqualStrings(w.path, Io.Dir.path.basename(g.path));
    }
}

/// What `config` itself says of branches and of `remote.pushDefault`.
fn expectNamed(git: *testgit.Repo, io: Io, want: []const u8) !void {
    const got = try git.line(io, &.{ "config", "-f", ".git/config", "--get-regexp", "^(branch\\.|remote\\.pushdefault)" });
    defer git.gpa.free(got);
    try std.testing.expectEqualStrings(want, got);
}

/// `origin` and `fork`, and settings that name either in every file: in
/// `config` the ones of `main` and `remote.pushDefault` name `fork`, and in
/// `config.worktree`, which counts over it, `origin`.
fn namedInEveryFile(io: Io, git: *testgit.Repo) !void {
    for ([_][]const []const u8{
        &.{ "remote", "add", "origin", "u" },
        &.{ "remote", "add", "fork", "v" },
        &.{ "config", "core.repositoryFormatVersion", "1" },
        &.{ "config", "extensions.worktreeConfig", "true" },
        &.{ "config", "branch.main.remote", "fork" },
        &.{ "config", "branch.main.merge", "refs/heads/main" },
        &.{ "config", "remote.pushDefault", "fork" },
        &.{ "config", "branch.own.remote", "origin" },
        &.{ "config", "branch.own.merge", "refs/heads/own" },
        &.{ "config", "branch.own.pushRemote", "fork" },
        &.{ "config", "include.path", "more" },
        &.{ "config", "--worktree", "branch.main.remote", "origin" },
        &.{ "config", "--worktree", "remote.pushDefault", "origin" },
    }) |args| try git.exec(io, args);
    try git.writeFile(io, ".git/more", "[branch \"included\"]\n\tpushRemote = origin\n");
    try git.writeFile(io, "person", "[branch \"own\"]\n\tremote = origin\n");
}

test "only a setting of config that names the remote is changed, whatever counts over it, and those of other files are named" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const left = [_]remotes.Setting{
        .{ .name = "branch.own.remote", .level = .global, .path = "person" },
        .{ .name = "branch.included.pushRemote", .level = .local, .path = "more" },
        .{ .name = "branch.main.remote", .level = .worktree, .path = "config.worktree" },
        .{ .name = "remote.pushDefault", .level = .worktree, .path = "config.worktree" },
    };
    for ([_]enum { rename, remove }{ .rename, .remove }) |change| {
        errdefer std.debug.print("{t}\n", .{change});
        var git = try testgit.Repo.init(gpa, io, &.{});
        defer git.deinit();
        try namedInEveryFile(io, &git);
        const worktree = try git.readFile(io, ".git/config.worktree");
        defer gpa.free(worktree);
        var repo = try Repository.open(gpa, io, git.dir, .{ .user_config = .{ .global = .{ .dir = .of(git.dir), .sub_path = "person" } } });
        defer repo.deinit(io);
        switch (change) {
            .rename => {
                var renamed = try remotes.rename(gpa, io, &repo, .{ .old = "origin", .new = "up" }, .{ .who = who, .hooks = null });
                defer renamed.deinit();
                try expectKept(&left, renamed.settings_kept);
                try expectNamed(&git, io,
                    \\branch.main.remote fork
                    \\branch.main.merge refs/heads/main
                    \\remote.pushdefault fork
                    \\branch.own.remote up
                    \\branch.own.merge refs/heads/own
                    \\branch.own.pushremote fork
                );
            },
            .remove => {
                var removed = try remotes.remove(gpa, io, &repo, "origin", .{ .hooks = null });
                defer removed.deinit();
                try expectKept(&left, removed.settings_kept);
                try expectNamed(&git, io,
                    \\branch.main.remote fork
                    \\branch.main.merge refs/heads/main
                    \\remote.pushdefault fork
                    \\branch.own.pushremote fork
                );
            },
        }
        const after = try git.readFile(io, ".git/config.worktree");
        defer gpa.free(after);
        try std.testing.expectEqualStrings(worktree, after);
    }
}

test "a branch with two remotes in config keeps its merge where the last of them is another one" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]struct { bool, []const u8 }{
        .{
            false,
            \\branch.one.remote up
            \\branch.one.merge refs/heads/one
            \\branch.two.remote up
        },
        .{
            true,
            \\branch.one.remote new
            \\branch.one.remote up
            \\branch.one.merge refs/heads/one
            \\branch.two.remote up
            \\branch.two.remote new
            \\branch.two.merge refs/heads/two
        },
    }) |case| {
        const renames_it, const want = case;
        var git = try testgit.Repo.init(gpa, io, &.{});
        defer git.deinit();
        for ([_][]const []const u8{
            &.{ "remote", "add", "origin", "u" },
            &.{ "remote", "add", "up", "v" },
            &.{ "config", "branch.one.remote", "origin" },
            &.{ "config", "--add", "branch.one.remote", "up" },
            &.{ "config", "branch.one.merge", "refs/heads/one" },
            &.{ "config", "branch.two.remote", "up" },
            &.{ "config", "--add", "branch.two.remote", "origin" },
            &.{ "config", "branch.two.merge", "refs/heads/two" },
        }) |args| try git.exec(io, args);
        var repo = try Repository.open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        try (if (renames_it) renames("origin", "new", 0, &.{}) else removes("origin", 0, &.{}))(gpa, io, &repo);
        try expectNamed(&git, io, want);
    }
}

test "a rename that moves no ref leaves remote.pushDefault as git does, and names it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.exec(io, &.{ "config", "remote.apart.url", "u" });
    try git.exec(io, &.{ "config", "remote.pushDefault", "apart" });
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var renamed = try remotes.rename(gpa, io, &repo, .{ .old = "apart", .new = "aside" }, .{ .who = who, .hooks = null });
    defer renamed.deinit();
    try expectKept(&.{.{ .name = "remote.pushDefault", .level = .local, .path = "config" }}, renamed.settings_kept);
    try expectNamed(&git, io, "remote.pushdefault apart");
}

/// The configuration, every ref and every log entry of the repository at
/// `dir`, as this package reads them: a line each.
fn stateOf(gpa: std.mem.Allocator, io: Io, dir: Io.Dir) ![]u8 {
    var repo = try Repository.open(gpa, io, dir, .{});
    defer repo.deinit(io);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const config = try dir.readFileAlloc(io, ".git/config", gpa, .unlimited);
    defer gpa.free(config);
    try out.appendSlice(gpa, config);
    var listing = try repo.refStore().list(gpa, io, "refs/");
    defer listing.deinit();
    for (listing.entries) |entry| {
        switch (entry.target) {
            .direct => |oid| try out.print(gpa, "{s} {f}\n", .{ entry.name, oid }),
            .symbolic => |target| try out.print(gpa, "{s} -> {s}\n", .{ entry.name, target }),
        }
        try logOf(gpa, io, &repo, entry.name, &out);
    }
    return out.toOwnedSlice(gpa);
}

fn logOf(gpa: std.mem.Allocator, io: Io, repo: *Repository, name: []const u8, out: *std.ArrayList(u8)) !void {
    var log = try repo.refStore().readLog(gpa, io, name);
    defer log.deinit();
    for (log.entries) |line| try out.print(gpa, "\t{f} {f} {s}\n", .{ line.old, line.new, line.message });
}

test "a rename that changes only the case of a remote's name keeps every log as it was where the disk folds case" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for (try testgit.refFormats(gpa, io)) |format| {
        errdefer std.debug.print("in the {t} ref format\n", .{format});
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, format, script);
        defer pair.deinit();
        try pair.env.put("GIT_COMMITTER_NAME", who.name);
        try pair.env.put("GIT_COMMITTER_EMAIL", who.email);
        const before = try stateOf(gpa, io, pair.ours.dir);
        defer gpa.free(before);
        pair.git.report_failures = false;
        const refused = if (pair.git.exec(io, &.{ "remote", "rename", "origin", "ORIGIN" })) |_| false else |err| switch (err) {
            error.GitFailed => true,
            else => |e| return e,
        };
        var repo = try pair.open(io);
        defer repo.deinit(io);
        if (remotes.rename(gpa, io, &repo, .{ .old = "origin", .new = "ORIGIN" }, .{ .who = who, .hooks = null })) |done| {
            var renamed = done;
            renamed.deinit();
            try std.testing.expect(!refused);
            try expectSame(&pair, io);
        } else |err| {
            try expect.equal(error.LockHeld, err);
            try std.testing.expect(refused);
            const after = try stateOf(gpa, io, pair.ours.dir);
            defer gpa.free(after);
            try std.testing.expectEqualStrings(before, after);
        }
    }
}

test "a log left under a new name goes on, and is as it was where the rename fails" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for (try testgit.refFormats(gpa, io)) |format| {
        errdefer std.debug.print("in the {t} ref format\n", .{format});
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, format, script);
        defer pair.deinit();
        try pair.ours.exec(io, &.{ "config", "core.configLockTimeout", "1" });
        var repo = try pair.open(io);
        defer repo.deinit(io);
        const store = repo.refStore();
        const tip = try history.oidOf(gpa, io, &pair.ours, "main");
        const left = "refs/remotes/other/main";
        try store.writeInitialLogs(gpa, io, &.{.{ .name = left, .entries = &.{.{ .old = tip, .new = tip, .who = who, .message = "left" }} }});
        var git_dir = try pair.ours.gitDir(io);
        defer git_dir.close(io);
        try git_dir.writeFile(io, .{ .sub_path = "config.lock", .data = "" });
        const options: remotes.RenameOptions = .{ .who = who, .hooks = null };
        try expect.failure(error.LockHeld, remotes.rename(gpa, io, &repo, .{ .old = "origin", .new = "other" }, options));
        try git_dir.deleteFile(io, "config.lock");
        {
            var log = try store.readLog(gpa, io, left);
            defer log.deinit();
            try expect.equal(@as(usize, 1), log.entries.len);
            try std.testing.expectEqualStrings("left", log.entries[0].message);
        }
        var old = try store.readLog(gpa, io, "refs/remotes/origin/main");
        defer old.deinit();
        var renamed = try remotes.rename(gpa, io, &repo, .{ .old = "origin", .new = "other" }, options);
        defer renamed.deinit();
        var log = try store.readLog(gpa, io, left);
        defer log.deinit();
        try expect.equal(old.entries.len + 2, log.entries.len);
        try std.testing.expectEqualStrings("left", log.entries[0].message);
        try std.testing.expectEqualStrings("remote: renamed refs/remotes/origin/main to refs/remotes/other/main", log.entries[log.entries.len - 1].message);
    }
}

/// A change made to a copy of `source`'s repository, and canceled at every
/// step of it.
const Canceled = struct {
    const gpa = std.testing.allocator;

    source: *const testgit.Repo,
    do: *const fn (std.mem.Allocator, Io, *Repository) anyerror!void,
    before: []const u8,
    after: []const u8 = "",
    copy: ?testgit.Repo = null,

    pub fn setUp(r: *@This(), _: *shakedown.FaultIo) !void {
        r.copy = try testgit.Repo.copyOfUnrefreshed(gpa, std.testing.io, r.source);
    }
    pub fn tearDown(r: *@This()) void {
        if (r.copy) |*c| c.deinit();
        r.copy = null;
    }
    pub fn run(r: *@This(), io: Io) !void {
        var repo = try Repository.open(gpa, io, r.copy.?.dir, .{});
        defer repo.deinit(io);
        try r.do(gpa, io, &repo);
    }
    pub fn check(r: *@This(), run_io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
        try testing_io.cancelKept(run_io, result, injected);
        const now = try stateOf(gpa, std.testing.io, r.copy.?.dir);
        defer gpa.free(now);
        if (result) |_| return std.testing.expectEqualStrings(r.after, now) else |_| {}
        // One that lands in what is only tidied finds the change made.
        if (!std.mem.eql(u8, r.after, now)) try std.testing.expectEqualStrings(r.before, now);
    }

    /// `do` canceled at each step of `range` in `script`'s repository, its
    /// refs packed.
    fn everywhere(do: *const fn (std.mem.Allocator, Io, *Repository) anyerror!void, range: shakedown.Shard) !void {
        const io = std.testing.io;
        for (try testgit.refFormats(gpa, io)) |format| {
            errdefer std.debug.print("in the {t} ref format\n", .{format});
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, script);
            defer pair.deinit();
            try pair.ours.exec(io, &.{ "pack-refs", "--all" });
            try pair.ours.slim(io);
            const before = try stateOf(gpa, io, pair.ours.dir);
            defer gpa.free(before);
            var change: Canceled = .{ .source = &pair.ours, .do = do, .before = before };
            const after = after: {
                var copy = try testgit.Repo.copyOfUnrefreshed(gpa, io, &pair.ours);
                defer copy.deinit();
                change.copy = copy;
                defer change.copy = null;
                try change.run(io);
                break :after try stateOf(gpa, io, copy.dir);
            };
            defer gpa.free(after);
            try std.testing.expect(!std.mem.eql(u8, before, after));
            change.after = after;
            try testing_io.everyCancelIn(gpa, io, &change, range);
        }
    }
};

test "a rename canceled anywhere is made whole or not at all, packed refs and logs with it, 1 of 4" {
    try Canceled.everywhere(renames("origin", "other", 3, &.{}), try testing_io.rangeOf(@src(), @embedFile("remotes.zig")));
}

test "a rename canceled anywhere is made whole or not at all, packed refs and logs with it, 2 of 4" {
    try Canceled.everywhere(renames("origin", "other", 3, &.{}), try testing_io.rangeOf(@src(), @embedFile("remotes.zig")));
}

test "a rename canceled anywhere is made whole or not at all, packed refs and logs with it, 3 of 4" {
    try Canceled.everywhere(renames("origin", "other", 3, &.{}), try testing_io.rangeOf(@src(), @embedFile("remotes.zig")));
}

test "a rename canceled anywhere is made whole or not at all, packed refs and logs with it, 4 of 4" {
    try Canceled.everywhere(renames("origin", "other", 3, &.{}), try testing_io.rangeOf(@src(), @embedFile("remotes.zig")));
}

test "a removal canceled anywhere is made whole or not at all, packed refs and logs with it" {
    try Canceled.everywhere(removes("origin", 3, &.{}), .{});
}

test "a rename whose refs cannot be moved once the configuration is written keeps every log" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    try pair.ours.exec(io, &.{ "pack-refs", "--all" });
    // The new refs stand by then, and the first of the old logs is gone.
    const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirDeleteFile, .n = 2, .path = .{ .contains = "logs/refs/remotes/origin/" } } }, .fault = .{ .fail = error.AccessDenied }, .times = 1 }};
    const faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
    defer faults.deinit();
    {
        var repo = try pair.open(faults.io());
        defer repo.deinit(faults.io());
        if (remotes.rename(gpa, faults.io(), &repo, .{ .old = "origin", .new = "other" }, .{ .who = who, .hooks = null })) |done| {
            var renamed = done;
            renamed.deinit();
            return error.TestExpectedError;
        } else |_| {}
    }
    try expect.equal(@as(usize, 1), faults.fired().len);
    var repo = try pair.open(io);
    defer repo.deinit(io);
    for ([_][]const u8{ "refs/remotes/other/main", "refs/remotes/other/topic/one" }) |name| {
        var log = try repo.refStore().readLog(gpa, io, name);
        defer log.deinit();
        try std.testing.expect(log.entries.len > 1);
    }
}

test "a remote whose section is not spelled as git writes it is neither renamed nor removed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
        const text = try r.readFile(io, ".git/config");
        defer gpa.free(text);
        const spelled = try std.mem.replaceOwned(u8, gpa, text, "[remote \"origin\"]", "[Remote \"origin\"]");
        defer gpa.free(spelled);
        try std.testing.expect(!std.mem.eql(u8, text, spelled));
        try r.writeFile(io, ".git/config", spelled);
    }
    {
        var repo = try pair.open(io);
        defer repo.deinit(io);
        try expect.failure(error.RemoteNotInConfig, remotes.rename(gpa, io, &repo, .{ .old = "origin", .new = "other" }, .{ .who = who, .hooks = null }));
        try expect.failure(error.RemoteNotInConfig, remotes.remove(gpa, io, &repo, "origin", .{ .hooks = null }));
    }
    try expectSame(&pair, io);
    pair.git.report_failures = false;
    try expect.failure(error.GitFailed, pair.git.exec(io, &.{ "remote", "rename", "origin", "other" }));
    try expectSame(&pair, io);
    try expect.failure(error.GitFailed, pair.git.exec(io, &.{ "remote", "remove", "origin" }));
}

test "a remote whose section does not begin its line is neither renamed nor removed, as git's edits do not find it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_][]const u8{ "\xEF\xBB\xBF", "[x] " }) |lead| {
        errdefer std.debug.print("behind {f}\n", .{std.ascii.hexEscape(lead, .lower)});
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, script);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            const text = try r.readFile(io, ".git/config");
            defer gpa.free(text);
            const start = std.mem.find(u8, text, "[remote \"origin\"]").?;
            const end = std.mem.findPos(u8, text, start, "\n[").? + 1;
            const moved = try std.mem.concat(gpa, u8, &.{ lead, text[start..end], text[0..start], text[end..] });
            defer gpa.free(moved);
            try r.writeFile(io, ".git/config", moved);
            // It is a remote all the same.
            const url = try r.line(io, &.{ "remote", "get-url", "origin" });
            defer gpa.free(url);
            try std.testing.expectEqualStrings(".git/origin.git", url);
        }
        {
            var repo = try pair.open(io);
            defer repo.deinit(io);
            try expect.failure(error.RemoteNotInConfig, remotes.rename(gpa, io, &repo, .{ .old = "origin", .new = "other" }, .{ .who = who, .hooks = null }));
            try expect.failure(error.RemoteNotInConfig, remotes.remove(gpa, io, &repo, "origin", .{ .hooks = null }));
        }
        try expectSame(&pair, io);
        pair.git.report_failures = false;
        try expect.failure(error.GitFailed, pair.git.exec(io, &.{ "remote", "rename", "origin", "other" }));
        try expectSame(&pair, io);
        try expect.failure(error.GitFailed, pair.git.exec(io, &.{ "remote", "remove", "origin" }));
    }
}

/// A git command that another process runs in a repository this one has open,
/// and a change this one then makes.
const Beside = struct {
    /// Run in both copies before ours is opened.
    before: []const []const u8 = &.{},
    other: []const []const u8,
    /// Whether `other` is run as late as just before the lock of `config`
    /// too, where the refs of the remote are locked by then.
    at_lock: bool = true,
    /// What git runs after `other` where the change is made.
    git: []const []const u8 = &.{},
    do: *const fn (gpa: std.mem.Allocator, io: Io, repo: *Repository) anyerror!void,
    err: ?anyerror = null,
};

fn expectBeside(format: testgit.RefFormat, case: Beside, at_lock: bool) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    errdefer std.debug.print("in the {t} ref format, git {s} {s}{s}\n", .{ format, case.other[0], case.other[1], if (at_lock) " just before the lock" else "" });
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, format, script);
    defer pair.deinit();
    try pair.env.put("GIT_COMMITTER_NAME", who.name);
    try pair.env.put("GIT_COMMITTER_EMAIL", who.email);
    if (case.before.len != 0) for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, case.before);
    var repo = try pair.open(io);
    defer repo.deinit(io);

    try pair.git.exec(io, case.other);
    if (case.git.len != 0) try pair.git.exec(io, case.git);
    if (!at_lock) try pair.ours.exec(io, case.other);
    const left_there = try logsOfNoRef(io, &pair.ours);
    defer gpa.free(left_there);
    var beside: WrittenMeanwhile = .init(io, .{ .other = &pair.ours, .args = case.other, .times = @intFromBool(at_lock) });
    const done = case.do(gpa, beside.io(), &repo);
    if (beside.state.failure) |err| return err;
    if (case.err) |want| try expect.failure(want, done) else try done;
    try expect.equal(@as(usize, 0), beside.state.times);
    try expectSameBut(&pair, io, left_there);
}

test "what another process changes before a call puts its change in place counts, and is not written over" {
    const notes = "+refs/notes/*:refs/notes/*";
    const cases = [_]Beside{
        // `main` tracks `up` after, and goes on doing so.
        .{ .other = &.{ "remote", "rename", "origin", "up" }, .at_lock = false, .do = removes("origin", 0, &.{}), .err = error.NoSuchRemote },
        .{ .other = &.{ "remote", "rename", "origin", "up" }, .at_lock = false, .do = renames("origin", "other", 0, &.{}), .err = error.NoSuchRemote },
        .{ .other = &.{ "config", "--rename-section", "remote.origin", "remote.up" }, .do = removes("origin", 0, &.{}), .err = error.NoSuchRemote },
        .{ .other = &.{ "config", "--rename-section", "remote.origin", "remote.up" }, .do = renames("origin", "other", 0, &.{}), .err = error.NoSuchRemote },
        .{ .other = &.{ "remote", "add", "new", "u" }, .do = renames("origin", "new", 0, &.{}), .err = error.RemoteExists },
        .{ .other = &.{ "remote", "add", "new", "u" }, .do = adds("new", "v", .{}), .err = error.RemoteExists },
        .{ .other = &.{ "remote", "add", "new/one", "u" }, .do = adds("new", "v", .{}), .err = error.RemoteNamesOverlap },
        .{ .other = &.{ "remote", "set-url", "origin", "u" }, .do = urls("origin", .{ .replace = .{ .old = ".git/origin.git", .new = "v" } }, .{}), .err = error.NoSuchUrl },
        .{
            .before = &.{ "remote", "set-url", "--add", "origin", "more" },
            .other = &.{ "remote", "set-url", "--delete", "origin", "^\\.git/origin\\.git$" },
            .do = urls("origin", .{ .remove = "more" }, .{}),
            .err = error.LastUrl,
        },
        .{
            .other = &.{ "config", "--add", "remote.origin.fetch", notes },
            .git = &.{ "remote", "rename", "origin", "up" },
            .do = renames("origin", "up", 3, &.{notes}),
        },
        // A branch that comes to track the remote loses it with the others.
        .{
            .other = &.{ "config", "branch.late.remote", "origin" },
            .git = &.{ "remote", "remove", "origin" },
            .do = removes("origin", 3, &.{}),
        },
    };
    for (try testgit.refFormats(std.testing.allocator, std.testing.io)) |format| {
        for (cases) |case| {
            try expectBeside(format, case, false);
            if (case.at_lock) try expectBeside(format, case, true);
        }
    }
}

test "a call that finds the configuration written anew each time it goes to change it changes nothing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    var repo = try pair.open(io);
    defer repo.deinit(io);
    const args = [_][]const u8{ "config", "--add", "fixture.written", "again" };
    const most = 100;
    for ([_]*const fn (std.mem.Allocator, Io, *Repository) anyerror!void{ renames("origin", "other", 0, &.{}), removes("origin", 0, &.{}), adds("new", "u", .{}) }) |do| {
        var beside: WrittenMeanwhile = .init(io, .{ .other = &pair.ours, .args = &args, .times = most });
        try expect.failure(error.ConfigChanged, do(gpa, beside.io(), &repo));
        if (beside.state.failure) |err| return err;
        try std.testing.expect(beside.state.times != 0);
        for (beside.state.times..most) |_| try pair.git.exec(io, &args);
        try expectSame(&pair, io);
    }
}

/// What the setting `name` holds, lent by the configuration.
fn lent(repo: *const Repository, name: []const u8) []const u8 {
    return repo.configuration().get(name).?;
}

fn renamesLent(gpa: std.mem.Allocator, io: Io, repo: *Repository) !void {
    var renamed = try remotes.rename(gpa, io, repo, .{ .old = lent(repo, "names.old"), .new = lent(repo, "names.new") }, .{ .who = who, .hooks = null });
    renamed.deinit();
}

fn removesLent(gpa: std.mem.Allocator, io: Io, repo: *Repository) !void {
    var removed = try remotes.remove(gpa, io, repo, lent(repo, "names.old"), .{ .hooks = null });
    removed.deinit();
}

fn addsLent(gpa: std.mem.Allocator, io: Io, repo: *Repository) !void {
    try remotes.add(gpa, io, repo, .{ .name = lent(repo, "names.new"), .url = lent(repo, "names.url") }, .{ .track = &.{lent(repo, "names.branch")}, .head = .{ .branch = lent(repo, "names.branch"), .who = who, .hooks = null } });
}

fn setsLent(gpa: std.mem.Allocator, io: Io, repo: *Repository) !void {
    try remotes.setUrl(gpa, io, repo, .{ .name = lent(repo, "names.old"), .change = .{ .replace = .{ .old = lent(repo, "remote.origin.url"), .new = lent(repo, "names.url") } } }, .{});
}

test "a call may be given what the configuration lent, which another process then writes" {
    // Long enough that no allocator still has the bytes by chance.
    const long: [6000]u8 = @splat('u');
    const url = "https://example.com/" ++ long;
    const Case = struct { git: []const []const u8, do: *const fn (std.mem.Allocator, Io, *Repository) anyerror!void };
    const settings = .{ .{ "names.old", "origin" }, .{ "names.new", "other" }, .{ "names.branch", "main" }, .{ "names.url", url } };
    for ([_]Case{
        .{ .git = &.{ "remote", "rename", "origin", "other" }, .do = renamesLent },
        .{ .git = &.{ "remote", "remove", "origin" }, .do = removesLent },
        .{ .git = &.{ "remote", "add", "-t", "main", "-m", "main", "other", url }, .do = addsLent },
        .{ .git = &.{ "remote", "set-url", "origin", url }, .do = setsLent },
    }) |case| {
        for ([_]bool{ false, true }) |at_lock| {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            errdefer std.debug.print("git {s} {s}{s}\n", .{ case.git[0], case.git[1], if (at_lock) " just before the lock" else "" });
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, .files, script);
            defer pair.deinit();
            try pair.env.put("GIT_COMMITTER_NAME", who.name);
            try pair.env.put("GIT_COMMITTER_EMAIL", who.email);
            inline for (settings) |setting| {
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "config", setting[0], setting[1] });
            }
            var repo = try pair.open(io);
            defer repo.deinit(io);
            const other = [_][]const u8{ "config", "written.meanwhile", "yes" };
            try pair.git.exec(io, &other);
            try pair.git.exec(io, case.git);
            if (!at_lock) try pair.ours.exec(io, &other);
            var beside: WrittenMeanwhile = .init(io, .{ .other = &pair.ours, .args = &other, .times = @intFromBool(at_lock) });
            try case.do(gpa, beside.io(), &repo);
            if (beside.state.failure) |err| return err;
            try expect.equal(@as(usize, 0), beside.state.times);
            try expectSame(&pair, io);
        }
    }
}

/// A file under `refs/` that holds no ref, or stands under a name none may
/// have.
const DamagedFile = struct { ref: []const u8, holds: []const u8 };

const zeros = "0000000000000000000000000000000000000000\n";

/// `change` is `DamagedRef` in the files format with `file` there, names it, and
/// leaves it and the configuration, refs and logs as they were.
fn expectDamaged(file: DamagedFile, change: enum { rename, remove }) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    errdefer std.debug.print("{t} with {s} holding \"{s}\"\n", .{ change, file.ref, file.holds });
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    const path = try std.mem.concat(gpa, u8, &.{ ".git/", file.ref });
    defer gpa.free(path);
    try pair.ours.writeFile(io, path, file.holds);
    const before = try stateOf(gpa, io, pair.ours.dir);
    defer gpa.free(before);
    {
        var repo = try pair.open(io);
        defer repo.deinit(io);
        var damaged: remotes.Damaged = .{};
        switch (change) {
            .rename => try expect.failure(error.DamagedRef, remotes.rename(gpa, io, &repo, .{ .old = "origin", .new = "up" }, .{ .who = who, .hooks = null, .damaged = &damaged })),
            .remove => try expect.failure(error.DamagedRef, remotes.remove(gpa, io, &repo, "origin", .{ .hooks = null, .damaged = &damaged })),
        }
        try std.testing.expectEqualStrings(file.ref, damaged.name());
    }
    const after = try stateOf(gpa, io, pair.ours.dir);
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
    const held = try pair.ours.readFile(io, path);
    defer gpa.free(held);
    try std.testing.expectEqualStrings(file.holds, held);
}

test "a tracking ref whose file holds no ref keeps its remote from being removed, and is named" {
    for ([_]DamagedFile{
        .{ .ref = "refs/remotes/origin/bad", .holds = "" },
        .{ .ref = "refs/remotes/origin/bad", .holds = "no ref\n" },
        .{ .ref = "refs/remotes/origin/b..d", .holds = "" },
    }) |file| try expectDamaged(file, .remove);
}

test "a damaged tracking ref keeps its remote from being renamed, and is named" {
    for ([_]DamagedFile{
        .{ .ref = "refs/remotes/origin/bad", .holds = "" },
        .{ .ref = "refs/remotes/origin/bad", .holds = "no ref\n" },
        .{ .ref = "refs/remotes/origin/bad", .holds = zeros },
        .{ .ref = "refs/remotes/origin/b..d", .holds = zeros },
    }) |file| try expectDamaged(file, .rename);
}

test "a damaged ref under a new name is there as any other is, and refuses the rename" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    try pair.ours.writeFile(io, ".git/refs/remotes/up/main", "");
    const before = try stateOf(gpa, io, pair.ours.dir);
    defer gpa.free(before);
    {
        var repo = try pair.open(io);
        defer repo.deinit(io);
        try expect.failure(error.RefAlreadyExists, remotes.rename(gpa, io, &repo, .{ .old = "origin", .new = "up" }, .{ .who = who, .hooks = null }));
    }
    const after = try stateOf(gpa, io, pair.ours.dir);
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "a removal takes the damaged tracking refs that git deletes, one of zeros and one of a bad name" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    const damaged = [_][]const u8{ ".git/refs/remotes/origin/bad", ".git/refs/remotes/origin/b..d" };
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
        const tip = try r.line(io, &.{ "rev-parse", "main" });
        defer gpa.free(tip);
        for (damaged, [_][]const u8{ zeros, tip }) |path, holds| try r.writeFile(io, path, holds);
    }
    try pair.git.exec(io, &.{ "remote", "remove", "origin" });
    {
        var repo = try pair.open(io);
        defer repo.deinit(io);
        try removes("origin", 5, &.{})(gpa, io, &repo);
    }
    try expectSame(&pair, io);
    for (damaged) |path| if (try pair.ours.readOptional(io, path)) |held| {
        gpa.free(held);
        return error.TestUnexpectedResult;
    };
}

test "a remote's HEAD that no ref can be named after leaves no remote behind" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for (try testgit.refFormats(gpa, io)) |format| {
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, format, script);
        defer pair.deinit();
        var repo = try pair.open(io);
        defer repo.deinit(io);
        const third: remotes.AddInputs = .{ .name = "third", .url = "u" };
        try expect.failure(error.InvalidRefName, remotes.add(gpa, io, &repo, third, .{ .head = .{ .branch = "a..b", .who = who, .hooks = null } }));
        try expectSame(&pair, io);
        try remotes.add(gpa, io, &repo, third, .{ .head = .{ .branch = "main", .who = who, .hooks = null } });
    }
}

test "set-url counts and changes the URLs of the repository's own file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.exec(io, &.{ "remote", "add", "o", "own" });
    try git.writeFile(io, ".git/more", "[remote \"o\"]\n\turl = included\n");
    try git.exec(io, &.{ "config", "include.path", "more" });
    try git.writeFile(io, "person", "[remote \"o\"]\n\turl = theirs\n");
    var repo = try Repository.open(gpa, io, git.dir, .{ .user_config = .{ .global = .{ .dir = .of(git.dir), .sub_path = "person" } } });
    defer repo.deinit(io);
    const before = try git.readFile(io, ".git/config");
    defer gpa.free(before);
    for ([_][]const u8{ "included", "theirs" }) |url| {
        try expect.failure(error.RemoteNotInConfig, remotes.setUrl(gpa, io, &repo, .{ .name = "o", .change = .{ .remove = url } }, .{}));
        try expect.failure(error.RemoteNotInConfig, remotes.setUrl(gpa, io, &repo, .{ .name = "o", .change = .{ .replace = .{ .old = url, .new = "x" } } }, .{}));
    }
    try expect.failure(error.NoSuchUrl, remotes.setUrl(gpa, io, &repo, .{ .name = "o", .change = .{ .remove = "none" } }, .{}));
    git.report_failures = false;
    try expect.failure(error.GitFailed, git.exec(io, &.{ "remote", "set-url", "--delete", "o", "included" }));
    const kept = try git.readFile(io, ".git/config");
    defer gpa.free(kept);
    try std.testing.expectEqualStrings(before, kept);
    // One of its own beside the others': that one is set.
    try remotes.setUrl(gpa, io, &repo, .{ .name = "o", .change = .{ .set = "new" } }, .{});
    const ours = try git.readFile(io, ".git/config");
    defer gpa.free(ours);
    try git.writeFile(io, ".git/config", before);
    try git.exec(io, &.{ "-c", "remote.o.url=theirs", "remote", "set-url", "o", "new" });
    const theirs = try git.readFile(io, ".git/config");
    defer gpa.free(theirs);
    try std.testing.expectEqualStrings(theirs, ours);
}
