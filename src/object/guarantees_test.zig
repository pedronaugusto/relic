//! object's documented guarantees as properties, each checked against a
//! definition written from the doc or from git's reader it names, not only
//! "no crash": a loose header is accepted exactly when it is the one
//! spelling of a header; a tree mode reads as git's `get_mode` and
//! `canon_mode`; an ident splits where `split_ident_line` splits it, and
//! `write` writes the bytes the real git's `fmt_ident` writes, refuses the
//! names git's strict ident refuses, and reads back stripped; a tree's entries come back in
//! the object's order, a cut or bad entry refused after the whole ones; and
//! a built tree holds its entries once each, sorted by git's key.

const std = @import("std");
const shakedown = @import("shakedown");
const object = @import("object.zig");
const hash = @import("../hash/hash.zig");
const testing = std.testing;
const io = testing.io;
const gen = shakedown.gen;
const Mode = object.Mode;
const Signature = object.Signature;
const Tree = object.Tree;

/// Up to `max` pieces drawn from `pieces`, joined into `buffer`, as many as fit.
fn pieced(s: *shakedown.Source, buffer: []u8, pieces: []const []const u8, max: usize) []u8 {
    var len: usize = 0;
    for (0..gen.intRange(s, usize, 0, max)) |_| {
        const piece = gen.oneOf(s, []const u8, pieces);
        if (len + piece.len > buffer.len) break;
        @memcpy(buffer[len..][0..piece.len], piece);
        len += piece.len;
    }
    return buffer[0..len];
}

// parseHeader: "a size with a leading zero, a sign or anything but digits is
// refused, because ... accepting one gives an object two spellings".

const header_pieces = [_][]const u8{
    "blob", "tree", "commit", "tag", "blub", "Blob", " ",                    "  ",                   "\x00", "\t",
    "0",    "1",    "7",      "9",   "00",   "012",  "18446744073709551615", "18446744073709551616", "+",    "-",
    "_",    "x",    "0x1",    "1e3",
};

/// Whether `line` is `<type> <size>` as git writes it: one of the four
/// words, one space, and the size's decimal digits with no leading zero,
/// within 64 bits.
fn isSpelling(line: []const u8) bool {
    for ([_][]const u8{ "blob", "tree", "commit", "tag" }) |word| {
        if (line.len <= word.len + 1 or !std.mem.startsWith(u8, line, word) or line[word.len] != ' ') continue;
        const digits = line[word.len + 1 ..];
        for (digits) |c| if (c < '0' or c > '9') return false;
        if (digits.len > 1 and digits[0] == '0') return false;
        // All digits, so parseInt sees no sign or separator: it decides the range alone.
        _ = std.fmt.parseInt(u64, digits, 10) catch return false;
        return true;
    }
    return false;
}

fn anyHeader(_: void, case: *shakedown.Case) !void {
    var buffer: [96]u8 = undefined;
    const input = pieced(case.source, &buffer, &header_pieces, 8);
    const nul = std.mem.findScalar(u8, input, 0);
    const parsed = object.parseHeader(input) catch |err| {
        if (nul) |at| try testing.expect(!isSpelling(input[0..at])) else try testing.expectEqual(error.MissingHeaderTerminator, err);
        return;
    };
    // What it took is the one spelling of what it read, up to the first NUL.
    try testing.expectEqual(nul.? + 1, parsed.len);
    try testing.expect(isSpelling(input[0..nul.?]));
    var spelled: [48]u8 = undefined;
    const want = try std.mem.print(&spelled, "{s} {d}\x00", .{ parsed.header.type.name(), parsed.header.size });
    try testing.expectEqualStrings(want, input[0..parsed.len]);
}

test "property: a loose header is accepted exactly when it is the one spelling of a header" {
    try shakedown.check(testing.allocator, {}, anyHeader, .{ .cases = 20000, .seed = 0x0b1 });
}

