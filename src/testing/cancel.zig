//! Cancellation proved per loop: a computation runs as a task
//! through `io.concurrent`, is canceled at one of its own cancellation
//! points, and must hand `error.Canceled` back.
//!
//! The task's `Io` is wrapped so that every `checkCancel` is counted. The
//! `at`-th one stops there, in a wait that only the cancel ends, and the
//! test cancels the task once it is stopped. That point then returns
//! `error.Canceled`, as Zig's cancel makes the task's next point do, and the
//! loop must return it rather than run on. No sleep and no input sized to
//! take seconds: the count is the progress, and where the cancel lands is a
//! step of the loop under test, so a loop with no point in it never gets
//! there and fails. `counted` runs the same computation without a cancel, so
//! a test can check that the answer is unchanged and the points are one per
//! step.
//!
//! Each run holds its own counts in a `Counter`, a layer over the caller's
//! `Io`.

const std = @import("std");
const expect = @import("shakedown").expect;
const Io = std.Io;
const testing = std.testing;
const reactor = @import("reactor");
const shakedown = @import("shakedown");

pub const Points = struct {
    /// The point to stop at, counted from 1; 0 never stops.
    stop_at: u64 = 0,
    seen: std.atomic.Value(u64) = .init(0),
    after_stop: std.atomic.Value(u64) = .init(0),
    /// Set when the task reaches `stop_at` or returns, whichever is first.
    reached: Io.Event = .unset,
    finished: std.atomic.Value(bool) = .init(false),
    /// Never changed: the stopped point waits on it until the cancel wakes it.
    parked: u32 = 0,
};

/// The caller's `Io` with every `checkCancel` a cancel can reach counted,
/// stopping at `Points.stop_at`.
pub const Counter = shakedown.Layer(Points, .{ .checkCancel = checkCancel });

fn checkCancel(userdata: ?*anyopaque) Io.Cancelable!void {
    const l = Counter.of(userdata);
    // Under cancel protection this is no point: no cancel is told there, so
    // what cleans up is not running on, and a stop there would never end.
    const protection = l.base.swapCancelProtection(.blocked);
    _ = l.base.swapCancelProtection(protection);
    if (protection == .blocked) return l.base.checkCancel();
    const n = l.state.seen.fetchAdd(1, .monotonic) + 1;
    if (l.state.stop_at != 0 and n > l.state.stop_at) _ = l.state.after_stop.fetchAdd(1, .monotonic);
    if (n != l.state.stop_at) return l.base.vtable.checkCancel(l.base.userdata);
    l.state.reached.set(l.base);
    // A futex wait is a cancellation point: it returns `error.Canceled`
    // once the test cancels, and before that only on a spurious wake.
    while (true) try l.base.futexWait(u32, &l.state.parked, 0);
}

/// `io` wrapped to count the cancellation points the computation asks,
/// without ever stopping; `points` reads the count. Run it through the
/// counter's `io()`, the counter held where it stays put.
pub fn counted(io: Io) Counter {
    return .init(io, .{});
}

/// How many cancellation points the computation run under `counter` asked.
pub fn points(counter: *const Counter) u64 {
    return counter.state.seen.load(.monotonic);
}

/// Run `function(io, args...)` as a task on `io`, cancel it at its `at`-th
/// cancellation point, and expect `error.Canceled` back. It fails if the
/// computation ends before reaching that point, and if it asked more than
/// `after` points past it on its way out.
pub fn expectCanceled(io: Io, at: u64, after: u64, function: anytype, args: anytype) !void {
    std.debug.assert(at != 0);
    var counter: Counter = .init(io, .{ .stop_at = at });
    var future = try io.concurrent(Stopping(function, @TypeOf(args)).run, .{ counter.io(), &counter.state, io, args });
    counter.state.reached.waitUncancelable(io);
    if (counter.state.finished.load(.monotonic)) {
        // Ending at all is the failure; how it ended says where to look.
        const how: []const u8 = if (future.await(io)) |_| "an answer" else |err| @errorName(err);
        std.debug.print("the computation ended after {d} cancellation points, before point {d}, with {s}\n", .{ points(&counter), at, how });
        return error.TestUnexpectedResult;
    }
    const result = future.cancel(io);
    if (result) |_| {
        std.debug.print("the computation stopped at point {d} was canceled and finished all the same\n", .{at});
        return error.TestUnexpectedResult;
    } else |err| try expect.equal(error.Canceled, err);
    const past = counter.state.after_stop.load(.monotonic);
    if (past > after) {
        std.debug.print("canceled at point {d}, the computation asked {d} more on its way out, where {d} may be\n", .{ at, past, after });
        return error.TestUnexpectedResult;
    }
}

