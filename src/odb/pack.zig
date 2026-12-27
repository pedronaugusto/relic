//! Packfiles, and the `.idx` beside them.
//!
//! A pack is read and written. Reading, both delta kinds resolve, the chain
//! is bounded by a depth cap and a visited set so neither a cycle nor a
//! thousand-deep chain is a hang, and every entry can be rehashed against
//! the name the index gives it. Writing, `Writer` makes the pack a repack or
//! a push sends — to a file, or streamed to a writer — with deltas git's
//! way, and `writeIndexFile` makes the `.idx`, byte for byte git's, for it
//! and for a pack received by `index_pack.zig`.

const ErrorNamespace = @This();
const Self = @This();
const retention = @import("keep.zig");

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const shakedown = @import("shakedown");
const airlock_testing = @import("airlock.testing");
const io_mod = @import("../testing/io.zig");
const testtmp = @import("../testing/tmp.zig");
const entry_mod = @import("pack/entry.zig");
const input = @import("pack/input.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const warp = @import("warp");

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const claimed = @import("../codec.zig").claimed;
const delta = @import("../codec.zig").delta;
const Rows = @import("../codec.zig").Rows;
const rev_index = @import("rev_index.zig");
const mtimes = @import("mtimes.zig");
const fs = @import("../fs/fs.zig");

const Oid = hash.Oid;
const Kind = hash.Kind;

/// The magic a version 2 index begins with. Version 1 has no magic at all,
/// which is how the two are told apart.
pub const idx_magic = "\xfftOc";

/// How deep a delta chain may be before it is refused.
///
/// git's own packer defaults to 50 and a real pack measured here had exactly
/// one object at that depth, with a median of 3. But `pack.depth` is a
/// setting and the format's own field allows 4 095, so the cap is the
/// format's limit. What a chain adds up to is not bounded, as git bounds it
/// not: a delta and what it is applied to are let go before the next, so
/// `Pack.ReadOptions.max_bytes` bounds what is held at once.
pub const default_max_depth: u32 = 4095;

/// The unit a positional pack read is made in. Every read of a block starts
/// at a multiple of this many bytes into the file and covers one block, so
/// where a read lands depends on the bytes wanted and never on the reads
/// before it.
pub const read_block_bytes = input.read_block_bytes;

/// How many bytes of a pack its positional reads keep by default: up to
/// 32 MiB, never more than the pack, each block allocated when it is first
/// read. A pack this size or smaller is read at most once whatever order
/// its objects are read in, as a memory map would read it, without the map.
/// Reading 24,000 blobs in name order from a 14.5 MB pack made a read call
/// for nearly every blob with 256 KiB, which cost a fifth of the time.
pub const default_read_cache_bytes = 32 * 1024 * 1024;

/// An entry whose stated size is at least this streams through a buffer of
/// its own rather than through the blocks.
const stream_entry_bytes = 64 * 1024;
/// How much a streamed entry reads at a time.
const stream_buffer_bytes = 64 * 1024;

/// One slot of a pack's block cache.
const Slot = input.Slot;

/// The mapped pack's bytes from `at` on, or `null` past their end.
pub fn mappedFrom(mem: []const u8, at: u64) ?[]const u8 {
    const start: usize = std.math.cast(usize, at) orelse return null;
    if (start > mem.len) return null;
    return mem[start..];
}

/// Errors from opening or reading a pack index.
pub const IndexError = error{
    /// The file was shorter than its own headers say.
    TruncatedIndex,
    /// The magic was there but the version was not 2: git's "index file
    /// is version %d; this build only handles version 2". A version 1 index
    /// has no magic at all.
    UnknownIndexVersion,
    /// The fanout does not rise, or its last entry is not the object count.
    CorruptIndexFanout,
    /// The object names fall somewhere. One given twice running does not: a
    /// pack may hold an object twice, as git's index-pack takes one that
    /// does.
    UnsortedIndex,
    /// A 4-byte offset had its high bit set but the 8-byte table has no such
    /// row.
    BadLargeOffset,
    /// The trailing digest did not match the index bytes before it.
    ChecksumMismatch,
    /// A position past the index's last object: a corrupt bitmap, graph or
    /// multi-pack index named it.
    PositionOutOfRange,
} || Allocator.Error || aegis.own.ReadFileError;

/// A packfile's `.idx`, version 2 or the version 1 git still reads.
///
/// Version 1 has no magic, no CRCs and no 64-bit offsets: each entry is a
/// 4-byte offset and a name, after the fanout. The whole file is held in memory: it is about twenty-six bytes per object
/// and every lookup is a bisection inside it, so there is nothing to gain by
/// leaving it on the disk.
pub const Index = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    kind: Kind,
    /// The file, which the index owns and the tables below are cut from.
    bytes: []const u8,
    /// 1 or 2.
    version: u32,
    /// How many objects the pack holds: the rows of `names`.
    count: u32,
    /// How many names begin with a byte up to each byte: 256 big-endian
    /// 4-byte counts.
    fanout_table: *const [1024]u8,
    /// One row per object, in name order: the name, which in version 1
    /// follows the object's 4-byte offset (`name_at` into the row).
    names: Rows,
    name_at: usize,
    /// One 4-byte offset per object: version 2's offset table, or version
    /// 1's name rows, each beginning with its offset.
    offsets: Rows,
    /// Version 2's CRC32 per object; none in version 1.
    crcs: Rows,
    /// Version 2's 8-byte offsets, which a 4-byte one with its high bit set
    /// names by row; none in version 1.
    large: Rows,
    /// The name of the pack this index belongs to, from its trailer.
    pack_checksum: Oid,

    /// Where an object lives in the pack.
    pub const Located = struct {
        /// The object's position in the index, which is its position in the
        /// sorted name list.
        index: u32,
        /// The byte offset of its entry in the pack.
        offset: u64,
        /// The CRC32 of its compressed entry, which a version 2 index
        /// carries so a corrupt pack is caught without inflating it; `null`
        /// in version 1, which has none.
        crc: ?u32,
    };

    pub const OpenOptions = struct {
        kind: Kind,
        /// `mostBytes` of the pack's objects, where they are counted.
        max_bytes: usize = std.math.maxInt(usize),
    };

    /// The most bytes an index of `count` objects takes: version 2's, each
    /// object with an 8-byte offset of its own.
    pub fn mostBytes(kind: Kind, count: u32) usize {
        const raw_len: u64 = kind.rawLen();
        const row = raw_len + 4 + 4 + 8;
        return std.math.cast(usize, 8 + 1024 + count * row + 2 * raw_len) orelse std.math.maxInt(usize);
    }

    /// Read `sub_path` in `dir` as a pack index.
    ///
    /// `max_bytes` bounds the read; an index larger than that is
    /// `error.StreamTooLong` rather than an allocation nobody asked for.
    pub fn open(
        gpa: Allocator,
        io: Io,
        dir: Io.Dir,
        sub_path: []const u8,
        options: OpenOptions,
    ) Self.IndexError!Index {
        const kind = options.kind;
        const bytes = try input.indexFile(io, dir, sub_path, gpa, options.max_bytes);
        // parse takes ownership on success and failure.
        return parse(gpa, kind, bytes);
    }

    /// Read an index from bytes this takes ownership of.
    pub fn parse(gpa: Allocator, kind: Kind, bytes: []u8) Self.IndexError!Index {
        errdefer gpa.free(bytes);
        const raw_len = kind.rawLen();
        if (bytes.len < 8) return error.TruncatedIndex;
        // Version 1 has no magic at all: it begins with its fanout. That is
        // how the two are told apart, as git's `load_idx` tells them.
        if (!std.mem.eql(u8, bytes[0..4], idx_magic)) return parseVersion1(gpa, kind, bytes);
        const version = std.mem.readInt(u32, bytes[4..8], .big);
        if (version != 2) return error.UnknownIndexVersion;
        if (bytes.len < 8 + 1024 + 2 * raw_len) return error.TruncatedIndex;

        var checksum_hasher: hash.Hasher = .init(kind);
        checksum_hasher.update(bytes[0 .. bytes.len - raw_len]);
        const computed_checksum = checksum_hasher.final();
        const stored_checksum = Oid.fromCut(kind, bytes[bytes.len - raw_len ..][0..raw_len]);
        if (!computed_checksum.eql(stored_checksum)) return error.ChecksumMismatch;

        const fanout_at: usize = 8;
        var previous: u32 = 0;
        for (0..256) |i| {
            const value = std.mem.readInt(u32, bytes[fanout_at + i * 4 ..][0..4], .big);
            if (value < previous) return error.CorruptIndexFanout;
            previous = value;
        }
        const count = previous;

        const names_at = fanout_at + 1024;
        const names = Rows.cut(bytes, names_at, count, raw_len) orelse return error.TruncatedIndex;
        const crcs = Rows.cut(bytes, names_at + names.bytes.len, count, 4) orelse return error.TruncatedIndex;
        const offsets = Rows.cut(bytes, names_at + names.bytes.len + crcs.bytes.len, count, 4) orelse return error.TruncatedIndex;
        const large_at = names_at + names.bytes.len + crcs.bytes.len + offsets.bytes.len;
        if (bytes.len - large_at < 2 * raw_len) return error.TruncatedIndex;
        const remaining = bytes.len - large_at - 2 * raw_len;
        if (remaining % 8 != 0) return error.TruncatedIndex;
        const large = Rows.cut(bytes, large_at, remaining / 8, 8) orelse return error.TruncatedIndex;

        const pack_checksum = Oid.fromCut(kind, bytes[bytes.len - 2 * raw_len ..][0..raw_len]);

        const index: Index = .{
            .gpa = gpa,
            .kind = kind,
            .bytes = bytes,
            .version = 2,
            .count = @intCast(names.count()),
            .fanout_table = bytes[fanout_at..][0..1024],
            .names = names,
            .name_at = 0,
            .offsets = offsets,
            .crcs = crcs,
            .large = large,
            .pack_checksum = pack_checksum,
        };

        try index.checkOrder();
        return index;
    }

    /// git's version 1: the fanout, then a 4-byte offset and a name per
    /// object, then the two checksums, and exactly that many bytes.
    fn parseVersion1(gpa: Allocator, kind: Kind, bytes: []u8) Self.IndexError!Index {
        const raw_len = kind.rawLen();
        if (bytes.len < 1024 + 2 * raw_len) return error.TruncatedIndex;
        var previous: u32 = 0;
        for (0..256) |i| {
            const value = std.mem.readInt(u32, bytes[i * 4 ..][0..4], .big);
            if (value < previous) return error.CorruptIndexFanout;
            previous = value;
        }
        const count = previous;
        const stride = 4 + raw_len;
        const names = Rows.exactly(bytes[1024 .. bytes.len - 2 * raw_len], count, stride) orelse return error.TruncatedIndex;

        var checksum_hasher: hash.Hasher = .init(kind);
        checksum_hasher.update(bytes[0 .. bytes.len - raw_len]);
        const stored_checksum = Oid.fromCut(kind, bytes[bytes.len - raw_len ..][0..raw_len]);
        if (!checksum_hasher.final().eql(stored_checksum)) return error.ChecksumMismatch;

        const index: Index = .{
            .gpa = gpa,
            .kind = kind,
            .bytes = bytes,
            .version = 1,
            .count = @intCast(names.count()),
            .fanout_table = bytes[0..1024],
            .names = names,
            .name_at = 4,
            .offsets = names,
            .crcs = .empty,
            .large = .empty,
            .pack_checksum = Oid.fromCut(kind, bytes[bytes.len - 2 * raw_len ..][0..raw_len]),
        };
        try index.checkOrder();
        return index;
    }

    /// The fanout must agree with the names it indexes, and the names must
    /// never fall: an object the pack holds twice has its name twice running.
    /// Both are cheap and both are how a truncated or shuffled index is
    /// caught before a lookup silently misses.
    fn checkOrder(index: Index) Self.IndexError!void {
        var i: u32 = 1;
        while (i < index.count) : (i += 1) {
            const a = try index.rawNameAt(i - 1);
            const b = try index.rawNameAt(i);
            if (std.mem.order(u8, a, b) == .gt) return error.UnsortedIndex;
        }
        for (0..256) |bucket| {
            const end = index.fanout(@intCast(bucket));
            if (end > index.count) return error.CorruptIndexFanout;
            if (end > 0 and (try index.rawNameAt(end - 1))[0] > bucket) return error.CorruptIndexFanout;
            // The bucket holds every name that begins with its byte or a
            // lower one, so the next name begins with a higher one.
            if (end < index.count and (try index.rawNameAt(end))[0] <= bucket) return error.CorruptIndexFanout;
        }
    }

    /// How many names begin with a byte up to `bucket`.
    fn fanout(index: Index, bucket: u8) u32 {
        return std.mem.readInt(u32, index.fanout_table[@as(usize, bucket) * 4 ..][0..4], .big);
    }

    /// Release the index.
    pub fn deinit(index: *Index) void {
        index.gpa.free(index.bytes);
        index.* = undefined;
    }

    fn rawNameAt(index: Index, i: u32) Self.IndexError![]const u8 {
        const row = index.names.at(i) orelse return error.PositionOutOfRange;
        return row[index.name_at..][0..index.kind.rawLen()];
    }

    /// The name of the object at position `i`.
    pub fn nameAt(index: Index, i: u32) Self.IndexError!Oid {
        return Oid.fromCut(index.kind, try index.rawNameAt(i));
    }

    /// The pack offset of the object at position `i`.
    pub fn offsetAt(index: Index, i: u32) Self.IndexError!u64 {
        const small = std.mem.readInt(u32, (index.offsets.at(i) orelse return error.PositionOutOfRange)[0..4], .big);
        if (index.version == 1 or small & 0x8000_0000 == 0) return small;
        const row = index.large.at(small & 0x7fff_ffff) orelse return error.BadLargeOffset;
        return std.mem.readInt(u64, row[0..8], .big);
    }

    /// The CRC32 of the compressed entry at position `i`; `null` in a
    /// version 1 index, which carries none.
    pub fn crcAt(index: Index, i: u32) Self.IndexError!?u32 {
        if (index.version == 1) return null;
        const row = index.crcs.at(i) orelse return error.PositionOutOfRange;
        return std.mem.readInt(u32, row[0..4], .big);
    }

    /// Where `oid` lives, or `null` if this pack does not hold it.
    pub fn find(index: Index, oid: Oid) Self.IndexError!?Located {
        if (oid.kind != index.kind) return null;
        const raw = oid.raw();
        const from = if (raw[0] == 0) 0 else index.fanout(raw[0] - 1);
        const at = index.names.lowerBound(from, index.fanout(raw[0]), index.name_at, raw) orelse return error.PositionOutOfRange;
        const i = std.math.cast(u32, at) orelse return error.PositionOutOfRange;
        if (i >= index.count or !std.mem.eql(u8, try index.rawNameAt(i), raw)) return null;
        return .{ .index = i, .offset = try index.offsetAt(i), .crc = try index.crcAt(i) };
    }

    /// Errors from resolving an abbreviated name.
    pub const PrefixError = error{
        /// More than one object in this pack begins with those digits.
        AmbiguousPrefix,
    } || IndexError;

    /// The one object whose name begins with `prefix`, or `null`.
    ///
    /// `prefix` is hexadecimal and may be odd-length. Two matches are
    /// `error.AmbiguousPrefix`, which is what a caller resolving a short name
    /// typed by a person needs to hear.
    pub fn findPrefix(index: Index, prefix: []const u8) PrefixError!?Oid {
        const lo = (try index.prefixStart(prefix)) orelse return null;
        const found = try index.nameAt(lo);
        if (!found.startsWithHex(prefix)) return null;
        // An object the pack holds twice is one match.
        for (lo + 1..index.count) |next| {
            const after = try index.nameAt(@intCast(next));
            if (!after.startsWithHex(prefix)) break;
            if (!after.eql(found)) return error.AmbiguousPrefix;
        }
        return found;
    }

    /// A walk from the first object whose name begins with `prefix`, if one
    /// does, on past the last of them; `null` where none can.
    pub fn iteratePrefix(index: *const Index, prefix: []const u8) IndexError!?Iterator {
        return .{ .index = index, .i = (try index.prefixStart(prefix)) orelse return null };
    }

    /// Where the names that begin with `prefix` are, in one run from there,
    /// if there are any.
    fn prefixStart(index: Index, prefix: []const u8) IndexError!?u32 {
        if (prefix.len == 0 or prefix.len > index.kind.hexLen()) return null;
        // The smallest name that begins with the prefix: its digits, and
        // zeros after them.
        var least: [hash.max_raw_len]u8 = @splat(0);
        for (prefix, 0..) |c, i| {
            const digit = hexVal(c) catch return null;
            least[i / 2] |= if (i % 2 == 0) digit << 4 else digit;
        }
        const raw = least[0..index.kind.rawLen()];
        // A whole first byte narrows the search to its fanout bucket.
        var from: u32 = 0;
        var to: u32 = index.count;
        if (prefix.len >= 2) {
            from = if (raw[0] == 0) 0 else index.fanout(raw[0] - 1);
            to = index.fanout(raw[0]);
        }
        const at = index.names.lowerBound(from, to, index.name_at, raw) orelse return error.PositionOutOfRange;
        const lo = std.math.cast(u32, at) orelse return error.PositionOutOfRange;
        return if (lo >= index.count) null else lo;
    }

    /// A walk over every object in the index, in name order.
    pub fn iterate(index: *const Index) Iterator {
        return .{ .index = index, .i = 0 };
    }

    /// A walk over an index.
    pub const Iterator = struct {
        index: *const Index,
        i: u32,

        /// The next object, or `null` at the end.
        pub fn next(it: *Iterator) Self.IndexError!?struct { oid: Oid, located: Located } {
            if (it.i >= it.index.count) return null;
            const i = it.i;
            it.i += 1;
            return .{
                .oid = try it.index.nameAt(i),
                .located = .{ .index = i, .offset = try it.index.offsetAt(i), .crc = try it.index.crcAt(i) },
            };
        }
    };
};

fn hexVal(c: u8) !u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => error.InvalidCharacter,
    };
}

/// Errors from reading a packfile.
pub const Error = error{
    /// The file does not begin `PACK`.
    NotAPack,
    /// A pack version other than 2 or 3.
    UnsupportedPackVersion,
    /// An entry, or the trailer, ran off the end.
    TruncatedPack,
    /// A type field of 0 or 5, which git reserves and never writes.
    InvalidPackEntryType,
    /// An `ofs-delta` whose base offset points forwards, or before the
    /// header.
    BadDeltaOffset,
    /// A `ref-delta` whose base this pack does not hold.
    DeltaBaseMissing,
    /// The chain reached `max_depth` without finding a base.
    DeltaChainTooDeep,
    /// The chain came back to an offset it had already been through.
    DeltaCycle,
    /// An entry's inflated length is not the length its header states.
    PackEntrySizeMismatch,
    /// The compressed stream did not inflate.
    CorruptPackEntry,
    /// The object did not hash to the name the index gives it.
    ObjectNameMismatch,
    /// The compressed entry did not match the CRC the index carries.
    ChecksumMismatch,
    /// The object, or a base on its delta chain, is longer than the
    /// reader's limit (`ReadOptions.max_bytes`).
    ObjectTooLarge,
    /// The pack's object count or its trailing checksum is not the one its
    /// index records: the two files are not a pair, and an offset the index
    /// gives would read another object. git's "packfile does not match
    /// index".
    PackIndexMismatch,
} || IndexError || delta.Error || Io.File.OpenError ||
    Io.File.ReadPositionalError || Io.File.Reader.Error || Io.File.Reader.SeekError || Io.File.StatError || Io.File.MemoryMap.CreateError;

/// Whether `err`, met reading an entry, says that the pack's bytes are not
/// what was written: another copy of the object may read. A refusal of the
/// system, a cancel and a limit of the reader's say nothing of them.
pub fn isDamage(err: anyerror) bool {
    return switch (err) {
        error.TruncatedPack,
        error.InvalidPackEntryType,
        error.BadDeltaOffset,
        error.DeltaBaseMissing,
        error.DeltaCycle,
        error.PackEntrySizeMismatch,
        error.CorruptPackEntry,
        error.TruncatedDelta,
        error.DeltaBaseSizeMismatch,
        error.DeltaCopyOutOfRange,
        error.DeltaResultSizeMismatch,
        error.InvalidDeltaCommand,
        error.DeltaSizeOverflow,
        => true,
        else => false,
    };
}

/// The kinds a pack entry header can name.
pub const EntryKind = union(enum) {
    /// A whole object of this type.
    object: object.Type,
    /// A delta against an entry `n` bytes earlier in this pack.
    ofs_delta: u64,
    /// A delta against the object with this name.
    ref_delta: Oid,
};

/// A pack entry's header: what it is, how long the result is, and where its
/// compressed body starts.
pub const EntryHeader = struct {
    kind: EntryKind,
    /// The length of the inflated result — the object, or the delta.
    size: u64,
    /// The offset of the zlib stream.
    data_at: u64,
};

/// An object read out of a pack. The bytes are the caller's.
pub const Object = struct {
    type: object.Type,
    bytes: []u8,
};

/// How a pack's bytes are reached.
pub const Access = enum {
    /// Positional reads. The default, and the one that keeps two promises a
    /// memory map cannot: an IO error arrives as an error value rather than
    /// as a signal, and nothing holds the file open against a concurrent
    /// `git gc` that wants to replace it. On macOS a mapped pack replaced
    /// underneath gives `SIGBUS`, which no library can catch on the caller's
    /// behalf; on Windows a live mapping stops the repack outright.
    read,
    /// A memory map where the platform has one, and positional reads where
    /// it does not. Faster on a cold cache, and the trade above is the price.
    map,
};

