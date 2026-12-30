//! `git bisect`: finding the commit that changed something by halving the
//! history between one that has it and some that do not.
//!
//! The state is git's, file for file, so either tool carries on a bisection
//! the other started: `BISECT_START`, `BISECT_TERMS`, `BISECT_NAMES`,
//! `BISECT_LOG`, `BISECT_ANCESTORS_OK`, `BISECT_FIRST_PARENT`, `BISECT_RUN`,
//! the pseudo-refs `BISECT_EXPECTED_REV` and `BISECT_HEAD`, and
//! `refs/bisect/<bad>`, `refs/bisect/<good>-<name>` and
//! `refs/bisect/skip-<name>`. The commit to test next is the one git picks:
//! the walk from the bad commit less the good ones, in `git rev-list`'s
//! order, each commit weighed by how many of the others it reaches, the
//! first found within a hair of halfway taken as git takes it; with skipped
//! commits every weight is computed and git's pseudo-random step away from
//! a skipped one is taken. Good commits that are not ancestors of the bad
//! one have their merge bases checked first, as git checks them.
//!
//! A step checks the commit out as `git checkout` does, `HEAD` detached
//! with git's `checkout: moving from … to …` line in its log, or, after
//! `--no-checkout`, moves `BISECT_HEAD`; with `--reset-when-found`, the
//! command that finds the first bad commit goes back as `reset` would. The
//! behaviour is git 2.56's, the newest release. What git prints is returned as
//! `Report.text`, the same lines; where git then runs `git show` on the
//! commit it found, the commit is in `Report.step` for the caller to show,
//! and `BISECT_RUN` holds the lines before it. Pathspecs limit the walk
//! as git's do: `BISECT_NAMES` holds them as git writes them, the walk is
//! simplified to the commits that change them, and a commit that does not
//! is neither counted nor tested.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const walk_input = @import("input.zig");
const ctype = @import("../text.zig").ctype;
const quote = @import("../text.zig").quote;
const decimal = @import("../text.zig").decimal;
const state_file = @import("../repo/state.zig");
const undo = @import("../refs/undo.zig");
const shakedown = @import("shakedown");
const testing_io = @import("../testing/io.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const refs_mod = @import("../refs/refs.zig");
const durability = @import("../refs/durability.zig");
const repo_mod = @import("../repo/repo.zig");
const rev_parse = @import("../repo/rev_parse.zig");
const gitdate = @import("../text.zig").date;
const rev_walk = @import("../walk/walk.zig");
const message = @import("../object/message.zig");
const head_mod = @import("../repo/head.zig");
const under_way = @import("../repo/under_way.zig");
const three_way = @import("../merge/three_way.zig");
const Grants = @import("../repo/grants.zig").Grants;
const Granted = @import("../repo/granted.zig").Granted;
const hooks = @import("../hooks.zig");
const program = @import("../process.zig").program;
const ref_names = @import("../names.zig").ref;
const pathspec = @import("../patterns.zig").pathspec;

const Oid = hash.Oid;
const Repository = repo_mod.Repository;

/// Errors from bisecting.
pub const Error = error{
    /// No bisection is in progress: `You need to start by "git bisect
    /// start"`.
    NotBisecting,
    /// `git bisect start` with an option it does not know.
    UnrecognizedOption,
    /// A revision that names no commit.
    BadRevision,
    /// More than one revision for the bad term.
    TooManyBadRevisions,
    /// A term git refuses: not a ref name, a subcommand's name, the two
    /// the same, or `good`/`bad` given each other's meaning.
    InvalidTerm,
    /// `BISECT_TERMS` names other terms than the one used.
    InvalidCommand,
    /// No terms are recorded.
    NoTermsDefined,
    /// `BISECT_NAMES` holds a line that does not unquote: git's "Badly
    /// quoted content".
    MalformedNames,
    /// `HEAD` names no commit to start from.
    BadHead,
    /// No bad commit is known.
    BadRevisionNeeded,
    /// A merge base of the good and bad commits is bad: the change is
    /// older than the good ones.
    BadMergeBase,
    /// Some good commits are not ancestors of the bad one.
    GoodNotAncestorOfBad,
    /// The bad commit was also given as good.
    BothGoodAndBad,
    /// Nothing between good and bad to test.
    NoTestableCommit,
    /// Both a good and a bad commit are needed to go on.
    NeedGoodAndBad,
    /// `run` with no command.
    NoCommand,
    /// The command exited with 128 or more, or could not be run on the
    /// good commit either.
    RunFailed,
    /// `bisect run` was left with only skipped commits.
    RunCannotContinue,
    /// `bisect run` came back to a commit it had tested: the commit-graph
    /// is damaged and makes one its own ancestor. git tests them for ever.
    CommitAncestryCycle,
    /// `git bisect log` with no bisection.
    NoLog,
    /// A `replay` line git does not know.
    InvalidReplayLine,
    /// `--reset-when-found=` neither `original` nor `found`.
    InvalidResetWhenFound,
    /// `--reset-when-found` with `--no-checkout`, which git refuses
    /// together.
    ResetWhenFoundWithoutCheckout,
    /// `run` without the permission to run its command.
    ProgramsNotGranted,
} || Allocator.Error || pathspec.Error || under_way.Error || refs_mod.TransactionError || refs_mod.ReadError || repo_mod.Error || rev_parse.Error ||
    rev_walk.Error || head_mod.Error || three_way.Error || hooks.Error || program.Error || aegis.own.ReadFileError ||
    Io.Dir.DeleteFileError || state_file.AppendError;

/// What a bisection command needs from the caller.
pub const Options = struct {
    /// Who moves `HEAD`, for its log, and when.
    who: object.Signature,
    /// Where a checkout that would lose a change writes the path.
    blocked: ?*three_way.Blocked = null,
    /// The `post-checkout` and `reference-transaction` hooks, and the
    /// filters a commit's files are written and compared through. With none
    /// a required one is refused and any other passed over.
    grants: Grants,
};

/// Where `--reset-when-found` goes once the first bad commit is found:
/// back to where the bisection started, or to the commit found.
pub const ResetWhenFound = enum {
    original,
    found,

    pub fn parse(text: []const u8) ?ResetWhenFound {
        if (std.mem.eql(u8, text, "original")) return .original;
        if (std.mem.eql(u8, text, "found")) return .found;
        return null;
    }
};

/// The two words a bisection is in, `bad` and `good` or the caller's.
pub const Terms = struct {
    bad: []const u8 = "bad",
    good: []const u8 = "good",
};

/// Where a command left the bisection.
pub const Step = union(enum) {
    /// Waiting for a good or a bad commit: git's `status:` line.
    waiting,
    /// The commit now checked out to be tested.
    testing: Oid,
    /// A merge base of the good and bad commits, checked out to be tested
    /// first.
    merge_base: Oid,
    /// The first bad commit, found.
    first_bad: Oid,
    /// Only skipped commits are left; the first bad one is among them.
    only_skipped: []const Oid,
};

/// What a command did: the step it left the bisection at, and what git
/// prints on its standard output for it.
pub const Report = struct {
    pub const Error = ErrorNamespace.Error;

    arena: std.heap.ArenaAllocator,
    step: Step,
    /// git's standard output, line for line, less the `git show` of a
    /// first bad commit, which `step` names.
    text: []const u8,

    pub fn deinit(r: *Report) void {
        r.arena.deinit();
        r.* = undefined;
    }
};

const Ctx = struct {
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    a: Allocator,
    options: Options,
    out: *std.ArrayList(u8),
    /// `options.grants` as a checkout is made with it, held from the first
    /// to the last.
    held: ?Granted = null,

    fn deinit(c: *Ctx) void {
        if (c.held) |*held| held.deinit(c.io);
        c.* = undefined;
    }

    fn print(c: *Ctx, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try c.out.print(c.a, fmt, args);
    }

    fn dir(c: *Ctx) Io.Dir {
        return c.repo.gitDirectory();
    }

    fn readState(c: *Ctx, name: []const u8) Error!?[]u8 {
        return walk_input.file(c.io, c.dir(), name, c.a, .bisect) catch |err| switch (err) {
            error.FileNotFound => null,
            else => |e| return e,
        };
    }

    fn emptyOrMissing(c: *Ctx, name: []const u8) Error!bool {
        const text = (try c.readState(name)) orelse return true;
        return text.len == 0;
    }

    fn exists(c: *Ctx, name: []const u8) Io.Cancelable!bool {
        _ = c.dir().statFile(c.io, name, .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return false,
        };
        return true;
    }

    fn writeState(c: *Ctx, name: []const u8, bytes: []const u8) Error!void {
        try state_file.write(c.io, c.dir(), name, bytes);
    }

    fn appendLog(c: *Ctx, bytes: []const u8) Error!void {
        try state_file.append(c.io, c.dir(), "BISECT_LOG", bytes);
    }

    fn removeState(c: *Ctx, name: []const u8) Error!void {
        c.dir().deleteFile(c.io, name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        };
    }

    fn hex(c: *Ctx, oid: Oid) Allocator.Error![]const u8 {
        var buf: [hash.max_hex_len]u8 = undefined;
        return c.a.dupe(u8, oid.hex(&buf));
    }

    /// `%s` of a commit.
    fn subject(c: *Ctx, oid: Oid) Error![]const u8 {
        const found = try c.repo.objectDatabase().read(c.io, oid);
        defer c.repo.objectDatabase().allocator().free(found.bytes);
        var commit = try object.Commit.parse(c.gpa, c.repo.objectFormat(), found.bytes);
        defer commit.deinit();
        return message.onelineSubject(c.a, commit.message);
    }

    /// How a revision is read: a date against the time `Options.who` acts.
    fn reading(c: *const Ctx) rev_parse.Options {
        const who = c.options.who;
        return .{ .clock = .{ .now = gitdate.timestamp(who.when_secs), .local_offset_minutes = who.offset_minutes } };
    }

    /// The commit `rev` names, peeled.
    fn commitOf(c: *Ctx, rev: []const u8) Error!Oid {
        const oid = rev_parse.resolve(c.gpa, c.io, c.repo.revisionSource(), rev, c.reading()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => return error.BadRevision,
        };
        const peeled = c.repo.objectDatabase().peelTo(c.io, oid, .commit) catch |err| return badRevision(err);
        return peeled orelse error.BadRevision;
    }

    fn readRef(c: *Ctx, name: []const u8) Error!?Oid {
        return c.repo.refStore().readOid(c.a, c.io, name);
    }

    fn updateRef(c: *Ctx, name: []const u8, oid: Oid) Error!void {
        var tx = c.repo.beginRefs(c.options.grants.hooks);
        defer tx.deinit(c.io);
        try tx.update(name, .{ .direct = oid }, .any);
        try tx.commit(c.io, null);
    }

    fn roots(c: *Ctx) refs_mod.RootRefs {
        return c.repo.refStore().root();
    }
};

fn begin(gpa: Allocator, io: Io, repo: *Repository, options: Options, arena: *std.heap.ArenaAllocator, out: *std.ArrayList(u8)) Ctx {
    return .{ .gpa = gpa, .io = io, .repo = repo, .a = arena.allocator(), .options = options, .out = out };
}

fn finish(arena: std.heap.ArenaAllocator, out: std.ArrayList(u8), step: Step) Report {
    return .{ .arena = arena, .step = step, .text = out.items };
}

/// What git does after any command that found the first bad commit: with
/// `BISECT_RESET_WHEN_FOUND`, go back where it says and end the bisection.
fn resetWhenFound(c: *Ctx, step: Step) Error!void {
    if (step != .first_bad) return;
    const text = (try c.readState("BISECT_RESET_WHEN_FOUND")) orelse return;
    if (text.len == 0) return;
    const mode = ResetWhenFound.parse(std.mem.trim(u8, text, " \t\n\r")) orelse return error.InvalidResetWhenFound;
    const target: ?[]const u8 = switch (mode) {
        .original => null,
        .found => try c.a.print("refs/bisect/{s}", .{(try readTerms(c)).bad}),
    };
    try resetTo(c, target);
}

// ---------------------------------------------------------------------------
// Terms.

fn isBuiltin(term: []const u8) bool {
    for ([_][]const u8{ "help", "start", "skip", "next", "reset", "visualize", "view", "replay", "log", "run", "terms" }) |w| {
        if (std.mem.eql(u8, term, w)) return true;
    }
    return false;
}

fn oneOf(term: []const u8, words: []const []const u8) bool {
    for (words) |w| if (std.mem.eql(u8, term, w)) return true;
    return false;
}

/// `check_term_format`.
fn checkTerm(c: *Ctx, term: []const u8, orig: []const u8) Error!void {
    const ref = try std.mem.concat(c.a, u8, &.{ "refs/bisect/", term });
    if (!ref_names.checkFormat(ref, .{})) return error.InvalidTerm;
    if (isBuiltin(term)) return error.InvalidTerm;
    if ((!std.mem.eql(u8, orig, "bad") and oneOf(term, &.{ "bad", "new" })) or
        (!std.mem.eql(u8, orig, "good") and oneOf(term, &.{ "good", "old" }))) return error.InvalidTerm;
}

/// `write_terms`.
fn writeTerms(c: *Ctx, bad: []const u8, good: []const u8) Error!void {
    if (std.mem.eql(u8, bad, good)) return error.InvalidTerm;
    try checkTerm(c, bad, "bad");
    try checkTerm(c, good, "good");
    try c.writeState("BISECT_TERMS", try c.a.print("{s}\n{s}\n", .{ bad, good }));
}

/// `get_terms`: the terms `BISECT_TERMS` records, or `null` when there is
/// no such file.
fn getTerms(c: *Ctx) Error!?Terms {
    const text = (try c.readState("BISECT_TERMS")) orelse return null;
    // `strbuf_getline_lf` twice; a line missing is no terms at all.
    var at: usize = 0;
    var lines: [2][]const u8 = .{ "", "" };
    for (&lines) |*line| {
        if (at >= text.len) return error.NoTermsDefined;
        const end = std.mem.findScalarPos(u8, text, at, '\n') orelse text.len;
        line.* = text[at..end];
        at = end + 1;
    }
    return .{ .bad = lines[0], .good = lines[1] };
}

/// `read_bisect_terms`: `bad` and `good` when nothing is recorded.
fn readTerms(c: *Ctx) Error!Terms {
    return (try getTerms(c)) orelse .{};
}

/// `check_and_set_terms`.
fn checkAndSetTerms(c: *Ctx, t: *Terms, cmd: []const u8) Error!void {
    if (oneOf(cmd, &.{ "skip", "start", "terms" })) return;
    const has_file = !try c.emptyOrMissing("BISECT_TERMS");
    if (has_file and !std.mem.eql(u8, cmd, t.bad) and !std.mem.eql(u8, cmd, t.good)) return error.InvalidCommand;
    if (!has_file) {
        if (oneOf(cmd, &.{ "bad", "good" })) {
            t.* = .{ .bad = "bad", .good = "good" };
            return writeTerms(c, t.bad, t.good);
        }
        if (oneOf(cmd, &.{ "new", "old" })) {
            t.* = .{ .bad = "new", .good = "old" };
            return writeTerms(c, t.bad, t.good);
        }
    }
}

/// The terms of the bisection in progress, from `BISECT_TERMS`, or `null`
/// when none are recorded: `git bisect terms`.
pub fn terms(gpa: Allocator, io: Io, repo: *Repository) Self.Error!?struct { bad: []u8, good: []u8 } {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var out: std.ArrayList(u8) = .empty;
    var c = begin(gpa, io, repo, .{ .who = undefined, .grants = .none }, &arena, &out);
    const t = (try getTerms(&c)) orelse return null;
    const bad = try gpa.dupe(u8, t.bad);
    errdefer gpa.free(bad);
    return .{ .bad = bad, .good = try gpa.dupe(u8, t.good) };
}

// ---------------------------------------------------------------------------
// State.

/// `bisect_clean_state`: every ref and file a bisection keeps, removed;
/// `BISECT_START` last. The files go though a lock keeps the refs, as git's
/// do, and `reset` removes the refs left. A hook that refuses the refs'
/// deletion keeps the files too: git ends there.
fn cleanState(c: *Ctx) Error!void {
    return cleanAs(c, .{ .hooks = c.options.grants.hooks });
}

/// `cleanState` as one pass of an undo. A cancel and what git ends at, a
/// hook's refusal or a hook it cannot run, end it there; any other failure,
/// the first, is returned once the rest is gone.
fn cleanAs(c: *Ctx, pass: undo.Pass) Error!void {
    var first: ?Error = null;
    removeRefs(c, pass) catch |err| switch (err) {
        error.Canceled, error.HookRejected, error.HookCommandMissing, error.HookNameIsAnEvent => |e| return e,
        else => |e| first = e,
    };
    for ([_][]const u8{ "BISECT_ANCESTORS_OK", "BISECT_LOG", "BISECT_NAMES", "BISECT_RUN", "BISECT_TERMS", "BISECT_FIRST_PARENT", "BISECT_RESET_WHEN_FOUND", "BISECT_START" }) |name| {
        c.removeState(name) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => |e| first = first orelse e,
        };
    }
    if (first) |err| return err;
}

