//! The four object types, as bytes.
//!
//! Nothing here touches the disk. Every `parse` borrows from the bytes it is
//! given and every `write` appends to a writer the caller owns, so an object
//! may be built in memory, named, and only then stored.

const ErrorNamespace = @This();
const Self = @This();

// The modules relic's API puts under this one, as `relic.object.<name>`.

const std = @import("std");
const expect = @import("shakedown").expect;
const decimal = @import("../text.zig").decimal;
const ctype = @import("../text.zig").ctype;
const crud = @import("crud.zig");
const shakedown = @import("shakedown");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const hash = @import("../hash/hash.zig");
const Oid = hash.Oid;
const Kind = hash.Kind;

/// What an object is.
pub const Type = enum {
    blob,
    tree,
    commit,
    tag,

    /// The word that goes in the object header and in a pack's type field.
    pub fn name(t: Type) []const u8 {
        return switch (t) {
            .blob => "blob",
            .tree => "tree",
            .commit => "commit",
            .tag => "tag",
        };
    }

    /// The type a header word names, or `error.UnknownObjectType`.
    pub const ParseError = error{UnknownObjectType};

    pub fn parse(text: []const u8) Type.ParseError!Type {
        if (std.mem.eql(u8, text, "blob")) return .blob;
        if (std.mem.eql(u8, text, "tree")) return .tree;
        if (std.mem.eql(u8, text, "commit")) return .commit;
        if (std.mem.eql(u8, text, "tag")) return .tag;
        return error.UnknownObjectType;
    }
};

/// An object's type and the length of its content, which is what a caller
/// needs far more often than the content.
pub const Header = struct {
    type: Type,
    size: u64,
};

/// Errors from reading a loose object's `"<type> <size>\0"` header.
pub const HeaderParseError = error{
    /// No NUL terminated the header within the bytes given.
    MissingHeaderTerminator,
    /// No space separated the type from the size.
    MalformedHeader,
    /// The size was not a decimal number, or did not fit in 64 bits.
    InvalidObjectSize,
    /// The type word was none of the four.
    UnknownObjectType,
};

/// Read `"<type> <size>\0"` from the front of `bytes`.
///
/// Returns the header and how many bytes it took, so the content follows at
/// that offset. A size with a leading zero, a sign or anything but digits is
/// refused, because git writes none and accepting one gives an object two
/// spellings.
pub fn parseHeader(bytes: []const u8) HeaderParseError!struct { header: Header, len: usize } {
    const nul = std.mem.findScalar(u8, bytes, 0) orelse return error.MissingHeaderTerminator;
    const line = bytes[0..nul];
    const space = std.mem.findScalar(u8, line, ' ') orelse return error.MalformedHeader;
    const t = try Type.parse(line[0..space]);
    const digits = line[space + 1 ..];
    if (digits.len == 0) return error.InvalidObjectSize;
    if (digits.len > 1 and digits[0] == '0') return error.InvalidObjectSize;
    // Digits only, as git reads it: one object has one spelling.
    const size = decimal.digits(u64, digits) orelse return error.InvalidObjectSize;
    return .{ .header = .{ .type = t, .size = size }, .len = nul + 1 };
}

/// The five modes a tree entry may carry.
///
/// git has written `100664` and bare `40000` in the past and `fsck` still
/// reports them; `Mode.parse` accepts what git accepts and `raw` writes what
/// git writes.
pub const Mode = enum(u32) {
    file = 0o100644,
    exec = 0o100755,
    symlink = 0o120000,
    tree = 0o040000,
    gitlink = 0o160000,

    /// The numeric mode, as an integer.
    pub fn raw(m: Mode) u32 {
        return @backingInt(m);
    }

    /// The octal text a tree entry carries: no leading zero, so a directory
    /// is `40000` and a file is `100644`.
    pub fn text(m: Mode, buf: *[6]u8) []const u8 {
        const octal: []const u8 = switch (m) {
            .file => "100644",
            .exec => "100755",
            .symlink => "120000",
            .tree => "40000",
            .gitlink => "160000",
        };
        @memcpy(buf[0..octal.len], octal);
        return buf[0..octal.len];
    }

    /// Whether the entry names a subtree.
    pub fn isTree(m: Mode) bool {
        return m == .tree;
    }

    /// Whether the entry names a blob — a file, an executable or a symlink.
    pub fn isBlob(m: Mode) bool {
        return switch (m) {
            .file, .exec, .symlink => true,
            else => false,
        };
    }

    /// The object type an entry of this mode points at.
    pub fn objectType(m: Mode) ?Type {
        return switch (m) {
            .file, .exec, .symlink => .blob,
            .tree => .tree,
            // A gitlink names a commit in another repository, which this
            // repository does not have.
            .gitlink => null,
        };
    }

    /// The mode an octal tree field names, as git's tree reader takes it:
    /// `get_mode` reads octal digits, at least one and as many as there are,
    /// wrapping as C's `unsigned int` does, and `canon_mode` folds the value
    /// to one of the five. Anything but an octal digit is
    /// `error.InvalidMode` ("malformed mode in tree entry").
    pub const ParseError = error{InvalidMode};

    pub fn parse(octal: []const u8) Mode.ParseError!Mode {
        return canonical(try valueOf(octal));
    }

    /// The number an octal tree field is, read as `parse` reads it.
    fn valueOf(octal: []const u8) Mode.ParseError!u32 {
        if (octal.len == 0) return error.InvalidMode;
        var value: u32 = 0;
        for (octal) |c| {
            if (c < '0' or c > '7') return error.InvalidMode;
            value = value *% 8 +% (c - '0');
        }
        return value;
    }

    /// git's `canon_mode`: a regular file is executable by its owner's bit
    /// alone, a link and a directory are theirs by type, and every other
    /// value, `0` among them, is a gitlink.
    pub fn canonical(value: u32) Mode {
        return switch (value & 0o170000) {
            0o100000 => if (value & 0o100 != 0) .exec else .file,
            0o120000 => .symlink,
            0o040000 => .tree,
            else => .gitlink,
        };
    }

    /// Errors from `fromRaw`.
    pub const FromRawError = error{InvalidMode};

    /// The mode a numeric value names, normalising the historical spellings.
    pub fn fromRaw(value: u32) FromRawError!Mode {
        return switch (value) {
            0o040000, 0 => .tree,
            0o120000 => .symlink,
            0o160000 => .gitlink,
            else => switch (value & 0o170000) {
                0o100000 => if (value & 0o111 != 0) .exec else .file,
                else => error.InvalidMode,
            },
        };
    }
};

/// How deep trees nest before a walk of them stops: git's
/// `core.maxTreeDepth` default, which keeps a hostile tree from running a
/// recursive walk off its stack. Every walk over trees in relic stops here
/// with `error.TreeTooDeep`.
pub const max_tree_depth = 2048;

