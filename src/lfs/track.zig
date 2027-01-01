//! Which paths Git LFS keeps: `git lfs track` and `git lfs untrack`.
//!
//! A path is kept by the `filter=lfs` a `.gitattributes` gives it, and these
//! write and read those lines. A pattern is written as git-lfs writes it,
//! byte for byte: a space as `[[:space:]]`, a `#` escaped, the four
//! attributes in git-lfs's order. The rest of the file stays as it is.
//! git-lfs writes the whole file anew and drops its blank lines and what
//! else a changed line said; relic keeps both, and every line its ending.
//!
//! A tracked pattern changes nothing in the index by itself. The files it
//! reaches are given a new time, as git-lfs gives them, so that the next
//! `git add` or `relic.stage.add` reads them again and stores them as
//! pointers.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const aegis = @import("aegis");

const core = @import("relic_core");
const attributes = core.patterns.attributes;
const config_mod = core.config;
const fs = core.fs.engine;
const repo_mod = core.repo;
const worktree = core.worktree.engine;
const lfslocks = @import("locks.zig");

const Repository = repo_mod.Repository;

/// Errors from reading and writing the attributes files.
pub const Error = error{
    /// The repository is bare: it has no working tree to track paths in.
    BareRepository,
    /// A pattern that is empty or holds a newline, a tab or a NUL, which no
    /// line can carry.
    InvalidLfsPattern,
    /// A directory that is not a clean path inside the working tree, or a
    /// `.gitattributes` that is no plain file, which git would not read.
    InvalidAttributesFile,
    /// The attributes file is past `Attrs.max_file_size`, and git passes it
    /// over.
    AttributesTooLarge,
} || lfslocks.Error || fs.SetTimestampsError || worktree.Error || Repository.LoadWorktreeError;

/// What a pattern says of locks.
pub const Lockable = enum {
    /// What the pattern already has; a new one is not lockable.
    unchanged,
    /// `--lockable`.
    lockable,
    /// `--not-lockable`.
    not_lockable,
};

/// How patterns are tracked.
pub const TrackOptions = struct {
    /// `--lockable` and `--not-lockable`: files a pattern makes lockable are
    /// read-only until the person holds their lock (`locks.fixWriteFlags`),
    /// files it makes not lockable are writable.
    lockable: Lockable = .unchanged,
    /// `--filename`: the patterns are names, and what is special in a
    /// pattern is escaped.
    filenames: bool = false,
    /// The directory whose `.gitattributes` is written, from the top of the
    /// working tree, `""` for the top. A pattern is relative to it.
    directory: []const u8 = "",
    /// What git-lfs would run with, for `GIT_LFS_SET_LOCKABLE_READONLY`.
    environ: *const std.process.Environ.Map,
};

/// What became of the patterns given.
pub const Tracked = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    /// For each pattern, in the order given, whether it was written; one
    /// already tracked so was not: git-lfs's "already supported".
    written: []const bool,
    /// How many files of the index the patterns written reach, which were
    /// given a new time.
    files: usize,

    pub fn deinit(t: *Tracked) void {
        t.gpa.free(t.written);
        t.* = undefined;
    }
};

/// `git lfs track <pattern>...`.
pub fn track(gpa: Allocator, io: Io, repo: *Repository, patterns: []const []const u8, options: TrackOptions) Self.Error!Tracked {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var file: AttributesFile = try .read(a, io, repo, options.directory);

    const written = try gpa.alloc(bool, patterns.len);
    errdefer gpa.free(written);
    var reaching: std.ArrayList(u8) = .empty;
    var attrs = try repo.loadGlobalAttrs(io);
    defer attrs.deinit();
    try file.defineMacros(io, &attrs);
    for (patterns, written) |given, *is| {
        const text = try encoded(a, given, options.filenames);
        is.* = try file.track(a, &attrs, text, options.lockable);
        if (is.*) try reaching.print(a, "{s} filter=lfs\n", .{text});
    }
    if (reaching.items.len == 0) return .{ .gpa = gpa, .written = written, .files = 0 };
    try file.write(a, io);

    const reached = try filesReached(a, io, repo, reaching.items, options.directory);
    const now: Io.File.SetTimestampsOptions = .{ .modify_timestamp = .now };
    for (reached) |path| fs.setTimestamps(io, repo.workDirectory().?, path, now) catch |err| switch (err) {
        // Gone since it was looked for: there is nothing to read again.
        error.FileNotFound => {},
        else => |e| return e,
    };
    switch (options.lockable) {
        .unchanged => {},
        .lockable => _ = try lfslocks.fixWriteFlags(gpa, io, repo, .{ .paths = reached, .environ = options.environ }),
        .not_lockable => _ = try lfslocks.allowWrites(io, repo, reached),
    }
    return .{ .gpa = gpa, .written = written, .files = reached.len };
}

