//! Byte order, git's `strcmp` order, for lists of strings, in one place.
//!
//! Every list of names, paths or lines relic sorts by bytes sorts here, through one
//! comparator per string type. A sort's code is compiled once per comparator: relic's
//! 85 call sites, each with a comparator of its own, made 85 copies of `std.mem.sort`'s
//! block sort, about 9,000 LLVM instructions each in ReleaseSafe, 13% of what LLVM was
//! handed for the test binary (consolidate-4, 2026-12-15: 155 block sorts in all, the
//! release compile past its job's time on hosted x86_64). Unstable (pdq) and stable
//! sorts give the same list here: two strings that compare equal are the same bytes, so
//! no order between them can be seen.

const std = @import("std");

/// Sorts `items` into byte order. `Bytes` is `[]const u8` or `[]u8`.
pub fn bytes(comptime Bytes: type, items: []Bytes) void {
    std.mem.sortUnstable(Bytes, items, {}, Less(Bytes).less);
}

/// Whether `a` sorts before `b` in byte order.
pub fn lessBytes(a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn Less(comptime Bytes: type) type {
    return struct {
        fn less(_: void, a: Bytes, b: Bytes) bool {
            return lessBytes(a, b);
        }
    };
}

test "byte order is strcmp's: a prefix first, bytes as unsigned, upper case before lower" {
    var names = [_][]const u8{ "b", "a/b", "a", "\xff", "B", "a.b", "a-b", "" };
    bytes([]const u8, &names);
    const want = [_][]const u8{ "", "B", "a", "a-b", "a.b", "a/b", "b", "\xff" };
    for (want, names) |w, n| try std.testing.expectEqualStrings(w, n);
}

test "owned strings sort as borrowed ones do" {
    const gpa = std.testing.allocator;
    var names: [3][]u8 = undefined;
    for (&names, [_][]const u8{ "refs/tags/v1", "HEAD", "refs/heads/main" }) |*n, s| n.* = try gpa.dupe(u8, s);
    defer for (names) |n| gpa.free(n);
    bytes([]u8, &names);
    try std.testing.expectEqualStrings("HEAD", names[0]);
    try std.testing.expectEqualStrings("refs/heads/main", names[1]);
    try std.testing.expectEqualStrings("refs/tags/v1", names[2]);
}