/// A packfile, open for reading.
pub const Pack = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    kind: Kind,
    file: fs.OwnedFile,
    mapping: ?Io.File.MemoryMap,
    /// The whole pack, when it is mapped.
    memory: ?[]const u8,
    size: u64,
    /// How many objects the pack header claims.
    count: u32,
    index: Index,
    max_depth: u32,
    /// Scratch for one inflate at a time. A pack is read by one task at a
    /// time, and a delta chain is resolved one entry after another, so one
    /// Warp decoder serves both partial header and whole-entry reads.
    decoder: *warp.Decompressor,
    /// The blocks positional reads keep, and the reader an entry is
    /// inflated through over them.
    blocks: input.Blocks,
    /// A large entry's own buffer and reader, made afresh for each one.
    stream_buffer: []u8 = &.{},
    stream_reader: Io.File.Reader = undefined,

    pub const OpenInputs = struct { base: []const u8, kind: Kind };
    pub const OpenOptions = struct {
        access: Access = .read,
        max_depth: u32 = default_max_depth,
        /// The longest index read, past which it is `error.StreamTooLong`.
        /// One longer than the pack's objects ask is another pack's, and is
        /// `error.PackIndexMismatch`, whatever this says.
        max_index_bytes: usize = std.math.maxInt(usize),
        /// How many bytes of the pack positional reads keep, in aligned
        /// `read_block_bytes` blocks, at least one and never more than
        /// the pack has, each allocated when first read. A pass over objects
        /// an earlier pass read, with the delta-base cache holding at
        /// each step at least what it held then, reads no more blocks.
        read_cache_bytes: usize = default_read_cache_bytes,
    };

    /// Open `<base>.pack` and `<base>.idx` in `dir`.
    /// `base` is the name without an extension; inputs and options are borrowed.
    pub fn open(
        gpa: Allocator,
        io: Io,
        dir: Io.Dir,
        inputs: OpenInputs,
        options: OpenOptions,
    ) Self.Error!Pack {
        const base = inputs.base;
        const kind = inputs.kind;
        // The pack first: an index with no pack beside it is one being
        // written, or left behind, and is `FileNotFound` whatever it holds.
        var pack_buf: [512]u8 = undefined;
        const pack_name = std.mem.print(&pack_buf, "{s}.pack", .{base}) catch return error.NameTooLong;
        const file = try dir.openFile(io, pack_name, .{});
        errdefer file.close(io);

        const stat = try file.stat(io);
        var header: [12]u8 = @splat(0);
        const header_len = try input.readAt(io, file, 0, &header);
        const count = std.mem.readInt(u32, header[8..12], .big);
        const raw_len = kind.rawLen();
        const whole = header_len == header.len and stat.size >= header.len + raw_len;

        // The index is read to the size the pack's objects ask, each of
        // which takes a byte of the pack or more.
        const asked = if (whole and std.mem.eql(u8, header[0..4], "PACK"))
            Index.mostBytes(kind, @intCast(@min(count, stat.size)))
        else
            options.max_index_bytes;
        var name_buf: [512]u8 = undefined;
        const idx_name = std.mem.print(&name_buf, "{s}.idx", .{base}) catch return error.NameTooLong;
        var index = Index.open(gpa, io, dir, idx_name, .{ .kind = kind, .max_bytes = @min(asked, options.max_index_bytes) }) catch |err| switch (err) {
            error.StreamTooLong => return if (asked < options.max_index_bytes) error.PackIndexMismatch else err,
            else => |e| return e,
        };
        errdefer index.deinit();

        if (!whole) return error.TruncatedPack;
        if (!std.mem.eql(u8, header[0..4], "PACK")) return error.NotAPack;
        const version = std.mem.readInt(u32, header[4..8], .big);
        if (version != 2 and version != 3) return error.UnsupportedPackVersion;
        // git's `open_packed_git_1`: the pack must be the one the index was
        // made from, by its count and by the checksum ending both.
        if (count != index.count) return error.PackIndexMismatch;
        var trailer: [hash.max_raw_len]u8 = undefined;
        if (try input.readAt(io, file, stat.size - raw_len, trailer[0..raw_len]) != raw_len) return error.TruncatedPack;
        if (!std.mem.eql(u8, trailer[0..raw_len], index.pack_checksum.raw())) return error.PackIndexMismatch;

        var mapping: ?Io.File.MemoryMap = null;
        var memory: ?[]const u8 = null;
        // A pack too long to map, or one the platform will not map, is read
        // positionally.
        if (options.access == .map) if (std.math.cast(usize, stat.size)) |len| {
            if (try input.map(io, file, len)) |m| {
                mapping = m;
                memory = m.memory;
            }
        };
        errdefer if (mapping) |*m| m.destroy(io);

        const decoder = try gpa.create(warp.Decompressor);
        errdefer gpa.destroy(decoder);
        decoder.* = .{};

        return .{
            .gpa = gpa,
            .kind = kind,
            .file = fs.OwnedFile.init(file),
            .mapping = mapping,
            .memory = memory,
            .size = stat.size,
            .count = count,
            .index = index,
            .max_depth = options.max_depth,
            .decoder = decoder,
            .blocks = .init(gpa, file, stat.size, options.read_cache_bytes),
        };
    }

    /// A reader over the pack from `at`, through the blocks.
    fn blockReaderAt(p: *Pack, io: Io, at: u64) ErrorNamespace.Error!*Io.Reader {
        return p.blocks.readerAt(io, at);
    }

    /// A reader over the pack from `at` with a buffer of its own, made
    /// afresh: what it reads depends on the entry alone, and it leaves the
    /// blocks as they were.
    fn streamReaderAt(p: *Pack, io: Io, at: u64) ErrorNamespace.Error!*Io.Reader {
        if (p.stream_buffer.len == 0) p.stream_buffer = try p.gpa.alloc(u8, stream_buffer_bytes);
        p.stream_reader = input.readerAt(io, p.file.borrow().*, p.stream_buffer, at);
        return &p.stream_reader.interface;
    }

    /// Close the pack and release everything it holds.
    pub fn deinit(p: *Pack, io: Io) void {
        p.gpa.destroy(p.decoder);
        p.blocks.deinit();
        if (p.stream_buffer.len != 0) p.gpa.free(p.stream_buffer);
        if (p.mapping) |*m| m.destroy(io);
        p.file.deinit(io);
        p.index.deinit();
        p.* = undefined;
    }

    /// Where the entries end and the trailing checksum begins.
    pub fn bodyEnd(p: *const Pack) u64 {
        return p.size - p.kind.rawLen();
    }

    fn readAtExact(p: *Pack, io: Io, offset: u64, out: []u8) ErrorNamespace.Error!void {
        if (p.memory) |mem| {
            const from = mappedFrom(mem, offset) orelse return error.TruncatedPack;
            if (out.len > from.len) return error.TruncatedPack;
            @memcpy(out, from[0..out.len]);
            return;
        }
        if (try input.readAt(io, p.file.borrow().*, offset, out) != out.len) return error.TruncatedPack;
    }

    /// The `out.len` packed bytes from `offset`, as they are in the file,
    /// read positionally or from the mapping. Nothing of the pack that
    /// changes is touched, so tasks call it at once on one pack.
    pub fn readStored(p: *Pack, io: Io, offset: u64, out: []u8) Self.Error!void {
        if (offset > p.size or out.len > p.size - offset) return error.TruncatedPack;
        if (p.memory) |mem| {
            const from = mappedFrom(mem, offset) orelse return error.TruncatedPack;
            if (out.len > from.len) return error.TruncatedPack;
            @memcpy(out, from[0..out.len]);
            return;
        }
        if (try input.readAt(io, p.file.borrow().*, offset, out) != out.len) return error.TruncatedPack;
    }

    /// The pack's bytes from `offset` on, read through `buffer` (unused for
    /// a pack in memory), for copying a stored entry in blocks.
    pub fn readerAt(p: *Pack, io: Io, offset: u64, buffer: []u8) Self.Error!Positioned {
        if (offset > p.size) return error.TruncatedPack;
        if (p.memory) |mem| return .{ .memory = .fixed(mappedFrom(mem, offset) orelse return error.TruncatedPack) };
        return .{ .file = input.readerAt(io, p.file.borrow().*, buffer, offset) };
    }

    /// What `readerAt` reads from.
    pub const Positioned = union(enum) {
        file: Io.File.Reader,
        memory: Io.Reader,

        pub fn reader(at: *Positioned) *Io.Reader {
            return switch (at.*) {
                .file => |*f| &f.interface,
                .memory => |*m| m,
            };
        }

        /// Why a read failed, when the reader says `ReadFailed`.
        pub fn err(at: *const Positioned) ?Self.Error {
            return switch (at.*) {
                .file => |*f| f.err,
                .memory => null,
            };
        }
    };

    /// The header of the entry at `offset`, without inflating anything.
    pub fn entryHeaderAt(p: *Pack, io: Io, offset: u64) Self.Error!EntryHeader {
        if (offset < 12 or offset >= p.bodyEnd()) return error.TruncatedPack;
        var buf: [32 + hash.max_raw_len]u8 = undefined;
        const available: usize = @intCast(@min(buf.len, p.bodyEnd() - offset));
        if (p.memory) |mem| {
            const from = mappedFrom(mem, offset) orelse return error.TruncatedPack;
            if (available > from.len) return error.TruncatedPack;
            return (try p.parseEntryHeader(offset, from[0..available])) orelse error.TruncatedPack;
        }
        // From the block the entry starts in, and from the next one only
        // when the header runs into it.
        var n: usize = 0;
        while (true) {
            const chunk = try p.blocks.bytesAt(io, std.math.add(u64, offset, n) catch return error.TruncatedPack);
            const take = @min(chunk.len, available - n);
            @memcpy(buf[n..][0..take], chunk[0..take]);
            n += take;
            if (try p.parseEntryHeader(offset, buf[0..n])) |header| return header;
            if (n == available) return error.TruncatedPack;
        }
    }

    /// The header at the start of `bytes`, which begin at `offset`, or
    /// `null` when it runs past their end.
    pub fn parseEntryHeader(p: *const Pack, offset: u64, bytes: []const u8) Self.Error!?EntryHeader {
        var i: usize = 0;
        if (i >= bytes.len) return null;
        var byte = bytes[i];
        i += 1;
        const type_bits: u3 = @truncate(byte >> 4);
        var size: u64 = byte & 0x0f;
        var shift: u6 = 4;
        while (byte & 0x80 != 0) {
            if (i >= bytes.len) return null;
            byte = bytes[i];
            i += 1;
            if (shift > 57) return error.TruncatedPack;
            size |= @as(u64, byte & 0x7f) << shift;
            shift += 7;
        }

        const kind: EntryKind = switch (type_bits) {
            1 => .{ .object = .commit },
            2 => .{ .object = .tree },
            3 => .{ .object = .blob },
            4 => .{ .object = .tag },
            6 => blk: {
                // The biased offset varint: a different encoding from the
                // size varint a few bytes earlier in the same entry.
                if (i >= bytes.len) return null;
                byte = bytes[i];
                i += 1;
                var back: u64 = byte & 0x7f;
                while (byte & 0x80 != 0) {
                    if (i >= bytes.len) return null;
                    byte = bytes[i];
                    i += 1;
                    back = std.math.add(u64, back, 1) catch return error.BadDeltaOffset;
                    back = std.math.shl(u64, back, @as(u6, 7));
                    if (back >> 7 == 0 and byte & 0x7f != 0) return error.BadDeltaOffset;
                    back |= byte & 0x7f;
                }
                break :blk .{ .ofs_delta = back };
            },
            7 => blk: {
                const raw_len = p.kind.rawLen();
                if (i + raw_len > bytes.len) return null;
                const oid = Oid.fromCut(p.kind, bytes[i..][0..raw_len]);
                i += raw_len;
                break :blk .{ .ref_delta = oid };
            },
            else => return error.InvalidPackEntryType,
        };

        return .{ .kind = kind, .size = size, .data_at = std.math.add(u64, offset, i) catch return error.TruncatedPack };
    }

    /// Inflate `size` bytes of the zlib stream at `at`. The result is the
    /// caller's.
    fn inflateAt(p: *Pack, io: Io, at: u64, size: u64) ErrorNamespace.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(p.gpa);
        try p.inflateInto(io, at, size, &out);
        return out.toOwnedSlice(p.gpa);
    }

    /// `inflateAt` into `out`, which is cleared, grows as needed and then
    /// holds exactly the entry.
    fn inflateInto(p: *Pack, io: Io, at: u64, size: u64, out: *std.ArrayList(u8)) ErrorNamespace.Error!void {
        const result_len = try inflatedLen(size);
        const room = result_len +| decode_slack;
        if (room > max_room) return error.StreamTooLong;
        // Before it has memory: what is left of the pack cannot come to more.
        const left = std.math.sub(u64, p.bodyEnd(), at) catch return error.TruncatedPack;
        if (size > claimed.mostInflated(left)) return error.CorruptPackEntry;
        out.clearRetainingCapacity();
        try out.resize(p.gpa, room);
        try p.decodeAt(io, at, result_len, out.items);
        out.items.len = result_len;
    }

    /// Leave one longest match and its word-copy slack after the result, so
    /// the fast decoder can also handle the last bytes of an entry.
    const decode_slack = warp.inflate_margin;
    /// The most an entry is inflated into: the longest result, and the slack.
    const max_room = delta.max_result_bytes + decode_slack;

    fn inflatedLen(size: u64) ErrorNamespace.Error!usize {
        if (size > delta.max_result_bytes) return error.StreamTooLong;
        return std.math.cast(usize, size) orelse error.StreamTooLong;
    }

    /// Decode the entry of `result_len` bytes at `at` into the front of
    /// `out`, which has `decode_slack` bytes of room past it.
    fn decodeAt(p: *Pack, io: Io, at: u64, result_len: usize, out: []u8) ErrorNamespace.Error!void {
        var fixed_reader: Io.Reader = undefined;
        const streamed = p.memory == null and result_len >= stream_entry_bytes;
        const source: *Io.Reader = if (p.memory) |mem| blk: {
            fixed_reader = .fixed(mappedFrom(mem, at) orelse return error.TruncatedPack);
            break :blk &fixed_reader;
        } else if (streamed)
            try p.streamReaderAt(io, at)
        else
            try p.blockReaderAt(io, at);

        // The whole entry in one pass, with bounded scratch past the result:
        // Warp keeps only reusable decoding tables, with no copied history.
        const n = p.decoder.inflateReader(source, out, .{}) catch |err| switch (err) {
            error.ReadFailed => return if (streamed)
                p.stream_reader.err orelse error.ReadFailed
            else
                p.blocks.err orelse error.ReadFailed,
            error.Truncated, error.InvalidStream, error.ChecksumMismatch, error.DictionaryMismatch, error.OutputTooSmall => return error.CorruptPackEntry,
        };
        if (n.out_len != result_len) return error.CorruptPackEntry;
    }

    /// What one task inflates pack entries with, apart from the pack's own
    /// decoder and blocks, so that several tasks read one pack at once:
    /// `inflate`.
    pub const EntryReader = struct {
        decoder: warp.Decompressor = .{},
        buffer: [stream_buffer_bytes]u8 = undefined,
    };

    /// The room `inflate` needs in `out` past the entry's stated size.
    pub const inflate_slack = decode_slack;

    /// Inflate the whole object whose entry's data begins at `at` and
    /// states `size` bytes into the front of `out`, which holds `size +
    /// inflate_slack`, with `reader`'s decoder and buffer.
    ///
    /// It reads the pack file positionally, or the mapping, and nothing of
    /// the pack that changes — not the blocks and not the decoder the other
    /// reads use — so tasks call it at once on one pack, each with a reader
    /// of its own. A delta has no whole object to inflate here: its base is
    /// `readAt`'s, with the delta-base cache.
    pub const InflateInputs = struct { reader: *EntryReader, at: u64, size: u64 };

    pub fn inflate(p: *Pack, io: Io, inputs: InflateInputs, out: []u8) Self.Error!void {
        const reader = inputs.reader;
        const at = inputs.at;
        const size = inputs.size;
        const result_len = try inflatedLen(size);
        const room = result_len +| decode_slack;
        if (room > out.len) return error.StreamTooLong;
        var fixed_reader: Io.Reader = undefined;
        var file_reader: Io.File.Reader = undefined;
        const source: *Io.Reader = if (p.memory) |mem| blk: {
            fixed_reader = .fixed(mappedFrom(mem, at) orelse return error.TruncatedPack);
            break :blk &fixed_reader;
        } else blk: {
            // No more read ahead than the stream can take: a deflated entry
            // is at most an eighth longer than what it holds.
            const want = @min(reader.buffer.len, result_len +| result_len / 8 +| 64);
            file_reader = input.readerAt(io, p.file.borrow().*, reader.buffer[0..want], at);
            break :blk &file_reader.interface;
        };
        const n = reader.decoder.inflateReader(source, out[0..room], .{}) catch |err| switch (err) {
            error.ReadFailed => return if (p.memory == null) file_reader.err orelse error.ReadFailed else error.ReadFailed,
            error.Truncated, error.InvalidStream, error.ChecksumMismatch, error.DictionaryMismatch, error.OutputTooSmall => return error.CorruptPackEntry,
        };
        if (n.out_len != result_len) return error.CorruptPackEntry;
    }

    /// The object at `offset`, with its delta chain resolved.
    ///
    /// `cache` may be `null`; when it is not, resolved bases are kept in it,
    /// which is what makes a walk over a pack proportional to its objects
    /// rather than to its chains.
    pub fn readAt(p: *Pack, io: Io, offset: u64, options: ReadOptions) Self.Error!Object {
        return p.resolve(io, offset, options, null);
    }

    /// How `readAt` and `readAtInto` read: the delta-base cache and this
    /// pack's key in it, and the longest object held whole on the way.
    pub const ReadOptions = struct {
        cache: ?*Cache = null,
        pack_id: u32 = 0,
        /// The longest object, or delta or delta base on the way to it, that
        /// is read: one longer is `error.ObjectTooLarge` before it is
        /// inflated or a delta is applied to make it.
        max_bytes: u64 = std.math.maxInt(u64),
        /// Where a delta's base is had from when its own entry is damaged;
        /// with `null` the damage is the read's error.
        elsewhere: ?*Elsewhere = null,

        /// The object whose entry at `offset` failed as `err`, from another
        /// place, or `err`.
        fn another(options: ReadOptions, p: *Pack, io: Io, offset: u64, err: Self.Error) Self.Error!Object {
            const from = options.elsewhere orelse return err;
            if (!isDamage(err)) return err;
            return from.vtable.read(from, io, p, offset, err);
        }
    };

    /// What has other copies of a pack's objects: a node its owner embeds,
    /// found again from the node by `@fieldParentPtr`.
    pub const Elsewhere = struct {
        vtable: *const VTable,

        pub const VTable = struct {
            /// The object whose entry is at `offset` in `p`, which did not
            /// read and failed as `err`, from another copy, its bytes
            /// allocated with `p.gpa`; `err` when no other reads.
            read: *const fn (from: *Elsewhere, io: Io, p: *Pack, offset: u64, err: Self.Error) Self.Error!Object,
        };
    };

    /// `readAt`, with the object put in `out` rather than in an allocation
    /// of its own: `out` is cleared, grows with this pack's allocator as
    /// needed, and then holds exactly the object. A whole object is
    /// inflated straight into it.
    pub fn readAtInto(p: *Pack, io: Io, offset: u64, out: *std.ArrayList(u8), options: ReadOptions) Self.Error!object.Type {
        return (try p.resolve(io, offset, options, out)).type;
    }

    /// The object at `offset`, in an allocation of its own or, given `into`,
    /// there, when the returned bytes are `into.items`.
    fn resolve(p: *Pack, io: Io, offset: u64, options: ReadOptions, into: ?*std.ArrayList(u8)) ErrorNamespace.Error!Object {
        const cache = options.cache;
        const pack_id = options.pack_id;
        var chain: std.ArrayList(u64) = .empty;
        defer chain.deinit(p.gpa);

        var current = offset;
        var base_bytes: []u8 = undefined;
        var base_type: object.Type = undefined;

        while (true) {
            if (cache) |c| {
                if (c.get(pack_id, current)) |hit| {
                    if (hit.bytes.len > options.max_bytes) return error.ObjectTooLarge;
                    if (chain.items.len == 0) if (into) |out| {
                        out.clearRetainingCapacity();
                        try out.appendSlice(p.gpa, hit.bytes);
                        return .{ .type = hit.type, .bytes = out.items };
                    };
                    base_bytes = try p.gpa.dupe(u8, hit.bytes);
                    base_type = hit.type;
                    break;
                }
            }
            const step = p.stepAt(io, current) catch |err| {
                // The object asked for: its other copies are the caller's.
                if (chain.items.len == 0) return err;
                const other = try options.another(p, io, current, err);
                base_bytes = other.bytes;
                base_type = other.type;
                break;
            };
            if (step.header.size > options.max_bytes) return error.ObjectTooLarge;
            switch (step.on) {
                .nothing => |t| {
                    if (chain.items.len == 0) if (into) |out| {
                        try p.inflateInto(io, step.header.data_at, step.header.size, out);
                        return .{ .type = t, .bytes = out.items };
                    };
                    base_type = t;
                    base_bytes = p.inflateAt(io, step.header.data_at, step.header.size) catch |err| {
                        if (chain.items.len == 0) return err;
                        const other = try options.another(p, io, current, err);
                        base_bytes = other.bytes;
                        base_type = other.type;
                        break;
                    };
                    // A base is kept whether it is whole or a delta itself.
                    if (chain.items.len != 0) if (cache) |c| {
                        _ = c.put(pack_id, current, t, base_bytes);
                    };
                    break;
                },
                .entry => |base_offset| {
                    for (chain.items) |seen| {
                        if (seen == base_offset) return error.DeltaCycle;
                    }
                    if (base_offset == current) return error.DeltaCycle;
                    try chain.append(p.gpa, current);
                    current = base_offset;
                },
            }
            if (chain.items.len > p.max_depth) return error.DeltaChainTooDeep;
        }
        errdefer p.gpa.free(base_bytes);

        var i = chain.items.len;
        while (i > 0) {
            i -= 1;
            const delta_offset = chain.items[i];
            if (i == 0) if (into) |out| {
                try p.applyDeltaAt(io, delta_offset, base_bytes, out, options);
                p.gpa.free(base_bytes);
                if (cache) |c| _ = c.put(pack_id, delta_offset, base_type, out.items);
                return .{ .type = base_type, .bytes = out.items };
            };
            var applied: std.ArrayList(u8) = .empty;
            errdefer applied.deinit(p.gpa);
            p.applyDeltaAt(io, delta_offset, base_bytes, &applied, options) catch |err| {
                if (i == 0) return err;
                const other = try options.another(p, io, delta_offset, err);
                applied.deinit(p.gpa);
                applied = .empty;
                p.gpa.free(base_bytes);
                base_bytes = other.bytes;
                base_type = other.type;
                continue;
            };
            const bytes = try applied.toOwnedSlice(p.gpa);
            p.gpa.free(base_bytes);
            base_bytes = bytes;
            if (cache) |c| _ = c.put(pack_id, delta_offset, base_type, base_bytes);
        }

        return .{ .type = base_type, .bytes = base_bytes };
    }

    /// An entry, and what it stands on.
    const EntryStep = struct {
        header: EntryHeader,
        on: union(enum) {
            /// It is whole, an object of this type.
            nothing: object.Type,
            /// It is a delta on the entry at this offset.
            entry: u64,
        },
    };

    fn stepAt(p: *Pack, io: Io, offset: u64) ErrorNamespace.Error!EntryStep {
        const header = try p.entryHeaderAt(io, offset);
        return .{ .header = header, .on = switch (header.kind) {
            .object => |t| .{ .nothing = t },
            .ofs_delta => |back| on: {
                if (back == 0 or back > offset) return error.BadDeltaOffset;
                const base_offset = offset - back;
                if (base_offset < 12) return error.BadDeltaOffset;
                break :on .{ .entry = base_offset };
            },
            .ref_delta => |oid| .{ .entry = ((try p.index.find(oid)) orelse return error.DeltaBaseMissing).offset },
        } };
    }

    /// Put in `out` what the delta whose entry is at `offset` makes of
    /// `base`.
    fn applyDeltaAt(p: *Pack, io: Io, offset: u64, base: []const u8, out: *std.ArrayList(u8), options: ReadOptions) ErrorNamespace.Error!void {
        const header = try p.entryHeaderAt(io, offset);
        const delta_bytes = try p.inflateAt(io, header.data_at, header.size);
        defer p.gpa.free(delta_bytes);
        if ((try delta.header(delta_bytes)).target > options.max_bytes) return error.ObjectTooLarge;
        out.clearRetainingCapacity();
        try delta.applyTo(p.gpa, out, base, delta_bytes);
    }

    /// Every object's type and length, by its position in the index, as
    /// `headerAt` gives them: read in the order of the file, so that the
    /// reads run forward through it, and a delta's type taken from its base
    /// entry, which an offset delta always has before it, rather than by
    /// walking its chain again. The result is the caller's, freed with
    /// `gpa`.
    pub fn headers(p: *Pack, gpa: Allocator, io: Io) Self.Error![]object.Header {
        const n = p.index.count;
        const Entry = struct { offset: u64, position: u32 };
        const order = try gpa.alloc(Entry, n);
        defer gpa.free(order);
        for (order, 0..) |*e, i| e.* = .{ .offset = try p.index.offsetAt(@intCast(i)), .position = @intCast(i) };
        // Ties (a damaged index) broken by position: a total order, so the
        // unstable sort keeps no choice.
        std.mem.sortUnstable(Entry, order, {}, struct {
            fn less(_: void, a: Entry, b: Entry) bool {
                if (a.offset != b.offset) return a.offset < b.offset;
                return a.position < b.position;
            }
        }.less);
        // Each position's header once it is read, in the file's order.
        const found = try gpa.alloc(?object.Header, n);
        defer gpa.free(found);
        @memset(found, null);
        for (order) |e| {
            const entry = try p.entryHeaderAt(io, e.offset);
            const base: ?u32 = switch (entry.kind) {
                .object => |t| {
                    found[e.position] = .{ .type = t, .size = entry.size };
                    continue;
                },
                .ofs_delta => |back| blk: {
                    if (back == 0 or back > e.offset) break :blk null;
                    const at = std.sort.lowerBound(Entry, order, e.offset - back, struct {
                        fn cmp(offset: u64, x: Entry) std.math.Order {
                            return std.math.order(offset, x.offset);
                        }
                    }.cmp);
                    if (at == order.len or order[at].offset != e.offset - back) break :blk null;
                    break :blk order[at].position;
                },
                .ref_delta => |oid| if (try p.index.find(oid)) |located| located.index else null,
            };
            if (base) |b| if (b < found.len) if (found[b]) |base_header| {
                const head = try p.inflateHead(io, entry.data_at, entry.size);
                found[e.position] = .{ .type = base_header.type, .size = (try delta.header(&head)).target };
                continue;
            };
            found[e.position] = try p.headerAt(io, e.offset);
        }
        const out = try gpa.alloc(object.Header, n);
        // `order` holds every position once, so each has its header.
        for (out, found) |*header, read| header.* = read.?;
        return out;
    }

    /// The type and length of the object at `offset`, with no body inflated.
    ///
    /// A delta's chain is walked for the type — which is the base's — but the
    /// size is the delta's own stated target, read out of its first few
    /// bytes, so nothing large is decompressed.
    pub fn headerAt(p: *Pack, io: Io, offset: u64) Self.Error!object.Header {
        var current = offset;
        var depth: u32 = 0;
        var size: ?u64 = null;
        while (true) : (depth += 1) {
            if (depth > p.max_depth) return error.DeltaChainTooDeep;
            const header = try p.entryHeaderAt(io, current);
            switch (header.kind) {
                .object => |t| return .{ .type = t, .size = size orelse header.size },
                .ofs_delta, .ref_delta => {
                    if (size == null) {
                        const head = try p.inflateHead(io, header.data_at, header.size);
                        const sizes = try delta.header(&head);
                        size = sizes.target;
                    }
                    switch (header.kind) {
                        .ofs_delta => |back| {
                            if (back == 0 or back > current) return error.BadDeltaOffset;
                            current -= back;
                        },
                        .ref_delta => |oid| {
                            const located = (try p.index.find(oid)) orelse return error.DeltaBaseMissing;
                            current = located.offset;
                        },
                        .object => unreachable,
                    }
                },
            }
        }
    }

    /// Inflate at most the first twenty bytes of a stream.
    ///
    /// That is enough for a delta's two size varints — ten bytes each at the
    /// widest — so the type and the true expanded size of a deltified object
    /// come back with nothing materialised.
    fn inflateHead(p: *Pack, io: Io, at: u64, size: u64) ErrorNamespace.Error![20]u8 {
        var out: [20]u8 = @splat(0);
        const want: usize = @intCast(@min(size, out.len));
        var fixed_reader: Io.Reader = undefined;
        const source: *Io.Reader = if (p.memory) |mem| blk: {
            fixed_reader = .fixed(mappedFrom(mem, at) orelse return error.TruncatedPack);
            break :blk &fixed_reader;
        } else try p.blockReaderAt(io, at);
        const result = p.decoder.inflateReader(source, out[0..want], .{ .partial = true }) catch |err| return switch (err) {
            error.ReadFailed => p.blocks.err orelse error.ReadFailed,
            else => error.CorruptPackEntry,
        };
        if (result.out_len != want) return error.CorruptPackEntry;
        return out;
    }

    /// What `verify` found.
    pub const Report = struct {
        objects: u32 = 0,
        bytes: u64 = 0,
    };

    /// How `verify` reads the pack.
    pub const VerifyOptions = struct {
        /// The delta-base cache deltas resolve through, and the pack's id
        /// in it.
        cache: ?*Cache = null,
        pack_id: u32 = 0,
        /// `core.bigFileThreshold`: a whole object past it is checked as it
        /// is read, never held, as git's fsck checks a large blob.
        stream_past: u64 = std.math.maxInt(u64),
        /// Where each failure is kept, allocated with the pack's own
        /// allocator, and the check goes on to the next entry. Only a
        /// cancel and memory running out end it then. With `null` the first
        /// failure is the error.
        failures: ?*std.ArrayList(Failure) = null,

        /// Keep `err`, of the entry at `position` in the index or of the
        /// pack itself, or return it.
        fn fail(options: VerifyOptions, p: *Pack, position: ?u32, err: NamingError) NamingError!void {
            const list = options.failures orelse return err;
            switch (err) {
                error.Canceled, error.OutOfMemory => return err,
                else => try list.append(p.gpa, .{ .position = position, .err = err }),
            }
        }
    };

    /// One thing `verify` found wrong.
    pub const Failure = struct {
        pub const Error = NamingError;

        /// The object's position in the index; `null` where the pack itself
        /// is at fault.
        position: ?u32,
        err: NamingError,
    };

    /// Rehash every object in the pack against the name the index gives it,
    /// and check every entry against the CRC a version 2 index carries; a
    /// version 1 index has none, and the inflate and the name check the
    /// entry there, as git's verify does.
    ///
    /// The pack's own trailing checksum is checked first, so that without
    /// `VerifyOptions.failures` a truncated file is that one error.
    pub fn verify(p: *Pack, io: Io, options: VerifyOptions) Self.Error!Report {
        return p.verifyNaming(io, options, .{}) catch |err| switch (err) {
            error.CollisionAttack => aegis.assert.never("the names are taken with no check for a collision"),
            else => |e| return e,
        };
    }

    /// Errors from `verifyNaming`.
    pub const NamingError = Self.Error || error{
        /// An object's bytes carry the signature of a SHA-1 collision,
        /// where the caller asked for the check.
        CollisionAttack,
    };

    /// `verify`, each object's name taken as `naming` says.
    pub fn verifyNaming(p: *Pack, io: Io, options: VerifyOptions, naming: hash.Hasher.Options) NamingError!Report {
        p.verifyChecksum(io) catch |err| try options.fail(p, null, err);

        // The compressed span of an entry runs to the next entry's offset, so
        // a CRC needs the offsets in file order rather than in name order.
        const order = try p.gpa.alloc(u32, p.index.count);
        defer p.gpa.free(order);
        for (order, 0..) |*slot, i| slot.* = @intCast(i);
        // Ties (a damaged index) broken by position: a total order, so the
        // unstable sort keeps no choice.
        std.mem.sortUnstable(u32, order, &p.index, struct {
            fn lessThan(index: *const Index, a: u32, b: u32) bool {
                const oa = index.offsetAt(a) catch 0;
                const ob = index.offsetAt(b) catch 0;
                if (oa != ob) return oa < ob;
                return a < b;
            }
        }.lessThan);

        var report: Report = .{};
        for (order, 0..) |position, rank| {
            // An offset past the pack is that entry's fault, not the one's
            // before it, which then runs to the trailer.
            const next = if (rank + 1 < order.len) p.index.offsetAt(order[rank + 1]) catch p.bodyEnd() else p.bodyEnd();
            const bytes = p.verifyEntry(io, .{ .position = position, .end = @min(next, p.bodyEnd()) }, options, naming) catch |err| {
                try options.fail(p, position, err);
                continue;
            };
            report.objects += 1;
            report.bytes +|= bytes;
        }
        return report;
    }

    /// An entry `verifyNaming` checks: its position in the index, and where
    /// the next one begins.
    const Checked = struct { position: u32, end: u64 };

    /// Check one entry; how many bytes its object has.
    fn verifyEntry(p: *Pack, io: Io, checked: Checked, options: VerifyOptions, naming: hash.Hasher.Options) NamingError!u64 {
        const position = checked.position;
        const offset = try p.index.offsetAt(position);
        if (checked.end < offset) return error.TruncatedPack;
        const entry = try p.entryHeaderAt(io, offset);
        var crc: warp.Crc32 = .init;
        try p.sumStored(io, offset, checked.end, .{ .crc = &crc });
        if (try p.index.crcAt(position)) |want| if (crc.final() != want) return error.ChecksumMismatch;
        if (entry.kind == .object and entry.size > options.stream_past) {
            try p.checkName(position, try p.nameStreamedAs(io, offset, naming));
            return entry.size;
        }
        const obj = try p.readAt(io, offset, .{ .cache = options.cache, .pack_id = options.pack_id });
        defer p.gpa.free(obj.bytes);
        try p.checkName(position, hash.Hasher.nameObject(p.kind, naming, obj.type.name(), obj.bytes));
        return obj.bytes.len;
    }

    /// Hold the name taken of the object at `position` in the index to the
    /// one the index gives it.
    pub fn checkName(p: *const Pack, position: u32, named: hash.Hasher.Named) NamingError!void {
        if (named.collision_attack) return error.CollisionAttack;
        if (!named.oid.eql(try p.index.nameAt(position))) return error.ObjectNameMismatch;
    }

    /// What `sumStored` sums into: an entry's CRC, and the pack's own
    /// checksum running on, when given.
    pub const Sums = struct { crc: *warp.Crc32, checksum: ?*hash.Hasher = null };

    /// The stored bytes `from..to` summed in blocks, never held.
    pub fn sumStored(p: *Pack, io: Io, from: u64, to: u64, sums: Sums) Self.Error!void {
        var buf: [64 * 1024]u8 = undefined;
        var at = from;
        while (at < to) {
            try io.checkCancel();
            const want: usize = @intCast(@min(buf.len, to - at));
            try p.readAtExact(io, at, buf[0..want]);
            sums.crc.update(buf[0..want]);
            if (sums.checksum) |h| h.update(buf[0..want]);
            at = std.math.add(u64, at, want) catch return error.TruncatedPack;
        }
    }

    /// The name of the whole object whose entry begins at `offset`, its
    /// bytes inflated and hashed as they are read and never held: how
    /// `verify` checks an object past `core.bigFileThreshold`.
    pub fn nameStreamed(p: *Pack, io: Io, offset: u64) Self.Error!Oid {
        return (try p.nameStreamedAs(io, offset, .{})).oid;
    }

    /// `nameStreamed`, the name taken as `naming` says.
    pub fn nameStreamedAs(p: *Pack, io: Io, offset: u64, naming: hash.Hasher.Options) Self.Error!hash.Hasher.Named {
        const entry = try p.entryHeaderAt(io, offset);
        const t = switch (entry.kind) {
            .object => |t| t,
            .ofs_delta, .ref_delta => return error.CorruptPackEntry,
        };
        var buffer: [64 * 1024]u8 = undefined;
        var window: [(1 << 15) + 4096]u8 = undefined;
        var file_reader: Io.File.Reader = undefined;
        var fixed: Io.Reader = undefined;
        const source: *Io.Reader = if (p.memory) |mem| blk: {
            fixed = .fixed(mappedFrom(mem, entry.data_at) orelse return error.TruncatedPack);
            break :blk &fixed;
        } else blk: {
            file_reader = input.readerAt(io, p.file.borrow().*, &buffer, entry.data_at);
            break :blk &file_reader.interface;
        };
        var inflating = warp.Inflate.Reader.init(source, &window, .{}) catch aegis.assert.never("zlib's default window, and the buffer holds it and a read");
        var hasher: hash.Hasher = .initOptions(p.kind, naming);
        hasher.updateHeader(t.name(), entry.size);
        var chunk: [16 * 1024]u8 = undefined;
        var left = entry.size;
        while (left != 0) {
            try io.checkCancel();
            const n: usize = @intCast(@min(@as(u64, chunk.len), left));
            input.exactly(&inflating.interface, chunk[0..n]) catch |err| return switch (err) {
                error.ReadFailed => if (p.memory == null) file_reader.err orelse error.CorruptPackEntry else error.CorruptPackEntry,
                error.EndOfStream => error.PackEntrySizeMismatch,
            };
            hasher.update(chunk[0..n]);
            left = std.math.sub(u64, left, n) catch return error.PackEntrySizeMismatch;
        }
        // Nothing past the stated length.
        const ended = input.ended(&inflating.interface) catch |err| return switch (err) {
            error.ReadFailed => if (p.memory == null) file_reader.err orelse error.CorruptPackEntry else error.CorruptPackEntry,
        };
        if (!ended) return error.PackEntrySizeMismatch;
        const oid = hasher.final();
        return .{ .oid = oid, .collision_attack = hasher.collisionAttack() };
    }

    /// Check the pack's trailing checksum, which names the pack and which the
    /// index repeats.
    pub fn verifyChecksum(p: *Pack, io: Io) Self.Error!void {
        var hasher: hash.Hasher = .init(p.kind);
        var buf: [64 * 1024]u8 = undefined;
        var at: u64 = 0;
        while (at < p.bodyEnd()) {
            const want: usize = @intCast(@min(buf.len, p.bodyEnd() - at));
            try p.readAtExact(io, at, buf[0..want]);
            hasher.update(buf[0..want]);
            at += want;
        }
        const computed = hasher.final();
        var trailer: [hash.max_raw_len]u8 = undefined;
        const raw_len = p.kind.rawLen();
        try p.readAtExact(io, p.bodyEnd(), trailer[0..raw_len]);
        // unreachable: the trailer is cut to the format's raw length
        const stored = Oid.fromCut(p.kind, trailer[0..raw_len]);
        if (!computed.eql(stored)) return error.ChecksumMismatch;
        if (!stored.eql(p.index.pack_checksum)) return error.ChecksumMismatch;
    }
};