/// Every ref a bisection keeps, removed in one transaction, as git's
/// `refs_delete_refs` makes it.
fn removeRefs(c: *Ctx, pass: undo.Pass) Error!void {
    const store = c.repo.refStore();
    var listing = try store.list(c.gpa, c.io, "refs/bisect/");
    defer listing.deinit();
    var tx = store.begin(c.gpa, pass.hooks);
    defer tx.deinit(c.io);
    tx.waits = pass.waits;
    for (listing.entries) |e| try tx.change(e.name, null, .any, .{ .no_deref = true });
    for ([_]ref_names.Root{ .bisect_head, .bisect_expected_rev }) |root| try tx.change(root.name(), null, .any, .{ .no_deref = true });
    try tx.commit(c.io, null);
}

/// A start that failed, taken back: what `undo.takeBack` runs.
const Unstart = struct {
    c: *Ctx,

    pub fn run(u: Unstart, _: Io, pass: undo.Pass) Error!void {
        return cleanAs(u.c, pass);
    }
};

/// `bisect_write`: the ref for `state` at `rev`, and its lines in
/// `BISECT_LOG`.
fn bisectWrite(c: *Ctx, state: []const u8, rev: []const u8, t: Terms, nolog: bool) Error!void {
    const tag = if (std.mem.eql(u8, state, t.bad))
        try c.a.print("refs/bisect/{s}", .{state})
    else if (oneOf(state, &.{ t.good, "skip" }))
        try c.a.print("refs/bisect/{s}-{s}", .{ state, rev })
    else
        return error.InvalidCommand;
    const oid = rev_parse.resolve(c.gpa, c.io, c.repo.revisionSource(), rev, c.reading()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => return error.BadRevision,
    };
    try c.updateRef(tag, oid);
    const peeled = c.repo.objectDatabase().peelTo(c.io, oid, .commit) catch |err| return badRevision(err);
    const commit = peeled orelse return error.BadRevision;
    var line: std.ArrayList(u8) = .empty;
    try line.print(c.a, "# {s}: [{s}] {s}\n", .{ state, try c.hex(commit), try c.subject(commit) });
    if (!nolog) try line.print(c.a, "git bisect {s} {s}\n", .{ state, rev });
    try c.appendLog(line.items);
}

const Known = struct { good: usize = 0, bad: bool = false };

/// `bisect_status`.
fn status(c: *Ctx, t: Terms) Error!Known {
    var known: Known = .{};
    const bad_ref = try c.a.print("refs/bisect/{s}", .{t.bad});
    if (try c.readRef(bad_ref) != null) known.bad = true;
    const good_prefix = try c.a.print("refs/bisect/{s}-", .{t.good});
    var listing = try c.repo.refStore().list(c.gpa, c.io, "refs/bisect/");
    defer listing.deinit();
    for (listing.entries) |e| {
        if (std.mem.startsWith(u8, e.name, good_prefix)) known.good += 1;
    }
    return known;
}

/// `bisect_log_printf`: printed, and kept in the log behind `# `.
fn logPrint(c: *Ctx, comptime fmt: []const u8, args: anytype) Error!void {
    const text = try c.a.print(fmt, args);
    try c.out.appendSlice(c.a, text);
    try c.appendLog(try std.mem.concat(c.a, u8, &.{ "# ", text }));
}

/// `bisect_print_status`.
fn printStatus(c: *Ctx, t: Terms) Error!void {
    const known = try status(c, t);
    if (known.good != 0 and known.bad) return;
    if (known.good == 0 and !known.bad) {
        try logPrint(c, "status: waiting for both '{s}' and '{s}' commits\n", .{ t.good, t.bad });
    } else if (known.good != 0) {
        try logPrint(c, "status: waiting for '{s}' commit, {d} '{s}' {s} known\n", .{ t.bad, known.good, t.good, if (known.good == 1) "commit" else "commits" });
    } else {
        try logPrint(c, "status: waiting for '{s}' commit(s), '{s}' commit known\n", .{ t.good, t.bad });
    }
}

/// `bisect_next_check` and `decide_next`: whether to go on, with a
/// missing good commit allowed when the command was the good term, as git
/// allows it off a terminal.
fn nextCheck(c: *Ctx, t: Terms, current_term: ?[]const u8) Error!bool {
    const known = try status(c, t);
    if (known.good != 0 and known.bad) return true;
    const term = current_term orelse return false;
    if (known.good == 0 and known.bad and std.mem.eql(u8, term, t.good)) return true;
    return error.NeedGoodAndBad;
}

/// `bisect_auto_next`.
fn autoNext(c: *Ctx, t: Terms) Error!Step {
    if (!try nextCheck(c, t, null)) {
        try printStatus(c, t);
        return .waiting;
    }
    return next(c, t);
}

/// `bisect_next`.
fn next(c: *Ctx, t: Terms) Error!Step {
    if (try c.emptyOrMissing("BISECT_START")) return error.NotBisecting;
    _ = try nextCheck(c, t, t.good);
    const step = try nextAll(c, t);
    switch (step) {
        .first_bad => |oid| try c.appendLog(try c.a.print("# first '{s}' commit: [{s}] {s}\n", .{ t.bad, try c.hex(oid), try c.subject(oid) })),
        .only_skipped => try skippedCommits(c, t),
        else => {},
    }
    return step;
}

/// `bisect_skipped_commits`: the commits left, in the log.
fn skippedCommits(c: *Ctx, t: Terms) Error!void {
    var walk: rev_walk.Walk = .init(c.gpa, c.repo.objectDatabase());
    defer walk.deinit();
    var listing = try c.repo.refStore().list(c.gpa, c.io, "refs/bisect/");
    defer listing.deinit();
    const bad_prefix = try c.a.print("refs/bisect/{s}", .{t.bad});
    const good_prefix = try c.a.print("refs/bisect/{s}-", .{t.good});
    for (listing.entries) |e| if (std.mem.startsWith(u8, e.name, bad_prefix)) {
        if (e.target == .direct) try walk.push(e.target.direct);
    };
    for (listing.entries) |e| if (std.mem.startsWith(u8, e.name, good_prefix)) {
        if (e.target == .direct) try walk.hide(e.target.direct);
    };
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(c.a, "# only skipped commits left to test\n");
    while (try walk.next(c.io)) |commit| {
        try text.print(c.a, "# possible first '{s}' commit: [{s}] {s}\n", .{ t.bad, try c.hex(commit.oid), try c.subject(commit.oid) });
    }
    try c.appendLog(text.items);
}

// ---------------------------------------------------------------------------
// git's bisect.c.

const Revs = struct {
    bad: ?Oid = null,
    good: std.ArrayList(Oid) = .empty,
    skipped: std.ArrayList(Oid) = .empty,

    fn isSkipped(r: *const Revs, oid: Oid) bool {
        for (r.skipped.items) |s| if (s.eql(oid)) return true;
        return false;
    }
    fn isGood(r: *const Revs, oid: Oid) bool {
        for (r.good.items) |s| if (s.eql(oid)) return true;
        return false;
    }
};

/// `read_bisect_refs`.
fn readRefs(c: *Ctx, t: Terms) Error!Revs {
    var revs: Revs = .{};
    var listing = try c.repo.refStore().list(c.gpa, c.io, "refs/bisect/");
    defer listing.deinit();
    const good_prefix = try c.a.print("{s}-", .{t.good});
    for (listing.entries) |e| {
        const name = e.name["refs/bisect/".len..];
        const oid = switch (e.target) {
            .direct => |o| o,
            .symbolic => continue,
        };
        if (std.mem.eql(u8, name, t.bad)) {
            revs.bad = oid;
        } else if (std.mem.startsWith(u8, name, good_prefix)) {
            try revs.good.append(c.a, oid);
        } else if (std.mem.startsWith(u8, name, "skip-")) {
            try revs.skipped.append(c.a, oid);
        }
    }
    return revs;
}

/// The commits `bisect_rev_setup` walks, git's `revs.commits`: from the bad
/// commit, less the good ones, `git rev-list` order.
const Listed = struct {
    commits: []const Oid,
    parents: Oid.Map([]const Oid),
    hidden: Oid.Set,
    /// With pathspecs, the commits that change none of the paths.
    treesame: Oid.Set,
};

/// `read_bisect_paths`: the pathspecs in `BISECT_NAMES`, each line
/// unquoted as git unquotes it.
fn readPaths(c: *Ctx) Error![]const []const u8 {
    const text = (try c.readState("BISECT_NAMES")) orelse return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (lines.peek() == null and line.len == 0) break;
        const words = (try quote.sqDequoteWords(c.a, std.mem.trim(u8, line, " \t\r\x0b\x0c"))) orelse return error.MalformedNames;
        try out.appendSlice(c.a, words);
    }
    return out.items;
}

fn listCommits(c: *Ctx, revs: *const Revs, first_parent: bool) Error!Listed {
    var walk: rev_walk.Walk = .init(c.gpa, c.repo.objectDatabase());
    defer walk.deinit();
    walk.first_parent = first_parent;
    const specs = try readPaths(c);
    var paths = try pathspec.parse(c.gpa, specs);
    defer paths.deinit();
    if (specs.len != 0) walk.paths = &paths;
    try walk.push(revs.bad.?);
    for (revs.good.items) |g| try walk.hide(g);
    var listed: Listed = .{ .commits = &.{}, .parents = .empty, .hidden = .empty, .treesame = .empty };
    var commits: std.ArrayList(Oid) = .empty;
    while (try walk.next(c.io)) |commit| {
        try commits.append(c.a, commit.oid);
        if (commit.treesame) try listed.treesame.put(c.a, commit.oid, {});
        try listed.parents.put(c.a, commit.oid, try c.a.dupe(Oid, commit.parents));
    }
    // What the walk marked as reached from a good commit, among the
    // parents of what it listed: git's `UNINTERESTING`.
    for (commits.items) |oid| for (listed.parents.get(oid).?) |p| {
        if (walk.isHidden(p)) try listed.hidden.put(c.a, p, {});
    };
    listed.commits = try commits.toOwnedSlice(c.a);
    return listed;
}

