//! Making a commit the way `git commit` does: its hooks in git's order, the
//! message cleaned as git cleans it, the tree from the index, and the branch
//! moved with its log.
//!
//! `Repository.writeCommit` is `git commit-tree`: it writes an object and
//! nothing else, and git runs no hook for it. This is the porcelain on top.
//! The order is git's own. `pre-commit` runs first, before anything is
//! written, and may change the index, so the index is read again after it
//! and its tree written. The message goes into `COMMIT_EDITMSG`, where
//! `prepare-commit-msg` and then `commit-msg` may rewrite it, and what is in
//! the file afterwards is the message. Then the commit is written and
//! `HEAD` moves — the branch it names, under its lock, with a log line there
//! and on `HEAD`. What a squashed merge left waiting for the commit goes,
//! rerere records how its conflicts were resolved, and `post-commit` runs
//! last, when nothing it does can undo the commit.
//!
//! No editor is ever started: the caller supplies the message, which is
//! what `git commit -m` does, and the hooks are told so with
//! `GIT_EDITOR=:`. A merge, a cherry-pick or a revert in progress is a named
//! refusal rather than a commit that quietly drops the other parent.

const Self = @This();

// The modules relic's API puts under this one, as `relic.commit.<name>`.
const message = @import("../object/message.zig");
const trailer = @import("../object/trailer.zig");

const signing = @import("../object/signing.zig");
const commit_hooks = @import("commit_hooks.zig");
const notes = @import("notes.zig");
const stash = @import("stash.zig");
const rerere = @import("../merge/rerere.zig");
const filter = @import("../checkout/filter.zig");
const program = @import("../process.zig").program;