/// Errors from reading a tree object.
pub const TreeParseError = error{
    /// An entry ran off the end of the object.
    TruncatedTree,
    /// An entry's mode field was not octal, or named no mode git writes.
    InvalidMode,
    /// An entry had an empty name, or a name holding `/` or NUL.
    InvalidEntryName,
};

/// A tree object: a sorted list of `<octal mode> SP <name> NUL <raw hash>`.
///
/// Borrows the bytes it was parsed from. The entry order is the object's own
/// and is never re-sorted on the way out, because the order is part of the
/// name.
pub const Tree = struct {
    kind: Kind,
    bytes: []const u8,

    /// One line of a tree.
    pub const Entry = struct {
        mode: Mode,
        /// One path component. Borrowed from the tree's bytes.
        name: []const u8,
        oid: Oid,
        /// The number the tree has for the mode where it is not `mode`'s
        /// own, as the `100664` of trees git once wrote is not.
        raw_mode: ?u32 = null,

        /// git's sort key: the name for a blob, the name with `/` appended
        /// for a subtree. `writeKey` fills `buf`, which must hold
        /// `name.len + 1` bytes.
        pub fn sortKey(e: Tree.Entry, buf: []u8) []const u8 {
            @memcpy(buf[0..e.name.len], e.name);
            if (!e.mode.isTree()) return buf[0..e.name.len];
            buf[e.name.len] = '/';
            return buf[0 .. e.name.len + 1];
        }
    };

    /// A tree over `bytes`, which must outlive it.
    ///
    /// Nothing is walked here; a malformed entry is found by the iterator.
    pub fn parse(kind: Kind, bytes: []const u8) Tree {
        return .{ .kind = kind, .bytes = bytes };
    }

    /// A walk over the entries, in the order the object holds them.
    pub fn iterate(tree: Tree) Iterator {
        return .{ .tree = tree, .offset = 0 };
    }

    /// The entry named `name`, or `null`.
    ///
    /// A linear walk: a tree is sorted by git's key and not by plain name, so
    /// a bisection here would be wrong for a subtree.
    pub fn find(tree: Tree, name: []const u8) TreeParseError!?Entry {
        var it = tree.iterate();
        while (try it.next()) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry;
        }
        return null;
    }

    /// How many entries the tree has. Walks it.
    pub fn count(tree: Tree) TreeParseError!usize {
        var it = tree.iterate();
        var n: usize = 0;
        while (try it.next()) |_| n += 1;
        return n;
    }

    /// A walk over a tree's entries.
    pub const Iterator = struct {
        tree: Tree,
        offset: usize,

        /// The next entry, or `null` at the end.
        pub fn next(it: *Iterator) TreeParseError!?Tree.Entry {
            const bytes = it.tree.bytes;
            if (it.offset >= bytes.len) return null;
            const rest = bytes[it.offset..];
            const space = std.mem.findScalar(u8, rest, ' ') orelse return error.TruncatedTree;
            const value = try Mode.valueOf(rest[0..space]);
            const mode: Mode = .canonical(value);
            const after_mode = rest[space + 1 ..];
            const nul = std.mem.findScalar(u8, after_mode, 0) orelse return error.TruncatedTree;
            const name = after_mode[0..nul];
            // An empty name is "empty filename in tree entry". A name with a
            // `/` in it reads, as git reads one, and is checked out as the
            // path it spells under the checkout's path rules; fsck reports it
            // (`fullPathname`).
            if (name.len == 0) return error.InvalidEntryName;
            const raw_len = it.tree.kind.rawLen();
            const oid_start = space + 1 + nul + 1;
            if (rest.len < oid_start + raw_len) return error.TruncatedTree;
            const oid = Oid.fromCut(it.tree.kind, rest[oid_start..][0..raw_len]);
            it.offset += oid_start + raw_len;
            return .{ .mode = mode, .name = name, .oid = oid, .raw_mode = if (value == mode.raw()) null else value };
        }
    };

    /// Builds a tree object's bytes.
    ///
    /// Entries may be added in any order; `write` sorts them by git's rule,
    /// which is the name for a blob and the name with `/` appended for a
    /// subtree — so `a.c` sorts before the subtree `a` and `a0` after it.
    pub const Builder = struct {
        pub const Error = ErrorNamespace.Error;

        gpa: Allocator,
        kind: Kind,
        entries: std.ArrayList(Owned) = .empty,
        /// The names added so far, borrowed from `entries`, so a duplicate
        /// is found without a scan.
        names: std.StringHashMapUnmanaged(void) = .empty,

        const Owned = struct { mode: Mode, name: []u8, oid: Oid, raw_mode: ?u32 };

        /// Errors from adding an entry.
        pub const AddError = Allocator.Error || error{
            /// Two entries with the same name. A tree with a duplicate is one
            /// `git fsck` reports, so it is refused here.
            DuplicateEntry,
            /// A name that is empty, holds `/` or NUL, or is one a working
            /// tree must never be asked to create.
            InvalidEntryName,
            /// The object name uses a different hash format from the tree.
            ObjectFormatMismatch,
        };

        /// A builder for a tree of `kind` object names.
        pub fn init(gpa: Allocator, kind: Kind) Tree.Builder {
            return .{ .gpa = gpa, .kind = kind };
        }

        /// Release the builder.
        pub fn deinit(b: *Builder) void {
            for (b.entries.items) |e| b.gpa.free(e.name);
            b.entries.deinit(b.gpa);
            b.names.deinit(b.gpa);
            b.* = undefined;
        }

        /// Add one entry. `name` is copied.
        pub fn add(b: *Builder, mode: Mode, name: []const u8, oid: Oid) AddError!void {
            return b.addEntry(.{ .mode = mode, .name = name, .oid = oid });
        }

        /// Add `entry` as another tree has it, its `raw_mode` among it. Its
        /// name is copied.
        pub fn addEntry(b: *Builder, entry: Tree.Entry) AddError!void {
            const name = entry.name;
            const oid = entry.oid;
            if (oid.kind != b.kind) return error.ObjectFormatMismatch;
            if (name.len == 0) return error.InvalidEntryName;
            if (std.mem.findScalar(u8, name, '/') != null) return error.InvalidEntryName;
            if (std.mem.findScalar(u8, name, 0) != null) return error.InvalidEntryName;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InvalidEntryName;
            if (b.names.contains(name)) return error.DuplicateEntry;
            try b.entries.ensureUnusedCapacity(b.gpa, 1);
            try b.names.ensureUnusedCapacity(b.gpa, 1);
            const copy = try b.gpa.dupe(u8, name);
            b.names.putAssumeCapacity(copy, {});
            b.entries.appendAssumeCapacity(.{ .mode = entry.mode, .name = copy, .oid = oid, .raw_mode = entry.raw_mode });
        }

        /// How many entries have been added.
        pub fn count(b: *const Builder) usize {
            return b.entries.items.len;
        }

        /// The tree object's bytes, sorted. The result is the caller's.
        pub fn build(b: *Builder) Allocator.Error![]u8 {
            // Unique: `add` refuses a name twice.
            std.mem.sortUnstable(Owned, b.entries.items, {}, lessThan);
            var out: std.Io.Writer.Allocating = .init(b.gpa);
            errdefer out.deinit();
            const w = &out.writer;
            for (b.entries.items) |e| {
                w.print("{o}", .{e.raw_mode orelse e.mode.raw()}) catch return error.OutOfMemory;
                w.writeByte(' ') catch return error.OutOfMemory;
                w.writeAll(e.name) catch return error.OutOfMemory;
                w.writeByte(0) catch return error.OutOfMemory;
                w.writeAll(e.oid.raw()) catch return error.OutOfMemory;
            }
            return out.toOwnedSlice();
        }

        /// git's `base_name_compare`: a tree sorts as its name and a `/`,
        /// however long the name is.
        fn lessThan(_: void, a: Owned, b_: Owned) bool {
            const len = @min(a.name.len, b_.name.len);
            const order = std.mem.order(u8, a.name[0..len], b_.name[0..len]);
            if (order != .eq) return order == .lt;
            const ca: u8 = if (len < a.name.len) a.name[len] else if (a.mode == .tree) '/' else 0;
            const cb: u8 = if (len < b_.name.len) b_.name[len] else if (b_.mode == .tree) '/' else 0;
            return ca < cb;
        }
    };
};

