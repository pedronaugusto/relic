const std = @import("std");
const hash = @import("../../hash/hash.zig");
const Oid = hash.Oid;
/// One entry, as the index will need it: its name, where it begins in the
/// pack, and the CRC32 of its bytes there.
pub const IndexEntry = struct {
    oid: Oid,
    offset: u64,
    crc: u32,

    /// By name, and two of one name (a pack may hold an object twice) by
    /// offset: a total order, so an unstable sort keeps no choice.
    pub fn sort(items: []IndexEntry) void {
        std.mem.sortUnstable(IndexEntry, items, {}, before);
    }

    fn before(_: void, a: IndexEntry, b: IndexEntry) bool {
        return switch (a.oid.order(b.oid)) {
            .lt => true,
            .gt => false,
            .eq => a.offset < b.offset,
        };
    }
};
