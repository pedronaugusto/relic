//! relic beside the real git: a repository is drawn (`compare/state.zig`)
//! and made twice (`compare/twin.zig`), an operation is drawn
//! (`compare/operation.zig`), git runs it in one and relic in the other,
//! and what is left is compared (`compare/left.zig`): the working tree's
//! bytes and modes, the index, the refs, their logs, what is under way, and
//! success against refusal.
//!
//! Beside git's answer stands a rule that asks git nothing: no content of
//! the person's disappears without force (`compare/kept.zig`). Where relic
//! refuses on purpose what git does is a list (`compare/on_purpose.zig`).
//!
//! A failure is shrunk and printed as the steps a person types to see it,
//! with `SHAKEDOWN_TAPE` to run that case alone. `SHAKEDOWN_SEED` and
//! `SHAKEDOWN_CASES` set what is drawn, and `-Dlong-comparison` runs many
//! times the cases, for a run with a longer `--test-timeout`.

const std = @import("std");
const builtin = @import("builtin");
const shakedown = @import("shakedown");
const testgit = @import("git.zig");
const testing_io = @import("io.zig");
const drawn = @import("compare/state.zig");
const twins = @import("compare/twin.zig");
const operation = @import("compare/operation.zig");
const lefts = @import("compare/left.zig");
const kept = @import("compare/kept.zig");
const on_purpose = @import("compare/on_purpose.zig");
const Repository = @import("../repo/repo.zig").Repository;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const gen = shakedown.gen;
const Ended = operation.Ended;
const Left = lefts.Left;
const Op = operation.Op;
const State = drawn.State;
const Twin = twins.Twin;

/// Whether this run takes the long form: `-Dlong-comparison` hands the
/// tests' run this name.
fn isLong() bool {
    var path: [Io.Dir.max_path_bytes]u8 = undefined;
    return testgit.runGiven("RELIC_LONG_COMPARISON", &path) != null;
}

/// How many cases a test draws. git's process starts are what one costs,
/// about twenty, and Windows is several times as slow at them.
fn caseCount(short: u32) u32 {
    if (isLong()) return 400;
    return @intCast(testgit.corpusCases(if (builtin.target.os.tag == .windows) @max(3, short / 3) else short));
}

const Comparison = struct {
    bench: twins.Bench,
    group: operation.Group,
    /// How many faults a case of the last test tries.
    faults: u32,

    fn init(c: *Comparison, group: operation.Group) !void {
        c.* = .{ .bench = undefined, .group = group, .faults = if (isLong()) 8 else 1 };
        try c.bench.init(testing.io);
    }

    fn deinit(c: *Comparison) void {
        c.bench.deinit();
    }
};

/// The ref format is drawn first, so a run in one format alone draws other
/// repositories from the same seeds than a run in both. The hardened run
/// (reftable) and ReleaseFast's (files) are kept so: each sees some the
/// others do not. `-Dref-formats` draws a run's again anywhere.
///
/// `short` cases, or the long form's. A shrink's replays cost what a case
/// does, so they are few.
fn drawing(short: u32, seed: u64) shakedown.CheckOptions {
    return .{
        .cases = caseCount(short),
        .seed = seed,
        .max_shrink_runs = if (isLong()) 1000 else 100,
        .fuzz = false,
    };
}