/// Who did something, and when.
///
/// The time is the caller's: nothing in this package reads a clock, so a test
/// is deterministic and a replay exact.
pub const Signature = struct {
    name: []const u8,
    email: []const u8,
    /// Seconds since the Unix epoch.
    when_secs: i64,
    /// Minutes east of UTC. `+0100` is 60, `-0500` is -300.
    offset_minutes: i16,

    /// Errors from reading an identity line.
    pub const ParseError = error{
        /// No `<` or no `>` in the line.
        MalformedSignature,
        /// The seconds or the offset were not a number.
        InvalidSignatureTime,
    };

    /// `Name <email> secs ±hhmm`, appended to `w`, the name and the email
    /// as git's `fmt_ident` writes them: each a C string, so up to its
    /// first NUL, cut of what git calls crud at either end (a control byte
    /// or a space, or one of `,:;<>"\'`), and with the `<`, `>` and newlines
    /// inside left out, so the line always reads back, `parse` giving the
    /// name and the email as written here.
    ///
    /// `strictness` is git's `IDENT_STRICT`. Strict, as a commit and a tag
    /// are made, a name with nothing left, empty or all crud, is
    /// `error.InvalidSignature`, as git refuses it ("empty ident name not
    /// allowed", "name consists only of disallowed characters"). Lenient,
    /// as a reflog entry is written, nothing is refused and such a name is
    /// written empty; where git's lenient ident is given an empty name it
    /// asks the system for the account's, which is the caller's to have
    /// done. An email may be empty either way, as git's may.
    pub const WriteError = Io.Writer.Error || error{InvalidSignature};

    /// git's `IDENT_STRICT` flag to `fmt_ident`.
    pub const Strictness = enum {
        /// A commit's author and committer and a tag's tagger.
        strict,
        /// A reflog entry's.
        lenient,
    };

    pub fn write(sig: Signature, w: *Io.Writer, strictness: Strictness) WriteError!void {
        if (strictness == .strict and crud.trimmed(sig.name).len == 0) return error.InvalidSignature;
        try crud.writePerson(w, sig.name, sig.email);
        const sign: u8 = if (sig.offset_minutes < 0) '-' else '+';
        const abs: u32 = @intCast(@abs(sig.offset_minutes));
        try w.print(" {d} {c}{d:0>2}{d:0>2}", .{
            sig.when_secs,
            sign,
            abs / 60,
            abs % 60,
        });
    }

    /// The ident a commit has where its line is missing or unreadable.
    pub const unknown: Signature = .{ .name = "", .email = "", .when_secs = 0, .offset_minutes = 0 };

    /// Read `Name <email> secs ±hhmm` as git's `split_ident_line` reads it,
    /// and its date as `show_ident_date` takes it. Borrows `line`.
    ///
    /// The name ends at the last non-space before the first `<`, the email
    /// at the first `>` after it, and the date starts after the last `>`. A
    /// line whose date or zone is missing or malformed is a person with no
    /// date, as git reads it: a time of zero and an offset of zero. A time
    /// that does not fit is zero, as git's `date_overflows` makes it. A
    /// minus before the digits is the time before 1970 git's commit reader
    /// takes as its unsigned wrap.
    pub fn parse(line: []const u8) Signature.ParseError!Signature {
        const lt = std.mem.findScalar(u8, line, '<') orelse return error.MalformedSignature;
        const gt = std.mem.findScalarPos(u8, line, lt, '>') orelse return error.MalformedSignature;
        var name = line[0..lt];
        while (name.len > 0 and ctype.isSpace(name[name.len - 1])) name = name[0 .. name.len - 1];
        const email = line[lt + 1 .. gt];
        const person: Signature = .{ .name = name, .email = email, .when_secs = 0, .offset_minutes = 0 };
        // The trailing `>` of a broken ident with another one in its email.
        var at = (std.mem.findScalarLast(u8, line, '>') orelse gt) + 1;
        while (at < line.len and ctype.isSpace(line[at])) at += 1;
        const negative = at < line.len and line[at] == '-';
        const date_begin = if (negative) at + 1 else at;
        var date_end = date_begin;
        while (date_end < line.len and std.ascii.isDigit(line[date_end])) date_end += 1;
        if (date_end == date_begin) return person;
        var tz = date_end;
        while (tz < line.len and ctype.isSpace(line[tz])) tz += 1;
        if (tz >= line.len or (line[tz] != '+' and line[tz] != '-')) return person;
        var tz_end = tz + 1;
        while (tz_end < line.len and std.ascii.isDigit(line[tz_end])) tz_end += 1;
        if (tz_end == tz + 1) return person;
        const magnitude = decimal.digits(i64, line[date_begin..date_end]) orelse 0;
        // `strtol` of the zone as git shows it: `±hhmm` as one number.
        const hhmm = decimal.strtol(line[tz..tz_end], 10, 64).value;
        const minutes = @divTrunc(hhmm, 100) * 60 + @rem(hhmm, 100);
        return .{
            .name = name,
            .email = email,
            .when_secs = if (negative) -magnitude else magnitude,
            .offset_minutes = std.math.cast(i16, minutes) orelse 0,
        };
    }
};

