//! Encodings against the real git. `working-tree-encoding`: twin
//! repositories, git staging and checking out one and relic the other, with
//! the blobs and the files on the disk compared. Commits in Latin-1 and
//! UTF-8: what `git log`, `git shortlog` and `git format-patch` write of
//! them in each `i18n.logOutputEncoding`, and the commits a cherry-pick and
//! `git commit-tree` make under `i18n.commitEncoding`. Each legacy
//! encoding relic converts, byte by byte and character by character, as
//! the host's `git log` converts it where the host's iconv agrees with
//! relic, and as the standard does where the platforms' iconvs differ
//! (`legacy_disputes.zig`; the rule is `text/legacy.zig`'s).

const std = @import("std");
const expect = @import("shakedown").expect;
const Io = std.Io;

const testgit = @import("git.zig");
const history = @import("history.zig");
const repo_mod = @import("../repo/repo.zig");
const hash = @import("../hash/hash.zig");
const pretty = @import("../pretty/pretty.zig");
const shortlog = @import("../pretty/shortlog.zig");
const formatpatch = @import("../patch/format.zig");
const sequencer = @import("../commit/sequencer.zig");
const object = @import("../object/object.zig");
const message = @import("../object/message.zig");
const ft = @import("filters.zig");
const encoding = @import("../text.zig").encoding;
const legacy = @import("../text/legacy.zig");
const legacy_tables = @import("../text/legacy/tables.zig");
const legacy_disputes = @import("legacy_disputes.zig");
const builtin = @import("builtin");
const iconv_record = @import("iconv_record");
const xenoglyph = @import("xenoglyph");

const testing = std.testing;

const attributes =
    \\*.u16 text working-tree-encoding=UTF-16
    \\*.u16le working-tree-encoding=UTF-16LE
    \\*.u16be working-tree-encoding=UTF-16BE
    \\*.u16lebom working-tree-encoding=UTF-16LE-BOM
    \\*.u32 working-tree-encoding=UTF-32
    \\*.u32le working-tree-encoding=UTF-32LE
    \\*.crlf16 text eol=crlf working-tree-encoding=UTF-16LE
    \\*.u8 working-tree-encoding=UTF-8
    \\
;

/// Text in UTF-8, with a character outside the basic plane.
const text = "caf\xc3\xa9 \xf0\x9f\x98\x80\nline two\n";

/// `text` in `e`, as the file in the working tree that git takes in.
fn encoded(gpa: std.mem.Allocator, e: encoding.Encoding, bom: enum { order, little, big }) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const which: encoding.Encoding = switch (bom) {
        .order => e,
        .little => .utf16le_bom,
        .big => .utf16be_bom,
    };
    return gpa.dupe(u8, try encoding.fromUtf8(arena.allocator(), which, text));
}

test "UTF-16 and UTF-32 files are stored as UTF-8 and checked out as git checks them out" {
    const gpa = testing.allocator;
    const io = testing.io;
    const le_bom = try encoded(gpa, .utf16, .little);
    defer gpa.free(le_bom);
    const be_bom = try encoded(gpa, .utf16, .big);
    defer gpa.free(be_bom);
    const le = try encoded(gpa, .utf16le, .order);
    defer gpa.free(le);
    const be = try encoded(gpa, .utf16be, .order);
    defer gpa.free(be);
    const le32 = try encoded(gpa, .utf32le, .order);
    defer gpa.free(le32);
    const crlf = try encoded(gpa, .utf16le, .order);
    defer gpa.free(crlf);
    // UTF-32 with a mark, written as the platform's git reads it either way.
    var u32_bytes: std.ArrayList(u8) = .empty;
    defer u32_bytes.deinit(gpa);
    try u32_bytes.appendSlice(gpa, "\xff\xfe\x00\x00");
    try u32_bytes.appendSlice(gpa, le32);

    const files = [_][2][]const u8{
        .{ ".gitattributes", attributes },
        .{ "little.u16", le_bom },
        .{ "big.u16", be_bom },
        .{ "a.u16le", le },
        .{ "a.u16be", be },
        .{ "a.u16lebom", le_bom },
        .{ "a.u32", u32_bytes.items },
        .{ "a.u32le", le32 },
        .{ "a.crlf16", crlf },
        .{ "a.u8", text },
        .{ "empty.u16", "" },
    };
    var twin = try ft.Twin.init(gpa, io, &.{}, &files);
    defer twin.deinit();

    try twin.theirs.exec(io, &.{ "add", "-A" });
    const theirs_tree = try ft.treeOf(gpa, io, &twin.theirs);
    const ours_tree = try ft.relicAdd(gpa, io, twin.ours.dir, .{});
    if (!ours_tree.eql(theirs_tree)) {
        const listing = try twin.theirs.run(io, &.{ "ls-files", "-s" });
        defer gpa.free(listing);
        const ours = try twin.ours.run(io, &.{ "ls-files", "-s" });
        defer gpa.free(ours);
        std.debug.print("relic's tree is not git's\ngit:\n{s}relic:\n{s}", .{ listing, ours });
        return error.TestUnexpectedResult;
    }
    // What is stored is UTF-8.
    const stored = try twin.theirs.run(io, &.{ "cat-file", "blob", ":a.u16le" });
    defer gpa.free(stored);
    try testing.expectEqualStrings(text, stored);

    // git finds relic's index clean against the files.
    const status = try twin.ours.run(io, &.{ "diff", "--name-only" });
    defer gpa.free(status);
    try testing.expectEqualStrings("", status);

    try ft.emptyWorktree(io, twin.theirs.dir);
    try twin.theirs.exec(io, &.{ "checkout", "--", "." });
    try ft.emptyWorktree(io, twin.ours.dir);
    _ = try ft.relicCheckout(gpa, io, twin.ours.dir, ours_tree, .{});
    for (files) |file| {
        // musl's iconv writes UTF-16 and UTF-32 big-endian with no mark, which
        // git then refuses to read back: on a musl host relic is held to its
        // meaning, the mark and the order of the Linux git it is on.
        const plain: ?encoding.Encoding = if (std.mem.endsWith(u8, file[0], ".u16")) .utf16 else if (std.mem.endsWith(u8, file[0], ".u32")) .utf32 else null;
        if ((try host()) == .musl and file[1].len > 0) if (plain) |e| {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const ours = try twin.ours.dir.readFileAlloc(io, file[0], arena.allocator(), .limited(1 << 20));
            try expect.equalSlices(u8, try encoding.fromUtf8(arena.allocator(), e, text), ours);
            try testing.expect(std.mem.startsWith(u8, ours, "\xff\xfe"));
            continue;
        };
        try ft.expectSameFile(gpa, io, &twin.ours, &twin.theirs, file[0]);
    }
}

test "a UTF-16LE-BOM file with no mark is read in the byte order the platform's git reads it in" {
    const gpa = testing.allocator;
    const io = testing.io;
    const bare = try encoded(gpa, .utf16le, .order);
    defer gpa.free(bare);
    if (encoding.written_order == .little) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        try testing.expectEqualStrings(text, try encoding.toUtf8(arena.allocator(), .utf16le_bom, bare));
    }
    // musl's iconv reads it big-endian; relic reads it there as glibc's does.
    if ((try host()) == .musl) return;
    var twin = try ft.Twin.init(gpa, io, &.{}, &.{ .{ ".gitattributes", attributes }, .{ "bare.u16lebom", bare } });
    defer twin.deinit();
    try twin.theirs.exec(io, &.{ "add", "-A" });
    try testing.expect((try ft.relicAdd(gpa, io, twin.ours.dir, .{})).eql(try ft.treeOf(gpa, io, &twin.theirs)));
}

test "a file that breaks git's byte order mark rules is refused when it is stored, as git refuses it" {
    const gpa = testing.allocator;
    const io = testing.io;
    const le = try encoded(gpa, .utf16le, .order);
    defer gpa.free(le);
    const le_bom = try encoded(gpa, .utf16, .little);
    defer gpa.free(le_bom);
    const cases = [_][2][]const u8{
        // UTF-16 needs a mark, and UTF-16LE may not have one.
        .{ "missing.u16", le },
        .{ "extra.u16le", le_bom },
        // Not UTF-16 at all: an odd number of bytes.
        .{ "odd.u16le", "abc" },
    };
    for (cases) |case| {
        var twin = try ft.Twin.init(gpa, io, &.{}, &.{ .{ ".gitattributes", attributes }, case });
        defer twin.deinit();
        twin.theirs.report_failures = false;
        try expect.failure(error.GitFailed, twin.theirs.run(io, &.{ "add", "-A" }));
        expect.failure(error.WorkingTreeEncodingFailed, ft.relicAdd(gpa, io, twin.ours.dir, .{})) catch |err| {
            std.debug.print("{s} was stored\n", .{case[0]});
            return err;
        };
    }
}

test "an encoding other than UTF-8, UTF-16 and UTF-32 is refused by name, and true or false is no encoding" {
    const gpa = testing.allocator;
    const io = testing.io;
    const cases = [_]struct { attrs: []const u8, err: anyerror }{
        .{ .attrs = "*.txt working-tree-encoding=SHIFT-JIS\n", .err = error.UnsupportedAttribute },
        .{ .attrs = "*.txt working-tree-encoding\n", .err = error.InvalidWorkingTreeEncoding },
        .{ .attrs = "*.txt -working-tree-encoding\n", .err = error.InvalidWorkingTreeEncoding },
    };
    for (cases) |case| {
        var twin = try ft.Twin.init(gpa, io, &.{}, &.{ .{ ".gitattributes", case.attrs }, .{ "a.txt", "plain\n" } });
        defer twin.deinit();
        try expect.failure(case.err, ft.relicAdd(gpa, io, twin.ours.dir, .{}));
    }
    // git dies over true and false too.
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try r.writeFile(io, ".gitattributes", "*.txt working-tree-encoding\n");
    try r.writeFile(io, "a.txt", "plain\n");
    r.report_failures = false;
    try expect.failure(error.GitFailed, r.run(io, &.{ "add", "-A" }));
}

