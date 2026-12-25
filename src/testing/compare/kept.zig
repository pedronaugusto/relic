//! The rule that stands by itself, whatever git does: no content of the
//! person's disappears unless the operation was asked to give it up.
//!
//! Before an operation every content is listed: each file's in the working
//! tree, ignored or not, each of the submodule's and of the directory
//! outside, and each object a ref, a log, the index or a stash reaches.
//! After it each is still in some file or in some object that is named. It
//! does not say where: a changed file a stash took away is kept, and so is
//! one an operation moved. What the operation may take is `Gives`.

const std = @import("std");
const shakedown = @import("shakedown");
const testing = std.testing;
const drawn = @import("state.zig");
const lefts = @import("left.zig");
const Gives = @import("operation.zig").Gives;
const State = drawn.State;
const Left = lefts.Left;
const Allocator = std.mem.Allocator;

pub const Moment = struct {
    /// What the repository drawn ignores.
    state: *const State,
    before: *const Left,
    after: *const Left,
    /// What the same operation left where nothing is in doubt: the real
    /// git's, or for a run with a fault the run without one.
    model: *const Left,
    gives: Gives,
};

/// A content that is nowhere any more, and nothing allows that.
pub const Loss = struct {
    /// Where the working tree or the index had it; null for one only a ref,
    /// a log or a stash reached, or a file outside the working tree.
    path: ?[]const u8,
    /// What had it, for a failure to print.
    what: []const u8,
};

/// Whether `m.after` has a content nowhere that nothing allows to be gone.
/// Each is noted in `case`.
pub fn lost(case: *shakedown.Case, m: Moment) Allocator.Error!bool {
    const all = try losses(case.gpa, m);
    for (all) |loss| case.note("lost: {s}", .{loss.what});
    return all.len != 0;
}

/// Every content that `m.after` has nowhere and that nothing allows to be
/// gone.
pub fn losses(arena: Allocator, m: Moment) Allocator.Error![]const Loss {
    var out: std.ArrayList(Loss) = .empty;
    for (m.before.files) |file| {
        if (m.after.holds(file.name) or mayTakeFile(m, file)) continue;
        try out.append(arena, .{ .path = if (file.area == .outside) null else file.path, .what = try arena.print("what {s} held ({t})", .{ file.path, file.area }) });
    }
    for (m.before.staged) |entry| {
        // The submodule's own repository has its commit, or never had it,
        // and a path staged as coming has no content yet.
        if (entry.submodule or std.mem.eql(u8, entry.name, no_content) or m.after.holds(entry.name) or mayTakeStaged(m, entry)) continue;
        try out.append(arena, .{ .path = entry.path, .what = try arena.print("what the index had at {s}, stage {d} ({s})", .{ entry.path, entry.stage, entry.name }) });
    }
    var it = m.before.named.iterator();
    while (it.next()) |item| {
        const name = item.key_ptr.*;
        if (m.after.holds(name) or isStaged(m.before, name)) continue;
        // A stash popped or put back is a commit whose contents are in
        // files again. Each of those is held to the rule by itself.
        if (item.value_ptr.* == .commit and !m.model.holds(name)) continue;
        if (m.gives.as_git and !m.model.holds(name)) continue;
        try out.append(arena, .{ .path = null, .what = try arena.print("{t} {s}, which a ref, a log or a stash reached", .{ item.value_ptr.*, name }) });
    }
    return out.items;
}

/// The blob of nothing, which `git add -N` stages. No content drawn is
/// empty.
pub const no_content = "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391";

fn isStaged(l: *const Left, name: []const u8) bool {
    for (l.staged) |entry| if (std.mem.eql(u8, entry.name, name)) return true;
    return false;
}

fn within(gives: Gives, path: []const u8) bool {
    return drawn.isUnder(path, gives.under orelse return true);
}

fn mayTakeFile(m: Moment, file: lefts.File) bool {
    const model_took = !m.model.holds(file.name);
    if (m.gives.as_git and model_took) return true;
    if (file.area != .tree) return false;
    if (m.gives.ignored and m.state.ignores(file.path) and model_took) return true;
    if (!within(m.gives, file.path)) return false;
    if (m.before.conflictAt(file.path)) return m.gives.tracked or (m.gives.conflicted and model_took);
    const entry = m.before.entryAt(file.path) orelse return m.gives.untracked and model_took;
    if (m.gives.tracked) return true;
    return m.gives.staged and std.mem.eql(u8, entry.name, file.name);
}

