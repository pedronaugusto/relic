//! `.gitignore`, in git's precedence order, on sweep's ignore stacks
//! (`sweep.ignore`, git's `dir.c`): the levels, their ranking and the
//! matching are sweep's; what a repository adds is where its files are, the
//! index's copy of one that a sparse checkout leaves out among them.
//!
//! Levels rank lowest first: `core.excludesFile` and then
//! `$GIT_COMMON_DIR/info/exclude` (group `file`), one level per directory's
//! `.gitignore` from the working tree's root down (group `directory`, a
//! deeper one winning), and a command line's patterns (`clean -e`, group
//! `command_line`). Within a level the last matching line wins.

const std = @import("std");
const builtin = @import("builtin");
const disk_names = @import("../fs.zig").disk_names;
const expect = @import("shakedown").expect;
const sweep = @import("sweep");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const attributes = @import("attributes.zig");
const Behind = attributes.Behind;
const Oid = @import("../hash/hash.zig").Oid;

/// A working tree's ignore rules: `sweep.ignore.Stack`.
pub const Stack = sweep.ignore.Stack;
/// Whether a path is excluded, and the line that decided.
pub const Match = sweep.ignore.Match;
/// Where a stack stands, for a walk to pop back to on its way out.
pub const Mark = sweep.ignore.Mark;
/// Reading or adding a level failed, the index's copy of a file among them.
pub const FileError = sweep.ignore.FileError || attributes.Error;
/// Everything this namespace's calls fail with.
pub const Error = FileError;
/// What a path is, for a pattern ending in `/`.
pub const Kind = sweep.Kind;

/// How a working tree's rules compare names.
pub const Options = struct {
    /// `core.ignoreCase`: ASCII letters match either case.
    case_fold: bool = false,
};

/// Empty rules for a working tree, which exclude nothing. A file that is
/// there but cannot be read counts as absent, as git warns and goes on;
/// `Stack.skipped` lists it.
pub fn init(gpa: Allocator, options: Options) Stack {
    return .init(gpa, .{ .case = if (options.case_fold) .ascii_git else .sensitive, .unreadable = .skip });
}

/// The two levels before any `.gitignore`: the file `core.excludesFile`
/// names (`excludes_file` in `excludes_dir`), then `info/exclude` in the
/// common directory. Either being absent adds nothing; most repositories
/// have neither. A directory in the place of either is `error.IsDir`, as git
/// stops there too; where the system gives a directory no size, as Windows
/// does, git takes it for an empty file, and it adds nothing. Both are read
/// through a link, as git reads them.
pub fn loadGlobal(stack: *Stack, io: Io, common_dir: Io.Dir, excludes_file: ?[]const u8, excludes_dir: ?Io.Dir) sweep.ignore.FileError!void {
    if (excludes_file) |path| if (excludes_dir) |dir| {
        if (disk_names.tooLong(path))
            try skip(stack, path, error.NameTooLong)
        else if (try isFile(io, dir, path)) try stack.addFile(io, dir, path, .{ .group = .file, .source = path }, .follow);
    };
    if (try isFile(io, common_dir, "info/exclude")) try stack.addFile(io, common_dir, "info/exclude", .{ .group = .file, .source = "info/exclude" }, .follow);
}

/// Whether `path` is to be read. git's `add_patterns` reads as many bytes as
/// the size says, of a directory too: with none it is done, and else the
/// read fails.
fn isFile(io: Io, dir: Io.Dir, path: []const u8) sweep.ignore.FileError!bool {
    const found = dir.statFile(io, path, .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        // What cannot be looked at is left to the read.
        else => return true,
    };
    if (found.kind != .directory) return true;
    return if (found.size == 0) false else error.IsDir;
}

/// `<base>/.gitignore` in the working tree, when it is there, as a level
/// relative to `base`, or the index's where its entry is skip-worktree and
/// the working tree's cannot be opened (`attributes.Behind`). Neither the
/// directory nor the file is reached through a link, as git's
/// `PATTERN_NOFOLLOW` reads it: a `base` that is not a directory of the tree
/// adds nothing of its own. A link above `base` is followed: a caller that
/// has not come down to `base` by the directories above it asks a `Checker`.
/// A walk holding the directory's handle gives it to `addOpened` instead.
pub fn addDirectory(stack: *Stack, io: Io, from: attributes.From, base: []const u8) FileError!void {
    _ = try addFrom(stack, io, from, base);
}

