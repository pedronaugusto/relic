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
const disk_names = @import("../fs.zig").disk_names;
const expect = @import("shakedown").expect;
const sweep = @import("sweep");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const attributes = @import("attributes.zig");
const Behind = attributes.Behind;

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
/// adds nothing of its own. A walk holding the directory's handle gives it
/// to `addOpened` instead.
pub fn addDirectory(stack: *Stack, io: Io, from: attributes.From, base: []const u8) FileError!void {
    if (base.len == 0) return addOpened(stack, io, from.wt.get(), base, from.behind);
    var dir = disk_names.openDir(io, from.wt.get(), base, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.Canceled => |e| return e,
        // Absent, not a directory, a link, or closed to us: no level, as a
        // walk would not enter it.
        else => {
            _ = try addBehind(stack, io, null, base, from.behind);
            return;
        },
    };
    defer dir.close(io);
    try addOpened(stack, io, dir, base, from.behind);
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
/// each directory above one as it is asked about, once.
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
    /// working tree.
    pub fn match(c: *Checker, io: Io, path: []const u8, kind: Kind) FileError!Match {
        const gpa = c.stack.gpa;
        var end: usize = 0;
        while (true) {
            const dir = path[0..end];
            if (!c.read.contains(dir)) {
                // git reads nothing inside an excluded directory: all below
                // it is excluded by it.
                if (dir.len != 0 and c.stack.matchPath(dir, .dir).excluded) break;
                try c.read.ensureUnusedCapacity(gpa, 1);
                const key = try gpa.dupe(u8, dir);
                errdefer gpa.free(key);
                try addDirectory(&c.stack, io, c.from, dir);
                c.read.putAssumeCapacity(key, {});
            }
            end = std.mem.findScalarPos(u8, path, if (end == 0) 0 else end + 1, '/') orelse break;
            // A path that starts with `/` is below no directory of the tree.
            if (end == 0) break;
        }
        return c.stack.matchPath(path, kind);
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