// Mode.parse: "`get_mode` reads octal digits, at least one and as many as
// there are, wrapping as C's `unsigned int` does, and `canon_mode` folds the
// value to one of the five. Anything but an octal digit is error.InvalidMode."
// Mode.text: "no leading zero".

/// git's `canon_mode` (cache.h), on the `S_IF*` bits.
fn canonMode(value: u32) Mode {
    const s_ifmt = 0o170000;
    return switch (value & s_ifmt) {
        0o100000 => if (value & 0o100 != 0) .exec else .file, // S_ISREG: S_IXUSR decides
        0o120000 => .symlink, // S_ISLNK
        0o040000 => .tree, // S_ISDIR
        else => .gitlink,
    };
}

const mode_pieces = [_][]const u8{ "0", "1", "4", "6", "7", "00", "100644", "100755", "100664", "40000", "040000", "120000", "160000", "8", "9", "x", "-", "+", " " };

fn anyMode(_: void, case: *shakedown.Case) !void {
    var buffer: [40]u8 = undefined;
    const text = pieced(case.source, &buffer, &mode_pieces, 7);
    var octal = text.len != 0;
    for (text) |c| octal = octal and c >= '0' and c <= '7';
    const mode = Mode.parse(text) catch |err| {
        try testing.expectEqual(error.InvalidMode, err);
        try testing.expect(!octal);
        return;
    };
    try testing.expect(octal);
    // The value modulo 2^32: digits before the last eleven add multiples of 8^11 = 2^33.
    const tail = text[text.len - @min(text.len, 11) ..];
    const value: u32 = @truncate(try std.fmt.parseInt(u64, tail, 8));
    try testing.expectEqual(canonMode(value), mode);

    // Each mode's text has no leading zero and reads back as itself.
    const m = gen.enumValue(case.source, Mode);
    var text_buffer: [6]u8 = undefined;
    const written = m.text(&text_buffer);
    try testing.expect(written[0] != '0');
    try testing.expectEqual(@as(u64, m.raw()), try std.fmt.parseInt(u64, written, 8));
    try testing.expectEqual(m, try Mode.parse(written));
}

test "property: a tree mode reads as git's get_mode and canon_mode, and each mode's text reads back" {
    try shakedown.check(testing.allocator, {}, anyMode, .{ .cases = 20000, .seed = 0x0b2 });
}

// Signature.parse: "The name ends at the last non-space before the first
// `<`, the email at the first `>` after it, and the date starts after the
// last `>`. A line whose date or zone is missing or malformed is a person
// with no date." Signature.write: refuses what "cannot be read back".

const ident_pieces = [_][]const u8{ "Ada", "a@b", " ", "  ", "\t", "\r", "\x0b", "<", ">", "\n", "x", "Lovelace", "-", "+", "0", "1700000000", "+0130", "-0500" };