/// Whether a pattern given to `untrack` is tracked no more.
pub const Untracked = enum {
    /// Its lines are gone.
    removed,
    /// No line of the file tracks it.
    not_tracked,
    /// A line names it that sets `filter=lfs` through a macro, which stays:
    /// git-lfs leaves it too.
    tracked_by_macro,
};

/// `git lfs untrack <pattern>...` in the `.gitattributes` of `directory`.
/// A line that says more of the pattern keeps the rest. The files stay as
/// they are, in the working tree and in history. The answers are in the
/// order of `patterns`, and the caller's.
pub fn untrack(gpa: Allocator, io: Io, repo: *Repository, patterns: []const []const u8, directory: []const u8) Self.Error![]Untracked {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var file: AttributesFile = try .read(a, io, repo, directory);
    var attrs = try repo.loadGlobalAttrs(io);
    defer attrs.deinit();
    try file.defineMacros(io, &attrs);

    const out = try gpa.alloc(Untracked, patterns.len);
    errdefer gpa.free(out);
    var changed = false;
    for (patterns, out) |given, *answer| {
        const text = try encoded(a, given, false);
        const removed = try file.untrack(a, text);
        changed = changed or removed;
        const left = try file.state(a, &attrs, text);
        answer.* = if (left != null and left.?.tracked) .tracked_by_macro else if (removed) .removed else .not_tracked;
    }
    if (changed) try file.write(a, io);
    return out;
}

/// A pattern some attributes file gives `filter` or `lockable`.
pub const Entry = struct {
    /// The pattern as the file has it, from the top of the working tree.
    pattern: []const u8,
    /// The file it is in, from the top of the working tree, with `/` on
    /// every system; `info/attributes` is the repository's own, and any
    /// other path the file `core.attributesFile` names.
    source: []const u8,
    /// `filter=lfs`. Without it the pattern keeps its paths out of LFS:
    /// git-lfs's excluded patterns.
    tracked: bool,
    lockable: bool,
};

/// `git lfs track` with no pattern: what the attributes files say.
pub const Listing = struct {
    pub const Error = ErrorNamespace.Error;

    arena: std.heap.ArenaAllocator,
    /// The file that wins first, each file's lines in its order.
    entries: []const Entry,

    pub fn deinit(l: *Listing) void {
        l.arena.deinit();
        l.* = undefined;
    }
};

/// Every pattern the repository's attributes files give `filter` or
/// `lockable`: `info/attributes`, each `.gitattributes` that is tracked or
/// not ignored, and `core.attributesFile`.
pub fn list(gpa: Allocator, io: Io, repo: *Repository) Self.Error!Listing {
    const wt = repo.workDirectory() orelse return error.BareRepository;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var attrs = try repo.loadGlobalAttrs(io);
    defer attrs.deinit();
    {
        var state = try repo.loadWorktree(io, .{ .filters = .none });
        defer state.deinit(io);
        var index = try repo.openIndex(io);
        defer index.deinit();
        var listing = try worktree.list(gpa, io, wt, .{ .index = &index, .db = repo.objectDatabase() }, state.rules());
        defer listing.deinit();
        const name = ".gitattributes";
        for (listing.paths) |path| {
            if (!std.mem.endsWith(u8, path, name)) continue;
            const directory: []const u8 = if (path.len == name.len) "" else if (path[path.len - name.len - 1] == '/') path[0 .. path.len - name.len - 1] else continue;
            const depth: u32 = if (directory.len == 0) 0 else @intCast(std.mem.countScalar(u8, directory, '/') + 1); // a path has far fewer slashes
            // git-lfs reads the working tree's own files and asks no index.
            try attrs.addDirectory(io, .{ .wt = .of(wt), .behind = null }, directory, depth);
        }
    }

    const levels = try a.alloc(*const attributes.Level, attrs.levels.items.len);
    for (attrs.levels.items, levels) |*level, *l| l.* = level;
    std.mem.sortUnstable(*const attributes.Level, levels, {}, winsFirst);
    var entries: std.ArrayList(Entry) = .empty;
    for (levels) |level| for (level.rules) |rule| {
        const said = stateOf(try attrs.expand(a, rule.assignments)) orelse continue;
        try entries.append(a, .{
            .pattern = if (rule.base.len == 0) try a.dupe(u8, rule.text) else try a.print("{s}/{s}", .{ rule.base, std.mem.trimStart(u8, rule.text, "/") }),
            .source = try a.dupe(u8, rule.source),
            .tracked = said.tracked,
            .lockable = said.lockable,
        });
    };
    return .{ .arena = arena, .entries = entries.items };
}

