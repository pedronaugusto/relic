//! Object names.
//!
//! A repository has exactly one hash, named by `extensions.objectFormat` and
//! decided when the repository is opened. Every `Oid` carries the `Kind` it
//! was made with, so a name from one repository cannot be compared with a name
//! from another by accident, and nothing in this package assumes twenty bytes.

// The modules relic's API puts under this one, as `relic.hash.<name>`.
const sha1 = @import("sha1.zig");
const sha1dc = @import("sha1dc.zig");

const std = @import("std");
const expect = @import("../testing/expect.zig");
const aegis = @import("aegis");

/// A repository's hash function.
///
/// git's transition document states there is no interoperability between the
/// two: one repository uses one hash, for every object in it.
pub const Kind = enum {
    sha1,
    sha256,

    /// The width of a raw object name in bytes: 20, or 32.
    pub fn rawLen(kind: Kind) usize {
        return switch (kind) {
            .sha1 => 20,
            .sha256 => 32,
        };
    }

    /// The width of a hexadecimal object name in characters: 40, or 64.
    pub fn hexLen(kind: Kind) usize {
        return kind.rawLen() * 2;
    }

    /// The empty tree's name in this format: git's `empty_tree`, an object
    /// every repository's database has whether or not a file holds it.
    pub fn emptyTree(kind: Kind) Oid {
        return Hasher.object(kind, "tree", "");
    }

    /// The name `extensions.objectFormat` carries, and the one
    /// `git init --object-format` takes.
    pub fn name(kind: Kind) []const u8 {
        return switch (kind) {
            .sha1 => "sha1",
            .sha256 => "sha256",
        };
    }

    /// The `Kind` an `extensions.objectFormat` value names.
    ///
    /// Returns `error.UnknownObjectFormat` for anything else, rather than
    /// falling back to SHA-1 and reading every object name at the wrong width.
    pub const ParseError = error{UnknownObjectFormat};

    pub fn parse(text: []const u8) ParseError!Kind {
        if (std.mem.eql(u8, text, "sha1")) return .sha1;
        if (std.mem.eql(u8, text, "sha256")) return .sha256;
        return error.UnknownObjectFormat;
    }
};

/// The widest raw object name this package handles, which is SHA-256's.
pub const max_raw_len = 32;

/// The widest hexadecimal object name, which is SHA-256's.
pub const max_hex_len = max_raw_len * 2;

