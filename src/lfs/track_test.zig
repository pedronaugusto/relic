//! `track`, `untrack` and `list` against git-lfs: the same patterns given to
//! both, the same `.gitattributes` after.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const core = @import("relic_core");
const strand = @import("strand");
const repo_mod = core.repo;
const fs = core.fs.engine;
const lfstrack = @import("track.zig");
const testgit = @import("../testing/git.zig");
const testlfs = @import("../testing/lfs.zig");

const testing = std.testing;

/// Two repositories holding the same files: one relic's, one git-lfs's.
const Twin = struct {
    io: Io,
    ours: testgit.Repo,
    theirs: testgit.Repo,
    /// What git-lfs is told `core.autocrlf` is, on its command line, where the fixtures turn it off.
    autocrlf: []const u8 = "core.autocrlf=false",

    fn init(gpa: std.mem.Allocator, io: Io, files: []const [2][]const u8) !Twin {
        var ours = try testgit.Repo.init(gpa, io, &.{});
        errdefer ours.deinit();
        try testlfs.requireGitLfs(gpa, io, &ours.isolated.?);
        var theirs = try testgit.Repo.init(gpa, io, &.{});
        errdefer theirs.deinit();
        for ([_]*testgit.Repo{ &ours, &theirs }) |r| {
            for (files) |file| try r.writeFile(io, file[0], file[1]);
            try r.exec(io, &.{ "add", "-A" });
            try r.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "files" });
        }
        return .{ .io = io, .ours = ours, .theirs = theirs };
    }

    fn deinit(t: *Twin) void {
        t.ours.deinit();
        t.theirs.deinit();
    }

    fn lfs(t: *Twin, args: []const []const u8) ![]u8 {
        const gpa = t.ours.gpa;
        const whole = try std.mem.concat(gpa, []const u8, &.{ &.{ "-c", t.autocrlf, "lfs" }, args });
        defer gpa.free(whole);
        return testlfs.git(gpa, t.io, t.theirs.dir, &t.theirs.isolated.?, whole, true);
    }

    fn expectSame(t: *Twin, path: []const u8) !void {
        const gpa = t.ours.gpa;
        const theirs = (try t.theirs.readOptional(t.io, path)) orelse try gpa.dupe(u8, "");
        defer gpa.free(theirs);
        const ours = (try t.ours.readOptional(t.io, path)) orelse try gpa.dupe(u8, "");
        defer gpa.free(ours);
        try testing.expectEqualStrings(theirs, ours);
    }

    /// The same lines, each of ours ending in CRLF where `crlf` is true, else in LF, whatever
    /// git-lfs ended its own in.
    fn expectSameLines(t: *Twin, path: []const u8, crlf: bool) !void {
        const gpa = t.ours.gpa;
        const theirs = try t.theirs.readFile(t.io, path);
        defer gpa.free(theirs);
        const plain = try std.mem.replaceOwned(u8, gpa, theirs, "\r\n", "\n");
        defer gpa.free(plain);
        const wanted = try std.mem.replaceOwned(u8, gpa, plain, "\n", if (crlf) "\r\n" else "\n");
        defer gpa.free(wanted);
        const ours = try t.ours.readFile(t.io, path);
        defer gpa.free(ours);
        try testing.expectEqualStrings(wanted, ours);
    }
};