/// A byte-capped store of resolved delta bases.
///
/// Without it, every object in a chain re-resolves its whole chain and a walk
/// over a pack is quadratic. Entries are keyed by pack and offset and kept in
/// least-recently-used order, so the byte limit rather than a fixed slot count
/// decides how many small bases survive. This is the only cache in the package
/// apart from the pack indexes themselves.
pub const Cache = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    limit_bytes: usize,
    bytes: usize = 0,
    entries: std.AutoHashMapUnmanaged(Key, *Entry) = .empty,
    oldest: ?*Entry = null,
    newest: ?*Entry = null,

    /// What an object is kept under: its pack and its entry's offset.
    pub const Key = struct {
        pack: u32,
        offset: u64,
    };

    /// One object kept, in its place in the recency list.
    pub const Entry = struct {
        key: Key,
        type: object.Type,
        bytes: []u8,
        older: ?*Entry = null,
        newer: ?*Entry = null,
    };

    /// What `get` hands back. Borrowed until the next `put`.
    pub const Hit = struct { type: object.Type, bytes: []const u8 };

    /// A cache holding at most `limit_bytes` of resolved objects.
    pub fn init(gpa: Allocator, limit_bytes: usize) Allocator.Error!Cache {
        return .{ .gpa = gpa, .limit_bytes = limit_bytes };
    }

    /// Release everything held.
    pub fn deinit(c: *Cache) void {
        var entry = c.oldest;
        while (entry) |current| {
            entry = current.newer;
            c.gpa.free(current.bytes);
            c.gpa.destroy(current);
        }
        c.entries.deinit(c.gpa);
        c.* = undefined;
    }

    /// The object cached for `offset` in pack `pack_id`, or `null`.
    pub fn get(c: *Cache, pack_id: u32, offset: u64) ?Hit {
        const entry = c.entries.get(.{ .pack = pack_id, .offset = offset }) orelse return null;
        c.touch(entry);
        return .{ .type = entry.type, .bytes = entry.bytes };
    }

    /// Keep a copy of `bytes`, and say whether it is kept. An object larger
    /// than the whole cache is not kept, rather than emptying it, and nor is
    /// one there is no memory to copy: the cache only spares a read, so a
    /// base it does not hold is inflated again when it is next wanted.
    pub fn put(c: *Cache, pack_id: u32, offset: u64, t: object.Type, bytes: []const u8) bool {
        if (c.limit_bytes == 0 or bytes.len > c.limit_bytes) return false;
        const key: Key = .{ .pack = pack_id, .offset = offset };
        if (c.entries.get(key)) |entry| {
            c.touch(entry);
            return true;
        }

        while (c.bytes + bytes.len > c.limit_bytes) c.evictOldest();

        const copy = c.gpa.dupe(u8, bytes) catch return false;
        const entry = c.gpa.create(Entry) catch {
            c.gpa.free(copy);
            return false;
        };
        entry.* = .{
            .key = key,
            .type = t,
            .bytes = copy,
            .older = c.newest,
        };
        c.entries.put(c.gpa, key, entry) catch {
            c.gpa.destroy(entry);
            c.gpa.free(copy);
            return false;
        };
        if (c.newest) |newest| newest.newer = entry else c.oldest = entry;
        c.newest = entry;
        c.bytes += copy.len;
        return true;
    }

    fn touch(c: *Cache, entry: *Entry) void {
        if (c.newest == entry) return;
        if (entry.older) |older| older.newer = entry.newer else c.oldest = entry.newer;
        if (entry.newer) |newer| newer.older = entry.older;
        entry.older = c.newest;
        entry.newer = null;
        if (c.newest) |newest| newest.newer = entry else c.oldest = entry;
        c.newest = entry;
    }

    fn evictOldest(c: *Cache) void {
        const entry = c.oldest orelse return;
        c.oldest = entry.newer;
        if (c.oldest) |oldest| oldest.older = null else c.newest = null;
        _ = c.entries.remove(entry.key);
        c.bytes -= entry.bytes.len;
        c.gpa.free(entry.bytes);
        c.gpa.destroy(entry);
    }

    /// Forget everything: what a database does when it closes packs, whose
    /// entries would otherwise stay until they aged out. The ids a database
    /// gives its packs are never reused, so a re-scan needs no clear.
    pub fn clear(c: *Cache) void {
        var entry = c.oldest;
        while (entry) |current| {
            entry = current.newer;
            c.gpa.free(current.bytes);
            c.gpa.destroy(current);
        }
        c.entries.clearRetainingCapacity();
        c.oldest = null;
        c.newest = null;
        c.bytes = 0;
    }
};