/// An object name: the raw digest bytes and the hash they came from.
///
/// `Oid` is a value. It owns nothing, copies freely and may be stored in a
/// hash map; only the first `kind.rawLen()` bytes of `bytes` are meaningful
/// and the rest are zero, so `std.mem.eql` over the whole array is a correct
/// comparison for names of the same kind.
pub const Oid = struct {
    kind: Kind,
    bytes: [max_raw_len]u8,

    /// Errors from reading an object name written as text.
    pub const ParseError = error{
        /// The text was not exactly `kind.hexLen()` characters.
        InvalidLength,
        /// The text held a character that is not a hexadecimal digit.
        InvalidCharacter,
    };

    /// The all-zeros name. A ref update uses it for "did not exist", and
    /// `packed-refs` never carries it.
    pub fn zero(kind: Kind) Oid {
        return .{ .kind = kind, .bytes = @splat(0) };
    }

    /// Whether this is the all-zeros name.
    pub fn isZero(oid: Oid) bool {
        return std.mem.allEqual(u8, oid.bytes[0..oid.kind.rawLen()], 0);
    }

    /// An object name from its hexadecimal text.
    ///
    /// The text must be exactly the width `kind` asks for; a short name is
    /// `error.InvalidLength` rather than a silent prefix match, because
    /// resolving an abbreviation needs the object database and this does not.
    pub fn parse(k: Kind, text: []const u8) ParseError!Oid {
        if (text.len != k.hexLen()) return error.InvalidLength;
        var oid: Oid = .zero(k);
        var i: usize = 0;
        while (i < k.rawLen()) : (i += 1) {
            const hi = try hexDigit(text[i * 2]);
            const lo = try hexDigit(text[i * 2 + 1]);
            oid.bytes[i] = (hi << 4) | lo;
        }
        return oid;
    }

    /// Errors from `fromRaw`.
    pub const FromRawError = error{InvalidLength};

    /// An object name from its raw digest bytes.
    ///
    /// `raw` must be exactly `kind.rawLen()` bytes.
    pub fn fromRaw(k: Kind, bytes: []const u8) FromRawError!Oid {
        if (bytes.len != k.rawLen()) return error.InvalidLength;
        var oid: Oid = .zero(k);
        @memcpy(oid.bytes[0..bytes.len], bytes);
        return oid;
    }

    /// An object name from bytes a parser has already cut to `kind.rawLen()`:
    /// a table's row, a field taken at the format's length. The cut is
    /// checked in every build.
    pub fn fromCut(k: Kind, bytes: []const u8) Oid {
        aegis.assert.invariant(bytes.len == k.rawLen(), "an object name's bytes are cut to its format's length");
        var oid: Oid = .zero(k);
        @memcpy(oid.bytes[0..bytes.len], bytes);
        return oid;
    }

    /// The raw digest bytes, `kind.rawLen()` of them. Borrowed from `oid`.
    pub fn raw(oid: *const Oid) []const u8 {
        return oid.bytes[0..oid.kind.rawLen()];
    }

    /// Whether two names are the same name. Names of different kinds are
    /// never equal, whatever their bytes.
    pub fn eql(a: Oid, b: Oid) bool {
        if (a.kind != b.kind) return false;
        return std.mem.eql(u8, a.raw(), b.raw());
    }

    /// Byte order over the raw digest, which is the order a pack index, a
    /// tree's entries after their names, and `packed-refs` all use.
    pub fn order(a: Oid, b: Oid) std.math.Order {
        return std.mem.order(u8, a.raw(), b.raw());
    }

    /// Sorts `items` into `order`. Unstable (pdq): two names that compare equal are the
    /// same name. Every list of names relic sorts goes through this one comparator, so
    /// the sort is compiled once (`text.order` says why that matters).
    pub fn sort(items: []Oid) void {
        std.mem.sortUnstable(Oid, items, {}, before);
    }

    fn before(_: void, a: Oid, b: Oid) bool {
        return a.order(b) == .lt;
    }

    /// Whether `prefix`, a hexadecimal abbreviation, names this object.
    ///
    /// Case-insensitive, and a prefix longer than the hash is never a match.
    pub fn startsWithHex(oid: Oid, prefix: []const u8) bool {
        if (prefix.len > oid.kind.hexLen()) return false;
        var buf: [max_hex_len]u8 = undefined;
        const text = oid.hex(&buf);
        for (text[0..prefix.len], prefix) |a, b| {
            const lowered = std.ascii.toLower(b);
            if (a != lowered) return false;
        }
        return true;
    }

    /// The hexadecimal name, written into `buf` and returned as a slice of
    /// it. `buf` must hold at least `kind.hexLen()` bytes; `max_hex_len` is
    /// always enough.
    pub fn hex(oid: *const Oid, buf: []u8) []const u8 {
        const n = oid.kind.rawLen();
        aegis.assert.invariant(buf.len >= n * 2, "the buffer holds the kind's hexadecimal name");
        for (oid.bytes[0..n], 0..) |byte, i| {
            buf[i * 2] = hex_digits[byte >> 4];
            buf[i * 2 + 1] = hex_digits[byte & 0xf];
        }
        return buf[0 .. n * 2];
    }

    /// The short form a diff header carries: the first `n` hexadecimal
    /// characters, written into `buf` and returned as a slice of it.
    ///
    /// `n` is clamped to the full width; asking for more than the hash has
    /// gives the whole name rather than an error.
    pub fn abbrev(oid: *const Oid, buf: []u8, n: usize) []const u8 {
        var full: [max_hex_len]u8 = undefined;
        const text = oid.hex(&full);
        const take = @min(n, text.len);
        aegis.assert.invariant(buf.len >= take, "the buffer holds the abbreviation asked for");
        @memcpy(buf[0..take], text[0..take]);
        return buf[0..take];
    }

    /// Formats as the hexadecimal name, which is what every git text format
    /// carries.
    pub fn format(oid: Oid, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var buf: [max_hex_len]u8 = undefined;
        try w.writeAll(oid.hex(&buf));
    }

    /// A hash map context keyed on the raw digest. The kind takes part, so a
    /// map may hold names from two repositories without colliding.
    pub const MapContext = struct {
        /// The map's hash of a name: the raw digest, seeded with the kind.
        pub fn hash(_: Oid.MapContext, oid: Oid) u64 {
            var h: std.hash.Wyhash = .init(@backingInt(oid.kind));
            h.update(oid.raw());
            return h.final();
        }
        /// Whether two keys are the same name, kind included.
        pub fn eql(_: Oid.MapContext, a: Oid, b: Oid) bool {
            return a.eql(b);
        }
    };

    /// A hash map from object name to `V`, using `MapContext`.
    pub fn Map(comptime V: type) type {
        return std.HashMapUnmanaged(Oid, V, MapContext, std.hash_map.default_max_load_percentage);
    }

    /// A set of object names.
    pub const Set = Map(void);
};

const hex_digits = "0123456789abcdef";

fn hexDigit(c: u8) Oid.ParseError!u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => error.InvalidCharacter,
    };
}