test "an ident reads as git's split_ident_line reads it: the date after the last >, a malformed tail a person with no date" {
    const plain = try Signature.parse("Ada  <a@b> 100 +0130");
    try std.testing.expectEqualStrings("Ada", plain.name);
    try expect.equal(@as(i64, 100), plain.when_secs);
    try expect.equal(@as(i16, 90), plain.offset_minutes);
    try expect.equal(@as(i16, -300), (try Signature.parse("A <a@b> 1 -0500")).offset_minutes);
    // The zone's digits as far as they go, `+0x00` being `+0`.
    try expect.equal(@as(i16, 0), (try Signature.parse("A <a@b> 1 +0x00")).offset_minutes);
    for ([_][]const u8{ "A <a@b>", "A <a@b> x +0000", "A <a@b> 1", "A <a@b> 1 0000", "A <a@b> 1 +" }) |line| {
        const sig = try Signature.parse(line);
        try expect.equal(@as(i64, 0), sig.when_secs);
        try expect.equal(@as(i16, 0), sig.offset_minutes);
    }
    const broken = try Signature.parse("A <a@b>c> 7 +0000");
    try std.testing.expectEqualStrings("a@b", broken.email);
    try expect.equal(@as(i64, 7), broken.when_secs);
    try expect.failure(error.MalformedSignature, Signature.parse("A a@b 1 +0000"));
}

test "a tree builder refuses an object name from another hash format" {
    const gpa = std.testing.allocator;
    var builder: Tree.Builder = .init(gpa, .sha256);
    defer builder.deinit();
    try expect.failure(
        error.ObjectFormatMismatch,
        builder.add(.file, "file.txt", Oid.zero(.sha1)),
    );
}

/// A header a commit or a tag carries that this package does not interpret.
///
/// `gpgsig` and `mergetag` are the ones git writes. The value is the unfolded
/// bytes: git prefixes every continuation line with a space, including the
/// empty ones, and `Commit.parse` takes that space off.
pub const ExtraHeader = struct {
    name: []const u8,
    /// Owned by the object it came from, or by the caller who built it.
    value: []const u8,
};

/// Errors from reading a commit or a tag.
pub const ParseError = error{
    /// A header line with no space in it, or a body with no blank line
    /// before it.
    MalformedObject,
    /// The required `tree` header was missing, or `object` on a tag.
    MissingHeader,
    /// A header carrying an object name whose text was not one.
    InvalidObjectId,
    /// An identity line that was not `Name <email> secs ±hhmm`.
    MalformedSignature,
    InvalidSignatureTime,
    UnknownObjectType,
} || Allocator.Error;

/// Where a commit or tag header's value lies in the object's bytes.
pub const HeaderSpan = struct { start: usize, end: usize };

/// git's `find_commit_header`: the first line of the value of the first
/// header named exactly `key` at or after `from`, before the blank line
/// that ends the headers. The one header search for every reader that
/// does not parse the whole object.
pub fn findHeader(buf: []const u8, from: usize, key: []const u8) ?HeaderSpan {
    var line = from;
    while (line < buf.len and buf[line] != '\n') {
        const eol = std.mem.findScalarPos(u8, buf, line, '\n') orelse buf.len;
        const text = buf[line..eol];
        if (text.len > key.len and std.mem.startsWith(u8, text, key) and text[key.len] == ' ') {
            return .{ .start = line + key.len + 1, .end = eol };
        }
        line = eol + 1;
    }
    return null;
}

