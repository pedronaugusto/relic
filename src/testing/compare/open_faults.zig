//! Faults of relic that are known and not mended yet, by the name each has
//! in the list of its area. A comparison that meets one goes on, so that
//! one fault does not hide what is behind it.
//!
//! An entry goes with the change that mends its fault, and with none left
//! this file goes too. None is a difference that is meant: those are
//! `on_purpose.zig`'s.

const std = @import("std");
const drawn = @import("state.zig");
const lefts = @import("left.zig");
const on_purpose = @import("on_purpose.zig");
const Met = on_purpose.Met;
const testing = std.testing;

pub const Fault = struct {
    id: []const u8,
    what: []const u8,
    /// Whether an operation that failed with `failure` failed by it.
    meets: *const fn (met: Met, failure: anyerror) bool,
};

pub const all = [_]Fault{
    .{ .id = "late-4", .what = "a stash brought back leaves the index with a file and a directory of one name", .meets = fileAndDirectory },
    .{ .id = "late-5", .what = "a path restored to what the index has loses its assume-unchanged mark", .meets = markLost },
};

/// The fault `met` failed by, or null for one nobody has listed.
pub fn found(met: Met, failure: anyerror) ?*const Fault {
    for (&all) |*fault| if (fault.meets(met, failure)) return fault;
    return null;
}

/// The stash is popped, or an autostash brought back: at the end of the
/// merge or the rebase, or once relic refused it. That is all that is wrong
/// with what relic left.
fn fileAndDirectory(met: Met, failure: anyerror) bool {
    if (met.op != .stash_pop and !met.op.autostashes()) return false;
    if (!met.ours.hasFileAndDirectory() or met.before.hasFileAndDirectory()) return false;
    if (failure == error.ChangedByRefusal) return lefts.isStashBroughtBack(met.before, met.ours, met.theirs);
    // git, which stopped before it stashed, left nothing to compare with.
    if (failure == error.EndsOtherThanGit) return on_purpose.gitRefusesIntended(met);
    if (failure != error.LeavesOtherThanGit) return false;
    for (std.enums.values(lefts.Part)) |part| {
        const theirs = met.theirs.parts.get(part);
        const ours = met.ours.parts.get(part);
        for (theirs) |line| if (!lefts.has(ours, line)) return false;
        for (ours) |line| if (!lefts.has(theirs, line)) {
            const path = if (part == .index) lefts.pathOf(part, line) else null;
            if (!met.ours.isBesideItsDirectory(path orelse return false)) return false;
        };
    }
    return true;
}

/// The two left the same but for entries git has marked, `h`, and relic
/// has not, `H`.
fn markLost(met: Met, failure: anyerror) bool {
    if (failure != error.LeavesOtherThanGit or met.op != .restore) return false;
    for (std.enums.values(lefts.Part)) |part| {
        const theirs = met.theirs.parts.get(part);
        const ours = met.ours.parts.get(part);
        for (theirs) |line| if (!lefts.has(ours, line)) {
            if (part != .index or line[0] != 'h' or !hasUnmarked(ours, line)) return false;
        };
        for (ours) |line| if (!lefts.has(theirs, line)) {
            if (part != .index or line[0] != 'H' or !hasMarked(theirs, line)) return false;
        };
    }
    return true;
}

fn hasUnmarked(lines: []const []const u8, marked: []const u8) bool {
    for (lines) |line| if (line[0] == 'H' and std.mem.eql(u8, line[1..], marked[1..])) return true;
    return false;
}

fn hasMarked(lines: []const []const u8, unmarked: []const u8) bool {
    for (lines) |line| if (line[0] == 'h' and std.mem.eql(u8, line[1..], unmarked[1..])) return true;
    return false;
}

test "a stash brought back with a file beside its directory is late-4, and one that leaves another file is not" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const file: lefts.File = .{ .path = "d/b", .area = .tree, .name = "own" };
    const above: lefts.Staged = .{ .path = "d/b", .name = "own", .stage = 0, .submodule = false };
    const below: lefts.Staged = .{ .path = "d/b/f", .name = "head", .stage = 0, .submodule = false };
    const before = try lefts.made(arena, &.{.{ .path = "d/b/f", .area = .tree, .name = "head" }}, &.{below});
    const theirs = try lefts.made(arena, &.{file}, &.{above});
    const both = try lefts.made(arena, &.{file}, &.{ above, below });
    var met: Met = .{
        .state = &drawn.State.plain,
        .op = .{ .stash_pop = .{ .index = false } },
        .before = &before,
        .theirs = &theirs,
        .ours = &both,
        .git = .done,
        .relic = .done,
        .why = null,
        .said = "",
    };
    try testing.expectEqualStrings("late-4", (found(met, error.LeavesOtherThanGit) orelse return error.NotFound).id);
    try testing.expect(found(met, error.ContentLost) == null);
    const elsewhere = try lefts.made(arena, &.{ file, .{ .path = "e", .area = .tree, .name = "more" } }, &.{ above, below });
    met.ours = &elsewhere;
    try testing.expect(found(met, error.LeavesOtherThanGit) == null);
    // The merge refused, and the autostash back.
    var coming = try lefts.made(arena, &.{file}, &.{.{ .path = "d/b", .name = "none", .stage = 0, .submodule = false }});
    try coming.named.put(arena, "head", .blob);
    met.op = .{ .merge = .{ .always_commit = false, .autostash = true } };
    met.before = &coming;
    met.theirs = &coming;
    met.git = .refused;
    met.relic = .refused;
    met.ours = &both;
    try testing.expectEqualStrings("late-4", (found(met, error.ChangedByRefusal) orelse return error.NotFound).id);
    met.ours = &elsewhere;
    try testing.expect(found(met, error.ChangedByRefusal) == null);
}

test "a mark lost by a restore is late-5, and an entry that is other than git's is not" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const file: lefts.File = .{ .path = "a", .area = .tree, .name = "one" };
    const ours = try lefts.made(arena, &.{file}, &.{.{ .path = "a", .name = "one", .stage = 0, .submodule = false }});
    var theirs = ours;
    theirs.parts.set(.index, &.{"h 100644 one 0\ta"});
    var met: Met = .{
        .state = &drawn.State.plain,
        .op = .{ .restore = .{ .place = .top, .from_topic = false } },
        .before = &theirs,
        .theirs = &theirs,
        .ours = &ours,
        .git = .done,
        .relic = .done,
        .why = null,
        .said = "",
    };
    try testing.expectEqualStrings("late-5", (found(met, error.LeavesOtherThanGit) orelse return error.NotFound).id);
    theirs.parts.set(.index, &.{"h 100644 two 0\ta"});
    try testing.expect(found(met, error.LeavesOtherThanGit) == null);
    met.op = .{ .reset = .{ .mode = .hard, .to_topic = false } };
    theirs.parts.set(.index, &.{"h 100644 one 0\ta"});
    try testing.expect(found(met, error.LeavesOtherThanGit) == null);
}
