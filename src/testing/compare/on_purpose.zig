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
const Io = std.Io;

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