/// Write `bytes` as an object of `kind` and return its name.
fn hashObject(gpa: std.mem.Allocator, io: Io, r: *testgit.Repo, kind: []const u8, bytes: []const u8) ![]u8 {
    const out = try r.runInput(io, &.{ "hash-object", "-t", kind, "-w", "--stdin" }, bytes);
    defer r.gpa.free(out);
    return gpa.dupe(u8, std.mem.trimEnd(u8, out, "\n"));
}

/// The commits these compare, made as bytes so each says exactly what it
/// says: `main` at an empty root, `topic` on it with a commit in Latin-1
/// (its author's name too), one in UTF-8 holding a character Latin-1 does
/// not have, one naming Latin-1 by another spelling, and one naming UTF-8.
/// Each adds a file, so each picks cleanly.
fn encodedHistory(io: Io, r: *testgit.Repo) !void {
    const gpa = r.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const empty = try hashObject(a, io, r, "tree", "");
    const people = "author Fixture <fixture@example.com> 1700000000 +0000\ncommitter Fixture <fixture@example.com> 1700000000 +0000\n";
    var parent = try hashObject(a, io, r, "commit", try a.print("tree {s}\n{s}\nbase\n", .{ empty, people }));
    try r.exec(io, &.{ "update-ref", "refs/heads/main", parent });
    try r.exec(io, &.{ "reset", "-q", "--hard" });
    const commits = [_]struct { file: []const u8, header: []const u8 }{
        .{ .file = "a.txt", .header = "author Ren\xe9 Lat <rene@example.com> 1700000100 +0100\ncommitter Fixture <fixture@example.com> 1700000100 +0000\nencoding ISO-8859-1\n\ncaf\xe9 subject\n\nA body \xe9t\xe9 in Latin-1.\n" },
        .{ .file = "b.txt", .header = "author Fixture <fixture@example.com> 1700000200 +0000\ncommitter Fixture <fixture@example.com> 1700000200 +0000\n\neuro \xe2\x82\xac sign\n\nNot in Latin-1.\n" },
        .{ .file = "c.txt", .header = "author Fixture <fixture@example.com> 1700000300 +0000\ncommitter Fixture <fixture@example.com> 1700000300 +0000\nencoding latin1\n\nna\xefve spelling\n" },
        .{ .file = "d.txt", .header = "author J\xc3\xb6rg <jorg@example.com> 1700000400 +0000\ncommitter Fixture <fixture@example.com> 1700000400 +0000\nencoding UTF-8\n\nsaid UTF-8: caf\xc3\xa9\n" },
    };
    var entries: std.ArrayList(u8) = .empty;
    for (commits) |c| {
        const blob = try hashObject(a, io, r, "blob", c.file);
        try entries.print(a, "100644 blob {s}\t{s}\n", .{ blob, c.file });
        const tree_out = try r.runInput(io, &.{"mktree"}, entries.items);
        const tree = std.mem.trimEnd(u8, tree_out, "\n");
        parent = try hashObject(a, io, r, "commit", try a.print("tree {s}\nparent {s}\n{s}", .{ tree, parent, c.header }));
        gpa.free(tree_out);
    }
    try r.exec(io, &.{ "update-ref", "refs/heads/topic", parent });
}

/// The encodings `i18n.logOutputEncoding` is compared in: unset, UTF-8 in
/// two spellings, and Latin-1 in two.
const log_encodings = [_]?[]const u8{ null, "UTF-8", "utf8", "ISO-8859-1", "latin1" };

fn setLogEncoding(io: Io, r: *testgit.Repo, e: ?[]const u8) !void {
    if (e) |name| try r.setConfig(io, "i18n.logOutputEncoding", name) else {
        r.report_failures = false;
        defer r.report_failures = true;
        // unsetting what is not set exits 5; either way it is unset
        r.exec(io, &.{ "config", "--unset", "i18n.logOutputEncoding" }) catch |err| switch (err) {
            error.GitFailed => {},
            else => |e2| return e2,
        };
    }
}

test "commits in Latin-1 and UTF-8 are written as git log, git shortlog and git format-patch write them in each log encoding" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try encodedHistory(io, &r);
    const listing = try r.run(io, &.{ "rev-list", "main..topic" });
    defer gpa.free(listing);
    const formats = [_][]const u8{ "%s|%an|%ae|%e", "%B", "%b%n%aN %cn" };
    const main_text = try r.line(io, &.{ "rev-parse", "main" });
    defer gpa.free(main_text);
    const main_oid = try hash.Oid.parse(.sha1, main_text);
    const topic_text = try r.line(io, &.{ "rev-parse", "topic" });
    defer gpa.free(topic_text);
    const topic = try hash.Oid.parse(.sha1, topic_text);
    for (log_encodings) |e| {
        try setLogEncoding(io, &r, e);
        var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
        defer repo.deinit(io);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        // git log --format, one commit at a time
        var lines = std.mem.tokenizeScalar(u8, listing, '\n');
        while (lines.next()) |hex| {
            for (formats) |format| {
                const theirs = try r.run(io, &.{ "log", "-1", try a.print("--format={s}", .{format}), hex });
                defer gpa.free(theirs);
                var ours: std.ArrayList(u8) = .empty;
                try pretty.formatCommit(a, io, .{ .db = repo.objectDatabase(), .oid = try hash.Oid.parse(.sha1, hex), .format = format }, &ours, .{ .output_encoding = try message.logOutputEncoding(repo.configuration()) });
                try ours.append(a, '\n');
                testing.expectEqualStrings(theirs, try asHostWrites(a, e, ours.items)) catch |err| {
                    std.debug.print("git log --format={s} {s} in {?s}\n", .{ format, hex, e });
                    return err;
                };
            }
        }
        // git shortlog, with and without emails
        for ([_]bool{ false, true }) |email| {
            const theirs = try r.run(io, &.{ "shortlog", if (email) "-e" else "-n", "main..topic" });
            defer gpa.free(theirs);
            var s = try shortlog.Shortlog.init(gpa, try shortlog.configured(a, repo.configuration(), .{ .email = email, .numbered = !email }));
            defer s.deinit();
            lines = std.mem.tokenizeScalar(u8, listing, '\n');
            while (lines.next()) |hex| try s.add(io, repo.objectDatabase(), try hash.Oid.parse(.sha1, hex));
            var w: Io.Writer.Allocating = .init(a);
            try s.write(&w.writer);
            testing.expectEqualStrings(theirs, try asHostWrites(a, e, w.written())) catch |err| {
                std.debug.print("git shortlog in {?s}\n", .{e});
                return err;
            };
        }
        // git format-patch, with a cover letter
        const theirs = try r.run(io, &.{ "format-patch", "--stdout", "--no-signature", "--cover-letter", "main..topic" });
        defer gpa.free(theirs);
        const sender: object.Signature = .{ .name = "Fixture", .email = "fixture@example.com", .when_secs = testgit.fixture_date, .offset_minutes = 0 };
        var series = try formatpatch.format(gpa, io, &repo, .{ .upstream = main_oid, .tip = topic }, .{ .cover_letter = .on, .cover = .{ .sender = sender } });
        defer series.deinit();
        var w: Io.Writer.Allocating = .init(a);
        try series.writeMbox(&w.writer);
        expectMailsAlike(a, e, theirs, w.written()) catch |err| {
            std.debug.print("git format-patch in {?s}\n", .{e});
            return err;
        };
    }
}

/// Whether the host's git is no judge of the encoding `name` at all: a name
/// FreeBSD's iconv does not know (`freebsdName`), whose every text its git
/// keeps as it was. relic is held to the name's meaning there, its tables,
/// as where musl's iconv alone differs.
fn judgedByMeaning(on: Host, name: []const u8) !bool {
    return on == .freebsd and try freebsdName(name) == .unknown;
}

/// What a host's iconv writes in place of a character the encoding `name`
/// lacks: musl's `*` in every encoding, and FreeBSD's what its database names
/// for the encoding (`freebsdName`), where Apple's, glibc's and Git for
/// Windows' refuse the text and git keeps it as it was. relic keeps it
/// too, so a substituting host's git writes relic's text
/// with the substitute in that character's place. Null where the host's
/// git keeps it.
fn substituteOn(on: Host, name: []const u8) !?[]const u8 {
    return switch (on) {
        .musl => "*",
        .freebsd => switch (try freebsdName(name)) {
            .unknown => null,
            .invalid => |bytes| bytes,
        },
        .apple, .glibc, .windows, .other => null,
    };
}

/// What FreeBSD's iconv (citrus) makes of the encoding `name`, by its
/// databases (share/i18n/esdb): `.unknown` for a name its esdb.alias does
/// not know, which iconv_open refuses, so git keeps every text in it; else
/// what it writes for a character the encoding lacks
/// (`_citrus_iconv_std_iconv_convert`): the encoding's `INVALID`, `?` in
/// most, GETA (〓) in Shift_JIS's and EUC-JP's, and nothing in the CP
/// family's single-byte pages, whose database names none (nightly
/// 50412251965: CP866 dropped U+1F600, Latin-1 wrote the euro as `?`).
const FreeBsdName = union(enum) { unknown, invalid: []const u8 };