/// `find_bisection`'s result.
const Bisection = struct {
    /// The best first; every candidate, best first, with skipped commits.
    list: []const Oid,
    reaches: i64,
    all: i64,
};

/// `find_bisection`. A TREESAME commit, one that changes none of the
/// pathspecs, is on the list but not counted, and is never the answer
/// unless nothing else is on it.
fn findBisection(c: *Ctx, listed: *const Listed, first_parent: bool, find_all: bool) Error!Bisection {
    // The list reversed, oldest first.
    const n = listed.commits.len;
    const list = try c.a.alloc(Oid, n);
    for (listed.commits, 0..) |oid, i| list[n - 1 - i] = oid;
    var nr: i64 = 0;
    for (list) |oid| {
        if (!listed.treesame.contains(oid)) nr += 1;
    }
    if (n == 0) return .{ .list = &.{}, .reaches = 0, .all = 0 };

    var weight: Oid.Map(i64) = .empty;
    const interesting = struct {
        fn f(l: *const Listed, p: Oid) bool {
            return !l.hidden.contains(p);
        }
    }.f;
    var counted: i64 = 0;
    for (list) |oid| {
        var count: usize = 0;
        for (listed.parents.get(oid).?) |p| {
            if (interesting(listed, p)) count += 1;
            if (first_parent) break;
        }
        switch (count) {
            0 => if (!listed.treesame.contains(oid)) {
                try weight.put(c.a, oid, 1);
                counted += 1;
            } else {
                // It reaches no commit that changes the paths.
                try weight.put(c.a, oid, 0);
            },
            1 => try weight.put(c.a, oid, -1),
            else => try weight.put(c.a, oid, -2),
        }
    }

    const halfway = struct {
        fn f(l: *const Listed, oid: Oid, w: i64, all: i64) bool {
            if (l.treesame.contains(oid)) return false;
            const diff = 2 * w - all;
            if (diff >= -1 and diff <= 1) return true;
            return @abs(diff) < @divTrunc(all, 1024);
        }
    }.f;

    // Merges first, the expensive way: everything they reach.
    for (list) |oid| {
        if (weight.get(oid).? != -2) continue;
        const w = try countDistance(c, listed, oid);
        try weight.put(c.a, oid, w);
        if (!find_all and halfway(listed, oid, w, nr)) return single(c, oid, w, nr);
        counted += 1;
    }
    // Then a strand of pearls one more than the commit below it. A round
    // that weighs none is one where each waits for another, which only a
    // commit-graph that makes a commit its own ancestor gives: in the next,
    // the first of them leaves out the parent it waits for.
    var stuck = false;
    while (counted < nr) {
        var weighed = false;
        defer stuck = !weighed;
        for (list) |oid| {
            try c.io.checkCancel();
            if (weight.get(oid).? >= 0) continue;
            const wq = weightBelow(listed, &weight, oid, first_parent) orelse if (stuck) 0 else continue;
            stuck = false;
            weighed = true;
            // One for the commit itself when it is counted; a TREESAME one
            // reaches what its parent reaches.
            const w = if (listed.treesame.contains(oid)) wq else wq + 1;
            try weight.put(c.a, oid, w);
            if (w != wq) counted += 1;
            if (!find_all and halfway(listed, oid, w, nr)) return single(c, oid, w, nr);
        }
    }

    if (!find_all) {
        // `best_bisection`.
        var best = list[0];
        var best_distance: i64 = -1;
        for (list) |oid| {
            if (listed.treesame.contains(oid)) continue;
            var distance = weight.get(oid).?;
            if (nr - distance < distance) distance = nr - distance;
            if (distance > best_distance) {
                best = oid;
                best_distance = distance;
            }
        }
        return single(c, best, weight.get(best).?, nr);
    }
    // `best_bisection_sorted`.
    const Dist = struct { oid: Oid, distance: i64 };
    var dists: std.ArrayList(Dist) = .empty;
    for (list) |oid| {
        if (listed.treesame.contains(oid)) continue;
        var distance = weight.get(oid).?;
        if (nr - distance < distance) distance = nr - distance;
        try dists.append(c.a, .{ .oid = oid, .distance = distance });
    }
    const sorted = dists.items;
    // Total: the name ends every tie.
    std.mem.sortUnstable(Dist, sorted, {}, struct {
        fn lessThan(_: void, x: Dist, y: Dist) bool {
            if (x.distance != y.distance) return x.distance > y.distance;
            return x.oid.order(y.oid) == .lt;
        }
    }.lessThan);
    // With nothing counted git keeps the head of the list.
    if (sorted.len == 0) return single(c, list[0], weight.get(list[0]).?, nr);
    const out = try c.a.alloc(Oid, sorted.len);
    for (sorted, out) |d, *o| o.* = d.oid;
    return .{ .list = out, .reaches = weight.get(out[0]).?, .all = nr };
}

fn single(c: *Ctx, oid: Oid, w: i64, nr: i64) Error!Bisection {
    const one = try c.a.alloc(Oid, 1);
    one[0] = oid;
    return .{ .list = one, .reaches = w, .all = nr };
}

/// The weight of the first parent of `oid` that is not hidden and has one, or
/// `null` where each still waits for its own.
fn weightBelow(listed: *const Listed, weight: *const Oid.Map(i64), oid: Oid, first_parent: bool) ?i64 {
    for (listed.parents.get(oid).?) |p| {
        if (!listed.hidden.contains(p)) {
            const w = weight.get(p) orelse -1;
            if (w >= 0) return w;
        }
        if (first_parent) break;
    }
    return null;
}

/// `count_distance`: the commits on the list `start` reaches, itself
/// included.
fn countDistance(c: *Ctx, listed: *const Listed, from: Oid) Error!i64 {
    var seen: Oid.Set = .empty;
    defer seen.deinit(c.gpa);
    var stack: std.ArrayList(Oid) = .empty;
    defer stack.deinit(c.gpa);
    try stack.append(c.gpa, from);
    var count: i64 = 0;
    while (stack.pop()) |oid| {
        try c.io.checkCancel();
        if (listed.hidden.contains(oid)) continue;
        if ((try seen.getOrPut(c.gpa, oid)).found_existing) continue;
        const parents = listed.parents.get(oid) orelse continue;
        if (!listed.treesame.contains(oid)) count += 1;
        for (parents) |p| try stack.append(c.gpa, p);
    }
    return count;
}

const prn_modulo: u32 = 32768;

/// git's `get_prn`: `man 3 rand`'s generator, seeded with the count.
fn getPrn(count: u32) u32 {
    const next_value = count *% 1103515245 +% 12345;
    return (next_value / 65536) % prn_modulo;
}

/// git's `sqrti`, in `float` as git computes it.
fn sqrti(val: i32) i32 {
    if (val == 0) return 0;
    var x: f32 = @floatFromInt(val);
    const v: f32 = @floatFromInt(val);
    while (true) {
        const y: f32 = (x + v / x) / 2;
        const d: f32 = if (y > x) y - x else x - y;
        x = y;
        if (!(d >= 0.5)) break;
    }
    return @intFromFloat(x);
}

/// `managed_skipped`: the commit to test when some are skipped.
fn managedSkipped(revs: *const Revs, a: Allocator, list: []const Oid, tried: *std.ArrayList(Oid)) Allocator.Error![]const Oid {
    if (revs.skipped.items.len == 0) return list;
    // `filter_skipped` with `show_all` off.
    var filtered: std.ArrayList(Oid) = .empty;
    var skipped_first = false;
    var decided_first = false;
    for (list, 0..) |oid, i| {
        if (revs.isSkipped(oid)) {
            if (!decided_first) {
                skipped_first = true;
                decided_first = true;
            }
            try tried.append(a, oid);
            continue;
        }
        if (!decided_first) {
            // The first is not skipped: it is the one, and the rest are
            // not looked at.
            _ = i;
            const one = try a.alloc(Oid, 1);
            one[0] = oid;
            return one;
        }
        try filtered.append(a, oid);
    }
    if (!skipped_first) return filtered.items;
    return skipAway(revs, filtered.items);
}

/// `skip_away`: a commit some way from the skipped ones, chosen by git's
/// pseudo-random number, not the bad one.
fn skipAway(revs: *const Revs, list: []const Oid) []const Oid {
    const count: u32 = @intCast(list.len);
    const prn = getPrn(count);
    const index: i64 = @divTrunc(@as(i64, @divTrunc(@as(i64, count) * prn, prn_modulo)) * sqrti(@intCast(prn)), sqrti(@intCast(prn_modulo)));
    var previous: ?usize = null;
    for (list, 0..) |oid, i| {
        if (@as(i64, @intCast(i)) == index) {
            if (!oid.eql(revs.bad.?)) return list[i..];
            if (previous) |p| return list[p..];
            return list;
        }
        previous = i;
    }
    return list;
}

/// `estimate_bisect_steps`.
fn estimateSteps(all: i64) i64 {
    if (all < 3) return 0;
    const n: u6 = @intCast(63 - @clz(@as(u64, @intCast(all))));
    const e: i64 = @as(i64, 1) << n;
    const x = all - e;
    return if (e < 3 * x) n else @as(i64, n) - 1;
}

/// A revision that does not read as a commit is a bad one; a cancel and
/// memory that runs out are returned as themselves.
fn badRevision(err: anyerror) Error {
    return switch (err) {
        error.Canceled => error.Canceled,
        error.OutOfMemory => error.OutOfMemory,
        else => error.BadRevision,
    };
}

/// `bisect_next_all`.
fn nextAll(c: *Ctx, t: Terms) Error!Step {
    const no_checkout = try c.roots().read(c.a, c.io, .bisect_head) != null;
    var revs = try readRefs(c, t);
    const first_parent = try c.exists("BISECT_FIRST_PARENT");
    const find_all = revs.skipped.items.len != 0;

    if (try checkGoodAncestors(c, t, &revs, no_checkout)) |step| return step;

    const listed = try listCommits(c, &revs, first_parent);
    const bisection = try findBisection(c, &listed, first_parent, find_all);
    var tried: std.ArrayList(Oid) = .empty;
    const left = try managedSkipped(&revs, c.a, bisection.list, &tried);

    if (left.len == 0) {
        if (tried.items.len != 0) return onlySkipped(c, t, tried.items, null);
        try c.print("{s} was both '{s}' and '{s}'\n", .{ try c.hex(revs.bad.?), t.good, t.bad });
        return error.BothGoodAndBad;
    }
    if (bisection.all == 0) return error.NoTestableCommit;
    const rev = left[0];
    if (rev.eql(revs.bad.?)) {
        if (tried.items.len != 0) return onlySkipped(c, t, tried.items, revs.bad.?);
        try c.print("{s} is the first '{s}' commit\n", .{ try c.hex(rev), t.bad });
        return .{ .first_bad = rev };
    }
    const nr = bisection.all - bisection.reaches - 1;
    const steps = estimateSteps(bisection.all);
    try c.print("Bisecting: {d} {s} left to test after this (roughly {d} {s})\n", .{
        nr,    if (nr == 1) "revision" else "revisions",
        steps, if (steps == 1) "step" else "steps",
    });
    try checkout(c, rev, no_checkout);
    return .{ .testing = rev };
}

/// `error_if_skipped_commits`, when there are some.
fn onlySkipped(c: *Ctx, t: Terms, tried: []const Oid, bad: ?Oid) Error!Step {
    try c.print("There are only 'skip'ped commits left to test.\nThe first '{s}' commit could be any of:\n", .{t.bad});
    var all: std.ArrayList(Oid) = .empty;
    for (tried) |oid| {
        try c.print("{s}\n", .{try c.hex(oid)});
        try all.append(c.a, oid);
    }
    if (bad) |b| {
        try c.print("{s}\n", .{try c.hex(b)});
        try all.append(c.a, b);
    }
    try c.print("We cannot bisect more!\n", .{});
    return .{ .only_skipped = all.items };
}

/// `check_good_are_ancestors_of_bad`, with its merge-base check: a step
/// when a merge base was checked out to be tested.
fn checkGoodAncestors(c: *Ctx, t: Terms, revs: *const Revs, no_checkout: bool) Error!?Step {
    const bad = revs.bad orelse return error.BadRevisionNeeded;
    if (try c.exists("BISECT_ANCESTORS_OK")) return null;
    if (revs.good.items.len == 0) return null;

    // `check_ancestors`: is any good commit not reached from the bad one?
    var walk: rev_walk.Walk = .init(c.gpa, c.repo.objectDatabase());
    defer walk.deinit();
    try walk.hide(bad);
    for (revs.good.items) |g| try walk.push(g);
    if (try walk.count(c.io) != 0) {
        const bases = try rev_walk.mergeBasesMany(c.gpa, c.io, c.repo.objectDatabase(), .{ .one = bad, .others = revs.good.items }, .{});
        defer c.gpa.free(bases);
        for (bases) |mb| {
            if (mb.eql(bad)) return badMergeBase(c, t, revs);
            if (revs.isGood(mb)) continue;
            if (revs.isSkipped(mb)) continue;
            try c.print("Bisecting: a merge base must be tested\n", .{});
            try checkout(c, mb, no_checkout);
            return .{ .merge_base = mb };
        }
    }
    try c.writeState("BISECT_ANCESTORS_OK", "");
    return null;
}