test {
    _ = input;
}

test "the delta cache is byte-bounded and least recently used" {
    const gpa = std.testing.allocator;
    var cache = try Cache.init(gpa, 6);
    defer cache.deinit();

    try std.testing.expect(cache.put(0, 10, .blob, "aa"));
    try std.testing.expect(cache.put(0, 20, .blob, "bb"));
    try std.testing.expect(cache.put(0, 30, .blob, "cc"));
    try std.testing.expectEqualStrings("aa", cache.get(0, 10).?.bytes);
    try std.testing.expect(cache.put(0, 40, .blob, "dd"));
    try std.testing.expect(!cache.put(0, 50, .blob, "longer than six"));

    try std.testing.expect(cache.get(0, 20) == null);
    try std.testing.expectEqualStrings("aa", cache.get(0, 10).?.bytes);
    try std.testing.expectEqualStrings("cc", cache.get(0, 30).?.bytes);
    try std.testing.expectEqualStrings("dd", cache.get(0, 40).?.bytes);
    try expect.equal(@as(usize, 6), cache.bytes);
}

test "an index with no magic is read as version 1, and a version past 2 is refused by name" {
    const gpa = std.testing.allocator;
    // A version 1 index of no objects: the fanout, then the two checksums.
    var bytes = try gpa.alloc(u8, 1024 + 40);
    @memset(bytes, 0);
    var hasher: hash.Hasher = .init(.sha1);
    hasher.update(bytes[0 .. 1024 + 20]);
    @memcpy(bytes[1024 + 20 ..], hasher.final().raw());
    var empty = try Index.parse(gpa, .sha1, bytes);
    try expect.equal(@as(u32, 1), empty.version);
    try expect.equal(@as(u32, 0), empty.count);
    empty.deinit();
    // One byte more than its count asks for.
    bytes = try gpa.alloc(u8, 1024 + 41);
    @memset(bytes, 0);
    try expect.failure(error.TruncatedIndex, Index.parse(gpa, .sha1, bytes));
    bytes = try gpa.alloc(u8, 8 + 1024 + 40);
    @memset(bytes, 0);
    @memcpy(bytes[0..4], idx_magic);
    std.mem.writeInt(u32, bytes[4..8], 7, .big);
    try expect.failure(error.UnknownIndexVersion, Index.parse(gpa, .sha1, bytes));
}

test "a pack index with a bad trailing checksum is refused" {
    const gpa = std.testing.allocator;
    const raw_len = Kind.sha1.rawLen();
    const bytes = try gpa.alloc(u8, 8 + 1024 + 2 * raw_len);
    @memset(bytes, 0);
    @memcpy(bytes[0..4], idx_magic);
    std.mem.writeInt(u32, bytes[4..8], 2, .big);
    var hasher: hash.Hasher = .init(.sha1);
    hasher.update(bytes[0 .. bytes.len - raw_len]);
    const checksum = hasher.final();
    @memcpy(bytes[bytes.len - raw_len ..], checksum.raw());
    bytes[bytes.len - raw_len - 1] ^= 1;

    try expect.failure(error.ChecksumMismatch, Index.parse(gpa, .sha1, bytes));
}

test "fuzz: any bytes are an index or a named error" {
    try shakedown.check(std.testing.allocator, {}, fuzzIndex, .{});
}

fn fuzzIndex(_: void, case: *shakedown.Case) anyerror!void {
    const gpa = std.testing.allocator;
    var scratch: [4096]u8 = undefined;
    const n = shakedown.gen.intRange(case.source, usize, 0, scratch.len);
    case.source.bytes(scratch[0..n]);
    const bytes = try gpa.dupe(u8, scratch[0..n]);
    // Bytes that are no index are refused by name.
    var index = Index.parse(gpa, .sha1, bytes) catch |err| return std.testing.expect(refusedIndex(err));
    defer index.deinit();
    var it = index.iterate();
    while (it.next() catch null) |_| {}
    // An index that parsed refuses a lookup only by naming a row its
    // tables do not hold, or a prefix two names share.
    if (index.find(Oid.zero(.sha1))) |_| {} else |err| try std.testing.expect(refusedLookup(err));
    if (index.findPrefix("ab")) |_| {} else |err| try std.testing.expect(refusedLookup(err));
}

/// Whether `err` says the bytes are no pack index, rather than that they
/// could not be read.
fn refusedIndex(err: IndexError) bool {
    return switch (err) {
        error.TruncatedIndex,
        error.UnknownIndexVersion,
        error.CorruptIndexFanout,
        error.UnsortedIndex,
        error.BadLargeOffset,
        error.ChecksumMismatch,
        error.PositionOutOfRange,
        => true,
        else => false,
    };
}

/// Whether `err` is what a lookup in an index that parsed may refuse with.
fn refusedLookup(err: Index.PrefixError) bool {
    return switch (err) {
        error.PositionOutOfRange, error.BadLargeOffset, error.AmbiguousPrefix => true,
        else => false,
    };
}

/// A pack written by hand, for the entries a real packer will not produce.
///
/// Test-only. A hostile pack is a file like any other, and the two shapes
/// that hang a careless reader — a reference-delta cycle and a chain a
/// thousand deep — cannot be made with `git repack`.
const TestPack = struct {
    gpa: Allocator,
    body: std.ArrayList(u8) = .empty,
    names: std.ArrayList(Oid) = .empty,
    offsets: std.ArrayList(u64) = .empty,
    crcs: std.ArrayList(u32) = .empty,

    fn deinit(p: *TestPack) void {
        p.body.deinit(p.gpa);
        p.names.deinit(p.gpa);
        p.offsets.deinit(p.gpa);
        p.crcs.deinit(p.gpa);
        p.* = undefined;
    }

    fn init(gpa: Allocator) !TestPack {
        var p: TestPack = .{ .gpa = gpa };
        try p.body.appendSlice(gpa, "PACK");
        var header: [8]u8 = undefined;
        std.mem.writeInt(u32, header[0..4], 2, .big);
        std.mem.writeInt(u32, header[4..8], 0, .big);
        try p.body.appendSlice(gpa, &header);
        return p;
    }

    fn writeTypeAndSize(p: *TestPack, type_bits: u3, size: u64) !void {
        var value = size;
        var first: u8 = (@as(u8, type_bits) << 4) | @as(u8, @truncate(value & 0x0f));
        value >>= 4;
        if (value != 0) first |= 0x80;
        try p.body.append(p.gpa, first);
        while (value != 0) {
            var byte: u8 = @truncate(value & 0x7f);
            value >>= 7;
            if (value != 0) byte |= 0x80;
            try p.body.append(p.gpa, byte);
        }
    }

    fn deflate(p: *TestPack, bytes: []const u8) !void {
        var compress = try Deflater.init(p.gpa);
        defer compress.deinit(p.gpa);
        // The compressor needs somewhere to put its output; an allocating
        // writer starts with no buffer at all and it asserts against that.
        var out: std.Io.Writer.Allocating = try .initCapacity(p.gpa, 4096);
        defer out.deinit();
        try compress.deflate(&out.writer, bytes, .fast);
        try p.body.appendSlice(p.gpa, out.written());
    }

    fn finishEntry(p: *TestPack, start: usize, name: Oid) !void {
        try p.names.append(p.gpa, name);
        try p.offsets.append(p.gpa, start);
        try p.crcs.append(p.gpa, warp.Crc32.hash(p.body.items[start..]));
    }

    /// A whole object, with the name the caller chooses rather than the one
    /// its content would give it: these packs are about the entry headers.
    fn addObject(p: *TestPack, name: Oid, bytes: []const u8) !u64 {
        const start = p.body.items.len;
        try p.writeTypeAndSize(3, bytes.len);
        try p.deflate(bytes);
        try p.finishEntry(start, name);
        return start;
    }

    /// A delta against an entry `back` bytes earlier, in the biased offset
    /// encoding.
    fn addOfsDelta(p: *TestPack, name: Oid, back: u64, delta_bytes: []const u8) !u64 {
        return p.addOfsDeltaStating(name, back, delta_bytes, delta_bytes.len);
    }

    /// `addOfsDelta`, its header saying the delta is `size` bytes long.
    fn addOfsDeltaStating(p: *TestPack, name: Oid, back: u64, delta_bytes: []const u8, size: u64) !u64 {
        const start = p.body.items.len;
        try p.writeTypeAndSize(6, size);
        var buf: [16]u8 = undefined;
        var pos: usize = buf.len - 1;
        var value = back;
        buf[pos] = @intCast(value & 0x7f);
        while (value >> 7 != 0) {
            value >>= 7;
            value -= 1;
            pos -= 1;
            buf[pos] = 0x80 | @as(u8, @intCast(value & 0x7f));
        }
        try p.body.appendSlice(p.gpa, buf[pos..]);
        try p.deflate(delta_bytes);
        try p.finishEntry(start, name);
        return start;
    }

    /// A delta against the object with `base`'s name.
    fn addRefDelta(p: *TestPack, name: Oid, base: Oid, delta_bytes: []const u8) !u64 {
        const start = p.body.items.len;
        try p.writeTypeAndSize(7, delta_bytes.len);
        try p.body.appendSlice(p.gpa, base.raw());
        try p.deflate(delta_bytes);
        try p.finishEntry(start, name);
        return start;
    }

    /// Write `<base>.pack` and `<base>.idx` into `dir`.
    fn write(p: *TestPack, io: Io, dir: Io.Dir, base: []const u8) !void {
        std.mem.writeInt(u32, p.body.items[8..12], @intCast(p.names.items.len), .big);
        var hasher: hash.Hasher = .init(.sha1);
        hasher.update(p.body.items);
        const checksum = hasher.final();

        var pack_name: [64]u8 = undefined;
        var pack_bytes: std.ArrayList(u8) = .empty;
        defer pack_bytes.deinit(p.gpa);
        try pack_bytes.appendSlice(p.gpa, p.body.items);
        try pack_bytes.appendSlice(p.gpa, checksum.raw());
        try dir.writeFile(io, .{
            .sub_path = try std.mem.print(&pack_name, "{s}.pack", .{base}),
            .data = pack_bytes.items,
        });

        // The index's names must rise, so the entries are sorted here and
        // the offsets follow them.
        const order = try p.gpa.alloc(u32, p.names.items.len);
        defer p.gpa.free(order);
        for (order, 0..) |*slot, i| slot.* = @intCast(i);
        // Ties broken by index: a total order, so the unstable sort keeps no choice.
        std.mem.sortUnstable(u32, order, @as([]const Oid, p.names.items), struct {
            fn lessThan(names: []const Oid, a: u32, b: u32) bool {
                return switch (names[a].order(names[b])) {
                    .lt => true,
                    .gt => false,
                    .eq => a < b,
                };
            }
        }.lessThan);

        var idx: std.ArrayList(u8) = .empty;
        defer idx.deinit(p.gpa);
        try idx.appendSlice(p.gpa, idx_magic);
        var version: [4]u8 = undefined;
        std.mem.writeInt(u32, &version, 2, .big);
        try idx.appendSlice(p.gpa, &version);
        var bucket: usize = 0;
        while (bucket < 256) : (bucket += 1) {
            var count: u32 = 0;
            for (order) |position| {
                if (p.names.items[position].raw()[0] <= bucket) count += 1;
            }
            var value: [4]u8 = undefined;
            std.mem.writeInt(u32, &value, count, .big);
            try idx.appendSlice(p.gpa, &value);
        }
        for (order) |position| try idx.appendSlice(p.gpa, p.names.items[position].raw());
        for (order) |position| {
            var value: [4]u8 = undefined;
            std.mem.writeInt(u32, &value, p.crcs.items[position], .big);
            try idx.appendSlice(p.gpa, &value);
        }
        for (order) |position| {
            var value: [4]u8 = undefined;
            std.mem.writeInt(u32, &value, @intCast(p.offsets.items[position]), .big);
            try idx.appendSlice(p.gpa, &value);
        }
        try idx.appendSlice(p.gpa, checksum.raw());
        var idx_hasher: hash.Hasher = .init(.sha1);
        idx_hasher.update(idx.items);
        try idx.appendSlice(p.gpa, idx_hasher.final().raw());

        var idx_name: [64]u8 = undefined;
        try dir.writeFile(io, .{
            .sub_path = try std.mem.print(&idx_name, "{s}.idx", .{base}),
            .data = idx.items,
        });
    }
};

fn testName(n: u32) Oid {
    var oid: Oid = .zero(.sha1);
    std.mem.writeInt(u32, oid.bytes[0..4], n *% 2_654_435_761, .big);
    std.mem.writeInt(u32, oid.bytes[16..20], n, .big);
    return oid;
}

/// A delta that copies its whole base, which is the smallest valid delta.
fn identityDelta(gpa: Allocator, size: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var value = size;
    while (true) {
        var byte: u8 = @truncate(value & 0x7f);
        value >>= 7;
        if (value != 0) byte |= 0x80;
        try out.append(gpa, byte);
        if (value == 0) break;
    }
    const header_len = out.items.len;
    try out.appendSlice(gpa, out.items[0..header_len]);
    // Copy from offset 0 for `size` bytes, with one offset byte and one
    // size byte, which is enough for the sizes these tests use.
    try out.append(gpa, 0x80 | 0x01 | 0x10);
    try out.append(gpa, 0);
    try out.append(gpa, @intCast(size));
    return out.toOwnedSlice(gpa);
}

test "two reference deltas naming each other are a named error, not a hang" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const a = testName(1);
    const b = testName(2);
    const patch = try identityDelta(gpa, 8);
    defer gpa.free(patch);

    var builder = try TestPack.init(gpa);
    defer builder.deinit();
    const a_at = try builder.addRefDelta(a, b, patch);
    _ = try builder.addRefDelta(b, a, patch);
    try builder.write(io, tmp.dir, "cycle");

    var p = try Pack.open(gpa, io, tmp.dir, .{ .base = "cycle", .kind = .sha1 }, .{});
    defer p.deinit(io);
    try expect.failure(error.DeltaCycle, p.readAt(io, a_at, .{}));
}

test "a pack's index is read as far as the pack's objects ask, however many they are" {
    // A pack of forty million objects, past any one limit.
    try std.testing.expect(Index.mostBytes(.sha1, 40_000_000) > 1 << 30);
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var builder = try TestPack.init(gpa);
    defer builder.deinit();
    _ = try builder.addObject(hash.Hasher.object(.sha1, "blob", "one"), "one");
    try builder.write(io, tmp.dir, "one");
    var p = try Pack.open(gpa, io, tmp.dir, .{ .base = "one", .kind = .sha1 }, .{});
    const len = p.index.bytes.len;
    p.deinit(io);
    // The most is the size of an index whose offsets are all long ones.
    try expect.equal(len + 8, Index.mostBytes(.sha1, 1));
    try expect.failure(error.StreamTooLong, Pack.open(gpa, io, tmp.dir, .{ .base = "one", .kind = .sha1 }, .{ .max_index_bytes = len - 1 }));

    // Longer than one object asks: no index of this pack, and not read.
    const bytes = try tmp.dir.readFileAlloc(io, "one.idx", gpa, .limited(1 << 20));
    defer gpa.free(bytes);
    const longer = try gpa.alloc(u8, len + 9);
    defer gpa.free(longer);
    @memset(longer, 0);
    @memcpy(longer[0..len], bytes);
    try tmp.dir.writeFile(io, .{ .sub_path = "one.idx", .data = longer });
    try expect.failure(error.PackIndexMismatch, Pack.open(gpa, io, tmp.dir, .{ .base = "one", .kind = .sha1 }, .{}));
}

test "an object a pack holds twice is found, by its name and by a short one, and is one match of a prefix" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const twice = hash.Hasher.object(.sha1, "blob", "twice");
    var near = twice;
    near.bytes[10] ^= 1;
    for ([_]bool{ false, true }) |beside| {
        var builder = try TestPack.init(gpa);
        defer builder.deinit();
        for (0..3) |_| _ = try builder.addObject(twice, "twice");
        if (beside) _ = try builder.addObject(near, "near");
        try builder.write(io, tmp.dir, "twice");
        var p = try Pack.open(gpa, io, tmp.dir, .{ .base = "twice", .kind = .sha1 }, .{});
        defer p.deinit(io);
        const found = (try p.index.find(twice)).?;
        const read = try p.readAt(io, found.offset, .{});
        defer gpa.free(read.bytes);
        try std.testing.expectEqualStrings("twice", read.bytes);
        var hex: [hash.max_hex_len]u8 = undefined;
        const text = twice.hex(&hex);
        try std.testing.expect((try p.index.findPrefix(text)).?.eql(twice));
        if (beside) {
            try expect.failure(error.AmbiguousPrefix, p.index.findPrefix(text[0..8]));
        } else {
            try std.testing.expect((try p.index.findPrefix(text[0..8])).?.eql(twice));
            try expect.equal(@as(u32, 3), (try p.verify(io, .{})).objects);
        }
    }
}

test "a chain deeper than the cap is refused, and one inside it resolves" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const content = "abcdefgh";
    const patch = try identityDelta(gpa, content.len);
    defer gpa.free(patch);

    var builder = try TestPack.init(gpa);
    defer builder.deinit();
    var base_at = try builder.addObject(testName(0), content);
    var i: u32 = 1;
    // A thousand deep: far past anything a packer writes, and the shape
    // that turns a recursive reader into a stack overflow.
    while (i < 1000) : (i += 1) {
        const back = builder.body.items.len - base_at;
        base_at = try builder.addOfsDelta(testName(i), back, patch);
    }
    const last = base_at;
    try builder.write(io, tmp.dir, "deep");

    {
        // Inside the format's own limit, so it resolves — iteratively, with
        // no recursion to overflow.
        var p = try Pack.open(gpa, io, tmp.dir, .{ .base = "deep", .kind = .sha1 }, .{});
        defer p.deinit(io);
        const found = try p.readAt(io, last, .{});
        defer gpa.free(found.bytes);
        try std.testing.expectEqualStrings(content, found.bytes);
    }
    {
        // And a caller that sets a smaller cap gets the refusal rather than
        // the work.
        var p = try Pack.open(gpa, io, tmp.dir, .{ .base = "deep", .kind = .sha1 }, .{ .max_depth = 16 });
        defer p.deinit(io);
        try expect.failure(error.DeltaChainTooDeep, p.readAt(io, last, .{}));
    }
}

test "a chain is walked to its base whatever its deltas add up to, and each is held to the reader's limit" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const wrong = try identityDelta(gpa, 7);
    defer gpa.free(wrong);

    // Two deltas of 600 MiB by their headers, on one made for another base:
    // the read comes to that one, which is applied first, and no further.
    var builder = try TestPack.init(gpa);
    defer builder.deinit();
    const base = try builder.addObject(testName(0), "abcdefgh");
    const nearest = try builder.addOfsDelta(testName(1), builder.body.items.len - base, wrong);
    const middle = try builder.addOfsDeltaStating(testName(2), builder.body.items.len - nearest, wrong, 600 << 20);
    const last = try builder.addOfsDeltaStating(testName(3), builder.body.items.len - middle, wrong, 600 << 20);
    try builder.write(io, tmp.dir, "long");

    var p = try Pack.open(gpa, io, tmp.dir, .{ .base = "long", .kind = .sha1 }, .{});
    defer p.deinit(io);
    try expect.failure(error.DeltaBaseSizeMismatch, p.readAt(io, last, .{}));
    try expect.failure(error.ObjectTooLarge, p.readAt(io, last, .{ .max_bytes = 500 << 20 }));
}

test "an offset delta pointing forwards is refused" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const patch = try identityDelta(gpa, 4);
    defer gpa.free(patch);
    var builder = try TestPack.init(gpa);
    defer builder.deinit();
    // A back-reference larger than the entry's own offset points before the
    // header, which no pack may do.
    const at = try builder.addOfsDelta(testName(7), 1 << 20, patch);
    try builder.write(io, tmp.dir, "forward");

    var p = try Pack.open(gpa, io, tmp.dir, .{ .base = "forward", .kind = .sha1 }, .{});
    defer p.deinit(io);
    try expect.failure(error.BadDeltaOffset, p.readAt(io, at, .{}));
}

//=====================================================================
// Writing a pack
//
// A pack is a header, its entries in the order the writer chose, and a
// trailing checksum over everything before it; the `.idx` beside it is the
// names sorted, a fanout over the first byte, a CRC per entry and the
// offsets. Nothing here decides *which* objects go in or *what order* they
// go in -- that is a policy, and it lives with the object database.
//
// The pack is written straight to a temporary file as the entries arrive, so
// what is held in memory is one object's bytes, the deflate state, and one
// `WrittenEntry` per object for the index. A writer is one task's; entries
// deflated ahead of it, on other tasks, arrive through `addDeflated`.
//=====================================================================

/// Errors from writing a pack.
pub const WriteError = error{
    /// More objects were added than `init` was told to expect, or fewer.
    /// The count goes in the header, which is written first.
    ObjectCountMismatch,
    /// More objects than the format's count field can hold.
    TooManyObjects,
    /// An offset delta whose base is not already in this pack. An offset
    /// delta may only point backwards.
    DeltaBaseNotWritten,
    /// A name this pack already holds. An index's names must rise, so a
    /// pack cannot hold one twice; `Writer.holds` says whether it does.
    DuplicateObject,
    /// The reader an entry was added from failed; its own error says why.
    ReadFailed,
    /// The reader an entry was added from ended before the length it was
    /// given.
    ShortRead,
    /// An object added from a reader hashed to a name other than the one
    /// the caller gave.
    ObjectNameMismatch,
    /// An object added from a reader carries the signature of a SHA-1
    /// collision attack, where the caller asked for the check.
    CollisionAttack,
    /// `WriteOptions.prefix` is longer than `WriteOptions.max_prefix`.
    PrefixTooLong,
} || retention.Error || Allocator.Error || Io.File.OpenError || Io.Writer.Error ||
    fs.SyncError || Io.Dir.RenameError || Io.Dir.DeleteFileError ||
    Io.Dir.CreateDirError || Io.File.WritePositionalError ||
    Io.File.ReadPositionalError || Io.File.SetLengthError || Io.File.Writer.SeekError || Io.File.Writer.Error;