/// The object hash: `"<type> <size>\0"` and then the content.
///
/// An object's name is the hash of its *uncompressed* bytes with that header
/// in front, which is why a loose object's compressed form is free to differ
/// from git's and its name is not.
pub const Hasher = struct {
    pub const Error = error{};
    state: State,

    /// The hash being run: public as the type of `state`, which only
    /// `Hasher`'s functions read or change.
    pub const State = union(enum) {
        sha1: sha1.Sha1,
        sha1_checked: sha1dc.Sha1Dc,
        sha256: std.crypto.hash.sha2.Sha256,
    };

    // `final` writes each digest straight into an `Oid`'s bytes, its length
    // the format's raw length.
    comptime {
        std.debug.assert(sha1.Sha1.digest_length == Kind.sha1.rawLen());
        std.debug.assert(sha1dc.Sha1Dc.digest_length == Kind.sha1.rawLen());
        std.debug.assert(std.crypto.hash.sha2.Sha256.digest_length == Kind.sha256.rawLen());
        for (std.enums.values(Kind)) |k| std.debug.assert(k.rawLen() <= max_raw_len);
    }

    /// How a name is taken, beyond which hash takes it.
    pub const Options = struct {
        /// Whether SHA-1 additionally checks every block for the signature
        /// of a collision attack.
        ///
        /// Off for a bare hasher, which also takes checksums no attacker
        /// chooses; `Odb.Options` turns it on for every object name a
        /// database takes, as git's SHA-1 always runs it. It costs about
        /// five times the hash. SHA-256 ignores it, there being no such
        /// attack on SHA-256.
        detect_collisions: bool = false,
    };

    /// An object's name, and whether the bytes it was taken over carried the
    /// signature of a collision attack.
    ///
    /// `collision_attack` is only ever true when the check was asked for.
    pub const Named = struct {
        oid: Oid,
        collision_attack: bool,
    };

    /// Which instructions SHA-1 is running on here.
    ///
    /// SHA-256 always takes the standard library's, which has a hardware arm
    /// on both architectures already; SHA-1 has this package's, which has
    /// one too. A caller printing a benchmark wants the name; nothing else
    /// needs it.
    pub const Sha1Backend = sha1.Backend;

    /// The SHA-1 instructions this processor turned out to have.
    pub fn sha1Backend() Sha1Backend {
        return sha1.backend();
    }

    /// A hasher over `kind`, with nothing fed to it yet. Feed the header
    /// first if you are naming an object; `Hasher` itself makes no header,
    /// because it is also how a pack's trailing checksum is computed.
    pub fn init(k: Kind) Hasher {
        return initOptions(k, .{});
    }

    /// A hasher over `kind`, with the options a caller chose.
    pub fn initOptions(k: Kind, options: Options) Hasher {
        return .{ .state = switch (k) {
            .sha1 => if (options.detect_collisions)
                .{ .sha1_checked = .init(.{}) }
            else
                .{ .sha1 = .init(.{}) },
            .sha256 => .{ .sha256 = .init(.{}) },
        } };
    }

    /// The hash this hasher computes.
    pub fn kind(h: *const Hasher) Kind {
        return switch (h.state) {
            .sha1, .sha1_checked => .sha1,
            .sha256 => .sha256,
        };
    }

    /// Whether any block fed to this hasher carried the signature of a
    /// collision attack. Always false unless the check was asked for.
    pub fn collisionAttack(h: *const Hasher) bool {
        return switch (h.state) {
            .sha1_checked => |*s| s.foundCollision(),
            else => false,
        };
    }

    /// Feed bytes.
    pub fn update(h: *Hasher, bytes: []const u8) void {
        switch (h.state) {
            inline else => |*s| s.update(bytes),
        }
    }

    /// Feed the `"<type> <size>\0"` header an object name is taken over.
    pub fn updateHeader(h: *Hasher, type_name: []const u8, size: u64) void {
        var digits: [20]u8 = undefined;
        h.update(type_name);
        h.update(" ");
        h.update(digits[0..std.fmt.printInt(&digits, size, 10, .lower, .{})]);
        h.update("\x00");
    }

    /// The name. The hasher must not be used afterwards; `collisionAttack`
    /// may still be read.
    pub fn final(h: *Hasher) Oid {
        var oid: Oid = .zero(h.kind());
        switch (h.state) {
            inline else => |*s| s.final(oid.bytes[0..@TypeOf(s.*).digest_length]),
        }
        return oid;
    }

    /// The name of an object of `type_name` whose content is `content`, in
    /// one call.
    pub fn object(k: Kind, type_name: []const u8, content: []const u8) Oid {
        return nameObject(k, .{}, type_name, content).oid;
    }

    /// The name of an object, and whether naming it met a collision attack.
    pub fn nameObject(
        k: Kind,
        options: Options,
        type_name: []const u8,
        content: []const u8,
    ) Named {
        var h: Hasher = .initOptions(k, options);
        h.updateHeader(type_name, content.len);
        h.update(content);
        const oid = h.final();
        return .{ .oid = oid, .collision_attack = h.collisionAttack() };
    }
};