/// The two repositories of a case and what each holds now.
const Pair = struct {
    bench: *twins.Bench,
    state: State,
    theirs: Twin,
    ours: Twin,
    theirs_now: Left = undefined,
    ours_now: Left = undefined,

    fn init(p: *Pair, bench: *twins.Bench, case: *shakedown.Case, state: State) !void {
        const io = testing.io;
        var script: twins.Script = .{ .arena = case.gpa };
        p.* = .{ .bench = bench, .state = state, .theirs = undefined, .ours = undefined };
        p.theirs = try bench.make(case.gpa, io, &p.state, &script);
        errdefer p.theirs.deinit(io);
        case.note("in an empty directory:\n{s}", .{script.text.items});
        p.ours = try bench.again(case.gpa, io, &p.state, &p.theirs);
        errdefer p.ours.deinit(io);
        try p.look(case.gpa, false);
    }

    fn deinit(p: *Pair) void {
        p.ours.deinit(testing.io);
        p.theirs.deinit(testing.io);
    }

    fn look(p: *Pair, arena: Allocator, everything: bool) !void {
        p.theirs_now = try lefts.read(arena, testing.io, &p.theirs, everything);
        p.ours_now = try lefts.read(arena, testing.io, &p.ours, everything);
    }

    /// `op` by git in one and by relic in the other, compared. relic runs
    /// on `handle`, or opens the repository for this alone. Null where it
    /// ended in a difference that is meant, after which the two are
    /// no longer the same.
    fn step(p: *Pair, case: *shakedown.Case, op: Op, handle: ?*Repository) !?Ended {
        const io = testing.io;
        const arena = case.gpa;
        const before = p.ours_now;
        const theirs_before = p.theirs_now;
        const typed = try op.typed(arena);
        var script: twins.Script = .{ .arena = arena };
        // What every case's configuration has, and only this reads.
        if (op == .gc) {
            try script.git(&.{ "config", "gc.reflogExpire", "never" });
            try script.git(&.{ "config", "gc.reflogExpireUnreachable", "never" });
        }
        try script.git(typed);
        case.note("{s}", .{std.mem.trimEnd(u8, script.text.items, "\n")});

        const said = try p.theirs.repo.capture(io, typed);
        var why: ?anyerror = null;
        const answered: Ended = (if (handle) |repo|
            op.run(testing.allocator, io, repo, p.bench.grants())
        else
            runAlone(op, io, p.ours.repo.dir, p.bench)) catch |err| refused: {
            if (err == error.OutOfMemory) return err;
            why = err;
            break :refused .refused;
        };
        try p.look(arena, op.isMaintenance());
        const git: Ended = if (said.code == 0) .done else operation.stoppedOrRefused(&theirs_before, &p.theirs_now);
        const relic: Ended = if (answered == .done) .done else operation.stoppedOrRefused(&before, &p.ours_now);
        case.note("git: {t} ({d}) {s}", .{ git, said.code, std.mem.trimEnd(u8, said.stderr, "\n") });
        if (why) |err| case.note("relic: {t}, {t}", .{ relic, err }) else case.note("relic: {t}", .{relic});

        const met: on_purpose.Met = .{
            .state = &p.state,
            .op = op,
            .before = &before,
            .theirs = &p.theirs_now,
            .ours = &p.ours_now,
            .git = git,
            .relic = relic,
            .why = why,
            .said = said.stderr,
        };
        if (try kept.lost(case, .{
            .state = &p.state,
            .before = &before,
            .after = &p.ours_now,
            .model = &p.theirs_now,
            .gives = op.gives(),
        })) return error.ContentLost;
        if (p.ours_now.hasFileAndDirectory() and !before.hasFileAndDirectory()) return error.IndexOfNoTree;
        const changed = relic == .refused and p.changedByRefusal(case, &before);
        // Refused with the work already stashed, it is brought back, and
        // the index is then as git's own refusal leaves it.
        const brought_back = changed and op.autostashes() and lefts.isStashBroughtBack(&before, &p.ours_now, &p.theirs_now);
        if (changed and !brought_back) return error.ChangedByRefusal;
        const same_end = op.endsAsGit(relic, git, said.code);
        // Both refused, and relic's is as it was. git's is what git made
        // of its half, which nobody has to copy. Where git refused
        // before it stashed the two are no longer the same.
        if (same_end and relic == .refused and git == .refused) return if (brought_back) null else .refused;
        const differs = p.partsDiffer(case, op);
        if (same_end and !differs) return relic;
        if (on_purpose.found(met)) |_| return null;
        // Where git itself loses what nobody gave up, relic, which lost
        // nothing, is not measured by it as far as that goes.
        const gone = try kept.losses(arena, .{
            .state = &p.state,
            .before = &theirs_before,
            .after = &p.theirs_now,
            .model = &p.theirs_now,
            .gives = op.gives(),
        });
        if (on_purpose.keepsWhatGitLoses(met, gone)) return null;
        for (gone) |loss| case.note("lost by git: {s}", .{loss.what});
        return if (same_end) error.LeavesOtherThanGit else error.EndsOtherThanGit;
    }

    /// Whether relic, having refused, left something other than it found.
    /// What git changes too before it refuses, as `ORIG_HEAD`, is not that.
    fn changedByRefusal(p: *const Pair, case: *shakedown.Case, before: *const Left) bool {
        var any = false;
        for (std.enums.values(lefts.Part)) |part| {
            if (part == .objects) continue;
            const was = before.parts.get(part);
            const now = p.ours_now.parts.get(part);
            const theirs = p.theirs_now.parts.get(part);
            for (now) |line| if (!lefts.has(was, line) and !lefts.has(theirs, line)) {
                case.note("{t}, after relic refused only: {s}", .{ part, line });
                any = true;
            };
            for (was) |line| if (!lefts.has(now, line) and lefts.has(theirs, line)) {
                case.note("{t}, before relic refused only: {s}", .{ part, line });
                any = true;
            };
        }
        return any;
    }

    fn partsDiffer(p: *const Pair, case: *shakedown.Case, op: Op) bool {
        var any = false;
        for (std.enums.values(lefts.Part)) |part| {
            if (part == .objects and !op.isMaintenance()) continue;
            const differs = lefts.differ(case, @tagName(part), .{ .name = "git", .lines = p.theirs_now.parts.get(part) }, .{ .name = "relic", .lines = p.ours_now.parts.get(part) });
            if (differs) any = true;
        }
        return any;
    }
};