const std = @import("std");
const expect = @import("shakedown").expect;
const seam = @import("input.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const refs_mod = @import("../refs/refs.zig");
const rev_walk = @import("../walk/walk.zig");
const repo_mod = @import("../repo/repo.zig");
const config_mod = @import("../config/config.zig");
const worktree = @import("../checkout/checkout.zig");
const index_mod = @import("../index/index.zig");
const hooks = @import("../hooks.zig");
const fs = @import("../fs/fs.zig");

const Oid = hash.Oid;
const Repository = repo_mod.Repository;

/// Errors from committing.
pub const Error = error{
    /// A repository with no working tree has no index to commit.
    BareRepository,
    /// The index holds a conflict, which no tree can record.
    UnmergedIndex,
    /// The tree is the one the commit would sit on -- for an amend, the
    /// tree under the commit it replaces -- or the empty tree of a first
    /// commit, and `allow_empty` was not asked for. A merge is not asked.
    NothingToCommit,
    /// The message says nothing once cleaned -- it is empty, or nothing but
    /// sign-offs -- and `allow_empty_message` was not asked for.
    EmptyMessage,
    /// `amend` on a branch with no commit yet.
    NothingToAmend,
    /// `MERGE_HEAD`, `CHERRY_PICK_HEAD` or `REVERT_HEAD` is present, and a
    /// commit made here would not record what that operation needs.
    OperationInProgress,
    /// `commit.cleanup` names no mode git knows.
    InvalidCleanupMode,
    /// `core.commentChar` or `core.commentString` is one git dies on: no
    /// value, empty, or holding a line break.
    InvalidCommentString,
    /// `core.commentChar` is `auto` and every candidate begins a line of
    /// the message.
    NoCommentCharacter,
    /// A `--trailer` that is empty, or has no key before its separator.
    InvalidTrailer,
    /// The message is the template's, unedited but for blank lines and
    /// sign-offs: git's "you did not edit the message".
    TemplateUntouched,
} || trailer.Error || hooks.Error || commit_hooks.Error || repo_mod.WriteError || refs_mod.TransactionError || worktree.Error ||
    index_mod.ReadError || Io.Dir.RealPathError || fs.CommitError || fs.LockError || notes.Error ||
    stash.Error || rerere.Error || error{NameTooLong};

/// How a commit is made.
pub const Options = struct {
    /// The hooks to run, or `null` to run none.
    hooks: ?*hooks.Runner = null,
    /// `false` skips `pre-commit` and `commit-msg`, as `--no-verify` does.
    /// `prepare-commit-msg` still runs, as it does in git.
    verify: bool = true,
    /// Replace the commit `HEAD` points at rather than add one after it.
    amend: bool = false,
    /// Commit a tree that is the same as the parent's, or an empty first
    /// one: without it, `error.NothingToCommit`, an amend that undoes all
    /// its commit did among them.
    allow_empty: bool = false,
    /// Commit a message that is empty once cleaned.
    allow_empty_message: bool = false,
    /// How the message is cleaned. `null` asks `commit.cleanup`, whose
    /// default, with no editor, is `whitespace`.
    cleanup: ?message.Cleanup = null,
    /// `false` skips `post-rewrite` after an amend.
    post_rewrite: bool = true,
    /// Whether and how to sign it. By default `commit.gpgSign` decides,
    /// and signing needs the caller's `Programs`.
    signing: signing.Request = .{ .programs = null },
    /// Caller-owned output for a refused write or failed signing program.
    diagnostics: ?*repo_mod.Diagnostic = null,
    /// `--trailer`: each `<key>`, `<key>=<value>` or `<key>:<value>` added
    /// to the message as `git interpret-trailers` adds it, before
    /// `prepare-commit-msg` runs, with the repository's `trailer.*` rules.
    trailers: []const []const u8 = &.{},
    /// What runs a `trailer.<name>.command` or `.cmd` those rules name.
    trailer_commands: ?trailer.Commands = null,
    /// The template the message was edited from, when it was: `commit.template`
    /// (`template` reads it) or git's `-t`. A message that is the template
    /// unedited is `error.TemplateUntouched`. git drops the template when a
    /// message is given with `-m`, which is what leaving this `null` is.
    template: ?[]const u8 = null,
    /// The filter drivers and the permission to run their programs, for
    /// bringing back a `MERGE_AUTOSTASH` a squashed merge left.
    filters: ?*const filter.Drivers,
    programs: ?program.Programs,
};

/// Who, when, and what to say. The times are the caller's, because nothing
/// in this package reads a clock.
pub const Request = struct {
    author: object.Signature,
    committer: object.Signature,
    message: []const u8,
};

/// What a commit made.
pub const Outcome = struct {
    commit: Oid,
    tree: Oid,
    /// The commit it replaced or followed, or `null` for the first.
    previous: ?Oid,
    /// How `post-commit` went. It cannot undo the commit; its status is
    /// the caller's to report.
    post_commit: hooks.Ran = .{},
    /// What became of `MERGE_AUTOSTASH`, which git's `merge --squash`
    /// leaves for the commit to bring back.
    restored: ?stash.Restored = null,
};

/// `git commit -m <message>`: run the hooks, write the tree the index
/// describes and a commit of it, and move the branch `HEAD` is on.
pub fn commit(io: Io, repo: *Repository, request: Request, options: Options) Self.Error!Outcome {
    diagnostic.reset(options.diagnostics);
    const gpa = repo.allocator();
    if (repo.workDirectory() == null) return error.BareRepository;
    // Through the ref store: a reftable repository keeps the pick's and
    // the revert's refs in its tables, where no file says they are there.
    if ((try repo.refStore().special().exists(io, .merge_head)) or
        (try repo.refStore().root().exists(gpa, io, .cherry_pick_head)) or
        (try repo.refStore().root().exists(gpa, io, .revert_head))) return error.OperationInProgress;
    const cleanup = options.cleanup orelse try message.commitCleanup(repo.configuration());

    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    const current: ?Oid = if (try repo.refStore().resolve(arena, io, "HEAD")) |r| r.oid else null;
    if (options.amend and current == null) return error.NothingToAmend;

    // The files named as git names them to a hook: `.git/index` and
    // `.git/COMMIT_EDITMSG` from the top of the working tree.
    const names = try commit_hooks.Hooks.init(arena, io, repo, .{ .runner = options.hooks, .verify = options.verify });
    const message_path = try names.path(arena, "COMMIT_EDITMSG");
    const env = try names.env(arena, request.author);

    try names.preCommit(arena, io, repo, .{ .author = request.author });

    const prepared = try prepareMessage(arena, io, repo, request.message, cleanup, options);
    const comment = prepared.comment;
    const first_message = prepared.message;
    try repo.gitDirectory().writeFile(io, .{ .sub_path = "COMMIT_EDITMSG", .data = first_message });

    // `pre-commit` may have staged something, so the index is read now and
    // not before.
    var locked_index = try commit_hooks.stagedIndex(io, repo, null);
    defer locked_index.deinit(io);
    const index = &locked_index.index;
    const tree = try worktree.writeTree(gpa, io, index, repo.objectDatabase());

    const place = try placeOf(arena, io, repo, current, options.amend);
    if (!options.allow_empty and try place.holds(io, repo, tree)) return error.NothingToCommit;
    // The cache tree now names every directory, and the index keeps it. The
    // lock goes with it: a message hook may run a git command that writes
    // the index.
    try locked_index.commit(io);

    if (options.hooks) |runner| {
        _ = try runner.prepareCommitMsg(io, env, message_path, .{ .source = .message, .commit = null });
        if (options.verify) _ = try runner.commitMsg(io, env, message_path);
    }

    const edited = try seam.file(io, repo.gitDirectory(), "COMMIT_EDITMSG", arena, .message);
    const cleaned = try clean(arena, edited, cleanup, comment);
    try validateMessage(arena, cleaned, cleanup, comment, options);

    const new = try repo.writeCommit(io, .{
        .tree = tree,
        .parents = place.parents,
        .author = request.author,
        .committer = request.committer,
        .message = cleaned,
        .extra = place.carried,
        .signing = options.signing,
    }, .{ .diagnostics = options.diagnostics });

    const action = if (current == null)
        "commit (initial)"
    else if (options.amend)
        "commit (amend)"
    else
        "commit";
    const subject_end = std.mem.findScalar(u8, cleaned, '\n') orelse cleaned.len;
    const log_message = try arena.print("{s}: {s}", .{ action, cleaned[0..subject_end] });
    const policy = repo.reflogPolicy();
    {
        var tx = repo.beginRefs();
        defer tx.deinit(io);
        tx.hooks = options.hooks;
        // Through `HEAD`, as git moves it: the branch `HEAD` names moves,
        // or `HEAD` itself when it is detached, and both logs say so.
        try tx.update("HEAD", .{ .direct = new }, if (current) |c| .{ .matches = c } else .must_not_exist);
        try tx.commit(io, .{ .who = request.committer, .message = log_message, .policy = policy });
    }

    try rerere.afterCommit(gpa, io, repo);

    var outcome: Outcome = .{ .commit = new, .tree = tree, .previous = current };
    if (options.hooks) |runner| outcome.post_commit = try runner.postCommit(io, env);
    if (options.amend and options.post_rewrite) try postRewrite(io, repo, options.hooks, .{ .old = current.?, .new = new }, request.committer);
    const restoring: stash.RestoreOptions = .{ .who = request.committer, .hooks = options.hooks, .filters = options.filters, .programs = options.programs };
    outcome.restored = try stash.restoreAutostash(io, repo, .{ .ref = .merge_autostash }, restoring);
    return outcome;
}

/// Where a commit goes.
const Place = struct {
    /// What it sits on.
    parents: []const Oid = &.{},
    /// The headers an amend carries over.
    carried: []const object.ExtraHeader = &.{},

    /// Whether `tree` is what is there already, which leaves nothing to
    /// commit: the parent's tree, or the empty tree under a first commit. A
    /// merge records its parents, whatever its tree.
    fn holds(place: Place, io: Io, repo: *Repository, tree: Oid) Error!bool {
        if (place.parents.len > 1) return false;
        const under = if (place.parents.len == 1) try repo.commitTree(io, place.parents[0]) else repo.objectFormat().emptyTree();
        return tree.eql(under);
    }
};

/// Where a commit made at `current` goes: after it, or, an amend, in its
/// place, on the parents it has here -- none where a shallow repository
/// ends, as git has it.
fn placeOf(arena: Allocator, io: Io, repo: *Repository, current: ?Oid, amend: bool) Error!Place {
    const tip = current orelse return .{};
    if (!amend) {
        // Read whatever `allow_empty` says: git dies where `HEAD` names no
        // commit it can read, rather than put one on top of it.
        _ = try repo.commitTree(io, tip);
        return .{ .parents = try arena.dupe(Oid, &.{tip}) };
    }
    const found = try repo.objectDatabase().read(io, tip);
    defer repo.objectDatabase().allocator().free(found.bytes);
    if (found.type != .commit) return error.UnexpectedObjectType;
    const parsed = try object.Commit.parse(arena, repo.objectFormat(), try arena.dupe(u8, found.bytes));
    // An amend keeps the old commit's extra headers but not its signature,
    // which signed different bytes.
    var kept: std.ArrayList(object.ExtraHeader) = .empty;
    for (parsed.extra) |h| {
        if (std.mem.eql(u8, h.name, "gpgsig") or std.mem.eql(u8, h.name, "gpgsig-sha256")) continue;
        try kept.append(arena, h);
    }
    return .{ .parents = rev_walk.parentsOf(repo.objectDatabase(), tip, parsed.parents), .carried = kept.items };
}

/// git's `commit_post_rewrite` after an amend: the amended commit's notes
/// follow it as `notes.rewrite.amend` says, then `post-rewrite` is told.
fn postRewrite(io: Io, repo: *Repository, runner: ?*hooks.Runner, rewrite: hooks.Runner.Rewrite, who: object.Signature) Error!void {
    try notes.copyForRewrite(repo.allocator(), io, repo, &.{rewrite}, .{ .command = .amend, .who = who });
    if (runner) |h| _ = try h.postRewrite(io, .amend, &.{rewrite});
}

fn validateMessage(arena: Allocator, cleaned: []const u8, cleanup: message.Cleanup, comment: []const u8, options: Options) Error!void {
    if (!options.allow_empty_message and commit_hooks.saysNothing(cleaned, cleanup)) return error.EmptyMessage;
    if (!options.allow_empty_message) {
        if (options.template) |text| {
            if (try templateUntouched(arena, cleaned, text, cleanup, comment)) return error.TemplateUntouched;
        }
    }
}

/// git's `prepare_to_commit`: the message as given, its whitespace cleaned
/// unless it is kept verbatim, which is what an `auto` comment character is
/// chosen against, and then the trailers asked for.
fn prepareMessage(arena: Allocator, io: Io, repo: *Repository, input: []const u8, cleanup: message.Cleanup, options: Options) Error!struct { comment: []const u8, message: []const u8 } {
    const given = try clean(arena, input, if (cleanup == .verbatim) .verbatim else .whitespace, "");
    const comment = try (try message.Comment.read(repo.configuration())).forMessage(given);
    var first_message = given;
    if (options.trailers.len != 0) {
        // git's `validate_trailer_args`, then `amend_file_with_trailers`
        const settings = try message.trailerSettings(arena, repo.configuration());
        const cl_separators = try std.mem.concat(arena, u8, &.{ "=", settings.separators });
        for (options.trailers) |text| {
            if (text.len == 0) return error.InvalidTrailer;
            if (trailer.findSeparator(text, cl_separators)) |at| if (at == 0) return error.InvalidTrailer;
        }
        first_message = try trailer.amend(arena, io, first_message, .{ .settings = settings, .commands = options.trailer_commands, .trailers = options.trailers });
    }
    return .{ .comment = comment, .message = first_message };
}

/// What `commit.template` holds: the text git starts a message from when
/// none is given, `null` when it is not set, cannot be read or is empty.
/// It is a path setting (`Config.getPath`): one that is not absolute is
/// found from where git runs `commit`, the top of the working tree, and
/// `~/` is the home the repository was opened with. The text is `gpa`'s.
pub fn template(gpa: Allocator, io: Io, repo: *Repository) config_mod.PathSettingError!?[]u8 {
    const path = (try repo.configuration().getPath(gpa, io, repo.topDirectory(), "commit.template")) orelse return null;
    defer gpa.free(path);
    const text = seam.file(io, repo.topDirectory(), path, gpa, .message) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
    if (text.len == 0) {
        gpa.free(text);
        return null;
    }
    return text;
}

/// git's `template_untouched`: whether `text`, a cleaned message, is the template
/// cleaned the same way and nothing more than blank lines and
/// `Signed-off-by:` lines.
pub fn templateUntouched(arena: Allocator, text: []const u8, template_text: []const u8, cleanup: message.Cleanup, comment: []const u8) Allocator.Error!bool {
    if (cleanup == .verbatim and text.len != 0) return false;
    const cleaned = try message.stripSpace(arena, template_text, if (cleanup == .strip) comment else null);
    const start = if (std.mem.startsWith(u8, text, cleaned)) cleaned.len else 0;
    return commit_hooks.saysNothing(text[start..], .whitespace);
}

fn clean(arena: Allocator, text: []const u8, cleanup: message.Cleanup, comment: []const u8) Allocator.Error![]const u8 {
    return switch (cleanup) {
        .verbatim => text,
        .whitespace => message.stripSpace(arena, text, null),
        .scissors => message.cleanup(arena, text, .scissors, comment),
        .strip => message.stripSpace(arena, text, comment),
    };
}

//=========================================================================
// Tests
//=========================================================================

const testing = std.testing;
const testgit = @import("../testing/git.zig");
const diagnostic = @import("../report.zig").diagnostic;

test "a message is cleaned the way git's stripspace cleans it" {
    const gpa = testing.allocator;
    const cases = [_]struct { in: []const u8, comment: ?[]const u8, out: []const u8 }{
        .{ .in = "subject", .comment = null, .out = "subject\n" },
        .{ .in = "\n\n  \nsubject  \n\n\n\nbody\t\n\n", .comment = null, .out = "subject\n\nbody\n" },
        .{ .in = "# note\nsubject\n#more\n\nbody\n", .comment = "#", .out = "subject\n\nbody\n" },
        .{ .in = " \n\t\n", .comment = null, .out = "" },
        .{ .in = "a\r\nb\r\n", .comment = null, .out = "a\nb\n" },
    };
    for (cases) |case| {
        const got = try message.stripSpace(gpa, case.in, case.comment);
        defer gpa.free(got);
        try testing.expectEqualStrings(case.out, got);
    }
}

/// A twin pair: one repository git commits in and one relic commits in,
/// with the same hooks, the same files and the same fixed dates, so their
/// commits can be compared byte for byte.
const Twin = struct {
    git: testgit.Repo,
    relic: testgit.Repo,
    environ: std.process.Environ.Map,

    const when: i64 = 1_700_000_000;
    const who: object.Signature = .{ .name = "Fixture", .email = "fixture@example.com", .when_secs = when, .offset_minutes = 0 };

    fn init(gpa: Allocator, io: Io) !Twin {
        var git = try testgit.Repo.init(gpa, io, &.{});
        errdefer git.deinit();
        var relic = try testgit.Repo.init(gpa, io, &.{});
        errdefer relic.deinit();
        var environ = try testgit.programEnviron(gpa);
        errdefer environ.deinit();
        try environ.put("GIT_AUTHOR_DATE", "@1700000000 +0000");
        try environ.put("GIT_COMMITTER_DATE", "@1700000000 +0000");
        return .{ .git = git, .relic = relic, .environ = environ };
    }

    fn deinit(t: *Twin) void {
        t.environ.deinit();
        t.git.deinit();
        t.relic.deinit();
        t.* = undefined;
    }

    fn bind(t: *Twin) void {
        t.git.environ = &t.environ;
        t.relic.environ = &t.environ;
    }

    /// Put the same native hook in both repositories.
    fn fixtureHook(t: *Twin, io: Io, name: []const u8, action: []const u8, data: []const u8) !void {
        var path_buf: [96]u8 = undefined;
        const path = try std.mem.print(&path_buf, ".git/hooks/{s}", .{name});
        inline for (.{ &t.git, &t.relic }) |r| try testgit.fixtureHook(r.gpa, io, r.dir, path, action, data);
    }

    fn both(t: *Twin, io: Io, args: []const []const u8) !void {
        try t.git.exec(io, args);
        try t.relic.exec(io, args);
    }

    fn write(t: *Twin, io: Io, path: []const u8, bytes: []const u8) !void {
        try t.git.writeFile(io, path, bytes);
        try t.relic.writeFile(io, path, bytes);
    }

    /// `git commit` in the one, with its hooks.
    fn gitCommit(t: *Twin, io: Io, extra: []const []const u8) !void {
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(t.git.gpa);
        try args.appendSlice(t.git.gpa, &.{ "-c", "core.hooksPath=.git/hooks", "commit", "-q" });
        try args.appendSlice(t.git.gpa, extra);
        try t.git.exec(io, args.items);
    }

    fn relicCommit(t: *Twin, gpa: Allocator, io: Io, text: []const u8, options: Options) !Outcome {
        var repo = try Repository.open(gpa, io, t.relic.dir, .{});
        defer repo.deinit(io);
        var runner = try repo.hookRunner(io, .{ .environ = &t.environ }, .{ .output = .ignore });
        defer runner.deinit();
        var opts = options;
        opts.hooks = &runner;
        return commit(io, &repo, .{ .author = who, .committer = who, .message = text }, opts);
    }

    fn expectSame(t: *Twin, io: Io, args: []const []const u8) !void {
        const a = try t.git.run(io, args);
        defer t.git.gpa.free(a);
        const b = try t.relic.run(io, args);
        defer t.relic.gpa.free(b);
        try testing.expectEqualStrings(a, b);
    }
};

test "a commit runs git's hooks in git's order with what git gives them, and writes git's commit" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twin = try Twin.init(gpa, io);
    defer twin.deinit();
    twin.bind();

    for ([_][]const u8{ "pre-commit", "prepare-commit-msg", "commit-msg", "post-commit" }) |name| {
        try twin.fixtureHook(io, name, "commit_record", "");
    }
    // A commit-msg hook that rewrites the message, as a sign-off hook does.
    try twin.fixtureHook(io, "commit-msg", "commit_record", "signoff");
    // A pre-commit hook that stages a file, which the commit must include.
    try twin.fixtureHook(io, "pre-commit", "commit_record", "stage");

    try twin.write(io, "a.txt", "a\n");
    try twin.both(io, &.{ "add", "a.txt" });

    try twin.gitCommit(io, &.{ "-m", "  first\n\n\ncommit  \n" });
    const made = try twin.relicCommit(gpa, io, "  first\n\n\ncommit  \n", .{ .filters = null, .programs = null });
    try testing.expect(made.previous == null);

    try twin.write(io, "a.txt", "b\n");
    try twin.both(io, &.{ "add", "a.txt" });
    try twin.gitCommit(io, &.{ "-m", "second" });
    _ = try twin.relicCommit(gpa, io, "second", .{ .filters = null, .programs = null });

    // The same commits, byte for byte, the same logs, and the same record of
    // which hook ran with what.
    try twin.expectSame(io, &.{ "cat-file", "commit", "HEAD" });
    try twin.expectSame(io, &.{ "cat-file", "commit", "HEAD~1" });
    try twin.expectSame(io, &.{ "reflog", "show", "--format=%H %gs", "refs/heads/main" });
    try twin.expectSame(io, &.{ "reflog", "show", "--format=%H %gs", "HEAD" });
    try twin.expectSame(io, &.{ "status", "--porcelain" });
    const a = try twin.git.readFile(io, ".git/hook.log");
    defer gpa.free(a);
    const b = try twin.relic.readFile(io, ".git/hook.log");
    defer gpa.free(b);
    try testing.expectEqualStrings(a, b);
    try testing.expect(std.mem.find(u8, a, "prepare-commit-msg 2 [COMMIT_EDITMSG] message top index editor=:") != null);
}