fn freebsdName(name: []const u8) !FreeBsdName {
    // Each name, and its `INVALID` bytes; null for a name FreeBSD does not know.
    const known = [_]struct { []const u8, ?[]const u8 }{
        .{ "866", "" },              .{ "cp1250", "" },                      .{ "cp1251", "" },
        .{ "cp1252", "" },           .{ "cp1253", "" },                      .{ "cp1254", "" },
        .{ "cp1255", "" },           .{ "cp1256", "" },                      .{ "cp1257", "" },
        .{ "cp1258", "" },           .{ "windows-874", "" },                 .{ "csshiftjis", "\x81\xac" },
        .{ "ms932", "\x81\xac" },    .{ "cseucpkdfmtjapanese", "\xa2\xae" }, .{ "chinese", null },
        .{ "csgb2312", null },       .{ "gb2312", "?" },                     .{ "csiso58gb231280", null },
        .{ "gb_2312-80", null },     .{ "iso-ir-58", null },                 .{ "koi8-r", "?" },
        .{ "cskoi8r", null },        .{ "iso88591", null },                  .{ "iso885911", null },
        .{ "iso88599", null },       .{ "arabic", "?" },                     .{ "big5", "?" },
        .{ "big5-hkscs", "?" },      .{ "csbig5", "?" },                     .{ "cseuckr", "?" },
        .{ "csisolatin2", "?" },     .{ "csisolatin3", "?" },                .{ "csisolatin4", "?" },
        .{ "csisolatin5", "?" },     .{ "csisolatin6", "?" },                .{ "csisolatincyrillic", "?" },
        .{ "csisolatingreek", "?" }, .{ "csisolatinhebrew", "?" },           .{ "csksc56011987", "?" },
        .{ "csmacintosh", "?" },     .{ "gb18030", "?" },                    .{ "gbk", "?" },
        .{ "iso-8859-1", "?" },      .{ "latin1", "?" },                     .{ "iso-8859-11", "?" },
        .{ "iso-8859-13", "?" },     .{ "iso-8859-14", "?" },                .{ "iso-8859-15", "?" },
        .{ "iso-8859-16", "?" },     .{ "koi8", "?" },                       .{ "koi8-ru", "?" },
        .{ "koi8-u", "?" },          .{ "tis-620", "?" },
    };
    for (known) |entry| if (std.ascii.eqlIgnoreCase(entry[0], name)) return if (entry[1]) |bytes| .{ .invalid = bytes } else .unknown;
    std.debug.print("{s}: what FreeBSD's esdb names for it is not looked up here\n", .{name});
    return error.TestUnexpectedResult;
}

/// `ours`, a text relic wrote in the encoding `e`, as the host's git writes
/// it: the euro, the one character of the fixtures that Latin-1 lacks, as
/// the host's substitute where its iconv writes one (`substituteOn`).
fn asHostWrites(a: std.mem.Allocator, e: ?[]const u8, ours: []const u8) ![]const u8 {
    return substitutedOn(a, try host(), e, ours);
}

fn substitutedOn(a: std.mem.Allocator, on: Host, e: ?[]const u8, ours: []const u8) ![]const u8 {
    const name = e orelse return ours;
    if (!std.ascii.eqlIgnoreCase(name, "ISO-8859-1") and !std.ascii.eqlIgnoreCase(name, "latin1")) return ours;
    const substitute = try substituteOn(on, name) orelse return ours;
    return std.mem.replaceOwned(u8, a, ours, "\xe2\x82\xac", substitute);
}

/// git's format-patch mails and relic's (`ours`) in `e`, each mail as the
/// host's git writes it. Where the host substitutes (`asHostWrites`) in a
/// mail's Subject or body, its git converted the message, and writes no
/// MIME headers for one that is then ASCII, where relic, as git where the
/// conversion fails, kept the UTF-8 and labels its RFC 2047 words and
/// Content-Type with the output encoding: the mail's first line, its
/// decoded Subject and its body are compared. Every other mail is
/// compared whole.
fn expectMailsAlike(a: std.mem.Allocator, e: ?[]const u8, theirs: []const u8, ours: []const u8) !void {
    var their_mails = std.mem.splitSequence(u8, theirs, "\nFrom ");
    var our_mails = std.mem.splitSequence(u8, ours, "\nFrom ");
    while (our_mails.next()) |mail| {
        const their_mail = their_mails.next() orelse "";
        const subject = try subjectOf(a, mail);
        const written_subject = try asHostWrites(a, e, subject);
        const written_body = try asHostWrites(a, e, afterHeaders(mail));
        if (std.mem.eql(u8, subject, written_subject) and std.mem.eql(u8, afterHeaders(mail), written_body)) {
            try testing.expectEqualStrings(their_mail, mail);
            continue;
        }
        try testing.expectEqualStrings(firstLine(their_mail), firstLine(mail));
        try testing.expectEqualStrings(try subjectOf(a, their_mail), written_subject);
        try testing.expectEqualStrings(afterHeaders(their_mail), written_body);
    }
    try testing.expect(their_mails.next() == null);
}

/// A mail's Subject, unfolded, its RFC 2047 Q words decoded (git writes no
/// other kind), and the space between two words dropped; "" where it has
/// none.
fn subjectOf(a: std.mem.Allocator, mail: []const u8) ![]const u8 {
    const headers = mail[0 .. std.mem.find(u8, mail, "\n\n") orelse mail.len];
    const at = if (std.mem.startsWith(u8, headers, "Subject: ")) 0 else (std.mem.find(u8, headers, "\nSubject: ") orelse return "") + 1;
    var lines = std.mem.splitScalar(u8, headers[at + "Subject: ".len ..], '\n');
    var value: std.ArrayList(u8) = .empty;
    try value.appendSlice(a, lines.first());
    while (lines.next()) |line| {
        if (line.len == 0 or (line[0] != ' ' and line[0] != '\t')) break;
        try value.appendSlice(a, line);
    }
    const v = value.items;
    var out: std.ArrayList(u8) = .empty;
    // Where the space after an encoded word starts in `out`, dropped if
    // another word follows it.
    var gap: ?usize = null;
    var i: usize = 0;
    while (i < v.len) {
        if (std.mem.startsWith(u8, v[i..], "=?")) word: {
            const q = std.mem.findScalarPos(u8, v, i + 2, '?') orelse break :word;
            if (q + 2 >= v.len or v[q + 2] != '?' or (v[q + 1] | 0x20) != 'q') break :word;
            const end = std.mem.findPos(u8, v, q + 3, "?=") orelse break :word;
            if (gap) |g| out.shrinkRetainingCapacity(g);
            var j = q + 3;
            while (j < end) : (j += 1) switch (v[j]) {
                '_' => try out.append(a, ' '),
                '=' => {
                    if (end - j < 3) return error.TestUnexpectedResult;
                    try out.append(a, try std.fmt.parseInt(u8, v[j + 1 ..][0..2], 16));
                    j += 2;
                },
                else => |c| try out.append(a, c),
            };
            i = end + 2;
            gap = out.items.len;
            continue;
        }
        if (v[i] != ' ' and v[i] != '\t') gap = null;
        try out.append(a, v[i]);
        i += 1;
    }
    return out.items;
}

test "a mail's Subject is read unfolded, its Q words decoded and the space between two of them dropped" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("[PATCH 2/4] euro \xe2\x82\xac sign", try subjectOf(a, "x Mon Sep 17 00:00:00 2001\nSubject: [PATCH 2/4] =?ISO-8859-1?q?euro=20=E2=82=AC=20sign?=\nMIME-Version: 1.0\n\nbody\n"));
    try testing.expectEqualStrings("[PATCH] a\xc3\xa9 b c", try subjectOf(a, "Subject: [PATCH] =?UTF-8?q?a=C3=A9?=\n =?UTF-8?q?_b?= c\n\n"));
    try testing.expectEqualStrings("[PATCH] as it is", try subjectOf(a, "From: x\nSubject: [PATCH] as it is\n\nSubject: not this\n"));
    try testing.expectEqualStrings("", try subjectOf(a, "From: x\n\nSubject: in the body\n"));
}

fn firstLine(mail: []const u8) []const u8 {
    return mail[0 .. std.mem.findScalar(u8, mail, '\n') orelse mail.len];
}

fn afterHeaders(mail: []const u8) []const u8 {
    return mail[(std.mem.find(u8, mail, "\n\n") orelse return "") + 2 ..];
}

/// A commit of `body` under `header_encoding` (none when null) on an empty tree.
fn commitOf(a: std.mem.Allocator, io: Io, r: *testgit.Repo, header_encoding: ?[]const u8, body: []const u8) ![]u8 {
    const empty = try hashObject(a, io, r, "tree", "");
    const people = "author Fixture <fixture@example.com> 1700000000 +0000\ncommitter Fixture <fixture@example.com> 1700000000 +0000\n";
    const header = if (header_encoding) |e| try a.print("encoding {s}\n", .{e}) else "";
    return hashObject(a, io, r, "commit", try a.print("tree {s}\n{s}{s}\n{s}", .{ empty, people, header, body }));
}

/// `git log -1 --format=%B` of `hex` in `out_encoding` (UTF-8 when null), and relic's.
fn expectLoggedAlike(a: std.mem.Allocator, io: Io, r: *testgit.Repo, hex: []const u8, out_encoding: ?[]const u8, what: []const u8) !void {
    return expectLoggedAs(a, io, r, hex, out_encoding, what, null);
}

/// `expectLoggedAlike`, with relic's text as the host's git writes it where
/// `substituted` is given: the character relic kept (`[0]`) as the host's
/// substitute (`[1]`).
fn expectLoggedAs(a: std.mem.Allocator, io: Io, r: *testgit.Repo, hex: []const u8, out_encoding: ?[]const u8, what: []const u8, substituted: ?[2][]const u8) !void {
    try setLogEncoding(io, r, out_encoding);
    const theirs = try r.run(io, &.{ "log", "-1", "--format=%B", hex });
    defer r.gpa.free(theirs);
    var repo = try repo_mod.Repository.open(r.gpa, io, r.dir, .{});
    defer repo.deinit(io);
    var ours: std.ArrayList(u8) = .empty;
    try pretty.formatCommit(a, io, .{ .db = repo.objectDatabase(), .oid = try hash.Oid.parse(.sha1, hex), .format = "%B" }, &ours, .{ .output_encoding = try message.logOutputEncoding(repo.configuration()) });
    try ours.append(a, '\n');
    const written = if (substituted) |pair| try std.mem.replaceOwned(u8, a, ours.items, pair[0], pair[1]) else ours.items;
    testing.expectEqualStrings(theirs, written) catch |err| {
        std.debug.print("{s} in {?s}\n", .{ what, out_encoding });
        return err;
    };
}