/// `op` by relic on a handle of its own, as one command is.
fn runAlone(op: Op, io: Io, dir: Io.Dir, bench: *const twins.Bench) anyerror!Ended {
    const gpa = testing.allocator;
    var repo = try Repository.open(gpa, io, dir, .{ .discover = false });
    defer repo.deinit(io);
    return op.run(gpa, io, &repo, bench.grants());
}

//=====================================================================
// One operation, and what follows from it.
//=====================================================================

fn compared(c: *Comparison, case: *shakedown.Case) anyerror!void {
    const state: State = .draw(case.source, c.bench.formats);
    const op: Op = .draw(case.source, c.group, &state);
    // Drawn before anything runs, so a shrink moves nothing under it.
    const pop: Op = .{ .stash_pop = .{ .index = gen.boolean(case.source) } };
    var pair: Pair = undefined;
    try pair.init(&c.bench, case, state);
    defer pair.deinit();
    const ended = try pair.step(case, op, null) orelse return;
    if (op == .stash_push and ended == .done) {
        _ = try pair.step(case, pop, null);
    } else if (ended == .stopped) if (op.undone()) |back| {
        _ = try pair.step(case, back, null);
    };
}

/// What `compared` draws of one group of operations.
fn ofGroup(group: operation.Group) shakedown.CheckOptions {
    return drawing(12, 0xc0900 + @as(u64, @backingInt(group)));
}

