//! Short object names, as git prints them.
//!
//! A short name is not decoration where history is edited: the sequencer's
//! `todo` names commits by them, a conflict marker is labelled with one, and
//! git reads both back. So the length is git's: `core.abbrev`, or, when that
//! is `auto` or unset, one hexadecimal digit for every two bits of the packed
//! object count, never fewer than seven -- and then longer until the prefix
//! names nothing else.

const std = @import("std");
const expect = @import("../testing/expect.zig");
const aegis = @import("aegis");
const shakedown = @import("shakedown");
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const odb_mod = @import("odb.zig");
const config_mod = @import("../config/config.zig");

const Oid = hash.Oid;

/// The shortest length git ever starts from.
pub const minimum = 4;
/// What git starts from in a repository too small for the count to matter.
pub const fallback = 7;

/// The length `core.abbrev` asks for, or git's automatic one when it says
/// `auto` or nothing. `false` asks for whole names.
pub fn defaultLength(config: *const config_mod.Config, db: *const odb_mod.Odb) usize {
    const hex_len = db.objectFormat().hexLen();
    const text = config.get("core.abbrev") orelse return automaticLength(db);
    if (std.ascii.eqlIgnoreCase(text, "auto")) return automaticLength(db);
    // git reads a boolean first: false asks for whole names, and anything
    // else is read as a number.
    const setting = config_mod.parseBoolOrInt(text) catch |err| switch (err) {
        // A value that is neither a boolean nor a number leaves the default.
        error.NotAnInteger, error.OutOfRange => return automaticLength(db),
        error.NotABoolean, error.OutOfMemory => aegis.assert.never("a boolean or a number is read with no allocation, and a value no boolean is read as a number"),
    };
    switch (setting) {
        .boolean => |on| if (!on) return hex_len,
        .integer => |n| {
            if (n < minimum) return minimum;
            return @min(std.math.cast(usize, n) orelse hex_len, hex_len);
        },
    }
    return automaticLength(db);
}

/// git's automatic length: the packed objects are counted -- loose ones are
/// not, as in git -- and a name needs half as many digits as the count has
/// bits, rounded up, and never fewer than seven.
pub fn automaticLength(db: *const odb_mod.Odb) usize {
    var count: u64 = 0;
    for (db.state.sources.items) |source| {
        for (source.packs.items) |p| count += p.pack.index.count;
    }
    // The most significant bit's place, plus one; zero objects is one bit,
    // as in git.
    const bits: usize = if (count == 0) 1 else 64 - @clz(count);
    return @max(fallback, (bits + 1) / 2);
}

/// The shortest prefix of `oid`, at least `min_len` digits, that names no
/// other object in the database. Written into `buf`.
pub fn unique(io: Io, db: *odb_mod.Odb, oid: Oid, min_len: usize, buf: *[hash.max_hex_len]u8) odb_mod.Error![]const u8 {
    const full = oid.hex(buf);
    var len = @min(@max(min_len, minimum), full.len);
    while (len < full.len) : (len += 1) {
        _ = db.findPrefixOpen(io, full[0..len]) catch |err| switch (err) {
            error.AmbiguousPrefix => continue,
            // An object the database does not hold is named by any prefix;
            // git prints the shortest.
            error.ObjectNotFound => break,
            else => |e| return e,
        };
        break;
    }
    return full[0..len];
}

test "a short name grows until it names one object" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "objects/pack");
    const objects = try tmp.dir.openDir(io, "objects", .{ .iterate = true });
    defer objects.close(io);
    var db = try odb_mod.Odb.openAt(gpa, io, objects, .sha1, .{});
    defer db.deinit(io);

    // Write blobs until two share their first five digits.
    var seen: std.StringHashMapUnmanaged(Oid) = .empty;
    defer {
        var it = seen.keyIterator();
        while (it.next()) |key| gpa.free(key.*);
        seen.deinit(gpa);
    }
    var pair: ?[2]Oid = null;
    var n: u32 = 0;
    while (pair == null) : (n += 1) {
        var text: [32]u8 = undefined;
        const oid = try db.write(io, .blob, try std.mem.print(&text, "{d}\n", .{n}));
        var hex_buf: [hash.max_hex_len]u8 = undefined;
        const prefix = oid.hex(&hex_buf)[0..5];
        if (seen.get(prefix)) |other| {
            pair = .{ other, oid };
        } else try seen.put(gpa, try gpa.dupe(u8, prefix), oid);
    }
    var buf: [hash.max_hex_len]u8 = undefined;
    const short = try unique(io, &db, pair.?[0], 4, &buf);
    try std.testing.expect(short.len >= 6);
    try expect.equal(pair.?[0], try db.findPrefix(io, short));
}

