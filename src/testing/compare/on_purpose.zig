//! Where relic differs from git on purpose, each with its reason and the
//! sentence of the README that says it. A difference that is not one of
//! these is a fault, of relic or of the comparison.
//!
//! None of them excuses a loss: `kept.zig` is asked first, always.

const std = @import("std");
const builtin = @import("builtin");
const testgit = @import("../git.zig");
const drawn = @import("state.zig");
const lefts = @import("left.zig");
const operation = @import("operation.zig");
const kept = @import("kept.zig");
const stash = @import("../../commit/stash.zig");
const Io = std.Io;
const testing = std.testing;

/// One operation of a comparison, as both ended it.
pub const Met = struct {
    state: *const drawn.State,
    op: operation.Op,
    before: *const lefts.Left,
    theirs: *const lefts.Left,
    ours: *const lefts.Left,
    git: operation.Ended,
    relic: operation.Ended,
    /// The error relic refused with, where it did with one.
    why: ?anyerror,
    /// What git wrote on its standard error.
    said: []const u8,
};

/// Whether the disk the tests run on takes `a` and `A` for one name.
pub const folds = switch (builtin.target.os.tag) {
    .macos, .windows => true,
    else => false,
};

pub const Difference = struct {
    /// What relic does.
    name: []const u8,
    why: []const u8,
    /// The words of the README, on one of its lines.
    readme: []const u8,
    /// Whether an operation is one it is about.
    meets: *const fn (Met) bool,
};

pub const all = [_]Difference{
    .{
        .name = "a populated submodule is not replaced by a file",
        .why = "git deletes the submodule's directory with the work in it",
        .readme = "**A merge or a fast-forward never replaces a populated submodule by a file.**",
        .meets = submoduleReplaced,
    },
    .{
        .name = "stash --keep-index writes a staged file the sparse checkout leaves out",
        .why = "git leaves it out with a sparse index alone, and then does not pop the stash",
        .readme = "**`stash --keep-index` puts a staged file outside a sparse checkout's patterns in the working tree, whether the index is sparse or full.**",
        .meets = keptOutside,
    },
    .{
        .name = "mv moves all of a directory or nothing",
        .why = "git moves the entries and removes with the directory the files no entry has",
        .readme = "**`mv` leaves whole what it cannot move.**",
        .meets = directoryMoved,
    },
    .{
        .name = "names that differ only in case are refused where the disk folds case",
        .why = "one file would be written over the other",
        .readme = "tree carrying two entries that differ only in case, or one whose name folds to",
        .meets = caseCollision,
    },
    .{
        .name = "a path staged with add -N is stashed",
        .why = "git refuses the whole stash for it, and with it the merge or the rebase that makes one",
        .readme = "**A stash takes a path staged with `add -N`.**",
        .meets = intendedStashed,
    },
    .{
        .name = "a stash is refused where it would lose an untracked file",
        .why = "git writes HEAD's file over one that the stash does not have",
        .readme = "**A stash is refused where it would lose an untracked file.**",
        .meets = untrackedInTheWay,
    },
    .{
        .name = "a stash leaves the file of a path marked assume-unchanged as it is",
        .why = "git stash push writes HEAD's file over it, though it is no change to stash and the stash does not have it",
        .readme = "**A stash never touches a file marked assume-unchanged that is no part of it.**",
        .meets = assumedLeft,
    },
    .{
        .name = "an autostash stays on the list where only its index has a content",
        .why = "git drops it, and with it what was staged one way and changed again in the file",
        .readme = "**An autostash stays on the stash list where only its index has a content.**",
        .meets = autostashKept,
    },
    .{
        .name = "a move to another tree is refused where a staged file has no room beside its files",
        .why = "git makes the move and drops what was staged, and its file with it",
        .readme = "**A switch, a merge or a fast-forward is refused where a staged file has no room beside the files it brings.**",
        .meets = stagedInTheWay,
    },
    .{
        .name = "a restored path does not replace a directory that holds an untracked file",
        .why = "git deletes the directory with all it holds",
        .readme = "**A file restored by its path never replaces a directory that holds an untracked file.**",
        .meets = untrackedBelowRestored,
    },
};