/// A commit object.
///
/// `parse` allocates the parent list and the extra headers and borrows
/// everything else from the object's bytes, so the bytes must outlive it.
pub const Commit = struct {
    pub const Error = ErrorNamespace.Error;

    kind: Kind,
    tree: Oid,
    /// In the order the object holds them, which is significant: the first is
    /// the first parent.
    parents: []const Oid,
    author: Signature,
    /// What follows `author ` on the line itself, for `Fields.author_line`:
    /// `author` holds only what git reads out of it. `null` where the commit
    /// has no such line.
    author_line: ?[]const u8 = null,
    committer: Signature,
    /// The author or committer line was missing or did not read as an
    /// ident: git reads such a commit, and shows the ident it could not
    /// read as empty; `author` and `committer` are `Signature.unknown` then.
    /// fsck refuses one.
    malformed_idents: bool = false,
    /// `encoding`, if the object carries one.
    encoding: ?[]const u8,
    /// Every header that is not one of the above, in order, unfolded.
    extra: []const ExtraHeader,
    /// Everything after the blank line, byte for byte.
    message: []const u8,

    arena: ?std.heap.ArenaAllocator.State = null,
    gpa: ?Allocator = null,

    /// Release what `parse` allocated.
    pub fn deinit(c: *Commit) void {
        if (c.gpa) |gpa| {
            if (c.arena) |state| {
                var arena = state.promote(gpa);
                arena.deinit();
            }
        }
        c.* = undefined;
    }

    /// Read a commit object's bytes.
    pub fn parse(gpa: Allocator, kind: Kind, bytes: []const u8) Self.ParseError!Commit {
        var arena_instance: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena_instance.deinit();
        const arena = arena_instance.allocator();

        var parents: std.ArrayList(Oid) = .empty;
        var extra: std.ArrayList(ExtraHeader) = .empty;
        var author: ?Signature = null;
        var author_line: ?[]const u8 = null;
        var committer: ?Signature = null;
        var malformed_idents = false;
        var encoding: ?[]const u8 = null;

        // git reads a commit's tree from the first line and its parents
        // from the lines straight after it, and nowhere else, so a `tree`
        // or `parent` further down is an extra header like any other.
        var rest = bytes;
        const tree_line = takeLine(&rest);
        if (!std.mem.startsWith(u8, tree_line, "tree ")) return error.MissingHeader;
        const tree = Oid.parse(kind, tree_line["tree ".len..]) catch return error.InvalidObjectId;
        while (std.mem.startsWith(u8, rest, "parent ")) {
            const line = takeLine(&rest);
            const oid = Oid.parse(kind, line["parent ".len..]) catch return error.InvalidObjectId;
            try parents.append(arena, oid);
        }

        while (true) {
            if (rest.len == 0) break;
            if (rest[0] == '\n') {
                rest = rest[1..];
                break;
            }
            const line = takeLine(&rest);
            // A line with no space is a header named by all of it, with no
            // value, as git's `read_commit_extra_header_lines` keeps one.
            const space = std.mem.findScalar(u8, line, ' ') orelse line.len;
            const key = line[0..space];
            const value = try unfold(arena, if (space < line.len) line[space + 1 ..] else "", &rest);

            // The first of each is the one git reads.
            if (author == null and std.mem.eql(u8, key, "author")) {
                if (space < line.len) author_line = line[space + 1 ..];
                author = Signature.parse(value) catch blk: {
                    malformed_idents = true;
                    break :blk Signature.unknown;
                };
            } else if (committer == null and std.mem.eql(u8, key, "committer")) {
                committer = Signature.parse(value) catch blk: {
                    malformed_idents = true;
                    break :blk Signature.unknown;
                };
            } else if (encoding == null and std.mem.eql(u8, key, "encoding")) {
                encoding = value;
            } else {
                try extra.append(arena, .{ .name = key, .value = value });
            }
        }

        return .{
            .kind = kind,
            .tree = tree,
            .parents = parents.items,
            .author = author orelse Signature.unknown,
            .author_line = author_line,
            .committer = committer orelse Signature.unknown,
            .malformed_idents = malformed_idents or author == null or committer == null,
            .encoding = encoding,
            .extra = extra.items,
            .message = rest,
            .arena = arena_instance.state,
            .gpa = gpa,
        };
    }

    /// The value of the extra header named `name`, unfolded, or `null`.
    ///
    /// `gpgsig` is the one a caller usually wants; the bytes come back with
    /// git's leading continuation space removed from every line, which is the
    /// form a signature verifier takes.
    pub fn extraHeader(c: Commit, name: []const u8) ?[]const u8 {
        for (c.extra) |h| {
            if (std.mem.eql(u8, h.name, name)) return h.value;
        }
        return null;
    }

    /// What a commit is made of, on the way in.
    pub const Fields = struct {
        tree: Oid,
        parents: []const Oid = &.{},
        author: Signature,
        /// The author of an existing commit, copied byte for byte in place
        /// of `author`: a `Commit.author_line`, which git's cherry-pick,
        /// rebase, replay and history carry over whatever it holds, where
        /// `author` is held to what git lets a new commit have.
        author_line: ?[]const u8 = null,
        committer: Signature,
        encoding: ?[]const u8 = null,
        extra: []const ExtraHeader = &.{},
        message: []const u8,
    };

    /// Errors from writing a commit.
    pub const WriteError = Io.Writer.Error || error{
        /// An identity whose name is empty or all crud, or an
        /// `author_line` holding a newline or a NUL.
        InvalidSignature,
        /// A parent, or the tree, named with a different hash than the
        /// commit.
        MixedHashKinds,
    };

    /// Append a commit object's bytes to `w`, in git's header order: tree,
    /// parents in order, author, committer, encoding, extra headers, a blank
    /// line, the message.
    pub fn write(w: *Io.Writer, kind: Kind, f: Fields) WriteError!void {
        if (f.tree.kind != kind) return error.MixedHashKinds;
        var hex: [hash.max_hex_len]u8 = undefined;
        try w.print("tree {s}\n", .{f.tree.hex(&hex)});
        for (f.parents) |p| {
            if (p.kind != kind) return error.MixedHashKinds;
            try w.print("parent {s}\n", .{p.hex(&hex)});
        }
        try w.writeAll("author ");
        if (f.author_line) |line| {
            if (std.mem.findAny(u8, line, "\n\x00") != null) return error.InvalidSignature;
            try w.writeAll(line);
        } else try f.author.write(w, .strict);
        try w.writeAll("\ncommitter ");
        try f.committer.write(w, .strict);
        try w.writeByte('\n');
        if (f.encoding) |e| try w.print("encoding {s}\n", .{e});
        for (f.extra) |h| try writeFolded(w, h);
        try w.writeByte('\n');
        try w.writeAll(f.message);
    }

    /// Errors from `build`.
    pub const BuildError = WriteError || Allocator.Error;

    /// The bytes of a commit object. The result is the caller's.
    pub fn build(gpa: Allocator, kind: Kind, f: Fields) BuildError![]u8 {
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        write(&out.writer, kind, f) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            else => |e| return e,
        };
        return out.toOwnedSlice();
    }
};

/// The next line of `rest`, without its newline, and `rest` moved past it.
fn takeLine(rest: *[]const u8) []const u8 {
    const text = rest.*;
    const nl = std.mem.findScalar(u8, text, '\n') orelse text.len;
    rest.* = if (nl < text.len) text[nl + 1 ..] else text[text.len..];
    return text[0..nl];
}

/// A header's value with its continuation lines folded in, and `rest` moved
/// past them. A continuation line begins with a space, which is dropped;
/// the newlines are kept. The lines are measured first and copied once, so
/// a value of many lines costs its length and no more.
fn unfold(arena: Allocator, value: []const u8, rest: *[]const u8) Allocator.Error![]const u8 {
    // Each continuation line's space becomes the newline before it.
    var len = value.len;
    var scan = rest.*;
    while (scan.len > 0 and scan[0] == ' ') len += takeLine(&scan).len;
    if (scan.len == rest.*.len) return value;
    const out = try arena.alloc(u8, len);
    @memcpy(out[0..value.len], value);
    var at = value.len;
    while (rest.*.len > 0 and rest.*[0] == ' ') {
        const cont = takeLine(rest)[1..];
        out[at] = '\n';
        @memcpy(out[at + 1 ..][0..cont.len], cont);
        at += 1 + cont.len;
    }
    return out;
}

fn writeFolded(w: *Io.Writer, h: ExtraHeader) Io.Writer.Error!void {
    try w.writeAll(h.name);
    try w.writeByte(' ');
    var it = std.mem.splitScalar(u8, h.value, '\n');
    var first = true;
    while (it.next()) |line| {
        if (!first) {
            try w.writeByte('\n');
            try w.writeByte(' ');
        }
        try w.writeAll(line);
        first = false;
    }
    try w.writeByte('\n');
}