test "each encoding is converted as the host's git log converts it where its iconv agrees with relic, and as the standard where the platforms differ: every sequence relic reads, every character it writes, and a byte or character it has not kept as it was" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var seen: std.AutoHashMapUnmanaged(*const legacy.Legacy, void) = .empty;
    var failed: usize = 0;
    for (legacy_tables.names) |entry| {
        const name, const l = entry;
        // A name the host's iconv does not know: the encoding is compared
        // under the next of its names, or held to its meaning where it has
        // none the host knows (`judgedByMeaning`).
        if (seen.contains(l)) continue;
        if (try judgedByMeaning(try host(), name)) continue;
        try seen.put(a, l, {});
        // Each encoding compared, and every one that differs named, so
        // that one run shows a host's every difference.
        expectEncodingAlike(a, io, &r, name, l) catch |err| {
            std.debug.print("{s}: {t}\n", .{ name, err });
            failed += 1;
        };
    }
    if (failed != 0) {
        std.debug.print("{d} encodings converted otherwise than the host's git converts them\n", .{failed});
        return error.TestExpectedEqual;
    }
}

/// One encoding of the test above, under `name`: every sequence relic
/// reads, every character it writes, and a byte or character it has not
/// kept as it was.
fn expectEncodingAlike(a: std.mem.Allocator, io: Io, r: *testgit.Repo, name: []const u8, l: *const legacy.Legacy) !void {
    // Every sequence past ASCII relic reads, and the ASCII it reads
    // otherwise, each after a space so that none composes with the one
    // before, in a commit that names the encoding, read out in UTF-8.
    var bytes: Writing = .{};
    var chars: Writing = .{};
    var b: [4]u8 = undefined;
    for (0x21..0x100) |b0| {
        b[0] = @intCast(b0);
        const alone = try readOne(a, l, b[0..1], &bytes, &chars);
        // two bytes: a lead and its trail, or a letter and the mark it
        // composes with
        if (alone and l.longest == 1) continue;
        for (0x21..0x100) |b1| {
            b[1] = @intCast(b1);
            if (try readOne(a, l, b[0..2], &bytes, &chars) or alone) continue;
            for (0xa1..0xff) |b2| {
                if (l.encoding != .euc_jp) break;
                b[2] = @intCast(b2);
                _ = try readOne(a, l, b[0..3], &bytes, &chars);
            }
            // GB18030's four bytes, one in 61 of them
            for (0x81..0xff) |b2| for (0x30..0x3a) |b3| {
                if (l.encoding != .gb18030 or b1 > 0x39) break;
                if ((b0 * 7 + b1 * 3 + b2 * 5 + b3) % 61 != 0) continue;
                b[2] = @intCast(b2);
                b[3] = @intCast(b3);
                _ = try readOne(a, l, b[0..4], &bytes, &chars);
            };
        }
    }
    const subject = try a.print("every sequence of {s}\n\n", .{name});
    try expectLoggedAlike(a, io, r, try commitOf(a, io, r, name, try a.print("{s}{s}\n", .{ subject, bytes.list.items })), null, name);
    // Every character relic writes, one in 31 past the Basic
    // Multilingual Plane, in a UTF-8 commit read out in the encoding.
    var written: Writing = .{};
    var cp: u21 = 0x21;
    while (cp <= 0x10ffff) : (cp += 1) {
        if (cp >= 0xd800 and cp <= 0xdfff) continue;
        if (cp > 0xffff and cp % 31 != 0) continue;
        var i: usize = 0;
        var out: [4]u8 = undefined;
        const n = legacy.encodeAt(l, &.{cp}, &i, &out) orelse continue;
        // Where the host's iconv writes it otherwise, relic writes the
        // standard's bytes, and the host's git is not asked.
        if (try heldToStandardWrite(l, cp, out[0..n])) continue;
        var utf8: [4]u8 = undefined;
        try written.add(a, utf8[0..try std.unicode.utf8Encode(cp, &utf8)]);
    }
    try expectLoggedAlike(a, io, r, try commitOf(a, io, r, null, try a.print("{s}{s}\n", .{ subject, written.list.items })), name, name);
    // A byte no sequence begins with, and a character none of these
    // writes that Apple's iconv has no transliteration for (U+1F600;
    // U+4E00 it writes as "gal." in ISO-8859-2): git keeps the message
    // as it was. Not a byte Apple's iconv reads and glibc's does not,
    // which relic refuses and the Mac's git converts: windows-874's
    // 0xFF, and every byte glibc's KOI-8 lacks, which Apple's reads as
    // KOI8-R's.
    var refused: ?u8 = null;
    if (!std.mem.eql(u8, name, "koi8")) for ([_]u8{ 0xff, 0x81, 0xa0, 0x80 }) |byte| {
        if (byte == 0xff and std.mem.eql(u8, name, "windows-874")) continue;
        var i: usize = 0;
        var cps: [2]u21 = undefined;
        // A byte the host's iconv reads otherwise than relic: its git
        // converts what relic keeps.
        if ((try hostDisputes(disputesOf(l).reads, 1, byte)) != .agrees) continue;
        if (legacy.decodeAt(l, &.{ byte, 0x20 }, &i, &cps) == null) {
            refused = byte;
            break;
        }
    };
    if (refused) |byte| try expectLoggedAlike(a, io, r, try commitOf(a, io, r, name, try a.print("refused {x:0>2}: {c}\n", .{ byte, byte })), null, name);
    // U+1F600, which only GB18030 has: where the host's iconv writes
    // it otherwise (Apple's has no GB18030 past the Basic Multilingual
    // Plane), relic writes the standard's bytes.
    var at: usize = 0;
    var emoji: [4]u8 = undefined;
    const emoji_len = legacy.encodeAt(l, &.{0x1f600}, &at, &emoji);
    if (emoji_len) |n| if (try heldToStandardWrite(l, 0x1f600, emoji[0..n])) return;
    // musl's iconv writes `*` for it where relic and the other three keep
    // the message: relic is held to its meaning, and the host's git is not asked.
    if (emoji_len == null and (try hostDisputes(disputesOf(l).writes, 0, 0x1f600)) == .meaning) return;
    const unmappable = try commitOf(a, io, r, null, "unmappable \xf0\x9f\x98\x80\n");
    // FreeBSD's writes what its database names for it (`freebsdName`).
    if (emoji_len == null and (try host()) == .freebsd) if (try substituteOn(.freebsd, name)) |substitute| {
        try expectLoggedAs(a, io, r, unmappable, name, name, .{ "\xf0\x9f\x98\x80", substitute });
        return;
    };
    try expectLoggedAlike(a, io, r, unmappable, name, name);
}

// Git for Windows' own iconv, the job's git's libiconv-2.dll, reads and
// writes as tools/git-for-windows-iconv.txt records it, which the tables
// were written from: a test for each part of the
// record, each within a test's time on a Windows runner, x86_64's or
// arm64's.
test "Git for Windows' own iconv reads and writes as tools/git-for-windows-iconv.txt records it, its part 1 of 6" {
    if (comptime builtin.target.os.tag == .windows) try heldIconvAsRecorded(0) else return error.SkipZigTest;
}
test "Git for Windows' own iconv reads and writes as tools/git-for-windows-iconv.txt records it, its part 2 of 6" {
    if (comptime builtin.target.os.tag == .windows) try heldIconvAsRecorded(1) else return error.SkipZigTest;
}
test "Git for Windows' own iconv reads and writes as tools/git-for-windows-iconv.txt records it, its part 3 of 6" {
    if (comptime builtin.target.os.tag == .windows) try heldIconvAsRecorded(2) else return error.SkipZigTest;
}
test "Git for Windows' own iconv reads and writes as tools/git-for-windows-iconv.txt records it, its part 4 of 6" {
    if (comptime builtin.target.os.tag == .windows) try heldIconvAsRecorded(3) else return error.SkipZigTest;
}
test "Git for Windows' own iconv reads and writes as tools/git-for-windows-iconv.txt records it, its part 5 of 6" {
    if (comptime builtin.target.os.tag == .windows) try heldIconvAsRecorded(4) else return error.SkipZigTest;
}
test "Git for Windows' own iconv reads and writes as tools/git-for-windows-iconv.txt records it, its part 6 of 6" {
    if (comptime builtin.target.os.tag == .windows) try heldIconvAsRecorded(5) else return error.SkipZigTest;
}

comptime {
    std.debug.assert(iconv_record.part_count == 6);
}

