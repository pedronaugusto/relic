//! The hook runner an operation makes for a submodule from the one it was
//! given for the superproject.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hooks_mod = @import("../hooks.zig");
const Repository = @import("../repo/repo.zig").Repository;

/// All errors reported by this namespace.
pub const Error = hooks_mod.InitError;

/// A runner of `repo`'s hooks with the permission and the options of
/// `given`, since a runner is one repository's and one task's; `null` when
/// `given` is.
pub fn ownRunner(io: Io, repo: *Repository, given: ?*const hooks_mod.Runner) hooks_mod.InitError!?hooks_mod.Runner {
    const caller = given orelse return null;
    return try repo.hookRunner(io, caller.programs, caller.options);
}

/// Hand what the hooks of `own` printed to `given`, the caller's.
pub fn takeOutput(own: *?hooks_mod.Runner, given: ?*hooks_mod.Runner) Allocator.Error!void {
    const caller = given orelse return;
    const runner = if (own.*) |*r| r else return;
    try caller.captured.appendSlice(caller.gpa, runner.captured.items);
    runner.captured.clearRetainingCapacity();
}

/// The operation `own` was made for failed: what its hooks printed handed
/// to `given`, the caller's, and the one that stopped it where one did.
pub fn takeFailure(own: *?hooks_mod.Runner, given: ?*hooks_mod.Runner) Allocator.Error!void {
    const caller = given orelse return;
    const runner = if (own.*) |*r| r else return;
    if (runner.failure.event().len != 0) caller.failure = runner.failure;
    try takeOutput(own, given);
}