/// `addDirectory`, and whether `base` is a directory of the working tree.
fn addFrom(stack: *Stack, io: Io, from: attributes.From, base: []const u8) FileError!bool {
    if (base.len == 0) {
        try addOpened(stack, io, from.wt.get(), base, from.behind);
        return true;
    }
    var dir = try openReal(io, from.wt.get(), base) orelse {
        _ = try addBehind(stack, io, null, base, from.behind);
        return false;
    };
    defer dir.close(io);
    try addOpened(stack, io, dir, base, from.behind);
    return true;
}

/// The directory `base` of `wt`; `null` for one a walk would not enter:
/// absent, no directory, a link, or closed to us.
fn openReal(io: Io, wt: Io.Dir, base: []const u8) Io.Cancelable!?Io.Dir {
    var dir = disk_names.openDir(io, wt, base, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return null,
    };
    // Windows opens the link itself.
    if (builtin.target.os.tag == .windows) {
        const kind: Io.File.Kind = if (dir.stat(io)) |found| found.kind else |err| switch (err) {
            error.Canceled => |e| {
                dir.close(io);
                return e;
            },
            else => .unknown,
        };
        if (kind != .directory) {
            dir.close(io);
            return null;
        }
    }
    return dir;
}

/// `addDirectory` for a caller that has the directory open: `dir` is `base`.
pub fn addOpened(stack: *Stack, io: Io, dir: Io.Dir, base: []const u8, behind: ?Behind) FileError!void {
    if (!try addBehind(stack, io, dir, base, behind)) try stack.addDirectory(io, dir, base);
}

/// The index's `<base>/.gitignore`, where git reads that one: its entry is
/// skip-worktree and nothing opens in `dir`, which is `null` where the
/// directory itself is not to be had. Whether it was that one's turn.
fn addBehind(stack: *Stack, io: Io, dir: ?Io.Dir, base: []const u8, behind: ?Behind) FileError!bool {
    const name = ".gitignore";
    const from = behind orelse return false;
    const joined: ?[]u8 = if (base.len == 0) null else try stack.gpa.print("{s}/" ++ name, .{base});
    defer if (joined) |path| stack.gpa.free(path);
    const path = joined orelse name;
    const copy = (try from.find(io, path)) orelse return false;
    if (!copy.skip_worktree) return false;
    if (dir) |there| {
        if (there.openFile(io, name, .{ .follow_symlinks = false })) |file| {
            file.close(io);
            return false;
        } else |err| if (err == error.Canceled) return error.Canceled;
    }
    const bytes = (try from.read(stack.gpa, io, copy)) orelse return true;
    defer stack.gpa.free(bytes);
    if (bytes.len > attributes.Attrs.max_file_size) return true;
    stack.addText(bytes, .{ .group = .directory, .base = base, .source = path }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PatternTooLong => try skip(stack, path, error.PatternTooLong),
    };
    return true;
}

/// List `path` among the files the rules go on without (`Stack.skipped`).
fn skip(stack: *Stack, path: []const u8, reason: sweep.ignore.FileError) Allocator.Error!void {
    const source = try stack.gpa.dupe(u8, path);
    errdefer stack.gpa.free(source);
    try stack.skips.append(stack.gpa, .{ .source = source, .reason = reason });
}