/// The libiconv-2.dll of the job's git (the git the tests run, in its
/// prefix's `bin`: `heldIconv`) measured over the labels of the record's part `part`, against that part
/// of the record the tables were written from: where they differ, the test
/// fails with the part measured, in its output and in the job's artifact of
/// preflight's timings, to be committed and the tables written again.
///
/// What is held is the conversions (`measuredAgainst`): relic converts as git does from
/// one set of tables, on the x86_64 build and the arm64 one alike. The part's
/// `source` and `library` lines say what the record was measured from: a job
/// whose git is another release, with another dll that converts the same,
/// holds, and says so in one line naming both. The job's git is its runner's
/// once that is git's latest release or newer, so it moves with the runner's
/// image; a dll held to its bytes failed on every new one (relic's nightly
/// 50201968210: Git for Windows 2.56.1.windows.2's dll against the record's
/// 2.56.0, every conversion the same).
fn heldIconvAsRecorded(part: u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const path = std.Io.Dir.path;
    // The git the tests run, the job's on a hosted job, named by
    // PREFLIGHT_GIT or first on the path: preflight's test runner keeps its
    // PREFLIGHT_ variables from the tests (push run 44966563412 found none).
    // It names its own tree by its exec path, the tree's
    // <prefix>/libexec/git-core. A Windows machine with no git, not a hosted
    // one, skips.
    var env = try testgit.programEnviron(a);
    const asked = testgit.run(a, io, .{ .argv = &.{ testgit.program(), "--exec-path" }, .environ_map = &env }) catch
        return if (testgit.hostedJob()) error.NoGitOnHostedJob else error.SkipZigTest;
    if (asked.term != .exited or asked.term.exited != 0) return error.NoGitOnHostedJob;
    const held = try heldIconv(a, std.mem.trimEnd(u8, asked.stdout, "\r\n"));
    const dir = held.tree;
    const dll = held.dll;
    // What the part is measured from, for a record made again: the git's
    // release as it names it (`2.56.1.windows.1`); it has no archive hash.
    const said = try testgit.run(a, io, .{ .argv = &.{ testgit.program(), "--version" }, .environ_map = &env });
    try testgit.expectEnd(said.term, said.stderr, &.{0});
    const version_line = std.mem.trimEnd(u8, said.stdout, "\r\n");
    const release = if (std.mem.startsWith(u8, version_line, "git version ")) version_line["git version ".len..] else version_line;
    const source: [2][]const u8 = .{ try a.print("git-{s}", .{release}), "-" };
    const dll_bytes = try Io.Dir.cwd().readFileAlloc(io, try path.join(a, &.{ dir, dll }), a, .limited(64 << 20));
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(dll_bytes, &digest, .{});
    const measured = try iconv_record.measurePart(
        a,
        try iconv_record.dllIconv(a, try path.join(a, &.{ dir, dll })),
        source,
        .{ dll, try a.print("{x}", .{&digest}) },
        try iconv_record.labels(a, xenoglyph.encoding, legacy),
        part,
    );
    const recorded = iconv_record.partOf(@embedFile("git-for-windows-iconv.txt"), part) orelse "";
    const differs = switch (measuredAgainst(recorded, measured)) {
        .same => return,
        .other_library => {
            std.debug.print("Git for Windows' iconv converts as tools/git-for-windows-iconv.txt's part {d} records, from another library: recorded from {s} ({s}), this job's git is {s} ({s})\n", .{ part + 1, lineOf(recorded, 2), lineOf(recorded, 3), lineOf(measured, 2), lineOf(measured, 3) });
            return;
        },
        .differs => |at| at,
    };
    std.debug.print("Git for Windows' iconv converts otherwise than tools/git-for-windows-iconv.txt's part {d} records, at its line {d}: recorded \"{s}\", measured \"{s}\"; recorded from {s} ({s}), this job's git is {s} ({s})\n", .{ part + 1, differs.line, differs.recorded, differs.measured, lineOf(recorded, 2), lineOf(recorded, 3), lineOf(measured, 2), lineOf(measured, 3) });
    // preflight uploads its timings' directory from every job, and folds only its .ndjson files.
    const kept = try std.Io.Dir.path.join(a, &.{ testgit.checkout(), ".zig-cache", "preflight-timings" });
    Io.Dir.cwd().createDirPath(io, kept) catch {};
    const name = try a.print("git-for-windows-iconv.part{d}.record", .{part + 1});
    Io.Dir.cwd().writeFile(io, .{ .sub_path = try a.print("{s}/{s}", .{ kept, name }), .data = measured }) catch |err| {
        std.debug.print("the part measured was not kept in {s}: {t}\n", .{ kept, err });
    };
    if (builtin.target.cpu.arch == .x86_64) {
        std.debug.print("The part measured, also {s} in this job's timings artifact: tools/git-for-windows-iconv.txt is the parts 1 to 6 in order; with this one in its place, write the tables again (bay dev encodings).\n", .{name});
    } else {
        std.debug.print("The part measured, also {s} in this job's timings artifact: Git for Windows' {t} build converts otherwise than the x86_64 build the record was measured from, and relic's tables are one set for both.\n", .{ name, builtin.target.cpu.arch });
    }
    std.debug.print("----- {s} -----\n{s}----- end -----\n", .{ name, measured });
    return error.GitForWindowsIconvNotAsRecorded;
}

/// How a part measured holds to the part recorded (each one of
/// `iconv_record.partOf`'s): what a record holds is its `format` line and its
/// conversions, every line past its third; its `source` and `library` lines
/// say what it was measured from.
const Held = union(enum) {
    same,
    /// The conversions the same, from what another `source` or `library` names.
    other_library,
    /// Where the format or a conversion first differs: the part's line,
    /// counted from 1, and that line in each ("(its end)" past one's last).
    differs: struct { line: usize, recorded: []const u8, measured: []const u8 },
};

fn measuredAgainst(recorded: []const u8, measured: []const u8) Held {
    if (std.mem.eql(u8, recorded, measured)) return .same;
    if (!std.mem.eql(u8, lineOf(recorded, 1), lineOf(measured, 1))) return .{ .differs = .{ .line = 1, .recorded = lineOf(recorded, 1), .measured = lineOf(measured, 1) } };
    var theirs = std.mem.splitScalar(u8, withoutLastNewline(iconv_record.conversionsOf(recorded)), '\n');
    var ours = std.mem.splitScalar(u8, withoutLastNewline(iconv_record.conversionsOf(measured)), '\n');
    var line: usize = 4;
    while (true) : (line += 1) {
        const x = theirs.next();
        const y = ours.next();
        if (x == null and y == null) return .other_library;
        if (x == null or y == null or !std.mem.eql(u8, x.?, y.?)) return .{ .differs = .{ .line = line, .recorded = x orelse "(its end)", .measured = y orelse "(its end)" } };
    }
}

/// `part`'s lines without the newline that ends its last, which would split
/// into one more, empty, line.
fn withoutLastNewline(part: []const u8) []const u8 {
    return if (std.mem.endsWith(u8, part, "\n")) part[0 .. part.len - 1] else part;
}

/// Line `n` of `part`, counted from 1, without its newline; "" past its last.
fn lineOf(part: []const u8, n: usize) []const u8 {
    var lines = std.mem.splitScalar(u8, part, '\n');
    for (1..n) |_| _ = lines.next() orelse return "";
    return lines.next() orelse "";
}

test "a Git for Windows whose dll is another and converts the same holds to the record, and one that converts otherwise is found at its line" {
    const recorded =
        \\format 1
        \\source PortableGit-2.56.0-64-bit.7z.exe eceb5e06
        \\library ucrt64/bin/libiconv-2.dll 94ec68fb
        \\table 0 gb18030 wide
        \\r 1 0 7f 0
        \\end
        \\label GB18030 0
        \\
    ;
    const other_release =
        \\format 1
        \\source git-2.56.1.windows.2 -
        \\library ucrt64/bin/libiconv-2.dll 9824e9f7
        \\table 0 gb18030 wide
        \\r 1 0 7f 0
        \\end
        \\label GB18030 0
        \\
    ;
    try expect.equal(Held.same, measuredAgainst(recorded, recorded));
    try expect.equal(Held.other_library, measuredAgainst(recorded, other_release));
    const converts_otherwise = try std.mem.replaceOwned(u8, testing.allocator, other_release, "r 1 0 7f 0", "r 1 0 7e 0");
    defer testing.allocator.free(converts_otherwise);
    const at = measuredAgainst(recorded, converts_otherwise).differs;
    try expect.equal(5, at.line);
    try expect.equalSlices(u8, "r 1 0 7f 0", at.recorded);
    try expect.equalSlices(u8, "r 1 0 7e 0", at.measured);
    const shorter = other_release[0 .. other_release.len - "label GB18030 0\n".len];
    try expect.equal(7, measuredAgainst(recorded, shorter).differs.line);
    try expect.equalSlices(u8, "(its end)", measuredAgainst(recorded, shorter).differs.measured);
    try expect.equal(1, measuredAgainst(recorded, "format 2\n").differs.line);
    try expect.equalSlices(u8, "source git-2.56.1.windows.2 -", lineOf(other_release, 2));
}

/// Where a Git for Windows tree keeps the iconv its git converts through,
/// from that git's exec path, `<tree>/<prefix>/libexec/git-core`: the tree,
/// and the `libiconv-2.dll` in its prefix's `bin`, beside the git.exe there,
/// as a path within the tree. The prefix is the git's own, not a name
/// assumed: `ucrt64` or `mingw64`, whichever the build has.
fn heldIconv(a: std.mem.Allocator, exec_path: []const u8) !struct { tree: []const u8, dll: []const u8 } {
    const path = std.Io.Dir.path;
    const libexec = path.dirname(exec_path) orelse return error.NotAGitExecPath;
    const prefix = path.dirname(libexec) orelse return error.NotAGitExecPath;
    if (!std.mem.eql(u8, path.basename(exec_path), "git-core") or !std.mem.eql(u8, path.basename(libexec), "libexec")) return error.NotAGitExecPath;
    return .{
        .tree = path.dirname(prefix) orelse return error.NotAGitExecPath,
        .dll = try a.print("{s}/bin/libiconv-2.dll", .{path.basename(prefix)}),
    };
}

test "the held git's iconv is the libiconv-2.dll in its own prefix's bin, whichever the tree has" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ucrt = try heldIconv(a, "D:/a/_temp/preflight-git/Git-2.56.1-x86_64/ucrt64/libexec/git-core");
    try testing.expectEqualStrings("D:/a/_temp/preflight-git/Git-2.56.1-x86_64", ucrt.tree);
    try testing.expectEqualStrings("ucrt64/bin/libiconv-2.dll", ucrt.dll);
    const mingw = try heldIconv(a, "C:/Program Files/Git/mingw64/libexec/git-core");
    try testing.expectEqualStrings("C:/Program Files/Git", mingw.tree);
    try testing.expectEqualStrings("mingw64/bin/libiconv-2.dll", mingw.dll);
    try expect.failure(error.NotAGitExecPath, heldIconv(a, "/usr/lib/git"));
    try expect.failure(error.NotAGitExecPath, heldIconv(a, "D:/Git/ucrt64/bin"));
}

