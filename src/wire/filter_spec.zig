//! A partial clone's filter, read as git reads `--filter=<spec>` and the
//! `filter` line a server is sent: `blob:none`, `blob:limit=<size>`,
//! `tree:<depth>`, `object:type=<type>`, `sparse:oid=<blob>`, and
//! `combine:<spec>+<spec>…`, each part percent-encoded where it holds a
//! character git reserves.
//!
//! The numbers are read as git's `git_parse_ulong` reads them: white space
//! and a `+` may come first, `0x` makes hexadecimal and a leading `0`
//! octal, and `k`, `m` or `g` in either case may follow; a `-` anywhere is
//! refused. A `combine:` part refuses the characters git reserves, control
//! bytes, and bytes past ASCII where C's `char` is signed, as git's
//! comparison of a `char` does; `%00` stays as written. Its empty parts
//! are passed over, as git passes them;
//! one with no part at all is refused. `sparse:path=`, whose support git
//! dropped, is refused, as git refuses it. A `combine:` holds others at
//! most `max_nesting` deep, where git reads any depth: each level decodes
//! what is below it, and a server reads a client's filter.

const Self = @This();

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const ctype = @import("../text.zig").ctype;
const percent = @import("../text.zig").percent;
const shakedown = @import("shakedown");
const Allocator = std.mem.Allocator;

const object = @import("../object/object.zig");
const object_walk = @import("../walk/object.zig").walk;

/// Errors from reading a filter.
pub const Error = error{
    /// Not a filter git reads: what git calls an invalid filter-spec.
    InvalidFilter,
} || Allocator.Error;

/// A filter, read.
pub const Spec = union(enum) {
    /// `blob:none`: no blob.
    blob_none,
    /// `blob:limit=<n>`: no blob larger than `n` bytes.
    blob_limit: aegis.units.Bytes(u64),
    /// `tree:<depth>`: no tree or blob at `depth` or deeper.
    tree_depth: u64,
    /// `object:type=<type>`: only objects of the type.
    object_type: object.Type,
    /// `sparse:oid=<blob>`: every tree, and the blobs the sparse-checkout
    /// patterns in the named blob take in. The name is the server's to
    /// resolve, as written.
    sparse_oid: []const u8,
    /// `combine:`: what every part keeps.
    combine: []const Spec,
};

/// Failures of `toWalk`, beside the lookup's own.
pub const WalkError = Allocator.Error || error{
    /// Two `sparse:oid=` parts: a walk takes one set of patterns.
    TwoSparseFilters,
    /// A `sparse:oid=` naming no blob the lookup can read.
    SparseBlobMissing,
};

/// The walk's filter for `spec`, as git's `list-objects-filter` builds it.
/// `lookup`, a pointer to a type with an `Error` set, `.rules(name)` gives a `sparse:oid=` blob's patterns, or `null`
/// when the name names none; its errors are returned as they are.
pub fn toWalk(arena: Allocator, spec: Spec, lookup: anytype) (WalkError || std.meta.Child(@TypeOf(lookup)).Error)!object_walk.Filter {
    var sparse_seen = false;
    return toWalkPart(arena, spec, lookup, &sparse_seen);
}

fn toWalkPart(arena: Allocator, spec: Spec, lookup: anytype, sparse_seen: *bool) (WalkError || std.meta.Child(@TypeOf(lookup)).Error)!object_walk.Filter {
    return switch (spec) {
        .blob_none => .blob_none,
        .blob_limit => |v| .{ .blob_limit = v },
        .tree_depth => |v| .{ .tree_depth = v },
        .object_type => |v| .{ .object_type = v },
        .sparse_oid => |name| {
            if (sparse_seen.*) return error.TwoSparseFilters;
            sparse_seen.* = true;
            const rules = (try lookup.rules(name)) orelse return error.SparseBlobMissing;
            return .{ .sparse = rules };
        },
        .combine => |parts| {
            const walked = try arena.alloc(object_walk.Filter, parts.len);
            for (parts, walked) |part, *w| w.* = try toWalkPart(arena, part, lookup, sparse_seen);
            return .{ .combine = walked };
        },
    };
}

