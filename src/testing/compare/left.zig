//! What a repository and the directories around it hold at one moment: the
//! files, the index, the refs and their logs, what is under way, and every
//! object something names.
//!
//! What git keeps is read by the real git, on both sides, so relic is never
//! asked about its own work. Each part is a list of lines that say one fact
//! each, and two moments differ by the lines only one of them has.

const std = @import("std");
const builtin = @import("builtin");
const shakedown = @import("shakedown");
const twins = @import("twin.zig");
const drawn = @import("state.zig");
const hash = @import("../../hash/hash.zig");
const order = @import("../../text.zig").order;
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// The parts two sides are compared by.
pub const Part = enum { tree, index, refs, logs, underway, objects };

pub const File = struct {
    /// Below the working tree, or below `outside` for a file there.
    path: []const u8,
    area: Area,
    /// The object name its content is stored under, line endings and
    /// filter undone; of an embedded repository's object, its bytes' own.
    name: []const u8,

    pub const Area = enum {
        tree,
        /// In the working tree, in or below a directory with a repository
        /// of its own.
        submodule,
        /// An object of an embedded repository, in place or absorbed.
        repository,
        outside,
    };
};

/// An entry of the index. A submodule's `name` is a commit of its own
/// repository.
pub const Staged = struct { path: []const u8, name: []const u8, stage: u8, submodule: bool };

pub const Left = struct {
    parts: std.EnumArray(Part, []const []const u8),
    files: []const File,
    staged: []const Staged,
    /// Every blob a ref, a log or the index reaches, and the commits the
    /// refs and the logs say.
    named: std.StringHashMapUnmanaged(Named),
    /// The names of the files' contents.
    on_disk: std.StringHashMapUnmanaged(void),
    /// The names of the loose objects in repositories inside this one.
    embedded: std.StringHashMapUnmanaged(void),
    /// Whether a merge, a pick, a revert or a rebase waits, or the index
    /// has a conflict.
    stopped: bool,

    pub const Named = enum { blob, commit };

    /// Whether the content named `name` is still to be had: in a file, or
    /// in an object something names, a submodule's own objects included.
    pub fn holds(l: *const Left, name: []const u8) bool {
        return l.on_disk.contains(name) or l.named.contains(name) or l.embedded.contains(name);
    }

    /// The index's entry for `path`, the first where it is in conflict.
    pub fn entryAt(l: *const Left, path: []const u8) ?Staged {
        for (l.staged) |entry| if (std.mem.eql(u8, entry.path, path)) return entry;
        return null;
    }

    /// The file or the link the working tree has at `path`.
    pub fn fileAt(l: *const Left, path: []const u8) ?File {
        for (l.files) |file| if (file.area == .tree and std.mem.eql(u8, file.path, path)) return file;
        return null;
    }

    /// Whether the index has a file at a path and another below it, which
    /// no tree can hold. The sides of a conflict may.
    pub fn hasFileAndDirectory(l: *const Left) bool {
        for (l.staged) |entry| if (entry.stage == 0 and l.isBesideItsDirectory(entry.path)) return true;
        return false;
    }

    /// Whether the entry at `path` is one of such a pair.
    fn isBesideItsDirectory(l: *const Left, path: []const u8) bool {
        for (l.staged) |other| {
            if (other.stage != 0 or std.mem.eql(u8, other.path, path)) continue;
            if (drawn.isUnder(path, other.path) or drawn.isUnder(other.path, path)) return true;
        }
        return false;
    }

    pub fn conflictAt(l: *const Left, path: []const u8) bool {
        for (l.staged) |entry| if (entry.stage != 0 and std.mem.eql(u8, entry.path, path)) return true;
        return false;
    }
};