/// The difference `met` is, or null for one nobody chose.
pub fn found(met: Met) ?*const Difference {
    for (&all) |*difference| if (difference.meets(met)) return difference;
    return null;
}

/// Whether what relic ended with otherwise than git is that it kept the
/// contents git lost, `gone`. Either it refused to write over a file, or it
/// went on as git did, and the two differ at those paths and in the stash
/// that has them, and nowhere else.
pub fn keepsWhatGitLoses(met: Met, gone: []const kept.Loss) bool {
    if (gone.len == 0) return false;
    if (met.relic == .refused) {
        // These two say in their outcome what they refuse.
        const why = met.why orelse return met.op == .remove or met.op == .move;
        return why == error.UntrackedWouldBeOverwritten or why == error.LocalChangesWouldBeOverwritten;
    }
    if (met.relic != met.git) return false;
    for (std.enums.values(lefts.Part)) |part| {
        if (part == .objects) continue;
        const theirs = met.theirs.parts.get(part);
        const ours = met.ours.parts.get(part);
        for (theirs) |line| if (!lefts.has(ours, line) and !isAboutKept(met.op, part, line, gone)) return false;
        for (ours) |line| if (!lefts.has(theirs, line) and !isAboutKept(met.op, part, line, gone)) return false;
    }
    return true;
}

fn isAboutKept(op: operation.Op, part: lefts.Part, line: []const u8, gone: []const kept.Loss) bool {
    if (part == .refs or part == .logs) return op == .stash_push and lefts.isOfStash(part, line);
    // A directory's line ends in `/`.
    const path = std.mem.trimEnd(u8, lefts.pathOf(part, line) orelse return false, "/");
    for (gone) |loss| {
        const lost = loss.path orelse continue;
        if (drawn.isUnder(path, lost) or drawn.isUnder(lost, path)) return true;
    }
    return false;
}

/// Whether git refused to stash because of a path staged with `add -N`
/// whose file is there, whatever that file holds and whether `HEAD` has the
/// path or not, and relic went on.
fn intendedStashed(met: Met) bool {
    if (met.op != .stash_push and !met.op.autostashes()) return false;
    if (met.git != .refused or met.relic == .refused) return false;
    for (met.before.staged) |entry| {
        if (entry.stage != 0 or !std.mem.eql(u8, entry.name, kept.no_content)) continue;
        if (met.before.fileAt(entry.path) == null) continue;
        // `error: Entry 'a' not uptodate. Cannot merge.`
        const at = std.mem.find(u8, met.said, "Entry '") orelse return false;
        const named = met.said[at + "Entry '".len ..];
        if (std.mem.startsWith(u8, named, entry.path) and std.mem.startsWith(u8, named[entry.path.len..], "' not uptodate.")) return true;
    }
    return false;
}

/// Whether the two ended a push the same but for the files of paths marked
/// assume-unchanged, which relic left as they were.
fn assumedLeft(met: Met) bool {
    if (met.op != .stash_push or met.git != .done or met.relic != .done) return false;
    var apart = false;
    for (std.enums.values(lefts.Part)) |part| {
        if (part == .objects) continue;
        const was = met.before.parts.get(part);
        const theirs = met.theirs.parts.get(part);
        const ours = met.ours.parts.get(part);
        for (ours) |line| if (!lefts.has(theirs, line)) {
            if (part != .tree or !lefts.has(was, line) or !isAtAssumed(met.before, line)) return false;
            apart = true;
        };
        for (theirs) |line| if (!lefts.has(ours, line)) {
            if (part != .tree or !isAtAssumed(met.before, line)) return false;
            apart = true;
        };
    }
    return apart;
}