/// How deep a `combine:` may stand inside others: far past any filter a
/// person or git writes, and short enough that what it takes to read one is
/// a small multiple of its length.
pub const max_nesting = 32;

/// Read `text`. The result's slices are `arena`'s or `text`'s.
pub fn parse(arena: Allocator, text: []const u8) Self.Error!Spec {
    return parseAt(arena, text, 0);
}

fn parseAt(arena: Allocator, text: []const u8, depth: usize) Self.Error!Spec {
    if (std.mem.eql(u8, text, "blob:none")) return .blob_none;
    if (std.mem.startsWith(u8, text, "blob:limit=")) return .{ .blob_limit = .fromRaw(try parseUlong(text["blob:limit=".len..])) };
    if (std.mem.startsWith(u8, text, "tree:")) return .{ .tree_depth = try parseUlong(text["tree:".len..]) };
    if (std.mem.startsWith(u8, text, "sparse:oid=")) return .{ .sparse_oid = text["sparse:oid=".len..] };
    if (std.mem.startsWith(u8, text, "object:type=")) {
        const name = text["object:type=".len..];
        for ([_]object.Type{ .blob, .tree, .commit, .tag }) |t| {
            if (std.mem.eql(u8, name, @tagName(t))) return .{ .object_type = t };
        }
        return error.InvalidFilter;
    }
    if (std.mem.startsWith(u8, text, "combine:")) {
        const rest = text["combine:".len..];
        if (rest.len == 0 or depth == max_nesting) return error.InvalidFilter;
        var parts: std.ArrayList(Spec) = .empty;
        var it = std.mem.splitScalar(u8, rest, '+');
        while (it.next()) |encoded| {
            if (encoded.len == 0) continue;
            // A character git reserves is written as `%XX`: its
            // `has_reserved_character` refuses everything up to a space,
            // control bytes and every byte past ASCII where `char` is
            // signed among them.
            for (encoded) |c| {
                if (ctype.asChar(c) <= ' ' or std.mem.findScalar(u8, reserved, c) != null) return error.InvalidFilter;
            }
            try parts.append(arena, try parseAt(arena, try percentDecode(arena, encoded), depth + 1));
        }
        return .{ .combine = parts.items };
    }
    return error.InvalidFilter;
}

/// The filter as git sends it to a server and records it in
/// `remote.<name>.partialclonefilter`: a `blob:limit` on its own in bytes,
/// anything else as written, once it reads. The result is `arena`'s, or
/// `text` itself.
pub fn sendForm(arena: Allocator, text: []const u8) Self.Error![]const u8 {
    return written(arena, try parse(arena, text), text);
}

/// `sendForm` of `text` for a caller that has read it already, as `spec`.
pub fn written(arena: Allocator, spec: Spec, text: []const u8) Allocator.Error![]const u8 {
    return switch (spec) {
        .blob_limit => |n| arena.print("blob:limit={d}", .{n.raw()}),
        else => text,
    };
}

/// `spec` with `next` added, as git's `parse_list_objects_filter` adds a
/// filter given again (a second `--filter`, a bundle's second `@filter=`):
/// a `combine:` of the two, each part percent-encoded where git's
/// `allow_unencoded` says, or `spec` with `next` appended when it is a
/// `combine:` already. `next` must read; the result is `arena`'s.
pub fn join(arena: Allocator, spec: []const u8, next: []const u8) Self.Error![]const u8 {
    _ = try parse(arena, next);
    const first = try parse(arena, spec);
    var out: std.ArrayList(u8) = .empty;
    if (first == .combine) {
        try out.appendSlice(arena, spec);
    } else {
        try out.appendSlice(arena, "combine:");
        try appendEncoded(arena, &out, spec);
    }
    try out.append(arena, '+');
    try appendEncoded(arena, &out, next);
    return out.items;
}