/// A moment that has these files and entries and nothing else, for a test of
/// a rule.
pub fn made(arena: Allocator, files: []const File, staged: []const Staged) !Left {
    var out: Left = .{ .parts = .initFill(&.{}), .files = files, .staged = staged, .named = .empty, .on_disk = .empty, .embedded = .empty, .stopped = false };
    var tree: std.ArrayList([]const u8) = .empty;
    for (files) |file| {
        try tree.append(arena, try arena.print("work/{s} file \"{s}\"", .{ file.path, file.name }));
        try out.on_disk.put(arena, file.name, {});
    }
    var index: std.ArrayList([]const u8) = .empty;
    for (staged) |entry| {
        try index.append(arena, try arena.print("H 100644 {s} {d}\t{s}", .{ entry.name, entry.stage, entry.path }));
        if (!entry.submodule) try out.named.put(arena, entry.name, .blob);
        if (entry.stage != 0) out.stopped = true;
    }
    order.bytes([]const u8, tree.items);
    order.bytes([]const u8, index.items);
    out.parts.set(.tree, tree.items);
    out.parts.set(.index, index.items);
    return out;
}

/// `everything` lists every object the database has too, named or not, for
/// what a gc, a repack or a prune is to keep and to drop.
pub fn read(arena: Allocator, io: Io, twin: *twins.Twin, everything: bool) !Left {
    var out: Left = .{
        .parts = .initFill(&.{}),
        .files = &.{},
        .staged = &.{},
        .named = .empty,
        .on_disk = .empty,
        .embedded = .empty,
        .stopped = false,
    };
    try readDisk(arena, io, twin, &out);
    try readGitDir(arena, io, twin, &out);
    try readIndex(arena, io, twin, &out);

    const refs = try readRefs(arena, io, twin);
    out.parts.set(.refs, refs);
    for (refs) |line| {
        if (std.mem.startsWith(u8, line, "CHERRY_PICK_HEAD ") or std.mem.startsWith(u8, line, "REVERT_HEAD ")) out.stopped = true;
    }
    // Every log, each line named by its ref and its place in the log.
    out.parts.set(.logs, try asked(arena, io, twin, &.{ "log", "--walk-reflogs", "--all", "--format=%gD %H %gn <%ge> %gs" }));
    if (everything) {
        out.parts.set(.objects, try asked(arena, io, twin, &.{ "cat-file", "--batch-all-objects", "--batch-check=%(objectname) %(objecttype)" }));
    }
    try readNamed(arena, io, twin, refs, &out);
    return out;
}

/// Every ref, `HEAD` and its like among them.
fn readRefs(arena: Allocator, io: Io, twin: *twins.Twin) ![]const []const u8 {
    const format = "--format=%(refname) %(objectname) %(symref)";
    const refs = try asked(arena, io, twin, &.{ "for-each-ref", "--include-root-refs", format });
    if (!failed(refs)) return refs;
    // A git before 2.45 lists none outside `refs`. It has no reftable
    // either, so those are files.
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(arena, try asked(arena, io, twin, &.{ "for-each-ref", format }));
    for ([_][]const u8{ "CHERRY_PICK_HEAD", "MERGE_HEAD", "ORIG_HEAD", "REVERT_HEAD" }) |name| {
        const path = try std.mem.concat(arena, u8, &.{ ".git/", name });
        const text = twin.repo.dir.readFileAlloc(io, path, arena, .limited(1 << 12)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |e| return e,
        };
        // A merge of one branch has one line here.
        try out.append(arena, try arena.print("{s} {s} ", .{ name, std.mem.trimEnd(u8, text, "\n") }));
    }
    order.bytes([]const u8, out.items);
    return out.items;
}

/// Whether `asked` has a line of git's refusal.
fn failed(lines: []const []const u8) bool {
    for (lines) |line| if (std.mem.startsWith(u8, line, "git ")) return true;
    return false;
}

/// The lines git answers `args` with, sorted; how it ended is a line too,
/// where it failed.
fn asked(arena: Allocator, io: Io, twin: *twins.Twin, args: []const []const u8) ![]const []const u8 {
    var said = try twin.repo.capture(io, args);
    defer said.deinit(twin.repo.gpa);
    var lines: std.ArrayList([]const u8) = .empty;
    if (said.code != 0) try lines.append(arena, try arena.print("git {s} failed ({d}): {s}", .{ args[0], said.code, std.mem.trimEnd(u8, said.stderr, "\n") }));
    var it = std.mem.splitScalar(u8, said.stdout, '\n');
    while (it.next()) |line| if (line.len != 0) try lines.append(arena, try arena.dupe(u8, line));
    order.bytes([]const u8, lines.items);
    return lines.items;
}