fn badMergeBase(c: *Ctx, t: Terms, revs: *const Revs) Error {
    _ = t;
    const expected = try c.roots().read(c.a, c.io, .bisect_expected_rev);
    if (expected != null and expected.?.eql(revs.bad.?)) return error.BadMergeBase;
    return error.GoodNotAncestorOfBad;
}

/// `bisect_checkout`: `BISECT_EXPECTED_REV`, then the commit checked out
/// (or `BISECT_HEAD` moved), and its line printed.
fn checkout(c: *Ctx, rev: Oid, no_checkout: bool) Error!void {
    try c.roots().write(c.gpa, c.io, .bisect_expected_rev, .{ .oid = rev, .hooks = c.options.grants.hooks });
    const hex = try c.hex(rev);
    if (no_checkout) {
        try c.roots().write(c.gpa, c.io, .bisect_head, .{ .oid = rev, .hooks = c.options.grants.hooks });
    } else {
        try switchTo(c, rev, null, hex);
    }
    try c.print("[{s}] {s}\n", .{ hex, try c.subject(rev) });
}

/// `git checkout <target> --`: the tree switched to as a checkout switches
/// it, keeping what is changed locally, and `HEAD` detached at `target`, or
/// made to name `branch`, with git's log line.
fn switchTo(c: *Ctx, target: Oid, branch: ?[]const u8, given: []const u8) Error!void {
    var h = try head_mod.readToLeave(c.gpa, c.io, c.repo);
    defer h.deinit(c.gpa);
    const old_desc: []const u8 = if (h.branch) |b|
        (if (std.mem.startsWith(u8, b, "refs/heads/")) b["refs/heads/".len..] else b)
    else if (h.oid) |o|
        try c.hex(o)
    else
        "(invalid)";
    var locked_index = try c.repo.lockIndex(c.io);
    defer locked_index.deinit(c.io);
    const index = &locked_index.index;
    const from_tree = if (h.oid) |oid| try c.repo.commitTree(c.io, oid) else try c.repo.objectDatabase().write(c.io, .tree, "");
    if (c.held == null) c.held = try .init(c.io, c.repo, c.options.grants);
    var outcome = try three_way.fastForward(c.gpa, c.io, c.repo, .{ .index = index, .old = from_tree, .new = try c.repo.commitTree(c.io, target) }, .{
        .blocked = c.options.blocked,
        .grants = c.held.?.grants(),
    });
    outcome.deinit();
    try locked_index.commit(c.io);
    const msg = try c.a.print("checkout: moving from {s} to {s}", .{ old_desc, given });
    const line: head_mod.Log = .{ .who = c.options.who, .message = msg, .hooks = c.options.grants.hooks };
    if (branch) |b| {
        try head_mod.attach(c.io, c.repo, b, h.oid, line);
    } else if (h.branch != null or h.oid == null or !h.oid.?.eql(target)) {
        // A detached `HEAD` that stays where it is changes no ref, and git
        // logs no move.
        try head_mod.detach(c.io, c.repo, h.oid, target, line);
    } else if (c.options.grants.hooks) |runner| {
        // Its hook is told of it all the same.
        var tx = c.repo.beginRefs(runner);
        defer tx.deinit(c.io);
        try tx.change("HEAD", .{ .direct = target }, .any, .{ .no_deref = true });
        try tx.commit(c.io, null);
    }
    try under_way.endAll(c.io, c.repo, .{ .who = c.options.who, .hooks = c.options.grants.hooks });
    if (c.options.grants.hooks) |runner| _ = try runner.postCheckout(c.io, h.oid orelse Oid.zero(c.repo.objectFormat()), target, .branch);
}

/// `git checkout <name> --` for a name `BISECT_START` holds: a branch is
/// checked out, anything else is detached at.
fn checkoutName(c: *Ctx, name: []const u8) Error!void {
    const ref = try std.mem.concat(c.a, u8, &.{ "refs/heads/", name });
    if (ref_names.checkFormat(ref, .{})) {
        if (try c.readRef(ref)) |oid| return switchTo(c, oid, ref, name);
    }
    return switchTo(c, try c.commitOf(name), null, name);
}

// ---------------------------------------------------------------------------
// The commands: git's `builtin/bisect.c`.

/// The log's line for a start: the command and its arguments as git quotes them.
fn startLine(w: *std.Io.Writer, args: []const []const u8) std.Io.Writer.Error!void {
    try w.writeAll("git bisect start");
    try quote.sqArgv(w, args);
    try w.writeByte('\n');
}

/// `git bisect start [--term-{bad,new}=<term> --term-{good,old}=<term>]
/// [--no-checkout] [--first-parent] [--reset-when-found[=<where>]] [<bad>
/// [<good>...]] [--] [<pathspec>...]`, `args` as git is given them: they
/// are what the log records.
///
/// A start that fails in choosing or checking out the commit to test first
/// is taken back: its refs and files are removed though the task is
/// canceled. The `reference-transaction` hook is told of that as git tells
/// it, and where it refuses, the refs and the files stay, as git's do. Where
/// a cancel ends that, the rest is removed without telling the hook.
pub fn start(gpa: Allocator, io: Io, repo: *Repository, args: []const []const u8, options: Options) Self.Error!Report {
    return durability.toEnd(repo.refStore(), startSteps, .{ gpa, io, repo, args, options });
}

fn startSteps(gpa: Allocator, io: Io, repo: *Repository, args: []const []const u8, options: Options) Self.Error!Report {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var out: std.ArrayList(u8) = .empty;
    var c = begin(gpa, io, repo, options, &arena, &out);
    defer c.deinit();
    var t: Terms = .{};
    const step = try startWith(&c, &t, args);
    try resetWhenFound(&c, step);
    return finish(arena, out, step);
}

fn startWith(c: *Ctx, t: *Terms, args: []const []const u8) Error!Step {
    var no_checkout = c.repo.isBare();
    var first_parent = false;
    var reset_when_found: ?ResetWhenFound = null;
    var must_write_terms = false;
    var has_double_dash = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--")) has_double_dash = true;
    }
    var revs: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--")) break;
        if (std.mem.eql(u8, arg, "--no-checkout")) {
            no_checkout = true;
        } else if (std.mem.eql(u8, arg, "--first-parent")) {
            first_parent = true;
        } else if (std.mem.eql(u8, arg, "--reset-when-found")) {
            reset_when_found = .original;
        } else if (std.mem.startsWith(u8, arg, "--reset-when-found=")) {
            reset_when_found = ResetWhenFound.parse(arg["--reset-when-found=".len..]) orelse return error.InvalidResetWhenFound;
        } else if (std.mem.eql(u8, arg, "--term-good") or std.mem.eql(u8, arg, "--term-old")) {
            i += 1;
            if (i >= args.len) return error.InvalidTerm;
            must_write_terms = true;
            t.good = args[i];
        } else if (std.mem.startsWith(u8, arg, "--term-good=") or std.mem.startsWith(u8, arg, "--term-old=")) {
            must_write_terms = true;
            t.good = arg[std.mem.findScalar(u8, arg, '=').? + 1 ..];
        } else if (std.mem.eql(u8, arg, "--term-bad") or std.mem.eql(u8, arg, "--term-new")) {
            i += 1;
            if (i >= args.len) return error.InvalidTerm;
            must_write_terms = true;
            t.bad = args[i];
        } else if (std.mem.startsWith(u8, arg, "--term-bad=") or std.mem.startsWith(u8, arg, "--term-new=")) {
            must_write_terms = true;
            t.bad = arg[std.mem.findScalar(u8, arg, '=').? + 1 ..];
        } else if (std.mem.startsWith(u8, arg, "--")) {
            return error.UnrecognizedOption;
        } else if (c.commitOf(arg)) |oid| {
            try revs.append(c.a, try c.hex(oid));
        } else |err| switch (err) {
            error.BadRevision => {
                if (has_double_dash) return error.BadRevision;
                break;
            },
            else => |e| return e,
        }
    }
    if (reset_when_found != null and no_checkout) return error.ResetWhenFoundWithoutCheckout;
    const pathspec_pos = i;
    // git's `sq_quote_argv` of what follows the revisions, the `--` among
    // it, and only from two arguments on (`argc - 1`).
    var names: std.Io.Writer.Allocating = .init(c.a);
    if (args.len > 0 and pathspec_pos < args.len - 1) quote.sqArgv(&names.writer, args[pathspec_pos..]) catch return error.OutOfMemory;

    if (revs.items.len != 0) must_write_terms = true;

    // Where `HEAD` is, to come back to.
    var start_head: []const u8 = undefined;
    var h = try head_mod.readToLeave(c.gpa, c.io, c.repo);
    defer h.deinit(c.gpa);
    const head_oid = h.oid orelse return error.BadHead;
    if (!try c.emptyOrMissing("BISECT_START")) {
        const text = (try c.readState("BISECT_START")).?;
        start_head = std.mem.trim(u8, text, " \t\n\r");
        if (!no_checkout) try checkoutName(c, start_head);
    } else if (h.branch != null and std.mem.startsWith(u8, h.branch.?, "refs/heads/")) {
        start_head = try c.a.dupe(u8, h.branch.?["refs/heads/".len..]);
    } else {
        start_head = try c.hex(head_oid);
    }

    try cleanState(c);
    try c.writeState("BISECT_START", try std.mem.concat(c.a, u8, &.{ start_head, "\n" }));
    if (first_parent) try c.writeState("BISECT_FIRST_PARENT", "\n");
    if (reset_when_found) |mode| try c.writeState("BISECT_RESET_WHEN_FOUND", try std.mem.concat(c.a, u8, &.{ @tagName(mode), "\n" }));
    if (no_checkout) {
        const oid = rev_parse.resolve(c.gpa, c.io, c.repo.revisionSource(), start_head, c.reading()) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => |e| return e,
            else => return error.BadHead,
        };
        try c.roots().write(c.gpa, c.io, .bisect_head, .{ .oid = oid, .hooks = c.options.grants.hooks });
    }
    names.writer.writeByte('\n') catch return error.OutOfMemory;
    try c.writeState("BISECT_NAMES", names.written());

    for (revs.items, 0..) |rev, k| {
        try bisectWrite(c, if (k == 0) t.bad else t.good, rev, t.*, true);
    }
    if (must_write_terms) try writeTerms(c, t.bad, t.good);
    var log_line: std.Io.Writer.Allocating = .init(c.a);
    startLine(&log_line.writer, args) catch return error.OutOfMemory;
    try c.appendLog(log_line.written());
    // A bisection that cannot go on is not left half started.
    return autoNext(c, t.*) catch |err| {
        undo.takeBack(c.io, c.options.grants.hooks, Unstart{ .c = c }) catch |kept|
            std.log.scoped(.relic).warn("could not take back the bisection that did not start: {t}", .{kept});
        return err;
    };
}

/// `git bisect <term> [<rev>...]`, `git bisect skip [<rev>...]`: `state`
/// is the bad or the good term or `skip`, and `revs` empty means
/// `BISECT_HEAD` or `HEAD`. A `skip` of `<a>..<b>` or `<a>...<b>` skips
/// every commit `git rev-list` gives for it.
pub const MarkInputs = struct { state: []const u8, revs: []const []const u8 };

pub fn mark(gpa: Allocator, io: Io, repo: *Repository, inputs: MarkInputs, options: Options) Self.Error!Report {
    return durability.toEnd(repo.refStore(), markSteps, .{ gpa, io, repo, inputs, options });
}

fn markSteps(gpa: Allocator, io: Io, repo: *Repository, inputs: MarkInputs, options: Options) Self.Error!Report {
    const state = inputs.state;
    const revs = inputs.revs;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var out: std.ArrayList(u8) = .empty;
    var c = begin(gpa, io, repo, options, &arena, &out);
    defer c.deinit();
    var t = try readTerms(&c);
    var expanded: std.ArrayList([]const u8) = .empty;
    if (std.mem.eql(u8, state, "skip")) {
        // `bisect_skip`: what holds `..` is every commit `git rev-list`
        // gives for it.
        for (revs) |rev| {
            if (std.mem.find(u8, rev, "..") != null) {
                var range = rev_parse.range(c.gpa, c.io, c.repo.revisionSource(), &.{rev}, c.reading()) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Canceled => return error.Canceled,
                    else => return error.BadRevision,
                };
                defer range.deinit();
                var walk: rev_walk.Walk = .init(c.gpa, c.repo.objectDatabase());
                defer walk.deinit();
                try walk.add(range);
                while (try walk.next(c.io)) |commit| try expanded.append(c.a, try c.hex(commit.oid));
            } else try expanded.append(c.a, rev);
        }
    } else try expanded.appendSlice(c.a, revs);
    const step = try applyState(&c, &t, state, expanded.items);
    try resetWhenFound(&c, step);
    return finish(arena, out, step);
}

/// `bisect_state`.
fn applyState(c: *Ctx, t: *Terms, state: []const u8, revs: []const []const u8) Error!Step {
    if (try c.emptyOrMissing("BISECT_START")) return error.NotBisecting;
    try checkAndSetTerms(c, t, state);
    if (!oneOf(state, &.{ t.good, t.bad, "skip" })) return error.InvalidCommand;
    if (revs.len > 1 and std.mem.eql(u8, state, t.bad)) return error.TooManyBadRevisions;
    var oids: std.ArrayList(Oid) = .empty;
    if (revs.len == 0) {
        const oid = (try c.roots().read(c.a, c.io, .bisect_head)) orelse (try c.commitOf("HEAD"));
        try oids.append(c.a, oid);
    }
    for (revs) |rev| try oids.append(c.a, try c.commitOf(rev));
    var verify_expected = true;
    const expected = try c.roots().read(c.a, c.io, .bisect_expected_rev);
    if (expected == null) verify_expected = false;
    for (oids.items) |oid| {
        try bisectWrite(c, state, try c.hex(oid), t.*, false);
        if (verify_expected and !oid.eql(expected.?)) {
            try c.removeState("BISECT_ANCESTORS_OK");
            try c.roots().delete(c.gpa, c.io, .bisect_expected_rev, c.options.grants.hooks);
            verify_expected = false;
        }
    }
    return autoNext(c, t.*);
}