test "a refusing pre-commit or commit-msg hook writes nothing, and --no-verify skips both" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twin = try Twin.init(gpa, io);
    defer twin.deinit();
    twin.bind();
    try twin.write(io, "a.txt", "a\n");
    try twin.both(io, &.{ "add", "a.txt" });

    try twin.fixtureHook(io, "pre-commit", "status", "1\n");
    var repo = try Repository.open(gpa, io, twin.relic.dir, .{});
    defer repo.deinit(io);
    var runner = try repo.hookRunner(io, .{ .environ = &twin.environ }, .{ .output = .ignore });
    defer runner.deinit();
    const request: Request = .{ .author = Twin.who, .committer = Twin.who, .message = "a\n" };
    try expect.failure(error.HookRejected, commit(io, &repo, request, .{ .hooks = &runner, .filters = null, .programs = null }));
    try testing.expectEqualStrings("pre-commit", runner.failure.event());
    try testing.expect((try repo.head(io)) == null);

    try twin.fixtureHook(io, "pre-commit", "status", "0\n");
    try twin.fixtureHook(io, "commit-msg", "status", "5\n");
    try expect.failure(error.HookRejected, commit(io, &repo, request, .{ .hooks = &runner, .filters = null, .programs = null }));
    try expect.equal(@as(?u32, 5), runner.failure.status());
    try testing.expect((try repo.head(io)) == null);

    try twin.fixtureHook(io, "pre-commit", "status", "1\n");
    const made = try commit(io, &repo, request, .{ .hooks = &runner, .verify = false, .filters = null, .programs = null });
    const moved = (try repo.head(io)).?;
    defer gpa.free(moved.name);
    try testing.expect(moved.oid.eql(made.commit));
}

