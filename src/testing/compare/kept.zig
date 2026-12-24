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
const drawn = @import("state.zig");
const lefts = @import("left.zig");
const Gives = @import("operation.zig").Gives;
const State = drawn.State;
const Left = lefts.Left;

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

/// Whether `m.after` has a content nowhere that nothing allows to be gone.
/// Each is noted, given a case to note it in.
pub fn lost(given: ?*shakedown.Case, m: Moment) bool {
    var any = false;
    for (m.before.files) |file| {
        if (m.after.holds(file.name) or mayTakeFile(m, file)) continue;
        if (given) |case| case.note("lost: what {s} held ({t})", .{ file.path, file.area });
        any = true;
    }
    for (m.before.staged) |entry| {
        // The submodule's own repository has its commit, or never had it,
        // and a path staged as coming has no content yet.
        if (entry.submodule or std.mem.eql(u8, entry.name, no_content) or m.after.holds(entry.name) or mayTakeStaged(m, entry)) continue;
        if (given) |case| case.note("lost: what the index had at {s}, stage {d} ({s})", .{ entry.path, entry.stage, entry.name });
        any = true;
    }
    var it = m.before.named.iterator();
    while (it.next()) |item| {
        const name = item.key_ptr.*;
        if (m.after.holds(name) or isStaged(m.before, name)) continue;
        // A stash popped or put back is a commit whose contents are in
        // files again. Each of those is held to the rule by itself.
        if (item.value_ptr.* == .commit and !m.model.holds(name)) continue;
        if (m.gives.as_git and !m.model.holds(name)) continue;
        if (given) |case| case.note("lost: {t} {s}, which a ref, a log or a stash reached", .{ item.value_ptr.*, name });
        any = true;
    }
    return any;
}

/// The blob of nothing, which `git add -N` stages.
const no_content = "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391";

fn isStaged(l: *const Left, name: []const u8) bool {
    for (l.staged) |entry| if (std.mem.eql(u8, entry.name, name)) return true;
    return false;
}

fn isFile(l: *const Left, path: []const u8) bool {
    for (l.files) |file| if (file.area == .tree and std.mem.eql(u8, file.path, path)) return true;
    return false;
}

fn within(gives: Gives, path: []const u8) bool {
    return drawn.isUnder(path, gives.under orelse return true);
}

fn mayTakeFile(m: Moment, file: lefts.File) bool {
    const model_took = !m.model.holds(file.name);
    if (m.gives.as_git and model_took) return true;
    if (file.area != .tree) return false;
    // An ignored file is one git replaces without a word.
    if (m.state.ignores(file.path) and model_took) return true;
    if (!within(m.gives, file.path)) return false;
    if (m.before.conflictAt(file.path)) return m.gives.conflicted or m.gives.tracked;
    const entry = m.before.entryAt(file.path) orelse return m.gives.untracked and model_took;
    if (m.gives.tracked) return true;
    return m.gives.staged and std.mem.eql(u8, entry.name, file.name);
}

fn mayTakeStaged(m: Moment, entry: lefts.Staged) bool {
    if (m.gives.as_git and !m.model.holds(entry.name)) return true;
    if (!within(m.gives, entry.path)) return false;
    if (m.gives.vanished and !isFile(m.before, entry.path)) return true;
    return m.gives.staged or (entry.stage != 0 and m.gives.conflicted);
}