/// `git bisect next`.
pub fn nextStep(gpa: Allocator, io: Io, repo: *Repository, options: Options) Self.Error!Report {
    return durability.toEnd(repo.refStore(), nextStepSteps, .{ gpa, io, repo, options });
}

fn nextStepSteps(gpa: Allocator, io: Io, repo: *Repository, options: Options) Self.Error!Report {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var out: std.ArrayList(u8) = .empty;
    var c = begin(gpa, io, repo, options, &arena, &out);
    defer c.deinit();
    const t = try readTerms(&c);
    const step = try next(&c, t);
    try resetWhenFound(&c, step);
    return finish(arena, out, step);
}

/// `git bisect reset [<commit>]`: back to where the bisection started, or
/// to `commit`, and every trace of it removed.
pub fn reset(gpa: Allocator, io: Io, repo: *Repository, commit: ?[]const u8, options: Options) Self.Error!Report {
    return durability.toEnd(repo.refStore(), resetSteps, .{ gpa, io, repo, commit, options });
}

fn resetSteps(gpa: Allocator, io: Io, repo: *Repository, commit: ?[]const u8, options: Options) Self.Error!Report {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var out: std.ArrayList(u8) = .empty;
    var c = begin(gpa, io, repo, options, &arena, &out);
    defer c.deinit();
    try resetTo(&c, commit);
    return finish(arena, out, .waiting);
}

/// `bisect_reset`, then the state cleaned, as `git bisect reset` does. git
/// says it is not bisecting only for an empty `BISECT_START`; a missing one
/// it passes over.
fn resetTo(c: *Ctx, commit: ?[]const u8) Error!void {
    var branch: []const u8 = "";
    if (commit) |given| {
        _ = try c.commitOf(given);
        branch = given;
    } else if (try c.readState("BISECT_START")) |text| {
        if (text.len == 0) try c.print("We are not bisecting.\n", .{});
        branch = std.mem.trimEnd(u8, text, " \t\n\r");
    }
    if (branch.len != 0 and try c.roots().read(c.a, c.io, .bisect_head) == null) try checkoutName(c, branch);
    try cleanState(c);
}

/// `git bisect log`: what `BISECT_LOG` holds. The result is the caller's.
pub fn log(gpa: Allocator, io: Io, repo: *Repository) Self.Error![]u8 {
    const text = walk_input.file(io, repo.gitDirectory(), "BISECT_LOG", gpa, .bisect) catch |err| switch (err) {
        error.FileNotFound => return error.NoLog,
        else => |e| return e,
    };
    if (text.len == 0) {
        gpa.free(text);
        return error.NoLog;
    }
    return text;
}

/// `git bisect replay`: the state of the bisection in progress cleaned,
/// with nothing checked out, then the one a log records done again, nothing
/// checked out but by its `start` and its end.
pub fn replay(gpa: Allocator, io: Io, repo: *Repository, log_text: []const u8, options: Options) Self.Error!Report {
    return durability.toEnd(repo.refStore(), replaySteps, .{ gpa, io, repo, log_text, options });
}

fn replaySteps(gpa: Allocator, io: Io, repo: *Repository, log_text: []const u8, options: Options) Self.Error!Report {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var out: std.ArrayList(u8) = .empty;
    var c = begin(gpa, io, repo, options, &arena, &out);
    defer c.deinit();
    if (log_text.len == 0) return error.NoLog;
    try cleanState(&c);
    var t: Terms = .{};
    var lines = std.mem.splitScalar(u8, log_text, '\n');
    while (lines.next()) |raw| {
        var line = raw;
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        var p = std.mem.trimStart(u8, line, " \t");
        if (std.mem.startsWith(u8, p, "git bisect")) {
            p = p["git bisect".len..];
        } else if (std.mem.startsWith(u8, p, "git-bisect")) {
            p = p["git-bisect".len..];
        } else continue;
        if (p.len == 0 or !ctype.isSpace(p[0])) continue;
        p = std.mem.trimStart(u8, p, " \t");
        const word_end = std.mem.findAny(u8, p, " \t") orelse p.len;
        const word = p[0..word_end];
        const rev = std.mem.trimStart(u8, p[word_end..], " \t");
        if (try getTerms(&c)) |recorded| t = recorded;
        try checkAndSetTerms(&c, &t, word);
        if (std.mem.eql(u8, word, "start")) {
            const argv = (try quote.sqDequoteWords(c.a, rev)) orelse &.{};
            const step = try startWith(&c, &t, argv);
            switch (step) {
                .waiting, .testing => continue,
                // git stops the replay at a start that does more than
                // check out a commit to test, and exits with a failure.
                else => {
                    try resetWhenFound(&c, step);
                    return finish(arena, out, step);
                },
            }
        }
        if (oneOf(word, &.{ t.good, t.bad, "skip" })) {
            try bisectWrite(&c, word, rev, t, false);
            continue;
        }
        if (std.mem.eql(u8, word, "terms")) {
            // `bisect_terms`, as git prints it.
            const recorded = (try getTerms(&c)) orelse return error.NoTermsDefined;
            const argv = (try quote.sqDequoteWords(c.a, rev)) orelse &.{};
            if (argv.len == 1) {
                if (oneOf(argv[0], &.{ "--term-good", "--term-old" })) {
                    try c.print("{s}\n", .{recorded.good});
                } else if (oneOf(argv[0], &.{ "--term-bad", "--term-new" })) {
                    try c.print("{s}\n", .{recorded.bad});
                } else return error.InvalidReplayLine;
            } else {
                try c.print("Your current terms are '{s}' for the old state\nand '{s}' for the new state.\n", .{ recorded.good, recorded.bad });
            }
            continue;
        }
        return error.InvalidReplayLine;
    }
    const step = try autoNext(&c, t);
    try resetWhenFound(&c, step);
    return finish(arena, out, step);
}

/// How `run` runs the test command.
pub const RunOptions = struct {
    who: object.Signature,
    blocked: ?*three_way.Blocked = null,
    /// `Options.grants`, whose `programs` runs the command too, through the
    /// shell, as git runs it: without it a run is
    /// `error.ProgramsNotGranted`, before anything is written.
    grants: Grants,
};

/// `git bisect run <cmd> [<arg>...]`: the command run on each commit to
/// test, its exit status the verdict -- 0 good, 125 skip, 1 to 127 bad --
/// until the first bad commit is found or only skipped ones are left.
pub fn run(gpa: Allocator, io: Io, repo: *Repository, argv_in: []const []const u8, options: RunOptions) Self.Error!Report {
    return durability.toEnd(repo.refStore(), runSteps, .{ gpa, io, repo, argv_in, options });
}

fn runSteps(gpa: Allocator, io: Io, repo: *Repository, argv_in: []const []const u8, options: RunOptions) Self.Error!Report {
    const programs = options.grants.programs orelse return error.ProgramsNotGranted;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var out: std.ArrayList(u8) = .empty;
    var c = begin(gpa, io, repo, .{
        .who = options.who,
        .blocked = options.blocked,
        .grants = options.grants,
    }, &arena, &out);
    defer c.deinit();
    var t = try readTerms(&c);
    if (!try nextCheck(&c, t, null)) return error.NeedGoodAndBad;
    var argv = argv_in;
    if (argv.len != 0 and std.mem.startsWith(u8, argv[0], "--reset-when-found")) {
        const mode: ResetWhenFound = if (std.mem.eql(u8, argv[0], "--reset-when-found"))
            .original
        else if (std.mem.startsWith(u8, argv[0], "--reset-when-found="))
            ResetWhenFound.parse(argv[0]["--reset-when-found=".len..]) orelse return error.InvalidResetWhenFound
        else
            return error.InvalidResetWhenFound;
        if (try c.roots().read(c.a, c.io, .bisect_head) != null) return error.ResetWhenFoundWithoutCheckout;
        try c.writeState("BISECT_RESET_WHEN_FOUND", try std.mem.concat(c.a, u8, &.{ @tagName(mode), "\n" }));
        argv = argv[1..];
    }
    if (argv.len == 0) return error.NoCommand;
    var command: std.Io.Writer.Allocating = .init(c.a);
    quote.sqArgv(&command.writer, argv) catch return error.OutOfMemory;
    const line = std.mem.trimStart(u8, command.written(), " \t\n\r");
    var believed = false;
    // Each verdict leaves the commit it is of out of what is still to test.
    var tested: Oid.Set = .empty;
    while (true) {
        const code = try runCommand(&c, line, programs);
        if (!believed and (code == 126 or code == 127)) {
            // The shell's own codes for a command it could not run: tried
            // on a good commit before they are believed, the first time
            // either comes, whichever run that is.
            const verified = try verifyGood(&c, t, line, programs);
            if (verified < 0 or verified >= 128 or verified == code) return error.RunFailed;
            believed = true;
        }
        if (code < 0 or code >= 128) return error.RunFailed;
        const new_state = if (code == 125) "skip" else if (code == 0) t.good else t.bad;
        const before = c.out.items.len;
        const step = try applyState(&c, &t, new_state, &.{});
        try c.writeState("BISECT_RUN", c.out.items[before..]);
        switch (step) {
            .only_skipped => return error.RunCannotContinue,
            .merge_base => {
                try c.print("bisect run success\n", .{});
                try resetWhenFound(&c, step);
                return finish(arena, out, step);
            },
            .first_bad => {
                try c.print("bisect found first '{s}' commit\n", .{t.bad});
                try resetWhenFound(&c, step);
                return finish(arena, out, step);
            },
            .testing => |oid| if ((try tested.getOrPut(c.a, oid)).found_existing) return error.CommitAncestryCycle,
            else => {},
        }
    }
}

/// `do_bisect_run`: `running <cmd>`, and its exit status.
fn runCommand(c: *Ctx, line: []const u8, programs: program.Programs) Error!i32 {
    try c.print("running {s}\n", .{line});
    var outcome = try program.run(c.gpa, c.io, programs, .{
        .argv = &.{line},
        .shell = true,
        .cwd = if (c.repo.workDirectory()) |wt| .{ .dir = .of(wt) } else .inherit,
    }, .{});
    defer outcome.deinit(c.gpa);
    return switch (outcome.term) {
        .exited => |code| std.math.cast(i32, code) orelse 128,
        else => 128,
    };
}

/// `verify_good`: the command run on the first good commit, then the
/// commit being tested put back.
fn verifyGood(c: *Ctx, t: Terms, line: []const u8, programs: program.Programs) Error!i32 {
    const no_checkout = try c.roots().read(c.a, c.io, .bisect_head) != null;
    const good_prefix = try c.a.print("refs/bisect/{s}-", .{t.good});
    var listing = try c.repo.refStore().list(c.gpa, c.io, "refs/bisect/");
    defer listing.deinit();
    var good: ?Oid = null;
    for (listing.entries) |e| if (std.mem.startsWith(u8, e.name, good_prefix)) {
        if (good == null and e.target == .direct) good = e.target.direct;
    };
    const at = if (no_checkout) try c.roots().read(c.a, c.io, .bisect_head) else try c.readRef("HEAD");
    const current = at orelse (c.commitOf("HEAD") catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => |e| return e,
        else => return -1,
    });
    try checkout(c, good orelse return -1, no_checkout);
    const code = try runCommand(c, line, programs);
    try checkout(c, current, no_checkout);
    return code;
}

test "git's pseudo-random step and integer square root" {
    try expect.equal(@as(i32, 181), sqrti(32768));
    try expect.equal(@as(i32, 0), sqrti(0));
    try expect.equal(@as(i32, 3), sqrti(9));
    try expect.equal(@as(i64, 0), estimateSteps(2));
    try expect.equal(@as(i64, 2), estimateSteps(7));
    try expect.equal(@as(i64, 2), estimateSteps(9));
    try expect.equal(@as(i64, 3), estimateSteps(12));
}

test "fuzz: any log text replays to a value or a named error, and quoting round-trips" {
    try shakedown.check(std.testing.allocator, {}, fuzzQuote, .{});
}

fn fuzzQuote(_: void, case: *shakedown.Case) anyerror!void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [256]u8 = undefined;
    const input = buf[0..shakedown.gen.intRange(case.source, usize, 0, buf.len)];
    case.source.bytes(input);
    _ = try quote.sqDequoteWords(a, input);
    var words = std.mem.splitScalar(u8, input, 0);
    var quoted: std.Io.Writer.Allocating = .init(a);
    var expected: std.ArrayList([]const u8) = .empty;
    while (words.next()) |w| {
        if (quoted.written().len != 0) try quoted.writer.writeByte(' ');
        try quote.sq(&quoted.writer, w);
        try expected.append(a, w);
    }
    const back = (try quote.sqDequoteWords(a, quoted.written())).?;
    try expect.equal(expected.items.len, back.len);
    for (expected.items, back) |x, y| try std.testing.expectEqualStrings(x, y);
}

const testgit = @import("../testing/git.zig");
const suite = @import("../testing/helpers.zig");
const cancel = @import("../testing/cancel.zig");
const lying_graph = @import("../testing/lying_graph.zig");