/// The iconv the host's git converts through: Apple's on macOS, Git for
/// Windows' own on Windows (its record, tools/git-for-windows-iconv.txt),
/// and on Linux the C library's that git links (`gitLibc`): glibc's, or
/// musl's (Alpine's git, and the held git for a musl target). FreeBSD's
/// (citrus), named for the character it writes in place of one an encoding
/// lacks (`substituteOn`), and any other host's are none relic's meaning was
/// measured against, so every disputed sequence is the standard's alone
/// there. It is the git's, not the test
/// program's: the x86_64 musl job compares with the held glibc git, and was
/// held to musl's readings there (tis-620, relic's release run 47158037236).
fn host() !Host {
    const known = judge.load(.acquire);
    if (known != unjudged) return @fromBackingInt(@intCast(known));
    const found: Host = switch (builtin.target.os.tag) {
        .linux => try gitLibc(testing.allocator, testing.io),
        else => hostOf(builtin.target.os.tag, builtin.target.abi),
    };
    judge.store(@backingInt(found), .release);
    return found;
}

const unjudged = std.math.maxInt(u8);
var judge: std.atomic.Value(u8) = .init(unjudged);

/// The C library the tests' git links, read from its program (`git
/// --exec-path`'s `git`): musl's where its interpreter is musl's loader or
/// it has none (the held git for a musl target is static), glibc's where it
/// is glibc's.
fn gitLibc(gpa: std.mem.Allocator, io: Io) !Host {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try testgit.programEnviron(a);
    const said = try testgit.run(a, io, .{ .argv = &.{ testgit.program(), "--exec-path" }, .environ_map = &env });
    if (said.term != .exited or said.term.exited != 0) return error.GitFailed;
    const git = try std.Io.Dir.path.join(a, &.{ std.mem.trimEnd(u8, said.stdout, "\r\n"), "git" });
    var buffer: [64 * 1024]u8 = undefined;
    return libcOf(try Io.Dir.cwd().readFile(io, git, &buffer));
}

/// The C library an ELF program's start (`bytes`, its headers among them) names by its
/// interpreter: musl's loader, glibc's, or none (a static program, as the held git for a
/// musl target is); `.other` for any other interpreter or what is no ELF.
fn libcOf(bytes: []const u8) Host {
    var r: Io.Reader = .fixed(bytes);
    const header = std.elf.Header.read(&r) catch return .other;
    var headers = header.iterateProgramHeadersBuffer(bytes);
    while (headers.next() catch return .other) |ph| {
        if (ph.type != .INTERP) continue;
        if (ph.offset > bytes.len or ph.filesz > bytes.len - ph.offset) return .other;
        const interpreter = bytes[@intCast(ph.offset)..][0..@intCast(ph.filesz)];
        if (std.mem.find(u8, interpreter, "ld-musl-") != null) return .musl;
        if (std.mem.find(u8, interpreter, "ld-linux") != null) return .glibc;
        return .other;
    }
    return .musl;
}

const Host = enum { apple, glibc, musl, freebsd, windows, other };

fn hostOf(os: std.Target.Os.Tag, abi: std.Target.Abi) Host {
    return switch (os) {
        .macos => .apple,
        .linux => if (abi.isGnu()) .glibc else if (abi.isMusl()) .musl else .other,
        .windows => .windows,
        .freebsd => .freebsd,
        else => .other,
    };
}

test "the C library a git links is read from its program's interpreter: musl's loader or none is musl's, glibc's is glibc's" {
    var buffer: [256]u8 = undefined;
    try expect.equal(Host.musl, libcOf(elfWith(&buffer, "/lib/ld-musl-riscv64.so.1\x00")));
    try expect.equal(Host.glibc, libcOf(elfWith(&buffer, "/lib64/ld-linux-x86-64.so.2\x00")));
    try expect.equal(Host.glibc, libcOf(elfWith(&buffer, "/lib/ld-linux-aarch64.so.1\x00")));
    try expect.equal(Host.musl, libcOf(elfWith(&buffer, null)));
    try expect.equal(Host.other, libcOf(elfWith(&buffer, "/libexec/ld-elf.so.1\x00")));
    try expect.equal(Host.other, libcOf("#!/bin/sh\nexec git \"$@\"\n"));
}

/// An x86_64 ELF program's start with one program header: its interpreter, or a load
/// segment where `interpreter` is null.
fn elfWith(buffer: *[256]u8, interpreter: ?[]const u8) []const u8 {
    @memset(buffer, 0);
    buffer[0..7].* = "\x7fELF\x02\x01\x01".*;
    std.mem.writeInt(u16, buffer[16..18], @backingInt(std.elf.ET.EXEC), .little);
    std.mem.writeInt(u16, buffer[18..20], @backingInt(std.elf.EM.X86_64), .little);
    std.mem.writeInt(u32, buffer[20..24], 1, .little);
    std.mem.writeInt(u64, buffer[32..40], 64, .little);
    std.mem.writeInt(u16, buffer[52..54], 64, .little);
    std.mem.writeInt(u16, buffer[54..56], 56, .little);
    std.mem.writeInt(u16, buffer[56..58], 1, .little);
    std.mem.writeInt(u16, buffer[58..60], 64, .little);
    const path = interpreter orelse "";
    const ph = buffer[64..120];
    std.mem.writeInt(u32, ph[0..4], @backingInt(if (interpreter != null) std.elf.PT.INTERP else std.elf.PT.LOAD), .little);
    std.mem.writeInt(u64, ph[8..16], 120, .little);
    std.mem.writeInt(u64, ph[32..40], path.len, .little);
    @memcpy(buffer[120..][0..path.len], path);
    return buffer[0 .. 120 + path.len];
}

/// A sequence FreeBSD's iconv alone reads otherwise than relic, where the
/// three iconvs of relic's meaning read it as relic does, which its git
/// showed (nightly 50444325654). Every Big5 of FreeBSD's (Big5-ETen for
/// big5, cn-big5 and csbig5, and Big5-HKSCS, each over its csmapper's
/// `Big5:1984`) reads 0xA2CD as U+3039 and 0xC255 as U+5F5E, where the three
/// read U+5344 and U+5F5D. It writes those two to the same bytes, as relic
/// does (UCS/Big5:1984's fallbacks), so only the reads differ.
///
/// Big5-HKSCS FreeBSD reads otherwise throughout (nightly 50457591628, some
/// 1850 of its characters), so none of its reads is asked of the host's git:
/// its csmapper's HKSCS%UCS@SIP.src keeps 16-bit units, so a character past
/// the Basic Multilingual Plane is read with its plane dropped (0x8745 as
/// U+7267 for U+27267); with it, reads in the Private Use Area where the
/// standard has assigned characters (0xF2A0 on), and Kangxi radicals and
/// compatibility forms for the ideographs and marks the standard reads.
fn freebsdReadsOtherwise(l: *const legacy.Legacy, seq: []const u8) bool {
    if (l == &legacy_tables.big5hkscs) return true;
    if (l != &legacy_tables.big5 and l != &legacy_tables.big5_csbig5) return false;
    return std.mem.eql(u8, seq, "\xa2\xcd") or std.mem.eql(u8, seq, "\xc2\x55");
}

/// An encoding FreeBSD's iconv writes otherwise than relic throughout, where
/// the three iconvs of relic's meaning write as relic does: none of its
/// characters is asked of the host's git, and its reads still are. FreeBSD's
/// GBK (esdb GB/GBK.src: GBK2K over the charsets GB2312:GBK, then GBK) writes
/// U+2015 through UCS%GB2312's fallback to U+2014's A1AA and the euro sign as
/// GB2312EXT's A2E3 (nightly 50457591628, where the standard writes A844 and
/// 80), and every character UCS%GBKEXT maps through the EUC G1 charset first,
/// whose index takes 0x8080 (citrus_gbk2k.c): U+2E81 as FED0, not FE50.
///
/// Big5-HKSCS FreeBSD's git does not write as relic either (nightly
/// 50581010160, the writes its reads had hidden): asked the 3236 characters
/// the three iconvs write alike, it gave the message back as it was, in
/// UTF-8, where its iconv did not convert it. Each of them is in one of the
/// five tables its csmapper writes Big5-HKSCS through (BIG5/mapper.dir:
/// UCS/Big5-HKSCS, mapper_parallel over UCS/Big5:1984, UCS/ETen,
/// UCS/Big5EXT:2003, UCS/HKSCS and UCS/Big5UDA), and UCS/HKSCS's half past
/// the Basic Multilingual Plane (UCS@SIP%HKSCS.src) keys 16-bit units, as
/// its reads do (`freebsdReadsOtherwise`).
fn freebsdWritesOtherwise(l: *const legacy.Legacy) bool {
    return l == &legacy_tables.gbk_gbk or l == &legacy_tables.big5hkscs;
}

fn disputesOf(l: *const legacy.Legacy) legacy_disputes.Disputes {
    for (legacy_disputes.all) |entry| if (entry[0] == l) return entry[1];
    return .{};
}

/// How the host's iconv reads or writes the key: as relic does, otherwise
/// where the three iconvs of relic's meaning differ and relic is the
/// standard's, or (musl's, which takes no part in the meaning) otherwise
/// where they agree and relic is their common reading.
const Verdict = enum { agrees, standard, meaning };

fn hostDisputes(ranges: []const legacy_disputes.Range, len: usize, key: u32) !Verdict {
    return verdictOn(try host(), ranges, len, key);
}