test "relic and git leave the same after a switch to another branch, and lose nothing" {
    var comparison: Comparison = undefined;
    try comparison.init(.change);
    defer comparison.deinit();
    try shakedown.check(testing.allocator, &comparison, compared, ofGroup(.change));
}
test "relic and git leave the same after a reset in each mode, and lose nothing" {
    var comparison: Comparison = undefined;
    try comparison.init(.reset);
    defer comparison.deinit();
    try shakedown.check(testing.allocator, &comparison, compared, ofGroup(.reset));
}
test "relic and git leave the same after a merge and its abort, and lose nothing" {
    var comparison: Comparison = undefined;
    try comparison.init(.merge);
    defer comparison.deinit();
    try shakedown.check(testing.allocator, &comparison, compared, ofGroup(.merge));
}
test "relic and git leave the same after one path is restored, and lose nothing" {
    var comparison: Comparison = undefined;
    try comparison.init(.restore);
    defer comparison.deinit();
    try shakedown.check(testing.allocator, &comparison, compared, ofGroup(.restore));
}
test "relic and git leave the same after an add, and lose nothing" {
    var comparison: Comparison = undefined;
    try comparison.init(.add);
    defer comparison.deinit();
    try shakedown.check(testing.allocator, &comparison, compared, ofGroup(.add));
}
test "relic and git leave the same after a removal, and lose nothing" {
    var comparison: Comparison = undefined;
    try comparison.init(.remove);
    defer comparison.deinit();
    try shakedown.check(testing.allocator, &comparison, compared, ofGroup(.remove));
}
test "relic and git leave the same after a move, and lose nothing" {
    var comparison: Comparison = undefined;
    try comparison.init(.move);
    defer comparison.deinit();
    try shakedown.check(testing.allocator, &comparison, compared, ofGroup(.move));
}
test "relic and git leave the same after a clean, and lose nothing" {
    var comparison: Comparison = undefined;
    try comparison.init(.clean);
    defer comparison.deinit();
    try shakedown.check(testing.allocator, &comparison, compared, ofGroup(.clean));
}
test "relic and git leave the same after a stash and its pop, and lose nothing" {
    var comparison: Comparison = undefined;
    try comparison.init(.stash);
    defer comparison.deinit();
    try shakedown.check(testing.allocator, &comparison, compared, ofGroup(.stash));
}
test "relic and git leave the same after a commit, and lose nothing" {
    var comparison: Comparison = undefined;
    try comparison.init(.commit);
    defer comparison.deinit();
    try shakedown.check(testing.allocator, &comparison, compared, ofGroup(.commit));
}
test "relic and git leave the same after a cherry-pick or a revert and its abort, and lose nothing" {
    var comparison: Comparison = undefined;
    try comparison.init(.pick);
    defer comparison.deinit();
    try shakedown.check(testing.allocator, &comparison, compared, ofGroup(.pick));
}
test "relic and git leave the same after a rebase and its abort, and lose nothing" {
    var comparison: Comparison = undefined;
    try comparison.init(.rebase);
    defer comparison.deinit();
    try shakedown.check(testing.allocator, &comparison, compared, ofGroup(.rebase));
}
test "relic and git leave the same after a gc, a repack, a prune and a packing of the refs, and lose nothing" {
    var comparison: Comparison = undefined;
    try comparison.init(.maintenance);
    defer comparison.deinit();
    try shakedown.check(testing.allocator, &comparison, compared, ofGroup(.maintenance));
}

//=====================================================================
// git at work between two calls on one open repository.
//=====================================================================

/// What a git beside relic does: moves refs, and takes the packs and the
/// loose files relic has open or has read.
const Beside = enum {
    pack_refs,
    repack,
    gc,
    prune,
    commit,
    new_branch,
    move_branch,
    remove_branch,

    fn typed(b: Beside) []const []const u8 {
        return switch (b) {
            .pack_refs => &.{ "pack-refs", "--all" },
            .repack => &.{ "repack", "-q", "-a", "-d" },
            .gc => &.{ "gc", "-q", "--prune=now" },
            .prune => &.{ "prune", "--expire=now" },
            // What is staged stays so: only the branch moves.
            .commit => &.{ "commit", "-q", "--allow-empty", "--only", "-m", "beside" },
            .new_branch => &.{ "update-ref", "refs/heads/side", "HEAD" },
            .move_branch => &.{ "update-ref", "refs/heads/side", "topic" },
            .remove_branch => &.{ "update-ref", "-d", "refs/heads/side" },
        };
    }
};