const test_who: object.Signature = .{ .name = "Fixture", .email = "fixture@example.com", .when_secs = 1_700_000_000, .offset_minutes = 0 };
const test_options: Options = .{ .who = test_who, .grants = .none };

/// Two repositories with the same history: git bisects one, this the other,
/// and everything either leaves is compared after each command.
const Twin = struct {
    env: std.process.Environ.Map,
    git: testgit.Repo,
    ours: testgit.Repo,
    repo: Repository,
    format: testgit.RefFormat,

    /// `shape` 0 is a line of commits; 1 has merges; 2 is a line in which
    /// every third commit also changes `p/x`. Both keep their refs in
    /// `format`. Both twins are copies of the history git built for the
    /// first twin of that shape and format, the same objects, refs and
    /// logs, for an index refresh each where building it again starts
    /// every git command once more; each runs at the date git's build
    /// ended at, as the twin it built did.
    fn init(gpa: Allocator, io: Io, t: *Twin, format: testgit.RefFormat, shape: u8) !void {
        t.format = format;
        const history = try builtHistory(io, format, shape);
        t.env = try testgit.datedEnv(gpa, history.ended);
        errdefer t.env.deinit();
        t.git = try testgit.Repo.copyOf(gpa, io, &history.repo);
        errdefer t.git.deinit();
        t.git.environ = &t.env;
        t.ours = try testgit.Repo.copyOf(gpa, io, &history.repo);
        errdefer t.ours.deinit();
        t.ours.environ = &t.env;
        t.repo = try Repository.open(gpa, io, t.ours.dir, .{});
    }

    fn deinit(t: *Twin, io: Io) void {
        t.repo.deinit(io);
        t.ours.deinit();
        t.git.deinit();
        t.env.deinit();
        t.* = undefined;
    }

    /// git's standard output for `bisect <args>`, up to and including a
    /// first bad commit's line.
    fn gitBisect(t: *Twin, io: Io, args: []const []const u8) ![]u8 {
        const gpa = t.git.gpa;
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.append(gpa, "bisect");
        try argv.appendSlice(gpa, args);
        var cap = try t.git.capture(io, argv.items);
        defer gpa.free(cap.stderr);
        // The `git show` after a first bad commit's line is left out, and
        // what `bisect run` prints after it kept.
        if (std.mem.find(u8, cap.stdout, " commit\ncommit ")) |at| {
            const end = at + " commit\n".len;
            const tail = if (std.mem.findPos(u8, cap.stdout, end, "\nbisect found first")) |t_at| cap.stdout[t_at + 1 ..] else "";
            const cut = try std.mem.concat(gpa, u8, &.{ cap.stdout[0..end], tail });
            gpa.free(cap.stdout);
            return cut;
        }
        return cap.stdout;
    }

    fn expectSameState(t: *Twin, io: Io) !void {
        const gpa = t.git.gpa;
        // The refs under `refs/bisect/`, and in a reftable the root refs,
        // records there, whose names and values git reads back are what
        // both must agree on: one `for-each-ref` a side.
        var refs_args: std.ArrayList([]const u8) = .empty;
        defer refs_args.deinit(gpa);
        try refs_args.append(gpa, "for-each-ref");
        if (t.format == .reftable) try refs_args.append(gpa, "--include-root-refs");
        try refs_args.appendSlice(gpa, &.{ "--format=%(refname) %(objectname)", "refs/bisect/" });
        for ([_][]const u8{ "BISECT_START", "BISECT_TERMS", "BISECT_NAMES", "BISECT_LOG", "BISECT_ANCESTORS_OK", "BISECT_FIRST_PARENT", ref_names.Root.bisect_expected_rev.name(), ref_names.Root.bisect_head.name(), "BISECT_RUN" }) |name| {
            if (t.format == .reftable and ref_names.isRootRef(name)) {
                try refs_args.append(gpa, name);
                continue;
            }
            const path = try gpa.print(".git/{s}", .{name});
            defer gpa.free(path);
            const a = t.git.readFile(io, path) catch |err| switch (err) {
                error.FileNotFound => try gpa.dupe(u8, "<missing>"),
                else => |e| return e,
            };
            defer gpa.free(a);
            const b = t.ours.readFile(io, path) catch |err| switch (err) {
                error.FileNotFound => try gpa.dupe(u8, "<missing>"),
                else => |e| return e,
            };
            defer gpa.free(b);
            if (std.mem.eql(u8, name, "BISECT_RUN")) {
                // git's ends with the `git show` of a first bad commit.
                const cut = std.mem.find(u8, a, " commit\ncommit ");
                try std.testing.expectEqualStrings(if (cut) |at| a[0 .. at + " commit\n".len] else a, b);
                continue;
            }
            std.testing.expectEqualStrings(a, b) catch |err| {
                std.log.err("{s} differs", .{name});
                return err;
            };
        }
        // `status --branch` says HEAD's commit (`branch.oid`, `rev-parse
        // HEAD`) and what HEAD names (`branch.head`, `symbolic-ref -q
        // HEAD`) in the status's own process, and the mode and object of
        // every index entry that is not that commit's.
        for ([_][]const []const u8{
            refs_args.items,
            &.{ "status", "--porcelain=v2", "--branch" },
            &.{ "reflog", "show", "--format=%H %gs", "HEAD" },
        }) |args| {
            const a = try gitOrFailed(io, &t.git, args);
            defer gpa.free(a);
            const b = try gitOrFailed(io, &t.ours, args);
            defer gpa.free(b);
            std.testing.expectEqualStrings(a, b) catch |err| {
                std.log.err("git {any} differs", .{args});
                return err;
            };
        }
    }

    /// Whether git's side is still bisecting: it has a commit it expects
    /// tested, in either ref format.
    fn gitExpects(t: *Twin, io: Io) !bool {
        const seen = try gitOrFailed(io, &t.git, &.{ "rev-parse", "--verify", "-q", ref_names.Root.bisect_expected_rev.name() });
        defer t.git.gpa.free(seen);
        return !std.mem.eql(u8, seen, "<failed>");
    }

    /// Which word the commit under test earns: bad from `first_bad` on.
    fn verdict(t: *Twin, io: Io, first_bad: usize, skip: []const usize, no_checkout: bool) ![]const u8 {
        const text = if (no_checkout) try t.git.run(io, &.{ "show", "BISECT_HEAD:n" }) else try t.git.readFile(io, "n");
        defer t.git.gpa.free(text);
        const n = decimal.digits(usize, std.mem.trim(u8, text, "\n")) orelse return error.TestUnexpectedResult;
        for (skip) |s| if (s == n) return "skip";
        return if (n >= first_bad) "bad" else "good";
    }
};

/// A history git built for the twins of one shape and ref format, kept for
/// the test process, and the date its last commit was made at. Built on
/// the page allocator: it outlives the test that first asked for it, whose
/// allocator checks for leaks. Tests run one at a time in the process.
const BuiltHistory = struct {
    format: testgit.RefFormat,
    shape: u8,
    repo: testgit.Repo,
    ended: i64,
};

var built_histories: std.ArrayList(BuiltHistory) = .empty;

/// The history of `shape` in `format` (`Twin.init`), built by git on first use.
fn builtHistory(io: Io, format: testgit.RefFormat, shape: u8) !*const BuiltHistory {
    for (built_histories.items) |*built| if (built.format == format and built.shape == shape) return built;
    const gpa = std.heap.page_allocator;
    var env = try testgit.datedEnv(gpa, 1_700_000_000);
    defer env.deinit();
    var r = try testgit.Repo.init(gpa, io, format.initArgs());
    errdefer r.deinit();
    r.environ = &env;
    var when: i64 = 1_700_000_000;
    var n: usize = 0;
    const commit = struct {
        fn f(i: Io, rr: *testgit.Repo, e: *std.process.Environ.Map, w: *i64, k: *usize, extra: []const u8) !void {
            w.* += 60;
            k.* += 1;
            try testgit.setDate(e, w.*);
            var buf: [32]u8 = undefined;
            try rr.writeFile(i, "n", try std.mem.print(&buf, "{d}\n", .{k.*}));
            if (extra.len != 0) try rr.writeFile(i, extra, extra);
            try rr.exec(i, &.{ "add", "-A" });
            var msg: [32]u8 = undefined;
            try rr.exec(i, &.{ "commit", "-q", "-m", try std.mem.print(&msg, "commit {d}", .{k.*}) });
        }
    }.f;
    for (0..6) |_| try commit(io, &r, &env, &when, &n, "");
    if (shape == 2) {
        for (0..12) |k| {
            if (k % 3 == 0) {
                var buf: [16]u8 = undefined;
                try r.writeFile(io, "p/x", try std.mem.print(&buf, "{d}\n", .{k}));
            }
            try commit(io, &r, &env, &when, &n, "");
        }
    }
    if (shape == 1) {
        // The side branch leaves `n` as it found it, so the merge
        // is clean and each commit there tests as its fork point.
        try r.exec(io, &.{ "checkout", "-q", "-b", "side", "HEAD~3" });
        for (0..4) |k| {
            when += 60;
            try testgit.setDate(&env, when);
            var buf: [32]u8 = undefined;
            try r.writeFile(io, "side", try std.mem.print(&buf, "{d}\n", .{k}));
            try r.exec(io, &.{ "add", "side" });
            try r.exec(io, &.{ "commit", "-q", "-m", try std.mem.print(&buf, "side {d}", .{k}) });
        }
        try r.exec(io, &.{ "checkout", "-q", "main" });
        for (0..3) |_| try commit(io, &r, &env, &when, &n, "");
        when += 60;
        try testgit.setDate(&env, when);
        try r.exec(io, &.{ "merge", "-q", "--no-ff", "-m", "merge side", "side" });
    }
    for (0..10) |_| try commit(io, &r, &env, &when, &n, "");
    r.environ = null;
    try built_histories.append(gpa, .{ .format = format, .shape = shape, .repo = r, .ended = when });
    return &built_histories.items[built_histories.items.len - 1];
}

fn gitOrFailed(io: Io, r: *testgit.Repo, args: []const []const u8) ![]u8 {
    r.report_failures = false;
    defer r.report_failures = true;
    return r.run(io, args) catch |err| switch (err) {
        error.GitFailed => r.gpa.dupe(u8, "<failed>"),
        else => |e| e,
    };
}

fn expectReport(t: *Twin, io: Io, git_args: []const []const u8, report: anytype) !void {
    const expected = try t.gitBisect(io, git_args);
    defer t.git.gpa.free(expected);
    var r = report catch |err| {
        std.log.err("bisect {any}: {t}; git said:\n{s}", .{ git_args, err, expected });
        return err;
    };
    defer r.deinit();
    std.testing.expectEqualStrings(expected, r.text) catch |err| {
        std.log.err("bisect {any} differs", .{git_args});
        return err;
    };
    try t.expectSameState(io);
}

const Case = struct { shape: u8, first_bad: usize, skip: []const usize = &.{}, start: []const []const u8 };

test "a bisection steps through the commits git steps through, with git's state, logs and checkouts" {
    try bisectLikeGit(.{ .shape = 0, .first_bad = 7, .start = &.{ "HEAD", "HEAD~15" } });
}

test "a bisection writes the files of the commits it steps to through the filters it is given, as git's does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const clean = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "upper");
    defer gpa.free(clean);
    const smudge = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "lower");
    defer gpa.free(smudge);
    var t: Twin = undefined;
    try Twin.init(gpa, io, &t, .files, 0);
    defer t.deinit(io);
    for ([_]*testgit.Repo{ &t.git, &t.ours }) |r| {
        try r.setConfig(io, "filter.up.clean", clean);
        try r.setConfig(io, "filter.up.smudge", smudge);
        try r.setConfig(io, "filter.up.required", "true");
        try r.writeFile(io, ".gitattributes", "*.up filter=up\n");
        for ([_][]const u8{ "one\n", "two\n", "three\n", "four\n" }) |text| {
            try r.writeFile(io, "a.up", text);
            try r.exec(io, &.{ "add", "-A" });
            try r.exec(io, &.{ "commit", "-q", "-m", "filtered" });
        }
    }
    var repo = try Repository.open(gpa, io, t.ours.dir, .{});
    defer repo.deinit(io);
    var drivers = try repo.loadFilters(io, .{});
    defer drivers.deinit(io);
    for ([_]@FieldType(Grants, "filters"){ .{ .drivers = &drivers }, .configured }) |filters| {
        const options: Options = .{ .who = test_who, .grants = .{ .programs = .{ .environ = &t.env }, .hooks = null, .filters = filters } };
        try expectReport(&t, io, &.{ "start", "HEAD", "HEAD~4" }, start(gpa, io, &repo, &.{ "HEAD", "HEAD~4" }, options));
        const stepped = try t.ours.readFile(io, "a.up");
        defer gpa.free(stepped);
        try std.testing.expectEqualStrings("two\n", stepped);
        try expectReport(&t, io, &.{"reset"}, reset(gpa, io, &repo, null, options));
        const back = try t.ours.readFile(io, "a.up");
        defer gpa.free(back);
        try std.testing.expectEqualStrings("four\n", back);
    }
}

test "a bisection with skipped commits steps away from them as git does" {
    try bisectLikeGit(.{ .shape = 0, .first_bad = 12, .skip = &.{ 8, 9, 12, 13 }, .start = &.{ "HEAD", "HEAD~15" } });
}

test "a bisection without a checkout moves BISECT_HEAD as git does" {
    try bisectLikeGit(.{ .shape = 0, .first_bad = 3, .start = &.{ "--no-checkout", "HEAD", "HEAD~15" } });
}