/// Whether `line` of the working tree is at a path `before`'s index marks
/// assume-unchanged, or above or below one.
fn isAtAssumed(before: *const lefts.Left, line: []const u8) bool {
    // A directory's line ends in `/`.
    const path = std.mem.trimEnd(u8, lefts.pathOf(.tree, line) orelse return false, "/");
    for (before.parts.get(.index)) |entry| {
        if (!std.ascii.isLower(entry[0])) continue;
        const marked = lefts.pathOf(.index, entry) orelse continue;
        if (drawn.isUnder(path, marked) or drawn.isUnder(marked, path)) return true;
    }
    return false;
}

/// Whether the two ended the same but for the stash list, after an autostash
/// with something staged that its file does not have came back.
fn autostashKept(met: Met) bool {
    if (met.git != met.relic) return false;
    const apart = switch (met.op) {
        // What was staged is in the autostash alone, which waits.
        .abort => |what| (what == .merge or what == .rebase) and hasAutostash(met.before),
        else => met.op.autostashes() and lefts.isStagedApart(met.before, met.ours),
    };
    if (!apart) return false;
    var listed = false;
    for (std.enums.values(lefts.Part)) |part| {
        if (part == .objects) continue;
        const theirs = met.theirs.parts.get(part);
        const ours = met.ours.parts.get(part);
        for (theirs) |line| if (!lefts.has(ours, line) and !lefts.isOfStash(part, line)) return false;
        for (ours) |line| if (!lefts.has(theirs, line)) {
            if (!lefts.isOfStash(part, line)) return false;
            listed = true;
        };
    }
    return listed;
}

/// Whether a merge or a rebase that waits has an autostash.
fn hasAutostash(l: *const lefts.Left) bool {
    for ([_]lefts.Part{ .refs, .underway }) |part| for (l.parts.get(part)) |line| {
        for ([_][]const u8{ "MERGE_AUTOSTASH ", "rebase-merge/autostash ", "rebase-apply/autostash " }) |name| {
            if (std.mem.startsWith(u8, line, name)) return true;
        }
    };
    return false;
}

fn untrackedInTheWay(met: Met) bool {
    const takes: stash.Untracked = switch (met.op) {
        .stash_push => |o| o.untracked,
        else => if (met.op.autostashes()) .none else return false,
    };
    if (met.git == .refused or met.relic != .refused) return false;
    if ((met.why orelse return false) != error.UntrackedWouldBeOverwritten) return false;
    for (met.before.files) |file| {
        if (file.area != .tree or met.before.entryAt(file.path) != null) continue;
        switch (takes) {
            .none => {},
            .include => if (!met.state.ignores(file.path)) continue,
            .all => continue,
        }
        if (!standsInTheWay(met, file.path)) continue;
        // Still untracked there, it was in nothing's way.
        if (met.theirs.entryAt(file.path) == null) {
            if (met.theirs.fileAt(file.path)) |after| if (std.mem.eql(u8, after.name, file.name)) continue;
        }
        return true;
    }
    return false;
}

/// Whether relic refused for a staged path that git dropped, one above or
/// below a file of the other branch.
fn stagedInTheWay(met: Met) bool {
    if (met.op != .change and met.op != .merge) return false;
    if (met.git == .refused or met.relic != .refused) return false;
    if ((met.why orelse return false) != error.DirtyIndex) return false;
    for (met.before.staged) |entry| {
        if (entry.stage != 0 or met.theirs.entryAt(entry.path) != null) continue;
        for (drawn.places) |place| {
            var buffer: [drawn.max_file_path]u8 = undefined;
            const file = met.state.filePath(place, .target, &buffer) orelse continue;
            if (isAboveOrBelow(entry.path, file)) return true;
        }
    }
    return false;
}

/// Whether relic refused to put a file where a directory stands with a file
/// in it that is neither tracked nor ignored, and git put it there.
fn untrackedBelowRestored(met: Met) bool {
    if (met.op != .restore or met.git != .done or met.relic != .refused) return false;
    if ((met.why orelse return false) != error.UntrackedWouldBeOverwritten) return false;
    for (met.before.files) |file| {
        if (file.area != .tree or met.before.entryAt(file.path) != null or met.state.ignores(file.path)) continue;
        for (met.theirs.files) |put| {
            if (put.area == .tree and put.path.len < file.path.len and drawn.isUnder(file.path, put.path)) return true;
        }
    }
    return false;
}