fn verdictOn(on: Host, ranges: []const legacy_disputes.Range, len: usize, key: u32) Verdict {
    for (ranges) |r| if (r.len == len and key >= r.first and key <= r.last) {
        const three = r.apple or r.glibc or r.windows;
        const differs = switch (on) {
            .apple => r.apple,
            .glibc => r.glibc,
            .musl => r.musl,
            .windows => r.windows,
            // A BSD's iconv, FreeBSD's among them, unmeasured, is taken to
            // differ wherever the three do, and to agree where only musl's
            // differs.
            .freebsd, .other => three,
        };
        if (!differs) return .agrees;
        return if (three) .standard else .meaning;
    };
    return .agrees;
}

test "a host's git is the judge where its iconv agrees with relic's meaning, the standard where the three iconvs of the meaning differ, and the meaning where only musl's differs" {
    const ranges = [_]legacy_disputes.Range{
        .{ .len = 1, .first = 0x80, .last = 0x8f, .apple = false, .glibc = false, .musl = true, .windows = false },
        .{ .len = 1, .first = 0x90, .last = 0x90, .apple = true, .glibc = false, .musl = true, .windows = false },
        .{ .len = 1, .first = 0x91, .last = 0x91, .apple = false, .glibc = true, .musl = false, .windows = false },
    };
    try expect.equal(Verdict.meaning, verdictOn(.musl, &ranges, 1, 0x80));
    try expect.equal(Verdict.meaning, verdictOn(.musl, &ranges, 1, 0x8f));
    for ([_]Host{ .apple, .glibc, .freebsd, .windows, .other }) |on| try expect.equal(Verdict.agrees, verdictOn(on, &ranges, 1, 0x85));
    try expect.equal(Verdict.standard, verdictOn(.musl, &ranges, 1, 0x90));
    try expect.equal(Verdict.standard, verdictOn(.apple, &ranges, 1, 0x90));
    try expect.equal(Verdict.standard, verdictOn(.other, &ranges, 1, 0x90));
    try expect.equal(Verdict.standard, verdictOn(.freebsd, &ranges, 1, 0x90));
    try expect.equal(Verdict.agrees, verdictOn(.glibc, &ranges, 1, 0x90));
    try expect.equal(Verdict.agrees, verdictOn(.musl, &ranges, 1, 0x91));
    try expect.equal(Verdict.standard, verdictOn(.glibc, &ranges, 1, 0x91));
    // Another length, or a key past every range, is no range's.
    try expect.equal(Verdict.agrees, verdictOn(.musl, &ranges, 2, 0x80));
    try expect.equal(Verdict.agrees, verdictOn(.musl, &ranges, 1, 0x92));

    try expect.equal(Host.musl, hostOf(.linux, .musl));
    try expect.equal(Host.musl, hostOf(.linux, .musleabihf));
    try expect.equal(Host.glibc, hostOf(.linux, .gnu));
    try expect.equal(Host.apple, hostOf(.macos, .none));
    try expect.equal(Host.windows, hostOf(.windows, .gnu));
    try expect.equal(Host.freebsd, hostOf(.freebsd, .none));
    // FreeBSD's own Big5 reads, in each Big5-ETen table, and no other
    // sequence; Big5-HKSCS's every one; GBK's and Big5-HKSCS's every
    // write, and no other encoding's.
    for ([_]*const legacy.Legacy{ &legacy_tables.big5, &legacy_tables.big5_csbig5 }) |big5| {
        try testing.expect(freebsdReadsOtherwise(big5, "\xa2\xcd"));
        try testing.expect(freebsdReadsOtherwise(big5, "\xc2\x55"));
        try testing.expect(!freebsdReadsOtherwise(big5, "\xa2\xcc"));
        try testing.expect(!freebsdReadsOtherwise(big5, "\xa4\x40"));
    }
    try testing.expect(freebsdReadsOtherwise(&legacy_tables.big5hkscs, "\xa2\xcd"));
    try testing.expect(freebsdReadsOtherwise(&legacy_tables.big5hkscs, "\x87\x45"));
    try testing.expect(!freebsdReadsOtherwise(&legacy_tables.euc_kr, "\xa2\xcd"));
    try testing.expect(!freebsdReadsOtherwise(&legacy_tables.gbk_gbk, "\xa1\xaa"));
    try testing.expect(freebsdWritesOtherwise(&legacy_tables.gbk_gbk));
    try testing.expect(freebsdWritesOtherwise(&legacy_tables.big5hkscs));
    try testing.expect(!freebsdWritesOtherwise(&legacy_tables.big5));
    try testing.expect(!freebsdWritesOtherwise(&legacy_tables.gb18030));
    try expect.equal(Host.other, hostOf(.openbsd, .none));

    // The record names musl's own: musl's iconv takes no "866", the name
    // relic's IBM866 is first listed under, so a musl git keeps every byte
    // in it where the three convert, and relic is held to the three.
    const ibm866 = disputesOf(&legacy_tables.ibm866);
    try expect.equal(Verdict.meaning, verdictOn(.musl, ibm866.reads, 1, 0x80));
    try expect.equal(Verdict.agrees, verdictOn(.apple, ibm866.reads, 1, 0x80));
    try expect.equal(Verdict.meaning, verdictOn(.musl, ibm866.writes, 0, 0x410));

    // musl's iconv writes a euro Latin-1 lacks as `*`, FreeBSD's as `?`, where
    // the three refuse it and git keeps the text, as relic does.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("price *", try substitutedOn(a, .musl, "ISO-8859-1", "price \xe2\x82\xac"));
    try testing.expectEqualStrings("?", try substitutedOn(a, .freebsd, "latin1", "\xe2\x82\xac"));
    for ([_]Host{ .apple, .glibc, .windows, .other }) |on| try testing.expectEqualStrings("\xe2\x82\xac", try substitutedOn(a, on, "ISO-8859-1", "\xe2\x82\xac"));
    try testing.expectEqualStrings("\xe2\x82\xac", try substitutedOn(a, .musl, "ISO-8859-15", "\xe2\x82\xac"));
    try testing.expectEqualStrings("\xe2\x82\xac", try substitutedOn(a, .freebsd, null, "\xe2\x82\xac"));
    // FreeBSD's by the encoding's database: nothing in a CP page, GETA in
    // Shift_JIS, and none for a name it does not know.
    try testing.expectEqualStrings("", (try substituteOn(.freebsd, "866")).?);
    try testing.expectEqualStrings("\x81\xac", (try substituteOn(.freebsd, "csShiftJIS")).?);
    try testing.expectEqualStrings("?", (try substituteOn(.freebsd, "koi8-u")).?);
    try testing.expectEqualStrings("\xa2\xae", (try substituteOn(.freebsd, "cseucpkdfmtjapanese")).?);
    // A name FreeBSD's iconv does not know: its git keeps the text and is no
    // judge; relic is held to the name's meaning. Elsewhere the host judges.
    try testing.expect(try substituteOn(.freebsd, "iso88591") == null);
    try testing.expect(try judgedByMeaning(.freebsd, "iso88591"));
    try testing.expect(try judgedByMeaning(.freebsd, "chinese"));
    try testing.expect(!try judgedByMeaning(.freebsd, "866"));
    for ([_]Host{ .apple, .glibc, .musl, .windows, .other }) |on| try testing.expect(!try judgedByMeaning(on, "iso88591"));
    try testing.expectEqualStrings("*", (try substituteOn(.musl, "cp1252")).?);
    try testing.expect(try substituteOn(.glibc, "cp1252") == null);
}

/// For a sequence the host's iconv reads otherwise than relic: that relic
/// reads it as the standard does, and true; false for any other.
fn heldToStandardRead(l: *const legacy.Legacy, seq: []const u8, cps: []const u21) !bool {
    // FreeBSD's alone (`freebsdReadsOtherwise`): relic reads it as the three
    // iconvs of its meaning do, and the host's git is not asked.
    if ((try host()) == .freebsd and freebsdReadsOtherwise(l, seq)) return true;
    switch (try hostDisputes(disputesOf(l).reads, seq.len, std.mem.readVarInt(u32, seq, .big))) {
        .agrees => return false,
        // musl's alone: relic reads it as the three iconvs of its meaning do,
        // which the tables are, and the host's git is not asked.
        .meaning => return true,
        .standard => {},
    }
    const standard: legacy.Legacy = .{ .encoding = l.encoding };
    var i: usize = 0;
    var want: [2]u21 = undefined;
    const n = legacy.decodeAt(&standard, seq, &i, &want) orelse return error.TestUnexpectedResult;
    expect.equalSlices(u21, want[0..n], cps) catch |err| {
        std.debug.print("{x} in {s}: relic reads it otherwise than the standard\n", .{ seq, @tagName(l.encoding) });
        return err;
    };
    return true;
}

/// For a character the host's iconv writes otherwise than relic: that relic
/// writes the standard's bytes, and true; false for any other.
fn heldToStandardWrite(l: *const legacy.Legacy, cp: u21, bytes: []const u8) !bool {
    // FreeBSD's alone (`freebsdWritesOtherwise`): relic writes it as the
    // three iconvs of its meaning do, and the host's git is not asked.
    if ((try host()) == .freebsd and freebsdWritesOtherwise(l)) return true;
    switch (try hostDisputes(disputesOf(l).writes, 0, cp)) {
        .agrees => return false,
        .meaning => return true,
        .standard => {},
    }
    const standard: legacy.Legacy = .{ .encoding = l.encoding };
    var i: usize = 0;
    var want: [4]u8 = undefined;
    const n = legacy.encodeAt(&standard, &.{cp}, &i, &want) orelse return error.TestUnexpectedResult;
    expect.equalSlices(u8, want[0..n], bytes) catch |err| {
        std.debug.print("U+{X:0>4} in {s}: relic writes it otherwise than the standard\n", .{ cp, @tagName(l.encoding) });
        return err;
    };
    return true;
}

