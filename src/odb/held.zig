//! The objects a database keeps in memory until they are written out or
//! dropped (`Odb.holdWrites`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const Oid = hash.Oid;

/// The objects held, and what they take.
pub const Held = struct {
    objects: Oid.Map(Object) = .empty,
    /// Their names by first byte, each in the order they came: what an
    /// abbreviated name is looked for in, and the order they are written in.
    names: [256]std.ArrayList(Oid) = @splat(.empty),
    /// The length of all their bodies.
    bytes: u64 = 0,

    pub const Object = struct { type: object.Type, bytes: []u8 };

    pub fn deinit(held: *Held, gpa: Allocator) void {
        var it = held.objects.valueIterator();
        while (it.next()) |found| gpa.free(found.bytes);
        held.objects.deinit(gpa);
        for (&held.names) |*names| names.deinit(gpa);
        held.* = undefined;
    }

    /// Take `bytes`, allocated with `gpa`, as the object `oid`, which is not
    /// held yet. On an error they stay the caller's.
    pub fn add(held: *Held, gpa: Allocator, oid: Oid, found: Object) Allocator.Error!void {
        const names = &held.names[oid.raw()[0]];
        try names.ensureUnusedCapacity(gpa, 1);
        try held.objects.putNoClobber(gpa, oid, found);
        names.appendAssumeCapacity(oid);
        held.bytes += found.bytes.len;
    }
};

test "an object that finds no memory stays its caller's" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            var held: Held = .{};
            defer held.deinit(gpa);
            for ([_][]const u8{ "one", "two", "three" }) |text| {
                const bytes = try gpa.dupe(u8, text);
                errdefer gpa.free(bytes);
                try held.add(gpa, hash.Hasher.object(.sha1, "blob", text), .{ .type = .blob, .bytes = bytes });
            }
            try std.testing.expectEqual(@as(u64, 11), held.bytes);
        }
    }.run, .{});
}