/// Whether `HEAD` or the index has a file that `path`'s directory, or
/// `path` itself, stands in the place of: one is below the other.
fn standsInTheWay(met: Met, path: []const u8) bool {
    for (met.before.staged) |entry| {
        if (!entry.submodule and isAboveOrBelow(entry.path, path)) return true;
    }
    for (drawn.places) |place| {
        var buffer: [drawn.max_file_path]u8 = undefined;
        const file = met.state.filePath(place, .head, &buffer) orelse continue;
        if (isAboveOrBelow(file, path)) return true;
    }
    return false;
}

fn isAboveOrBelow(a: []const u8, b: []const u8) bool {
    return a.len != b.len and (drawn.isUnder(a, b) or drawn.isUnder(b, a));
}

fn submoduleReplaced(met: Met) bool {
    switch (met.op) {
        .change => |o| if (o.force) return false,
        .merge, .pick, .revert, .rebase => {},
        else => return false,
    }
    if (met.relic != .refused or met.git == .refused) return false;
    const there = for (met.before.files) |file| {
        if (file.area == .submodule and drawn.isUnder(file.path, "s")) break true;
    } else false;
    if (!there) return false;
    for (met.theirs.files) |file| if (file.area == .submodule and drawn.isUnder(file.path, "s")) return false;
    return true;
}

fn keptOutside(met: Met) bool {
    if (met.state.settings.sparse != .cone_sparse_index) return false;
    return switch (met.op) {
        .stash_push => |o| o.keep_index,
        // What the push before it left is popped onto.
        .stash_pop => met.git == .refused and met.relic != .refused,
        else => false,
    };
}

fn directoryMoved(met: Met) bool {
    const moved = switch (met.op) {
        .move => |o| o,
        else => return false,
    };
    const directory = for (met.before.files) |file| {
        if (file.area == .tree and file.path.len > moved.place.path().len and drawn.isUnder(file.path, moved.place.path())) break true;
    } else false;
    return directory and (moved.skip or met.state.settings.sparse != .none);
}

fn caseCollision(met: Met) bool {
    return folds and met.relic == .refused and met.theirs.entryAt("a") != null and met.theirs.entryAt("A") != null;
}

test "the README says each difference from git that the comparison allows" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dir = try Io.Dir.cwd().openDir(io, testgit.checkout(), .{});
    defer dir.close(io);
    const readme = try dir.readFileAlloc(io, "README.md", gpa, .limited(1 << 22));
    defer gpa.free(readme);
    for (&all) |*difference| {
        if (std.mem.find(u8, readme, difference.readme) != null) continue;
        std.debug.print("README.md does not say: {s}\n", .{difference.readme});
        return error.NotInReadme;
    }
}

/// `op`, which git ended as `git` and relic as `relic`, on the plainest
/// state, before which there was `before`.
fn metWith(op: operation.Op, before: *const lefts.Left, git: operation.Ended, relic: operation.Ended) Met {
    return .{ .state = &drawn.State.plain, .op = op, .before = before, .theirs = before, .ours = before, .git = git, .relic = relic, .why = null, .said = "" };
}

const plain_stash: operation.Op = .{ .stash_push = .{ .untracked = .none, .keep_index = false } };

test "a stash git refuses for a path staged as coming is meant, and one it refuses for another reason is not" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const own: lefts.File = .{ .path = "a", .area = .tree, .name = "own" };
    const coming = [_]lefts.Staged{.{ .path = "a", .name = kept.no_content, .stage = 0, .submodule = false }};
    const before = try lefts.made(arena, &.{own}, &coming);
    var met = metWith(plain_stash, &before, .refused, .done);
    met.said = "error: Entry 'a' not uptodate. Cannot merge.\n";
    try testing.expect(intendedStashed(met));
    met.op = .{ .merge = .{ .always_commit = false, .autostash = true } };
    try testing.expect(intendedStashed(met));
    met.op = .{ .merge = .{ .always_commit = false, .autostash = false } };
    try testing.expect(!intendedStashed(met));
    met.op = plain_stash;
    met.said = "error: Entry 'e' not uptodate. Cannot merge.\n";
    try testing.expect(!intendedStashed(met));
    // Staged with its content.
    const staged = try lefts.made(arena, &.{own}, &.{.{ .path = "a", .name = "own", .stage = 0, .submodule = false }});
    met.said = "error: Entry 'a' not uptodate. Cannot merge.\n";
    met.before = &staged;
    try testing.expect(!intendedStashed(met));
}

