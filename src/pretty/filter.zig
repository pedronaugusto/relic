//! Which commits a log shows by who made them and what they say: `git
//! log`'s `--author`, `--committer` and `--grep`, with `--all-match`,
//! `--invert-grep` and `-i`, `-E`, `-F` and `-P`.
//!
//! They combine as git's `grep.c` combines them for a log. Several patterns
//! for the author mean any of them, and so for the committer. A commit
//! passes when its author, its committer and its message all do. Of the
//! message any pattern may match, or with `all_match` each must, each on
//! some line; with `invert_message` none may, whatever `all_match` says.
//! A pattern of several lines is a pattern to each.
//!
//! An author or a committer is matched as `Name <email>`, the date left
//! out, under the mailmap where one is given. A message is matched line by
//! line, from the blank line that ends the headers, which is a line of it to
//! git, up to its first NUL, and in `encoding`.

const ErrorNamespace = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const odb_mod = @import("../odb/odb.zig");
const ere = @import("../text.zig").ere;
const line_pattern = @import("../text.zig").line_pattern;
const text_encoding = @import("../text.zig").encoding;
const mailmap_mod = @import("../rev_walk/mailmap.zig");
const walk_mod = @import("../walk/walk.zig");
const pretty = @import("pretty.zig");

const LinePattern = line_pattern.LinePattern;
const Oid = hash.Oid;

/// Errors from compiling the patterns and from looking for them.
pub const Error = line_pattern.Error || line_pattern.FindError || text_encoding.ReencodeError || walk_mod.Error;

/// How a pattern is read: `-G`, `-E`, `-F`, `-P`.
pub const Syntax = line_pattern.Syntax;

/// What the caller brings to match under `-P`. A pattern's index counts the
/// author's patterns, then the committer's, then the message's, each line of
/// one a pattern of its own.
pub const Matcher = line_pattern.Matcher;

/// The patterns. With none at all every commit passes.
pub const Options = struct {
    /// `--author=<pattern>`: any of them.
    author: []const []const u8 = &.{},
    /// `--committer=<pattern>`: any of them.
    committer: []const []const u8 = &.{},
    /// `--grep=<pattern>`, in the message.
    message: []const []const u8 = &.{},
    /// `--all-match`: every one of `message`, not any.
    all_match: bool = false,
    /// `--invert-grep`: none of `message`.
    invert_message: bool = false,
    /// `-i`, for every pattern. ASCII letters fold.
    ignore_case: bool = false,
    /// For every pattern. git reads `grep.patternType` here, as `git grep`
    /// does.
    syntax: Syntax = .basic,
    perl: ?*const Matcher = null,
    /// Who a name and an email stand for: `git log` reads the repository's
    /// (`rev_walk.mailmap.Mailmap.load`) unless `log.mailmap` is false.
    /// `null` takes them as the commit has them.
    mailmap: ?*const mailmap_mod.Mailmap = null,
    /// The encoding the patterns are written in, which the commit is
    /// converted to first: `commit.message.logOutputEncoding`.
    encoding: []const u8 = "UTF-8",
};

/// A commit's bytes, and what else of it a log shows.
pub const Text = struct {
    /// The commit object.
    raw: []const u8,
    /// The commit's notes, in `Options.encoding`, where the log shows them:
    /// lines of the message to git.
    notes: []const u8 = "",
};