/// How hard a pack's entries are compressed.
///
/// git's `pack.compression` falls back to `core.compression`, which is
/// zlib's default. A pack is written once and read many times, which is why
/// the default here is that one rather than the level a loose object gets.
pub const Compression = enum(u4) {
    /// zlib's level 0: stored.
    none = 0,
    /// zlib's level 1, which is what a loose object gets here.
    fast = 1,
    /// zlib's level 6, which is git's own default for a pack.
    default = 6,
    /// zlib's level 9.
    best = 9,
    /// Any other level from 0 to 9.
    _,

    /// git's `core.compression`, `pack.compression` and
    /// `core.looseCompression`: -1 zlib's default, else 0 to 9; `null` for
    /// anything else, which git dies on.
    pub fn fromLevel(value: i64) ?Compression {
        if (value == -1) return .default;
        if (value < 0 or value > 9) return null;
        return @fromBackingInt(@intCast(@as(u4, @intCast(value))));
    }

    pub fn level(c: Compression) u4 {
        return @backingInt(c);
    }
};

/// How a pack is written.
pub const WriteOptions = struct {
    /// Retain publication until the returned report is released.
    keep: bool = false,
    /// Which of the pack and its indexes are synced before they are renamed
    /// into place, and how: the pack as `core.fsync`'s `pack`, the indexes
    /// as its `pack-metadata`. A synced pack has its directory synced too
    /// once the names are in place, so a loose object deleted for it, or a
    /// ref moved to it, cannot outlive it across a power cut.
    fsync: fs.Fsync = .off,
    /// How hard the entries are compressed.
    compression: Compression = .default,
    /// Write `pack-<name>.rev` too, as git's pack-objects does while
    /// `pack.writeReverseIndex` is on: `rev_index.wanted`.
    reverse_index: bool = false,
    /// What `core.sharedRepository` asks of the files' permissions, which
    /// are otherwise git's read-only ones.
    shared: fs.Shared = .umask,
    /// A cruft pack's object times: `pack-<name>.mtimes` is written beside
    /// it from them (`odb.mtimes`), as git's `pack-objects --cruft` does.
    /// Without them an `.mtimes` that is there under the pack's name goes.
    /// Borrowed until `finish`.
    mtimes: ?*const Oid.Map(u32) = null,
    /// The files' names before `-<name>`: git's `pack-objects <base>`,
    /// which `maintenance`'s loose-objects task gives as `loose`. At most
    /// `max_prefix` bytes; `Writer.open` refuses a longer one.
    prefix: []const u8 = "pack",
    /// `pack.indexVersion`: `IndexWriteOptions.version`.
    index_version: u2 = 2,

    pub const max_prefix = 16;
};

/// What a finished pack turned out to be.
pub const WriteReport = struct {
    keep: ?retention.Token = null,
    /// The pack's own trailing checksum, which is the name both files carry:
    /// `pack-<name>.pack` and `pack-<name>.idx`. It is what git names a pack
    /// after too.
    name: Oid,
    /// How many objects the pack holds.
    objects: u32,
    /// The size of the `.pack`, its trailer included.
    pack_bytes: u64,
    /// The size of the `.idx`.
    index_bytes: u64,
    /// How many of the entries are deltas.
    deltas: u32,
};

/// One entry, as the index will need it: its name, where it begins in the
/// pack, and the CRC32 of its bytes there.
pub const IndexEntry = entry_mod.IndexEntry;

const WrittenEntry = IndexEntry;

/// Sorts `order`, positions into `offsets`, by offset, and two at one
/// offset by position: a total order, so the unstable sort keeps no choice.
/// A pack's reverse index, in the order its entries sit in the file.
pub fn sortByOffset(order: []u32, offsets: []const u64) void {
    std.mem.sortUnstable(u32, order, offsets, struct {
        fn before(at: []const u64, a: u32, b: u32) bool {
            if (at[a] != at[b]) return at[a] < at[b];
            return a < b;
        }
    }.before);
}

/// One deflate state, reused from entry to entry: what `Writer.add` deflates
/// through, and what a task deflating entries ahead of the writer owns one
/// of. The stream it makes depends only on the payload and the level, never
/// on what it deflated before or where the stream goes.
pub const Deflater = struct {
    pub const Error = ErrorNamespace.Error;

    workspace: []align(64) u8,
    compress: warp.Deflate,
    compression: Compression = .default,

    pub fn init(gpa: Allocator) Allocator.Error!Deflater {
        const workspace = try gpa.alignedAlloc(u8, .@"64", warp.Deflate.memory(.{}));
        return .{ .workspace = workspace, .compress = warp.Deflate.initBuffer(workspace, .{}) catch aegis.assert.never("the workspace is memory(.{}) bytes") };
    }

    pub fn deinit(d: *Deflater, gpa: Allocator) void {
        d.compress.deinit();
        gpa.free(d.workspace);
        d.* = undefined;
    }

    /// Write one independent zlib stream without flushing `out`.
    pub fn deflate(d: *Deflater, out: *Io.Writer, payload: []const u8, compression: Compression) Io.Writer.Error!void {
        var buffer: [4096]u8 = undefined;
        var writer = d.open(out, compression, &buffer);
        try writer.interface.writeAll(payload);
        try writer.finish();
    }

    /// Begin one independent zlib stream into `out`, through `buffer`: the
    /// caller writes the payload in as many pieces as it has and then
    /// `finish`es it, and the stream is the one `deflate` makes of the
    /// whole.
    pub fn open(d: *Deflater, out: *Io.Writer, compression: Compression, buffer: *[4096]u8) warp.Deflate.Writer {
        if (d.compression == compression) {
            d.compress.reset(.nothing);
        } else {
            d.compress = warp.Deflate.initBuffer(d.workspace, .{ .level = compression.level() }) catch aegis.assert.never("a level of 9 or less needs what memory(.{}) gave the workspace");
            d.compression = compression;
        }
        return warp.Deflate.Writer.init(&d.compress, out, buffer) catch aegis.assert.never("4 KiB is the writer's least");
    }

    /// The most bytes `deflate` is given room for ahead of the writer, for a
    /// payload of `len` bytes. A stream that needs more is deflated again
    /// straight into the pack.
    pub fn room(len: usize) usize {
        return len +| len / 8 +| 64;
    }
};

/// A writer for a packfile and its index.
///
/// `init` states how many objects will be added, because that number goes in
/// the header and the header is written first. Every `add` streams straight
/// to the file; `finish` writes the index and renames both into place under
/// the name the pack's checksum gives it.
/// The longest name `fileName` makes: a prefix, `-`, a hex name and `.mtimes`.
const file_name_len = WriteOptions.max_prefix + 1 + hash.max_hex_len + ".mtimes".len;

/// `<prefix>-<hex><extension>` in `buf`: a pack's file names, its prefix
/// checked against `WriteOptions.max_prefix` when the writer opened.
fn fileName(buf: *[file_name_len]u8, prefix: []const u8, hex: []const u8, extension: []const u8) []const u8 {
    aegis.assert.invariant(prefix.len <= WriteOptions.max_prefix and hex.len <= hash.max_hex_len and extension.len <= ".mtimes".len, "open checked the prefix; hex names and extensions are the format's");
    var at: usize = 0;
    for ([_][]const u8{ prefix, "-", hex, extension }) |part| {
        @memcpy(buf[at..][0..part.len], part);
        at += part.len;
    }
    return buf[0..at];
}