test "a stash refused for an untracked file where HEAD has one is meant, and for a file beside it is not" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const head = [_]lefts.Staged{.{ .path = "a", .name = "head", .stage = 0, .submodule = false }};
    const after = try lefts.made(arena, &.{.{ .path = "a", .area = .tree, .name = "head" }}, &head);
    const under = try lefts.made(arena, &.{.{ .path = "a/f", .area = .tree, .name = "own" }}, &head);
    var met = metWith(plain_stash, &under, .done, .refused);
    met.theirs = &after;
    met.why = error.UntrackedWouldBeOverwritten;
    try testing.expect(untrackedInTheWay(met));
    // The stash takes it.
    met.op = .{ .stash_push = .{ .untracked = .all, .keep_index = false } };
    try testing.expect(!untrackedInTheWay(met));
    // Nothing goes where it is.
    const beside = try lefts.made(arena, &.{.{ .path = "n", .area = .tree, .name = "own" }}, &head);
    met.op = plain_stash;
    met.before = &beside;
    try testing.expect(!untrackedInTheWay(met));
}

test "a file git's stash wrote again is meant where its path is marked assume-unchanged, and nowhere else" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const own: lefts.File = .{ .path = "a", .area = .tree, .name = "own" };
    const head: lefts.File = .{ .path = "a", .area = .tree, .name = "head" };
    const staged = [_]lefts.Staged{.{ .path = "a", .name = "head", .stage = 0, .submodule = false }};
    const marked = "h 100644 head 0\ta";
    var before = try lefts.made(arena, &.{own}, &staged);
    before.parts.set(.index, &.{marked});
    var written = try lefts.made(arena, &.{head}, &staged);
    written.parts.set(.index, &.{marked});
    var met = metWith(plain_stash, &before, .done, .done);
    try testing.expect(!assumedLeft(met));
    met.theirs = &written;
    try testing.expect(assumedLeft(met));
    met.op = .{ .rebase = .{ .autostash = true } };
    try testing.expect(!assumedLeft(met));
    met.op = plain_stash;
    // relic wrote something of its own there.
    met.ours = &written;
    met.theirs = &before;
    try testing.expect(!assumedLeft(met));
    // The path is not marked.
    const unmarked = try lefts.made(arena, &.{own}, &staged);
    const put_back = try lefts.made(arena, &.{head}, &staged);
    met.before = &unmarked;
    met.ours = &unmarked;
    met.theirs = &put_back;
    try testing.expect(!assumedLeft(met));
}

test "an autostash kept for what was staged apart from its file is meant, and one kept for nothing is not" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const own: lefts.File = .{ .path = "a", .area = .tree, .name = "own" };
    const before = try lefts.made(arena, &.{own}, &.{.{ .path = "a", .name = "staged", .stage = 0, .submodule = false }});
    const after = try lefts.made(arena, &.{own}, &.{.{ .path = "a", .name = "head", .stage = 0, .submodule = false }});
    var listed = after;
    listed.parts.set(.refs, &.{"refs/stash 1111111111111111111111111111111111111111"});
    var met = metWith(.{ .merge = .{ .always_commit = false, .autostash = true } }, &before, .done, .done);
    met.theirs = &after;
    met.ours = &listed;
    try testing.expect(autostashKept(met));
    met.op = .{ .merge = .{ .always_commit = false, .autostash = false } };
    try testing.expect(!autostashKept(met));
    // The file has what was staged.
    met.op = .{ .rebase = .{ .autostash = true } };
    try testing.expect(autostashKept(met));
    const in_file = try lefts.made(arena, &.{own}, &.{.{ .path = "a", .name = "own", .stage = 0, .submodule = false }});
    met.before = &in_file;
    try testing.expect(!autostashKept(met));
}

