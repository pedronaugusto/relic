//! A pack's reverse index, `pack-<name>.rev`: its objects in the order they
//! sit in the pack, each named by its position in the `.idx`.
//!
//! git writes one beside every pack it indexes when `pack.writeReverseIndex`
//! is on, which it is by default since 2.41, and reads it to go from an
//! offset to an object without sorting the index each time. The format is
//! git's: `RIDX`, version 1, the hash function's id — 1 for SHA-1, 2 for
//! SHA-256 — then one big-endian 32-bit index position for each object by
//! ascending offset, the pack's checksum, and the checksum of everything
//! before it.

const Self = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const pack = @import("pack/entry.zig");
const fs = @import("../fs/fs.zig");
const config_mod = @import("../config/config.zig");
const chunks = @import("accelerators/chunks.zig");

const Oid = hash.Oid;

/// Errors from writing one.
pub const Error = Allocator.Error || Io.File.OpenError || fs.SyncError || Io.Writer.Error || Io.File.Writer.Error;

/// Whether `config` asks for reverse indexes: `pack.writeReverseIndex`,
/// true when unset, as git has it since 2.41.
pub fn wanted(config: ?*const config_mod.Config) config_mod.ValueError!bool {
    const c = config orelse return true;
    return c.getBool("pack.writereverseindex", true);
}

/// Write the reverse index of a pack whose `.idx` holds `entries`, sorted
/// by name as `pack.writeIndexFile` leaves them, to `sub_path` in `dir`.
pub const WriteOptions = struct {
    kind: hash.Kind,
    entries: []const pack.IndexEntry,
    pack_checksum: Oid,
    sync: fs.Sync = .none,
};

pub fn write(
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    sub_path: []const u8,
    options: WriteOptions,
) Self.Error!void {
    const kind = options.kind;
    const entries = options.entries;
    const pack_checksum = options.pack_checksum;
    const sync = options.sync;
    const positions = try gpa.alloc(u32, entries.len);
    defer gpa.free(positions);
    for (positions, 0..) |*p, i| p.* = @intCast(i);
    // Ties broken by position: a total order, so the unstable sort keeps no choice.
    std.mem.sortUnstable(u32, positions, entries, struct {
        fn lessThan(e: []const pack.IndexEntry, a: u32, b: u32) bool {
            if (e[a].offset != e[b].offset) return e[a].offset < e[b].offset;
            return a < b;
        }
    }.lessThan);

    var buffer: [8192]u8 = undefined;
    const file = try dir.createFile(io, sub_path, .{ .exclusive = false, .truncate = true });
    var failed = true;
    defer if (failed) {
        file.close(io);
        // The write's error is the one to report; a temporary left behind is what git gc prunes.
        fs.removeLeftover(io, dir, sub_path);
    };
    var fw = file.writer(io, &buffer);
    // The file's own error, not the interface's WriteFailed.
    writeBody(&fw.interface, kind, positions, pack_checksum) catch return fw.err orelse error.WriteFailed;
    try fs.syncFile(io, file, .{ .policy = sync });
    file.close(io);
    failed = false;
}

/// The hash function's id in the header.
fn hashId(kind: hash.Kind) u32 {
    return switch (kind) {
        .sha1 => 1,
        .sha256 => 2,
    };
}

/// Errors from checking one.
pub const CheckError = error{
    /// The bytes are not the reverse index of the pack.
    CorruptReverseIndex,
};

/// The pack a reverse index is checked against.
pub const CheckInputs = struct {
    kind: hash.Kind,
    /// The position in the `.idx` of each object, by ascending offset.
    positions: []const u32,
    pack_checksum: Oid,
};

/// Check `bytes`, a whole `.rev` file, as `git fsck` does: its length, its
/// header, each position and its own checksum. The pack's checksum in it is
/// compared too.
pub fn check(bytes: []const u8, of: CheckInputs) CheckError!void {
    const raw_len = of.kind.rawLen();
    const rows_end = 12 + of.positions.len * 4;
    if (bytes.len != rows_end + 2 * raw_len) return error.CorruptReverseIndex;
    if (!std.mem.eql(u8, bytes[0..4], "RIDX")) return error.CorruptReverseIndex;
    if (std.mem.readInt(u32, bytes[4..8], .big) != 1) return error.CorruptReverseIndex;
    if (std.mem.readInt(u32, bytes[8..12], .big) != hashId(of.kind)) return error.CorruptReverseIndex;
    for (of.positions, 0..) |position, i| {
        if (std.mem.readInt(u32, bytes[12 + i * 4 ..][0..4], .big) != position) return error.CorruptReverseIndex;
    }
    if (!std.mem.eql(u8, bytes[rows_end..][0..raw_len], of.pack_checksum.raw())) return error.CorruptReverseIndex;
    if (!chunks.whole(of.kind, bytes)) return error.CorruptReverseIndex;
}

/// The header, each position in pack order, the pack's checksum and the
/// file's own, through `out` and flushed.
fn writeBody(out: *Io.Writer, kind: hash.Kind, positions: []const u32, pack_checksum: Oid) Io.Writer.Error!void {
    var hasher: hash.Hasher = .init(kind);
    var head: [12]u8 = undefined;
    @memcpy(head[0..4], "RIDX");
    std.mem.writeInt(u32, head[4..8], 1, .big);
    std.mem.writeInt(u32, head[8..12], hashId(kind), .big);
    hasher.update(&head);
    try out.writeAll(&head);
    for (positions) |p| {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, p, .big);
        hasher.update(&bytes);
        try out.writeAll(&bytes);
    }
    const checksum = pack_checksum.raw()[0..kind.rawLen()];
    hasher.update(checksum);
    try out.writeAll(checksum);
    const own = hasher.final();
    try out.writeAll(own.raw()[0..kind.rawLen()]);
    try out.flush();
}