test "a bisection in terms of its own speaks them as git does" {
    try bisectLikeGit(.{ .shape = 0, .first_bad = 9, .start = &.{ "--term-new=broken", "--term-old=fine", "HEAD", "HEAD~15" } });
}

test "a bisection through merges weighs every commit as git does" {
    try bisectLikeGit(.{ .shape = 1, .first_bad = 14, .start = &.{ "HEAD", "HEAD~12" } });
}

test "a good commit off the bad one's history has its merge base tested first, as git does" {
    try bisectLikeGit(.{ .shape = 1, .first_bad = 5, .start = &.{ "HEAD", "side~2" } });
}

test "a first-parent bisection with skips steps as git's does" {
    try bisectLikeGit(.{ .shape = 1, .first_bad = 14, .skip = &.{ 15, 16 }, .start = &.{ "--first-parent", "HEAD", "HEAD~12" } });
}

test "a bisection from two good commits steps as git's does" {
    try bisectLikeGit(.{ .shape = 1, .first_bad = 8, .start = &.{ "HEAD", "side", "HEAD~14" } });
}

fn isHeadRelative(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "HEAD") or std.mem.startsWith(u8, arg, "HEAD~");
}

/// One bisection, run by git in one twin and by this in the other, every
/// step compared, then its log replayed and the whole reset.
fn bisectLikeGit(case: Case) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // The builtin bisect of git 2.40, whose messages and log are these.
    for (try testgit.refFormats(gpa, io)) |format| {
        errdefer std.log.err("in the {t} ref format", .{format});
        var t: Twin = undefined;
        try Twin.init(gpa, io, &t, format, case.shape);
        defer t.deinit(io);
        var start_args: std.ArrayList([]const u8) = .empty;
        defer start_args.deinit(gpa);
        var revisions: std.heap.ArenaAllocator = .init(gpa);
        defer revisions.deinit();
        try start_args.append(gpa, "start");
        // HEAD moves while bisect runs; the replay log needs stable names,
        // each HEAD-relative one's from one rev-parse.
        var relative: std.ArrayList([]const u8) = .empty;
        defer relative.deinit(gpa);
        try relative.append(gpa, "rev-parse");
        for (case.start) |arg| if (isHeadRelative(arg)) try relative.append(gpa, arg);
        const named = try t.git.run(io, relative.items);
        defer gpa.free(named);
        var oids = std.mem.tokenizeScalar(u8, named, '\n');
        for (case.start) |arg| {
            if (isHeadRelative(arg)) {
                const oid = oids.next() orelse return error.TestUnexpectedResult;
                try start_args.append(gpa, try revisions.allocator().dupe(u8, oid));
            } else try start_args.append(gpa, arg);
        }
        try expectReport(&t, io, start_args.items, start(gpa, io, &t.repo, start_args.items[1..], test_options));
        const no_checkout = case.start[0][2] == 'n';
        const renamed = std.mem.startsWith(u8, case.start[0], "--term");
        var steps: usize = 0;
        while (steps < 20) : (steps += 1) {
            if (!try t.gitExpects(io)) break;
            const log_text = try t.git.readFile(io, ".git/BISECT_LOG");
            defer gpa.free(log_text);
            if (std.mem.find(u8, log_text, "first '") != null or std.mem.find(u8, log_text, "only skipped") != null) break;
            var word = try t.verdict(io, case.first_bad, case.skip, no_checkout);
            if (renamed) word = if (std.mem.eql(u8, word, "bad")) "broken" else if (std.mem.eql(u8, word, "good")) "fine" else word;
            try expectReport(&t, io, &.{word}, mark(gpa, io, &t.repo, .{ .state = word, .revs = &.{} }, test_options));
        }
        // Replay from the completed bisection, as git 2.56 does without
        // first restoring the original HEAD, then reset both twins.
        const recorded = try log(gpa, io, &t.repo);
        defer gpa.free(recorded);
        try t.git.writeFile(io, ".git/replay.log", recorded);
        try expectReport(&t, io, &.{ "replay", ".git/replay.log" }, replay(gpa, io, &t.repo, recorded, test_options));
        try expectReport(&t, io, &.{"reset"}, reset(gpa, io, &t.repo, null, test_options));
    }
}

test "a bisection limited by a pathspec tests only the commits that change it, as git's does" {
    try bisectLikeGit(.{ .shape = 2, .first_bad = 14, .start = &.{ "HEAD", "HEAD~25", "--", "p" } });
}

test "pathspecs without a double dash are recorded from two on, as git records them" {
    try bisectLikeGit(.{ .shape = 2, .first_bad = 11, .start = &.{ "HEAD", "HEAD~25", "p", "n" } });
    try bisectLikeGit(.{ .shape = 2, .first_bad = 11, .start = &.{ "HEAD", "HEAD~25", "p" } });
}

test "a pathspec bisection through a merge follows the side that changed the path, as git's does" {
    try bisectLikeGit(.{ .shape = 1, .first_bad = 1, .start = &.{ "HEAD", "HEAD~14", "--", "side" } });
    try bisectLikeGit(.{ .shape = 1, .first_bad = 14, .skip = &.{15}, .start = &.{ "--first-parent", "HEAD", "HEAD~14", "--", "n" } });
}

test "bisect run tests each commit with the command, as git's does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            // The builtin bisect of git 2.40, whose messages and log are these.
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var t: Twin = undefined;
            try Twin.init(gpa, io, &t, format, 1);
            defer t.deinit(io);
            var env = try testgit.programEnviron(gpa);
            defer env.deinit();
            const script = "n=$(cat n); if [ $n -eq 13 ]; then exit 125; fi; [ $n -lt 12 ]";
            try expectReport(&t, io, &.{ "start", "HEAD", "HEAD~16" }, start(gpa, io, &t.repo, &.{ "HEAD", "HEAD~16" }, test_options));
            // No permission to run the command: nothing is tested or written.
            try expect.failure(error.ProgramsNotGranted, run(gpa, io, &t.repo, &.{ "sh", "-c", script }, .{ .who = test_who, .grants = .none }));
            try t.expectSameState(io);
            try expectReport(&t, io, &.{ "run", "sh", "-c", script }, run(gpa, io, &t.repo, &.{ "sh", "-c", script }, .{ .who = test_who, .grants = .{ .programs = .{ .environ = &env }, .hooks = null, .filters = .none } }));
        }
    }.inFormat);
}

test "a command that comes to be missing in a later run of bisect run is tried on a good commit, as git tries it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var t: Twin = undefined;
    try Twin.init(gpa, io, &t, .files, 0);
    defer t.deinit(io);
    var env = try testgit.programEnviron(gpa);
    defer env.deinit();
    // The first commits tested answer for themselves; the early ones, the
    // good one among them, as a shell with no such command does.
    const script = "n=$(cat n); [ $n -ge 4 ] && exit 1; exit 127";
    try expectReport(&t, io, &.{ "start", "HEAD", "HEAD~15" }, start(gpa, io, &t.repo, &.{ "HEAD", "HEAD~15" }, test_options));
    var theirs = try t.git.capture(io, &.{ "bisect", "run", "sh", "-c", script });
    defer theirs.deinit(gpa);
    try expect.equal(1, theirs.code);
    try std.testing.expect(std.mem.find(u8, theirs.stdout, "\nrunning 'sh' '-c'") != null);
    try expect.failure(error.RunFailed, run(gpa, io, &t.repo, &.{ "sh", "-c", script }, .{ .who = test_who, .grants = .{ .programs = .{ .environ = &env }, .hooks = null, .filters = .none } }));
    try t.expectSameState(io);
}

test "a revision that cannot be read for want of memory is not a bad one" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    try git.exec(io, &.{ "tag", "-a", "-m", "one", "v1" });
    var at: usize = 0;
    while (true) : (at += 1) {
        var failing: std.testing.FailingAllocator = .init(gpa, .{});
        var repo = try Repository.open(failing.allocator(), io, git.dir, .{});
        defer repo.deinit(io);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var out: std.ArrayList(u8) = .empty;
        var c = begin(failing.allocator(), io, &repo, test_options, &arena, &out);
        defer c.deinit();
        failing.fail_index = failing.alloc_index + at;
        if (c.commitOf("v1")) |_| {
            if (!failing.has_induced_failure) break;
        } else |err| try expect.equal(error.OutOfMemory, err);
    }
    try std.testing.expect(at != 0);
}

test "a bisection goes on where a commit-graph makes a commit its own ancestor" {
    const io = std.testing.io;
    var git = try lying_graph.forked(3, .levels);
    defer git.deinit();
    // The oldest commit to test has the newest for a second parent.
    try lying_graph.lie(&git, "main~2", .second_parent, try lying_graph.positionOf(&git, "main"));
    const Asked = struct {
        fn run(task_io: Io, r: *testgit.Repo) !void {
            const gpa = std.testing.allocator;
            var repo = try Repository.open(gpa, task_io, r.dir, .{});
            defer repo.deinit(task_io);
            var report = try start(gpa, task_io, &repo, &.{ "--no-checkout", "main", "main~3" }, test_options);
            defer report.deinit();
            try expect.equal(@as(std.meta.Tag(Step), .testing), std.meta.activeTag(report.step));
        }
    };
    try cancel.expectEnds(io, 10_000, Asked.run, .{&git});
}

test "bisect run goes on past every commit it skips, as git's does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = try testgit.programEnviron(gpa);
    defer env.deinit();
    const grants: Grants = .{ .programs = .{ .environ = &env }, .hooks = null, .filters = .none };
    for ([_][]const u8{
        // One of three skipped, and the first bad one found between two of them.
        "n=$(cat n); [ $((n % 3)) -ne 1 ] || exit 125; [ $n -lt 12 ]",
        // All of them: only skipped ones are left.
        "exit 125",
    }, [_]bool{ false, true }) |script, only_skipped| {
        var t: Twin = undefined;
        try Twin.init(gpa, io, &t, .files, 1);
        defer t.deinit(io);
        try expectReport(&t, io, &.{ "start", "HEAD", "HEAD~16" }, start(gpa, io, &t.repo, &.{ "HEAD", "HEAD~16" }, test_options));
        const asked = run(gpa, io, &t.repo, &.{ "sh", "-c", script }, .{ .who = test_who, .grants = grants });
        const theirs = try gitOrFailed(io, &t.git, &.{ "bisect", "run", "sh", "-c", script });
        gpa.free(theirs);
        if (asked) |found| {
            var report = found;
            report.deinit();
            try std.testing.expect(!only_skipped);
        } else |err| try expect.equal(error.RunCannotContinue, err);
        try t.expectSameState(io);
    }
}

test "bisect run ends where a commit-graph makes a commit its own ancestor" {
    const io = std.testing.io;
    var git = try lying_graph.forked(3, .levels);
    defer git.deinit();
    try lying_graph.lie(&git, "main~2", .second_parent, try lying_graph.positionOf(&git, "main"));
    const Asked = struct {
        fn run(task_io: Io, r: *testgit.Repo) !void {
            const gpa = std.testing.allocator;
            var env = try testgit.programEnviron(gpa);
            defer env.deinit();
            var repo = try Repository.open(gpa, task_io, r.dir, .{});
            defer repo.deinit(task_io);
            var report = try start(gpa, task_io, &repo, &.{ "--no-checkout", "main", "main~3" }, test_options);
            report.deinit();
            // Every commit is bad.
            try expect.failure(error.CommitAncestryCycle, ErrorNamespace.run(gpa, task_io, &repo, &.{ "exit", "1" }, .{ .who = test_who, .grants = .{ .programs = .{ .environ = &env }, .hooks = null, .filters = .none } }));
        }
    };
    try cancel.expectEnds(io, 30_000, Asked.run, .{&git});
}

test "bisect refuses what git refuses" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var u: Twin = undefined;
            try Twin.init(gpa, io, &u, format, 0);
            defer u.deinit(io);
            try expect.failure(error.NotBisecting, mark(gpa, io, &u.repo, .{ .state = "good", .revs = &.{} }, test_options));
            try expect.failure(error.UnrecognizedOption, start(gpa, io, &u.repo, &.{"--bogus"}, test_options));
            try expect.failure(error.InvalidTerm, start(gpa, io, &u.repo, &.{ "--term-new=skip", "HEAD" }, test_options));
            // On a branch that comes back to itself.
            try u.ours.exec(io, &.{ "symbolic-ref", "refs/heads/circle", "refs/heads/circle" });
            try u.ours.exec(io, &.{ "symbolic-ref", "HEAD", "refs/heads/circle" });
            try expect.failure(error.BadHead, start(gpa, io, &u.repo, &.{}, test_options));
        }
    }.inFormat);
}

/// Whether nothing of a bisection is left in relic's twin.
fn expectNoBisection(io: Io, t: *Twin) !void {
    const left = try gitOrFailed(io, &t.ours, &.{ "for-each-ref", "refs/bisect/" });
    defer t.ours.gpa.free(left);
    try std.testing.expectEqualStrings("", left);
    for ([_]ref_names.Root{ .bisect_head, .bisect_expected_rev }) |root| {
        try std.testing.expect(try t.repo.refStore().root().read(t.ours.gpa, io, root) == null);
    }
    try expectNoFiles(io, t);
}

/// Whether relic's twin has none of a bisection's files, its refs aside:
/// the files format keeps two of them beside the files.
fn expectNoFiles(io: Io, t: *Twin) !void {
    const git_dir = try t.ours.dir.openDir(io, ".git", .{ .iterate = true });
    defer git_dir.close(io);
    var it = git_dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "BISECT_") or ref_names.isRootRef(entry.name)) continue;
        std.log.err("{s} is left", .{entry.name});
        return error.TestUnexpectedResult;
    }
}