fn winsFirst(_: void, x: *const attributes.Level, y: *const attributes.Level) bool {
    if (x.precedence != y.precedence) return x.precedence > y.precedence;
    return x.number < y.number;
}

/// What a line, or all the lines of one pattern, say of it.
const State = struct {
    tracked: bool,
    lockable: bool,
};

/// `null` where neither `filter` nor `lockable` is spoken of.
fn stateOf(said: attributes.Attributes) ?State {
    const filter = said.get("filter");
    const lockable = said.isSet("lockable");
    if (filter == null and !lockable) return null;
    return .{ .tracked = isLfs(filter), .lockable = lockable };
}

fn isLfs(filter: ?attributes.State) bool {
    const state = filter orelse return false;
    return state == .value and std.mem.eql(u8, state.value, "lfs");
}

/// The files of the index that `lines`, attributes read under `directory`,
/// give `filter=lfs`.
fn filesReached(a: Allocator, io: Io, repo: *Repository, lines: []const u8, directory: []const u8) Error![]const []const u8 {
    const wt = repo.workDirectory().?;
    var attrs: attributes.Attrs = try .init(a, .{ .case_fold = try repo.configuration().getBool("core.ignorecase", false) });
    defer attrs.deinit();
    try attrs.addText(lines, .{ .base = directory, .source = "", .precedence = 1 });
    var index = try repo.openIndex(io);
    defer index.deinit();
    var out: std.ArrayList([]const u8) = .empty;
    for (index.entries.items) |entry| {
        if (entry.mode != .file and entry.mode != .exec) continue;
        if (out.items.len != 0 and std.mem.eql(u8, out.items[out.items.len - 1], entry.path)) continue;
        if (!isLfs((try attrs.lookup(a, entry.path, .file)).get("filter"))) continue;
        if (!try worktree.realLeadingPath(io, wt, entry.path)) continue;
        const found = (try fs.statAt(io, wt, entry.path)) orelse continue;
        if (found.kind != .file) continue;
        try out.append(a, try a.dupe(u8, entry.path));
    }
    return out.items;
}

/// `pattern` as git-lfs writes it to an attributes file: `./` before it
/// left out, its spaces and its `#` escaped, and in a filename what a
/// pattern would read as more than itself.
fn encoded(a: Allocator, pattern: []const u8, filename: bool) Error![]const u8 {
    var text = pattern;
    while (std.mem.cutPrefix(u8, text, "./")) |rest| text = std.mem.trimStart(u8, rest, "/");
    if (text.len == 0 or std.mem.findAny(u8, text, "\x00\t\r\n") != null) return error.InvalidLfsPattern;
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| switch (c) {
        ' ' => try out.appendSlice(a, "[[:space:]]"),
        '#' => try out.appendSlice(a, "\\#"),
        '*', '?', '[', ']', '\\' => {
            if (filename) try out.append(a, '\\');
            try out.append(a, c);
        },
        else => try out.append(a, c),
    };
    return out.items;
}