fn readIndex(arena: Allocator, io: Io, twin: *twins.Twin, out: *Left) !void {
    // Each stage with its tag, lower case where assumed unchanged and `S`
    // where a sparse checkout leaves it out.
    const lines = try asked(arena, io, twin, &.{ "ls-files", "-v", "--stage" });
    out.parts.set(.index, lines);
    var staged: std.ArrayList(Staged) = .empty;
    for (lines) |line| {
        // `H 100644 <name> 0\t<path>`
        const fields, const path = std.mem.cutScalar(u8, line, '\t') orelse continue;
        var it = std.mem.splitScalar(u8, fields, ' ');
        _ = it.next();
        const mode = it.next() orelse continue;
        const name = it.next() orelse continue;
        const stage = it.next() orelse continue;
        if (stage.len != 1) continue;
        try staged.append(arena, .{ .path = path, .name = name, .stage = stage[0] - '0', .submodule = std.mem.eql(u8, mode, "160000") });
        if (stage[0] != '0') out.stopped = true;
    }
    out.staged = staged.items;
}

/// Every blob that a ref, a log or the index reaches, and what waits aside
/// while an operation is stopped, which only a file names.
fn readNamed(arena: Allocator, io: Io, twin: *twins.Twin, refs: []const []const u8, out: *Left) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ "rev-list", "--objects", "--all", "--reflog", "--indexed-objects", "--filter=object:type=blob", "--filter-provided-objects" });
    for (refs) |line| {
        // `AUTO_MERGE` is a tree, of files the working tree has.
        const name, _ = std.mem.cutScalar(u8, line, ' ') orelse continue;
        if (std.mem.startsWith(u8, name, "refs/") or std.mem.eql(u8, name, "HEAD") or std.mem.eql(u8, name, "AUTO_MERGE")) continue;
        if (!std.mem.startsWith(u8, name, "git ")) try argv.append(arena, name);
    }
    for ([_][]const u8{ ".git/MERGE_AUTOSTASH", ".git/rebase-merge/autostash", ".git/rebase-apply/autostash" }) |path| {
        const text = twin.repo.dir.readFileAlloc(io, path, arena, .limited(1 << 12)) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => |e| return e,
        };
        const name = std.mem.trimEnd(u8, text, "\r\n");
        if (name.len != 0) try argv.append(arena, name);
    }
    const reached = try asked(arena, io, twin, argv.items);
    if (failed(reached)) {
        // A name with no object behind it: nothing more can be said of what
        // is kept, and that alone is a loss.
        for (reached) |line| if (std.mem.startsWith(u8, line, "git ")) std.debug.print("{s}\n", .{line});
        return error.RepositoryUnreadable;
    }
    for (reached) |line| {
        // `<name> <path>`
        const name, _ = std.mem.cutScalar(u8, line, ' ') orelse continue;
        try out.named.put(arena, name, .blob);
    }
    // The commits themselves: what a ref or a line of a log says. An older
    // one is kept by these, or the blobs could not have been listed.
    for ([_]Part{ .refs, .logs }) |part| for (out.parts.get(part)) |line| {
        _, const rest = std.mem.cutScalar(u8, line, ' ') orelse continue;
        const name, _ = std.mem.cutScalar(u8, rest, ' ') orelse continue;
        if (name.len == 40 and !std.mem.startsWith(u8, line, "git ") and !std.mem.startsWith(u8, line, "AUTO_MERGE ")) try out.named.put(arena, name, .commit);
    };
}