test "shortening names lists each loose object directory once, and sees what was written since" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "objects/pack");
    const objects = try tmp.dir.openDir(io, "objects", .{ .iterate = true });
    defer objects.close(io);
    var db = try odb_mod.Odb.openAt(gpa, io, objects, .sha1, .{});
    defer db.deinit(io);
    const oids = try gpa.alloc(Oid, 1000);
    defer gpa.free(oids);
    for (oids, 0..) |*oid, n| {
        var text: [32]u8 = undefined;
        oid.* = try db.write(io, .blob, try std.mem.print(&text, "{d}\n", .{n}));
    }

    const faults = try shakedown.FaultIo.init(gpa, io, .{});
    defer faults.deinit();
    const counted = faults.io();
    var buf: [hash.max_hex_len]u8 = undefined;
    for (oids) |oid| _ = try unique(counted, &db, oid, 4, &buf);
    try std.testing.expect(faults.count(.dirOpenDir) != 0);
    try std.testing.expect(faults.count(.dirOpenDir) <= 256);
    for (oids) |oid| try expect.equal(oid, try db.findPrefix(io, try unique(io, &db, oid, 4, &buf)));

    // One more, by this database and by another, is told from the rest.
    var other = try odb_mod.Odb.openAt(gpa, io, objects, .sha1, .{});
    defer other.deinit(io);
    for (0..200) |n| {
        var text: [32]u8 = undefined;
        const content = try std.mem.print(&text, "more {d}\n", .{n});
        const by_other = n % 2 == 1;
        const oid = try (if (by_other) &other else &db).write(io, .blob, content);
        if (by_other) try db.refresh(io);
        try expect.equal(oid, try db.findPrefix(io, try unique(io, &db, oid, 4, &buf)));
    }
}

test "an object, loose or in a pack, is found by any prefix that names it alone" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "objects/pack");
    const objects = try tmp.dir.openDir(io, "objects", .{ .iterate = true });
    defer objects.close(io);
    var db = try odb_mod.Odb.openAt(gpa, io, objects, .sha1, .{});
    defer db.deinit(io);

    var oids: [600]Oid = undefined;
    for (&oids, 0..) |*oid, n| {
        var text: [32]u8 = undefined;
        oid.* = try db.write(io, .blob, try std.mem.print(&text, "{d}\n", .{n}));
    }
    for ([_]enum { loose, in_pack }{ .loose, .in_pack }) |where| {
        if (where == .in_pack) _ = try db.repack(io, .{});

        // Every length from one digit, odd ones too, and in capitals, against
        // the answer a look at every name gives.
        var prng: std.Random.DefaultPrng = .init(0x5eed);
        const random = prng.random();
        for (0..400) |_| {
            var hex_buf: [hash.max_hex_len]u8 = undefined;
            const full = oids[random.uintLessThan(usize, oids.len)].hex(&hex_buf);
            var prefix_buf: [hash.max_hex_len]u8 = undefined;
            const prefix = prefix_buf[0 .. 1 + random.uintLessThan(usize, 8)];
            @memcpy(prefix, full[0..prefix.len]);
            // Sometimes a prefix that names nothing.
            if (random.boolean()) prefix[prefix.len - 1] = "0123456789abcdef"[random.uintLessThan(usize, 16)];
            if (random.boolean()) for (prefix) |*c| {
                c.* = std.ascii.toUpper(c.*);
            };
            var expected: ?Oid = null;
            var ambiguous = false;
            for (oids) |oid| {
                if (!oid.startsWithHex(prefix)) continue;
                if (expected != null) ambiguous = true;
                expected = oid;
            }
            const got = db.findPrefix(io, prefix);
            if (prefix.len < 2) {
                // The database asks for two digits at least.
                try expect.failure(error.ObjectNotFound, got);
            } else if (ambiguous) {
                try expect.failure(error.AmbiguousPrefix, got);
            } else if (expected) |oid| {
                try std.testing.expect((try got).eql(oid));
            } else {
                try expect.failure(error.ObjectNotFound, got);
            }
        }
    }
}

/// All errors reported by this namespace.
pub const Error = odb_mod.Error;