/// A start in relic's twin whose refs and files are there to take back.
fn begun(io: Io, t: *Twin) !void {
    var report = try start(std.testing.allocator, io, &t.repo, &.{ "--no-checkout", "main", "main~3" }, test_options);
    report.deinit();
}

fn takeBackStart(io: Io, t: *Twin) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var out: std.ArrayList(u8) = .empty;
    var c = begin(std.testing.allocator, io, &t.repo, test_options, &arena, &out);
    defer c.deinit();
    return undo.takeBack(io, null, Unstart{ .c = &c });
}

/// Cancels one step in `every.count` of the undo, from step `every.index`,
/// until one lies past its last: the tests of one count have every step.
fn cancelUndo(every: shakedown.Shard) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for (try testgit.refFormats(gpa, io)) |format| {
        errdefer std.log.err("in the {t} ref format", .{format});
        var t: Twin = undefined;
        try Twin.init(gpa, io, &t, format, 0);
        defer t.deinit(io);
        const faults = try shakedown.FaultIo.init(gpa, io, .{ .trace = .all });
        defer faults.deinit();
        const canceled = faults.io();
        var step: u32 = every.index + 1;
        var landed: usize = 0;
        while (true) : (step += every.count) {
            errdefer std.log.err("canceled at step {d}", .{step});
            try begun(io, &t);
            const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .n = step } }, .fault = .cancel, .times = 1 }};
            try faults.setPlan(&plan);
            faults.reset();
            try takeBackStart(canceled, &t);
            const fired = faults.fired();
            if (fired.len == 0) {
                // Past the undo's last step: the next call, this test's
                // own, would meet the cancel.
                try expectNoBisection(io, &t);
                break;
            }
            // One planned where cancels are blocked never lands.
            const lands = for (faults.trace().records()) |record| {
                if (record.step == fired[0].step) break switch (record.event.outcome) {
                    .err => |err| err == error.Canceled,
                    .ok => false,
                };
            } else false;
            const waits = if (canceled.checkCancel()) |_| false else |_| true;
            try expect.equal(lands, waits);
            try expectNoBisection(io, &t);
            landed += @intFromBool(lands);
        }
        // The refs' step and each of the files' was canceled.
        try std.testing.expect(landed > 8 / every.count);
        if (format == .reftable) try testgit.expectTablesListed(io, t.ours.dir);
    }
}

test "a cancel at any step of taking back a bisect start leaves none of it, and is not dropped, 1 of 4" {
    try cancelUndo(try testing_io.rangeOf(@src(), @embedFile("bisect.zig")));
}

test "a cancel at any step of taking back a bisect start leaves none of it, and is not dropped, 2 of 4" {
    try cancelUndo(try testing_io.rangeOf(@src(), @embedFile("bisect.zig")));
}

test "a cancel at any step of taking back a bisect start leaves none of it, and is not dropped, 3 of 4" {
    try cancelUndo(try testing_io.rangeOf(@src(), @embedFile("bisect.zig")));
}

test "a cancel at any step of taking back a bisect start leaves none of it, and is not dropped, 4 of 4" {
    try cancelUndo(try testing_io.rangeOf(@src(), @embedFile("bisect.zig")));
}

test "a bisect start whose commit cannot be checked out is taken back though the task is canceled" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var t: Twin = undefined;
            try Twin.init(gpa, io, &t, format, 0);
            defer t.deinit(io);
            try t.ours.writeFile(io, "n", "changed\n");
            // A start removes the log once before it writes its own, and
            // once more to take that back.
            const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirDeleteFile, .n = 2, .path = .{ .suffix = "BISECT_LOG" } } }, .fault = .cancel, .times = 1 }};
            const faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
            defer faults.deinit();
            const canceled = faults.io();
            if (start(gpa, canceled, &t.repo, &.{ "HEAD", "HEAD~3" }, test_options)) |started| {
                var report = started;
                report.deinit();
                return error.TestExpectedError;
            } else |err| try std.testing.expect(err != error.Canceled);
            try expect.equal(@as(usize, 1), faults.fired().len);
            try expect.failure(error.Canceled, canceled.checkCancel());
            try expectNoBisection(io, &t);
        }
    }.inFormat);
}

test "taking back a canceled bisect start waits no longer than git's default for a held lock, and a reset clears what is left" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var t: Twin = undefined;
            try Twin.init(gpa, io, &t, format, 0);
            defer t.deinit(io);
            const store = t.repo.refStore();
            store.configureLocks(.{ .packed_refs = .{ .wait = .max }, .loose = .{ .wait = .max } });
            var stack = store.reftableOptions();
            stack.lock = .{ .wait = .max };
            store.configureReftable(stack);
            try begun(io, &t);
            // Another writer has the lock, and the cancel comes as the undo
            // waits for it.
            const held = switch (format) {
                .files => ".git/refs/bisect/bad.lock",
                .reftable => ".git/reftable/tables.list.lock",
            };
            try t.ours.writeFile(io, held, "");
            const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .sleep, .n = 1 } }, .fault = .cancel, .times = 1 }};
            const faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
            defer faults.deinit();
            const canceled = faults.io();
            try expect.failure(error.LockHeld, takeBackStart(canceled, &t));
            try expect.failure(error.Canceled, canceled.checkCancel());
            try expectNoFiles(io, &t);
            try std.testing.expect(try store.readOid(gpa, io, "refs/bisect/bad") != null);
            try t.ours.dir.deleteFile(io, held);
            var report = try reset(gpa, io, &t.repo, null, test_options);
            defer report.deinit();
            try expectNoBisection(io, &t);
        }
    }.inFormat);
}

test "a hook that refuses a bisection's refs their deletion keeps the refs and the files, as git's does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            const Command = enum { start, reset, undo };
            for ([_]Command{ .start, .reset, .undo }) |command| {
                errdefer std.log.err("in the {t} ref format, at the {t}", .{ format, command });
                var t: Twin = undefined;
                try Twin.init(gpa, io, &t, format, 0);
                defer t.deinit(io);
                const asked = [_][]const u8{ "HEAD", "HEAD~3" };
                if (command != .undo) try expectReport(&t, io, &.{ "start", "HEAD", "HEAD~3" }, start(gpa, io, &t.repo, &asked, test_options));
                for ([_]*testgit.Repo{ &t.git, &t.ours }) |r| {
                    try testgit.fixtureHook(gpa, io, r.dir, ".git/hooks/reference-transaction", "refuse_deletion", "refs/bisect/");
                    // The commit to test cannot be checked out over it.
                    if (command == .undo) try r.writeFile(io, "n", "changed\n");
                }
                var environ = try testgit.programEnviron(gpa);
                defer environ.deinit();
                var runner = try t.repo.hookRunner(io, .{ .environ = &environ }, .{ .output = .ignore });
                defer runner.deinit();
                const options: Options = .{ .who = test_who, .grants = .{ .programs = null, .hooks = &runner, .filters = .none } };
                const said = try gitOrFailed(io, &t.git, switch (command) {
                    .start, .undo => &.{ "-c", "core.hooksPath=.git/hooks", "bisect", "start", "HEAD", "HEAD~3" },
                    .reset => &.{ "-c", "core.hooksPath=.git/hooks", "bisect", "reset" },
                });
                defer gpa.free(said);
                try std.testing.expectEqualStrings("<failed>", said);
                const result = switch (command) {
                    .start, .undo => start(gpa, io, &t.repo, &asked, options),
                    .reset => reset(gpa, io, &t.repo, null, options),
                };
                if (result) |_| return error.TestExpectedError else |err| {
                    // An undo's refusal is not what its start reports.
                    if ((err == error.HookRejected) != (command != .undo)) return err;
                }
                for ([_][]const u8{ "BISECT_LOG", "BISECT_NAMES", "BISECT_START", "BISECT_TERMS" }) |name| {
                    gpa.free((try state_file.read(gpa, io, t.repo.gitDirectory(), name)) orelse return error.TestUnexpectedResult);
                }
                try std.testing.expect(try t.repo.refStore().readOid(gpa, io, "refs/bisect/bad") != null);
                try t.expectSameState(io);
            }
        }
    }.inFormat);
}

test "bisect waits for good and bad commits, and skips a range, as git does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            // The builtin bisect of git 2.40, whose messages and log are these.
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var t: Twin = undefined;
            try Twin.init(gpa, io, &t, format, 0);
            defer t.deinit(io);
            // Waiting for both, then for a good commit.
            try expectReport(&t, io, &.{"start"}, start(gpa, io, &t.repo, &.{}, test_options));
            try expectReport(&t, io, &.{ "bad", "HEAD" }, mark(gpa, io, &t.repo, .{ .state = "bad", .revs = &.{"HEAD"} }, test_options));
            try expect.failure(error.TooManyBadRevisions, mark(gpa, io, &t.repo, .{ .state = "bad", .revs = &.{ "HEAD", "HEAD~1" } }, test_options));
            try expectReport(&t, io, &.{ "good", "HEAD~4", "HEAD~6" }, mark(gpa, io, &t.repo, .{ .state = "good", .revs = &.{ "HEAD~4", "HEAD~6" } }, test_options));
            try expectReport(&t, io, &.{ "skip", "HEAD~3..HEAD~1" }, mark(gpa, io, &t.repo, .{ .state = "skip", .revs = &.{"HEAD~3..HEAD~1"} }, test_options));
        }
    }.inFormat);
}

test "a skip of any range skips the commits git rev-list gives, as git does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            // Two dots inside a search part nothing: git walks the commit found.
            for ([_][]const u8{ "side...HEAD~8", "HEAD~8..", "HEAD^{/commi..7}" }) |range| {
                var t: Twin = undefined;
                try Twin.init(gpa, io, &t, format, 1);
                defer t.deinit(io);
                try expectReport(&t, io, &.{ "start", "HEAD", "HEAD~14" }, start(gpa, io, &t.repo, &.{ "HEAD", "HEAD~14" }, test_options));
                try expectReport(&t, io, &.{ "skip", range }, mark(gpa, io, &t.repo, .{ .state = "skip", .revs = &.{range} }, test_options));
            }
        }
    }.inFormat);
}

test "skipping a range holds each commit's lines of the log once" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const skipped = 200;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(gpa);
    for (1..skipped + 11) |mark_number| {
        try stream.print(gpa, "commit refs/heads/main\nmark :{d}\ncommitter A <a@b> {d} +0000\ndata 0\n", .{ mark_number, 1_700_000_000 + mark_number * 60 });
        if (mark_number > 1) try stream.print(gpa, "from :{d}\n", .{mark_number - 1});
        try stream.append(gpa, '\n');
    }
    try stream.appendSlice(gpa, "done\n");
    gpa.free(try r.runInput(io, &.{ "fast-import", "--quiet", "--done" }, stream.items));
    try r.exec(io, &.{ "reset", "-q", "--hard" });

    var repo = try Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    var range_buf: [64]u8 = undefined;
    const range = try std.mem.print(&range_buf, "main~{d}..main~5", .{5 + skipped});
    var first_buf: [32]u8 = undefined;
    const first = try std.mem.print(&first_buf, "main~{d}", .{9 + skipped});
    var started = try start(gpa, io, &repo, &.{ "main", first }, test_options);
    started.deinit();
    var report = try mark(gpa, io, &repo, .{ .state = "skip", .revs = &.{range} }, test_options);
    defer report.deinit();
    const held = (try state_file.read(gpa, io, repo.gitDirectory(), "BISECT_LOG")).?;
    defer gpa.free(held);
    try expect.equal(@as(usize, skipped), std.mem.count(u8, held, "git bisect skip "));
    // The log each commit adds to is not held again for each.
    try std.testing.expect(report.arena.queryCapacity() < skipped * held.len / 4);
}

test "a bisection told to reset when it finds the commit goes back as git 2.56's does" {
    try resetWhenFoundLikeGit("--reset-when-found");
}

test "a bisection told to reset to what it found goes there as git 2.56's does" {
    try resetWhenFoundLikeGit("--reset-when-found=found");
}

test "a reset when found is refused without a checkout and to nowhere" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var t: Twin = undefined;
            try Twin.init(gpa, io, &t, format, 0);
            defer t.deinit(io);
            try expect.failure(error.ResetWhenFoundWithoutCheckout, start(gpa, io, &t.repo, &.{ "--reset-when-found", "--no-checkout", "HEAD" }, test_options));
            try expect.failure(error.InvalidResetWhenFound, start(gpa, io, &t.repo, &.{"--reset-when-found=elsewhere"}, test_options));
        }
    }.inFormat);
}

fn resetWhenFoundLikeGit(option: []const u8) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for (try testgit.refFormats(gpa, io)) |format| {
        errdefer std.log.err("in the {t} ref format", .{format});
        var t: Twin = undefined;
        try Twin.init(gpa, io, &t, format, 0);
        defer t.deinit(io);
        try expectReport(&t, io, &.{ "start", option, "HEAD", "HEAD~3" }, start(gpa, io, &t.repo, &.{ option, "HEAD", "HEAD~3" }, test_options));
        for (0..3) |_| {
            if (!try t.gitExpects(io)) break;
            const word = try t.verdict(io, 14, &.{}, false);
            try expectReport(&t, io, &.{word}, mark(gpa, io, &t.repo, .{ .state = word, .revs = &.{} }, test_options));
        }
    }
}

// The input seam's own tests, reached from here as preflight's test imports ask.
test {
    _ = @import("input.zig");
}