fn readDisk(arena: Allocator, io: Io, twin: *twins.Twin, out: *Left) !void {
    var files: std.ArrayList(File) = .empty;
    var lines: std.ArrayList([]const u8) = .empty;
    var walker = try twin.tmp.dir.walk(twin.repo.gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        const full = try slashed(arena, entry.path);
        if (std.mem.eql(u8, full, "work") or std.mem.eql(u8, full, "outside")) continue;
        const absorbed = std.mem.startsWith(u8, full, "work/.git/modules");
        if (std.mem.startsWith(u8, full, "work/.git/") and !absorbed) {
            // `readGitDir`'s, or an object git lists.
            if (entry.kind == .directory) walker.leave(io);
            continue;
        }
        if (std.mem.eql(u8, full, "work/.git") or std.mem.eql(u8, full, "work/.git/modules")) continue;
        const in_work = std.mem.cutPrefix(u8, full, "work/");
        const path = in_work orelse full;

        if (absorbed or std.mem.find(u8, path, "/.git/") != null) {
            // An embedded repository: its objects may not go. Its index and
            // its logs are its own git's to write.
            if (entry.kind != .file) continue;
            const at = std.mem.findLast(u8, path, "/objects/") orelse continue;
            const bytes = try entry.dir.readFileAlloc(io, entry.basename, arena, .limited(1 << 24));
            try files.append(arena, .{ .path = path, .area = .repository, .name = try nameOf(arena, bytes) });
            // `objects/ab/cdef...`, where it is no pack.
            const object_path = path[at + "/objects/".len ..];
            if (object_path.len == 41 and object_path[2] == '/') {
                try out.embedded.put(arena, try std.mem.concat(arena, u8, &.{ object_path[0..2], object_path[3..] }), {});
            }
            continue;
        }
        // Where an absorbed repository is, not a content of the person's.
        const points_to_repository = std.mem.eql(u8, entry.basename, ".git");
        switch (entry.kind) {
            .directory => try lines.append(arena, try arena.print("{s}/", .{full})),
            .file => {
                const bytes = try entry.dir.readFileAlloc(io, entry.basename, arena, .limited(1 << 24));
                const stat = try entry.dir.statFile(io, entry.basename, .{ .follow_symlinks = false });
                const executable = builtin.target.os.tag != .windows and stat.permissions.toMode() & 0o100 != 0;
                try lines.append(arena, try arena.print("{s} {s} \"{f}\"", .{ full, if (executable) "executable" else "file", std.ascii.hexEscape(bytes, .lower) }));
                if (!points_to_repository) try files.append(arena, .{ .path = path, .area = if (in_work == null) .outside else .tree, .name = try nameOf(arena, try drawn.stored(arena, bytes)) });
            },
            .sym_link => {
                var target: [Io.Dir.max_path_bytes]u8 = undefined;
                const len = try entry.dir.readLink(io, entry.basename, &target);
                try lines.append(arena, try arena.print("{s} link \"{s}\"", .{ full, target[0..len] }));
                try files.append(arena, .{ .path = path, .area = if (in_work == null) .outside else .tree, .name = try nameOf(arena, target[0..len]) });
            },
            else => try lines.append(arena, try arena.print("{s} {t}", .{ full, entry.kind })),
        }
    }
    markSubmodules(lines.items, files.items);
    order.bytes([]const u8, lines.items);
    out.parts.set(.tree, lines.items);
    out.files = files.items;
    for (files.items) |file| try out.on_disk.put(arena, file.name, {});
}

/// The files below a directory with a `.git` of its own are that
/// repository's, not this one's untracked files.
fn markSubmodules(lines: []const []const u8, files: []File) void {
    for (lines) |line| {
        const in_work = std.mem.cutPrefix(u8, line, "work/") orelse continue;
        const at = std.mem.find(u8, in_work, "/.git") orelse continue;
        for (files) |*file| {
            if (file.area == .tree and drawn.isUnder(file.path, in_work[0..at])) file.area = .submodule;
        }
    }
}