test "a prepare-commit-msg or commit-msg hook may stage: the file stays staged and is not in the commit" {
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_][]const u8{ "prepare-commit-msg", "commit-msg" }) |name| {
        errdefer std.debug.print("{s}\n", .{name});
        var twin = try Twin.init(gpa, io);
        defer twin.deinit();
        twin.bind();
        try twin.fixtureHook(io, name, "commit_record", "stage");
        try twin.write(io, "a.txt", "a\n");
        try twin.both(io, &.{ "add", "a.txt" });
        try twin.gitCommit(io, &.{ "-m", "one" });
        _ = try twin.relicCommit(gpa, io, "one", .{ .filters = null, .programs = null });
        try twin.expectSame(io, &.{ "cat-file", "commit", "HEAD" });
        try twin.expectSame(io, &.{ "ls-files", "--stage" });
        const status = try twin.relic.line(io, &.{ "status", "--porcelain" });
        defer gpa.free(status);
        try testing.expectEqualStrings("A  gen.txt", status);
        try twin.expectSame(io, &.{ "status", "--porcelain" });
    }
}

test "an amend replaces the commit, keeps its parents, and tells post-rewrite" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twin = try Twin.init(gpa, io);
    defer twin.deinit();
    twin.bind();
    try twin.fixtureHook(io, "post-rewrite", "rewrite_log", "");
    try twin.write(io, "a.txt", "a\n");
    try twin.both(io, &.{ "add", "a.txt" });
    try twin.both(io, &.{ "commit", "-q", "-m", "one" });
    try twin.write(io, "b.txt", "b\n");
    try twin.both(io, &.{ "add", "b.txt" });
    try twin.both(io, &.{ "commit", "-q", "-m", "two" });
    try twin.write(io, "c.txt", "c\n");
    try twin.both(io, &.{ "add", "c.txt" });

    try twin.gitCommit(io, &.{ "--amend", "-m", "two, amended" });
    const made = try twin.relicCommit(gpa, io, "two, amended", .{ .amend = true, .filters = null, .programs = null });
    try testing.expect(made.previous != null);

    try twin.expectSame(io, &.{ "cat-file", "commit", "HEAD" });
    try twin.expectSame(io, &.{ "reflog", "show", "--format=%H %gs", "HEAD" });
    const a = try twin.git.readFile(io, ".git/rewrite.log");
    defer gpa.free(a);
    const b = try twin.relic.readFile(io, ".git/rewrite.log");
    defer gpa.free(b);
    try testing.expectEqualStrings(a, b);
}

