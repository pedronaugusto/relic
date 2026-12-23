//! What a call of relic's own did to the refs, taken back when the call
//! fails: the branch a rename moved, the refs and files a bisection made.
//! This module is package plumbing, reached by no public name.

const std = @import("std");
const Io = std.Io;
const aegis = @import("aegis");
const expect = @import("shakedown").expect;
const fs = @import("../fs/fs.zig");
const hooks = @import("../hooks.zig");

/// How one pass of an undo goes about it.
pub const Pass = struct {
    /// Whose `reference-transaction` hook is told; `null` tells none.
    hooks: ?*hooks.Runner,
    /// How long the pass waits for a lock another writer holds.
    waits: Waits = .configured,
};

const Span = aegis.units.Duration(.nanosecond, i96);

/// How long a transaction waits for a lock another writer holds.
pub const Waits = enum {
    /// As the configuration says, which may be for ever.
    configured,
    /// No longer than git's default.
    bounded,

    /// The wait where the configuration says `wanted` and git's default is
    /// `default`.
    pub fn within(waits: Waits, wanted: fs.OnContention, default: fs.OnContention) fs.OnContention {
        if (waits == .configured) return wanted;
        const most = switch (default) {
            .fail => return .fail,
            .wait => |d| d,
        };
        return switch (wanted) {
            .fail => .fail,
            .wait => |d| if (Span.fromIoDuration(d, .exact).compare(.fromIoDuration(most, .exact)) == .lt) wanted else default,
        };
    }
};

/// Take back what a failed call did, by `undo.run(io, pass)`, each step of
/// which may be done twice.
///
/// The first pass tells `runner`'s hook and waits for locks as configured,
/// and a cancel ends it, its hook and its waits with it. The undo is then
/// run again from its start with cancels blocked, so that none of it is
/// left undone: that pass tells no hook, and waits for each lock the
/// shorter of the configured wait and git's default, a tenth of a second
/// for a loose ref or a reftable's list and a second for `packed-refs`. The
/// cancel is the task's again at its next cancelation point.
///
/// Any other failure is the undo's answer, a hook's refusal among them, and
/// is not tried again.
pub fn takeBack(io: Io, runner: ?*hooks.Runner, undo: anytype) !void {
    undo.run(io, .{ .hooks = runner }) catch |err| {
        if (err != error.Canceled) return err;
        defer io.recancel();
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        return undo.run(io, .{ .hooks = null, .waits = .bounded });
    };
}

/// A step's failure passed over, as git's own undo goes on past one, but
/// for a cancel, which ends the pass.
pub fn goOn(result: anytype) Io.Cancelable!void {
    result catch |err| if (err == error.Canceled) return error.Canceled;
}

test "a blocked pass waits for the shorter of the configured wait and git's default" {
    const default: fs.OnContention = .{ .wait = .fromMilliseconds(100) };
    const short: fs.OnContention = .{ .wait = .fromMilliseconds(5) };
    const hour: fs.OnContention = .{ .wait = .fromSeconds(3600) };
    try expect.equal(default, Waits.bounded.within(.{ .wait = .max }, default));
    try expect.equal(default, Waits.bounded.within(hour, default));
    try expect.equal(short, Waits.bounded.within(short, default));
    try expect.equal(fs.OnContention.fail, Waits.bounded.within(.fail, default));
    try expect.equal(hour, Waits.configured.within(hour, default));
}

test "an undo is run again only when a cancel ended it, and a refusal is its answer" {
    const Undo = struct {
        answer: anyerror,
        passes: usize = 0,
        fn run(u: *@This(), _: Io, _: Pass) anyerror!void {
            u.passes += 1;
            return u.answer;
        }
    };
    var refused: Undo = .{ .answer = error.HookRejected };
    try expect.failure(error.HookRejected, takeBack(std.testing.io, null, &refused));
    try expect.equal(@as(usize, 1), refused.passes);
}