test "a switch refused for a staged file above one it brings is meant, and for one git keeps or beside it is not" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var state: drawn.State = .plain;
    state.drawn[@backingInt(drawn.Place.turning)] = .{ .head = .absent, .target = .directory, .index = .{ .other = .two } };
    const staged: lefts.Staged = .{ .path = "e", .name = "own", .stage = 0, .submodule = false };
    const brought: lefts.Staged = .{ .path = "e/f", .name = "theirs", .stage = 0, .submodule = false };
    const before = try lefts.made(arena, &.{}, &.{staged});
    const after = try lefts.made(arena, &.{.{ .path = "e/f", .area = .tree, .name = "theirs" }}, &.{brought});
    var met = metWith(.{ .change = .{ .force = false } }, &before, .done, .refused);
    met.state = &state;
    met.theirs = &after;
    met.why = error.DirtyIndex;
    try testing.expect(stagedInTheWay(met));
    met.why = error.UntrackedWouldBeOverwritten;
    try testing.expect(!stagedInTheWay(met));
    met.why = error.DirtyIndex;
    met.theirs = &before;
    try testing.expect(!stagedInTheWay(met));
    // Staged where nothing of the other branch goes.
    const beside = try lefts.made(arena, &.{}, &.{.{ .path = "n", .name = "own", .stage = 0, .submodule = false }});
    met.theirs = &after;
    met.before = &beside;
    try testing.expect(!stagedInTheWay(met));
}

test "a path not restored over an untracked file below it is meant, and over a tracked or an ignored one is not" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const own: lefts.File = .{ .path = "e/f", .area = .tree, .name = "own" };
    const before = try lefts.made(arena, &.{own}, &.{});
    const tracked = try lefts.made(arena, &.{own}, &.{.{ .path = "e/f", .name = "own", .stage = 0, .submodule = false }});
    const after = try lefts.made(arena, &.{.{ .path = "e", .area = .tree, .name = "theirs" }}, &.{});
    var met = metWith(.{ .restore = .{ .place = .turning, .from_topic = true } }, &before, .done, .refused);
    met.theirs = &after;
    met.why = error.UntrackedWouldBeOverwritten;
    try testing.expect(untrackedBelowRestored(met));
    met.before = &tracked;
    try testing.expect(!untrackedBelowRestored(met));
    met.before = &before;
    var state: drawn.State = .plain;
    state.drawn[@backingInt(drawn.Place.turning)].ignored = true;
    met.state = &state;
    try testing.expect(!untrackedBelowRestored(met));
}

test "a difference where git lost a file is relic's keeping it only at that file or as a refusal to write over one" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const gone = [_]kept.Loss{.{ .path = "a", .what = "what a held" }};
    const other: lefts.File = .{ .path = "e", .area = .tree, .name = "other" };
    const without = try lefts.made(arena, &.{other}, &.{});
    const with = try lefts.made(arena, &.{ .{ .path = "a", .area = .tree, .name = "own" }, other }, &.{});
    const elsewhere = try lefts.made(arena, &.{.{ .path = "a", .area = .tree, .name = "own" }}, &.{});
    var met = metWith(plain_stash, &with, .done, .done);
    met.theirs = &without;
    try testing.expect(keepsWhatGitLoses(met, &gone));
    try testing.expect(!keepsWhatGitLoses(met, &.{}));
    // `e` differs too, which has nothing to do with it.
    met.ours = &elsewhere;
    try testing.expect(!keepsWhatGitLoses(met, &gone));
    met.relic = .refused;
    met.why = error.UntrackedWouldBeOverwritten;
    try testing.expect(keepsWhatGitLoses(met, &gone));
    met.why = error.NotDir;
    try testing.expect(!keepsWhatGitLoses(met, &gone));
}