/// The files of `.git` that are neither objects, refs, logs nor the index,
/// each a line with its bytes: the settings, and what is under way. A lock
/// or a temporary file left behind is one of them.
fn readGitDir(arena: Allocator, io: Io, twin: *twins.Twin, out: *Left) !void {
    var dir = try twin.repo.gitDir(io);
    defer dir.close(io);
    var lines: std.ArrayList([]const u8) = .empty;
    var walker = try dir.walk(twin.repo.gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        const path = try slashed(arena, entry.path);
        const elsewhere = for ([_][]const u8{ "objects", "refs", "logs", "reftable", "modules", "hooks" }) |name| {
            if (std.mem.eql(u8, path, name)) break true;
        } else false;
        if (elsewhere) {
            if (entry.kind == .directory) walker.leave(io);
            continue;
        }
        if (entry.kind == .directory) continue;
        if (std.mem.eql(u8, path, "index") or std.mem.eql(u8, path, "packed-refs") or std.mem.startsWith(u8, path, "sharedindex.")) continue;
        // The message a commit was made with, which nothing reads again.
        if (std.mem.eql(u8, path, "COMMIT_EDITMSG")) continue;
        if (std.mem.eql(u8, path, "MERGE_HEAD") or std.mem.startsWith(u8, path, "rebase-merge/") or std.mem.startsWith(u8, path, "rebase-apply/")) out.stopped = true;
        if (entry.kind != .file) {
            try lines.append(arena, try arena.print("{s} {t}", .{ path, entry.kind }));
            continue;
        }
        const bytes = try entry.dir.readFileAlloc(io, entry.basename, arena, .limited(1 << 24));
        try lines.append(arena, try arena.print("{s} \"{f}\"", .{ path, std.ascii.hexEscape(bytes, .lower) }));
    }
    order.bytes([]const u8, lines.items);
    out.parts.set(.underway, lines.items);
}

/// `path` with `/` between its names, on every platform.
fn slashed(arena: Allocator, path: []const u8) ![]const u8 {
    const out = try arena.dupe(u8, path);
    if (std.Io.Dir.path.sep != '/') std.mem.replaceScalar(u8, out, std.Io.Dir.path.sep, '/');
    return out;
}

fn nameOf(arena: Allocator, bytes: []const u8) ![]const u8 {
    var hex: [hash.max_hex_len]u8 = undefined;
    return arena.dupe(u8, twins.blobName(bytes, &hex));
}

/// The path in the working tree a line is about, a directory's with a `/`
/// after it; null for a line of a part that has none.
pub fn pathOf(part: Part, line: []const u8) ?[]const u8 {
    switch (part) {
        .tree => {
            const path = std.mem.cutPrefix(u8, line, "work/") orelse return null;
            const end = std.mem.findScalar(u8, path, ' ') orelse path.len;
            return path[0..end];
        },
        .index => {
            const tab = std.mem.findScalar(u8, line, '\t') orelse return null;
            return line[tab + 1 ..];
        },
        else => return null,
    }
}

/// Whether what `after` has other than `before` is what git too leaves when
/// it refuses a merge or a rebase with the work already stashed: the stash
/// is brought back without what was staged apart, as `git stash pop` brings
/// it without `--index`. Each entry that is other then has a content that was
/// named before, or its file's; one is gone only with its file; the merge
/// that brought it back is named by `AUTO_MERGE`; and the stash stays on
/// the list where only it has what was staged. What `theirs`,
/// git's of the same moment, has changed too is not asked about.
pub fn isStashBroughtBack(before: *const Left, after: *const Left, theirs: *const Left) bool {
    const kept = isStagedApart(before, after);
    for (std.enums.values(Part)) |part| {
        if (part == .objects) continue;
        const was = before.parts.get(part);
        const now = after.parts.get(part);
        const git = theirs.parts.get(part);
        for (now) |line| if (!has(was, line) and !has(git, line) and !(kept and isOfStash(part, line))) switch (part) {
            .index => if (!isUnstaged(before, after, line)) return false,
            .refs, .underway => if (!std.mem.startsWith(u8, line, "AUTO_MERGE ")) return false,
            else => return false,
        };
        for (was) |line| if (!has(now, line) and has(git, line) and !(kept and isOfStash(part, line))) switch (part) {
            .index => {
                const path = pathOf(.index, line) orelse return false;
                if (after.entryAt(path) == null and before.fileAt(path) != null) return false;
            },
            .refs, .underway => if (!std.mem.startsWith(u8, line, "AUTO_MERGE ")) return false,
            else => return false,
        };
    }
    return true;
}

/// Whether `before` has something staged that is not its file's and that
/// `after` has staged no more.
pub fn isStagedApart(before: *const Left, after: *const Left) bool {
    for (before.staged) |entry| {
        if (entry.stage != 0 or entry.submodule) continue;
        if (before.fileAt(entry.path)) |file| if (std.mem.eql(u8, file.name, entry.name)) continue;
        const now = after.entryAt(entry.path) orelse return true;
        if (!std.mem.eql(u8, now.name, entry.name)) return true;
    }
    return false;
}