/// An annotated tag object.
///
/// A lightweight tag is a ref and no object at all; this is the other kind.
pub const Tag = struct {
    pub const Error = ErrorNamespace.Error;

    kind: Kind,
    /// What the tag points at.
    target: Oid,
    target_type: Type,
    /// The tag's own name, which the object repeats.
    name: []const u8,
    /// Absent on a tag written by a tool that leaves it out.
    tagger: ?Signature,
    extra: []const ExtraHeader,
    message: []const u8,

    arena: ?std.heap.ArenaAllocator.State = null,
    gpa: ?Allocator = null,

    /// Release what `parse` allocated.
    pub fn deinit(t: *Tag) void {
        if (t.gpa) |gpa| {
            if (t.arena) |state| {
                var arena = state.promote(gpa);
                arena.deinit();
            }
        }
        t.* = undefined;
    }

    /// Read a tag object's bytes.
    pub fn parse(gpa: Allocator, kind: Kind, bytes: []const u8) Self.ParseError!Tag {
        var arena_instance: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena_instance.deinit();
        const arena = arena_instance.allocator();

        var extra: std.ArrayList(ExtraHeader) = .empty;
        var tagger: ?Signature = null;

        // git reads `object`, `type` and `tag` from the first three lines
        // and `tagger` from the fourth, so the same names further down are
        // extra headers like any other.
        var rest = bytes;
        const object_line = takeLine(&rest);
        if (!std.mem.startsWith(u8, object_line, "object ")) return error.MissingHeader;
        const target = Oid.parse(kind, object_line["object ".len..]) catch return error.InvalidObjectId;
        const type_line = takeLine(&rest);
        if (!std.mem.startsWith(u8, type_line, "type ")) return error.MissingHeader;
        const target_type = try Type.parse(type_line["type ".len..]);
        const name_line = takeLine(&rest);
        if (!std.mem.startsWith(u8, name_line, "tag ")) return error.MissingHeader;
        const name = name_line["tag ".len..];

        var first = true;
        while (true) {
            if (rest.len == 0) break;
            if (rest[0] == '\n') {
                rest = rest[1..];
                break;
            }
            const line = takeLine(&rest);
            // A line with no space is a header named by all of it, with no
            // value, as git's `read_commit_extra_header_lines` keeps one.
            const space = std.mem.findScalar(u8, line, ' ') orelse line.len;
            const key = line[0..space];
            const value = try unfold(arena, if (space < line.len) line[space + 1 ..] else "", &rest);

            if (first and std.mem.eql(u8, key, "tagger")) {
                // An ident git cannot read is a tag with no tagger, as git
                // reads it; fsck refuses one.
                tagger = Signature.parse(value) catch null;
            } else {
                try extra.append(arena, .{ .name = key, .value = value });
            }
            first = false;
        }

        return .{
            .kind = kind,
            .target = target,
            .target_type = target_type,
            .name = name,
            .tagger = tagger,
            .extra = extra.items,
            .message = rest,
            .arena = arena_instance.state,
            .gpa = gpa,
        };
    }

    /// The value of the extra header named `name`, or `null`.
    pub fn extraHeader(t: Tag, name: []const u8) ?[]const u8 {
        for (t.extra) |h| {
            if (std.mem.eql(u8, h.name, name)) return h.value;
        }
        return null;
    }

    /// What a tag is made of, on the way in.
    pub const Fields = struct {
        target: Oid,
        target_type: Type,
        name: []const u8,
        tagger: ?Signature = null,
        extra: []const ExtraHeader = &.{},
        message: []const u8,
    };

    /// Errors from writing a tag.
    pub const WriteError = Commit.WriteError;

    /// Append a tag object's bytes to `w`, in git's header order: object,
    /// type, tag, tagger, extra headers, a blank line, the message.
    pub fn write(w: *Io.Writer, kind: Kind, f: Fields) WriteError!void {
        if (f.target.kind != kind) return error.MixedHashKinds;
        var hex: [hash.max_hex_len]u8 = undefined;
        try w.print("object {s}\n", .{f.target.hex(&hex)});
        try w.print("type {s}\n", .{f.target_type.name()});
        try w.print("tag {s}\n", .{f.name});
        if (f.tagger) |t| {
            try w.writeAll("tagger ");
            try t.write(w, .strict);
            try w.writeByte('\n');
        }
        for (f.extra) |h| try writeFolded(w, h);
        try w.writeByte('\n');
        try w.writeAll(f.message);
    }

    /// Errors from `build`.
    pub const BuildError = WriteError || Allocator.Error;

    /// The bytes of a tag object. The result is the caller's.
    pub fn build(gpa: Allocator, kind: Kind, f: Fields) BuildError![]u8 {
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        write(&out.writer, kind, f) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            else => |e| return e,
        };
        return out.toOwnedSlice();
    }
};

test "tree entries sort by git's rule" {
    const gpa = std.testing.allocator;
    var b: Tree.Builder = .init(gpa, .sha1);
    defer b.deinit();
    const oid = try Oid.parse(.sha1, &@as([40]u8, @splat('0')));
    try b.add(.tree, "a", oid);
    try b.add(.file, "a.c", oid);
    try b.add(.file, "a0", oid);
    const bytes = try b.build();
    defer gpa.free(bytes);

    var tree: Tree = .parse(.sha1, bytes);
    var it = tree.iterate();
    try std.testing.expectEqualStrings("a.c", (try it.next()).?.name);
    try std.testing.expectEqualStrings("a", (try it.next()).?.name);
    try std.testing.expectEqualStrings("a0", (try it.next()).?.name);
    try std.testing.expect((try it.next()) == null);
}

test "a duplicate entry is refused" {
    const gpa = std.testing.allocator;
    var b: Tree.Builder = .init(gpa, .sha1);
    defer b.deinit();
    const oid = try Oid.parse(.sha1, &@as([40]u8, @splat('0')));
    try b.add(.file, "a", oid);
    try expect.failure(error.DuplicateEntry, b.add(.file, "a", oid));
    try expect.failure(error.DuplicateEntry, b.add(.tree, "a", oid));
    try expect.failure(error.InvalidEntryName, b.add(.file, "a/b", oid));
}

test "a tree of many entries is built in what sorting them costs, and still refuses a name twice" {
    const gpa = std.testing.allocator;
    var b: Tree.Builder = .init(gpa, .sha1);
    defer b.deinit();
    const oid = try Oid.parse(.sha1, &@as([40]u8, @splat('0')));
    // Each add once scanned every entry before it: four hundred million
    // comparisons here, and seconds even when optimised.
    const count = 20_000;
    var name: [16]u8 = undefined;
    for (0..count) |i| try b.add(.file, try std.mem.print(&name, "f{d}", .{count - i}), oid);
    try expect.failure(error.DuplicateEntry, b.add(.tree, "f7", oid));
    const bytes = try b.build();
    defer gpa.free(bytes);
    try std.testing.expect(std.mem.startsWith(u8, bytes, "100644 f1\x00"));
}

test "a tree with one file has the name git gives it" {
    const gpa = std.testing.allocator;
    // The tree holding one file `a` whose blob is the empty blob.
    var b: Tree.Builder = .init(gpa, .sha1);
    defer b.deinit();
    try b.add(.file, "a", try Oid.parse(.sha1, "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391"));
    const bytes = try b.build();
    defer gpa.free(bytes);
    const oid = hash.Hasher.object(.sha1, "tree", bytes);
    var hex: [hash.max_hex_len]u8 = undefined;
    try std.testing.expectEqualStrings("496d6428b9cf92981dc9495211e6e1120fb6f2ba", oid.hex(&hex));
}

