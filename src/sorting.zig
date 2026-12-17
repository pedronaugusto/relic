//! relic's stable sort, compiled once.
//!
//! `std.mem.sort` is a block sort compiled again for each element type and comparator:
//! relic's 41 stable sorts were 41 copies, about 5% of the LLVM IR of each suite binary
//! (consolidate-4, 2026-12-17: relic-tests part 1, aarch64-macos ReleaseSafe, 5.4% of
//! LLVM's input; with every one an insertion sort instead, 4.4% fewer instructions for
//! the whole compile). Here the block sort is compiled once, over the places of the items,
//! comparing through the caller's own comparator; each caller adds only a few
//! instructions of its own: the call to its comparator and the copy back.
//!
//! Sorts whose ties can never be seen sort unstably, by `std.mem.sortUnstable` or
//! text/order.zig; a few small fixed lists with no allocator at hand take
//! `std.sort.insertion`, itself stable and a few hundred instructions.

const std = @import("std");
const expect = @import("testing/expect.zig");
const Allocator = std.mem.Allocator;

/// Sorts `items` by `lessThan` as `std.mem.sort` does: rising, and equal items in the
/// order they had. `gpa` holds a copy of the items and their places while it sorts.
pub fn stable(
    comptime T: type,
    gpa: Allocator,
    items: []T,
    context: anytype,
    comptime lessThan: fn (@TypeOf(context), T, T) bool,
) Allocator.Error!void {
    if (items.len < 2) return;
    const Bound = struct {
        items: []const T,
        context: @TypeOf(context),
        fn less(erased: *const anyopaque, a: usize, b: usize) bool {
            const bound: *const @This() = @ptrCast(@alignCast(erased));
            return lessThan(bound.context, bound.items[a], bound.items[b]);
        }
    };
    const copy = try gpa.dupe(T, items);
    defer gpa.free(copy);
    const places = try gpa.alloc(usize, items.len);
    defer gpa.free(places);
    for (places, 0..) |*place, i| place.* = i;
    const bound: Bound = .{ .items = copy, .context = context };
    sortPlaces(places, .{ .bound = &bound, .less = Bound.less });
    for (items, places) |*item, place| item.* = copy[place];
}

/// What a place sorts by: the caller's comparator, over its items, behind one pointer.
const Order = struct {
    bound: *const anyopaque,
    less: *const fn (*const anyopaque, usize, usize) bool,

    fn lessThan(order: Order, a: usize, b: usize) bool {
        return order.less(order.bound, a, b);
    }
};

/// The one block sort: places, by what is at them. A place sorts after an equal one it
/// came after, so the sort of the places is the stable sort of the items.
fn sortPlaces(places: []usize, order: Order) void {
    std.mem.sort(usize, places, order, Order.lessThan);
}

const testing = std.testing;

const Pair = struct { key: u8, at: u16 };

fn byKey(_: void, a: Pair, b: Pair) bool {
    return a.key < b.key;
}

test "equal items keep the order they had, as std.mem.sort keeps them" {
    var items: [12]Pair = undefined;
    const keys = [_]u8{ 3, 1, 3, 0, 1, 3, 2, 0, 2, 1, 3, 0 };
    for (&items, keys, 0..) |*item, key, i| item.* = .{ .key = key, .at = @intCast(i) };
    var want = items;
    std.mem.sort(Pair, &want, {}, byKey);
    try stable(Pair, testing.allocator, &items, {}, byKey);
    try expect.equalSlices(Pair, &want, &items);
}

test "any list sorts as std.mem.sort sorts it, ties and all" {
    var prng: std.Random.DefaultPrng = .init(0x5027);
    const random = prng.random();
    for (0..200) |_| {
        var items: [64]Pair = undefined;
        const n = random.uintAtMost(usize, items.len);
        for (items[0..n], 0..) |*item, i| item.* = .{ .key = random.uintLessThan(u8, 6), .at = @intCast(i) };
        var want = items;
        std.mem.sort(Pair, want[0..n], {}, byKey);
        try stable(Pair, testing.allocator, items[0..n], {}, byKey);
        try expect.equalSlices(Pair, want[0..n], items[0..n]);
    }
}

test "a comparator's context is the caller's, and an allocation that fails leaves the items as they were" {
    const Descending = struct {
        fn less(flip: bool, a: Pair, b: Pair) bool {
            return if (flip) a.key > b.key else a.key < b.key;
        }
    };
    var items = [_]Pair{ .{ .key = 1, .at = 0 }, .{ .key = 3, .at = 1 }, .{ .key = 2, .at = 2 } };
    try stable(Pair, testing.allocator, &items, true, Descending.less);
    try expect.equalSlices(u8, &.{ 3, 2, 1 }, &.{ items[0].key, items[1].key, items[2].key });

    var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 1 });
    const before = items;
    try expect.failure(error.OutOfMemory, stable(Pair, failing.allocator(), &items, false, Descending.less));
    try expect.equalSlices(Pair, &before, &items);
}