/// One `.gitattributes`, a line at a time, each with its ending.
const AttributesFile = struct {
    /// The working tree, the repository's to close.
    wt: aegis.own.Unowned(Io.Dir),
    path: []const u8,
    /// At the top of the working tree, where a macro may be defined.
    top: bool,
    lines: std.ArrayList([]const u8),
    /// What a new line ends in: the file's first ending, else git-lfs's for
    /// a new file, CRLF on Windows and where `core.autocrlf` is true.
    /// git-lfs writes the other lines' endings anew; here they stay.
    ending: []const u8,

    fn read(a: Allocator, io: Io, repo: *Repository, directory: []const u8) Error!AttributesFile {
        const wt = repo.workDirectory() orelse return error.BareRepository;
        const path = if (directory.len == 0) ".gitattributes" else blk: {
            var parts = std.mem.splitScalar(u8, directory, '/');
            while (parts.next()) |part| {
                if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..") or std.ascii.eqlIgnoreCase(part, ".git")) return error.InvalidAttributesFile;
            }
            break :blk try a.print("{s}/.gitattributes", .{directory});
        };
        if (!try worktree.realLeadingPath(io, wt, path)) return error.InvalidAttributesFile;
        if (try fs.statAt(io, wt, path)) |found| if (found.kind != .file) return error.InvalidAttributesFile;
        const text = (fs.readFileAlloc(a, io, wt, path, attributes.Attrs.max_file_size) catch |err| switch (err) {
            error.StreamTooLong => return error.AttributesTooLarge,
            else => |e| return e,
        }) orelse "";
        var file: AttributesFile = .{ .wt = .of(wt), .path = path, .top = directory.len == 0, .lines = .empty, .ending = "" };
        var at: usize = 0;
        while (at < text.len) {
            const end = if (std.mem.findScalarPos(u8, text, at, '\n')) |nl| nl + 1 else text.len;
            const line = text[at..end];
            if (file.ending.len == 0 and std.mem.endsWith(u8, line, "\n")) file.ending = if (std.mem.endsWith(u8, line, "\r\n")) "\r\n" else "\n";
            try file.lines.append(a, line);
            at = end;
        }
        if (file.ending.len == 0) file.ending = if (convertsLineEndings(repo.configuration())) "\r\n" else "\n";
        return file;
    }

    /// The macros of the top's file, which any may use, into `attrs`.
    fn defineMacros(file: *const AttributesFile, io: Io, attrs: *attributes.Attrs) Error!void {
        try attrs.addDirectory(io, .{ .wt = file.wt, .behind = null }, "", 0);
    }

    fn parse(file: *const AttributesFile, a: Allocator, line: []const u8) Allocator.Error!?attributes.Line {
        return attributes.Line.parse(a, std.mem.trimEnd(u8, line, "\r\n"), file.top);
    }

    /// The assignments of `line` where its pattern is `text`.
    fn saidOf(file: *const AttributesFile, a: Allocator, line: []const u8, text: []const u8) Allocator.Error!?[]const attributes.Assignment {
        const parsed = try file.parse(a, line) orelse return null;
        if (parsed != .rule or !std.mem.eql(u8, parsed.rule.text, text)) return null;
        return parsed.rule.assignments;
    }

    /// What the file's lines come to for the pattern `text`: of two that
    /// say something the later holds, as for git.
    fn state(file: *const AttributesFile, a: Allocator, attrs: *const attributes.Attrs, text: []const u8) Allocator.Error!?State {
        var all: std.ArrayList(attributes.Assignment) = .empty;
        for (file.lines.items) |line| {
            if (try file.saidOf(a, line, text)) |said| try all.appendSlice(a, said);
        }
        return stateOf(try attrs.expand(a, all.items));
    }

    /// Track `text`; whether the file changed. The last line of the pattern
    /// is rewritten, which is the one that holds, or a line added.
    fn track(file: *AttributesFile, a: Allocator, attrs: *const attributes.Attrs, text: []const u8, wanted: Lockable) Allocator.Error!bool {
        const now = try file.state(a, attrs, text);
        const lockable = switch (wanted) {
            .unchanged => now != null and now.?.lockable,
            .lockable => true,
            .not_lockable => false,
        };
        if (now) |n| if (n.tracked and n.lockable == lockable) return false;

        var line: std.ArrayList(u8) = .empty;
        try line.appendSlice(a, text);
        var at = file.lines.items.len;
        while (at != 0) {
            at -= 1;
            const said = try file.saidOf(a, file.lines.items[at], text) orelse continue;
            for (said) |assignment| if (!isOurs(assignment.name)) try appendAssignment(a, &line, assignment);
            break;
        } else at = file.lines.items.len;
        try line.appendSlice(a, " filter=lfs diff=lfs merge=lfs -text");
        if (lockable) {
            try line.appendSlice(a, " lockable");
        } else if (now != null and now.?.lockable) {
            // An earlier line, or a macro, may still say it.
            try line.appendSlice(a, " -lockable");
            var plain: AttributesFile = file.*;
            plain.lines = try file.lines.clone(a);
            const without = line.items[0 .. line.items.len - " -lockable".len];
            plain.lines.items[at] = without;
            const then = try plain.state(a, attrs, text);
            if (!then.?.lockable) line.shrinkRetainingCapacity(without.len);
        }
        try line.appendSlice(a, file.ending);
        if (at < file.lines.items.len) {
            file.lines.items[at] = line.items;
            return true;
        }
        if (at != 0 and !std.mem.endsWith(u8, file.lines.items[at - 1], "\n")) {
            file.lines.items[at - 1] = try std.mem.concat(a, u8, &.{ file.lines.items[at - 1], file.ending });
        }
        try file.lines.append(a, line.items);
        return true;
    }

    /// Take `text` out of LFS where a line itself says `filter=lfs`; whether
    /// one did.
    fn untrack(file: *AttributesFile, a: Allocator, text: []const u8) Allocator.Error!bool {
        var kept: usize = 0;
        var removed = false;
        for (file.lines.items) |line| {
            file.lines.items[kept] = line;
            kept += 1;
            const said = try file.saidOf(a, line, text) orelse continue;
            for (said) |assignment| {
                if (std.mem.eql(u8, assignment.name, "filter") and isLfs(assignment.state)) break;
            } else continue;
            removed = true;
            var rest: std.ArrayList(u8) = .empty;
            try rest.appendSlice(a, text);
            for (said) |assignment| if (!isOurs(assignment.name)) try appendAssignment(a, &rest, assignment);
            if (rest.items.len == text.len) {
                kept -= 1;
                continue;
            }
            try rest.appendSlice(a, line[std.mem.trimEnd(u8, line, "\r\n").len..]);
            file.lines.items[kept - 1] = rest.items;
        }
        file.lines.shrinkRetainingCapacity(kept);
        return removed;
    }

    fn write(file: *const AttributesFile, a: Allocator, io: Io) Error!void {
        const text = try std.mem.concat(a, u8, file.lines.items);
        try fs.atomicWrite(io, file.wt.get(), file.path, text, .{ .prefix = ".relic-attributes-", .permissions = .destination });
    }
};

/// The attributes a tracked pattern's line sets.
fn isOurs(name: []const u8) bool {
    for ([_][]const u8{ "filter", "diff", "merge", "text", "lockable" }) |ours| {
        if (std.mem.eql(u8, name, ours)) return true;
    }
    return false;
}

fn appendAssignment(a: Allocator, line: *std.ArrayList(u8), assignment: attributes.Assignment) Allocator.Error!void {
    switch (assignment.state) {
        .set => try line.print(a, " {s}", .{assignment.name}),
        .unset => try line.print(a, " -{s}", .{assignment.name}),
        .unspecified => try line.print(a, " !{s}", .{assignment.name}),
        .value => |value| try line.print(a, " {s}={s}", .{ assignment.name, value }),
    }
}

/// Whether git-lfs ends a new file's lines in CRLF: where `core.autocrlf` is
/// `true`, `t` or `1`, and on Windows whatever it says.
fn convertsLineEndings(config: *const config_mod.Config) bool {
    if (config.get("core.autocrlf")) |value| for ([_][]const u8{ "true", "t", "1" }) |yes| {
        if (std.ascii.eqlIgnoreCase(value, yes)) return true;
    };
    return builtin.target.os.tag == .windows;
}