test "commit round trip keeps parent order and header order" {
    const gpa = std.testing.allocator;
    const tree = try Oid.parse(.sha1, "496d6428b9cf92981dc9495211e6e1120fb6f2ba");
    const p1 = try Oid.parse(.sha1, &@as([40]u8, @splat('1')));
    const p2 = try Oid.parse(.sha1, &@as([40]u8, @splat('2')));
    const sig: Signature = .{
        .name = "Ada",
        .email = "ada@example.com",
        .when_secs = 1_700_000_000,
        .offset_minutes = -300,
    };
    const bytes = try Commit.build(gpa, .sha1, .{
        .tree = tree,
        .parents = &.{ p1, p2 },
        .author = sig,
        .committer = sig,
        .extra = &.{.{ .name = "gpgsig", .value = "-----BEGIN-----\n\nline\n-----END-----" }},
        .message = "subject\n",
    });
    defer gpa.free(bytes);

    try std.testing.expect(std.mem.startsWith(u8, bytes, "tree 496d6428"));
    try std.testing.expect(std.mem.find(u8, bytes, "author Ada <ada@example.com> 1700000000 -0500\n") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "gpgsig -----BEGIN-----\n \n line\n -----END-----\n") != null);

    var c = try Commit.parse(gpa, .sha1, bytes);
    defer c.deinit();
    try std.testing.expect(c.tree.eql(tree));
    try expect.equal(@as(usize, 2), c.parents.len);
    try std.testing.expect(c.parents[0].eql(p1));
    try std.testing.expect(c.parents[1].eql(p2));
    try std.testing.expectEqualStrings("subject\n", c.message);
    try std.testing.expectEqualStrings(
        "-----BEGIN-----\n\nline\n-----END-----",
        c.extraHeader("gpgsig").?,
    );
    try expect.equal(@as(i16, -300), c.author.offset_minutes);
}

test "an author line copied from a commit is written byte for byte, and nothing but one line" {
    const gpa = std.testing.allocator;
    const tree = try Oid.parse(.sha1, "496d6428b9cf92981dc9495211e6e1120fb6f2ba");
    const who: Signature = .{ .name = "W", .email = "w@x", .when_secs = 5, .offset_minutes = 0 };
    for ([_][]const u8{ " <joe@host> 1 +0000", "\"Ada\" <ada@x> 1 +0000", "Ada, <ada@x> 0001 -0000", "Ada <ada@x>", "Ada" }) |line| {
        const bytes = try Commit.build(gpa, .sha1, .{ .tree = tree, .author = who, .author_line = line, .committer = who, .message = "m\n" });
        defer gpa.free(bytes);
        var c = try Commit.parse(gpa, .sha1, bytes);
        defer c.deinit();
        try std.testing.expectEqualStrings(line, c.author_line.?);
        try expect.equal(@as(i64, 5), c.committer.when_secs);
    }
    for ([_][]const u8{ "A <a@b> 1 +0000\ntree x", "A\x00 <a@b> 1 +0000" }) |line| {
        try expect.failure(error.InvalidSignature, Commit.build(gpa, .sha1, .{ .tree = tree, .author = who, .author_line = line, .committer = who, .message = "m\n" }));
    }
    var none = try Commit.parse(gpa, .sha1, "tree 496d6428b9cf92981dc9495211e6e1120fb6f2ba\n\nm\n");
    defer none.deinit();
    try std.testing.expect(none.author_line == null);
}

test "a commit's tree is its first line and its parents the lines after, as git reads them" {
    const gpa = std.testing.allocator;
    const zero = &@as([40]u8, @splat('0'));
    const one = &@as([40]u8, @splat('1'));
    const two = &@as([40]u8, @splat('2'));
    const ident = "A <a@b> 1 +0000";
    // A second tree, a parent after the identities, and a second author
    // are all extra headers: git reads the first tree and no parents.
    var c = try Commit.parse(gpa, .sha1, "tree " ++ zero ++ "\nauthor " ++ ident ++ "\ncommitter " ++ ident ++
        "\ntree " ++ one ++ "\nparent " ++ two ++ "\nauthor B <b@b> 2 +0000\n\nm\n");
    defer c.deinit();
    try std.testing.expect(c.tree.eql(try Oid.parse(.sha1, zero)));
    try expect.equal(@as(usize, 0), c.parents.len);
    try std.testing.expectEqualStrings("A", c.author.name);
    try expect.equal(@as(usize, 3), c.extra.len);
    try std.testing.expectEqualStrings("tree", c.extra[0].name);
    try std.testing.expectEqualStrings("parent", c.extra[1].name);
    try std.testing.expectEqualStrings("author", c.extra[2].name);
    // A tree anywhere but the first line is no tree.
    try expect.failure(error.MissingHeader, Commit.parse(gpa, .sha1, "author " ++ ident ++ "\ntree " ++ zero ++
        "\ncommitter " ++ ident ++ "\n\nm\n"));
}

test "a tag's object, type and name are its first three lines" {
    const gpa = std.testing.allocator;
    const zero = &@as([40]u8, @splat('0'));
    var t = try Tag.parse(gpa, .sha1, "object " ++ zero ++ "\ntype commit\ntag v1\ntagger A <a@b> 1 +0000\n" ++
        "object " ++ @as([40]u8, @splat('1')) ++ "\ntag v2\n\nm\n");
    defer t.deinit();
    try std.testing.expect(t.target.eql(try Oid.parse(.sha1, zero)));
    try std.testing.expectEqualStrings("v1", t.name);
    try std.testing.expect(t.tagger != null);
    try expect.equal(@as(usize, 2), t.extra.len);
    try expect.failure(error.MissingHeader, Tag.parse(gpa, .sha1, "type commit\nobject " ++ zero ++ "\ntag v1\n\nm\n"));
}

test "a header of many continuation lines costs its length to unfold, not its square" {
    const gpa = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    const ident = "A <a@b> 1 +0000";
    try bytes.appendSlice(gpa, "tree " ++ @as([40]u8, @splat('0')) ++ "\nauthor " ++ ident ++ "\ncommitter " ++ ident ++ "\ngpgsig -----BEGIN-----\n");
    const lines = 4000;
    for (0..lines) |_| try bytes.appendSlice(gpa, " " ++ @as([63]u8, @splat('x')) ++ "\n");
    try bytes.appendSlice(gpa, "\nm\n");
    const tag_bytes = try std.mem.replaceOwned(u8, gpa, bytes.items, "tree " ++ @as([40]u8, @splat('0')), "object " ++ @as([40]u8, @splat('0')) ++ "\ntype commit\ntag v1");
    defer gpa.free(tag_bytes);
    for ([_]bool{ false, true }) |tag| {
        var counting: std.testing.FailingAllocator = .init(gpa, .{});
        const value_len = if (tag) blk: {
            var t = try Tag.parse(counting.allocator(), .sha1, tag_bytes);
            defer t.deinit();
            break :blk t.extraHeader("gpgsig").?.len;
        } else blk: {
            var c = try Commit.parse(counting.allocator(), .sha1, bytes.items);
            defer c.deinit();
            break :blk c.extraHeader("gpgsig").?.len;
        };
        try expect.equal(@as(usize, "-----BEGIN-----".len + lines * 64), value_len);
        try std.testing.expect(counting.allocated_bytes < 4 * bytes.items.len);
    }
}

