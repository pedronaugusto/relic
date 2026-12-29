//! Bind a reachability bitmap to its pack's or MIDX's object orders.

const ErrorNamespace = @This();
const Self = @This();
const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const hash = @import("../../hash/hash.zig");
const fs = @import("../../fs/fs.zig");
const disk_names = @import("../../fs.zig").disk_names;
const pack = @import("../pack.zig");
const midx = @import("../midx.zig");
const bitmap = @import("../bitmap.zig");
const object = @import("../../object/object.zig");
const chunks = @import("../accelerators/chunks.zig");
const Oid = hash.Oid;

pub const Error = bitmap.Error || midx.Error || pack.IndexError || Io.Dir.AccessError || Io.Dir.OpenError || Io.Dir.Iterator.Error || aegis.own.ReadFileError;

/// The pack or the multi-pack index a bitmap file is checked as the bitmap
/// of: its checksum, and how many objects it holds.
pub const Owner = struct { checksum: Oid, count: u32 };

/// Check the bitmap file `path` under `dir`, where there is one: that it
/// ends in the checksum of its bytes, which is all `git fsck` asks of it,
/// and then that it reads as the bitmap of `owner`, or no more than the
/// first where that is `null`. A version or an extension this release does
/// not read is no fault of a file that is whole.
pub fn check(gpa: Allocator, io: Io, dir: Io.Dir, path: []const u8, kind: hash.Kind, owner: ?Owner) Error!void {
    const bytes = (try fs.readFileAlloc(gpa, io, dir, path, std.math.maxInt(usize))) orelse return;
    if (!chunks.whole(kind, bytes)) {
        gpa.free(bytes);
        return error.BitmapChecksumMismatch;
    }
    const of = owner orelse return gpa.free(bytes);
    // parse takes ownership on success and failure.
    var parsed = bitmap.Index.parse(gpa, kind, bytes, of.checksum, of.count) catch |err| switch (err) {
        error.UnsupportedBitmapVersion, error.UnsupportedBitmapOptions => return,
        else => |e| return e,
    };
    parsed.deinit();
}