pub const Writer = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    kind: Kind,
    /// The directory the pack is written in, which the caller keeps open
    /// and closes.
    dir: aegis.own.Unowned(Io.Dir),
    options: WriteOptions,
    /// How many objects the header was written with, or `null` when the
    /// count was not known and the header will be patched at the end.
    expected: ?u32,
    /// The names already written, each at its entry's offset, so that a
    /// caller feeding objects it has not de-duplicated cannot put one in
    /// twice -- which an index, whose names must rise, cannot hold -- and
    /// one added again from a reader is answered with the first's offset.
    seen: Oid.Map(u64),

    temp: [64]u8,
    temp_len: usize,
    /// The temporary pack, open; `null` when the writer streams.
    file: ?fs.OwnedFile,
    file_writer: Io.File.Writer,
    file_buffer: []u8,

    sink: Sink,
    deflater: Deflater,

    entries: std.ArrayList(WrittenEntry),
    deltas: u32 = 0,
    /// Where the last `addFrom` began, for `dropLast`.
    mark: ?Mark = null,
    finished: bool = false,
    /// Whether the pack goes to a caller's writer rather than to a file:
    /// no index, no rename, and nothing on the disk to take away.
    streaming: bool = false,

    /// The pack as it was before an entry, so the entry can be taken back.
    pub const Mark = struct {
        at: u64,
        hasher: hash.Hasher,
        entries: usize,
    };

    /// How many bytes of the file are buffered before a write.
    const file_buffer_len = 64 * 1024;
    /// The buffer the compressor drains through on its way to the sink.
    const sink_buffer_len = 16 * 1024;

    /// Everything written to the pack goes through here, so the pack's own
    /// checksum, the CRC of the entry being written and the offset of the
    /// next one are all kept without a second pass over the bytes.
    pub const Sink = struct {
        out: *Io.Writer,
        hasher: hash.Hasher,
        crc: warp.Crc32,
        count: u64,
        writer: Io.Writer,
        buffer: [sink_buffer_len]u8,

        fn emit(s: *Sink, bytes: []const u8) Io.Writer.Error!void {
            if (bytes.len == 0) return;
            s.hasher.update(bytes);
            s.crc.update(bytes);
            s.count += bytes.len;
            try s.out.writeAll(bytes);
        }

        fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
            const s: *Sink = @alignCast(@fieldParentPtr("writer", w)); // this function is installed only on a Sink's writer
            if (w.end != 0) {
                try s.emit(w.buffer[0..w.end]);
                w.end = 0;
            }
            var consumed: usize = 0;
            for (data[0 .. data.len - 1]) |slice| {
                try s.emit(slice);
                consumed += slice.len;
            }
            const pattern = data[data.len - 1];
            for (0..splat) |_| try s.emit(pattern);
            return consumed + pattern.len * splat;
        }
    };

    /// The hash format and optional count; null counts entries while writing.
    pub const OpenInputs = struct { kind: Kind, object_count: ?u32 = null };
    /// A streamed pack must know its count before emitting its header.
    pub const StreamInputs = struct { kind: Kind, object_count: u32 };

    /// Begin a pack in `dir`. Nothing is published until finish.
    /// An unknown count is patched into the header at finish before checksumming.
    pub fn open(gpa: Allocator, io: Io, dir: Io.Dir, inputs: OpenInputs, options: WriteOptions) Self.WriteError!*Writer {
        if (options.prefix.len > WriteOptions.max_prefix) return error.PrefixTooLong;
        return initMaybeCounted(gpa, io, dir, inputs.kind, inputs.object_count, options);
    }

    /// Begin a pack of a known count streamed to out, without a file or index.
    /// finish emits the checksum; flushing out belongs to the caller.
    pub fn openStream(gpa: Allocator, out: *Io.Writer, inputs: StreamInputs, options: WriteOptions) Self.WriteError!*Writer {
        const kind = inputs.kind;
        const object_count = inputs.object_count;
        const w = try gpa.create(Writer);
        errdefer gpa.destroy(w);
        var deflater: Deflater = try .init(gpa);
        errdefer deflater.deinit(gpa);
        w.* = .{
            .gpa = gpa,
            .kind = kind,
            .dir = undefined,
            .options = options,
            .expected = object_count,
            .temp = undefined,
            .temp_len = 0,
            .file = null,
            .file_writer = undefined,
            .file_buffer = &.{},
            .sink = undefined,
            .deflater = deflater,
            .entries = .empty,
            .seen = .empty,
            .streaming = true,
        };
        w.sink = .{
            .out = out,
            .hasher = .init(kind),
            .crc = .init,
            .count = 0,
            .writer = .{ .buffer = &w.sink.buffer, .vtable = &.{ .drain = Sink.drain } },
            .buffer = undefined,
        };
        w.sink.writer.buffer = &w.sink.buffer;
        var header: [12]u8 = undefined;
        @memcpy(header[0..4], "PACK");
        std.mem.writeInt(u32, header[4..8], 2, .big);
        std.mem.writeInt(u32, header[8..12], object_count, .big);
        try w.sink.emit(&header);
        return w;
    }

    fn initMaybeCounted(
        gpa: Allocator,
        io: Io,
        dir: Io.Dir,
        kind: Kind,
        object_count: ?u32,
        options: WriteOptions,
    ) WriteError!*Writer {
        const w = try gpa.create(Writer);
        errdefer gpa.destroy(w);

        var name_buf: [64]u8 = undefined;
        const temp = fs.tempName(io, &name_buf, "tmp_pack_");
        // Readable as well as writable, because a pack whose object count
        // was not known when it began has its header patched and its
        // checksum taken again over the file it has just written.
        const file = try dir.createFile(io, temp, .{ .exclusive = true, .read = true });
        errdefer {
            file.close(io);
            // The write's error is the one to report; a temporary pack left behind is what git gc prunes.
            fs.removeLeftover(io, dir, temp);
        }

        const file_buffer = try gpa.alloc(u8, file_buffer_len);
        errdefer gpa.free(file_buffer);
        var deflater: Deflater = try .init(gpa);
        errdefer deflater.deinit(gpa);

        w.* = .{
            .gpa = gpa,
            .kind = kind,
            .dir = .of(dir),
            .options = options,
            .expected = object_count,
            .temp = undefined,
            .temp_len = temp.len,
            .file = fs.OwnedFile.init(file),
            .file_writer = undefined,
            .file_buffer = file_buffer,
            .sink = undefined,
            .deflater = deflater,
            .entries = .empty,
            .seen = .empty,
        };
        @memcpy(w.temp[0..temp.len], temp);
        w.file_writer = file.writer(io, file_buffer);
        w.sink = .{
            .out = &w.file_writer.interface,
            .hasher = .init(kind),
            .crc = .init,
            .count = 0,
            .writer = .{ .buffer = &w.sink.buffer, .vtable = &.{ .drain = Sink.drain } },
            .buffer = undefined,
        };
        // The buffer field has to point at the struct's own storage, which
        // only exists once the struct does.
        w.sink.writer.buffer = &w.sink.buffer;

        var header: [12]u8 = undefined;
        @memcpy(header[0..4], "PACK");
        std.mem.writeInt(u32, header[4..8], 2, .big);
        std.mem.writeInt(u32, header[8..12], object_count orelse 0, .big);
        try w.sink.emit(&header);
        return w;
    }

    /// Release everything. Safe after `finish` and after `abort`.
    pub fn deinit(w: *Writer, io: Io) void {
        const gpa = w.gpa;
        defer gpa.destroy(w);
        if (!w.finished) w.abort(io);
        w.entries.deinit(w.gpa);
        w.seen.deinit(w.gpa);
        if (w.file_buffer.len != 0) w.gpa.free(w.file_buffer);
        w.deflater.deinit(w.gpa);
        w.* = undefined;
    }

    /// Give up, leaving the directory as it was.
    pub fn abort(w: *Writer, io: Io) void {
        if (w.finished) return;
        if (w.streaming) {
            w.finished = true;
            return;
        }
        w.file.?.deinit(io);
        // Abandoning cannot fail; a temporary pack left behind is what `git gc` prunes.
        fs.removeLeftover(io, w.dir.get(), w.temp[0..w.temp_len]);
        w.finished = true;
    }

    /// How many objects have been added.
    pub fn count(w: *const Writer) u32 {
        return @intCast(w.entries.items.len);
    }

    /// Where the next entry will begin.
    pub fn offset(w: *const Writer) u64 {
        return w.sink.count;
    }

    /// Whether this pack already holds an object by that name.
    ///
    /// An index's names must rise, so a pack cannot hold one twice. A caller
    /// feeding objects it has not de-duplicated asks here first.
    pub fn holds(w: *const Writer, oid: Oid) bool {
        return w.seen.contains(oid);
    }

    /// Add a whole object. Returns the offset the entry begins at, which is
    /// what an offset delta against it needs.
    /// What a write failed with: for `error.WriteFailed` through the file, the
    /// file's own error, a cancel among them. A pack streamed to a caller's
    /// writer has only `WriteFailed`, that writer's contract.
    fn failure(w: *const Writer, err: Self.WriteError) Self.WriteError {
        if (err == error.WriteFailed and !w.streaming) if (w.file_writer.err) |cause| return cause;
        return err;
    }

    pub fn add(w: *Writer, oid: Oid, t: object.Type, bytes: []const u8) Self.WriteError!u64 {
        return w.addEntry(oid, typeBits(t), bytes.len, &.{}, bytes) catch |err| w.failure(err);
    }

    /// Add an object stored as a delta against one already in this pack.
    ///
    /// `base_offset` must be the offset an earlier `add` returned: the format
    /// only allows an offset delta to point backwards, and a reader that met
    /// one pointing forwards would be reading an object that is not there
    /// yet.
    pub fn addOfsDelta(w: *Writer, oid: Oid, base_offset: u64, delta_bytes: []const u8) Self.WriteError!u64 {
        const at = w.sink.count;
        if (base_offset >= at) return error.DeltaBaseNotWritten;
        var buf: [16]u8 = undefined;
        const encoded = encodeBackOffset(&buf, at - base_offset);
        w.deltas += 1;
        return w.addEntry(oid, 6, delta_bytes.len, encoded, delta_bytes) catch |err| w.failure(err);
    }

    /// Add an object stored as a delta against a name, which need not be in
    /// this pack. A reader resolves it through the database.
    pub fn addRefDelta(w: *Writer, oid: Oid, base: Oid, delta_bytes: []const u8) Self.WriteError!u64 {
        w.deltas += 1;
        return w.addEntry(oid, 7, delta_bytes.len, base.raw(), delta_bytes) catch |err| w.failure(err);
    }

    /// Add an entry whose zlib stream a `Deflater` already made, ahead of
    /// the writer: `deflated` is `Deflater.deflate`'s output for a payload of
    /// `payload_len` bytes at this writer's `WriteOptions.compression` — the
    /// stream `add`, `addOfsDelta` or `addRefDelta` would have written for
    /// those bytes, so the pack is the same pack. Anything else makes a
    /// corrupt pack, as wrong delta bytes given to `addOfsDelta` would.
    /// Returns the offset the entry begins at.
    pub fn addDeflated(w: *Writer, oid: Oid, payload: Payload, payload_len: u64, deflated: []const u8) Self.WriteError!u64 {
        return w.addDeflatedBody(oid, payload, payload_len, deflated) catch |err| w.failure(err);
    }

    fn addDeflatedBody(w: *Writer, oid: Oid, payload: Payload, payload_len: u64, deflated: []const u8) Self.WriteError!u64 {
        var buf: [16]u8 = undefined;
        const at = w.sink.count;
        const type_bits: u3, const extra: []const u8 = switch (payload) {
            .object => |t| .{ typeBits(t), &.{} },
            .ofs_delta => |base_offset| blk: {
                if (base_offset >= at) return error.DeltaBaseNotWritten;
                break :blk .{ 6, encodeBackOffset(&buf, at - base_offset) };
            },
            .ref_delta => |*base| .{ 7, base.raw() },
        };
        try w.beginEntry(oid, type_bits, payload_len, extra);
        try w.sink.emit(deflated);
        if (payload != .object) w.deltas += 1;
        return w.endEntry(oid, at);
    }

    /// Add an entry whose zlib stream is read from `in`, `deflated_len`
    /// bytes, copied through in blocks and never held: a stored entry
    /// reused as its pack has it, whatever its size. The stream must be
    /// what `addDeflated` would be given for it. A reader that fails is
    /// `error.ReadFailed`, one that ends early `error.ShortRead`; either
    /// leaves the pack to be aborted. Returns the offset the entry begins
    /// at.
    pub fn addDeflatedFrom(w: *Writer, in: *Io.Reader, entry: DeflatedEntry) Self.WriteError!u64 {
        return w.addDeflatedFromBody(in, entry) catch |err| w.failure(err);
    }

    fn addDeflatedFromBody(w: *Writer, in: *Io.Reader, entry: DeflatedEntry) Self.WriteError!u64 {
        var buf: [16]u8 = undefined;
        const at = w.sink.count;
        const oid = entry.oid;
        const payload = entry.payload;
        const type_bits: u3, const extra: []const u8 = switch (payload) {
            .object => |t| .{ typeBits(t), &.{} },
            .ofs_delta => |base_offset| blk: {
                if (base_offset >= at) return error.DeltaBaseNotWritten;
                break :blk .{ 6, encodeBackOffset(&buf, at - base_offset) };
            },
            .ref_delta => |*base| .{ 7, base.raw() },
        };
        try w.beginEntry(oid, type_bits, entry.payload_len, extra);
        in.streamExact64(&w.sink.writer, entry.deflated_len) catch |err| return switch (err) {
            error.ReadFailed => error.ReadFailed,
            error.EndOfStream => error.ShortRead,
            error.WriteFailed => error.WriteFailed,
        };
        try w.sink.writer.flush();
        if (payload != .object) w.deltas += 1;
        return w.endEntry(oid, at);
    }

    /// An entry `addDeflatedFrom` copies: its name, what it holds and that
    /// payload's length inflated, and how long its zlib stream is.
    pub const DeflatedEntry = struct {
        oid: Oid,
        payload: Payload,
        payload_len: u64,
        deflated_len: u64,
    };

    /// What `addFrom` added: the name it took over the object's bytes, and
    /// where its entry begins.
    /// What `addFrom` added: the object's name and where its entry begins.
    /// `new` is false where the pack held the object already and the copy
    /// was taken back: `offset` is then the entry the pack holds.
    pub const Added = struct { oid: Oid, offset: u64, new: bool = true };

    /// What `addFrom` reads, and how it names it.
    pub const From = struct {
        /// The object's type and length: exactly that many bytes are read.
        type: object.Type,
        size: u64,
        /// The name the caller knows the object by: bytes that hash to
        /// another are `error.ObjectNameMismatch`, and leave the pack to be
        /// aborted.
        expect: ?Oid = null,
        /// How the name is taken: `hash.Hasher.Options`, whose collision
        /// detection makes an attack `error.CollisionAttack`.
        hash: hash.Hasher.Options = .{},
    };

    /// Add a whole object of `size` bytes read from `in`, never held: each
    /// piece is hashed into the object's name and deflated into the pack
    /// as it comes, as git's bulk-checkin writes a large blob. A reader
    /// that fails is `error.ReadFailed`, its own error saying why, and one
    /// that ends before `size` is `error.ShortRead` (a file that changed
    /// while it was read); either leaves the pack to be aborted. An object
    /// this pack already holds is `error.DuplicateObject` before a byte is
    /// written when `From.expect` names it; otherwise it is taken back and
    /// comes back not `new`, as git's bulk-checkin drops a blob already
    /// written -- but a pack streamed to a caller cannot take bytes back,
    /// and it is then `error.DuplicateObject`, the pack to be aborted.
    /// `dropLast` takes the entry back when the caller finds the object
    /// stored elsewhere.
    pub fn addFrom(w: *Writer, io: Io, in: *Io.Reader, options: From) Self.WriteError!Added {
        return w.addFromBody(io, in, options) catch |err| w.failure(err);
    }

    fn addFromBody(w: *Writer, io: Io, in: *Io.Reader, options: From) Self.WriteError!Added {
        const t = options.type;
        const size = options.size;
        const at = w.sink.count;
        if (w.expected) |expected| {
            if (w.entries.items.len >= expected) return error.ObjectCountMismatch;
        }
        if (options.expect) |known| if (w.seen.contains(known)) return error.DuplicateObject;
        w.mark = .{ .at = at, .hasher = w.sink.hasher, .entries = w.entries.items.len };
        w.sink.crc = .init;
        var head: [16]u8 = undefined;
        try w.sink.emit(head[0..encodeTypeAndSize(&head, typeBits(t), size)]);

        var hasher: hash.Hasher = .initOptions(w.kind, options.hash);
        hasher.updateHeader(t.name(), size);
        var deflate_buffer: [4096]u8 = undefined;
        var deflating = w.deflater.open(&w.sink.writer, w.options.compression, &deflate_buffer);
        var left = size;
        while (left != 0) {
            try io.checkCancel();
            const taken = input.some(in, left) catch |err| return switch (err) {
                error.ReadFailed => error.ReadFailed,
                error.EndOfStream => error.ShortRead,
            };
            hasher.update(taken);
            try deflating.interface.writeAll(taken);
            left = std.math.sub(u64, left, taken.len) catch return error.ShortRead;
        }
        try deflating.finish();
        try w.sink.writer.flush();

        const oid = hasher.final();
        if (hasher.collisionAttack()) return error.CollisionAttack;
        if (options.expect) |expected| if (!expected.eql(oid)) return error.ObjectNameMismatch;
        if (w.seen.get(oid)) |held| {
            if (w.streaming) return error.DuplicateObject;
            try w.dropLast(io);
            return .{ .oid = oid, .offset = held, .new = false };
        }
        _ = try w.endEntry(oid, at);
        return .{ .oid = oid, .offset = at };
    }

    /// Take back the entry the last `addFrom` added, so the next entry
    /// begins where it began, as git's bulk-checkin truncates a pack back
    /// when the object it just wrote is already stored. Only a pack
    /// written to a file can take bytes back, and only the last entry,
    /// once.
    pub fn dropLast(w: *Writer, io: Io) Self.WriteError!void {
        return w.dropLastBody(io) catch |err| w.failure(err);
    }

    fn dropLastBody(w: *Writer, io: Io) Self.WriteError!void {
        aegis.assert.invariant(!w.streaming, "only a pack written to a file takes an entry back");
        const mark = w.mark.?;
        w.mark = null;
        try w.file_writer.interface.flush();
        try w.file.?.borrow().*.setLength(io, mark.at);
        try w.file_writer.seekTo(mark.at);
        w.sink.hasher = mark.hasher;
        w.sink.count = mark.at;
        if (w.entries.items.len > mark.entries) {
            const dropped = w.entries.pop().?;
            _ = w.seen.remove(dropped.oid);
        }
    }

    /// Errors from `read`.
    pub const ReadBackError = ErrorNamespace.Error || WriteError;

    /// An object added whole to this pack, read back from the file while
    /// more are still being added, as git's fast-import reads the pack it
    /// is writing (`gfi_unpack_entry`): `null` where the pack holds none by
    /// that name, or holds it as a delta. The bytes are the caller's, in
    /// the allocator the writer was opened with. Only a pack written to a
    /// file reads back.
    pub fn read(w: *Writer, io: Io, oid: Oid) ReadBackError!?Object {
        aegis.assert.invariant(!w.streaming, "only a pack written to a file reads back");
        const at = w.seen.get(oid) orelse return null;
        w.file_writer.interface.flush() catch |err| return w.failure(err);
        var buffer: [read_block_bytes]u8 = undefined;
        var file_reader = input.readerAt(io, w.file.?.borrow().*, &buffer, at);
        return w.readEntry(&file_reader.interface) catch |err| return switch (err) {
            error.ReadFailed => file_reader.err orelse error.ReadFailed,
            else => |e| e,
        };
    }

    /// The whole object whose entry `in` is at, `null` for a delta.
    fn readEntry(w: *Writer, in: *Io.Reader) ReadBackError!?Object {
        var byte = try headerByte(in);
        const t: object.Type = switch (@as(u3, @truncate(byte >> 4))) {
            1 => .commit,
            2 => .tree,
            3 => .blob,
            4 => .tag,
            else => return null,
        };
        var size: u64 = byte & 0x0f;
        var shift: u6 = 4;
        while (byte & 0x80 != 0) {
            byte = try headerByte(in);
            if (shift > 57) return error.TruncatedPack;
            size |= @as(u64, byte & 0x7f) << shift;
            shift += 7;
        }
        const len = try Pack.inflatedLen(size);
        const out = try w.gpa.alloc(u8, len +| Pack.decode_slack);
        errdefer w.gpa.free(out);
        var decoder: warp.Decompressor = .{};
        const n = decoder.inflateReader(in, out, .{}) catch |err| return switch (err) {
            error.ReadFailed => error.ReadFailed,
            error.Truncated, error.InvalidStream, error.ChecksumMismatch, error.DictionaryMismatch, error.OutputTooSmall => error.CorruptPackEntry,
        };
        if (n.out_len != len) return error.CorruptPackEntry;
        const held: Object = .{ .type = t, .bytes = try w.gpa.realloc(out, len) };
        return held;
    }

    fn headerByte(in: *Io.Reader) error{ ReadFailed, TruncatedPack }!u8 {
        return in.takeByte() catch |err| switch (err) {
            error.ReadFailed => error.ReadFailed,
            error.EndOfStream => error.TruncatedPack,
        };
    }

    /// What an entry holds, for `addDeflated`.
    pub const Payload = union(enum) {
        /// A whole object of this type.
        object: object.Type,
        /// A delta against the entry an earlier add returned this offset
        /// for.
        ofs_delta: u64,
        /// A delta against the object with this name.
        ref_delta: Oid,
    };

    fn addEntry(
        w: *Writer,
        oid: Oid,
        type_bits: u3,
        payload_len: u64,
        extra: []const u8,
        payload: []const u8,
    ) WriteError!u64 {
        const at = w.sink.count;
        try w.beginEntry(oid, type_bits, payload_len, extra);
        try w.deflater.deflate(&w.sink.writer, payload, w.options.compression);
        try w.sink.writer.flush();
        return w.endEntry(oid, at);
    }

    fn beginEntry(w: *Writer, oid: Oid, type_bits: u3, payload_len: u64, extra: []const u8) WriteError!void {
        if (w.expected) |expected| {
            if (w.entries.items.len >= expected) return error.ObjectCountMismatch;
        }
        if (w.seen.contains(oid)) return error.DuplicateObject;
        w.mark = null;
        w.sink.crc = .init;

        var head: [16]u8 = undefined;
        const head_len = encodeTypeAndSize(&head, type_bits, payload_len);
        try w.sink.emit(head[0..head_len]);
        if (extra.len != 0) try w.sink.emit(extra);
    }

    fn endEntry(w: *Writer, oid: Oid, at: u64) WriteError!u64 {
        try w.entries.append(w.gpa, .{ .oid = oid, .offset = at, .crc = w.sink.crc.final() });
        try w.seen.put(w.gpa, oid, at);
        return at;
    }

    /// Close the pack, write its index, and rename both into place.
    ///
    /// The name both files carry is the pack's own trailing checksum, which
    /// is what git names a pack after.
    pub fn finish(w: *Writer, io: Io) Self.WriteError!WriteReport {
        return w.finishBody(io) catch |err| w.failure(err);
    }

    fn finishBody(w: *Writer, io: Io) Self.WriteError!WriteReport {
        if (w.expected) |expected| {
            if (w.entries.items.len != expected) return error.ObjectCountMismatch;
        }
        if (w.entries.items.len > std.math.maxInt(u32)) return error.TooManyObjects;

        if (w.streaming) {
            const checksum = w.sink.hasher.final();
            try w.sink.out.writeAll(checksum.raw());
            w.finished = true;
            return .{
                .name = checksum,
                .objects = @intCast(w.entries.items.len),
                .pack_bytes = w.sink.count + w.kind.rawLen(),
                .index_bytes = 0,
                .deltas = w.deltas,
            };
        }
        const checksum = if (w.expected != null)
            w.sink.hasher.final()
        else
            try w.patchCountAndRehash(io);
        try w.sink.out.writeAll(checksum.raw());
        var token: ?retention.Token = if (w.options.keep) try retention.Token.open(w.gpa, io, w.dir.get(), checksum) else null;
        errdefer if (token) |*t| t.deinit(io);
        const pack_bytes = w.sink.count + w.kind.rawLen();
        try w.file_writer.interface.flush();
        try fs.syncFile(io, w.file.?.borrow().*, .{ .policy = w.options.fsync.sync(.pack) });
        w.file.?.deinit(io);
        w.finished = true;
        // A failure before the pack has its name takes it back, and its error
        // is the one to report. Once named it stays: the name is its bytes',
        // so another process may have written the same pack there and be
        // reading it by an index of its own. With no index it is not read,
        // and the next to write that pack replaces it.
        var named = false;
        errdefer if (!named) fs.removeLeftover(io, w.dir.get(), w.temp[0..w.temp_len]);

        var hex: [hash.max_hex_len]u8 = undefined;
        const text = checksum.hex(&hex);
        var pack_name_buf: [file_name_len]u8 = undefined;
        const pack_name = fileName(&pack_name_buf, w.options.prefix, text, ".pack");
        var idx_name_buf: [file_name_len]u8 = undefined;
        const idx_name = fileName(&idx_name_buf, w.options.prefix, text, ".idx");

        // The index goes to a temporary of its own, because the order the two
        // become visible in is not free to choose: a reader finds a pack by
        // its `.idx`, so an index that is there before its pack is a reader
        // opening a file that does not exist. Pack first, index second, which
        // is git's order too.
        var idx_temp_buf: [64]u8 = undefined;
        const idx_temp = fs.tempName(io, &idx_temp_buf, "tmp_idx_");
        const index_bytes = try w.writeIndex(io, checksum, idx_temp);
        // The write's error is the one to report; a temporary index left behind is what git gc prunes.
        errdefer fs.removeLeftover(io, w.dir.get(), idx_temp);
        var rev_temp_buf: [64]u8 = undefined;
        const rev_temp: ?[]const u8 = if (w.options.reverse_index) fs.tempName(io, &rev_temp_buf, "tmp_rev_") else null;
        if (rev_temp) |t| try rev_index.write(w.gpa, io, w.dir.get(), t, .{ .kind = w.kind, .entries = w.entries.items, .pack_checksum = checksum, .sync = w.options.fsync.sync(.pack_metadata) });
        // The write's error is the one to report; a temporary reverse index left behind is what git gc prunes.
        errdefer if (rev_temp) |t| fs.removeLeftover(io, w.dir.get(), t);
        var mtimes_temp_buf: [64]u8 = undefined;
        const mtimes_temp: ?[]const u8 = if (w.options.mtimes != null) fs.tempName(io, &mtimes_temp_buf, "tmp_mtimes_") else null;
        if (mtimes_temp) |t| try mtimes.write(io, w.dir.get(), t, .{ .kind = w.kind, .entries = w.entries.items, .times = w.options.mtimes.?, .pack_checksum = checksum, .sync = w.options.fsync.sync(.pack_metadata) });
        // The write's error is the one to report; a temporary left behind is what git gc prunes.
        errdefer if (mtimes_temp) |t| fs.removeLeftover(io, w.dir.get(), t);

        // read-only, as git leaves a pack and its indexes
        try fs.readOnlyObject(io, w.dir.get(), w.temp[0..w.temp_len], w.options.shared);
        try fs.readOnlyObject(io, w.dir.get(), idx_temp, w.options.shared);
        if (rev_temp) |t| try fs.readOnlyObject(io, w.dir.get(), t, w.options.shared);
        if (mtimes_temp) |t| try fs.readOnlyObject(io, w.dir.get(), t, w.options.shared);
        try fs.rename(io, w.dir.get(), w.temp[0..w.temp_len], pack_name);
        named = true;
        // The reverse index before the index, as git renames them.
        if (rev_temp) |t| {
            var rev_name_buf: [file_name_len]u8 = undefined;
            const rev_name = fileName(&rev_name_buf, w.options.prefix, text, ".rev");
            try fs.rename(io, w.dir.get(), t, rev_name);
        }
        // One already there under this name is of a cruft pack of the same
        // entries, which this pack no longer is: its times would let
        // objects go that were wanted again.
        var mtimes_name_buf: [file_name_len]u8 = undefined;
        const mtimes_name = fileName(&mtimes_name_buf, w.options.prefix, text, ".mtimes");
        if (mtimes_temp) |t| {
            try fs.rename(io, w.dir.get(), t, mtimes_name);
        } else w.dir.get().deleteFile(io, mtimes_name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        };
        try fs.rename(io, w.dir.get(), idx_temp, idx_name);
        try syncNames(io, w.dir.get(), w.options.fsync);

        return .{
            .keep = token,
            .name = checksum,
            .objects = @intCast(w.entries.items.len),
            .pack_bytes = pack_bytes,
            .index_bytes = index_bytes,
            .deltas = w.deltas,
        };
    }

    /// Put the real object count in the header and take the checksum again.
    ///
    /// The trailing checksum is over every byte before it, the header
    /// included, so a header that changes changes it. One sequential pass
    /// over the file is what that costs, and it is only paid by a caller who
    /// did not know the count when it began.
    fn patchCountAndRehash(w: *Writer, io: Io) WriteError!Oid {
        try w.file_writer.interface.flush();
        var header: [4]u8 = undefined;
        std.mem.writeInt(u32, &header, @intCast(w.entries.items.len), .big);
        _ = try w.file.?.borrow().*.writePositionalAll(io, &header, 8);

        var hasher: hash.Hasher = .init(w.kind);
        var at: u64 = 0;
        const buffer = w.file_buffer;
        while (at < w.sink.count) {
            const want: usize = @intCast(@min(buffer.len, w.sink.count - at));
            const n = try input.readAt(io, w.file.?.borrow().*, at, buffer[0..want]);
            if (n == 0) break;
            hasher.update(buffer[0..n]);
            at += n;
        }
        return hasher.final();
    }

    fn writeIndex(w: *Writer, io: Io, pack_checksum: Oid, idx_name: []const u8) WriteError!u64 {
        return writeIndexFile(w.gpa, io, w.dir.get(), idx_name, .{ .kind = w.kind, .entries = w.entries.items, .pack_checksum = pack_checksum, .sync = w.options.fsync.sync(.pack_metadata), .version = w.options.index_version });
    }
};

/// Make the names a pack and its indexes were just renamed to in `dir`
/// durable, when `fsync` syncs packs at all. A rename is the directory's
/// write: until the directory is synced, a power cut can keep a loose
/// object's removal, or a ref moved to the pack, and lose the pack's name.
pub fn syncNames(io: Io, dir: Io.Dir, fsync: fs.Fsync) fs.SyncError!void {
    if (fsync.sync(.pack) == .none) return;
    try fs.syncDir(io, dir);
}

/// Write the `.idx`, version 2, for a pack whose entries are `entries`, in
/// `dir` as `sub_path`: the magic, the fanout over the first byte of each
/// name, the names sorted, a CRC per entry, the offsets with the 64-bit
/// table for anything past two gigabytes, the pack's checksum and the
/// index's own. `entries` is sorted in place. Returns the index's size.
///
/// What goes in is exactly what `git index-pack` writes for the same pack,
/// byte for byte, which is why a received pack's index and a written one's
/// come from here.
pub const IndexWriteOptions = struct {
    kind: Kind,
    entries: []IndexEntry,
    pack_checksum: Oid,
    sync: fs.Sync = .none,
    /// `pack.indexVersion`: 1 writes git's version 1 (the fanout, then each
    /// offset beside its name) unless an offset is past two gigabytes, which
    /// only version 2 holds, as git's `need_large_offset` decides.
    version: u2 = 2,
};

pub fn writeIndexFile(
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    sub_path: []const u8,
    options: IndexWriteOptions,
) Self.WriteError!u64 {
    const entries = options.entries;
    const sync = options.sync;
    IndexEntry.sort(entries);
    // The names rise, each once: what `Index.parse` checks before anything
    // is looked up.
    if (entries.len > 1) for (1..entries.len) |i| aegis.assert.invariant(entries[i - 1].oid.order(entries[i].oid) == .lt, "entries[i - 1].oid.order(entries[i].oid) == .lt");

    const buffer = try gpa.alloc(u8, Writer.file_buffer_len);
    defer gpa.free(buffer);
    const file = try dir.createFile(io, sub_path, .{ .exclusive = false, .truncate = true });
    var failed = true;
    defer if (failed) {
        file.close(io);
        // The write's error is the one to report; a temporary left behind is what git gc prunes.
        fs.removeLeftover(io, dir, sub_path);
    };
    var fw = file.writer(io, buffer);
    // The file's own error, not the interface's WriteFailed.
    const written = writeIndexBody(gpa, &fw.interface, options, entries) catch |err| switch (err) {
        error.WriteFailed => return fw.err orelse error.WriteFailed,
        error.OutOfMemory => |e| return e,
    };
    try fs.syncFile(io, file, .{ .policy = sync });
    file.close(io);
    failed = false;
    return written;
}

/// The index's bytes through `out`, flushed: header, fanout, names, CRCs,
/// offsets, large offsets, two checksums. Returns how many.
fn writeIndexBody(gpa: Allocator, out: *Io.Writer, options: IndexWriteOptions, entries: []WrittenEntry) (Allocator.Error || Io.Writer.Error)!u64 {
    const kind = options.kind;
    const pack_checksum = options.pack_checksum;
    const raw_len = kind.rawLen();
    var hasher: hash.Hasher = .init(kind);
    var written: u64 = 0;

    const Emit = struct {
        fn go(to: *Io.Writer, h: *hash.Hasher, total: *u64, bytes: []const u8) Io.Writer.Error!void {
            h.update(bytes);
            total.* += bytes.len;
            try to.writeAll(bytes);
        }
    };

    var largest: u64 = 0;
    for (entries) |e| largest = @max(largest, e.offset);
    const version: u32 = if (options.version >= 2 or largest > std.math.maxInt(u31)) 2 else 1;
    if (version == 2) {
        var head: [8]u8 = undefined;
        @memcpy(head[0..4], idx_magic);
        std.mem.writeInt(u32, head[4..8], 2, .big);
        try Emit.go(out, &hasher, &written, &head);
    }

    // The fanout: for each first byte, how many names are at or below it.
    var fanout: [256]u32 = @splat(0);
    for (entries) |e| fanout[e.oid.raw()[0]] += 1;
    var running: u32 = 0;
    for (&fanout) |*slot| {
        running += slot.*;
        slot.* = running;
    }
    aegis.assert.invariant(running == entries.len, "the fanout's last row counts every entry");
    for (fanout) |value| {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, value, .big);
        try Emit.go(out, &hasher, &written, &bytes);
    }

    if (version == 1) {
        for (entries) |e| {
            var bytes: [4]u8 = undefined;
            // Version 1 is written only where every offset is below 2^31
            // (`largest`, above): its low 32 bits are all of it.
            std.mem.writeInt(u32, &bytes, @truncate(e.offset), .big);
            try Emit.go(out, &hasher, &written, &bytes);
            try Emit.go(out, &hasher, &written, e.oid.raw()[0..raw_len]);
        }
    } else {
        for (entries) |e| try Emit.go(out, &hasher, &written, e.oid.raw()[0..raw_len]);
        for (entries) |e| {
            var bytes: [4]u8 = undefined;
            std.mem.writeInt(u32, &bytes, e.crc, .big);
            try Emit.go(out, &hasher, &written, &bytes);
        }
    }

    // Anything past two gigabytes goes in the 64-bit table, and its row
    // in the 32-bit table is that row's position with the high bit set.
    var large: std.ArrayList(u64) = .empty;
    defer large.deinit(gpa);
    if (version == 2) for (entries) |e| {
        var bytes: [4]u8 = undefined;
        if (std.math.cast(u31, e.offset)) |small| {
            std.mem.writeInt(u32, &bytes, small, .big);
        } else {
            std.mem.writeInt(u32, &bytes, 0x8000_0000 | @as(u32, @intCast(large.items.len)), .big);
            try large.append(gpa, e.offset);
        }
        try Emit.go(out, &hasher, &written, &bytes);
    };
    for (large.items) |value| {
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, value, .big);
        try Emit.go(out, &hasher, &written, &bytes);
    }

    try Emit.go(out, &hasher, &written, pack_checksum.raw()[0..raw_len]);
    const own = hasher.final();
    written += raw_len;
    // The layout `Index.parse` reads back: header, fanout, names, CRCs,
    // offsets, large offsets, two checksums.
    aegis.assert.invariant(written == if (version == 1) 1024 + entries.len * (raw_len + 4) + 2 * raw_len else 8 + 1024 + entries.len * (raw_len + 8) + large.items.len * 8 + 2 * raw_len, "the index is the length its layout gives");
    try out.writeAll(own.raw()[0..raw_len]);
    try out.flush();
    return written;
}