/// git's `isspace` (ctype.c's GIT_SPACE: tab, newline, carriage return and
/// space; not C's vertical tab or form feed), as `split_ident_line` trims.
fn space(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

fn anyIdentLine(_: void, case: *shakedown.Case) !void {
    var buffer: [96]u8 = undefined;
    var len: usize = 0;
    const head = pieced(case.source, &buffer, &ident_pieces, 6);
    len = head.len;
    // A date and zone as git writes them, after the line's last `>`, or not.
    const dated = gen.boolean(case.source);
    const secs = gen.intRange(case.source, i64, -(1 << 40), 1 << 40);
    const minutes = gen.intRange(case.source, i16, -(99 * 60 + 59), 99 * 60 + 59);
    if (dated) {
        const abs = @abs(minutes);
        const tail = try std.mem.print(buffer[len..], "> {d} {c}{d:0>2}{d:0>2}", .{ secs, @as(u8, if (minutes < 0) '-' else '+'), abs / 60, abs % 60 });
        len += tail.len;
    }
    const line = buffer[0..len];

    const lt = std.mem.findScalar(u8, line, '<');
    const gt = if (lt) |at| std.mem.findScalarPos(u8, line, at, '>') else null;
    const sig = Signature.parse(line) catch |err| {
        try testing.expectEqual(error.MalformedSignature, err);
        try testing.expect(lt == null or gt == null);
        return;
    };
    try testing.expect(lt != null and gt != null);
    var name_end = lt.?;
    while (name_end > 0 and space(line[name_end - 1])) name_end -= 1;
    try testing.expectEqualStrings(line[0..name_end], sig.name);
    try testing.expectEqualStrings(line[lt.? + 1 .. gt.?], sig.email);
    if (dated) {
        // The date after the last `>` is the one appended.
        try testing.expectEqual(secs, sig.when_secs);
        try testing.expectEqual(minutes, sig.offset_minutes);
    } else if (std.mem.findScalarLast(u8, line, '>')) |last| {
        // No digits after the last `>`: a person with no date.
        var at = last + 1;
        while (at < line.len and space(line[at])) at += 1;
        if (at < line.len and line[at] == '-') at += 1;
        if (at == line.len or !std.ascii.isDigit(line[at])) {
            try testing.expectEqual(@as(i64, 0), sig.when_secs);
            try testing.expectEqual(@as(i16, 0), sig.offset_minutes);
        }
    }
}

test "property: an ident line splits where git's split_ident_line splits it" {
    try shakedown.check(testing.allocator, {}, anyIdentLine, .{ .cases = 20000, .seed = 0x0b3 });
}

// Signature.write: "the name and the email as git's fmt_ident writes them
// ... cut of what git calls crud at either end ... and with the <, > and
// newlines inside left out ... Strict ... a name with nothing left, empty or
// all crud, is error.InvalidSignature ... Lenient ... nothing is refused and
// such a name is written empty".

const person_pieces = [_][]const u8{ "Ada", "a@b", " ", "\t", "\r", "\x0b", "\x01", "<", ">", "\n", ",", ";", ":", "\"", "'", "\\", "x", "", "é" };

/// git's `strbuf_addstr_without_crud`, from ident.c: crud (a byte up to
/// 32, or one of `,:;<>"\'`) cut from both ends, then `\n`, `<` and `>`
/// left out of the rest.
fn gitWithoutCrud(text: []const u8, out: []u8) []const u8 {
    const isCrud = struct {
        fn f(c: u8) bool {
            return c <= 32 or std.mem.findScalar(u8, ",:;<>\"\\'", c) != null;
        }
    }.f;
    var start: usize = 0;
    while (start < text.len and isCrud(text[start])) start += 1;
    var end = text.len;
    while (end > start and isCrud(text[end - 1])) end -= 1;
    var len: usize = 0;
    for (text[start..end]) |c| if (c != '\n' and c != '<' and c != '>') {
        out[len] = c;
        len += 1;
    };
    return out[0..len];
}

fn anySignatureWritten(_: void, case: *shakedown.Case) !void {
    var name_buffer: [24]u8 = undefined;
    var email_buffer: [24]u8 = undefined;
    const sig: Signature = .{
        .name = pieced(case.source, &name_buffer, &person_pieces, 4),
        .email = pieced(case.source, &email_buffer, &person_pieces, 4),
        .when_secs = switch (gen.intRange(case.source, u2, 0, 3)) {
            0 => std.math.minInt(i64),
            1 => std.math.maxInt(i64),
            else => gen.int(case.source, i64),
        },
        .offset_minutes = gen.int(case.source, i16),
    };
    const strictness = gen.enumValue(case.source, Signature.Strictness);
    var name_out: [24]u8 = undefined;
    var email_out: [24]u8 = undefined;
    const name = gitWithoutCrud(sig.name, &name_out);
    const email = gitWithoutCrud(sig.email, &email_out);
    var out: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    sig.write(&w, strictness) catch |err| {
        try testing.expectEqual(error.InvalidSignature, err);
        try testing.expectEqual(Signature.Strictness.strict, strictness);
        try testing.expectEqual(@as(usize, 0), name.len);
        return;
    };
    if (strictness == .strict) try testing.expect(name.len != 0);
    // Accepted: it reads back as the stripped name and email, and the time
    // as written unless it does not fit (only minInt(i64), whose magnitude
    // no i64 holds), which parse documents as zero.
    const back = try Signature.parse(w.buffered());
    try testing.expectEqualStrings(name, back.name);
    try testing.expectEqualStrings(email, back.email);
    try testing.expectEqual(if (sig.when_secs == std.math.minInt(i64)) 0 else sig.when_secs, back.when_secs);
    try testing.expectEqual(sig.offset_minutes, back.offset_minutes);
}

test "property: an ident is written as git's fmt_ident writes it, refused only where git's strict ident is, and reads back stripped" {
    try shakedown.check(testing.allocator, {}, anySignatureWritten, .{ .cases = 20000, .seed = 0x0b4 });
}

const testgit = @import("../testing/git.zig");

/// The real git, for the bytes of an ident: `commit-tree` with the name and
/// email in `GIT_AUTHOR_NAME` and `GIT_AUTHOR_EMAIL`, its author line read.
/// Each case runs git in an environment of its own, copied from the one the
/// test fixed and freed at the case's end, so a case leaves that one as it
/// found it: never grown, and holding no case's name.
const GitIdent = struct {
    repo: *testgit.Repo,
    tree: []const u8,
};

fn anyIdentAsGit(git: *GitIdent, case: *shakedown.Case) !void {
    const gpa = testing.allocator;
    var name_buffer: [24]u8 = undefined;
    var email_buffer: [24]u8 = undefined;
    // An environment variable holds no NUL, so neither does what is drawn.
    const name = pieced(case.source, &name_buffer, &person_pieces, 4);
    const email = pieced(case.source, &email_buffer, &person_pieces, 4);
    var env = try git.repo.isolated.?.clone(gpa);
    defer env.deinit();
    try env.put("GIT_AUTHOR_NAME", name);
    try env.put("GIT_AUTHOR_EMAIL", email);
    git.repo.environ = &env;
    defer git.repo.environ = null;
    const sig: Signature = .{ .name = name, .email = email, .when_secs = 1700000000, .offset_minutes = 90 };
    var out: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    const ours: ?[]const u8 = if (sig.write(&w, .strict)) w.buffered() else |err| switch (err) {
        error.InvalidSignature => null,
        else => |e| return e,
    };
    git.repo.report_failures = false;
    defer git.repo.report_failures = true;
    const made = git.repo.run(io, &.{ "commit-tree", git.tree, "-m", "m" }) catch |err| switch (err) {
        error.GitFailed => {
            // git refused the ident; so does write.
            try testing.expectEqual(@as(?[]const u8, null), ours);
            return;
        },
        else => |e| return e,
    };
    defer gpa.free(made);
    const commit = try git.repo.run(io, &.{ "cat-file", "commit", std.mem.trimEnd(u8, made, "\n") });
    defer gpa.free(commit);
    const author = std.mem.find(u8, commit, "\nauthor ") orelse return error.TestUnexpectedResult;
    const rest = commit[author + "\nauthor ".len ..];
    const line = rest[0 .. std.mem.findScalar(u8, rest, '\n') orelse rest.len];
    try testing.expectEqualStrings(line, ours orelse {
        std.debug.print("git wrote {s} for name {any}, email {any}; write refused it\n", .{ line, name, email });
        return error.TestUnexpectedResult;
    });
}

test "property: an ident's bytes are git's, for the same name and email" {
    try testgit.requireGitVersion(testing.allocator, io, 2, 56);
    var repo = try testgit.Repo.init(testing.allocator, io, &.{});
    defer repo.deinit();
    const env = &repo.isolated.?;
    try env.put("GIT_AUTHOR_DATE", "@1700000000 +0130");
    try env.put("GIT_COMMITTER_NAME", "C");
    try env.put("GIT_COMMITTER_EMAIL", "c@d");
    try env.put("GIT_COMMITTER_DATE", "@1700000000 +0130");
    const tree = try repo.runInput(io, &.{"mktree"}, "");
    defer testing.allocator.free(tree);
    var git: GitIdent = .{ .repo = &repo, .tree = std.mem.trimEnd(u8, tree, "\n") };
    const before = env.array_hash_map.capacity();
    try shakedown.check(testing.allocator, &git, anyIdentAsGit, .{ .cases = 300, .seed = 0x0b5 });
    // No case touched the environment the test made.
    try testing.expect(repo.environ == null);
    try testing.expectEqual(before, env.array_hash_map.capacity());
    try testing.expect(!env.contains("GIT_AUTHOR_NAME"));
    try testing.expect(!env.contains("GIT_AUTHOR_EMAIL"));
}

// Tree.Iterator: "A walk over the entries, in the order the object holds
// them"; TruncatedTree "An entry ran off the end of the object".

const tree_modes = [_]struct { text: []const u8, mode: ?Mode }{
    .{ .text = "100644", .mode = .file },    .{ .text = "100755", .mode = .exec }, .{ .text = "100664", .mode = .file },
    .{ .text = "40000", .mode = .tree },     .{ .text = "040000", .mode = .tree }, .{ .text = "120000", .mode = .symlink },
    .{ .text = "160000", .mode = .gitlink }, .{ .text = "0", .mode = .gitlink },   .{ .text = "", .mode = null },
    .{ .text = "10064x", .mode = null },     .{ .text = "-1", .mode = null },
};
const name_pieces = [_][]const u8{ "a", "b.c", " ", "/", "..", "é", "\xff", "-", "A" };

const kinds = [_]hash.Kind{ .sha1, .sha256 };

const Drawn = struct { mode_text: []const u8, mode: ?Mode, name: []const u8, raw: []const u8, start: usize, end: usize };

fn anyTree(_: void, case: *shakedown.Case) !void {
    const kind = gen.oneOf(case.source, hash.Kind, &kinds);
    var bytes: [512]u8 = undefined;
    var names: [6][16]u8 = undefined;
    var drawn: [6]Drawn = undefined;
    var len: usize = 0;
    const n = gen.intRange(case.source, usize, 0, drawn.len);
    // Written by hand, as the doc spells an entry: `<octal mode> SP <name> NUL <raw hash>`.
    for (drawn[0..n], names[0..n]) |*d, *name_buffer| {
        const m = gen.oneOf(case.source, @TypeOf(tree_modes[0]), &tree_modes);
        const name = pieced(case.source, name_buffer, &name_pieces, 3);
        const start = len;
        @memcpy(bytes[len..][0..m.text.len], m.text);
        len += m.text.len;
        bytes[len] = ' ';
        len += 1;
        @memcpy(bytes[len..][0..name.len], name);
        len += name.len;
        bytes[len] = 0;
        len += 1;
        const raw = bytes[len..][0..kind.rawLen()];
        case.source.bytes(raw);
        len += raw.len;
        d.* = .{ .mode_text = m.text, .mode = m.mode, .name = name, .raw = raw, .start = start, .end = len };
    }
    // Cut anywhere, the end among them.
    const cut = gen.intRange(case.source, usize, 0, len);
    var it = Tree.parse(kind, bytes[0..cut]).iterate();
    for (drawn[0..n]) |d| {
        if (d.start == cut) break;
        if (d.end > cut) {
            // An entry cut short is refused; with a good mode and name, as truncated.
            const err = if (it.next()) |_| return error.TestUnexpectedResult else |e| e;
            if (d.mode != null and d.name.len != 0) try testing.expectEqual(error.TruncatedTree, err);
            return;
        }
        if (d.mode == null) return testing.expectError(error.InvalidMode, it.next());
        if (d.name.len == 0) return testing.expectError(error.InvalidEntryName, it.next());
        const entry = (try it.next()).?;
        try testing.expectEqual(d.mode.?, entry.mode);
        try testing.expectEqualStrings(d.name, entry.name);
        try testing.expectEqualSlices(u8, d.raw, entry.oid.raw());
    }
    try testing.expectEqual(null, try it.next());
}

test "property: a tree's entries come back in the object's order, and a cut entry is refused after the whole ones" {
    try shakedown.check(testing.allocator, {}, anyTree, .{ .cases = 20000, .seed = 0x0b5 });
}

// Tree.Builder: "Entries may be added in any order; `write` sorts them by
// git's rule, which is the name for a blob and the name with `/` appended
// for a subtree"; a duplicate is DuplicateEntry.

fn sortKey(e: Tree.Entry, buffer: *[24]u8) []const u8 {
    @memcpy(buffer[0..e.name.len], e.name);
    if (e.mode != .tree) return buffer[0..e.name.len];
    buffer[e.name.len] = '/';
    return buffer[0 .. e.name.len + 1];
}

fn anyBuiltTree(_: void, case: *shakedown.Case) !void {
    const gpa = testing.allocator;
    const kind = gen.oneOf(case.source, hash.Kind, &kinds);
    var builder: Tree.Builder = .init(gpa, kind);
    defer builder.deinit();
    var names: [8][16]u8 = undefined;
    var added: [8]Tree.Entry = undefined;
    var count: usize = 0;
    for (&names) |*name_buffer| {
        if (!gen.boolean(case.source)) break;
        const name = pieced(case.source, name_buffer, &.{ "a", "b", ".", "c", "-", "0", "a.c" }, 3);
        const mode = gen.enumValue(case.source, Mode);
        var raw: [32]u8 = undefined;
        case.source.bytes(raw[0..kind.rawLen()]);
        const oid = hash.Oid.fromCut(kind, raw[0..kind.rawLen()]);
        var duplicate = false;
        for (added[0..count]) |e| duplicate = duplicate or std.mem.eql(u8, e.name, name);
        const bad = name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..");
        builder.add(mode, name, oid) catch |err| {
            try testing.expectEqual(if (bad) error.InvalidEntryName else error.DuplicateEntry, err);
            try testing.expect(bad or duplicate);
            continue;
        };
        try testing.expect(!bad and !duplicate);
        added[count] = .{ .mode = mode, .name = name, .oid = oid };
        count += 1;
    }
    const bytes = try builder.build();
    defer gpa.free(bytes);
    const tree = Tree.parse(kind, bytes);
    // Each added entry once, and found by its name.
    try testing.expectEqual(count, try tree.count());
    for (added[0..count]) |e| {
        const found = (try tree.find(e.name)).?;
        try testing.expectEqual(e.mode, found.mode);
        try testing.expect(found.oid.eql(e.oid));
    }
    // In git's order, strictly: no two keys equal.
    var it = tree.iterate();
    var previous: [24]u8 = undefined;
    var previous_len: ?usize = null;
    while (try it.next()) |entry| {
        var key_buffer: [24]u8 = undefined;
        const key = sortKey(entry, &key_buffer);
        if (previous_len) |l| try testing.expectEqual(std.math.Order.lt, std.mem.order(u8, previous[0..l], key));
        @memcpy(previous[0..key.len], key);
        previous_len = key.len;
    }
}

test "property: a built tree holds each entry added once, sorted by git's key" {
    try shakedown.check(testing.allocator, {}, anyBuiltTree, .{ .cases = 20000, .seed = 0x0b6 });
}