/// Paths asked one at a time outside a walk, which reads the `.gitignore` of
/// each directory above one as it is asked about, once. One below something
/// that is no directory of the working tree yet, or is a link, is asked of
/// what the index has there (`attributes.Behind`), and the working tree is
/// asked again the next time.
pub const Checker = struct {
    pub const Error = FileError;

    /// The levels: the caller's first, then each directory's as it is read.
    /// Owned.
    stack: Stack,
    /// Where they are read; the working tree is the caller's, which closes
    /// it.
    from: attributes.From,
    /// Private: the directories read, `""` the root. Keys owned.
    read: std.StringHashMapUnmanaged(void) = .empty,
    /// Private: where the stack stood before what the last question took
    /// from the index below no directory of the working tree. That is let go
    /// before the next: a level ranks by when it was added, and those of the
    /// directories above are still to come.
    passing: ?struct { levels: Mark, skips: usize } = null,

    /// A checker over `stack`, which it now owns.
    pub fn init(stack: Stack, from: attributes.From) Checker {
        return .{ .stack = stack, .from = from };
    }

    /// Frees the stack and what was read into it.
    pub fn deinit(c: *Checker) void {
        var stack = c.toStack();
        stack.deinit();
    }

    /// The stack, with every level read so far, handed back to its caller:
    /// the checker is finished, and needs no `deinit`.
    pub fn toStack(c: *Checker) Stack {
        const gpa = c.stack.gpa;
        var keys = c.read.keyIterator();
        while (keys.next()) |key| gpa.free(key.*);
        c.read.deinit(gpa);
        const stack = c.stack;
        c.* = undefined;
        return stack;
    }

    /// Whether `path` is excluded, its parents considered
    /// (`Stack.matchPath`). `path` is `/`-separated and relative to the
    /// working tree. The line that decided is borrowed until the next call.
    pub fn match(c: *Checker, io: Io, path: []const u8, kind: Kind) FileError!Match {
        c.dropPassing();
        try c.readAbove(io, path);
        return c.stack.matchPath(path, kind);
    }

    fn dropPassing(c: *Checker) void {
        const before = c.passing orelse return;
        c.passing = null;
        c.stack.popTo(before.levels);
        while (c.stack.skips.items.len > before.skips) c.stack.gpa.free(c.stack.skips.pop().?.source);
    }

    /// Read what the directories above `path` have and is not read yet.
    fn readAbove(c: *Checker, io: Io, path: []const u8) FileError!void {
        var end: usize = 0;
        while (true) {
            const dir = path[0..end];
            if (!c.read.contains(dir)) {
                // git reads nothing inside an excluded directory: all below
                // it is excluded by it.
                if (dir.len != 0 and c.stack.matchPath(dir, .dir).excluded) return;
                try c.readDirectory(io, dir);
            }
            end = std.mem.findScalarPos(u8, path, if (end == 0) 0 else end + 1, '/') orelse return;
            // A path that starts with `/` is below no directory of the tree.
            if (end == 0) return;
        }
    }

    /// Read `dir`, everything above it read: kept where it is a directory of
    /// the working tree, and else for this question alone, as is all below
    /// it, which the working tree is not asked for.
    fn readDirectory(c: *Checker, io: Io, dir: []const u8) FileError!void {
        if (c.passing != null) {
            _ = try addBehind(&c.stack, io, null, dir, c.from.behind);
            return;
        }
        const gpa = c.stack.gpa;
        try c.read.ensureUnusedCapacity(gpa, 1);
        const key = try gpa.dupe(u8, dir);
        errdefer gpa.free(key);
        const levels = c.stack.mark();
        const skips = c.stack.skips.items.len;
        if (try addFrom(&c.stack, io, c.from, dir)) {
            c.read.putAssumeCapacity(key, {});
        } else {
            gpa.free(key);
            c.passing = .{ .levels = levels, .skips = skips };
        }
    }
};

test "an excludes file named longer than a path is is passed over and listed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var rules = init(std.testing.allocator, .{});
    defer rules.deinit();
    const name: [40_000]u8 = @splat('a');
    try loadGlobal(&rules, io, tmp.dir, &name, tmp.dir);
    try expect.equal(@as(usize, 1), rules.skipped().len);
    try std.testing.expectEqualStrings(&name, rules.skipped()[0].source);
    try expect.equal(@as(sweep.ignore.FileError, error.NameTooLong), rules.skipped()[0].reason);
}