test "a message that keeps its comments is one, and one of nothing but sign-offs is not, as git commit has it" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Case = struct { msg: []const u8, cleanup: message.Cleanup = .whitespace, says: bool };
    for ([_]Case{
        .{ .msg = "#42 fix\n", .says = true },
        .{ .msg = "# a line\n# another\n", .says = true },
        .{ .msg = "#42 fix\n", .cleanup = .strip, .says = false },
        .{ .msg = "Signed-off-by: Fixture <fixture@example.com>\n", .says = false },
        .{ .msg = "\nSigned-off-by: A <a@example.com>\n\nSigned-off-by: B <b@example.com>\n", .cleanup = .strip, .says = false },
        .{ .msg = "Signed-off-by: A <a@example.com>\nand more\n", .says = true },
        .{ .msg = "Signed-off-by: A <a@example.com>\n", .cleanup = .verbatim, .says = true },
        .{ .msg = " \n", .cleanup = .verbatim, .says = true },
    }) |case| {
        errdefer std.debug.print("{t}: {s}\n", .{ case.cleanup, case.msg });
        var twin = try Twin.init(gpa, io);
        defer twin.deinit();
        twin.bind();
        const mode = try gpa.print("--cleanup={t}", .{case.cleanup});
        defer gpa.free(mode);
        const args = [_][]const u8{ "--allow-empty", mode, "-m", case.msg };
        const options: Options = .{ .allow_empty = true, .cleanup = case.cleanup, .filters = null, .programs = null };
        if (case.says) {
            try twin.gitCommit(io, &args);
            _ = try twin.relicCommit(gpa, io, case.msg, options);
            try twin.expectSame(io, &.{ "cat-file", "commit", "HEAD" });
        } else {
            twin.git.report_failures = false;
            try expect.failure(error.GitFailed, twin.gitCommit(io, &args));
            try expect.failure(error.EmptyMessage, twin.relicCommit(gpa, io, case.msg, options));
        }
    }
}