/// The patterns, compiled.
pub const Filter = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    author: []Compiled,
    committer: []Compiled,
    message: []Compiled,
    options: Options,

    const Compiled = struct {
        pattern: LinePattern,
        machine: ?ere.Vm,

        fn find(c: *Compiled, line: []const u8) line_pattern.FindError!bool {
            return try c.pattern.find(if (c.machine) |*vm| vm else null, line, false) != null;
        }
    };

    /// Compile the patterns. The filter keeps copies of them; the mailmap
    /// and the matcher stay the caller's and outlive it.
    pub fn init(gpa: Allocator, options: Options) ErrorNamespace.Error!Filter {
        var f: Filter = .{
            .gpa = gpa,
            .arena = .init(gpa),
            .author = &.{},
            .committer = &.{},
            .message = &.{},
            .options = options,
        };
        errdefer f.deinit();
        var index: usize = 0;
        try f.compile(&f.author, options.author, &index);
        try f.compile(&f.committer, options.committer, &index);
        try f.compile(&f.message, options.message, &index);
        f.options.encoding = try f.arena.allocator().dupe(u8, options.encoding);
        // What was compiled stands for these; the caller's may go.
        f.options.author = &.{};
        f.options.committer = &.{};
        f.options.message = &.{};
        return f;
    }

    /// Release everything.
    pub fn deinit(f: *Filter) void {
        for ([_][]Compiled{ f.author, f.committer, f.message }) |list| {
            for (list) |*c| {
                if (c.machine) |*vm| vm.deinit(f.gpa);
                c.pattern.deinit();
            }
        }
        f.arena.deinit();
        f.* = undefined;
    }

    /// The patterns `given` into `field`, a line a pattern, `field` always
    /// the ones compiled so far.
    fn compile(f: *Filter, field: *[]Compiled, given: []const []const u8, index: *usize) ErrorNamespace.Error!void {
        const a = f.arena.allocator();
        var count: usize = 0;
        for (given) |text| count += std.mem.countScalar(u8, text, '\n') + 1;
        const room = try a.alloc(Compiled, count);
        var made: usize = 0;
        for (given) |text| {
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| {
                var pattern: LinePattern = try .compile(f.gpa, try a.dupe(u8, line), .{
                    .syntax = f.options.syntax,
                    .ignore_case = f.options.ignore_case,
                    .perl = f.options.perl,
                    .index = index.*,
                });
                errdefer pattern.deinit();
                room[made] = .{ .pattern = pattern, .machine = try pattern.machine(f.gpa) };
                made += 1;
                index.* += 1;
                field.* = room[0..made];
            }
        }
    }

    /// The next commit of `walk` that passes, or `null` at the end. The
    /// notes are left out; a log that shows them asks `matches` itself.
    pub fn next(f: *Filter, io: Io, walk: *walk_mod.Walk) ErrorNamespace.Error!?walk_mod.Commit {
        while (try walk.next(io)) |commit| {
            if (try f.matchesCommit(io, walk.db, commit.oid)) return commit;
        }
        return null;
    }

    /// Whether commit `oid` passes, its notes left out.
    pub fn matchesCommit(f: *Filter, io: Io, db: *odb_mod.Odb, oid: Oid) ErrorNamespace.Error!bool {
        if (f.author.len + f.committer.len + f.message.len == 0) return true;
        const found = try db.read(io, oid);
        defer db.allocator().free(found.bytes);
        if (found.type != .commit) return error.NotACommit;
        return f.matches(.{ .raw = found.bytes });
    }

    /// Whether the commit passes.
    pub fn matches(f: *Filter, text: Text) ErrorNamespace.Error!bool {
        var arena: std.heap.ArenaAllocator = .init(f.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const whole = (try pretty.reencodeCommit(a, text.raw, f.options.encoding)).bytes;
        const raw = whole[0 .. std.mem.findScalar(u8, whole, 0) orelse whole.len];
        if (!try f.personMatches(a, f.author, raw, "author")) return false;
        if (!try f.personMatches(a, f.committer, raw, "committer")) return false;
        return f.messageMatches(raw[headerEnd(raw)..], text.notes);
    }

    /// Whether any of `patterns` matches the person the `field` header
    /// names, or there are none.
    fn personMatches(f: *const Filter, a: Allocator, patterns: []Compiled, raw: []const u8, field: []const u8) ErrorNamespace.Error!bool {
        if (patterns.len == 0) return true;
        const at = object.findHeader(raw, 0, field) orelse return false;
        const person = try f.shown(a, raw[at.start..at.end]);
        for (patterns) |*c| {
            if (try c.find(person)) return true;
        }
        return false;
    }

    /// What the mailmap changes a header's person to; `null` where it changes
    /// nothing, or the header has no person that can be read.
    fn mapped(mailmap: *const mailmap_mod.Mailmap, value: []const u8) ?mailmap_mod.Identity {
        const who = object.Signature.parse(value) catch return null;
        return mailmap.lookup(who.name, who.email);
    }

    /// `Name <email>` of a header's value, as the mailmap has it: git's
    /// `apply_mailmap_to_header` and `strip_timestamp`.
    fn shown(f: *const Filter, a: Allocator, value: []const u8) Allocator.Error![]const u8 {
        if (f.options.mailmap) |mailmap| if (mapped(mailmap, value)) |as| return a.print("{s} <{s}>", .{ as.name, as.email });
        const end = std.mem.findScalarLast(u8, value, '>') orelse return value;
        return value[0 .. end + 1];
    }

    fn messageMatches(f: *Filter, body: []const u8, notes: []const u8) line_pattern.FindError!bool {
        if (f.message.len == 0) return true;
        const every = f.options.all_match and !f.options.invert_message;
        for (f.message) |*c| {
            const hit = try anyLine(c, body) or try anyLine(c, notes);
            if (every) {
                if (!hit) return false;
            } else if (hit) return !f.options.invert_message;
        }
        return every or f.options.invert_message;
    }

    /// Whether a line of `text` matches; what follows the last newline is a
    /// line where there is anything.
    fn anyLine(c: *Compiled, text: []const u8) line_pattern.FindError!bool {
        var at: usize = 0;
        while (at < text.len) {
            const end = std.mem.findScalarPos(u8, text, at, '\n') orelse text.len;
            if (try c.find(text[at..end])) return true;
            at = end + 1;
        }
        return false;
    }

    /// Where the headers end: the blank line, or the end of the object.
    fn headerEnd(raw: []const u8) usize {
        if (std.mem.startsWith(u8, raw, "\n")) return 0;
        const at = std.mem.find(u8, raw, "\n\n") orelse return raw.len;
        return at + 1;
    }
};