test "the global levels rank below every directory's, info/exclude above core.excludesFile" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "common/info");
    try tmp.dir.writeFile(io, .{ .sub_path = "excludes", .data = "*.log\n*.tmp\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "common/info/exclude", .data = "!keep.log\n" });
    try tmp.dir.createDirPath(io, "wt/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "wt/sub/.gitignore", .data = "!x.tmp\n" });
    var common = try tmp.dir.openDir(io, "common", .{});
    defer common.close(io);
    var wt = try tmp.dir.openDir(io, "wt", .{});
    defer wt.close(io);

    var rules = init(gpa, .{});
    defer rules.deinit();
    try loadGlobal(&rules, io, common, "excludes", tmp.dir);
    try std.testing.expect(rules.matchPath("a.log", .file).excluded);
    try std.testing.expect(!rules.matchPath("keep.log", .file).excluded);
    try std.testing.expectEqualStrings("info/exclude", rules.matchPath("keep.log", .file).by.?.source);
    const before = rules.mark();
    try addDirectory(&rules, io, .{ .wt = .of(wt), .behind = null }, "sub");
    try std.testing.expect(!rules.matchPath("sub/x.tmp", .file).excluded);
    try std.testing.expectEqualStrings("sub/.gitignore", rules.matchPath("sub/x.tmp", .file).by.?.source);
    rules.popTo(before);
    try std.testing.expect(rules.matchPath("sub/x.tmp", .file).excluded);
    // A base the tree does not hold, or that is a file, adds nothing.
    try addDirectory(&rules, io, .{ .wt = .of(wt), .behind = null }, "absent");
    try addDirectory(&rules, io, .{ .wt = .of(wt), .behind = null }, "sub/.gitignore");
    try expect.equal(before, rules.mark());
}

/// Directories with the size `given`, whatever the system's have.
const Sized = @import("shakedown").Layer(struct { given: u64 }, .{ .dirStatFile = statSized });

fn statSized(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
    const l = Sized.of(userdata);
    var found = try l.base.vtable.dirStatFile(l.base.userdata, dir, path, options);
    if (found.kind == .directory) found.size = l.state.given;
    return found;
}

test "a directory in the place of a global level stops where it has a size, and adds nothing where it has none" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "excludes");
    try tmp.dir.createDirPath(io, "exclude-too/info/exclude");
    try tmp.dir.createDirPath(io, "common");
    for ([_][2][]const u8{ .{ "excludes", "common" }, .{ "absent", "exclude-too" } }) |case| {
        errdefer std.debug.print("{s} and {s}\n", .{ case[0], case[1] });
        var common = try tmp.dir.openDir(io, case[1], .{});
        defer common.close(io);
        for ([_]u64{ 0, 64 }) |size| {
            var sized: Sized = .init(io, .{ .given = size });
            var rules = init(gpa, .{});
            defer rules.deinit();
            const before = rules.mark();
            const loaded = loadGlobal(&rules, sized.io(), common, case[0], tmp.dir);
            if (size == 0) try loaded else try expect.failure(error.IsDir, loaded);
            try expect.equal(before, rules.mark());
            try expect.equal(0, rules.skipped().len);
        }
    }
}

test "core.ignoreCase folds ASCII letters, and an unreadable file counts as absent" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A directory where the file goes: there, and not readable as a file.
    try tmp.dir.createDirPath(io, "sub/.gitignore");
    var folding = init(gpa, .{ .case_fold = true });
    defer folding.deinit();
    try folding.addText("*.LOG\n", .{ .group = .directory, .source = ".gitignore" });
    try std.testing.expect(folding.match("a.log", .file).excluded);
    try addDirectory(&folding, io, .{ .wt = .of(tmp.dir), .behind = null }, "sub");
    try expect.equal(1, folding.skipped().len);
    var exact = init(gpa, .{});
    defer exact.deinit();
    try exact.addText("*.LOG\n", .{ .group = .directory, .source = ".gitignore" });
    try std.testing.expect(!exact.match("a.log", .file).excluded);
}

test "an in-tree .gitignore that is a link is not read, as git does not follow one" {
    const testgit = @import("../testing/git.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    try testgit.requireGit(gpa, io);
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try repo.writeFile(io, "elsewhere", "*.log\n");
    repo.dir.symLink(io, "elsewhere", ".gitignore", .{}) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => |e| return e,
    };
    try repo.writeFile(io, "a.log", "x\n");
    repo.report_failures = false;
    // git: not ignored, since its .gitignore is a link it does not read.
    const listed = try repo.run(io, &.{ "ls-files", "--others", "--exclude-standard", "--", "a.log" });
    defer gpa.free(listed);
    try std.testing.expectEqualStrings("a.log\n", listed);
    var rules = init(gpa, .{});
    defer rules.deinit();
    try addDirectory(&rules, io, .{ .wt = .of(repo.dir), .behind = null }, "");
    try std.testing.expect(!rules.match("a.log", .file).excluded);
}