test "an amend that leaves nothing to commit is refused unless asked for, a merge's never, as git commit --amend refuses it" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Case = struct { name: []const u8, steps: []const []const []const u8, refused: bool = true };
    const one: []const []const u8 = &.{ "commit", "-q", "-m", "one" };
    const cases = [_]Case{
        .{ .name = "back to the parent's tree", .steps = &.{ one, &.{ "add", "b.txt" }, &.{ "commit", "-q", "-m", "two" }, &.{ "rm", "-q", "--cached", "b.txt" } } },
        .{ .name = "a first commit emptied", .steps = &.{ one, &.{ "rm", "-q", "--cached", "a.txt" } } },
        .{ .name = "an empty commit's message", .steps = &.{ one, &.{ "commit", "-q", "--allow-empty", "-m", "empty" } } },
        .{ .name = "a first commit kept", .steps = &.{one}, .refused = false },
        .{ .name = "a merge that changes nothing", .refused = false, .steps = &.{
            one,
            &.{ "checkout", "-q", "-b", "topic" },
            &.{ "commit", "-q", "--allow-empty", "-m", "topic" },
            &.{ "checkout", "-q", "main" },
            &.{ "merge", "-q", "--no-ff", "-m", "merge", "topic" },
        } },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.name});
        var twin = try Twin.init(gpa, io);
        defer twin.deinit();
        twin.bind();
        try twin.write(io, "a.txt", "a\n");
        try twin.write(io, "b.txt", "b\n");
        try twin.both(io, &.{ "add", "a.txt" });
        for (case.steps) |step| try twin.both(io, step);

        twin.git.report_failures = false;
        if (case.refused) {
            try expect.failure(error.GitFailed, twin.gitCommit(io, &.{ "--amend", "-m", "again" }));
            try expect.failure(error.NothingToCommit, twin.relicCommit(gpa, io, "again", .{ .amend = true, .filters = null, .programs = null }));
            try twin.expectSame(io, &.{ "rev-parse", "HEAD" });
        }
        const allowed: []const []const u8 = if (case.refused) &.{ "--amend", "--allow-empty", "-m", "again" } else &.{ "--amend", "-m", "again" };
        try twin.gitCommit(io, allowed);
        _ = try twin.relicCommit(gpa, io, "again", .{ .amend = true, .allow_empty = case.refused, .filters = null, .programs = null });
        try twin.expectSame(io, &.{ "cat-file", "commit", "HEAD" });
        try twin.expectSame(io, &.{ "status", "--porcelain" });
    }
}

