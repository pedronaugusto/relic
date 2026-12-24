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

pub const Fault = struct {
    id: []const u8,
    what: []const u8,
    /// Whether an operation that failed with `failure` failed by it.
    meets: *const fn (met: Met, failure: anyerror) bool,
};

pub const all = [_]Fault{
    .{ .id = "relic-1-1", .what = "a rename that changes only case is refused where the disk folds case", .meets = caseRename },
    .{ .id = "relic-17-2", .what = "a fast-forward stops half way at a staged file where a directory goes", .meets = stagedFileAbove },
    .{ .id = "relic-17-1", .what = "a conflict that keeps our side of a file the sparse checkout leaves out writes no file", .meets = conflictWithoutFile },
    .{ .id = "relic-53-2", .what = "a reset and a stash read no sparse.expectFilesOutsideOfPatterns", .meets = expectedFilesReset },
    .{ .id = "late-3", .what = "a move to another tree does not take the files the sparse patterns leave out away again", .meets = patternsNotApplied },
};

/// The fault `met` failed by, or null for one nobody has listed.
pub fn found(met: Met, failure: anyerror) ?*const Fault {
    for (&all) |*fault| if (fault.meets(met, failure)) return fault;
    return null;
}

fn caseRename(met: Met, failure: anyerror) bool {
    if (!on_purpose.folds or !met.state.settings.case_rename) return false;
    return failure == error.EndsOtherThanGit and refusedWith(met, error.UntrackedWouldBeOverwritten);
}

fn stagedFileAbove(met: Met, failure: anyerror) bool {
    if (failure != error.EndsOtherThanGit) return false;
    return (met.op == .change or met.op == .merge) and refusedWith(met, error.NotDir);
}

fn refusedWith(met: Met, err: anyerror) bool {
    const why = met.why orelse return false;
    return met.relic == .refused and why == err;
}

fn conflictWithoutFile(met: Met, failure: anyerror) bool {
    if (failure != error.LeavesOtherThanGit or met.relic != .stopped) return false;
    for (met.theirs.staged) |entry| {
        if (entry.stage != 0 and met.state.leavesOut(entry.path)) return onlyOutside(met);
    }
    return false;
}

fn expectedFilesReset(met: Met, failure: anyerror) bool {
    if (met.state.settings.sparse != .cone_expecting_files) return false;
    if (failure != error.LeavesOtherThanGit and failure != error.ContentLost) return false;
    return switch (met.op) {
        .change, .reset, .merge, .pick, .revert, .rebase, .stash_push, .stash_pop, .abort => onlyOutside(met),
        else => false,
    };
}

fn patternsNotApplied(met: Met, failure: anyerror) bool {
    if (met.state.settings.sparse == .none or failure != error.LeavesOtherThanGit) return false;
    return switch (met.op) {
        .change, .reset, .merge, .pick, .revert, .rebase, .stash_push, .stash_pop, .abort => onlyOutside(met),
        else => false,
    };
}

/// Whether git and relic left the same but for files, and entries of the
/// index, that the sparse patterns leave out.
fn onlyOutside(met: Met) bool {
    for (std.enums.values(lefts.Part)) |part| {
        const theirs = met.theirs.parts.get(part);
        const ours = met.ours.parts.get(part);
        if (!areOutside(met.state, part, theirs, ours) or !areOutside(met.state, part, ours, theirs)) return false;
    }
    return true;
}

/// Whether each line of `lines` that `others` has not is about a path the
/// patterns leave out.
fn areOutside(state: *const drawn.State, part: lefts.Part, lines: []const []const u8, others: []const []const u8) bool {
    for (lines) |line| {
        if (lefts.has(others, line)) continue;
        const path = pathOf(part, line) orelse return false;
        if (!state.leavesOut(path)) return false;
    }
    return true;
}

/// The path in the working tree a line is about, a directory's with a `/`
/// after it.
fn pathOf(part: lefts.Part, line: []const u8) ?[]const u8 {
    switch (part) {
        .tree => {
            const path = std.mem.cutPrefix(u8, line, "work/") orelse return null;
            const end = std.mem.findScalar(u8, path, ' ') orelse path.len;
            return path[0..end];
        },
        .index => {
            const tab = std.mem.findScalar(u8, line, '\t') orelse return null;
            return line[tab + 1 ..];
        },
        else => return null,
    }
}