test "patterns are tracked and untracked as git-lfs writes them" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Step = struct { patterns: []const []const u8, flag: ?[]const u8 = null, lockable: lfstrack.Lockable = .unchanged, filenames: bool = false, untrack: bool = false };
    const steps = [_]Step{
        .{ .patterns = &.{"*.bin"} },
        .{ .patterns = &.{"*.bin"} },
        .{ .patterns = &.{"a b.dat"} },
        .{ .patterns = &.{"dir/*.x"} },
        .{ .patterns = &.{"/rooted"} },
        .{ .patterns = &.{"./x/y.z"} },
        .{ .patterns = &.{"#odd"} },
        .{ .patterns = &.{"*.psd"}, .flag = "--lockable", .lockable = .lockable },
        .{ .patterns = &.{"*.psd"} },
        .{ .patterns = &.{"*.psd"}, .flag = "--not-lockable", .lockable = .not_lockable },
        .{ .patterns = &.{"we[i]rd*.q"}, .flag = "--filename", .filenames = true },
        .{ .patterns = &.{"*.bin"}, .untrack = true },
        .{ .patterns = &.{ "nothing", "a b.dat" }, .untrack = true },
    };
    // An empty file, one with other lines, one whose lines end as Windows
    // ends them, one cut short; each with git asked to convert endings and not.
    for ([_][]const u8{ "", "# note\n*.txt text\n", "*.crlf filter=lfs diff=lfs merge=lfs -text\r\n*.txt text\r\n", "*.a text" }) |start| for ([_][]const u8{ "core.autocrlf=false", "core.autocrlf=true" }) |autocrlf| {
        errdefer std.debug.print("{s}, from \"{f}\"\n", .{ autocrlf, std.zig.fmtString(start) });
        var t: Twin = try .init(gpa, io, if (start.len == 0) &.{} else &.{.{ ".gitattributes", start }});
        defer t.deinit();
        t.autocrlf = autocrlf;
        try t.ours.exec(io, &.{ "config", "core.autocrlf", autocrlf["core.autocrlf=".len..] });
        var repo = try repo_mod.Repository.open(gpa, io, t.ours.dir, .{});
        defer repo.deinit(io);
        // A new line ends as git-lfs ends it: as the file's first line does, and where no line has
        // an ending, in CRLF where `core.autocrlf` is true and on Windows always.
        const windows = std.mem.endsWith(u8, autocrlf, "true") or builtin.target.os.tag == .windows;
        const crlf = if (std.mem.findScalar(u8, start, '\n')) |end| end != 0 and start[end - 1] == '\r' else windows;
        for (steps) |step| {
            var args: std.ArrayList([]const u8) = .empty;
            defer args.deinit(gpa);
            try args.append(gpa, if (step.untrack) "untrack" else "track");
            if (step.flag) |flag| try args.append(gpa, flag);
            try args.appendSlice(gpa, step.patterns);
            gpa.free(try t.lfs(args.items));
            if (step.untrack) {
                gpa.free(try lfstrack.untrack(gpa, io, &repo, step.patterns, ""));
            } else {
                var tracked = try lfstrack.track(gpa, io, &repo, step.patterns, .{ .lockable = step.lockable, .filenames = step.filenames, .environ = &t.ours.isolated.? });
                tracked.deinit();
            }
            // git-lfs writes every ending of the file anew: LF as it untracks, and as it tracks in a
            // file that tracks nothing yet, what it would end a new file's lines in. relic leaves
            // the lines it was not asked about as they stand.
            if (step.untrack or std.mem.startsWith(u8, start, "# note")) try t.expectSameLines(".gitattributes", crlf) else try t.expectSame(".gitattributes");
        }
    };
}

test "the patterns listed are the ones git-lfs lists" {
    const gpa = testing.allocator;
    const io = testing.io;
    var t: Twin = try .init(gpa, io, &.{
        .{ ".gitattributes", "[attr]big filter=lfs diff=lfs merge=lfs -text\n*.mac big\n*.bin filter=lfs -text\n*.off -filter\n*.psd filter=lfs lockable\n*.txt text\n" },
        .{ "sub/.gitattributes", "*.sub filter=lfs\n/top filter=lfs\n" },
        .{ "sub/deep/.gitattributes", "*.d filter=lfs\n" },
    });
    defer t.deinit();
    var repo = try repo_mod.Repository.open(gpa, io, t.ours.dir, .{});
    defer repo.deinit(io);
    const said = try t.lfs(&.{ "track", "--json" });
    defer gpa.free(said);
    const Said = struct { patterns: []const lfstrack.Entry };
    const theirs = try strand.json.parse(Said, gpa, said, .{});
    defer theirs.deinit();

    var ours = try lfstrack.list(gpa, io, &repo);
    defer ours.deinit();
    // Which file comes first is git-lfs's own order; within one it is the
    // file's.
    try testing.expectEqual(theirs.value.patterns.len, ours.entries.len);
    for (theirs.value.patterns) |want| {
        // git-lfs names the file as the system writes a path, relic as git does.
        const source = try gpa.dupe(u8, want.source);
        defer gpa.free(source);
        if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, source, '\\', '/');
        for (ours.entries) |have| {
            if (std.mem.eql(u8, want.pattern, have.pattern) and std.mem.eql(u8, source, have.source)) {
                try testing.expectEqual(want.tracked, have.tracked);
                try testing.expectEqual(want.lockable, have.lockable);
                break;
            }
        } else {
            std.debug.print("{s} ({s}) is not listed\n", .{ want.pattern, want.source });
            return error.TestUnexpectedResult;
        }
    }
}

