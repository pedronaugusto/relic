//! The two varints git uses, which are not the same encoding.
//!
//! The *size* varint carries seven bits per byte, little-endian, and is what a
//! delta's two sizes and a pack entry's length use. The *offset* varint adds
//! one at every continuation so that no value has two spellings, and is what
//! an `ofs-delta` base and an index v4 path prefix use. Reading one with the
//! other is the classic way to read a pack slightly wrong.

const std = @import("std");
const expect = @import("../testing/expect.zig");

/// Errors from reading a varint.
pub const Error = error{
    /// The bytes ended in the middle of the number.
    Truncated,
    /// More than 64 bits of value.
    Overflow,
};

/// Read an offset varint — the biased one. Returns the value and its length.
pub fn readOffset(bytes: []const u8) Error!struct { value: u64, len: usize } {
    var r: std.Io.Reader = .fixed(bytes);
    const value = try takeOffset(&r);
    return .{ .value = value, .len = r.seek };
}

/// Take an offset varint from `r`, which reads bytes already in memory:
/// the reader's end in the middle of the number is `error.Truncated`.
pub fn takeOffset(r: *std.Io.Reader) Error!u64 {
    var c = r.takeByte() catch return error.Truncated;
    var value: u64 = c & 0x7f;
    while (c & 0x80 != 0) {
        value = std.math.add(u64, value, 1) catch return error.Overflow;
        c = r.takeByte() catch return error.Truncated;
        value = std.math.shlExact(u64, value, 7) catch return error.Overflow;
        value |= c & 0x7f;
    }
    return value;
}

/// Write an offset varint into `buf`, which must hold at least ten bytes.
/// Returns the bytes written.
pub fn writeOffset(buf: []u8, value: u64) []const u8 {
    var scratch: [16]u8 = undefined;
    var pos: usize = scratch.len - 1;
    scratch[pos] = @intCast(value & 0x7f);
    var v = value >> 7;
    while (v != 0) {
        v -= 1;
        pos -= 1;
        scratch[pos] = @as(u8, 0x80) | @as(u8, @intCast(v & 0x7f));
        v >>= 7;
    }
    const len = scratch.len - pos;
    @memcpy(buf[0..len], scratch[pos..]);
    return buf[0..len];
}

test "offset varints round trip and have one spelling each" {
    var buf: [16]u8 = undefined;
    for ([_]u64{ 0, 1, 127, 128, 129, 255, 16_383, 16_384, 1 << 40 }) |value| {
        const written = writeOffset(&buf, value);
        const read = try readOffset(written);
        try expect.equal(value, read.value);
        try expect.equal(written.len, read.len);
    }
}

test "a truncated offset varint is a named error" {
    try expect.failure(error.Truncated, readOffset(&.{}));
    try expect.failure(error.Truncated, readOffset(&.{0x80}));
}