test "oid parse and format round trip" {
    const hex = "0123456789abcdef0123456789abcdef01234567";
    const oid = try Oid.parse(.sha1, hex);
    var buf: [max_hex_len]u8 = undefined;
    try std.testing.expectEqualStrings(hex, oid.hex(&buf));
    try std.testing.expect(!oid.isZero());
    try std.testing.expect(Oid.zero(.sha1).isZero());
    try expect.failure(error.InvalidLength, Oid.parse(.sha256, hex));
    try expect.failure(error.InvalidCharacter, Oid.parse(.sha1, &@as([40]u8, @splat('z'))));
}

test "the empty blob has the name git gives it" {
    // git hash-object -t blob /dev/null
    const empty_blob_sha1 = "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391";
    const oid = Hasher.object(.sha1, "blob", "");
    var buf: [max_hex_len]u8 = undefined;
    try std.testing.expectEqualStrings(empty_blob_sha1, oid.hex(&buf));

    // git hash-object -t blob --object-format=sha256 /dev/null
    const empty_blob_sha256 = "473a0f4c3be8a93681a267e3b1e9a7dcda1185436fe141f7749120a303721813";
    const oid256 = Hasher.object(.sha256, "blob", "");
    try std.testing.expectEqualStrings(empty_blob_sha256, oid256.hex(&buf));
}

test "abbreviation is a prefix of the name" {
    const oid = try Oid.parse(.sha1, "0123456789abcdef0123456789abcdef01234567");
    var buf: [max_hex_len]u8 = undefined;
    try std.testing.expectEqualStrings("0123456", oid.abbrev(&buf, 7));
    try std.testing.expectEqualStrings(
        "0123456789abcdef0123456789abcdef01234567",
        oid.abbrev(&buf, 99),
    );
    try std.testing.expect(oid.startsWithHex("0123456"));
    try std.testing.expect(oid.startsWithHex("0123456789ABCDEF"));
    try std.testing.expect(!oid.startsWithHex("0123457"));
}

test "a name from one hash never equals a name from another" {
    var a: Oid = .zero(.sha1);
    var b: Oid = .zero(.sha256);
    a.bytes[0] = 1;
    b.bytes[0] = 1;
    try std.testing.expect(!a.eql(b));
}

test "the collision check is a hasher option, and the object header moves the message" {
    // The published pair, as the two byte strings it is: one name, and both
    // halves recognised.
    const a = sha1dc.collision_test_vector_a;
    const b = sha1dc.collision_test_vector_b;

    var ha: Hasher = .initOptions(.sha1, .{ .detect_collisions = true });
    ha.update(a);
    const a_name = ha.final();
    var hb: Hasher = .initOptions(.sha1, .{ .detect_collisions = true });
    hb.update(b);
    const b_name = hb.final();

    try std.testing.expect(a_name.eql(b_name));
    try std.testing.expect(ha.collisionAttack());
    try std.testing.expect(hb.collisionAttack());
    try expect.equal(Kind.sha1, ha.kind());

    // The same two as git objects are two objects. `"blob 320\0"` goes in
    // front, which moves every block of the message, so the pair is no
    // longer a pair -- the published collision is a collision of those files
    // and not of the objects git would make of them.
    const object_a = Hasher.nameObject(.sha1, .{ .detect_collisions = true }, "blob", a);
    const object_b = Hasher.nameObject(.sha1, .{ .detect_collisions = true }, "blob", b);
    try std.testing.expect(!object_a.oid.eql(object_b.oid));
    try std.testing.expect(!object_a.collision_attack);
    try std.testing.expect(!object_b.collision_attack);

    // And the option changes nothing about an ordinary name.
    const plain = Hasher.object(.sha1, "blob", "hello\n");
    const checked = Hasher.nameObject(.sha1, .{ .detect_collisions = true }, "blob", "hello\n");
    try std.testing.expect(plain.eql(checked.oid));
    try std.testing.expect(!checked.collision_attack);

    // SHA-256 has no such attack and ignores the option.
    const wide = Hasher.nameObject(.sha256, .{ .detect_collisions = true }, "blob", a);
    try expect.equal(Kind.sha256, wide.oid.kind);
    try std.testing.expect(!wide.collision_attack);
}

/// All errors reported by this namespace.
pub const Error = Kind.ParseError || Oid.ParseError || Oid.FromRawError || std.Io.Writer.Error;