test "a line longer than a pattern may be leaves the file's other lines as they are, as git has it" {
    const testgit = @import("../testing/git.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const long: [3 * sweep.Pattern.max_units]u8 = @splat('x');
    try repo.writeFile(io, ".gitignore", "secret\n" ++ long ++ "\n*.log\n");
    for ([_][]const u8{ "secret", "a.log", "kept" }) |name| try repo.writeFile(io, name, "x\n");
    const theirs = try repo.run(io, &.{ "ls-files", "--others", "--exclude-standard" });
    defer gpa.free(theirs);
    try std.testing.expectEqualStrings(".gitignore\nkept\n", theirs);

    var rules = init(gpa, .{});
    defer rules.deinit();
    try addDirectory(&rules, io, .{ .wt = .of(repo.dir), .behind = null }, "");
    try expect.equal(@as(usize, 0), rules.skipped().len);
    try std.testing.expect(rules.match("secret", .file).excluded);
    try std.testing.expect(rules.match("a.log", .file).excluded);
    try std.testing.expect(!rules.match("kept", .file).excluded);
}

test "a checker reads a directory that was not there when it is, and what the index has of it once" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // `gen` and `gen/sub` have a skip-worktree `.gitignore` in the index.
    const Index = struct {
        const vtable: Behind.VTable = .{ .find = find, .read = read };

        fn find(_: *const anyopaque, _: *anyopaque, _: Io, path: []const u8) attributes.Error!?Behind.Copy {
            const number: u8 = if (std.mem.eql(u8, path, "gen/.gitignore")) 1 else if (std.mem.eql(u8, path, "gen/sub/.gitignore")) 2 else return null;
            var oid = Oid.zero(.sha1);
            oid.bytes[0] = number;
            return .{ .oid = oid, .skip_worktree = true };
        }

        fn read(_: *anyopaque, a: Allocator, _: Io, copy: Behind.Copy) attributes.Error!?[]u8 {
            return try a.dupe(u8, if (copy.oid.bytes[0] == 1) "*.tmp\n" else "!keep.log\n");
        }
    };
    var nothing: u8 = 0;
    for ([_]?Behind{ null, .{ .index = &nothing, .objects = &nothing, .vtable = &Index.vtable } }) |behind| {
        try tmp.dir.deleteTree(io, "gen");
        var checker: Checker = .init(init(gpa, .{}), .{ .wt = .of(tmp.dir), .behind = behind });
        defer checker.deinit();
        try std.testing.expect(!(try checker.match(io, "gen/a.log", .file)).excluded);
        const mark = checker.stack.mark();
        for (0..2) |_| {
            const found = try checker.match(io, "gen/a.tmp", .file);
            try expect.equal(behind != null, found.excluded);
            try expect.equal(mark, checker.stack.mark());
        }

        try tmp.dir.createDirPath(io, "gen/sub");
        try tmp.dir.writeFile(io, .{ .sub_path = "gen/.gitignore", .data = "*.log\n" });
        try std.testing.expect((try checker.match(io, "gen/a.log", .file)).excluded);
        try std.testing.expect(!(try checker.match(io, "gen/a.tmp", .file)).excluded);
        // The deeper directory's still ranks above the one just read.
        try expect.equal(behind == null, (try checker.match(io, "gen/sub/keep.log", .file)).excluded);
    }
}

test "a checker reads no .gitignore below a link in the middle of a path" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "elsewhere/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "elsewhere/sub/.gitignore", .data = "x\n" });
    tmp.dir.symLink(io, "elsewhere", "link", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => |e| return e,
    };
    var checker: Checker = .init(init(gpa, .{}), .{ .wt = .of(tmp.dir), .behind = null });
    defer checker.deinit();
    try std.testing.expect(!(try checker.match(io, "link/sub/x", .file)).excluded);
    try std.testing.expect((try checker.match(io, "elsewhere/sub/x", .file)).excluded);
}
