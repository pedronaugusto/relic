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
    switch (part) {
        .refs => return op == .stash_push and std.mem.startsWith(u8, line, "refs/stash "),
        .logs => return op == .stash_push and std.mem.startsWith(u8, line, "refs/stash@{"),
        else => {},
    }
    // A directory's line ends in `/`.
    const path = std.mem.trimEnd(u8, lefts.pathOf(part, line) orelse return false, "/");
    for (gone) |loss| {
        const lost = loss.path orelse continue;
        if (drawn.isUnder(path, lost) or drawn.isUnder(lost, path)) return true;
    }
    return false;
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
    return .{ .state = &drawn.State.plain, .op = op, .before = before, .theirs = before, .ours = before, .git = git, .relic = relic, .why = null };
}

const plain_stash: operation.Op = .{ .stash_push = .{ .untracked = .none, .keep_index = false } };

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