/// git's `strbuf_addstr_urlencode` with `allow_unencoded`: `%xx` in lower
/// case for a reserved character, `%`, `+`, and anything up to a space as
/// C's `char` compares it.
fn appendEncoded(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    for (text) |c| {
        if (ctype.asChar(c) <= ' ' or c == '%' or c == '+' or std.mem.findScalar(u8, reserved, c) != null) {
            try out.print(arena, "%{x:0>2}", .{c});
        } else try out.append(arena, c);
    }
}

/// The characters a `combine:` part may not hold unencoded: git's
/// `RESERVED_NON_WS`.
const reserved = "~`!@#$^&*()[]{}\\;'\",<>?";

/// `git_parse_ulong`: `strtoumax` with base 0, then a unit, and the whole
/// held to what an `unsigned long` holds, which is the platform's: 64 bits
/// on Linux and macOS, 32 on Windows, where git for Windows refuses a
/// `blob:limit` of 4 GiB.
fn parseUlong(text: []const u8) Error!u64 {
    if (std.mem.findScalar(u8, text, '-') != null) return error.InvalidFilter;
    var i: usize = 0;
    while (i < text.len and isCSpace(text[i])) i += 1;
    if (i < text.len and text[i] == '+') i += 1;
    var base: u8 = 10;
    if (i + 1 < text.len and text[i] == '0' and (text[i + 1] == 'x' or text[i + 1] == 'X') and
        i + 2 < text.len and std.ascii.isHex(text[i + 2]))
    {
        base = 16;
        i += 2;
    } else if (i < text.len and text[i] == '0') {
        base = 8;
    }
    const start = i;
    var value: u64 = 0;
    while (i < text.len) : (i += 1) {
        // The number ends at the first character that is no digit of it.
        const digit = (std.fmt.charToDigit(text[i], base) catch null) orelse break;
        value = std.math.mul(u64, value, base) catch return error.InvalidFilter;
        value = std.math.add(u64, value, digit) catch return error.InvalidFilter;
    }
    if (i == start) return error.InvalidFilter;
    const unit = text[i..];
    const factor: u64 = if (unit.len == 0)
        1
    else if (unit.len == 1) switch (std.ascii.toLower(unit[0])) {
        'k' => 1024,
        'm' => 1024 * 1024,
        'g' => 1024 * 1024 * 1024,
        else => return error.InvalidFilter,
    } else return error.InvalidFilter;
    const total = std.math.mul(u64, value, factor) catch return error.InvalidFilter;
    if (total > std.math.maxInt(c_ulong)) return error.InvalidFilter;
    return total;
}

fn isCSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == 0x0b or c == 0x0c or c == '\r';
}

/// git's `url_percent_decode`: `%XX` is the byte, and a `%` not followed by
/// two hexadecimal digits, or `%00`, is itself.
fn percentDecode(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findScalar(u8, text, '%') == null) return text;
    return percent.decode(arena, text, .literal);
}

const testing = std.testing;
const testgit = @import("../testing/git.zig");
const testremote = @import("../testing/remote.zig");