/// Text built a piece at a time, each after a space, sixteen to a line.
const Writing = struct {
    list: std.ArrayList(u8) = .empty,
    count: usize = 0,

    fn add(w: *Writing, a: std.mem.Allocator, piece: []const u8) !void {
        try w.list.append(a, if (w.count % 16 == 15) '\n' else ' ');
        try w.list.appendSlice(a, piece);
        w.count += 1;
    }
};

/// Whether relic reads `seq` as one sequence; if so it and its characters
/// are added.
fn readOne(a: std.mem.Allocator, l: *const legacy.Legacy, seq: []const u8, bytes: *Writing, chars: *Writing) !bool {
    var i: usize = 0;
    var cps: [2]u21 = undefined;
    const n = legacy.decodeAt(l, seq, &i, &cps) orelse return false;
    if (i != seq.len) return false;
    // ASCII read as itself is the commit's own text.
    if (seq.len == 1 and seq[0] < 0x80 and n == 1 and cps[0] == seq[0]) return true;
    // Where the host's iconv reads it otherwise, relic reads it as the
    // standard does, and the host's git is not asked.
    if (try heldToStandardRead(l, seq, cps[0..n])) return true;
    var utf8: [8]u8 = undefined;
    var len: usize = 0;
    for (cps[0..n]) |cp| len += try std.unicode.utf8Encode(cp, utf8[len..]);
    try bytes.add(a, seq);
    try chars.add(a, utf8[0..len]);
    return true;
}

test "a picked commit and a new one are in i18n.commitEncoding, as git's are" {
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_]?[]const u8{ null, "ISO-8859-1" }) |e| {
        var pair: history.Pair = undefined;
        try history.Pair.init(gpa, io, &pair, .files, encodedHistory);
        defer pair.deinit();
        if (e) |name| for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.setConfig(io, "i18n.commitEncoding", name);
        try pair.git.exec(io, &.{ "cherry-pick", "main..topic" });
        {
            var repo = try pair.open(io);
            defer repo.deinit(io);
            const listing = try pair.ours.run(io, &.{ "rev-list", "--reverse", "main..topic" });
            defer gpa.free(listing);
            var commits: std.ArrayList(hash.Oid) = .empty;
            defer commits.deinit(gpa);
            var lines = std.mem.tokenizeScalar(u8, listing, '\n');
            while (lines.next()) |hex| try commits.append(gpa, try hash.Oid.parse(.sha1, hex));
            var outcome = try sequencer.pick(gpa, io, &repo, commits.items, .{ .who = history.who, .grants = .none });
            defer outcome.deinit();
        }
        // The commit holding the euro, which Latin-1 lacks: a git whose iconv
        // substitutes (`substituteOn`) picks it with the substitute in its
        // place, where the other three keep it in UTF-8, as relic does. The
        // picks then differ by that byte, and so does every hash from it on:
        // there their messages are compared, as the host's git writes relic's.
        const substitutes = if (e) |name| try substituteOn(try host(), name) != null else false;
        const format = if (substitutes) "--format=%B" else "--format=%H%n%B";
        const theirs = try pair.git.run(io, &.{ "log", format, "main" });
        defer gpa.free(theirs);
        const ours = try pair.ours.run(io, &.{ "log", format, "main" });
        defer gpa.free(ours);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        testing.expectEqualStrings(theirs, try asHostWrites(arena.allocator(), e, ours)) catch |err| {
            std.debug.print("cherry-pick under i18n.commitEncoding={?s}\n", .{e});
            return err;
        };

        // a commit written new: git commit-tree, the message from stdin
        const text_in = "new caf\xe9\n";
        const theirs_new = try pair.git.runInput(io, &.{ "commit-tree", "4b825dc642cb6eb9a060e54bf8d69288fbee4904" }, text_in);
        defer gpa.free(theirs_new);
        var repo = try pair.open(io);
        defer repo.deinit(io);
        const made = try repo.writeCommit(io, .{ .tree = try hash.Oid.parse(.sha1, "4b825dc642cb6eb9a060e54bf8d69288fbee4904"), .author = history.who, .committer = history.who, .message = text_in }, .{});
        var hex: [hash.max_hex_len]u8 = undefined;
        testing.expectEqualStrings(std.mem.trimEnd(u8, theirs_new, "\n"), made.hex(&hex)) catch |err| {
            const git_bytes = try pair.git.run(io, &.{ "cat-file", "commit", std.mem.trimEnd(u8, theirs_new, "\n") });
            defer gpa.free(git_bytes);
            const our_bytes = try pair.ours.run(io, &.{ "cat-file", "commit", made.hex(&hex) });
            defer gpa.free(our_bytes);
            std.debug.print("commit-tree under i18n.commitEncoding={?s}\ngit:\n{s}relic:\n{s}", .{ e, git_bytes, our_bytes });
            return err;
        };
    }
}

test "core.checkRoundtripEncoding converts a stored file back and refuses one that is not the same, as git's check_roundtrip does" {
    const gpa = testing.allocator;
    const io = testing.io;
    const le_bom = try encoded(gpa, .utf16, .little);
    defer gpa.free(le_bom);
    const be_bom = try encoded(gpa, .utf16, .big);
    defer gpa.free(be_bom);
    const le = try encoded(gpa, .utf16le, .order);
    defer gpa.free(le);
    // `linux`: whether a Linux git stores it, which writes UTF-16 with a mark,
    // little-endian: relic's meaning on any Linux. On musl's, whose iconv writes
    // it big-endian with no mark, git's round trip refuses every UTF-16 file,
    // and relic is held to its meaning instead.
    const Case = struct { list: ?[]const u8, file: [2][]const u8, linux: bool };
    const cases = [_]Case{
        .{ .list = null, .file = .{ "little.u16", le_bom }, .linux = true },
        .{ .list = "UTF-16", .file = .{ "little.u16", le_bom }, .linux = true },
        .{ .list = "UTF-16", .file = .{ "big.u16", be_bom }, .linux = false },
        .{ .list = "utf-32, utf-16", .file = .{ "little.u16", le_bom }, .linux = true },
        .{ .list = "UTF-32,UTF-16", .file = .{ "big.u16", be_bom }, .linux = false },
        // only the first occurrence counts, and this one is UTF-16LE's
        .{ .list = "UTF-16LE UTF-16", .file = .{ "little.u16", le_bom }, .linux = true },
        .{ .list = "UTF-16LE", .file = .{ "a.u16le", le }, .linux = true },
        .{ .list = "UTF-16", .file = .{ "a.u16le", le }, .linux = true },
    };
    for (cases) |case| {
        var twin = try ft.Twin.init(gpa, io, &.{}, &.{ .{ ".gitattributes", attributes }, case.file });
        defer twin.deinit();
        if (case.list) |list| {
            try twin.theirs.setConfig(io, "core.checkRoundtripEncoding", list);
            try twin.ours.setConfig(io, "core.checkRoundtripEncoding", list);
        }
        twin.theirs.report_failures = false;
        const theirs_ok = if (twin.theirs.run(io, &.{ "add", "-A" })) |out| blk: {
            gpa.free(out);
            break :blk true;
        } else |err| switch (err) {
            error.GitFailed => false,
            else => |e| return e,
        };
        const ours_tree: ?hash.Oid = ft.relicAdd(gpa, io, twin.ours.dir, .{}) catch |err| switch (err) {
            error.WorkingTreeEncodingRoundtrip => null,
            else => |e| return e,
        };
        if (builtin.target.os.tag == .linux) try expect.equal(case.linux, ours_tree != null);
        if ((try host()) == .musl and theirs_ok != case.linux) continue;
        expect.equal(theirs_ok, ours_tree != null) catch |err| {
            std.debug.print("{?s} with {s}: git {s} it\n", .{ case.list, case.file[0], if (theirs_ok) "stored" else "refused" });
            return err;
        };
        if (ours_tree) |tree| try testing.expect(tree.eql(try ft.treeOf(gpa, io, &twin.theirs)));
    }
}

test "attr.tree's attributes write a checkout in place of the checked-out tree's own, as git's do" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twin = try ft.Twin.init(gpa, io, &.{}, &.{ .{ ".gitattributes", "*.txt -text\n" }, .{ "a.txt", "a\nb\n" } });
    defer twin.deinit();
    for ([_]*testgit.Repo{ &twin.theirs, &twin.ours }) |repo| {
        try repo.exec(io, &.{ "add", "-A" });
        try repo.exec(io, &.{ "commit", "-qm", "plain" });
        try repo.exec(io, &.{ "tag", "plain" });
        try repo.writeFile(io, ".gitattributes", "*.txt text eol=crlf\n");
        // a directory `attr.tree` has no attributes file in
        try repo.writeFile(io, "sub/.gitattributes", "*.txt text eol=crlf\n");
        try repo.writeFile(io, "sub/c.txt", "c\nd\n");
        try repo.exec(io, &.{ "add", "-A" });
        try repo.exec(io, &.{ "commit", "-qm", "crlf" });
        try repo.setConfig(io, "attr.tree", "plain");
    }
    const tree = try ft.treeOf(gpa, io, &twin.ours);
    try ft.emptyWorktree(io, twin.theirs.dir);
    try twin.theirs.exec(io, &.{ "checkout", "--", "." });
    try ft.emptyWorktree(io, twin.ours.dir);
    _ = try ft.relicCheckout(gpa, io, twin.ours.dir, tree, .{});
    try ft.expectSameFile(gpa, io, &twin.ours, &twin.theirs, "a.txt");
    try ft.expectSameFile(gpa, io, &twin.ours, &twin.theirs, "sub/c.txt");
    const written = try twin.theirs.dir.readFileAlloc(io, "a.txt", gpa, .unlimited);
    defer gpa.free(written);
    // `attr.tree`'s `-text`, not the tree's `eol=crlf`
    try testing.expectEqualStrings("a\nb\n", written);
}