/// Whether `line` is the stash list's.
pub fn isOfStash(part: Part, line: []const u8) bool {
    return switch (part) {
        .refs => std.mem.startsWith(u8, line, "refs/stash "),
        .logs => std.mem.startsWith(u8, line, "refs/stash@{"),
        else => false,
    };
}

/// Whether `line` of the index `after` has is an entry a stash brought back
/// leaves: at stage 0, other than before by more than its mark, with a
/// content that was named before or the path's file.
fn isUnstaged(before: *const Left, after: *const Left, line: []const u8) bool {
    const path = pathOf(.index, line) orelse return false;
    const entry = after.entryAt(path) orelse return false;
    if (entry.stage != 0) return false;
    // `H 100644 ...`: the same but for its first letter lost a mark, or
    // gained one.
    for (before.parts.get(.index)) |was| if (std.mem.eql(u8, was[1..], line[1..])) return false;
    if (after.fileAt(path)) |file| if (std.mem.eql(u8, file.name, entry.name)) return true;
    return before.named.contains(entry.name);
}

/// Whether `lines` has `line`.
pub fn has(lines: []const []const u8, line: []const u8) bool {
    for (lines) |other| if (std.mem.eql(u8, other, line)) return true;
    return false;
}

/// Notes each line only one of `a` and `b` has, under the names given, and
/// says whether there was any. Both are sorted.
pub fn differ(case: *shakedown.Case, part: []const u8, a: Lines, b: Lines) bool {
    var i: usize = 0;
    var j: usize = 0;
    var any = false;
    while (i < a.lines.len or j < b.lines.len) {
        const which: std.math.Order = if (i == a.lines.len) .gt else if (j == b.lines.len) .lt else std.mem.order(u8, a.lines[i], b.lines[j]);
        switch (which) {
            .eq => {
                i += 1;
                j += 1;
                continue;
            },
            .lt => {
                case.note("{s}, {s} only: {s}", .{ part, a.name, a.lines[i] });
                i += 1;
            },
            .gt => {
                case.note("{s}, {s} only: {s}", .{ part, b.name, b.lines[j] });
                j += 1;
            },
        }
        any = true;
    }
    return any;
}

/// One side's lines, and what to call it.
pub const Lines = struct { name: []const u8, lines: []const []const u8 };

test "a stash brought back unstages what was staged, and changes nothing else" {
    var arena_instance: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const file: File = .{ .path = "a", .area = .tree, .name = "own" };
    var before = try made(arena, &.{file}, &.{.{ .path = "a", .name = "staged", .stage = 0, .submodule = false }});
    try before.named.put(arena, "head", .blob);
    const as_head = try made(arena, &.{file}, &.{.{ .path = "a", .name = "head", .stage = 0, .submodule = false }});
    try std.testing.expect(isStashBroughtBack(&before, &as_head, &before));
    const as_file = try made(arena, &.{file}, &.{.{ .path = "a", .name = "own", .stage = 0, .submodule = false }});
    try std.testing.expect(isStashBroughtBack(&before, &as_file, &before));
    // A content from nowhere, a path taken out with its file there, and
    // another file.
    const other = try made(arena, &.{file}, &.{.{ .path = "a", .name = "other", .stage = 0, .submodule = false }});
    try std.testing.expect(!isStashBroughtBack(&before, &other, &before));
    const taken_out = try made(arena, &.{file}, &.{});
    try std.testing.expect(!isStashBroughtBack(&before, &taken_out, &before));
    const without_file = try made(arena, &.{}, &.{.{ .path = "a", .name = "head", .stage = 0, .submodule = false }});
    try std.testing.expect(!isStashBroughtBack(&before, &without_file, &before));
    // The stash on the list, with what was staged, and with nothing that is
    // not in the file.
    var listed = as_head;
    listed.parts.set(.refs, &.{"refs/stash 1111111111111111111111111111111111111111"});
    try std.testing.expect(isStashBroughtBack(&before, &listed, &before));
    var in_file = try made(arena, &.{file}, &.{.{ .path = "a", .name = "own", .stage = 0, .submodule = false }});
    try in_file.named.put(arena, "head", .blob);
    try std.testing.expect(!isStashBroughtBack(&in_file, &listed, &in_file));
}