test "a writer refuses a prefix longer than its file names hold, and names files with the longest" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try expect.failure(error.PrefixTooLong, Writer.open(gpa, io, tmp.dir, .{ .kind = .sha1, .object_count = 0 }, .{ .prefix = &@as([WriteOptions.max_prefix + 1]u8, @splat('a')) }));
    var buf: [file_name_len]u8 = undefined;
    const longest: [WriteOptions.max_prefix]u8 = @splat('p');
    const hex: [hash.max_hex_len]u8 = @splat('f');
    try std.testing.expectEqualStrings(&longest ++ "-" ++ &hex ++ ".mtimes", fileName(&buf, &longest, &hex, ".mtimes"));
}

test "a written pack and its index read back, entry kind for entry kind" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const blob_bytes = "a blob with some length to it, so the delta has something to copy\n";
    const tree_bytes = "100644 a\x00" ++ (&@as([20]u8, @splat(0x01)));
    const commit_bytes = "tree " ++ (&@as([40]u8, @splat('0'))) ++ "\nsome header lines\n\nmessage\n";

    const blob_oid = hash.Hasher.nameObject(.sha1, .{}, "blob", blob_bytes).oid;
    const tree_oid = hash.Hasher.nameObject(.sha1, .{}, "tree", tree_bytes).oid;
    const commit_oid = hash.Hasher.nameObject(.sha1, .{}, "commit", commit_bytes).oid;
    // Two objects that really are the blob with something on the end, so
    // that the names in the index are the names their content gives them and
    // `verify` has something to check.
    const ofs_target = blob_bytes ++ "one\n";
    const ref_target = blob_bytes ++ "two\n";
    const ofs_oid = hash.Hasher.nameObject(.sha1, .{}, "blob", ofs_target).oid;
    const ref_oid = hash.Hasher.nameObject(.sha1, .{}, "blob", ref_target).oid;

    const ofs_delta_bytes = try copyThenInsert(gpa, blob_bytes.len, "one\n");
    defer gpa.free(ofs_delta_bytes);
    const ref_delta_bytes = try copyThenInsert(gpa, blob_bytes.len, "two\n");
    defer gpa.free(ref_delta_bytes);

    var w = try Writer.open(gpa, io, tmp.dir, .{ .kind = .sha1, .object_count = 5 }, .{});
    defer w.deinit(io);
    const blob_at = try w.add(blob_oid, .blob, blob_bytes);
    _ = try w.add(tree_oid, .tree, tree_bytes);
    _ = try w.add(commit_oid, .commit, commit_bytes);
    _ = try w.addOfsDelta(ofs_oid, blob_at, ofs_delta_bytes);
    _ = try w.addRefDelta(ref_oid, blob_oid, ref_delta_bytes);
    const report = try w.finish(io);

    try expect.equal(@as(u32, 5), report.objects);
    try expect.equal(@as(u32, 2), report.deltas);

    var hex: [hash.max_hex_len]u8 = undefined;
    var base_buf: [64]u8 = undefined;
    const base = try std.mem.print(&base_buf, "pack-{s}", .{report.name.hex(&hex)});

    var p = try Pack.open(gpa, io, tmp.dir, .{ .base = base, .kind = .sha1 }, .{});
    defer p.deinit(io);
    try expect.equal(@as(u32, 5), p.index.count);
    try expect.equal(@as(u32, 5), p.count);
    try std.testing.expect(p.index.pack_checksum.eql(report.name));

    // Every name the index carries resolves, and every object comes back as
    // what went in.
    const wanted: []const struct { oid: Oid, t: object.Type, bytes: []const u8 } = &.{
        .{ .oid = blob_oid, .t = .blob, .bytes = blob_bytes },
        .{ .oid = tree_oid, .t = .tree, .bytes = tree_bytes },
        .{ .oid = commit_oid, .t = .commit, .bytes = commit_bytes },
        .{ .oid = ofs_oid, .t = .blob, .bytes = ofs_target },
        .{ .oid = ref_oid, .t = .blob, .bytes = ref_target },
    };
    for (wanted) |want| {
        const found = (try p.index.find(want.oid)).?;
        const got = try p.readAt(io, found.offset, .{});
        defer gpa.free(got.bytes);
        try expect.equal(want.t, got.type);
        try expect.equalSlices(u8, want.bytes, got.bytes);
    }

    // And the pack checks out against its own trailer and every CRC.
    try p.verifyChecksum(io);
    const checked = try p.verify(io, .{});
    try expect.equal(@as(u32, 5), checked.objects);
}

test "fuzz: a pack this writes is a pack this reads" {
    try shakedown.check(std.testing.allocator, {}, fuzzWriter, .{});
}

fn fuzzWriter(_: void, case: *shakedown.Case) anyerror!void {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const count = shakedown.gen.intRange(case.source, u8, 1, 7);
    var bodies: [7][]u8 = undefined;
    var names: [7]Oid = undefined;
    var kinds: [7]object.Type = undefined;
    var written: usize = 0;
    defer for (bodies[0..written]) |b| gpa.free(b);

    var w = try Writer.open(gpa, io, tmp.dir, .{ .kind = .sha1 }, .{});
    defer w.deinit(io);
    // The body the newest entry holds: what an offset delta against that
    // entry is a delta from. Not the body generated before this one, which
    // may have gone unwritten -- a duplicate, or one refused below.
    var newest: ?usize = null;

    for (0..count) |i| {
        var scratch: [256]u8 = undefined;
        const body = scratch[0..shakedown.gen.intRange(case.source, usize, 0, scratch.len)];
        case.source.bytes(body);
        kinds[i] = switch (shakedown.gen.intRange(case.source, u8, 0, 3)) {
            0 => .blob,
            1 => .tree,
            2 => .commit,
            else => .tag,
        };
        bodies[i] = try gpa.dupe(u8, body);
        written += 1;
        names[i] = hash.Hasher.nameObject(.sha1, .{}, kinds[i].name(), bodies[i]).oid;
        if (w.holds(names[i])) continue;

        // Sometimes a delta against the entry before it, which is the other
        // way an object can be in a pack.
        if (newest != null and shakedown.gen.intRange(case.source, u8, 0, 1) == 0) {
            const base = bodies[newest.?];
            const encoded = (try delta.encode(gpa, base, bodies[i], .{})) orelse continue;
            defer gpa.free(encoded);
            const base_offset = w.entries.items[w.count() - 1].offset;
            if (kinds[i] != kinds[newest.?]) continue;
            _ = try w.addOfsDelta(names[i], base_offset, encoded);
            newest = i;
            continue;
        }
        _ = try w.add(names[i], kinds[i], bodies[i]);
        newest = i;
    }

    const report = try w.finish(io);
    var hex: [hash.max_hex_len]u8 = undefined;
    var base_buf: [64]u8 = undefined;
    const base = try std.mem.print(&base_buf, "pack-{s}", .{report.name.hex(&hex)});
    var p = try Pack.open(gpa, io, tmp.dir, .{ .base = base, .kind = .sha1 }, .{});
    defer p.deinit(io);
    // Rehashes every object against the name the index gives it, deltas
    // resolved, and checks every CRC and the trailer.
    const checked = try p.verify(io, .{});
    if (checked.objects != report.objects) return error.PackDidNotRoundTrip;
}

test "a pack written to a stream is byte for byte the pack written to a file" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const base_bytes = "a base with enough in it for a delta to copy from\n";
    const target = base_bytes ++ "and a line more\n";
    const base_oid = hash.Hasher.object(.sha1, "blob", base_bytes);
    const target_oid = hash.Hasher.object(.sha1, "blob", target);
    const patch = try copyThenInsert(gpa, base_bytes.len, "and a line more\n");
    defer gpa.free(patch);

    var file_writer = try Writer.open(gpa, io, tmp.dir, .{ .kind = .sha1, .object_count = 2 }, .{});
    defer file_writer.deinit(io);
    const at = try file_writer.add(base_oid, .blob, base_bytes);
    _ = try file_writer.addOfsDelta(target_oid, at, patch);
    const written = try file_writer.finish(io);

    var stream: Io.Writer.Allocating = .init(gpa);
    defer stream.deinit();
    var stream_writer = try Writer.openStream(gpa, &stream.writer, .{ .kind = .sha1, .object_count = 2 }, .{});
    defer stream_writer.deinit(io);
    const stream_at = try stream_writer.add(base_oid, .blob, base_bytes);
    _ = try stream_writer.addOfsDelta(target_oid, stream_at, patch);
    const streamed = try stream_writer.finish(io);

    try std.testing.expect(written.name.eql(streamed.name));
    var hex: [hash.max_hex_len]u8 = undefined;
    var name_buf: [64]u8 = undefined;
    const pack_name = try std.mem.print(&name_buf, "pack-{s}.pack", .{written.name.hex(&hex)});
    const on_disk = try tmp.dir.readFileAlloc(io, pack_name, gpa, .unlimited);
    defer gpa.free(on_disk);
    try expect.equalSlices(u8, on_disk, stream.written());
}

test "a pack with no objects is still a pack, under either name format" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    for ([_]Kind{ .sha1, .sha256 }) |kind| {
        var w = try Writer.open(gpa, io, tmp.dir, .{ .kind = kind, .object_count = 0 }, .{});
        defer w.deinit(io);
        const report = try w.finish(io);
        try expect.equal(@as(u32, 0), report.objects);
        try expect.equal(@as(u64, 12 + kind.rawLen()), report.pack_bytes);

        var hex: [hash.max_hex_len]u8 = undefined;
        var base_buf: [hash.max_hex_len + 8]u8 = undefined;
        var p = try Pack.open(gpa, io, tmp.dir, .{ .base = try std.mem.print(&base_buf, "pack-{s}", .{report.name.hex(&hex)}), .kind = kind }, .{});
        defer p.deinit(io);
        try expect.equal(@as(u32, 0), p.index.count);
    }
}

test "a writer that is given the wrong count refuses rather than lying in the header" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var w = try Writer.open(gpa, io, tmp.dir, .{ .kind = .sha1, .object_count = 1 }, .{});
    defer w.deinit(io);
    try expect.failure(error.ObjectCountMismatch, w.finish(io));
    _ = try w.add(testName(1), .blob, "x");
    try expect.failure(error.ObjectCountMismatch, w.add(testName(2), .blob, "y"));

    // An offset delta may only point backwards.
    var w2 = try Writer.open(gpa, io, tmp.dir, .{ .kind = .sha1, .object_count = 1 }, .{});
    defer w2.deinit(io);
    const identity = try identityDelta(gpa, 1);
    defer gpa.free(identity);
    try expect.failure(error.DeltaBaseNotWritten, w2.addOfsDelta(testName(3), 1 << 20, identity));
}

test "a pack being written gives back what was added whole, and finishes as the pack nothing was read from" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const large = try gpa.alloc(u8, 200_000);
    defer gpa.free(large);
    var prng: std.Random.DefaultPrng = .init(7);
    prng.random().bytes(large);
    const added = [_]struct { t: object.Type, bytes: []const u8 }{
        .{ .t = .blob, .bytes = "" },
        .{ .t = .tree, .bytes = "a tree's bytes" },
        .{ .t = .blob, .bytes = large },
        .{ .t = .commit, .bytes = "a commit's bytes, past the four bits the first byte holds" },
        .{ .t = .tag, .bytes = "a tag" },
    };
    var names: [2]Oid = undefined;
    for (&names, [_]bool{ false, true }) |*name, reads| {
        var w = try Writer.open(gpa, io, tmp.dir, .{ .kind = .sha1 }, .{});
        defer w.deinit(io);
        var oids: [added.len]Oid = undefined;
        for (added, &oids, 0..) |entry, *oid, i| {
            oid.* = hash.Hasher.object(.sha1, entry.t.name(), entry.bytes);
            _ = try w.add(oid.*, entry.t, entry.bytes);
            if (!reads) continue;
            // Every object so far, the one just added among them.
            for (added[0 .. i + 1], oids[0 .. i + 1]) |want, held| {
                const got = (try w.read(io, held)).?;
                defer gpa.free(got.bytes);
                try expect.equal(want.t, got.type);
                try expect.equalSlices(u8, want.bytes, got.bytes);
            }
        }
        const other = hash.Hasher.object(.sha1, "blob", "no such object");
        _ = try w.addRefDelta(other, oids[1], "a delta");
        if (reads) {
            try std.testing.expect(try w.read(io, other) == null);
            try std.testing.expect(try w.read(io, .zero(.sha1)) == null);
        }
        const report = try w.finish(io);
        name.* = report.name;
    }
    try std.testing.expect(names[0].eql(names[1]));
}

test "an aborted pack leaves the directory as it was" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    {
        var w = try Writer.open(gpa, io, tmp.dir, .{ .kind = .sha1, .object_count = 2 }, .{});
        defer w.deinit(io);
        _ = try w.add(testName(7), .blob, "abandoned");
    }
    var it = tmp.dir.iterate();
    try std.testing.expect((try it.next(io)) == null);
}

test "a pack that cannot be finished leaves nothing temporary, whichever file fails, and one already named is never taken away" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var times: Oid.Map(u32) = .empty;
    defer times.deinit(gpa);
    const options: WriteOptions = .{ .reverse_index = true, .mtimes = &times };
    // A file that cannot be made, and one that cannot be given its name,
    // with how many files have theirs by then.
    const Failing = union(enum) { create: []const u8, rename: []const u8 };
    const cases = [_]struct { fail: Failing, named: usize }{
        .{ .fail = .{ .create = "tmp_idx_" }, .named = 0 },
        .{ .fail = .{ .create = "tmp_rev_" }, .named = 0 },
        .{ .fail = .{ .create = "tmp_mtimes_" }, .named = 0 },
        .{ .fail = .{ .rename = ".pack" }, .named = 0 },
        .{ .fail = .{ .rename = ".rev" }, .named = 1 },
        .{ .fail = .{ .rename = ".mtimes" }, .named = 2 },
        .{ .fail = .{ .rename = ".idx" }, .named = 3 },
    };
    for ([_]bool{ false, true }) |there| for (cases) |case| {
        const fail = case.fail;
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        // The same pack, whole, where it was written before.
        if (there) {
            var w = try Writer.open(gpa, io, tmp.dir, .{ .kind = .sha1, .object_count = 1 }, options);
            defer w.deinit(io);
            _ = try w.add(testName(7), .blob, "kept");
            _ = try w.finish(io);
        }
        const creates = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirCreateFile, .n = 1, .path = .{ .prefix = switch (fail) {
            .create => |prefix| prefix,
            .rename => "none",
        } } } }, .fault = .{ .fail = error.NoSpaceLeft }, .times = 0 }};
        const renames = [_]airlock_testing.Plan.Entry{.{ .at = .{ .nth = .{ .n = 1, .path = .{ .suffix = switch (fail) {
            .create => "none",
            .rename => |suffix| suffix,
        } } } }, .fault = .{ .code = airlock_testing.io_error }, .times = 0 }};
        const faults = try shakedown.FaultIo.init(gpa, io, .{ .track_paths = false, .plan = &creates });
        defer faults.deinit();
        const seam = try airlock_testing.Seam.over(gpa, faults, .{ .plan = &renames });
        defer seam.destroy();
        const failed_io = seam.io();
        {
            var w = try Writer.open(gpa, failed_io, tmp.dir, .{ .kind = .sha1, .object_count = 1 }, options);
            defer w.deinit(failed_io);
            _ = try w.add(testName(7), .blob, "kept");
            if (w.finish(failed_io)) |_| return error.TestUnexpectedResult else |_| {}
        }
        var files: usize = 0;
        var it = tmp.dir.iterate();
        while (try it.next(io)) |entry| {
            try std.testing.expect(std.mem.startsWith(u8, entry.name, "pack-"));
            files += 1;
        }
        try expect.equal(if (there) @as(usize, 4) else case.named, files);
        // Written again, it is whole.
        var w = try Writer.open(gpa, io, tmp.dir, .{ .kind = .sha1, .object_count = 1 }, options);
        defer w.deinit(io);
        const at = try w.add(testName(7), .blob, "kept");
        const report = try w.finish(io);
        var hex: [hash.max_hex_len]u8 = undefined;
        var base: [80]u8 = undefined;
        var p = try Pack.open(gpa, io, tmp.dir, .{ .base = try std.mem.print(&base, "pack-{s}", .{report.name.hex(&hex)}), .kind = .sha1 }, .{});
        defer p.deinit(io);
        const read = try p.readAt(io, at, .{});
        defer gpa.free(read.bytes);
        try std.testing.expectEqualStrings("kept", read.bytes);
    };
}

/// A delta that copies the whole base and then inserts `suffix`, by hand:
/// the two sizes, one copy command with a one-byte offset and a one-byte
/// size, and one insert command. Good for a base under 256 bytes and a
/// suffix under 128, which is what these tests use.
fn copyThenInsert(gpa: Allocator, base_len: usize, suffix: []const u8) ![]u8 {
    aegis.assert.invariant(base_len < 256, "a one-byte copy covers the base");
    aegis.assert.invariant(suffix.len < 128, "a one-byte insert holds the suffix");
    aegis.assert.invariant(suffix.len > 0, "an insert carries at least one byte");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, @intCast(base_len));
    const target_len = base_len + suffix.len;
    var value = target_len;
    while (true) {
        var byte: u8 = @truncate(value & 0x7f);
        value >>= 7;
        if (value != 0) byte |= 0x80;
        try out.append(gpa, byte);
        if (value == 0) break;
    }
    // Copy: the command byte says which offset and size bytes follow.
    try out.append(gpa, 0x80 | 0x01 | 0x10);
    try out.append(gpa, 0);
    try out.append(gpa, @intCast(base_len));
    // Insert: the command byte is the length.
    try out.append(gpa, @intCast(suffix.len));
    try out.appendSlice(gpa, suffix);
    return out.toOwnedSlice(gpa);
}

/// The type-and-size byte string a pack entry begins with: three type bits
/// and four size bits in the first byte, then seven size bits per byte after
/// it. Returns how many bytes it took.
fn typeBits(t: object.Type) u3 {
    return switch (t) {
        .commit => 1,
        .tree => 2,
        .blob => 3,
        .tag => 4,
    };
}

fn encodeTypeAndSize(buf: []u8, type_bits: u3, size: u64) usize {
    var value = size;
    var i: usize = 0;
    var first: u8 = (@as(u8, type_bits) << 4) | @as(u8, @truncate(value & 0x0f));
    value >>= 4;
    if (value != 0) first |= 0x80;
    buf[i] = first;
    i += 1;
    while (value != 0) {
        var byte: u8 = @truncate(value & 0x7f);
        value >>= 7;
        if (value != 0) byte |= 0x80;
        buf[i] = byte;
        i += 1;
    }
    return i;
}

/// The biased offset varint an offset delta carries, which is a different
/// encoding from the size varint a few bytes earlier in the same entry.
fn encodeBackOffset(buf: []u8, back: u64) []const u8 {
    var pos: usize = buf.len - 1;
    var value = back;
    buf[pos] = @intCast(value & 0x7f);
    while (value >> 7 != 0) {
        value >>= 7;
        value -= 1;
        pos -= 1;
        buf[pos] = 0x80 | @as(u8, @intCast(value & 0x7f));
    }
    return buf[pos..];
}

/// A pack of one small object, one whose compressed body runs across
/// several read blocks, and one large enough to stream, for the failure
/// tests below.
const FailurePack = struct {
    tmp: testtmp.Owned,
    name_buf: [64]u8 = undefined,
    name_buf2: [80]u8 = undefined,
    name_len: usize = 0,
    small: u64 = 0,
    spanning: u64 = 0,
    large: u64 = 0,

    fn init(gpa: Allocator, io: Io) !FailurePack {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        const noise = try gpa.alloc(u8, 200_000);
        defer gpa.free(noise);
        var prng: std.Random.DefaultPrng = .init(0xfa11);
        prng.random().bytes(noise);
        var w = try Writer.open(gpa, io, tmp.dir, .{ .kind = .sha1, .object_count = 3 }, .{});
        defer w.deinit(io);
        const small = try w.add(try Oid.parse(.sha1, &@as([40]u8, @splat('1'))), .blob, "small");
        const spanning = try w.add(try Oid.parse(.sha1, &@as([40]u8, @splat('2'))), .blob, noise[0 .. 3 * read_block_bytes]);
        const large = try w.add(try Oid.parse(.sha1, &@as([40]u8, @splat('3'))), .blob, noise);
        const report = try w.finish(io);
        var hex: [hash.max_hex_len]u8 = undefined;
        var f: FailurePack = .{ .tmp = .init(tmp), .small = small, .spanning = spanning, .large = large };
        f.name_len = (try std.mem.print(&f.name_buf, "pack-{s}", .{report.name.hex(&hex)})).len;
        return f;
    }

    fn dir(f: *FailurePack) Io.Dir {
        return f.tmp.borrow().dir;
    }

    fn name(f: *const FailurePack) []const u8 {
        return f.name_buf[0..f.name_len];
    }
};