/// Run `function(io, args...)`, which returns nothing, as a task on `io`, and
/// expect it to end before its `within`-th cancellation point: a bound for a
/// loop that a fault would keep going for ever. It is canceled there.
pub fn expectEnds(io: Io, within: u64, function: anytype, args: anytype) !void {
    std.debug.assert(within != 0);
    var counter: Counter = .init(io, .{ .stop_at = within });
    var future = try io.concurrent(Stopping(function, @TypeOf(args)).run, .{ counter.io(), &counter.state, io, args });
    counter.state.reached.waitUncancelable(io);
    if (counter.state.finished.load(.monotonic)) return future.await(io);
    future.cancel(io) catch |err| std.debug.print("canceled with {s}\n", .{@errorName(err)});
    std.debug.print("the computation did not end in {d} cancellation points\n", .{within});
    return error.TestUnexpectedResult;
}

/// `function` as a task that says when it reaches its stop or returns.
fn Stopping(comptime function: anytype, comptime Args: type) type {
    return struct {
        fn run(task_io: Io, state: *Points, base: Io, args: Args) @typeInfo(@TypeOf(function)).@"fn".return_type.? {
            defer {
                state.finished.store(true, .monotonic);
                state.reached.set(base);
            }
            return @call(.auto, function, .{task_io} ++ args);
        }
    };
}

/// Run `body(context, io)` on each backend the host has: `std.Io.Threaded`,
/// then an evented one, reactor's runtime (kqueue on macOS, io_uring or
/// epoll on Linux), where it has one. Zig 0.17's own evented backends
/// (`std.Io.Evented`) do not build.
pub fn eachBackend(context: anytype, comptime body: fn (@TypeOf(context), Io) anyerror!void) !void {
    const gpa = testing.allocator;
    {
        var threaded: Io.Threaded = .init(gpa, .{});
        defer threaded.deinit();
        try body(context, threaded.io());
    }
    const runtime = try gpa.create(reactor.Runtime);
    defer gpa.destroy(runtime);
    // Stacks as deep as a thread's, for the computations under test.
    runtime.init(gpa, .{ .workers = 2, .max_tasks = 64, .stack_size = .fromRaw(16 << 20), .report_after = null }) catch |err| switch (err) {
        error.BackendUnavailable => return,
        else => |e| return e,
    };
    defer runtime.deinit();
    try body(context, runtime.io());
}

fn spin(io: Io, steps: u64) Io.Cancelable!u64 {
    var i: u64 = 0;
    while (i < steps) : (i += 1) try io.checkCancel();
    return i;
}

fn spinNoPoints(io: Io, steps: u64) Io.Cancelable!u64 {
    _ = io;
    var i: u64 = 0;
    while (i < steps) : (i += 1) std.mem.doNotOptimizeAway(i);
    return i;
}

fn selfTest(_: void, io: Io) !void {
    var counter = counted(io);
    try expect.equal(@as(u64, 1000), try spin(counter.io(), 1000));
    try expect.equal(@as(u64, 1000), points(&counter));
    try expectCanceled(io, 500, 0, spin, .{1000});
    // A loop that ends before the point asked for, and one with none.
    try expect.failure(error.TestUnexpectedResult, expectCanceled(io, 2000, 0, spin, .{1000}));
    try expect.failure(error.TestUnexpectedResult, expectCanceled(io, 1, 0, spinNoPoints, .{1000}));
}

test "a loop with a point per step is canceled at the step asked for, and one that ends first or has no point fails, on each backend" {
    try eachBackend({}, selfTest);
}