test "an amend of the commit a shallow repository ends at has no parent, as git's has none" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twin = try Twin.init(gpa, io);
    defer twin.deinit();
    twin.bind();
    for ([_][]const u8{ "one\n", "two\n" }) |text| {
        try twin.write(io, "a.txt", text);
        try twin.both(io, &.{ "add", "a.txt" });
        try twin.both(io, &.{ "commit", "-q", "-m", "m" });
    }
    const tip = try twin.git.run(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(tip);
    try twin.write(io, ".git/shallow", tip);
    try twin.gitCommit(io, &.{ "--amend", "-m", "again" });
    _ = try twin.relicCommit(gpa, io, "again", .{ .amend = true, .filters = null, .programs = null });
    try twin.expectSame(io, &.{ "cat-file", "commit", "HEAD" });
}

test "an unchanged tree, an empty message and a merge in progress are refused by name" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture = try testgit.Repo.init(gpa, io, &.{});
    defer fixture.deinit();
    try fixture.writeFile(io, "a.txt", "a\n");
    try fixture.exec(io, &.{ "add", "a.txt" });
    try fixture.exec(io, &.{ "commit", "-q", "-m", "one" });

    var repo = try Repository.open(gpa, io, fixture.dir, .{});
    defer repo.deinit(io);
    const who = Twin.who;
    try expect.failure(error.NothingToCommit, commit(io, &repo, .{ .author = who, .committer = who, .message = "again" }, .{ .filters = null, .programs = null }));
    try expect.failure(error.EmptyMessage, commit(io, &repo, .{ .author = who, .committer = who, .message = " \n\n" }, .{ .allow_empty = true, .filters = null, .programs = null }));
    const made = try commit(io, &repo, .{ .author = who, .committer = who, .message = "empty on purpose" }, .{ .allow_empty = true, .filters = null, .programs = null });
    try testing.expect(made.previous != null);

    // A branch that names no commit takes none on top of it.
    const blob = try fixture.run(io, &.{ "rev-parse", "HEAD:a.txt" });
    defer gpa.free(blob);
    try fixture.writeFile(io, ".git/refs/heads/main", blob);
    try expect.failure(error.UnexpectedObjectType, commit(io, &repo, .{ .author = who, .committer = who, .message = "m" }, .{ .allow_empty = true, .filters = null, .programs = null }));

    try fixture.writeFile(io, ".git/MERGE_HEAD", "0000000000000000000000000000000000000000\n");
    try expect.failure(error.OperationInProgress, commit(io, &repo, .{ .author = who, .committer = who, .message = "m" }, .{ .allow_empty = true, .filters = null, .programs = null }));
}

test "the comment string is whichever of core.commentChar and core.commentString was set last, and auto chooses against the message, as git commit does" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Case = struct { config: []const [2][]const u8, msg: []const u8 };
    const cases = [_]Case{
        .{ .config = &.{ .{ "core.commentString", "//" }, .{ "core.commentChar", ";" } }, .msg = "subject\n;gone\n// kept\n#kept\n" },
        .{ .config = &.{ .{ "core.commentChar", ";" }, .{ "core.commentString", "//" } }, .msg = "subject\n;kept\n// gone\n" },
        // `#` and `;` begin lines, so `@` is the comment and nothing goes.
        .{ .config = &.{.{ "core.commentChar", "auto" }}, .msg = "subject\n#one\n;two\n@three\n" },
        // `#` inside a line only, then at the start of one.
        .{ .config = &.{.{ "core.commentChar", "auto" }}, .msg = "subject with # inside\n\nbody\n" },
        .{ .config = &.{.{ "core.commentChar", "auto" }}, .msg = "#subject\n\n;body\n#gone or not\n" },
        // A `#` only in the comments at the end does not count.
        .{ .config = &.{.{ "core.commentChar", "AUTO" }}, .msg = "subject\n\n#trailing comment\n" },
        .{ .config = &.{.{ "core.commentChar", "auto" }}, .msg = "\r#subject\r\n;x\n" },
    };
    for (cases) |case| {
        var twin = try Twin.init(gpa, io);
        defer twin.deinit();
        twin.bind();
        try twin.both(io, &.{ "config", "commit.cleanup", "strip" });
        for (case.config) |kv| try twin.both(io, &.{ "config", kv[0], kv[1] });
        try twin.gitCommit(io, &.{ "--allow-empty", "--allow-empty-message", "-m", case.msg });
        _ = try twin.relicCommit(gpa, io, case.msg, .{ .allow_empty = true, .allow_empty_message = true, .filters = null, .programs = null });
        errdefer std.debug.print("case: {s}\n", .{case.msg});
        try twin.expectSame(io, &.{ "cat-file", "commit", "HEAD" });
    }
}