test "a filter is read, and refused, where git's own reading reads and refuses it" {
    const gpa = testing.allocator;
    const io = testing.io;
    try testgit.requireGit(gpa, io);
    var repo = try testremote.historyRepo(gpa, io, 1);
    defer repo.deinit();
    try repo.writeFile(io, "sparse-spec", "/a\n");
    try repo.writeFile(io, "\xc3\xa9", "/a\n");
    try repo.exec(io, &.{ "add", "sparse-spec", "\xc3\xa9" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "spec" });
    var env = try testremote.environ(gpa);
    defer env.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "blob:none",                        "blob:none ",                                      "blob:limit=1k",
        "blob:limit=1K",                    "blob:limit=+5",                                   "blob:limit=",
        "blob:limit=18446744073709551615",  "blob:limit=17179869184g",                         "blob:limit=4g",
        "blob:limit=4294967295",            "tree:4294967296",                                 "tree:0",
        "tree:1k",                          "tree:0x10",                                       "tree:010",
        "tree: 1",                          "tree:\t1",                                        "tree:+1",
        "tree:-1",                          "tree:1 ",                                         "tree:1kb",
        "tree:",                            "tree:99999999999999999999",                       "object:type=blob",
        "object:type=tag",                  "object:type=file",                                "object:type=",
        "sparse:oid=HEAD:sparse-spec",      "sparse:path=x",                                   "combine:",
        "combine:blob:none+tree:1",         "combine:blob:none",                               "combine:blob:none+",
        "combine:+blob:none",               "combine:blob:none++tree:1",                       "combine:combine:blob:none+tree:1",
        "combine:blob%3anone+tree%3A1",     "combine:blob:none+combine%3Atree:1%2Bblob:none",  "combine:blob:none+tree:1%",
        "combine:%zz",                      "combine:blob:none+sparse:oid=HEAD%3asparse-spec", "combine:blob:none+sparse:oid=HEAD~1",
        "combine:blob:none +tree:1",        "combine:tree:1%0",                                "nothing",
        "combine:blob:none%00",             "combine:blob%3anone%00+tree:1",                   "combine:tree:1\x01",
        "combine:tree:1+blob:none\x7f",     "sparse:oid=HEAD:\xc3\xa9",                        "combine:sparse:oid=HEAD:\xc3\xa9",
        "combine:sparse:oid=HEAD%3a%c3%a9", "combine:blob:none+\x1f",                          "auto",
        "combine:auto",
    }) |text| {
        // How git reads these is 2.54's: an older git refuses a combine:
        // with an empty last part, which 2.54 reads.
        const arg = try arena.print("--filter={s}", .{text});
        // Quietly: most of these git refuses, as it should.
        const theirs = if (testremote.gitInputEnv(gpa, io, repo.dir, &env, &.{ "rev-list", "--objects", arg, "-n0", "HEAD" }, "", false)) |out| blk: {
            gpa.free(out);
            break :blk true;
        } else |_| false;
        const ours = if (parse(arena, text)) |_| true else |err| switch (err) {
            error.InvalidFilter => false,
            else => return err,
        };
        expect.equal(theirs, ours) catch |err| {
            std.debug.print("{s}: git {s}, relic {s}\n", .{ text, if (theirs) "reads it" else "refuses it", if (ours) "reads it" else "refuses it" });
            return err;
        };
    }
    try testing.expectEqualStrings("blob:limit=1024", try sendForm(arena, "blob:limit=1k"));
    try testing.expectEqualStrings("combine:blob:limit=1k+tree:1", try sendForm(arena, "combine:blob:limit=1k+tree:1"));
    try expect.equal(@as(u64, 16), (try parse(arena, "tree:0x10")).tree_depth);
    try expect.equal(@as(u64, 8), (try parse(arena, "tree:010")).tree_depth);
}

test "a combine: is read as deep as max_nesting, in a small multiple of its length, and no deeper" {
    const gpa = testing.allocator;
    for ([_]usize{ max_nesting, max_nesting + 1, 6000 }) |depth| {
        // Encoded at each level, so that each has the rest to decode.
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        for (0..depth) |_| try text.appendSlice(gpa, "combine:");
        try text.appendSlice(gpa, "blob%");
        for (1..depth) |_| try text.appendSlice(gpa, "25");
        try text.appendSlice(gpa, "3anone");
        const room = try gpa.alloc(u8, 4 * 1024 * 1024);
        defer gpa.free(room);
        var fixed: std.heap.FixedBufferAllocator = .init(room);
        const read = parse(fixed.allocator(), text.items);
        if (depth > max_nesting) {
            try expect.failure(error.InvalidFilter, read);
            continue;
        }
        var spec = try read;
        for (0..depth) |_| spec = spec.combine[0];
        try testing.expect(spec == .blob_none);
    }
}

test "fuzz: any filter is read or refused by name" {
    try shakedown.check(testing.allocator, {}, struct {
        fn one(_: void, case: *shakedown.Case) anyerror!void {
            var buf: [128]u8 = undefined;
            const text = buf[0..shakedown.gen.intRange(case.source, usize, 0, buf.len)];
            case.source.bytes(text);
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            _ = sendForm(arena.allocator(), text) catch |err| switch (err) {
                error.InvalidFilter => return,
                else => return err,
            };
        }
    }.one, .{});
}