/// The two orders a bitmap uses: selected commits are in name order, bits in pack order.
pub const Store = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    names: []Oid,
    reverse: []u32,
    bitmap: bitmap.Index,

    pub fn deinit(store: *Store) void {
        store.gpa.free(store.names);
        store.gpa.free(store.reverse);
        store.bitmap.deinit();
        store.* = undefined;
    }

    /// Open the bitmap beside the files `objects`' pack directory holds now,
    /// a multi-pack index's before a pack's: what a writer takes the last
    /// one's name hashes from. A database reads its own beside the indexes it
    /// holds (`ofMidx`, `ofPack`). A caller may fall back on malformed
    /// optional data, but IO and allocation errors keep their names.
    pub fn open(gpa: Allocator, io: Io, objects: Io.Dir, kind: hash.Kind) Self.Error!?Store {
        const dir = objects.openDir(io, "pack", .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer dir.close(io);
        if (try midx.Index.open(gpa, io, dir, kind)) |value| {
            var index = value;
            defer index.deinit();
            if (try ofMidx(gpa, io, dir, &index)) |found| {
                var store = found;
                errdefer store.deinit();
                var packs = index.packNames();
                while (packs.next()) |base| {
                    if (!try standing(io, dir, base)) return error.CorruptMultiPackIndex;
                }
                return store;
            }
        }
        var iterator = dir.iterate();
        while (try iterator.next(io)) |entry| {
            const base = packBase(entry.name) orelse continue;
            const index_path = try gpa.print("{s}.idx", .{base});
            defer gpa.free(index_path);
            // A pack is removed from its index on, so a bitmap may be left
            // with none: it is no pack's.
            var index = pack.Index.open(gpa, io, dir, index_path, .{ .kind = kind }) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            defer index.deinit();
            if (!try standing(io, dir, base)) return error.CorruptReachabilityBitmap;
            if (try ofPack(gpa, io, dir, base, index)) |store| return store;
        }
        return null;
    }

    /// The pack a file named `name` would be the bitmap of, or `null` when
    /// it is no pack's bitmap by its name.
    pub fn packBase(name: []const u8) ?[]const u8 {
        if (!std.mem.startsWith(u8, name, "pack-") or !std.mem.endsWith(u8, name, ".bitmap")) return null;
        return name[0 .. name.len - ".bitmap".len];
    }

    fn standing(io: Io, dir: Io.Dir, base: []const u8) Self.Error!bool {
        var name_buf: [Io.Dir.max_name_bytes]u8 = undefined;
        const name = disk_names.beside(&name_buf, base, ".pack") orelse return false;
        disk_names.access(io, dir, name) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        return true;
    }

    /// The bitmap beside the multi-pack index `index` in the pack directory
    /// `dir`, or `null` when there is none.
    pub fn ofMidx(gpa: Allocator, io: Io, dir: Io.Dir, index: *const midx.Index) Self.Error!?Store {
        var hex: [hash.max_hex_len]u8 = undefined;
        const path = try gpa.print("multi-pack-index-{s}.bitmap", .{index.checksum().hex(&hex)});
        defer gpa.free(path);
        const bytes = (try fs.readFileAlloc(gpa, io, dir, path, std.math.maxInt(usize))) orelse return null;
        var parsed = try bitmap.Index.parse(gpa, index.kind, bytes, index.checksum(), index.count);
        errdefer parsed.deinit();
        const names = try gpa.alloc(Oid, index.count);
        errdefer gpa.free(names);
        const reverse = try gpa.alloc(u32, index.count);
        errdefer gpa.free(reverse);
        for (names, reverse, 0..) |*name, *pos, i| {
            name.* = try index.nameAt(@intCast(i));
            pos.* = (try index.reverseAt(@intCast(i))) orelse return error.CorruptMultiPackIndex;
        }
        return .{ .gpa = gpa, .names = names, .reverse = reverse, .bitmap = parsed };
    }

    /// The bitmap beside the pack `base` in the pack directory `dir`, whose
    /// index is `index`, or `null` when there is none.
    pub fn ofPack(gpa: Allocator, io: Io, dir: Io.Dir, base: []const u8, index: pack.Index) Self.Error!?Store {
        var name_buf: [Io.Dir.max_name_bytes]u8 = undefined;
        const path = disk_names.beside(&name_buf, base, ".bitmap") orelse return null;
        const bytes = (try fs.readFileAlloc(gpa, io, dir, path, std.math.maxInt(usize))) orelse return null;
        var parsed = try bitmap.Index.parse(gpa, index.kind, bytes, index.pack_checksum, index.count);
        errdefer parsed.deinit();
        const names = try gpa.alloc(Oid, index.count);
        errdefer gpa.free(names);
        const reverse = try gpa.alloc(u32, index.count);
        errdefer gpa.free(reverse);
        const offsets = try gpa.alloc(u64, index.count);
        defer gpa.free(offsets);
        for (names, reverse, offsets, 0..) |*name, *pos, *offset, i| {
            name.* = try index.nameAt(@intCast(i));
            pos.* = @intCast(i);
            offset.* = try index.offsetAt(@intCast(i));
        }
        pack.sortByOffset(reverse, offsets);
        return .{ .gpa = gpa, .names = names, .reverse = reverse, .bitmap = parsed };
    }

    /// Find a selected commit by name and return its reachability in pack order.
    pub fn reach(store: *const Store, gpa: Allocator, oid: Oid) bitmap.Error!?[]u64 {
        const Order = struct {
            fn compare(key: Oid, item: Oid) std.math.Order {
                return key.order(item);
            }
        };
        const position = std.sort.binarySearch(Oid, store.names, oid, Order.compare) orelse return null;
        return store.bitmap.reach(gpa, @intCast(position));
    }

    pub fn nameAt(store: *const Store, position: u32) Oid {
        return store.names[store.reverse[position]];
    }
    pub fn typeAt(store: *const Store, position: u32) object.Type {
        const types = [_]object.Type{ .commit, .tree, .blob, .tag };
        for (store.bitmap.types, types) |words, kind| if (bitmap.isSet(words, position)) return kind;
        unreachable;
    }
};