test "a comment string git dies on, or an auto with every candidate taken, is refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Case = struct { config: []const u8, msg: []const u8, says: []const u8, err: anyerror };
    const cases = [_]Case{
        .{ .config = "[core]\n\tcommentChar = \"\"\n", .msg = "m", .says = "must have at least one character", .err = error.InvalidCommentString },
        .{ .config = "[core]\n\tcommentString = \"a\\nb\"\n", .msg = "m", .says = "cannot contain newline", .err = error.InvalidCommentString },
        .{ .config = "[core]\n\tcommentChar\n", .msg = "m", .says = "missing value", .err = error.InvalidCommentString },
        // refused wherever it is, a good value after it or not
        .{ .config = "[core]\n\tcommentChar = \"\"\n\tcommentString = //\n", .msg = "m", .says = "must have at least one character", .err = error.InvalidCommentString },
        .{ .config = "[core]\n\tcommentChar = auto\n", .msg = "#\n;\n@\n!\n$\n%\n^\n&\n|\n:\n", .says = "unable to select a comment character", .err = error.NoCommentCharacter },
    };
    for (cases) |case| {
        var twin = try Twin.init(gpa, io);
        defer twin.deinit();
        twin.bind();
        for ([_]*testgit.Repo{ &twin.git, &twin.relic }) |r| {
            const config = try r.readFile(io, ".git/config");
            defer gpa.free(config);
            const text = try std.mem.concat(gpa, u8, &.{ config, case.config });
            defer gpa.free(text);
            try r.writeFile(io, ".git/config", text);
        }
        twin.git.report_failures = false;
        var theirs = try twin.git.capture(io, &.{ "-c", "commit.cleanup=strip", "commit", "-q", "--allow-empty", "-m", case.msg });
        defer theirs.deinit(gpa);
        errdefer std.debug.print("{s}: git {d}: {s}\n", .{ case.config, theirs.code, theirs.stderr });
        try testing.expect(theirs.code != 0);
        try testing.expect(std.mem.find(u8, theirs.stderr, case.says) != null);
        try expect.failure(case.err, twin.relicCommit(gpa, io, case.msg, .{ .allow_empty = true, .cleanup = .strip, .filters = null, .programs = null }));
    }
}

test "a message that is commit.template unedited is refused, as git commit refuses it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twin = try Twin.init(gpa, io);
    defer twin.deinit();
    const template_text = "Subject line\n\n# say what changed\nBody of the template.\n";
    for ([_]*testgit.Repo{ &twin.git, &twin.relic }) |r| {
        try r.writeFile(io, "template.txt", template_text);
        try r.setConfig(io, "commit.template", "template.txt");
        try r.writeFile(io, "a.txt", "a\n");
        try r.exec(io, &.{ "add", "a.txt" });
    }
    var repo = try Repository.open(gpa, io, twin.relic.dir, .{});
    defer repo.deinit(io);
    const text = (try template(gpa, io, &repo)).?;
    defer gpa.free(text);
    try testing.expectEqualStrings(template_text, text);
    // git's editor leaving the template as it was, with and without a
    // sign-off after it; under `strip`, since with any other cleanup the
    // status git adds below the template stays in the message. The editor
    // is `:`, which git runs no program for: FreeBSD's machine has no `true`
    // (relic's nightly 50201968210: "cannot run true").
    twin.git.report_failures = false;
    for ([_][]const u8{"strip"}) |cleanup| {
        for ([_]bool{ false, true }) |signoff| {
            const mode = try gpa.print("commit.cleanup={s}", .{cleanup});
            defer gpa.free(mode);
            var theirs = try twin.git.capture(io, if (signoff) &.{ "-c", "core.editor=:", "-c", mode, "commit", "-q", "-s" } else &.{ "-c", "core.editor=:", "-c", mode, "commit", "-q" });
            defer theirs.deinit(gpa);
            errdefer std.debug.print("{s} {}: git {d}: {s}\n", .{ cleanup, signoff, theirs.code, theirs.stderr });
            try testing.expect(theirs.code != 0);
            try testing.expect(std.mem.find(u8, theirs.stderr, "you did not edit the message") != null);
            const edited_message = if (signoff) template_text ++ "\nSigned-off-by: Fixture <fixture@example.com>\n" else template_text;
            try twin.relic.setConfig(io, "commit.cleanup", cleanup);
            _ = try repo.refreshConfig(io, .{});
            try expect.failure(error.TemplateUntouched, commit(io, &repo, .{ .author = Twin.who, .committer = Twin.who, .message = edited_message }, .{ .template = text, .filters = null, .programs = null }));
        }
    }
    // an edited one is committed, and a message given outright never asks
    _ = try commit(io, &repo, .{ .author = Twin.who, .committer = Twin.who, .message = "Subject line\n\nBody, edited.\n" }, .{ .template = text, .filters = null, .programs = null });
    try twin.relic.writeFile(io, "b.txt", "b\n");
    try twin.relic.exec(io, &.{ "add", "b.txt" });
    _ = try commit(io, &repo, .{ .author = Twin.who, .committer = Twin.who, .message = template_text }, .{ .filters = null, .programs = null });
}

// The layer's files whose tests nothing else reaches: the merge, and the input seam.
test {
    _ = @import("merging.zig");
    _ = @import("input.zig");
}