fn gitBetween(c: *Comparison, case: *shakedown.Case) anyerror!void {
    const io = testing.io;
    const source = case.source;
    var pair: Pair = undefined;
    try pair.init(&c.bench, case, .draw(source, c.bench.formats));
    defer pair.deinit();
    var repo = try Repository.open(testing.allocator, io, pair.ours.repo.dir, .{ .discover = false });
    defer repo.deinit(io);
    for (0..1 + @as(usize, @intCast(source.below(3)))) |_| {
        const beside = gen.enumValue(source, Beside).typed();
        for ([_]*Twin{ &pair.theirs, &pair.ours }) |twin| {
            var said = try twin.repo.capture(io, beside);
            said.deinit(twin.repo.gpa);
        }
        case.note("git {s}, while relic has the repository open", .{try std.mem.join(case.gpa, " ", beside)});
        try pair.look(case.gpa, false);
        const op: Op = .draw(source, gen.enumValue(source, operation.Group), &pair.state);
        const ended = try pair.step(case, op, &repo) orelse return;
        if (ended == .stopped) if (op.undone()) |back| {
            _ = try pair.step(case, back, &repo) orelse return;
        };
    }
}

test "relic and git leave the same when git repacks, prunes and moves refs between two calls on one open repository" {
    var comparison: Comparison = undefined;
    try comparison.init(.change);
    defer comparison.deinit();
    try shakedown.check(testing.allocator, &comparison, gitBetween, drawing(12, 0xc0920));
}

//=====================================================================
// A fault or a cancel at one step of an operation.
//=====================================================================

const faults = [_]shakedown.IoFault{
    .cancel,
    .{ .fail = error.InputOutput },
    .{ .fail = error.NoSpaceLeft },
    .{ .fail = error.AccessDenied },
};

/// `op` by relic through `fio`, which sees every call it makes.
fn runThrough(op: Op, fio: *shakedown.FaultIo, twin: *Twin, bench: *const twins.Bench) anyerror!Ended {
    const gpa = testing.allocator;
    const io = fio.io();
    var repo = try Repository.open(gpa, io, twin.repo.dir, .{ .discover = false });
    defer repo.deinit(io);
    // The disk's clock is not measured: that takes as many calls as it
    // takes, and a step is to be the same step in both runs.
    var unwritable: testing_io.Unwritable = .init(testing.io, .{});
    _ = try repo.timestampResolution(unwritable.io());
    return op.run(gpa, io, &repo, bench.grants());
}

fn interrupted(c: *Comparison, case: *shakedown.Case) anyerror!void {
    const io = testing.io;
    const arena = case.gpa;
    const source = case.source;
    const state: State = .draw(source, c.bench.formats);
    const group = gen.enumValue(source, operation.Group);
    var op: Op = .draw(source, group, &state);
    const popped = gen.boolean(source);
    const with_index = gen.boolean(source);

    var script: twins.Script = .{ .arena = arena };
    var base = try c.bench.make(arena, io, &state, &script);
    defer base.deinit(io);
    if (op == .stash_push and popped) {
        const push = try op.typed(arena);
        var said = try base.repo.capture(io, push);
        defer said.deinit(arena);
        try said.expectEnd(&.{0});
        try base.readMarks(arena, io);
        try script.git(push);
        op = .{ .stash_pop = .{ .index = with_index } };
    }
    try script.git(try op.typed(arena));
    case.note("in an empty directory, the last by relic:\n{s}", .{script.text.items});

    // Once with nothing in the way, for its calls and for what it takes.
    var clean = try c.bench.again(arena, io, &state, &base);
    defer clean.deinit(io);
    const before = try lefts.read(arena, io, &clean, false);
    var watched = try shakedown.FaultIo.init(testing.allocator, io, .{ .trace = .all, .random_seed = 0 });
    defer watched.deinit();
    const clean_end: ?Ended = runThrough(op, watched, &clean, &c.bench) catch null;
    const model = try lefts.read(arena, io, &clean, false);
    const records = watched.trace().records();
    if (records.len == 0) return;

    for (0..c.faults) |_| {
        const record = records[@intCast(source.below(records.len - 1))];
        const fault = gen.oneOf(source, shakedown.IoFault, &faults);
        if (!fault.fits(record.event.call)) continue;
        case.note("at its call {d}, {t}: {s}", .{ record.step, record.event.call, if (fault == .fail) @errorName(fault.fail) else "a cancel" });
        try oneFault(c, case, .{ .state = &state, .op = op, .base = &base, .before = &before, .model = &model, .clean_end = clean_end }, record.step, fault);
    }
}