test "what else a file says stays: blank lines, endings, other attributes" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try r.writeFile(io, ".gitattributes", "# note\r\n\n*.psd linguist-vendored text\n\n*.old filter=lfs diff=lfs merge=lfs -text eol=lf\r\n[attr]big filter=lfs\n*.mac big\n*.two filter=lfs\n*.two -filter\n");
    var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);

    var tracked = try lfstrack.track(gpa, io, &repo, &.{ "*.psd", "*.mac", "*.two" }, .{ .environ = &r.isolated.? });
    defer tracked.deinit();
    // The macro tracks its pattern already; the later of two lines did not.
    try testing.expectEqualSlices(bool, &.{ true, false, true }, tracked.written);
    const answers = try lfstrack.untrack(gpa, io, &repo, &.{ "*.old", "*.mac", "*.none" }, "");
    defer gpa.free(answers);
    try testing.expectEqualSlices(lfstrack.Untracked, &.{ .removed, .tracked_by_macro, .not_tracked }, answers);
    const now = try r.readFile(io, ".gitattributes");
    defer gpa.free(now);
    try testing.expectEqualStrings("# note\r\n\n*.psd linguist-vendored filter=lfs diff=lfs merge=lfs -text\r\n\n*.old eol=lf\r\n[attr]big filter=lfs\n*.mac big\n*.two filter=lfs\n*.two filter=lfs diff=lfs merge=lfs -text\r\n", now);
}

test "files a pattern reaches are read again, and lockable ones are read-only" {
    const gpa = testing.allocator;
    const io = testing.io;
    var t: Twin = try .init(gpa, io, &.{ .{ "a.psd", "content\n" }, .{ "sub/b.psd", "more\n" }, .{ "c.txt", "text\n" } });
    defer t.deinit();
    var repo = try repo_mod.Repository.open(gpa, io, t.ours.dir, .{});
    defer repo.deinit(io);
    gpa.free(try t.lfs(&.{ "track", "--lockable", "*.psd" }));
    {
        var tracked = try lfstrack.track(gpa, io, &repo, &.{"*.psd"}, .{ .lockable = .lockable, .environ = &t.ours.isolated.? });
        defer tracked.deinit();
        try testing.expectEqual(2, tracked.files);
    }
    try expectWritable(&t, &.{ .{ "a.psd", false }, .{ "sub/b.psd", false }, .{ "c.txt", true } });
    gpa.free(try t.lfs(&.{ "track", "--not-lockable", "*.psd" }));
    var tracked = try lfstrack.track(gpa, io, &repo, &.{"*.psd"}, .{ .lockable = .not_lockable, .environ = &t.ours.isolated.? });
    defer tracked.deinit();
    try expectWritable(&t, &.{ .{ "a.psd", true }, .{ "sub/b.psd", true }, .{ "c.txt", true } });
}

fn expectWritable(t: *Twin, files: []const struct { []const u8, bool }) !void {
    for (files) |file| for ([_]*testgit.Repo{ &t.ours, &t.theirs }) |r| {
        const found = (try fs.permissionsAt(t.io, r.dir, file[0])).?;
        try testing.expectEqual(!file[1], fs.isReadOnly(found.permissions));
    };
}

test "a pattern no line can carry and a file git would not read are refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    for ([_][]const u8{ "", "./", "a\nb filter=other", "a\tb" }) |pattern| {
        try testing.expectError(error.InvalidLfsPattern, lfstrack.track(gpa, io, &repo, &.{pattern}, .{ .environ = &r.isolated.? }));
    }
    for ([_][]const u8{ "..", "a/../..", "/abs", ".git", "a//b" }) |directory| {
        try testing.expectError(error.InvalidAttributesFile, lfstrack.track(gpa, io, &repo, &.{"*.x"}, .{ .directory = directory, .environ = &r.isolated.? }));
    }
    try r.writeFile(io, ".gitattributes/inside", "");
    try testing.expectError(error.InvalidAttributesFile, lfstrack.untrack(gpa, io, &repo, &.{"*.x"}, ""));
}