test "tag round trip" {
    const gpa = std.testing.allocator;
    const target = try Oid.parse(.sha1, &@as([40]u8, @splat('3')));
    const bytes = try Tag.build(gpa, .sha1, .{
        .target = target,
        .target_type = .commit,
        .name = "v1.0",
        .tagger = .{ .name = "Ada", .email = "ada@example.com", .when_secs = 1, .offset_minutes = 0 },
        .message = "release\n",
    });
    defer gpa.free(bytes);
    var t = try Tag.parse(gpa, .sha1, bytes);
    defer t.deinit();
    try std.testing.expect(t.target.eql(target));
    try expect.equal(Type.commit, t.target_type);
    try std.testing.expectEqualStrings("v1.0", t.name);
    try std.testing.expectEqualStrings("release\n", t.message);
}

test "modes read and write the way a tree carries them" {
    var buf: [6]u8 = undefined;
    try std.testing.expectEqualStrings("40000", Mode.tree.text(&buf));
    try std.testing.expectEqualStrings("100644", Mode.file.text(&buf));
    try std.testing.expectEqualStrings("120000", Mode.symlink.text(&buf));
    // Every mode's text is its value in octal, which is what parse reads back.
    for (std.enums.values(Mode)) |m| {
        var octal: [6]u8 = undefined;
        try std.testing.expectEqualStrings(try std.mem.print(&octal, "{o}", .{m.raw()}), m.text(&buf));
        try expect.equal(m, try Mode.parse(m.text(&buf)));
    }
    try expect.equal(Mode.file, try Mode.parse("100664"));
    try expect.equal(Mode.tree, try Mode.parse("40000"));
}

test "a tree's mode folds as git's canon_mode folds it" {
    // The owner's execute bit alone makes a file executable.
    try expect.equal(Mode.exec, try Mode.parse("100700"));
    try expect.equal(Mode.file, try Mode.parse("100655"));
    // A link and a directory by their type bits, whatever else is set.
    try expect.equal(Mode.symlink, try Mode.parse("120644"));
    try expect.equal(Mode.tree, try Mode.parse("040755"));
    // Everything else, nothing at all among it, is a gitlink.
    try expect.equal(Mode.gitlink, try Mode.parse("0"));
    try expect.equal(Mode.gitlink, try Mode.parse("777777"));
    try expect.equal(Mode.gitlink, try Mode.parse("1"));
    // As many digits as there are, wrapping as an unsigned int: eleven
    // digits leave the low 32 bits, here a file.
    try expect.equal(Mode.file, try Mode.parse("00000100644"));
    try expect.equal(Mode.file, try Mode.parse("40000100644"));
    try expect.failure(error.InvalidMode, Mode.parse(""));
    try expect.failure(error.InvalidMode, Mode.parse("10064x"));
    try expect.failure(error.InvalidMode, Mode.parse("-1"));
}

test "a loose object header parses and refuses a padded size" {
    const parsed = try parseHeader("blob 12\x00hello");
    try expect.equal(Type.blob, parsed.header.type);
    try expect.equal(@as(u64, 12), parsed.header.size);
    try expect.equal(@as(usize, 8), parsed.len);
    try expect.failure(error.InvalidObjectSize, parseHeader("blob 012\x00"));
    try expect.failure(error.InvalidObjectSize, parseHeader("blob +5\x00hello"));
    try expect.failure(error.InvalidObjectSize, parseHeader("blob 1_0\x00"));
    try expect.failure(error.UnknownObjectType, parseHeader("blub 1\x00"));
    try expect.failure(error.MissingHeaderTerminator, parseHeader("blob 1"));
}

test "fuzz: any bytes are an object or a named error" {
    try shakedown.check(std.testing.allocator, {}, fuzzObject, .{ .reach = &.{
        "header refused",
        "tree refused",
        "commit refused",
        "tag refused",
        "signature refused",
        "mode refused",
    } });
}

/// Each parser takes the bytes: what parses is checked, a refusal is one of
/// the parser's named errors and marks its point, and running out of memory
/// fails the case, since no parser here reserves more than the input asks.
fn fuzzObject(_: void, case: *shakedown.Case) anyerror!void {
    const gpa = std.testing.allocator;
    var scratch: [2048]u8 = undefined;
    const input = scratch[0..shakedown.gen.intRange(case.source, usize, 0, scratch.len)];
    case.source.bytes(input);

    if (parseHeader(input)) |parsed| {
        try std.testing.expect(parsed.len <= input.len);
    } else |_| case.reached("header refused");

    for ([_]Kind{ .sha1, .sha256 }) |kind| {
        const tree: Tree = .parse(kind, input);
        var it = tree.iterate();
        while (it.next() catch null) |entry| {
            try std.testing.expect(entry.name.len != 0);
        }
        if (tree.find("a")) |found| {
            if (found) |entry| try std.testing.expectEqualStrings("a", entry.name);
        } else |_| case.reached("tree refused");

        if (Commit.parse(gpa, kind, input)) |parsed| {
            var commit = parsed;
            defer commit.deinit();
            _ = commit.extraHeader("gpgsig");
        } else |err| switch (err) {
            error.OutOfMemory => return err,
            else => case.reached("commit refused"),
        }

        if (Tag.parse(gpa, kind, input)) |parsed| {
            var tag = parsed;
            defer tag.deinit();
            _ = tag.extraHeader("gpgsig");
        } else |err| switch (err) {
            error.OutOfMemory => return err,
            else => case.reached("tag refused"),
        }
    }

    if (Signature.parse(input)) |_| {} else |_| case.reached("signature refused");
    if (Mode.parse(input[0..@min(input.len, 16)])) |_| {} else |_| case.reached("mode refused");
}

/// All errors reported by this namespace.
pub const Error = Type.ParseError || HeaderParseError || Mode.ParseError || Mode.FromRawError || TreeParseError || Tree.Builder.AddError || Signature.ParseError || Signature.WriteError || ParseError || Commit.WriteError || Commit.BuildError || Tag.WriteError || Tag.BuildError || Allocator.Error || Self.ParseError;
