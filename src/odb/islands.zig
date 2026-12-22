//! Delta islands, the pack writer's side (git's `in_same_island`): which
//! islands each object belongs to, and whether one may be written as a
//! delta of another.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Oid = @import("../hash/hash.zig").Oid;

pub const Error = Allocator.Error;

/// Each object's islands, a bit each. Release with `deinit`.
pub const Islands = struct {
    pub const Error = Allocator.Error;

    arena: std.heap.ArenaAllocator,
    marks: Oid.Map([]const u64) = .empty,
    /// Every distinct set in `marks`, held once: the objects of one history
    /// share nearly all of theirs, and two sets are equal when they are the
    /// same slice.
    sets: std.HashMapUnmanaged([]const u64, void, SetContext, std.hash_map.default_max_load_percentage) = .empty,
    /// Where a set is put together before it is looked up.
    scratch: []u64 = &.{},
    words: usize,

    const SetContext = struct {
        pub fn hash(_: SetContext, set: []const u64) u64 {
            return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(set));
        }

        pub fn eql(_: SetContext, a: []const u64, b: []const u64) bool {
            return std.mem.eql(u64, a, b);
        }
    };

    pub fn init(gpa: Allocator, count: usize) Islands {
        return .{ .arena = .init(gpa), .words = count / 64 + 1 };
    }

    pub fn deinit(i: *Islands) void {
        i.arena.deinit();
        i.* = undefined;
    }

    /// `oid` is in island `island`.
    pub fn mark(i: *Islands, oid: Oid, island: usize) Allocator.Error!void {
        const bits = try i.building();
        @memset(bits, 0);
        bits[island / 64] = @as(u64, 1) << @intCast(island % 64);
        try i.join(oid, try i.held(bits));
    }

    /// `oid` is in every island of `set` too, a set `marks` holds: that of
    /// an object that names it.
    pub fn join(i: *Islands, oid: Oid, set: []const u64) Allocator.Error!void {
        const slot = try i.marks.getOrPut(i.arena.allocator(), oid);
        if (!slot.found_existing) slot.value_ptr.* = set;
        const had = slot.value_ptr.*;
        if (had.ptr == set.ptr) return;
        const both = try i.building();
        for (both, had, set) |*word, x, y| word.* = x | y;
        slot.value_ptr.* = try i.held(both);
    }

    fn building(i: *Islands) Allocator.Error![]u64 {
        if (i.scratch.len == 0) i.scratch = try i.arena.allocator().alloc(u64, i.words);
        return i.scratch;
    }

    /// The one slice that holds the set `bits` spells.
    fn held(i: *Islands, bits: []const u64) Allocator.Error![]const u64 {
        if (i.sets.getKey(bits)) |set| return set;
        const a = i.arena.allocator();
        const set = try a.dupe(u64, bits);
        try i.sets.put(a, set, {});
        return set;
    }

    /// git's `in_same_island`: an object in no island may be a delta of
    /// anything; an object in no island may be no one's base; else the
    /// base must be in every island the object is.
    pub fn allows(i: *const Islands, target: Oid, base: Oid) bool {
        const t = i.marks.get(target) orelse return true;
        const b = i.marks.get(base) orelse return false;
        for (t, b) |tw, bw| if (tw & ~bw != 0) return false;
        return true;
    }
};
