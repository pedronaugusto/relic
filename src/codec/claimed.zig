//! Memory for bytes whose number their own source states: a pack entry's
//! size, a patch's, an import stream's. The statement costs its writer a
//! few bytes, so the memory follows what is really there: it grows as the
//! bytes arrive (`room`), or a size the deflated bytes at hand cannot come
//! to is refused (`mostInflated`).

const std = @import("std");
const expect = @import("shakedown").expect;

/// The most taken for a stated size before any of its bytes arrived.
pub const first_room: usize = 16 << 20;

/// The most a deflate stream inflates to per byte of it: a 258-byte match
/// in two one-bit codes (zlib's maximum compression factor, 1032:1).
const deflate_widest = 1032;

/// The room to have before more bytes are stored, `have` of the `stated`
/// being there: all of it up to `first_room`, and past that twice what has
/// arrived. More than `have` until `have` is `stated`.
pub fn room(have: usize, stated: usize) usize {
    return @min(stated, have +| @max(have, first_room));
}

/// The most that `deflated` bytes of a deflate stream, with or without a
/// container around it, can inflate to.
pub fn mostInflated(deflated: usize) usize {
    return deflated *| deflate_widest;
}

test "room is what is stated up to the first room, and then twice what arrived" {
    try expect.equal(@as(usize, 0), room(0, 0));
    try expect.equal(@as(usize, 5), room(0, 5));
    try expect.equal(first_room, room(0, first_room));
    try expect.equal(first_room, room(0, std.math.maxInt(usize)));
    try expect.equal(first_room + 1, room(first_room, first_room + 1));
    try expect.equal(6 * first_room, room(3 * first_room, 7 * first_room));
    try expect.equal(@as(usize, std.math.maxInt(usize)), room(std.math.maxInt(usize) - 1, std.math.maxInt(usize)));
}