fn mayTakeStaged(m: Moment, entry: lefts.Staged) bool {
    const model_took = !m.model.holds(entry.name);
    if (m.gives.as_git and model_took) return true;
    if (!within(m.gives, entry.path)) return false;
    if (m.gives.staged) return true;
    if (!model_took) return false;
    if (m.gives.vanished and m.before.fileAt(entry.path) == null) return true;
    return entry.stage != 0 and m.gives.conflicted;
}

/// What a removal without force may take at `a`, where git left `model`.
fn takenByRemoval(arena: Allocator, before: *const Left, model: *const Left, after: *const Left) !usize {
    const removal: Gives = .{ .conflicted = true, .vanished = true, .under = "a" };
    return (try losses(arena, .{ .state = &State.plain, .before = before, .after = after, .model = model, .gives = removal })).len;
}

test "a removal without force may take a conflict's file, and no side or file that git leaves" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const own: lefts.File = .{ .path = "a", .area = .tree, .name = "own" };
    const sides = [_]lefts.Staged{
        .{ .path = "a", .name = "ours", .stage = 2, .submodule = false },
        .{ .path = "a", .name = "theirs", .stage = 3, .submodule = false },
    };
    const before = try lefts.made(arena, &.{own}, &sides);
    const nothing = try lefts.made(arena, &.{}, &.{});
    // The index has no entry, and remembers the sides.
    var remembered = try lefts.made(arena, &.{}, &.{});
    var file_left = try lefts.made(arena, &.{own}, &.{});
    for (sides) |side| for ([_]*Left{ &remembered, &file_left }) |after| try after.named.put(arena, side.name, .blob);
    // `git rm a`, which takes the file.
    try testing.expectEqual(0, try takenByRemoval(arena, &before, &remembered, &remembered));
    try testing.expectEqual(2, try takenByRemoval(arena, &before, &remembered, &nothing));
    // `git rm --cached a`, which leaves the file.
    try testing.expectEqual(0, try takenByRemoval(arena, &before, &file_left, &file_left));
    try testing.expectEqual(1, try takenByRemoval(arena, &before, &file_left, &remembered));
    // git refused.
    try testing.expectEqual(3, try takenByRemoval(arena, &before, &before, &nothing));
}

test "a removal without force may take what is staged for a file that is gone, and nothing staged that git keeps" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const staged = [_]lefts.Staged{.{ .path = "a", .name = "staged", .stage = 0, .submodule = false }};
    const gone = try lefts.made(arena, &.{}, &staged);
    const nothing = try lefts.made(arena, &.{}, &.{});
    try testing.expectEqual(0, try takenByRemoval(arena, &gone, &nothing, &nothing));
    // A directory stands there: git refuses, and the content stays.
    const under: lefts.File = .{ .path = "a/f", .area = .tree, .name = "under" };
    const blocked = try lefts.made(arena, &.{under}, &staged);
    const taken = try lefts.made(arena, &.{under}, &.{});
    try testing.expectEqual(1, try takenByRemoval(arena, &blocked, &blocked, &taken));
    // The file is there and holds something else.
    const changed: lefts.File = .{ .path = "a", .area = .tree, .name = "changed" };
    const differs = try lefts.made(arena, &.{changed}, &staged);
    const file_left = try lefts.made(arena, &.{changed}, &.{});
    try testing.expectEqual(1, try takenByRemoval(arena, &differs, &differs, &file_left));
}

test "an ignored file git replaces may go in a merge, and not in a stash" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var state = State.plain;
    state.drawn[@backingInt(drawn.Place.top)].ignored = true;
    const before = try lefts.made(arena, &.{.{ .path = "a/f", .area = .tree, .name = "own" }}, &.{});
    const nothing = try lefts.made(arena, &.{}, &.{});
    var moment: Moment = .{ .state = &state, .before = &before, .after = &nothing, .model = &nothing, .gives = .{} };
    try testing.expectEqual(0, (try losses(arena, moment)).len);
    moment.gives = .{ .ignored = false };
    try testing.expectEqual(1, (try losses(arena, moment)).len);
    // Lost by relic alone.
    moment.gives = .{};
    moment.model = &before;
    try testing.expectEqual(1, (try losses(arena, moment)).len);
}
