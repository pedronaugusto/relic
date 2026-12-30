//! Whether the refs a command moved outlast a power cut, told once the
//! command is done.
//!
//! A reftable's list is replaced and its directory synced after it. Where the
//! sync fails every ref has moved all the same: `error.PublishedNotDurable`.
//! A command of several steps holds that error with `hold`, or runs whole in
//! `toEnd`: each step then succeeds, whatever goes with the refs is done, and
//! the outermost command returns the error last. This module is package
//! plumbing, reached by no public name.

const std = @import("std");
const aegis = @import("aegis");
const expect = @import("shakedown").expect;

/// What is owed the callers of a store's commands: the word that refs which
/// have moved may not outlast a power cut. A store has one, which those over
/// its other worktrees share.
pub const Debt = struct {
    held: aegis.Atomic(Held) = .init(.free),

    /// How many commands hold the debt, and whether anything is owed: one
    /// value, so that nothing is owed with no command left to tell it.
    const Held = enum(u32) {
        /// No command holds it, and nothing is owed.
        free = 0,
        _,

        fn of(count: u32, owed: bool) Held {
            return @fromBackingInt((count << 1) | @intFromBool(owed));
        }

        fn commands(held: Held) u32 {
            return @backingInt(held) >> 1;
        }

        fn isOwed(held: Held) bool {
            return @backingInt(held) & 1 != 0;
        }
    };

    /// One command more that holds it.
    fn enter(debt: *Debt) void {
        var was = debt.held.load(.monotonic);
        while (true) {
            was = debt.held.cmpxchgWeak(was, .of(was.commands() + 1, was.isOwed()), .acq_rel, .monotonic) orelse return;
        }
    }

    /// Note a move that is not known to be durable, for the command that
    /// holds the debt. Whether one does.
    fn owe(debt: *Debt) bool {
        var was = debt.held.load(.monotonic);
        while (was.commands() != 0) {
            was = debt.held.cmpxchgWeak(was, .of(was.commands(), true), .acq_rel, .monotonic) orelse return true;
        }
        return false;
    }

    /// One command less that holds it. Whether it was the last, with
    /// something owed, which is then its to tell.
    fn leave(debt: *Debt) bool {
        var was = debt.held.load(.monotonic);
        while (true) {
            const last = was.commands() == 1;
            was = debt.held.cmpxchgWeak(was, if (last) .free else .of(was.commands() - 1, was.isOwed()), .acq_rel, .monotonic) orelse return last and was.isOwed();
        }
    }
};

/// A command's hold on its store's `Debt`: from `hold` until `settle`, or
/// `release` where the command fails, no step of it returns
/// `error.PublishedNotDurable`. The store outlives it.
pub const Durability = struct {
    /// `null` once settled or released.
    debt: ?*Debt,

    /// The command is done: `error.PublishedNotDurable` where a ref it moved
    /// may not outlast a power cut. Of commands within one another the
    /// outermost is told, and so is the last to end of those that run beside
    /// each other over one store.
    pub fn settle(d: *Durability) error{PublishedNotDurable}!void {
        const debt = d.debt orelse return;
        d.debt = null;
        if (debt.leave()) return error.PublishedNotDurable;
    }

    /// For a `defer` beside `hold`: nothing after `settle`. A command that
    /// fails has an error of its own to return, so this one is a warning.
    pub fn release(d: *Durability) void {
        d.settle() catch |err| std.log.warn("refs that have moved may not outlast a power cut: {t}", .{err});
    }
};

/// Hold `error.PublishedNotDurable` back from every step taken through
/// `store`, a `refs.Store`, until the command is done.
pub fn hold(store: anytype) Durability {
    const debt: *Debt = store.state.debt;
    debt.enter();
    return .{ .debt = debt };
}

/// Whether a ref moved so far may not outlast a power cut, while a command
/// holds `store`'s debt: for a step that destroys what only such a ref names.
pub fn isOwed(store: anytype) bool {
    return store.state.debt.held.load(.acquire).isOwed();
}

/// What a step returns: `result`, a move that is not known to be durable a
/// success where a command holds `store`'s debt, and noted in it. For a step
/// taken in another repository, such as a submodule's, `store` is the one of
/// the command it is a step of.
pub fn settled(store: anytype, result: anytype) @TypeOf(result) {
    result catch |err| if (err != error.PublishedNotDurable or !store.state.debt.owe()) return err;
}

/// Run `command`, a function of several steps through `store`, with `args`:
/// to its end whatever is not known to be durable, and
/// `error.PublishedNotDurable` last, what the command returned released by
/// its `deinit` where it has one.
pub fn toEnd(store: anytype, comptime command: anytype, args: anytype) Returned(command) {
    var durability = hold(store);
    defer durability.release();
    const result = try @call(.auto, command, args);
    durability.settle() catch |err| {
        if (comptime hasDeinit(@TypeOf(result))) {
            var made = result;
            made.deinit();
        }
        return err;
    };
    return result;
}

fn Returned(comptime command: anytype) type {
    return @typeInfo(@TypeOf(command)).@"fn".return_type.?;
}

fn hasDeinit(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union" => @hasDecl(T, "deinit"),
        else => false,
    };
}

/// A store's stand-in: what this module reads of one.
const Holding = struct {
    state: struct { debt: *Debt },
};

const TestError = error{ PublishedNotDurable, LockHeld };

test "a move that is not known to be durable is told by the outermost command that holds it, last and once" {
    var debt: Debt = .{};
    const store: Holding = .{ .state = .{ .debt = &debt } };
    const Step = struct {
        fn move(over: Holding, result: TestError!void) TestError!void {
            return settled(over, result);
        }
        fn inner(over: Holding, done: *usize) TestError!void {
            try move(over, error.PublishedNotDurable);
            done.* += 1;
        }
        fn outer(over: Holding, done: *usize) TestError!void {
            try toEnd(over, inner, .{ over, done });
            done.* += 1;
        }
    };
    // Held by nobody, the step says it itself.
    try expect.failure(error.PublishedNotDurable, Step.move(store, error.PublishedNotDurable));
    var done: usize = 0;
    try expect.failure(error.PublishedNotDurable, toEnd(store, Step.outer, .{ store, &done }));
    try expect.equal(@as(usize, 2), done);
    // Nothing is left of it for the next command.
    try toEnd(store, Step.move, .{ store, {} });
    try expect.equal(.free, debt.held.load(.monotonic));
}

test "a command that fails otherwise returns its own error, and what it was told last is released" {
    var debt: Debt = .{};
    const store: Holding = .{ .state = .{ .debt = &debt } };
    const Step = struct {
        const Outcome = struct {
            released: *bool,
            pub fn deinit(o: *@This()) void {
                o.released.* = true;
            }
        };
        fn fails(over: Holding) TestError!void {
            try settled(over, @as(TestError!void, error.PublishedNotDurable));
            return error.LockHeld;
        }
        fn makes(over: Holding, released: *bool) TestError!Outcome {
            try settled(over, @as(TestError!void, error.PublishedNotDurable));
            return .{ .released = released };
        }
    };
    try expect.failure(error.LockHeld, toEnd(store, Step.fails, .{store}));
    try expect.equal(.free, debt.held.load(.monotonic));
    var released = false;
    try expect.failure(error.PublishedNotDurable, toEnd(store, Step.makes, .{ store, &released }));
    try std.testing.expect(released);
}