test "pack inflates preserve I/O and cancellation resource failures" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var fixture = try FailurePack.init(gpa, io);
    defer fixture.tmp.deinit();
    const faults = try shakedown.FaultIo.init(gpa, io, .{});
    defer faults.deinit();
    const failing_io = faults.io();
    for ([_]Io.File.ReadPositionalError{ error.InputOutput, error.Canceled }) |failure| {
        const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .fileReadPositional, .n = 1 } }, .fault = .{ .fail = failure }, .times = 0 }};
        try faults.setPlan(&plan);
        var p = try Pack.open(gpa, io, fixture.dir(), .{ .base = fixture.name(), .kind = .sha1 }, .{});
        defer p.deinit(io);
        // The header's block is read; the rest of the body, through the
        // blocks or streamed, fails.
        const spanning = try p.entryHeaderAt(io, fixture.spanning);
        try expect.failure(failure, p.inflateAt(failing_io, spanning.data_at, spanning.size));
        const large = try p.entryHeaderAt(io, fixture.large);
        try expect.failure(failure, p.inflateAt(failing_io, large.data_at, large.size));
        // And with nothing read yet, the first block fails.
        var fresh = try Pack.open(gpa, io, fixture.dir(), .{ .base = fixture.name(), .kind = .sha1 }, .{});
        defer fresh.deinit(io);
        try expect.failure(failure, fresh.inflateAt(failing_io, spanning.data_at, spanning.size));
        try expect.failure(failure, fresh.inflateHead(failing_io, spanning.data_at, spanning.size));
        // The failed blocks were not kept: the same reads succeed after.
        const got = try fresh.readAt(io, fixture.spanning, .{});
        gpa.free(got.bytes);
    }
}

test "the block reader serves every std reader call across block boundaries" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var fixture = try FailurePack.init(gpa, io);
    defer fixture.tmp.deinit();
    var p = try Pack.open(gpa, io, fixture.dir(), .{ .base = fixture.name(), .kind = .sha1 }, .{ .read_cache_bytes = 2 * read_block_bytes });
    defer p.deinit(io);
    const file = try fixture.dir().readFileAlloc(io, try std.mem.print(&fixture.name_buf2, "{s}.pack", .{fixture.name()}), gpa, .limited(1 << 20));
    defer gpa.free(file);

    // Starting a few bytes before each of the first boundaries, every kind
    // of call a decoder makes returns the file's own bytes, with two slots
    // so that the reader moves between them and back into the first.
    for (1..5) |boundary| {
        const at = boundary * read_block_bytes - 3;
        const r = try p.blockReaderAt(io, at);
        try expect.equal(std.mem.readInt(u32, file[at..][0..4], .big), try r.takeInt(u32, .big));
        try expect.equalSlices(u8, file[at + 4 ..][0..16], try r.peek(16));
        r.toss(5);
        // Giving bytes back, as the decoder does with the bits it loaded.
        r.seek -= 2;
        var run: [3 * read_block_bytes]u8 = undefined;
        try r.readSliceAll(&run);
        try expect.equalSlices(u8, file[at + 7 ..][0..run.len], &run);
        try r.discardAll(100);
        try expect.equal(file[at + 7 + run.len + 100], try r.takeByte());
    }
    // And through the end of the file to the end of the stream.
    const tail = file.len - 10;
    const r = try p.blockReaderAt(io, tail);
    var rest: [10]u8 = undefined;
    try r.readSliceAll(&rest);
    try expect.equalSlices(u8, file[tail..], &rest);
    try expect.failure(error.EndOfStream, r.takeByte());
}

test "pack inflate distinguishes policy resource failures from malformed lengths" {
    var p: Pack = undefined;
    try expect.failure(error.StreamTooLong, p.inflateAt(std.testing.io, 0, delta.max_result_bytes + 1));
}

test "pack header reads preserve I/O and cancellation resource failures" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var fixture = try FailurePack.init(gpa, io);
    defer fixture.tmp.deinit();
    const faults = try shakedown.FaultIo.init(gpa, io, .{});
    defer faults.deinit();
    const failing_io = faults.io();
    for ([_]Io.File.ReadPositionalError{ error.AccessDenied, error.InputOutput, error.Canceled }) |failure| {
        const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .fileReadPositional, .n = 1 } }, .fault = .{ .fail = failure }, .times = 0 }};
        try faults.setPlan(&plan);
        var p = try Pack.open(gpa, io, fixture.dir(), .{ .base = fixture.name(), .kind = .sha1 }, .{});
        defer p.deinit(io);
        try expect.failure(failure, p.entryHeaderAt(failing_io, fixture.small));
        try expect.failure(failure, p.headerAt(failing_io, fixture.small));
        try expect.failure(failure, p.readAt(failing_io, fixture.large, .{}));
    }
}

test "a refused on-disk pack index releases its bytes once" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.idx", .data = "x" });
    try expect.failure(error.TruncatedIndex, Index.open(gpa, io, tmp.dir, "bad.idx", .{ .kind = .sha1, .max_bytes = 1024 }));
}

test "a pass whose delta-base cache holds more reads no more of the pack" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // The reads counted, and their bytes from the trace.
    const faults = try shakedown.FaultIo.init(gpa, io, .{ .trace = .all });
    defer faults.deinit();
    const counted = faults.io();

    var prng: std.Random.DefaultPrng = .init(0x7ac4e);
    const random = prng.random();
    for (0..200) |round| {
        // Whole objects of every size, the largest past the read blocks,
        // and offset deltas onto earlier entries, some of them deltas.
        var builder = try TestPack.init(gpa);
        defer builder.deinit();
        var contents: std.ArrayList([]u8) = .empty;
        defer {
            for (contents.items) |bytes| gpa.free(bytes);
            contents.deinit(gpa);
        }
        var offsets: std.ArrayList(u64) = .empty;
        defer offsets.deinit(gpa);
        const count = 8 + random.uintLessThan(usize, 40);
        for (0..count) |i| {
            const name = testName(@intCast(round * 1000 + i));
            if (i == 0 or random.uintLessThan(u8, 3) != 0) {
                const size = switch (random.uintLessThan(u8, 40)) {
                    0 => random.intRangeAtMost(usize, 64 * 1024, 160 * 1024),
                    1, 2 => random.intRangeAtMost(usize, 8 * 1024, 40 * 1024),
                    else => random.intRangeAtMost(usize, 1, 1500),
                };
                const bytes = try gpa.alloc(u8, size);
                errdefer gpa.free(bytes);
                for (bytes) |*b| b.* = 'a' + random.uintLessThan(u8, 6);
                try offsets.append(gpa, try builder.addObject(name, bytes));
                try contents.append(gpa, bytes);
            } else {
                const base = random.uintLessThan(usize, contents.items.len);
                const source = contents.items[base];
                var target: std.ArrayList(u8) = .empty;
                defer target.deinit(gpa);
                const cut = random.uintAtMost(usize, source.len);
                try target.appendSlice(gpa, source[0..cut]);
                for (0..random.uintLessThan(usize, 200)) |_| try target.append(gpa, 'a' + random.uintLessThan(u8, 26));
                try target.appendSlice(gpa, source[cut..]);
                const patch = (try delta.encode(gpa, source, target.items, .{})).?;
                defer gpa.free(patch);
                const back = builder.body.items.len - offsets.items[base];
                try offsets.append(gpa, try builder.addOfsDelta(name, back, patch));
                try contents.append(gpa, try target.toOwnedSlice(gpa));
            }
        }
        var base_buf: [32]u8 = undefined;
        const base_name = try std.mem.print(&base_buf, "random{d}", .{round});
        try builder.write(io, tmp.dir, base_name);

        // Any cache size, down to the single block.
        const cache_bytes: usize = switch (random.uintLessThan(u8, 5)) {
            0 => 0,
            1 => read_block_bytes,
            2 => 3 * read_block_bytes,
            3 => default_read_cache_bytes,
            else => 1 << 20,
        };
        var p = try Pack.open(gpa, counted, tmp.dir, .{ .base = base_name, .kind = .sha1 }, .{ .read_cache_bytes = cache_bytes });
        defer p.deinit(io);
        const order = try gpa.alloc(usize, offsets.items.len);
        defer gpa.free(order);
        for (order, 0..) |*slot, i| slot.* = i;
        random.shuffle(usize, order);

        // Two passes in one order through a cache that never evicts: the
        // second holds every base the first held at each step, and more.
        var cache = try Cache.init(gpa, 1 << 30);
        defer cache.deinit();
        var passes: [2]struct { calls: u64, bytes: u64 } = undefined;
        for (&passes) |*pass| {
            faults.reset();
            for (order) |k| {
                const got = try p.readAt(counted, offsets.items[k], .{ .cache = &cache });
                defer gpa.free(got.bytes);
                try expect.equalSlices(u8, contents.items[k], got.bytes);
            }
            pass.* = .{ .calls = faults.count(.fileReadPositional), .bytes = io_mod.moved(faults, .fileReadPositional) };
        }
        try std.testing.expect(passes[0].calls != 0 and passes[0].bytes != 0);
        if (passes[1].calls > passes[0].calls or passes[1].bytes > passes[0].bytes) {
            std.debug.print("pack {d}, {d}-byte cache: cold {d} reads, {d} bytes; warm {d} reads, {d} bytes\n", .{ round, cache_bytes, passes[0].calls, passes[0].bytes, passes[1].calls, passes[1].bytes });
            return error.TestUnexpectedResult;
        }
    }
}

/// The bytes a test's allocations hold at once.
const LiveAllocator = struct {
    child: Allocator,
    live: usize = 0,
    fn allocator(l: *LiveAllocator) Allocator {
        return .{ .ptr = l, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const l: *LiveAllocator = @ptrCast(@alignCast(ctx)); // std.mem.Allocator erases its context; ctx is the LiveAllocator `allocator` handed out
        const p = l.child.rawAlloc(len, alignment, ret) orelse return null;
        l.live += len;
        return p;
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) bool {
        const l: *LiveAllocator = @ptrCast(@alignCast(ctx)); // std.mem.Allocator erases its context; ctx is the LiveAllocator `allocator` handed out
        if (!l.child.rawResize(memory, alignment, new_len, ret)) return false;
        l.live = l.live - memory.len + new_len;
        return true;
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) ?[*]u8 {
        const l: *LiveAllocator = @ptrCast(@alignCast(ctx)); // std.mem.Allocator erases its context; ctx is the LiveAllocator `allocator` handed out
        const p = l.child.rawRemap(memory, alignment, new_len, ret) orelse return null;
        l.live = l.live - memory.len + new_len;
        return p;
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const l: *LiveAllocator = @ptrCast(@alignCast(ctx)); // std.mem.Allocator erases its context; ctx is the LiveAllocator `allocator` handed out
        l.child.rawFree(memory, alignment, ret);
        l.live -= memory.len;
    }
};

test "a whole object is inflated once for the deltas on it, where the delta-base cache has room" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var prng: std.Random.DefaultPrng = .init(0xba5e);
    const random = prng.random();
    const base = try gpa.alloc(u8, 200 * 1024);
    defer gpa.free(base);
    random.bytes(base);

    var builder = try TestPack.init(gpa);
    defer builder.deinit();
    const base_at = try builder.addObject(testName(0), base);
    var targets: [16][2001]u8 = undefined;
    var offsets: [16]u64 = undefined;
    for (&targets, &offsets, 1..) |*target, *at, i| {
        @memcpy(target[0..2000], base[0..2000]);
        target[2000] = @intCast(i);
        const patch = (try delta.encode(gpa, base, target, .{})).?;
        defer gpa.free(patch);
        at.* = try builder.addOfsDelta(testName(@intCast(i)), builder.body.items.len - base_at, patch);
    }
    try builder.write(io, tmp.dir, "star");

    const faults = try shakedown.FaultIo.init(gpa, io, .{ .trace = .all });
    defer faults.deinit();
    const counted = faults.io();
    // No block of the pack is kept, so each inflate reads the file.
    var p = try Pack.open(gpa, counted, tmp.dir, .{ .base = "star", .kind = .sha1 }, .{ .read_cache_bytes = 0 });
    defer p.deinit(io);
    var cache = try Cache.init(gpa, 1 << 20);
    defer cache.deinit();
    faults.reset();
    for (&targets, offsets) |*target, at| {
        const got = try p.readAt(counted, at, .{ .cache = &cache });
        defer gpa.free(got.bytes);
        try expect.equalSlices(u8, target, got.bytes);
    }
    // Every child's own entry is at the end of the pack, in its last blocks.
    const read = io_mod.moved(faults, .fileReadPositional);
    if (read > 2 * base.len + 16 * 4 * read_block_bytes) {
        std.debug.print("{d} bytes read for a base of {d}\n", .{ read, base.len });
        return error.TestUnexpectedResult;
    }
    // The base itself is read from the cache too.
    const held = cache.get(0, base_at).?;
    try expect.equalSlices(u8, base, held.bytes);
}

test "a pack the default block cache holds is read once in any order, and holds only the blocks read" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // Four hundred blobs that do not compress: a pack of about 600 KiB,
    // which the 256 KiB this cache used to hold could not.
    const count = 400;
    var prng: std.Random.DefaultPrng = .init(0xb10c);
    const random = prng.random();
    var contents: [count][1500]u8 = undefined;
    var offsets: [count]u64 = undefined;
    var w = try Writer.open(gpa, io, tmp.dir, .{ .kind = .sha1, .object_count = count }, .{});
    defer w.deinit(io);
    for (&contents, &offsets, 0..) |*bytes, *at, i| {
        random.bytes(bytes);
        var name: [20]u8 = @splat(0);
        std.mem.writeInt(u32, name[0..4], @intCast(i), .big);
        at.* = try w.add(try Oid.fromRaw(.sha1, &name), .blob, bytes);
    }
    const report = try w.finish(io);
    var hex: [hash.max_hex_len]u8 = undefined;
    var name_buf: [64]u8 = undefined;
    const base = try std.mem.print(&name_buf, "pack-{s}", .{report.name.hex(&hex)});

    const faults = try shakedown.FaultIo.init(gpa, io, .{});
    defer faults.deinit();
    const counted = faults.io();
    var live: LiveAllocator = .{ .child = gpa };
    var p = try Pack.open(live.allocator(), counted, tmp.dir, .{ .base = base, .kind = .sha1 }, .{});
    defer p.deinit(io);
    const blocks = std.math.divCeil(u64, p.size, read_block_bytes) catch unreachable;
    try std.testing.expect(blocks * read_block_bytes > 2 * 256 * 1024);

    // One object read: the blocks it spans, and the table of slots.
    const opened = live.live;
    faults.reset();
    {
        const got = try p.readAt(counted, offsets[0], .{});
        defer live.allocator().free(got.bytes);
        try expect.equalSlices(u8, &contents[0], got.bytes);
    }
    try std.testing.expect(faults.count(.fileReadPositional) != 0);
    const held = live.live - opened;
    const tables = blocks * @sizeOf(Slot);
    if (held > faults.count(.fileReadPositional) * input.block_stride + tables) {
        std.debug.print("one object read in {d} reads holds {d} bytes\n", .{ faults.count(.fileReadPositional), held });
        return error.TestUnexpectedResult;
    }

    // Every object, in a random order, twice: each block is read once.
    var order: [count]usize = undefined;
    for (&order, 0..) |*k, i| k.* = i;
    random.shuffle(usize, &order);
    for (0..2) |_| {
        for (order) |k| {
            const got = try p.readAt(counted, offsets[k], .{});
            defer live.allocator().free(got.bytes);
            try expect.equalSlices(u8, &contents[k], got.bytes);
        }
    }
    if (faults.count(.fileReadPositional) > blocks) {
        std.debug.print("{d} blocks read in {d} calls\n", .{ blocks, faults.count(.fileReadPositional) });
        return error.TestUnexpectedResult;
    }
}

test "a reused deflater makes the stream a fresh one makes, wherever it goes" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0xdef1);
    const random = prng.random();
    // Payloads that compress, that do not, and of every size around the
    // compressor's block and window lengths.
    var payloads: [12][]u8 = undefined;
    for (&payloads, 0..) |*payload, i| {
        const len = switch (i % 6) {
            0 => 0,
            1 => random.uintLessThan(usize, 300),
            2 => random.intRangeAtMost(usize, 30_000, 70_000),
            3 => 1 << 15,
            else => random.uintLessThan(usize, 100_000),
        };
        payload.* = try gpa.alloc(u8, len);
        if (i % 2 == 0) {
            random.bytes(payload.*);
        } else {
            for (payload.*) |*b| b.* = 'a' + random.uintLessThan(u8, 4);
        }
    }
    defer for (payloads) |payload| gpa.free(payload);

    var reused: Deflater = try .init(gpa);
    defer reused.deinit(gpa);
    for (0..2) |_| {
        random.shuffle([]u8, &payloads);
        for (payloads) |payload| {
            for ([_]Compression{ .fast, .default, .best }) |level| {
                var fresh: Deflater = try .init(gpa);
                defer fresh.deinit(gpa);
                var expected: Io.Writer.Allocating = try .initCapacity(gpa, 4096);
                defer expected.deinit();
                try fresh.deflate(&expected.writer, payload, level);

                // Into room of its own, as a task deflates ahead of the
                // writer, after whatever this deflater did before.
                const room = try gpa.alloc(u8, Deflater.room(payload.len));
                defer gpa.free(room);
                var out: Io.Writer = .fixed(room);
                try reused.deflate(&out, payload, level);
                try expect.equalSlices(u8, expected.written(), out.buffered());
            }
        }
    }
}

test "small random packed reads keep large sequential reads buffered" {
    // The largest read asked for, which no trace holds: a read at the end
    // of the file moves less than it asks.
    const Widest = struct {
        const Layer = shakedown.Layer(usize, .{ .fileReadPositional = read });
        fn read(userdata: ?*anyopaque, file: Io.File, buffers: []const []u8, offset: u64) Io.File.ReadPositionalError!usize {
            const l = Layer.of(userdata);
            var wanted: usize = 0;
            for (buffers) |buf| wanted += buf.len;
            l.state = @max(l.state, wanted);
            return l.base.vtable.fileReadPositional(l.base.userdata, file, buffers, offset);
        }
    };
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const large = try gpa.alloc(u8, 200000);
    defer gpa.free(large);
    var prng: std.Random.DefaultPrng = .init(1951);
    prng.random().bytes(large);
    var w = try Writer.open(gpa, io, tmp.dir, .{ .kind = .sha1, .object_count = 3 }, .{});
    defer w.deinit(io);
    const first = try w.add(try Oid.parse(.sha1, &@as([40]u8, @splat('1'))), .blob, "first");
    const middle = try w.add(try Oid.parse(.sha1, &@as([40]u8, @splat('2'))), .blob, large);
    const last = try w.add(try Oid.parse(.sha1, &@as([40]u8, @splat('3'))), .blob, "last");
    const report = try w.finish(io);
    var hex: [hash.max_hex_len]u8 = undefined;
    var name_buf: [64]u8 = undefined;
    const name = try std.mem.print(&name_buf, "pack-{s}", .{report.name.hex(&hex)});
    var p = try Pack.open(gpa, io, tmp.dir, .{ .base = name, .kind = .sha1 }, .{});
    defer p.deinit(io);
    var widest: Widest.Layer = .init(io, 0);
    const counted = widest.io();
    for ([_]struct { at: u64, bytes: []const u8 }{
        .{ .at = last, .bytes = "last" },
        .{ .at = first, .bytes = "first" },
    }) |want| {
        const got = try p.readAt(counted, want.at, .{});
        defer gpa.free(got.bytes);
        try expect.equalSlices(u8, want.bytes, got.bytes);
    }
    try std.testing.expect(widest.state <= 8 * 1024);
    widest.state = 0;
    const got = try p.readAt(counted, middle, .{});
    defer gpa.free(got.bytes);
    try expect.equalSlices(u8, large, got.bytes);
    try expect.equal(@as(usize, 64 * 1024), widest.state);
}

test "a packed entry header survives a short positional read" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const bytes = &@as([1000]u8, @splat('b'));
    const oid = hash.Hasher.nameObject(.sha1, .{}, "blob", bytes).oid;
    var w = try Writer.open(gpa, io, tmp.dir, .{ .kind = .sha1, .object_count = 1 }, .{});
    defer w.deinit(io);
    const at = try w.add(oid, .blob, bytes);
    const report = try w.finish(io);
    var hex: [hash.max_hex_len]u8 = undefined;
    var name_buf: [64]u8 = undefined;
    const name = try std.mem.print(&name_buf, "pack-{s}", .{report.name.hex(&hex)});
    var p = try Pack.open(gpa, io, tmp.dir, .{ .base = name, .kind = .sha1 }, .{});
    defer p.deinit(io);
    // The first read moves one byte.
    const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .fileReadPositional, .n = 1 } }, .fault = .{ .short = 1 } }};
    const faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
    defer faults.deinit();
    const short = faults.io();
    const got = try p.readAt(short, at, .{});
    defer gpa.free(got.bytes);
    try expect.equalSlices(u8, bytes, got.bytes);
}

test "pack decode scratch does not relax the stated object size" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var builder = try TestPack.init(gpa);
    defer builder.deinit();
    const at = try builder.addObject(testName(0), "abcdef");
    // Only the claimed size changes. The stream and its checksum are valid.
    builder.body.items[@intCast(at)] = 0x35;
    try builder.write(io, tmp.dir, "short");
    var p = try Pack.open(gpa, io, tmp.dir, .{ .base = "short", .kind = .sha1 }, .{});
    defer p.deinit(io);
    try expect.failure(error.CorruptPackEntry, p.readAt(io, at, .{}));
}