const Interrupted = struct {
    state: *const State,
    op: Op,
    base: *const Twin,
    before: *const Left,
    /// What the run without a fault left, and how it ended; null for an
    /// error.
    model: *const Left,
    clean_end: ?Ended,
};

fn oneFault(c: *Comparison, case: *shakedown.Case, run: Interrupted, at: u64, fault: shakedown.IoFault) !void {
    const io = testing.io;
    const arena = case.gpa;
    var twin = try c.bench.again(arena, io, run.state, run.base);
    defer twin.deinit(io);
    {
        var fio = try shakedown.FaultIo.init(testing.allocator, io, .{
            .plan = &.{.{ .at = .{ .step = at }, .fault = fault }},
            .random_seed = 0,
        });
        defer fio.deinit();
        if (runThrough(run.op, fio, &twin, &c.bench)) |ended| {
            case.note("relic: {t}", .{ended});
        } else |err| case.note("relic: {t}", .{err});
    }
    // A disk that refuses to remove a lock leaves it, and git says to the
    // person to remove it. A cancel has no such reason.
    if (try removeLocks(case, &twin) and fault == .cancel) return error.LockLeft;
    const after = try lefts.read(arena, io, &twin, false);
    if (try kept.lost(case, .{ .state = run.state, .before = run.before, .after = &after, .model = run.model, .gives = run.op.gives() })) return error.ContentLost;

    // The way on: an abort where something is under way, the same again
    // where nothing is, and a hard reset where neither goes.
    if (after.stopped and !run.before.stopped) {
        if (run.op.undone()) |back| {
            const aborted = runAlone(back, io, twin.repo.dir, &c.bench) catch |err| {
                case.note("then the abort: {t}", .{err});
                return wayBack(c, case, &twin);
            };
            if (aborted != .done) return wayBack(c, case, &twin);
            const end = try lefts.read(arena, io, &twin, false);
            if (try kept.lost(case, .{ .state = run.state, .before = &after, .after = &end, .model = &end, .gives = back.gives() })) return error.ContentLost;
            return;
        }
    }
    const retried: ?Ended = runAlone(run.op, io, twin.repo.dir, &c.bench) catch null;
    const end = try lefts.read(arena, io, &twin, false);
    if (try kept.lost(case, .{ .state = run.state, .before = &after, .after = &end, .model = run.model, .gives = run.op.gives() })) return error.ContentLost;
    if (!std.meta.eql(retried, run.clean_end)) try wayBack(c, case, &twin);
}

/// The repository can be put right by `git reset --hard`, relic's, where
/// git's own would.
fn wayBack(c: *Comparison, case: *shakedown.Case, twin: *Twin) !void {
    const hard: Op = .{ .reset = .{ .mode = .hard, .to_topic = false } };
    _ = runAlone(hard, testing.io, twin.repo.dir, &c.bench) catch |err| {
        var said = try twin.repo.capture(testing.io, try hard.typed(case.gpa));
        defer said.deinit(twin.repo.gpa);
        if (said.code != 0) return;
        case.note("then git reset --hard, by relic: {t}", .{err});
        return error.NoWayBack;
    };
}

/// Removes every lock in the git directory, and says whether there was one.
fn removeLocks(case: *shakedown.Case, twin: *Twin) !bool {
    const io = testing.io;
    var dir = try twin.repo.gitDir(io);
    defer dir.close(io);
    var found: std.ArrayList([]const u8) = .empty;
    var walker = try dir.walk(case.gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".lock")) continue;
        try found.append(case.gpa, try case.gpa.dupe(u8, entry.path));
    }
    for (found.items) |path| {
        case.note("left behind: .git/{s}", .{path});
        try dir.deleteFile(io, path);
    }
    return found.items.len != 0;
}

test "a fault or a cancel at a step of any operation loses nothing, and the operation can be run again or taken back" {
    var comparison: Comparison = undefined;
    try comparison.init(.change);
    defer comparison.deinit();
    try shakedown.check(testing.allocator, &comparison, interrupted, drawing(24, 0xc0921));
}
