//! git's configuration files, read losslessly and written back the same way.
//!
//! A file is kept as the lines it was made of, so setting one value rewrites
//! one line and leaves every comment, every blank line and every other value's
//! spelling exactly as it was. That is the difference between a configuration
//! writer a person can live with and one that reformats their file.
//!
//! `includeIf` is not optional. A caller that misses one reads the wrong
//! `core.autocrlf` and therefore writes a different blob than git would.

const ErrorNamespace = @This();
const Self = @This();

// The modules relic's API puts under this one, as `relic.config.<name>`.

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const ctype = @import("../text.zig").ctype;
const shakedown = @import("shakedown");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const fs = @import("../fs/fs.zig");
const passwd = @import("passwd.zig");
const glob_mod = @import("../text.zig").glob;

/// Errors from reading a configuration file.
pub const ParseError = error{
    /// A section header git refuses: a `[` with no `]`, a name holding a
    /// character other than a letter, a digit, `-` or `.`, a space that is
    /// not followed by a quoted subsection, anything but `]` after the
    /// closing quote, or a line break inside the quotes.
    MalformedSectionHeader,
    /// A name holding a character that is not a letter, a digit or `-`, or
    /// one that does not begin with a letter.
    InvalidVariableName,
    /// A quoted value with no closing quote, or an unknown escape.
    MalformedValue,
    /// `include.path` or an `includeIf` nested deeper than the cap.
    IncludeTooDeep,
    /// A file an `includeIf` brings in sets `remote.<name>.url` while a
    /// `hasconfig:remote.*.url:` condition is being decided, which git
    /// refuses: the URLs would decide the very include that sets them.
    RemoteUrlInConditionalInclude,
    /// A value given as `Sources.command` under a name git refuses; see
    /// `checkKey`.
    InvalidKey,
    /// An include path or a `gitdir:./` condition relative to no file: one
    /// given on the command line ("relative config includes must come from
    /// files").
    RelativeIncludeOutsideFile,
} || PathError || aegis.own.ReadFileError;

/// Whether an entry is `remote.<name>.url` with a value: what git's
/// `hasconfig:remote.*.url:` gathers.
fn isRemoteUrl(entry: Entry) bool {
    return entry.has_subsection and entry.value != null and
        std.ascii.eqlIgnoreCase(entry.section, "remote") and std.ascii.eqlIgnoreCase(entry.name, "url");
}

/// Errors from asking for a value in a particular shape.
pub const ValueError = error{
    /// The value was not one of git's boolean spellings.
    NotABoolean,
    /// The value was not a number, with or without a `k`, `m` or `g`.
    NotAnInteger,
    /// The value is a number its setting's type cannot hold: git's "out of
    /// range", which it dies on.
    OutOfRange,
} || Allocator.Error;

/// Errors from expanding a path setting.
pub const PathError = error{
    /// A path whose `~` names no home (none set, or no such user) or that
    /// begins `%(prefix)/`, git's own install directory, which relic has
    /// none of: git's `interpolate_path` gives up on it, and so does this.
    UnexpandablePath,
} || Allocator.Error;

/// Errors from reading a path setting as git's `git_config_pathname` does.
pub const PathSettingError = PathError || error{
    /// The name was written bare, with no `=`: git's "missing value".
    MissingPath,
    /// A path marked `:(optional)` whose stat failed other than by the file
    /// not being there, which git dies on ("could not stat").
    UnstatablePath,
} || Io.Cancelable;

/// One line of a configuration file, in the order the file holds them.
///
/// A `.section` line opens a section; a `.variable` line sets a value; a
/// `.other` line is a comment, a blank line, or anything else, and is copied
/// through untouched.
const Line = struct {
    kind: Kind,
    /// The whole line including its terminator, borrowed from the file's
    /// text or owned by the file after an edit.
    text: []const u8,
    owned: bool = false,
    /// For a `.section` line: the section, lower-cased, and the subsection
    /// as git reads it — a quoted one with its escapes undone, a dotted one
    /// lower-cased. Borrowed from the text or from the file's `names`.
    section: []const u8 = "",
    subsection: []const u8 = "",
    has_subsection: bool = false,
    /// For a `.section` line: the name as spelled before any space, and
    /// whether a quoted subsection followed it. `[Section.Sub]` is spelled
    /// `Section.Sub` and is not quoted; `[remote "origin"]` is spelled
    /// `remote` and is.
    spelled: []const u8 = "",
    quoted: bool = false,
    /// For a `.variable` line: the normalised name, and the span of the
    /// value inside `text`.
    name: []const u8 = "",
    value_start: usize = 0,
    value_end: usize = 0,
    /// Whether the variable had an `=` at all. A bare name means true.
    has_value: bool = false,
    /// For a `.variable` line with a value: the value as git reads it,
    /// quotes removed and escapes applied, borrowed from the text when it
    /// has neither or from the file's `names`.
    value: []const u8 = "",
    /// For a `.variable` line whose include was read: the file it brought
    /// in, whose values stand straight after this line's.
    includes: ?FileId = null,

    const Kind = enum { section, variable, other };

    /// The line breaks git's reader took the end of the file for, which go
    /// before anything written after this line; none for most lines.
    fn missingBreaks(line: Line) []const u8 {
        const missing = switch (line.kind) {
            .variable => (variableEnd(line.text, 0) catch
                aegis.assert.never("a variable's line was read, or written so that it reads back")).missing,
            .section, .other => @intFromBool(!std.mem.endsWith(u8, line.text, "\n")),
        };
        return "\n\n"[0..missing];
    }

    /// Whether this header is `[section.sub]`, git's older spelling, whose
    /// subsection git lower-cases on reading and matches without case when
    /// it looks for the section to add a value to.
    fn legacy(line: Line) bool {
        return line.has_subsection and !line.quoted;
    }

    /// Whether a new value of `split` belongs in the section this header
    /// opens: git's rule when it looks for where to add one.
    fn opensSectionOf(line: Line, split: FullName) bool {
        if (!std.ascii.eqlIgnoreCase(line.section, split.section)) return false;
        const sub = split.subsection orelse return !line.has_subsection;
        if (!line.has_subsection) return false;
        if (line.legacy()) return std.ascii.eqlIgnoreCase(line.subsection, sub);
        return std.mem.eql(u8, line.subsection, sub);
    }

    /// Whether this header is the one `git config --remove-section` names
    /// with `full`: the header as spelled, compared byte for byte, with a
    /// quoted subsection's escapes undone. Neither the section's case nor
    /// the dotted spelling's is folded, which is git's own comparison.
    fn spelledAs(line: Line, full: []const u8) bool {
        if (!line.quoted) return std.mem.eql(u8, line.spelled, full);
        if (!std.mem.startsWith(u8, full, line.spelled)) return false;
        const rest = full[line.spelled.len..];
        if (rest.len == 0 or rest[0] != '.') return false;
        // A dotted name before the quotes, `[a.b "c"]`, reads as the
        // subsection `b.c`: the quoted part is what follows the dotted one.
        const quoted_part = if (std.mem.findScalar(u8, line.spelled, '.')) |dot|
            line.subsection[line.spelled.len - dot ..]
        else
            line.subsection;
        return std.mem.eql(u8, rest[1..], quoted_part);
    }
};

/// Where a value came from, which is what decides precedence when two files
/// set the same name.
pub const Level = enum {
    /// `$(prefix)/etc/gitconfig`, or whatever the caller names.
    system,
    /// `~/.gitconfig` and `$XDG_CONFIG_HOME/git/config`.
    global,
    /// The repository's own `.git/config`.
    local,
    /// `.git/config.worktree`, when `extensions.worktreeConfig` is on.
    worktree,
    /// Values a caller supplied directly, which beat every file.
    command,
};

/// One configuration file, parsed into lines.
/// Which `SourceFile` of a `Config` an entry came from, its place in `files`.
pub const FileId = aegis.id.Id(SourceFile, u32);

pub const SourceFile = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    level: Level,
    /// The path this was read from, for reporting. Owned.
    path: []const u8,
    /// The file's bytes. Owned.
    text: []const u8,
    lines: std.ArrayList(Line),
    /// Whether this file is one `set` may write to.
    writable: bool,
    /// Whether a line of another file brought this one in: its values
    /// stand where that line does, and go with it.
    included: bool = false,
    /// Whether an `includeIf`, directly or through further includes,
    /// brought this file in.
    conditional: bool = false,
    /// Section and subsection names that are not a slice of a line as
    /// written: a lower-cased section, a subsection with its escapes undone.
    names: std.heap.ArenaAllocator.State = .{},

    /// Release the file.
    pub fn deinit(f: *SourceFile) void {
        for (f.lines.items) |line| {
            if (line.owned) f.gpa.free(line.text);
        }
        f.lines.deinit(f.gpa);
        var names = f.names.promote(f.gpa);
        names.deinit();
        f.gpa.free(f.text);
        f.gpa.free(f.path);
        f.* = undefined;
    }

    /// The lower-cased name and the decoded value of a variable line this
    /// file's writer made, `text`, kept in the file's `names`.
    fn readBack(f: *SourceFile, text: []const u8, parsed: VariableLine) Allocator.Error!struct { name: []const u8, value: []const u8 } {
        var names = f.names.promote(f.gpa);
        defer f.names = names.state;
        const value = valueIn(names.allocator(), text[parsed.value_start..parsed.value_end]) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => aegis.assert.never("the writer escapes every value it writes so that it decodes back to itself"),
        };
        return .{ .name = try lowered(names.allocator(), parsed.name), .value = value };
    }

    /// The file's current bytes, after any edits. The result is the caller's.
    pub fn render(f: *const SourceFile) Allocator.Error![]u8 {
        var out: std.Io.Writer.Allocating = .init(f.gpa);
        errdefer out.deinit();
        for (f.lines.items) |line| {
            out.writer.writeAll(line.text) catch return error.OutOfMemory;
        }
        return out.toOwnedSlice();
    }
};

/// One name and value, with where it came from.
pub const Entry = struct {
    /// Lower-case. Empty, with no subsection, for a variable written before
    /// any header, which git reads and no full name reaches.
    section: []const u8,
    /// Case-sensitive, with a quoted subsection's escapes undone. Empty when
    /// there is none, and also for `[section ""]`, which `has_subsection`
    /// tells apart.
    subsection: []const u8,
    /// Whether the header named a subsection at all. git reads
    /// `[section ""]` as a subsection that is empty, and `section..name`
    /// is the only full name that reaches it.
    has_subsection: bool,
    /// Lower-case.
    name: []const u8,
    /// `null` for a bare name, which git reads as true.
    value: ?[]const u8,
    level: Level,
    /// Which `SourceFile` it came from.
    file_index: FileId,
    /// Which line of that file.
    line_index: u32,

    /// Whether this entry is the one `full_name` asks for.
    ///
    /// The section and the variable are compared without case; the
    /// subsection is compared exactly, which is git's rule and the reason
    /// `[remote "Origin"]` and `[remote "origin"]` are two remotes.
    pub fn matches(e: Entry, section: []const u8, subsection: ?[]const u8, name: []const u8) bool {
        if (!std.ascii.eqlIgnoreCase(e.section, section)) return false;
        if (!std.ascii.eqlIgnoreCase(e.name, name)) return false;
        if (subsection) |sub| return e.has_subsection and std.mem.eql(u8, e.subsection, sub);
        return !e.has_subsection;
    }
};

/// What `open` is asked to read, in git's own order.
pub const Sources = struct {
    /// The system file, if any.
    system: ?Path = null,
    /// `$XDG_CONFIG_HOME/git/config` (`~/.config/git/config`), if any: a
    /// global file read before `global`, whose values win over it. Either of
    /// the two that this process may not read counts as not there, as git
    /// counts it; any other file, one they include among them, is an error.
    xdg: ?Path = null,
    /// The global file, if any: `~/.gitconfig`, or `GIT_CONFIG_GLOBAL`.
    global: ?Path = null,
    /// The repository's `.git/config`.
    local: ?Path = null,
    /// `.git/config.worktree`, when `extensions.worktreeConfig` is on.
    worktree: ?Path = null,
    /// Values that beat every file, as `name=value` pairs with the name in
    /// full — `core.autocrlf=input`. Borrowed for the call.
    command: []const []const u8 = &.{},
    /// Values that beat every file, read after `command`, with the name
    /// and value held apart — so a name may hold `=`, as one from
    /// `GIT_CONFIG_PARAMETERS` or `GIT_CONFIG_KEY_<n>` may. Borrowed for
    /// the call.
    pairs: []const Pair = &.{},
    /// The person's home directory, for a path or an `includeIf` condition
    /// beginning `~/`. This package reads no environment, so without it
    /// such a path is refused and such a condition does not hold.
    /// `Locations.sources` fills it.
    home: ?[]const u8 = null,
    /// The person's git directory, `$XDG_CONFIG_HOME/git` or
    /// `~/.config/git`: where the `ignore` and `attributes` files stand
    /// that a repository reads while `core.excludesFile` and
    /// `core.attributesFile` name none (`Config.personalFile`). Without
    /// it neither is read. `Locations.sources` fills it.
    xdg_dir: ?[]const u8 = null,

    /// A name in full and its value; `null` is a bare name, which reads as
    /// true.
    pub const Pair = struct {
        name: []const u8,
        value: ?[]const u8,
    };

    /// A file to read, named relative to a directory.
    pub const Path = struct {
        /// Lent for the call, and by `Config.read` for `isStale`: its
        /// owner keeps and closes it.
        dir: aegis.own.Unowned(Io.Dir),
        sub_path: []const u8,
        /// What the file holds, read as its bytes in place of reading it:
        /// a write about to replace it, checked before it lands. Borrowed
        /// for the call and never kept; a later read reads the file.
        contents: ?[]const u8 = null,
    };
};

/// What an `includeIf` condition needs to know about the repository.
///
/// The caller supplies it, because this package reads no environment and has
/// no opinion about where a repository is. `Repository.open` supplies the
/// first two itself. `Config.open` and `Config.openFile` keep their own
/// copy.
pub const Context = struct {
    /// The absolute path of the `.git` directory, `/`-separated and with
    /// every symbolic link resolved, which is the path git matches first,
    /// for `gitdir:` and `gitdir/i:`. A linked worktree's is its own
    /// administrative directory.
    git_dir: ?[]const u8 = null,
    /// The absolute path the `.git` directory was reached by, `/`-separated
    /// and its symbolic links as they are, which git matches a `gitdir:`
    /// condition against when `git_dir` does not match it.
    git_dir_given: ?[]const u8 = null,
    /// The work tree's absolute path, `/`-separated and with every symbolic
    /// link resolved, for `worktree:` and `worktree/i:`; `null` in a bare
    /// repository, where neither holds.
    work_tree: ?[]const u8 = null,
    /// The branch `HEAD` points at, without `refs/heads/`, for `onbranch:`.
    branch: ?[]const u8 = null,
};

/// How `Config.openFile` reads its file.
pub const FileOptions = struct {
    /// Whose file it is, which every value of it says.
    level: Level,
    /// What its `includeIf` conditions are decided by.
    context: Context = .{},
    /// The person's home directory, as `Sources.home` is.
    home: ?[]const u8 = null,
};

/// How deep `include.path` may nest before it is refused.
pub const max_include_depth: u8 = 10;

/// The largest configuration file read. git reads one whole whatever its
/// size; this bounds what a hostile file can make a reader hold.
pub const max_file_bytes = 1 << 30;

/// A merged view of every configuration file that applies.
///
/// It holds what the files held when they were read. Nothing reads them
/// again on its own: `isStale` says whether any has changed since, and
/// `Repository.refreshConfig` is what reads them again.
pub const Config = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    files: std.ArrayList(SourceFile) = .empty,
    entries: std.ArrayList(Entry) = .empty,
    context: Context = .{},
    /// The bytes `context` and `sources.home` point into, when `open` or
    /// `openFile` copied them.
    context_storage: []u8 = &.{},
    /// `sources.home` with every symbolic link resolved, which is what git
    /// matches a condition's `~/` with; `null` when it cannot be, or when
    /// nothing was opened, and the home as given stands. Owned.
    real_home: ?[]u8 = null,
    /// What `open` was asked to read, kept so the same files can be read
    /// again. The paths and the command-line values are owned; the
    /// directories are the caller's, and stay open while the configuration
    /// may be read again.
    sources: Sources = .{},
    /// Every file a read tried, includes among them and the ones that were
    /// not there, with a digest of the bytes each held.
    read: std.ArrayList(Read) = .empty,
    /// While `open` or `openFile` reads: what it was asked to read, so a
    /// `hasconfig:` condition can read the same files for their URLs.
    plan: ?Plan = null,
    /// The remote URLs every file of the read sets, gathered the first
    /// time a `hasconfig:` condition is decided and dropped when the read
    /// ends. Owned.
    remote_urls: ?[][]u8 = null,
    /// Whether this is the read that gathers `remote_urls`: there every
    /// `hasconfig:` condition holds, and a file an `includeIf` brings in
    /// may not set a remote URL.
    gathering_urls: bool = false,

    /// What one read covers: the type of `plan`, which `open` and
    /// `openFile` set while they read.
    pub const Plan = union(enum) {
        sources: Sources,
        file: struct { path: Sources.Path, level: Level },
    };

    /// One file a read tried.
    pub const Read = struct {
        /// The source's directory, which its owner keeps and closes.
        dir: aegis.own.Unowned(Io.Dir),
        /// Owned.
        sub_path: []const u8,
        /// A digest of what it held; `null` when it was not there.
        digest: ?Digest,
        /// Whether a file closed to this process counts as not there: the
        /// person's own two, and no other.
        may_be_closed: bool = false,

        pub const Digest = [std.crypto.hash.sha2.Sha256.digest_length]u8;

        /// The digest `isStale` compares a file's bytes by.
        pub fn digestOf(bytes: []const u8) Digest {
            var out: Digest = undefined;
            std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
            return out;
        }
    };

    /// An empty configuration, which answers `null` to everything.
    pub fn initEmpty(gpa: Allocator) Config {
        return .{ .gpa = gpa };
    }

    /// Read every source that is there, in git's order: system, then the
    /// XDG file and the global one, then local, then worktree, then the
    /// caller's own values.
    pub fn open(gpa: Allocator, io: Io, sources: Sources, context: Context) Self.ParseError!Config {
        var config: Config = .{ .gpa = gpa };
        errdefer config.deinit();
        try config.keepContext(context, sources.home);
        try config.resolveHome(io);
        try config.keepSources(sources);
        try config.readPlan(io, .{ .sources = sources });
        return config;
    }

    /// Read what `plan` names, with `plan` and the URLs a `hasconfig:`
    /// condition gathers kept only for the read.
    fn readPlan(config: *Config, io: Io, plan: Plan) ParseError!void {
        config.plan = plan;
        defer {
            config.plan = null;
            config.freeRemoteUrls();
        }
        switch (plan) {
            .sources => |sources| {
                if (sources.system) |p| _ = try config.addFile(io, p, .{ .level = .system });
                if (sources.xdg) |p| _ = try config.addFile(io, p, .{ .level = .global, .may_be_closed = true });
                if (sources.global) |p| _ = try config.addFile(io, p, .{ .level = .global, .may_be_closed = true });
                if (sources.local) |p| _ = try config.addFile(io, p, .{ .level = .local, .writable = true });
                if (sources.worktree) |p| _ = try config.addFile(io, p, .{ .level = .worktree, .writable = true });
                if (sources.command.len != 0 or sources.pairs.len != 0) {
                    try config.addCommandValues(io, sources.command, sources.pairs);
                }
            },
            .file => |f| _ = try config.addFile(io, f.path, .{ .level = f.level, .writable = true }),
        }
    }

    fn freeRemoteUrls(config: *Config) void {
        const urls = config.remote_urls orelse return;
        for (urls) |url| config.gpa.free(url);
        config.gpa.free(urls);
        config.remote_urls = null;
    }

    /// Read one file as the whole configuration. What a tool inspecting a
    /// single file wants.
    pub fn openFile(gpa: Allocator, io: Io, path: Sources.Path, options: FileOptions) Self.ParseError!Config {
        var config: Config = .{ .gpa = gpa };
        errdefer config.deinit();
        try config.keepContext(options.context, options.home);
        try config.resolveHome(io);
        try config.readPlan(io, .{ .file = .{ .path = path, .level = options.level } });
        return config;
    }

    /// Parse configuration text with no file behind it.
    pub fn parseText(gpa: Allocator, text: []const u8, level: Level) Self.ParseError!Config {
        var config: Config = .{ .gpa = gpa };
        errdefer config.deinit();
        const owned_text = try gpa.dupe(u8, text);
        const owned_path = gpa.dupe(u8, "<text>") catch |err| {
            gpa.free(owned_text);
            return err;
        };
        try config.indexFile(try config.addParsedFile(owned_path, owned_text, level, false));
        return config;
    }

    /// What a parse that stops at the first error has read.
    pub const Partial = struct {
        /// Every entry before the error, or every entry when there was
        /// none.
        config: Config,
        /// Why the parse stopped short, or `null` when it did not.
        failure: ?ParseError,
    };

    /// Parse `text` as git parses a blob it reads without dying: every
    /// variable before the first error reaches the reader, as git's
    /// callback has seen them by the time its parser gives up.
    pub fn parseTextUntilError(gpa: Allocator, text: []const u8, level: Level) Allocator.Error!Partial {
        var config: Config = .{ .gpa = gpa };
        errdefer config.deinit();
        const owned_text = try gpa.dupe(u8, text);
        const owned_path = gpa.dupe(u8, "<text>") catch |err| {
            gpa.free(owned_text);
            return err;
        };
        var file: SourceFile = .{
            .gpa = gpa,
            .level = level,
            .path = owned_path,
            .text = owned_text,
            .lines = .empty,
            .writable = false,
        };
        var file_owned = false;
        errdefer if (!file_owned) file.deinit();
        var failure: ?ParseError = null;
        {
            var names = file.names.promote(gpa);
            defer file.names = names.state;
            parseLines(gpa, names.allocator(), owned_text, &file.lines) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => |e| failure = e,
            };
        }
        try config.files.append(gpa, file);
        file_owned = true;
        try config.indexFile(FileId.fromRaw(0));
        return .{ .config = config, .failure = failure };
    }

    /// Release everything.
    pub fn deinit(config: *Config) void {
        for (config.files.items) |*f| f.deinit();
        config.files.deinit(config.gpa);
        config.entries.deinit(config.gpa);
        for (config.read.items) |r| config.gpa.free(r.sub_path);
        config.read.deinit(config.gpa);
        const paths = [_]?Sources.Path{ config.sources.system, config.sources.xdg, config.sources.global, config.sources.local, config.sources.worktree };
        for (paths) |maybe| {
            if (maybe) |path| config.gpa.free(path.sub_path);
        }
        if (config.sources.xdg_dir) |dir| config.gpa.free(dir);
        for (config.sources.command) |value| config.gpa.free(value);
        config.gpa.free(config.sources.command);
        for (config.sources.pairs) |pair| {
            config.gpa.free(pair.name);
            if (pair.value) |v| config.gpa.free(v);
        }
        config.gpa.free(config.sources.pairs);
        config.gpa.free(config.context_storage);
        if (config.real_home) |home| config.gpa.free(home);
        config.freeRemoteUrls();
        config.* = undefined;
    }

    /// Copy `context` and `home` into `context_storage`.
    fn keepContext(config: *Config, context: Context, home: ?[]const u8) Allocator.Error!void {
        const parts = [_]?[]const u8{ context.git_dir, context.work_tree, context.branch, home, context.git_dir_given };
        var total: usize = 0;
        for (parts) |part| total += if (part) |p| p.len else 0;
        const storage = try config.gpa.alloc(u8, total);
        var at: usize = 0;
        var kept: [parts.len]?[]const u8 = undefined;
        for (parts, &kept) |part, *out| {
            const p = part orelse {
                out.* = null;
                continue;
            };
            @memcpy(storage[at..][0..p.len], p);
            out.* = storage[at..][0..p.len];
            at += p.len;
        }
        config.context_storage = storage;
        config.context = .{ .git_dir = kept[0], .work_tree = kept[1], .branch = kept[2], .git_dir_given = kept[4] };
        config.sources.home = kept[3];
    }

    /// Find `real_home`. A home that is not there is left as given.
    fn resolveHome(config: *Config, io: Io) (Allocator.Error || Io.Cancelable)!void {
        const home = config.sources.home orelse return;
        var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        const real = fs.realPathFile(io, Io.Dir.cwd(), home, &buffer) catch |err| return switch (err) {
            error.Canceled => error.Canceled,
            else => {},
        };
        config.real_home = try config.gpa.dupe(u8, real);
    }

    /// Copy the files and values of `sources`; its home is `keepContext`'s.
    fn keepSources(config: *Config, sources: Sources) Allocator.Error!void {
        const gpa = config.gpa;
        const fields = [_][]const u8{ "system", "xdg", "global", "local", "worktree" };
        inline for (fields) |field| {
            if (@field(sources, field)) |path| {
                // Copy before publishing even the optional's presence. A
                // fallible struct initializer can write directly into its
                // result location, leaving a partial path for deinit.
                const sub_path = try gpa.dupe(u8, path.sub_path);
                @field(config.sources, field) = .{ .dir = path.dir, .sub_path = sub_path };
            }
        }
        if (sources.xdg_dir) |dir| {
            const copy = try gpa.dupe(u8, dir);
            config.sources.xdg_dir = copy;
        }
        // The temporary owns a copy until it is complete; after the block
        // returns, only Config.deinit owns it, even if the next copy fails.
        config.sources.command = command: {
            const copy = try gpa.alloc([]const u8, sources.command.len);
            var kept: usize = 0;
            errdefer {
                for (copy[0..kept]) |value| gpa.free(value);
                gpa.free(copy);
            }
            for (sources.command) |value| {
                copy[kept] = try gpa.dupe(u8, value);
                kept += 1;
            }
            break :command copy;
        };
        config.sources.pairs = pairs: {
            const copy = try gpa.alloc(Sources.Pair, sources.pairs.len);
            var kept: usize = 0;
            errdefer {
                for (copy[0..kept]) |pair| {
                    gpa.free(pair.name);
                    if (pair.value) |v| gpa.free(v);
                }
                gpa.free(copy);
            }
            for (sources.pairs) |pair| {
                const name = try gpa.dupe(u8, pair.name);
                errdefer gpa.free(name);
                copy[kept] = .{ .name = name, .value = if (pair.value) |v| try gpa.dupe(u8, v) else null };
                kept += 1;
            }
            break :pairs copy;
        };
    }

    /// This configuration with its command-line values replaced by
    /// `command` and `pairs`, every file kept as it was read: no file is
    /// read again but one a `-c include.path` among them names. The sources
    /// it keeps name the new values, so reading them again reads these.
    /// What `Repository.editConfig` publishes.
    pub fn withCommandValues(config: *const Config, io: Io, command: []const []const u8, pairs: []const Sources.Pair) Self.ParseError!Config {
        const gpa = config.gpa;
        var out: Config = .{ .gpa = gpa };
        errdefer out.deinit();
        try out.keepContext(config.context, config.sources.home);
        if (config.real_home) |home| out.real_home = try gpa.dupe(u8, home);
        var sources = config.sources;
        sources.command = command;
        sources.pairs = pairs;
        try out.keepSources(sources);
        for (config.files.items) |file| {
            if (file.level == .command) continue;
            const text = try file.render();
            const path = gpa.dupe(u8, file.path) catch |err| {
                gpa.free(text);
                return err;
            };
            // `addParsedFile` takes both, and its own errdefer frees them.
            const file_index = try out.addParsedFile(path, text, file.level, file.writable);
            const copy = &out.files.items[file_index.raw()];
            copy.included = file.included;
            copy.conditional = file.conditional;
            // The command line's files are the last read, so every file
            // kept has the place it had.
            keepIncludes(file.lines.items, copy.lines.items);
        }
        try out.reindex();
        for (config.read.items) |read| {
            const sub_path = try gpa.dupe(u8, read.sub_path);
            errdefer gpa.free(sub_path);
            try out.read.append(gpa, .{ .dir = read.dir, .sub_path = sub_path, .digest = read.digest, .may_be_closed = read.may_be_closed });
        }
        if (command.len != 0 or pairs.len != 0) {
            out.plan = .{ .sources = sources };
            defer {
                out.plan = null;
                out.freeRemoteUrls();
            }
            try out.addCommandValues(io, command, pairs);
        }
        return out;
    }

    /// Errors from `isStale`.
    pub const IsStaleError = Allocator.Error || aegis.own.ReadFileError;

    /// Whether a file this configuration was read from now holds other
    /// bytes than it did, or is there when it was not, or is gone. Includes
    /// count, and so does an include that was not there when it was read.
    ///
    /// The files are read and compared, which is exact: a stat cannot see a
    /// rewrite of the same size inside the file system's timestamp
    /// resolution, and a configuration is small enough that reading it is
    /// the cheap part. Nothing is parsed and nothing is kept.
    pub fn isStale(config: *const Config, io: Io) IsStaleError!bool {
        for (config.read.items) |r| {
            const now = try readSource(config.gpa, io, .{ .dir = r.dir, .sub_path = r.sub_path }, r.may_be_closed);
            defer if (now) |b| config.gpa.free(b);
            const was = r.digest orelse {
                if (now != null) return true;
                continue;
            };
            const is = now orelse return true;
            if (!std.mem.eql(u8, &was, &Read.digestOf(is))) return true;
        }
        return false;
    }

    /// What the file at `path` holds, or `null` when it is not there; with
    /// `may_be_closed`, one this process may not read is not there either,
    /// as git's `ACCESS_EACCES_OK` has it.
    fn readSource(gpa: Allocator, io: Io, path: Sources.Path, may_be_closed: bool) aegis.own.ReadFileError!?[]u8 {
        return fs.readFileNoDirectory(gpa, io, path.dir.get(), path.sub_path, max_file_bytes) catch |err| {
            if (err == error.AccessDenied and may_be_closed) return null;
            return err;
        };
    }

    /// How `addFile` reads a file.
    const FileRole = struct {
        level: Level,
        writable: bool = false,
        /// `Read.may_be_closed`: of the file itself, never of what it
        /// includes.
        may_be_closed: bool = false,
        depth: u8 = 0,
        /// Whether a line of another file brings it in.
        included: bool = false,
        conditional: bool = false,
    };

    /// Read `path` and what it includes. Its place in `files`, or `null`
    /// when it is not there.
    fn addFile(config: *Config, io: Io, path: Sources.Path, role: FileRole) ParseError!?FileId {
        if (role.depth > max_include_depth) return error.IncludeTooDeep;
        const read = if (path.contents) |bytes|
            try config.gpa.dupe(u8, bytes)
        else
            try readSource(config.gpa, io, path, role.may_be_closed);
        try config.remember(path, read, role.may_be_closed);
        const text = read orelse return null;
        const owned_path = config.gpa.dupe(u8, path.sub_path) catch |err| {
            config.gpa.free(text);
            return err;
        };
        // `addParsedFile` takes both, and its own errdefer frees them.
        const file_index = try config.addParsedFile(owned_path, text, role.level, role.writable);
        const file = &config.files.items[file_index.raw()];
        file.included = role.included;
        file.conditional = role.conditional;
        try config.readVariables(io, path.dir.get(), file_index, role.depth);
        return file_index;
    }

    /// Keep what a read found, so `isStale` can ask again.
    fn remember(config: *Config, path: Sources.Path, read: ?[]const u8, may_be_closed: bool) Allocator.Error!void {
        errdefer if (read) |b| config.gpa.free(b);
        const sub_path = try config.gpa.dupe(u8, path.sub_path);
        errdefer config.gpa.free(sub_path);
        // A digest, not a second copy: an include named many times over is
        // held once, as the file it parsed to.
        const digest = if (read) |b| Read.digestOf(b) else null;
        try config.read.append(config.gpa, .{ .dir = path.dir, .sub_path = sub_path, .digest = digest, .may_be_closed = may_be_closed });
    }

    /// `text` parsed as the next of `files`, its place returned. Nothing of
    /// it is in `entries` yet. Takes `path` and `text`.
    fn addParsedFile(config: *Config, path: []const u8, text: []const u8, level: Level, writable: bool) ParseError!FileId {
        var file: SourceFile = .{
            .gpa = config.gpa,
            .level = level,
            .path = path,
            .text = text,
            .lines = .empty,
            .writable = writable,
        };
        errdefer file.deinit();
        {
            var names = file.names.promote(config.gpa);
            defer file.names = names.state;
            try parseLines(config.gpa, names.allocator(), text, &file.lines);
        }
        try config.files.append(config.gpa, file);
        return FileId.fromRaw(@intCast(config.files.items.len - 1));
    }

    /// The variables of `file_index` appended to `entries` in the order git
    /// reads them, those of a file it includes where the include stands.
    fn indexFile(config: *Config, file_index: FileId) Allocator.Error!void {
        var header: Line = .{ .kind = .section, .text = "" };
        for (config.files.items[file_index.raw()].lines.items, 0..) |line, i| switch (line.kind) {
            .section => header = line,
            .variable => {
                try config.entries.append(config.gpa, config.entryAt(file_index, header, i));
                if (line.includes) |included| try config.indexFile(included);
            },
            .other => {},
        };
    }

    /// The entry of the variable line `i` of `file_index`, under `header`:
    /// before any header, a section line naming nothing.
    fn entryAt(config: *const Config, file_index: FileId, header: Line, i: usize) Entry {
        const file = &config.files.items[file_index.raw()];
        const line = file.lines.items[i];
        return .{
            .section = header.section,
            .subsection = header.subsection,
            .has_subsection = header.has_subsection,
            .name = line.name,
            .value = if (line.has_value) line.value else null,
            .level = file.level,
            .file_index = file_index,
            .line_index = @intCast(i),
        };
    }

    /// Give the lines of a file parsed again the files its lines brought in
    /// before: every variable line of `before` is still in `after`, in the
    /// same order, others perhaps between them.
    fn keepIncludes(before: []const Line, after: []Line) void {
        var at: usize = 0;
        for (before) |line| {
            if (line.kind != .variable) continue;
            while (at < after.len) : (at += 1) {
                const candidate = &after[at];
                if (candidate.kind != .variable or !std.mem.eql(u8, candidate.name, line.name) or
                    candidate.has_value != line.has_value or !std.mem.eql(u8, candidate.value, line.value)) continue;
                candidate.includes = line.includes;
                at += 1;
                break;
            }
        }
    }

    fn addCommandValues(config: *Config, io: Io, values: []const []const u8, pairs: []const Sources.Pair) ParseError!void {
        // A command-line value is `section.name=value` or
        // `section.sub.name=value`; it is turned into a one-line file so it
        // goes through exactly the same parser as everything else. The value
        // is taken as it is, the way `git -c` takes it, so it is written
        // with the quoting a file would need to hold it.
        var text: std.Io.Writer.Allocating = .init(config.gpa);
        errdefer text.deinit();
        const every = try config.gpa.alloc(Sources.Pair, values.len + pairs.len);
        defer config.gpa.free(every);
        for (values, every[0..values.len]) |pair, *out| {
            const eq = std.mem.findScalar(u8, pair, '=');
            out.* = .{ .name = if (eq) |at| pair[0..at] else pair, .value = if (eq) |at| pair[at + 1 ..] else null };
        }
        @memcpy(every[values.len..], pairs);
        for (every) |pair| {
            const full = pair.name;
            const value = pair.value;
            const split = try checkKey(full);
            writeSectionHeader(&text.writer, split) catch return error.OutOfMemory;
            if (value) |v| {
                text.writer.print("\t{s} = ", .{split.name}) catch return error.OutOfMemory;
                writeValue(&text.writer, v) catch return error.OutOfMemory;
                text.writer.writeByte('\n') catch return error.OutOfMemory;
            } else {
                text.writer.print("\t{s}\n", .{split.name}) catch return error.OutOfMemory;
            }
        }
        const owned_text = try text.toOwnedSlice();
        const owned_path = config.gpa.dupe(u8, "<command line>") catch |err| {
            config.gpa.free(owned_text);
            return err;
        };
        const file_index = try config.addParsedFile(owned_path, owned_text, .command, false);
        // `-c include.path=` is followed as git follows it: only to an
        // absolute path or one under `~/`, there being no file for a
        // relative one to be relative to.
        try config.readVariables(io, Io.Dir.cwd(), file_index, 0);
    }

    /// The variables of `file_index`, just parsed, appended to `entries` in
    /// the order git reads them: a file an include brings in is read where
    /// the include stands, so a value written after it wins over the
    /// file's.
    fn readVariables(config: *Config, io: Io, dir: Io.Dir, file_index: FileId, depth: u8) ParseError!void {
        // `files` may move as an include joins it; a file's lines do not.
        const lines = config.files.items[file_index.raw()].lines.items;
        const conditional = config.files.items[file_index.raw()].conditional;
        var header: Line = .{ .kind = .section, .text = "" };
        for (lines, 0..) |*line, i| switch (line.kind) {
            .section => header = line.*,
            .variable => {
                const entry = config.entryAt(file_index, header, i);
                if (conditional and config.gathering_urls and isRemoteUrl(entry)) return error.RemoteUrlInConditionalInclude;
                try config.entries.append(config.gpa, entry);
                line.includes = try config.readInclude(io, dir, entry, depth);
            },
            .other => {},
        };
    }

    /// The file `entry` brings in, read, or `null` when it is no include,
    /// its condition does not hold or the file is not there.
    fn readInclude(config: *Config, io: Io, dir: Io.Dir, entry: Entry, depth: u8) ParseError!?FileId {
        const value = entry.value orelse return null;
        if (!std.ascii.eqlIgnoreCase(entry.name, "path")) return null;
        const level = entry.level;
        var conditional = config.files.items[entry.file_index.raw()].conditional;
        if (std.ascii.eqlIgnoreCase(entry.section, "includeif")) {
            // A `gitdir:./` condition is the including file's
            // directory's, absolute and with its links resolved.
            var dir_buf: [4096]u8 = undefined;
            const including_dir = if (std.mem.find(u8, entry.subsection, ":./") != null)
                try absoluteDirOf(io, dir, config.files.items[entry.file_index.raw()].path, &dir_buf)
            else
                null;
            // A `gitdir:./` pattern needs a file to be relative to.
            if (level == .command and relativeCondition(entry.subsection)) return error.RelativeIncludeOutsideFile;
            if (!try config.includeHolds(io, entry.subsection, including_dir)) return null;
            conditional = true;
        } else if (!std.ascii.eqlIgnoreCase(entry.section, "include")) return null;
        // git's `handle_path_include`: the path expanded, then taken
        // beside the including file unless absolute, and read when it is
        // there. A missing file is skipped; one that cannot be expanded,
        // read or parsed is an error, as git's is.
        const path = try interpolatePath(config.gpa, value, config.sources.home);
        defer config.gpa.free(path);
        if (!std.Io.Dir.path.isAbsolute(path) and level == .command) return error.RelativeIncludeOutsideFile;
        const resolved = try resolveIncludePath(config.gpa, path, config.files.items[entry.file_index.raw()].path);
        defer config.gpa.free(resolved);
        return config.addFile(io, .{ .dir = .of(dir), .sub_path = resolved }, .{ .level = level, .depth = depth + 1, .included = true, .conditional = conditional });
    }

    /// Whether a condition's pattern starts from the including file.
    fn relativeCondition(condition: []const u8) bool {
        const pattern = (pathCondition(condition) orelse return false).pattern;
        return pattern.len >= 2 and pattern[0] == '.' and (pattern[1] == '/' or (builtin.target.os.tag == .windows and pattern[1] == '\\'));
    }

    /// The directory of `sub_path` under `dir`, absolute, links resolved,
    /// `/`-separated; `null` when it cannot be found. A cancel is returned.
    fn absoluteDirOf(io: Io, dir: Io.Dir, sub_path: []const u8, buf: []u8) Io.Cancelable!?[]const u8 {
        const path = fs.realPathFile(io, dir, sub_path, buf) catch |err| return switch (err) {
            error.Canceled => error.Canceled,
            else => null,
        };
        return std.Io.Dir.path.dirnamePosix(path);
    }

    /// An expanded include path: absolute as it is, else beside the
    /// including file. The result is the caller's.
    fn resolveIncludePath(gpa: Allocator, path: []const u8, including_path: []const u8) Allocator.Error![]u8 {
        if (std.Io.Dir.path.isAbsolute(path)) return gpa.dupe(u8, path);
        if (std.Io.Dir.path.dirname(including_path)) |parent| {
            if (parent.len != 0) return gpa.print("{s}/{s}", .{ parent, path });
        }
        return gpa.dupe(u8, path);
    }

    /// Whether an `includeIf` condition holds.
    ///
    /// `gitdir:` and `gitdir/i:` match the `.git` directory against a glob,
    /// with git's own rules: a pattern ending `/` gains `**`, a pattern that
    /// is neither absolute nor `~/` nor `./` gains a leading `**/`, and a
    /// `~/` is the home directory with its symbolic links resolved, as the
    /// `.git` directory's are. One that does not match is tried again on
    /// the path the `.git` directory was reached by.
    /// `worktree:` and `worktree/i:` match the work tree the same way.
    /// `onbranch:` matches the branch `HEAD` is on.
    /// `hasconfig:remote.*.url:` matches every `remote.<name>.url` this
    /// configuration sets, outside the files an `includeIf` brought in, as
    /// a path glob; `open` decides it against the URLs of every file it
    /// reads, as git does, wherever in the read the condition stands.
    pub fn conditionHolds(config: *const Config, condition: []const u8) Self.ParseError!bool {
        return config.conditionHoldsFrom(condition, null);
    }

    /// `conditionHolds` for a condition written in a file whose directory
    /// is `including_dir`, which a `gitdir:./` pattern starts from.
    fn conditionHoldsFrom(config: *const Config, condition: []const u8, including_dir: ?[]const u8) ParseError!bool {
        var buffer: [4096]u8 = undefined;
        const a = config.gpa;
        if (pathCondition(condition)) |path_condition| {
            const paths: [2]?[]const u8 = switch (path_condition.of) {
                .git_dir => .{ config.context.git_dir, config.context.git_dir_given },
                .work_tree => .{ config.context.work_tree, null },
            };
            for (paths) |path| {
                if (try config.pathMatches(path_condition, path orelse continue, including_dir)) return true;
            }
            return false;
        }
        if (std.mem.startsWith(u8, condition, "onbranch:")) {
            const pattern_raw = condition["onbranch:".len..];
            const branch = config.context.branch orelse return false;
            const pattern = if (std.mem.endsWith(u8, pattern_raw, "/"))
                try joinCondition(a, &buffer, &.{ pattern_raw, "**" })
            else
                pattern_raw;
            defer if (pattern.ptr != pattern_raw.ptr and pattern.ptr != &buffer) a.free(pattern);
            return glob_mod.matches(config.gpa, pattern, branch, .{});
        }
        if (std.mem.startsWith(u8, condition, hasconfig_url)) {
            const pattern = condition[hasconfig_url.len..];
            for (config.entries.items) |entry| {
                if (!isRemoteUrl(entry) or config.files.items[entry.file_index.raw()].conditional) continue;
                if (try config.urlMatches(pattern, entry.value.?)) return true;
            }
            return false;
        }
        // Any other condition never holds, which is git's rule for one it
        // does not know.
        return false;
    }

    /// Whether `path` is what the condition's pattern names.
    fn pathMatches(config: *const Config, condition: PathCondition, path: []const u8, including_dir: ?[]const u8) ParseError!bool {
        var buffer: [4096]u8 = undefined;
        const a = config.gpa;
        const case_fold = condition.case_fold;
        const pattern_raw = condition.pattern;
        if (std.mem.startsWith(u8, pattern_raw, "./")) {
            // git's `prepare_include_condition_pattern`: the including
            // file's directory, compared as it is, and the rest of the
            // pattern matched below it.
            const base = including_dir orelse return false;
            if (path.len <= base.len or path[base.len] != '/') return false;
            const same = if (case_fold) std.ascii.eqlIgnoreCase(path[0..base.len], base) else std.mem.eql(u8, path[0..base.len], base);
            if (!same) return false;
            const rest = pattern_raw[2..];
            const rest_pattern = if (std.mem.endsWith(u8, rest, "/"))
                try joinCondition(a, &buffer, &.{ rest, "**" })
            else
                rest;
            defer if (rest_pattern.ptr != rest.ptr and rest_pattern.ptr != &buffer) a.free(rest_pattern);
            return glob_mod.matches(a, rest_pattern, path[base.len + 1 ..], .{ .case_fold = case_fold });
        }
        const pattern = (try config.expandCondition(&buffer, pattern_raw)) orelse return false;
        defer if (pattern.ptr != &buffer) a.free(pattern);
        // Git normalizes expanded patterns to forward slashes on Windows.
        if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, pattern, '\\', '/');
        return glob_mod.matches(a, pattern, path, .{ .case_fold = case_fold });
    }

    const hasconfig_url = "hasconfig:remote.*.url:";

    /// A condition matched against a path: `gitdir:`, `worktree:` and their
    /// `/i` forms, which git decides alike (`include_by_path`).
    const PathCondition = struct {
        of: enum { git_dir, work_tree },
        case_fold: bool,
        pattern: []const u8,
    };

    fn pathCondition(condition: []const u8) ?PathCondition {
        const forms = [_]PathCondition{
            .{ .of = .git_dir, .case_fold = false, .pattern = "gitdir:" },
            .{ .of = .git_dir, .case_fold = true, .pattern = "gitdir/i:" },
            .{ .of = .work_tree, .case_fold = false, .pattern = "worktree:" },
            .{ .of = .work_tree, .case_fold = true, .pattern = "worktree/i:" },
        };
        for (forms) |form| {
            const pattern = std.mem.cutPrefix(u8, condition, form.pattern) orelse continue;
            return .{ .of = form.of, .case_fold = form.case_fold, .pattern = pattern };
        }
        return null;
    }

    /// `conditionHolds` during a read, where `hasconfig:` is decided
    /// against the URLs every file of the read sets: git's
    /// `include_by_remote_url`. The first such condition reads the same
    /// files again to gather them, with every `hasconfig:` holding.
    fn includeHolds(config: *Config, io: Io, condition: []const u8, including_dir: ?[]const u8) ParseError!bool {
        if (!std.mem.startsWith(u8, condition, hasconfig_url)) return config.conditionHoldsFrom(condition, including_dir);
        if (config.gathering_urls) return true;
        const plan = config.plan orelse return config.conditionHolds(condition);
        if (config.remote_urls == null) config.remote_urls = try config.gatherRemoteUrls(io, plan);
        const pattern = condition[hasconfig_url.len..];
        for (config.remote_urls.?) |url| {
            if (try config.urlMatches(pattern, url)) return true;
        }
        return false;
    }

    fn gatherRemoteUrls(config: *const Config, io: Io, plan: Plan) ParseError![][]u8 {
        var gathering: Config = .{ .gpa = config.gpa, .context = config.context, .sources = .{ .home = config.sources.home }, .real_home = config.real_home, .gathering_urls = true };
        defer {
            gathering.context = .{};
            gathering.sources.home = null;
            gathering.real_home = null;
            gathering.deinit();
        }
        try gathering.readPlan(io, plan);
        var urls: std.ArrayList([]u8) = .empty;
        errdefer {
            for (urls.items) |url| config.gpa.free(url);
            urls.deinit(config.gpa);
        }
        for (gathering.entries.items) |entry| {
            if (!isRemoteUrl(entry) or gathering.files.items[entry.file_index.raw()].conditional) continue;
            const url = try config.gpa.dupe(u8, entry.value.?);
            urls.append(config.gpa, url) catch |err| {
                config.gpa.free(url);
                return err;
            };
        }
        return urls.toOwnedSlice(config.gpa);
    }

    fn urlMatches(config: *const Config, pattern: []const u8, url: []const u8) Allocator.Error!bool {
        return glob_mod.matches(config.gpa, pattern, url, .{});
    }

    fn expandCondition(config: *const Config, buffer: []u8, pattern_raw: []const u8) Allocator.Error!?[]u8 {
        // git's `prepare_include_condition_pattern`: the pattern through
        // `interpolate_path` with the home's real path, kept as it is where
        // that gives up.
        const expanded: ?[]u8 = if (pattern_raw.len != 0 and pattern_raw[0] == '~')
            interpolatePath(config.gpa, pattern_raw, config.real_home orelse config.sources.home) catch |err| switch (err) {
                error.UnexpandablePath => null,
                error.OutOfMemory => return error.OutOfMemory,
            }
        else
            null;
        defer if (expanded) |e| config.gpa.free(e);
        const pattern = expanded orelse pattern_raw;
        const suffix = if (std.mem.endsWith(u8, pattern, "/")) "**" else "";
        if (expanded != null) {
            const joined = try joinCondition(config.gpa, buffer, &.{ "", pattern, suffix });
            return joined;
        }
        const prefix = if (!std.mem.startsWith(u8, pattern, "/") and !std.mem.startsWith(u8, pattern, "**") and
            !(pattern.len >= 2 and pattern[1] == ':')) "**/" else "";
        const joined = try joinCondition(config.gpa, buffer, &.{ prefix, pattern, suffix });
        return joined;
    }

    // Common conditions use caller scratch; long conditions allocate rather
    // than silently becoming non-matches.
    inline fn joinCondition(a: Allocator, buffer: []u8, parts: anytype) Allocator.Error![]u8 {
        const size = if (parts.len == 3)
            // Prefix and suffix have bounded lengths in the common case.
            // Add them together before adding the potentially long pattern.
            std.math.add(usize, std.math.add(usize, parts[0].len, parts[2].len) catch return error.OutOfMemory, parts[1].len) catch return error.OutOfMemory
        else size: {
            var total: usize = 0;
            inline for (parts.*) |part| total = std.math.add(usize, total, part.len) catch return error.OutOfMemory;
            break :size total;
        };
        const out = if (size <= buffer.len) buffer[0..size] else try a.alloc(u8, size);
        var at: usize = 0;
        inline for (parts.*) |part| {
            @memcpy(out[at..][0..part.len], part);
            at += part.len;
        }
        return out;
    }

    /// The value of `full_name`, or `null`.
    ///
    /// The last value in the last file that sets it wins, which is git's
    /// rule. A bare name — one written with no `=` — reads as the empty
    /// string here and as true from `getBool`.
    pub fn get(config: *const Config, full_name: []const u8) ?[]const u8 {
        const split = splitFullName(full_name) orelse return null;
        var found: ?[]const u8 = null;
        for (config.entries.items) |entry| {
            if (!entry.matches(split.section, split.subsection, split.name)) continue;
            found = entry.value orelse "";
        }
        return found;
    }

    /// The last entry setting `full_name`, or `null`.
    ///
    /// A caller that needs to tell a bare name from an empty value, or that
    /// wants to know which file and line decided, asks here.
    pub fn find(config: *const Config, full_name: []const u8) ?Entry {
        const split = splitFullName(full_name) orelse return null;
        var found: ?Entry = null;
        for (config.entries.items) |entry| {
            if (!entry.matches(split.section, split.subsection, split.name)) continue;
            found = entry;
        }
        return found;
    }

    /// Every entry setting any of `full_names`, oldest first: for a reader
    /// that takes each value as git's config callback does -- refusing a bad
    /// one wherever it is, the last good one deciding -- and for names git
    /// reads as one setting, such as `core.commentChar` and
    /// `core.commentString`, or `merge.log` and its old name
    /// `merge.summary`.
    pub fn iterate(config: *const Config, full_names: []const []const u8) Iterator {
        return .{ .entries = config.entries.items, .names = full_names };
    }

    /// The entries `iterate` names, in the order git reads them.
    pub const Iterator = struct {
        entries: []const Entry,
        names: []const []const u8,
        at: usize = 0,

        pub fn next(it: *Iterator) ?Entry {
            while (it.at < it.entries.len) {
                const entry = it.entries[it.at];
                it.at += 1;
                for (it.names) |full_name| {
                    const split = splitFullName(full_name) orelse continue;
                    if (entry.matches(split.section, split.subsection, split.name)) return entry;
                }
            }
            return null;
        }
    };

    /// Which file and line last set `full_name`, as a path and a one-based
    /// line number. `null` when it is not set.
    pub fn origin(config: *const Config, full_name: []const u8) ?struct { path: []const u8, line: u32, level: Level } {
        const entry = config.find(full_name) orelse return null;
        return .{
            .path = config.files.items[entry.file_index.raw()].path,
            .line = entry.line_index + 1,
            .level = entry.level,
        };
    }

    /// Every value of `full_name`, oldest first. The result is the caller's;
    /// the slices borrow the configuration.
    pub fn all(config: *const Config, full_name: []const u8) Allocator.Error![][]const u8 {
        const split = splitFullName(full_name) orelse return &.{};
        var out: std.ArrayList([]const u8) = .empty;
        errdefer out.deinit(config.gpa);
        for (config.entries.items) |entry| {
            if (!entry.matches(split.section, split.subsection, split.name)) continue;
            try out.append(config.gpa, entry.value orelse "");
        }
        return out.toOwnedSlice(config.gpa);
    }

    /// The last entry setting `full_name` where the repository cannot set
    /// it: the system, global and command-line values, which git's
    /// `git_protected_config` reads for a setting that runs a program on
    /// the repository's behalf.
    pub fn findProtected(config: *const Config, full_name: []const u8) ?Entry {
        const split = splitFullName(full_name) orelse return null;
        var found: ?Entry = null;
        for (config.entries.items) |entry| {
            if (entry.level == .local or entry.level == .worktree) continue;
            if (!entry.matches(split.section, split.subsection, split.name)) continue;
            found = entry;
        }
        return found;
    }

    /// Whether `full_name` is set at all.
    pub fn has(config: *const Config, full_name: []const u8) bool {
        return config.get(full_name) != null;
    }

    /// The value of `full_name` as a boolean, or `fallback` when it is not
    /// set.
    ///
    /// git's spellings: `true`, `yes`, `on`, `1` and a bare name are true;
    /// `false`, `no`, `off`, `0` and the empty string are false.
    pub fn getBool(config: *const Config, full_name: []const u8, fallback: bool) Self.ValueError!bool {
        const entry = config.find(full_name) orelse return fallback;
        // A name written with no `=` at all is true; a name written with an
        // `=` and nothing after it is false. git makes that distinction and
        // `core.bare` in a bare repository relies on it.
        const value = entry.value orelse return true;
        return parseBool(value);
    }

    /// The value of `full_name` as a `T`, or `fallback`: git's
    /// `git_config_int`, `git_config_ulong` and `git_config_int64` by `T`
    /// (`c_int`, `c_ulong`, `i64`), each setting read as the type git reads
    /// it with (`parseInteger`).
    pub fn getInt(config: *const Config, comptime T: type, full_name: []const u8, fallback: T) Self.ValueError!T {
        const value = config.get(full_name) orelse return fallback;
        return parseInteger(T, value);
    }

    /// The value of `full_name` as a path, as git's config callback reads
    /// a path setting: every value in order through `pathSetting` against
    /// `Sources.home` and `base`, a bad one refused wherever it stands, the
    /// last deciding (`null` when it is an `:(optional)` file that is not
    /// there). `base` is where a relative path is found from: git's working
    /// directory, the working tree's top, else the git directory. The
    /// result is the caller's.
    pub fn getPath(config: *const Config, gpa: Allocator, io: Io, base: Io.Dir, full_name: []const u8) PathSettingError!?[]u8 {
        var found: ?[]u8 = null;
        errdefer if (found) |path| gpa.free(path);
        var it = config.iterate(&.{full_name});
        while (it.next()) |entry| {
            const path = try pathSetting(gpa, io, base, config.sources.home, entry.value);
            if (found) |old| gpa.free(old);
            found = path;
        }
        return found;
    }

    /// A file of the person's own that a setting names, and that git looks
    /// for in `Sources.xdg_dir` where the setting gives no path.
    pub const PersonalFile = enum {
        /// `core.excludesFile`, or `ignore`.
        excludes,
        /// `core.attributesFile`, or `attributes`.
        attributes,
    };

    /// The path of `file`, as `getPath` gives its setting's, or its default,
    /// as git's `xdg_config_home` does. `null` for an empty setting, which
    /// names no file and has no default stand in for it, and without an
    /// `xdg_dir`. The result is the caller's.
    pub fn personalFile(config: *const Config, gpa: Allocator, io: Io, base: Io.Dir, file: PersonalFile) PathSettingError!?[]u8 {
        const full_name, const default_name = switch (file) {
            .excludes => .{ "core.excludesfile", "ignore" },
            .attributes => .{ "core.attributesfile", "attributes" },
        };
        if (try config.getPath(gpa, io, base, full_name)) |path| {
            if (path.len != 0) return path;
            gpa.free(path);
            return null;
        }
        const dir = config.sources.xdg_dir orelse return null;
        return try fs.beneath(gpa, dir, default_name);
    }

    /// Every subsection name under `section`, in order and without
    /// duplicates. The result is the caller's; the slices borrow the
    /// configuration.
    ///
    /// This is how a caller lists the remotes, or the branches with an
    /// upstream, without knowing their names in advance.
    pub fn subsections(config: *const Config, gpa: Allocator, section: []const u8) Allocator.Error![][]const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        errdefer out.deinit(gpa);
        for (config.entries.items) |entry| {
            if (!std.ascii.eqlIgnoreCase(entry.section, section)) continue;
            if (entry.subsection.len == 0) continue;
            var already = false;
            for (out.items) |seen| {
                if (std.mem.eql(u8, seen, entry.subsection)) {
                    already = true;
                    break;
                }
            }
            if (!already) try out.append(gpa, entry.subsection);
        }
        return out.toOwnedSlice(gpa);
    }

    /// Errors from changing a value.
    pub const SetError = error{
        /// No source was opened that may be written to.
        NoWritableSource,
        /// A name git refuses to write; see `checkKey`.
        InvalidKey,
    } || Allocator.Error;

    /// Set `full_name` to `value` in the writable file, keeping every
    /// comment and every other line exactly as it was.
    ///
    /// An existing value's line is rewritten in place. A new value is
    /// appended to the end of its section, or a new section is appended to
    /// the end of the file. Nothing else in the file moves.
    pub fn set(config: *Config, full_name: []const u8, value: []const u8) SetError!void {
        const file_index = config.writableFileIndex() orelse return error.NoWritableSource;
        return config.setInFile(file_index, .{ .name = full_name, .value = value }, false);
    }

    /// `set`, in the first writable file read at `level` rather than the
    /// last writable one.
    ///
    /// A repository with `extensions.worktreeConfig` on has two writable
    /// files, and a value git keeps in `.git/config` — a submodule's url,
    /// say — belongs in the first of them whichever is last.
    pub fn setIn(config: *Config, level: Level, full_name: []const u8, value: []const u8) SetError!void {
        const file_index = config.writableFileAt(level) orelse return error.NoWritableSource;
        return config.setInFile(file_index, .{ .name = full_name, .value = value }, false);
    }

    /// `git config --add`: a new setting of `full_name` in the first
    /// writable file read at `level`, where `setIn` puts a new one, every
    /// setting already there kept.
    pub fn addIn(config: *Config, level: Level, full_name: []const u8, value: []const u8) SetError!void {
        const file_index = config.writableFileAt(level) orelse return error.NoWritableSource;
        return config.setInFile(file_index, .{ .name = full_name, .value = value }, true);
    }

    /// A value and what takes its place.
    pub const Replacement = struct { old: []const u8, new: []const u8 };

    /// `git config --fixed-value <name> <new> <old>`: every setting of
    /// `full_name` whose value is `old`, byte for byte, given the value `new`
    /// where it stands, in the first writable file read at `level`. Where
    /// none is `old`, nothing changes.
    pub fn replaceIn(config: *Config, level: Level, full_name: []const u8, values: Replacement) SetError!void {
        const file_index = config.writableFileAt(level) orelse return error.NoWritableSource;
        const split = try checkKey(full_name);
        const file = &config.files.items[file_index.raw()];
        var in_section = false;
        for (file.lines.items, 0..) |line, i| switch (line.kind) {
            .section => in_section = line.opensSectionOf(split) and std.mem.eql(u8, line.subsection, split.subsection orelse ""),
            .variable => {
                if (!in_section or !line.has_value or !std.ascii.eqlIgnoreCase(line.name, split.name)) continue;
                if (std.mem.eql(u8, line.value, values.old)) try config.rewriteLine(file, i, values.new);
            },
            .other => {},
        };
        return config.reindex();
    }

    const Setting = struct { name: []const u8, value: []const u8 };

    fn setInFile(config: *Config, file_index: FileId, setting: Setting, add: bool) SetError!void {
        const full_name = setting.name;
        const value = setting.value;
        const split = try checkKey(full_name);
        const file = &config.files.items[file_index.raw()];

        // The last matching line wins on read, so that is the one to change.
        // A new value goes where git puts one: after the last variable of
        // the last section it belongs in, or straight after that section's
        // header when it has none. A comment or a blank line does not move
        // that point, which keeps a trailing blank line where the person who
        // wrote it put it.
        var target: ?usize = null;
        var insert_at: ?usize = null;
        var in_section = false;
        var same_key_section = false;
        for (file.lines.items, 0..) |line, i| {
            switch (line.kind) {
                .section => {
                    in_section = line.opensSectionOf(split);
                    if (in_section) insert_at = i + 1;
                    same_key_section = in_section and
                        std.mem.eql(u8, line.subsection, split.subsection orelse "");
                },
                .variable => {
                    if (!in_section) continue;
                    insert_at = i + 1;
                    // `[a.b]` takes a new `a.B.x` as git does, but only an
                    // exact subsection is the same key.
                    if (!add and same_key_section and std.ascii.eqlIgnoreCase(line.name, split.name)) target = i;
                },
                .other => {},
            }
        }

        if (target) |i| {
            try config.rewriteLine(file, i, value);
            return config.reindex();
        }

        var text: std.Io.Writer.Allocating = .init(config.gpa);
        errdefer text.deinit();
        text.writer.print("\t{s} = ", .{split.name}) catch return error.OutOfMemory;
        writeValue(&text.writer, value) catch return error.OutOfMemory;
        text.writer.writeByte('\n') catch return error.OutOfMemory;
        const new_text = try text.toOwnedSlice();
        const parsed = parseVariableLine(new_text) catch
            aegis.assert.never("checkKey passed the name and writeValue closes every quote it opens");
        // The line reads back as the variable written, its value running to
        // the newline: writeValue quotes any space it would otherwise lose.
        aegis.assert.invariant(parsed.has_value, "a written line reads back with a value");
        aegis.assert.invariant(std.ascii.eqlIgnoreCase(parsed.name, split.name), "a written line reads back as the variable written");
        aegis.assert.invariant(parsed.value_end == new_text.len - 1, "a written value runs to the newline");
        const read = blk: {
            errdefer config.gpa.free(new_text);
            break :blk try file.readBack(new_text, parsed);
        };
        const new_line: Line = .{
            .kind = .variable,
            .text = new_text,
            .owned = true,
            .name = read.name,
            .value_start = parsed.value_start,
            .value_end = parsed.value_end,
            .has_value = true,
            .value = read.value,
        };
        {
            errdefer config.gpa.free(new_text);
            try file.lines.ensureUnusedCapacity(config.gpa, 3);
        }
        const at = insert_at orelse file.lines.items.len;
        // git ends the line before with a newline when it has none, which a
        // header followed by a comment, or a file's last line, may lack.
        const missing = if (at > 0) file.lines.items[at - 1].missingBreaks() else "";
        if (missing.len != 0) {
            file.lines.insertAssumeCapacity(at, .{ .kind = .other, .text = missing });
            return config.insertNew(file, at + 1, split, insert_at != null, new_line);
        }
        return config.insertNew(file, at, split, insert_at != null, new_line);
    }

    /// Give the variable on line `i` the value `value`, the rest of its line
    /// kept as it is. The entries are read again by the caller.
    fn rewriteLine(config: *Config, file: *SourceFile, i: usize, value: []const u8) SetError!void {
        const line = &file.lines.items[i];
        const escaped = try escapeValue(config.gpa, value);
        defer config.gpa.free(escaped);
        const replacement = if (line.has_value)
            try config.gpa.print("{s}{s}{s}", .{
                line.text[0..line.value_start],
                escaped,
                line.text[line.value_end..],
            })
        else blk: {
            var name_start: usize = 0;
            while (name_start < line.text.len and ctype.isSpace(line.text[name_start])) name_start += 1;
            const name_end = name_start + line.name.len;
            break :blk try config.gpa.print("{s} = {s}{s}", .{
                line.text[0..name_end],
                escaped,
                line.text[name_end..],
            });
        };
        const parsed = parseVariableLine(replacement) catch
            aegis.assert.never("the name was read from this line and the escaped value closes every quote it opens");
        // The line reads back as the variable it replaced, with a value.
        aegis.assert.invariant(parsed.has_value, "a replaced line reads back with a value");
        aegis.assert.invariant(std.ascii.eqlIgnoreCase(parsed.name, line.name), "a replaced line reads back as the variable it replaced");
        const read = blk: {
            errdefer config.gpa.free(replacement);
            break :blk try file.readBack(replacement, parsed);
        };
        if (line.owned) config.gpa.free(line.text);
        line.text = replacement;
        line.owned = true;
        // A lowercase name may borrow the text of its line. Transfer
        // it with the replacement, before the old text is released.
        line.name = read.name;
        line.value_start = parsed.value_start;
        line.value_end = parsed.value_end;
        line.has_value = parsed.has_value;
        line.value = read.value;
    }

    /// Put a new variable line at `at`, under a new header when no section
    /// it belongs in exists. Capacity for both is reserved.
    fn insertNew(config: *Config, file: *SourceFile, at: usize, split: FullName, section_exists: bool, new_line: Line) SetError!void {
        if (section_exists) {
            file.lines.insertAssumeCapacity(at, new_line);
            return config.reindex();
        }
        var header_text: std.Io.Writer.Allocating = .init(config.gpa);
        defer header_text.deinit();
        writeSectionHeader(&header_text.writer, split) catch {
            config.gpa.free(new_line.text);
            return error.OutOfMemory;
        };
        const header = header_text.toOwnedSlice() catch {
            config.gpa.free(new_line.text);
            return error.OutOfMemory;
        };
        var names = file.names.promote(config.gpa);
        defer file.names = names.state;
        const parsed = parseSectionHeader(names.allocator(), header, 0) catch |err| {
            config.gpa.free(header);
            config.gpa.free(new_line.text);
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => aegis.assert.never("checkKey let through only what writes as a header"),
            };
        };
        file.lines.appendAssumeCapacity(.{
            .kind = .section,
            .text = header,
            .owned = true,
            .section = parsed.section,
            .subsection = parsed.subsection,
            .has_subsection = parsed.has_subsection,
            .spelled = parsed.spelled,
            .quoted = parsed.quoted,
        });
        file.lines.appendAssumeCapacity(new_line);
        return config.reindex();
    }

    /// Remove every setting of `full_name` from the writable file, keeping
    /// everything else exactly as it was.
    pub fn unset(config: *Config, full_name: []const u8) SetError!void {
        const file_index = config.writableFileIndex() orelse return error.NoWritableSource;
        return config.unsetInFile(file_index, full_name, null);
    }

    /// `unset`, in the first writable file read at `level`.
    pub fn unsetIn(config: *Config, level: Level, full_name: []const u8) SetError!void {
        const file_index = config.writableFileAt(level) orelse return error.NoWritableSource;
        return config.unsetInFile(file_index, full_name, null);
    }

    /// `git config --fixed-value --unset-all <name> <value>`: every setting
    /// of `full_name` whose value is `value`, byte for byte, out of the
    /// first writable file read at `level`.
    pub fn unsetValueIn(config: *Config, level: Level, full_name: []const u8, value: []const u8) SetError!void {
        const file_index = config.writableFileAt(level) orelse return error.NoWritableSource;
        return config.unsetInFile(file_index, full_name, value);
    }

    fn unsetInFile(config: *Config, file_index: FileId, full_name: []const u8, only: ?[]const u8) SetError!void {
        const split = try checkKey(full_name);
        const file = &config.files.items[file_index.raw()];

        const lines = file.lines.items;
        const doomed = try config.gpa.alloc(bool, lines.len);
        defer config.gpa.free(doomed);
        @memset(doomed, false);
        var section: Line = .{ .kind = .other, .text = "" };
        for (lines, 0..) |line, i| switch (line.kind) {
            .section => section = line,
            .variable => {
                const entry: Entry = .{
                    .section = section.section,
                    .subsection = section.subsection,
                    .has_subsection = section.has_subsection,
                    .name = line.name,
                    .value = null,
                    .level = file.level,
                    .file_index = file_index,
                    .line_index = @intCast(i),
                };
                const value_matches = if (only) |wanted| line.has_value and std.mem.eql(u8, line.value, wanted) else true;
                doomed[i] = section.kind == .section and value_matches and entry.matches(split.section, split.subsection, split.name);
            },
            .other => {},
        };
        emptiedSections(lines, split, doomed);
        var i = lines.len;
        while (i > 0) {
            i -= 1;
            if (!doomed[i]) continue;
            if (file.lines.items[i].owned) config.gpa.free(file.lines.items[i].text);
            _ = file.lines.orderedRemove(i);
        }
        try config.reindex();
    }

    /// git's `maybe_remove_section`: a section of the key whose every
    /// setting goes goes too, header and blank lines, unless a comment is
    /// in it or between it and the setting before it.
    fn emptiedSections(lines: []const Line, split: FullName, doomed: []bool) void {
        for (lines, 0..) |header, h| {
            if (header.kind != .section or !header.opensSectionOf(split)) continue;
            var end = h + 1;
            var removed = false;
            const whole = while (end < lines.len and lines[end].kind != .section) : (end += 1) {
                switch (lines[end].kind) {
                    .variable => if (doomed[end]) {
                        removed = true;
                    } else break false,
                    .other => if (isComment(lines[end].text)) break false,
                    .section => aegis.assert.never("the loop stops at the next section"),
                }
            } else true;
            if (!whole or !removed) continue;
            var begin = h;
            while (begin > 0 and lines[begin - 1].kind == .other) : (begin -= 1) {
                if (isComment(lines[begin - 1].text)) break;
            } else {
                for (begin..end) |k| doomed[k] = true;
            }
        }
    }

    fn isComment(text: []const u8) bool {
        const trimmed = std.mem.trimStart(u8, text, " \t");
        return trimmed.len != 0 and (trimmed[0] == '#' or trimmed[0] == ';');
    }

    /// Remove every `[section "subsection"]` from the first writable file
    /// read at `level`, with every line up to the next section header —
    /// comments included, which is what `git config --remove-section`
    /// takes. Returns whether there was one.
    ///
    /// The header is matched as git matches it: as spelled, so `Submodule`
    /// is not `submodule` here although it is when a value is read, and
    /// `[a.b]` answers to the section `a` with the subsection `b`.
    pub fn removeSectionIn(config: *Config, level: Level, section: []const u8, subsection: ?[]const u8) SetError!bool {
        const file_index = config.writableFileAt(level) orelse return error.NoWritableSource;
        const file = &config.files.items[file_index.raw()];
        const full = if (subsection) |sub|
            try config.gpa.print("{s}.{s}", .{ section, sub })
        else
            try config.gpa.dupe(u8, section);
        defer config.gpa.free(full);
        var removing = false;
        var removed = false;
        var i: usize = 0;
        while (i < file.lines.items.len) {
            const line = file.lines.items[i];
            if (line.kind == .section) removing = line.spelledAs(full);
            if (removing) {
                if (line.owned) config.gpa.free(line.text);
                _ = file.lines.orderedRemove(i);
                removed = true;
                continue;
            }
            i += 1;
        }
        try config.reindex();
        return removed;
    }

    /// Whether the first writable file read at `level` has a header that
    /// both `removeSectionIn` and `renameSectionIn` find by `full`, a full
    /// name, `remote.origin`. As spelled, so `[Remote "origin"]` is none;
    /// and as git finds one to edit, so none is a header that does not
    /// begin its line, after another one or a byte-order mark, or whose
    /// name has a `]` in it.
    pub fn hasSectionIn(config: *const Config, level: Level, full: []const u8) bool {
        const file_index = config.writableFileAt(level) orelse return false;
        var begins_line = true;
        for (config.files.items[file_index.raw()].lines.items) |line| {
            if (begins_line and line.kind == .section and line.spelledAs(full)) {
                var i: usize = 0;
                while (i < line.text.len and ctype.isSpace(line.text[i])) i += 1;
                if (sectionNameMatch(line.text[i..], full) != 0) return true;
            }
            begins_line = std.mem.endsWith(u8, line.text, "\n");
        }
        return false;
    }

    /// What the file read at `level` held, byte for byte, one it includes
    /// aside: empty where there was none. Borrowed from the configuration.
    pub fn textAt(config: *const Config, level: Level) []const u8 {
        for (config.files.items) |file| {
            if (file.level == level and !file.included) return file.text;
        }
        return "";
    }

    /// Errors from renaming or copying a section.
    pub const SectionError = SetError || ParseError || error{
        /// The new name is no section git writes: empty, or with a byte
        /// before its first dot that is neither alphanumeric nor `-`. git's
        /// "invalid section name: <name>".
        InvalidSectionName,
    };

    /// git's `repo_config_rename_section_in_file` over the first writable
    /// file read at `level`: every header of the section `old` (a full
    /// name, `branch.topic`), matched as `removeSectionIn` matches one,
    /// written again as `new`'s, where it stood. Anything after the old
    /// header on its line moves to a line of its own under the new one,
    /// indented by a tab. Returns how many headers it found.
    pub fn renameSectionIn(config: *Config, level: Level, old: []const u8, new: []const u8) SectionError!usize {
        return config.copyOrRenameSectionIn(level, old, new, .rename);
    }

    /// git's `repo_config_copy_section_in_file` over the first writable
    /// file read at `level`: after each section `old`, a copy of its lines
    /// under `new`'s header. What followed the old header on its own line
    /// is not copied, as git's copy leaves it. Returns how many sections
    /// it copied.
    pub fn copySectionIn(config: *Config, level: Level, old: []const u8, new: []const u8) SectionError!usize {
        return config.copyOrRenameSectionIn(level, old, new, .copy);
    }

    /// git's `repo_config_copy_or_rename_section_in_file`, a physical line
    /// at a time as git reads the file, the result read again.
    fn copyOrRenameSectionIn(config: *Config, level: Level, old: []const u8, new: []const u8, how: enum { rename, copy }) SectionError!usize {
        if (!sectionNameIsOk(new)) return error.InvalidSectionName;
        const file_index = config.writableFileAt(level) orelse return error.NoWritableSource;
        const gpa = config.gpa;
        const before = try config.files.items[file_index.raw()].render();
        defer gpa.free(before);
        var header: std.Io.Writer.Allocating = .init(gpa);
        defer header.deinit();
        const dot = std.mem.findScalar(u8, new, '.');
        writeSectionHeader(&header.writer, .{
            .section = new[0 .. dot orelse new.len],
            .subsection = if (dot) |d| new[d + 1 ..] else null,
            .name = "",
        }) catch return error.OutOfMemory;

        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        // The section being copied, written after it when the next header
        // or the end of the file ends it.
        var copied: std.Io.Writer.Allocating = .init(gpa);
        defer copied.deinit();
        var found: usize = 0;
        var rest: []const u8 = before;
        while (rest.len != 0) {
            const end = if (std.mem.findScalar(u8, rest, '\n')) |nl| nl + 1 else rest.len;
            var line = rest[0..end];
            rest = rest[end..];
            var i: usize = 0;
            while (i < line.len and ctype.isSpace(line[i])) i += 1;
            const is_section = i < line.len and line[i] == '[';
            if (is_section) {
                out.writer.writeAll(copied.written()) catch return error.OutOfMemory;
                copied.clearRetainingCapacity();
                const offset = sectionNameMatch(line[i..], old);
                if (offset > 0) {
                    found += 1;
                    switch (how) {
                        .rename => {
                            out.writer.writeAll(header.written()) catch return error.OutOfMemory;
                            line = line[i + offset ..];
                            if (line.len != 0) out.writer.writeByte('\t') catch return error.OutOfMemory;
                        },
                        .copy => copied.writer.writeAll(header.written()) catch return error.OutOfMemory,
                    }
                }
            }
            if (!is_section and copied.written().len != 0) copied.writer.writeAll(line) catch return error.OutOfMemory;
            out.writer.writeAll(line) catch return error.OutOfMemory;
        }
        if (copied.written().len != 0) {
            // git writes the copy straight after a last line without its
            // newline, whose value then takes the copy's header.
            const lines = config.files.items[file_index.raw()].lines.items;
            out.writer.writeAll(lines[lines.len - 1].missingBreaks()) catch return error.OutOfMemory;
            out.writer.writeAll(copied.written()) catch return error.OutOfMemory;
        }
        if (found != 0) try config.reread(file_index, try out.toOwnedSlice());
        return found;
    }

    /// The writable file `file_index` read again from `text`, which it
    /// takes, every line and entry of it.
    fn reread(config: *Config, file_index: FileId, text: []const u8) ParseError!void {
        const gpa = config.gpa;
        const file = &config.files.items[file_index.raw()];
        var lines: std.ArrayList(Line) = .empty;
        var names: std.heap.ArenaAllocator = .init(gpa);
        {
            errdefer {
                lines.deinit(gpa);
                names.deinit();
                gpa.free(text);
            }
            try parseLines(gpa, names.allocator(), text, &lines);
        }
        keepIncludes(file.lines.items, lines.items);
        for (file.lines.items) |line| {
            if (line.owned) gpa.free(line.text);
        }
        file.lines.deinit(gpa);
        var old_names = file.names.promote(gpa);
        old_names.deinit();
        gpa.free(file.text);
        file.text = text;
        file.lines = lines;
        file.names = names.state;
        try config.reindex();
    }

    fn writableFileAt(config: *const Config, level: Level) ?FileId {
        for (config.files.items, 0..) |f, i| {
            if (f.writable and f.level == level) return FileId.fromRaw(@intCast(i));
        }
        return null;
    }

    fn writableFileIndex(config: *const Config) ?FileId {
        var found: ?FileId = null;
        for (config.files.items, 0..) |f, i| {
            if (f.writable) found = FileId.fromRaw(@intCast(i));
        }
        return found;
    }

    fn reindex(config: *Config) Allocator.Error!void {
        config.entries.clearRetainingCapacity();
        for (config.files.items, 0..) |file, i| {
            if (!file.included) try config.indexFile(FileId.fromRaw(@intCast(i)));
        }
    }

    /// The permissions `core.sharedRepository` asks for here; a value git
    /// would refuse asks for none.
    pub fn sharedPermissions(config: *const Config) fs.Shared {
        const entry = config.find("core.sharedrepository") orelse return .umask;
        const value = entry.value orelse return .group;
        return fs.Shared.parse(value) catch .umask;
    }

    /// The bytes the writable file would be written as. The result is the
    /// caller's. What a test compares, and what a caller that wants to place
    /// the file itself asks for.
    pub fn renderWritable(config: *const Config) SetError![]u8 {
        const file_index = config.writableFileIndex() orelse return error.NoWritableSource;
        return config.files.items[file_index.raw()].render();
    }
};

/// A full name split into its parts: `remote.origin.url` is the section
/// `remote`, the subsection `origin` and the name `url`.
pub const FullName = struct {
    section: []const u8,
    subsection: ?[]const u8,
    name: []const u8,
};

/// Split `section.name` or `section.subsection.name`.
///
/// The subsection may itself hold dots — `url.https://example.com/.insteadOf`
/// is one — so the split is at the first dot and the last, not at every dot.
pub fn splitFullName(full: []const u8) ?FullName {
    const first = std.mem.findScalar(u8, full, '.') orelse return null;
    const last = std.mem.findScalarLast(u8, full, '.').?;
    if (first == last) {
        return .{ .section = full[0..first], .subsection = null, .name = full[first + 1 ..] };
    }
    return .{
        .section = full[0..first],
        .subsection = full[first + 1 .. last],
        .name = full[last + 1 ..],
    };
}

/// git's boolean spellings, and as git's `git_config_bool` falls back,
/// any integer: zero is false, anything else true.
pub fn parseBool(raw: []const u8) Self.ValueError!bool {
    if (raw.len == 0) return false;
    const truthy = [_][]const u8{ "true", "yes", "on" };
    const falsy = [_][]const u8{ "false", "no", "off" };
    for (truthy) |t| {
        if (std.ascii.eqlIgnoreCase(raw, t)) return true;
    }
    for (falsy) |f| {
        if (std.ascii.eqlIgnoreCase(raw, f)) return false;
    }
    // `git_parse_int`: an `int`, or no boolean at all.
    const n = parseInteger(c_int, raw) catch return error.NotABoolean;
    return n != 0;
}

/// A value git reads as a boolean or a count.
pub const BoolOrInt = union(enum) {
    boolean: bool,
    integer: i32,
};

/// git's `git_config_bool_or_int`: a bare name and git's boolean spellings
/// are a boolean, anything else an `int` as `git_parse_int` reads it
/// (`error.NotAnInteger` or `error.OutOfRange` where git dies with "bad
/// numeric config value").
/// `null` is a bare name.
pub fn parseBoolOrInt(raw: ?[]const u8) Self.ValueError!BoolOrInt {
    const text = raw orelse return .{ .boolean = true };
    if (text.len == 0) return .{ .boolean = false };
    for ([_][]const u8{ "true", "yes", "on" }) |t| {
        if (std.ascii.eqlIgnoreCase(text, t)) return .{ .boolean = true };
    }
    for ([_][]const u8{ "false", "no", "off" }) |f| {
        if (std.ascii.eqlIgnoreCase(text, f)) return .{ .boolean = false };
    }
    return .{ .integer = try parseInteger(i32, text) };
}

/// git's `interpolate_path`: `~` alone or before a `/` is `home` (on
/// Windows with its backslashes turned to `/`, as Git for Windows'
/// `convert_slashes` turns them), `~user` is that user's home directory, and
/// anything else is the path as it is.
/// No home, no such user, and git's own `%(prefix)/` are
/// `error.UnexpandablePath`, as git gives up on them. The result is the
/// caller's.
pub fn interpolatePath(gpa: Allocator, path: []const u8, home: ?[]const u8) PathError![]u8 {
    if (std.mem.startsWith(u8, path, "%(prefix)/")) return error.UnexpandablePath;
    if (path.len == 0 or path[0] != '~') return gpa.dupe(u8, path);
    const slash = std.mem.findScalar(u8, path, '/') orelse path.len;
    const user = path[1..slash];
    const dir = if (user.len == 0) home orelse return error.UnexpandablePath else try passwd.home(gpa, user);
    defer if (user.len != 0) gpa.free(dir);
    const out = try gpa.print("{s}{s}", .{ dir, path[slash..] });
    if (builtin.target.os.tag == .windows and user.len == 0) std.mem.replaceScalar(u8, out[0..dir.len], '\\', '/');
    return out;
}

/// git's `git_config_pathname`, the one reading of a path setting: a bare
/// name (`raw` `null`) is `error.MissingPath`; `:(optional)` in front marks
/// a file that may be missing, and is `null` when its stat says it is not
/// there (a stat failing any other way is `error.UnstatablePath`); the
/// rest is `interpolatePath`'d against `home`. A relative path is stat'ed
/// from `base`, where git runs, and returned as written: the caller finds
/// it from the same place. The result is the caller's.
pub fn pathSetting(gpa: Allocator, io: Io, base: Io.Dir, home: ?[]const u8, raw: ?[]const u8) PathSettingError!?[]u8 {
    const text = raw orelse return error.MissingPath;
    const optional = std.mem.startsWith(u8, text, optional_prefix);
    const path = try interpolatePath(gpa, if (optional) text[optional_prefix.len..] else text, home);
    if (!optional) return path;
    errdefer gpa.free(path);
    // `stat("")` is ENOENT, as it is for git.
    if (path.len == 0) {
        gpa.free(path);
        return null;
    }
    const present = fs.existsFollowing(io, base, path) catch |err| return switch (err) {
        error.Canceled => error.Canceled,
        else => error.UnstatablePath,
    };
    if (!present) {
        gpa.free(path);
        return null;
    }
    return path;
}

/// What marks a path setting's file as one that may be missing.
const optional_prefix = ":(optional)";

/// A digit's value in `base` (at most 36, letters past nine either case),
/// or `null` for a byte that is no digit of it.
fn digitIn(c: u8, base: u8) ?u8 {
    const value: u8 = switch (c) {
        '0'...'9' => c - '0',
        'a'...'z' => c - 'a' + 10,
        'A'...'Z' => c - 'A' + 10,
        else => return null,
    };
    return if (value < base) value else null;
}

/// A number as git spells one: its sign, its magnitude and its size
/// suffix's factor.
const Spelling = struct { negative: bool, magnitude: u64, factor: u64 };

/// `strtoimax` (`signed`) or `strtoumax` in base 0 -- leading blanks and a
/// sign, `0x` for hexadecimal, a leading `0` for octal -- then git's
/// `get_unit_factor`: nothing, or exactly one `k`, `m` or `g` in either
/// case. git looks at `errno` first, so a magnitude past what the call
/// holds is `error.OutOfRange` whatever follows the digits.
fn spelling(raw: []const u8, comptime signed: bool) Self.ValueError!Spelling {
    var i: usize = 0;
    while (i < raw.len and (raw[i] == ' ' or (raw[i] >= '\t' and raw[i] <= '\r'))) i += 1;
    var negative = false;
    if (i < raw.len and (raw[i] == '+' or raw[i] == '-')) {
        negative = raw[i] == '-';
        i += 1;
    }
    var base: u8 = 10;
    if (i + 1 < raw.len and raw[i] == '0' and (raw[i + 1] == 'x' or raw[i + 1] == 'X') and
        i + 2 < raw.len and std.ascii.isHex(raw[i + 2]))
    {
        base = 16;
        i += 2;
    } else if (i < raw.len and raw[i] == '0') base = 8;
    const digits_start = i;
    var magnitude: u64 = 0;
    var overflow = false;
    // strto*max reads every digit, saturating, and says ERANGE after.
    while (i < raw.len) : (i += 1) {
        const digit = digitIn(raw[i], base) orelse break;
        const shifted = std.math.mul(u64, magnitude, base) catch {
            overflow = true;
            continue;
        };
        magnitude = std.math.add(u64, shifted, digit) catch {
            overflow = true;
            continue;
        };
    }
    if (signed and magnitude > @as(u64, if (negative) 1 << 63 else std.math.maxInt(i64))) overflow = true;
    if (overflow) return error.OutOfRange;
    if (i == digits_start) return error.NotAnInteger;
    const rest = raw[i..];
    const factor: u64 = if (rest.len == 0)
        1
    else if (std.ascii.eqlIgnoreCase(rest, "k"))
        1024
    else if (std.ascii.eqlIgnoreCase(rest, "m"))
        1024 * 1024
    else if (std.ascii.eqlIgnoreCase(rest, "g"))
        1024 * 1024 * 1024
    else
        return error.NotAnInteger;
    return .{ .negative = negative, .magnitude = magnitude, .factor = factor };
}

/// `raw` as a `T`: git's `git_parse_signed` for a signed `T` and
/// `git_parse_unsigned` for an unsigned one, a `k`, `m` or `g` suffix
/// multiplying by 1024, 1024² or 1024³. A number `T` cannot hold, once
/// multiplied, is `error.OutOfRange`; an unsigned `T` takes no `-`.
pub fn parseInteger(comptime T: type, raw: []const u8) Self.ValueError!T {
    return switch (@typeInfo(T).int.signedness) {
        .signed => @intCast(try parseSigned(raw, std.math.maxInt(T))),
        .unsigned => @intCast(try parseUnsigned(raw, std.math.maxInt(T))),
    };
}

/// git's `git_parse_signed`: what `strtoimax` reads, times its factor,
/// refused unless it lies within `-max - 1` and `max`.
fn parseSigned(raw: []const u8, max: i64) Self.ValueError!i64 {
    const s = try spelling(raw, true);
    const value: i128 = if (s.negative) -@as(i128, s.magnitude) else s.magnitude;
    const factor: i128 = s.factor;
    if ((value < 0 and @divTrunc(-@as(i128, max) - 1, factor) > value) or (value > 0 and @divTrunc(max, factor) < value)) return error.OutOfRange;
    return @intCast(value * factor);
}

/// git's `git_parse_unsigned`, what an `OPT_UNSIGNED` option and an
/// unsigned setting are read with: no `-` anywhere, then what `strtoumax`
/// reads, times its factor, at most `max`.
fn parseUnsigned(raw: []const u8, max: u64) Self.ValueError!u64 {
    if (std.mem.findScalar(u8, raw, '-') != null) return error.NotAnInteger;
    const s = try spelling(raw, false);
    const value = std.math.mul(u64, s.magnitude, s.factor) catch return error.OutOfRange;
    if (value > max) return error.OutOfRange;
    return value;
}

/// Errors from `checkKey`.
pub const CheckKeyError = error{InvalidKey};

/// Check `full` the way git checks a name before it writes one, and split
/// it.
///
/// git's `git_config_parse_key`: the variable is what follows the last dot
/// and must begin with a letter; it and the section hold only letters,
/// digits and `-`; the subsection between them may hold anything but a line
/// break, which no header can carry. A section may be empty only when a
/// subsection follows it, as in `.sub.name`.
pub fn checkKey(full: []const u8) CheckKeyError!FullName {
    const last = std.mem.findScalarLast(u8, full, '.') orelse return error.InvalidKey;
    if (last == 0 or last == full.len - 1) return error.InvalidKey;
    const split = splitFullName(full).?;
    for (split.section) |c| {
        if (!isKeyChar(c)) return error.InvalidKey;
    }
    if (!std.ascii.isAlphabetic(split.name[0])) return error.InvalidKey;
    for (split.name) |c| {
        if (!isKeyChar(c)) return error.InvalidKey;
    }
    if (split.subsection) |sub| {
        if (std.mem.findScalar(u8, sub, '\n') != null) return error.InvalidKey;
    }
    return split;
}

/// git's `section_name_match`: how far into `line`, a header, the header
/// of the section `name` runs, with the blanks after it; 0 when it is
/// another's. As spelled: `[Branch "a"]` is not `branch.a`, and `[a.b]`
/// is `a.b`.
fn sectionNameMatch(line: []const u8, name: []const u8) usize {
    const at = struct {
        fn byte(bytes: []const u8, k: usize) u8 {
            return if (k < bytes.len) bytes[k] else 0;
        }
    }.byte;
    if (at(line, 0) != '[') return 0;
    var i: usize = 1;
    var j: usize = 0;
    var dot = false;
    while (at(line, i) != 0 and at(line, i) != ']') : (i += 1) {
        if (!dot and ctype.isSpace(at(line, i))) {
            dot = true;
            if (at(name, j) != '.') break;
            j += 1;
            i += 1;
            while (ctype.isSpace(at(line, i))) i += 1;
            if (at(line, i) != '"') break;
            continue;
        }
        if (at(line, i) == '\\' and dot) {
            i += 1;
        } else if (at(line, i) == '"' and dot) {
            i += 1;
            while (ctype.isSpace(at(line, i))) i += 1;
            break;
        }
        if (at(line, i) != at(name, j)) break;
        j += 1;
    }
    if (at(line, i) != ']' or j < name.len) return 0;
    i += 1;
    while (ctype.isSpace(at(line, i))) i += 1;
    return i;
}

/// git's `section_name_is_ok`: not empty, and alphanumeric or `-` up to
/// the first dot; anything after it.
fn sectionNameIsOk(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (c == '.') return true;
        if (c != '-' and !std.ascii.isAlphanumeric(c)) return false;
    }
    return true;
}

/// The header git writes for a new section, with its line ending:
/// `[section]`, or `[section "subsection"]` with every `"` and `\` in the
/// subsection escaped by a backslash. The section keeps the case it was
/// given, as git's does.
fn writeSectionHeader(w: *std.Io.Writer, split: FullName) std.Io.Writer.Error!void {
    const sub = split.subsection orelse return w.print("[{s}]\n", .{split.section});
    try w.print("[{s} \"", .{split.section});
    for (sub) |c| {
        if (c == '"' or c == '\\') try w.writeByte('\\');
        try w.writeByte(c);
    }
    try w.writeAll("\"]\n");
}

/// A value spelled the way git writes one. A line break, a tab, a quote and
/// a backslash are escaped; the whole value is quoted only when it begins
/// or ends with a space, or holds a `;`, a `#` or a carriage return, which
/// reading would otherwise drop.
fn writeValue(w: *std.Io.Writer, value: []const u8) std.Io.Writer.Error!void {
    var quote = value.len != 0 and (value[0] == ' ' or value[value.len - 1] == ' ');
    for (value) |c| {
        if (c == ';' or c == '#' or c == '\r') quote = true;
    }
    if (quote) try w.writeByte('"');
    for (value) |c| {
        switch (c) {
            '\n' => try w.writeAll("\\n"),
            '\t' => try w.writeAll("\\t"),
            '"', '\\' => {
                try w.writeByte('\\');
                try w.writeByte(c);
            },
            else => try w.writeByte(c),
        }
    }
    if (quote) try w.writeByte('"');
}

/// A value spelled the way git writes one: escaped where it must be, and
/// quoted only where a leading or trailing space, a `;`, a `#` or a
/// carriage return would otherwise be lost. The result is the caller's.
pub fn escapeValue(gpa: Allocator, value: []const u8) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    writeValue(&out.writer, value) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// What git drops at either end of an unquoted value: its `isspace` short of
/// the line break, which ends the value instead.
fn isValueSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r';
}

/// git's `iskeychar`: what a section or a variable name may hold.
fn isKeyChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-';
}

/// Split `text` into lines the way git's parser walks it.
///
/// A physical line may hold more than one: git reads `[core] bare = true`
/// as a header and a variable, and `[a][b]` as two headers, so each becomes
/// its own `Line` and rendering them back to back gives the bytes again. A
/// comment ends at its line break whatever precedes it; only a value
/// continues onto the next line after a backslash.
fn parseLines(gpa: Allocator, names: Allocator, text: []const u8, out: *std.ArrayList(Line)) ParseError!void {
    var offset: usize = 0;
    // git skips a UTF-8 byte-order mark at the start of the file.
    const bom = "\xEF\xBB\xBF";
    if (std.mem.startsWith(u8, text, bom)) {
        try out.append(gpa, .{ .kind = .other, .text = text[0..bom.len] });
        offset = bom.len;
    }
    var start = offset;
    while (offset < text.len) {
        const c = text[offset];
        if (c == '\n') {
            offset += 1;
            try out.append(gpa, .{ .kind = .other, .text = text[start..offset] });
            start = offset;
            continue;
        }
        if (ctype.isSpace(c)) {
            offset += 1;
            continue;
        }
        if (c == '#' or c == ';') {
            offset = if (std.mem.findScalarPos(u8, text, offset, '\n')) |nl| nl + 1 else text.len;
            try out.append(gpa, .{ .kind = .other, .text = text[start..offset] });
            start = offset;
            continue;
        }
        if (c == '[') {
            const header = try parseSectionHeader(names, text, offset);
            offset = header.end;
            // A line break straight after the `]` belongs to the header:
            // git adds a new value after it, and after anything else on
            // the line it adds one of its own first.
            if (std.mem.startsWith(u8, text[offset..], "\n")) {
                offset += 1;
            } else if (std.mem.startsWith(u8, text[offset..], "\r\n")) {
                offset += 2;
            }
            try out.append(gpa, .{
                .kind = .section,
                .text = text[start..offset],
                .section = header.section,
                .subsection = header.subsection,
                .has_subsection = header.has_subsection,
                .spelled = header.spelled,
                .quoted = header.quoted,
            });
            start = offset;
            continue;
        }
        // A variable before any header is read, as git reads it: it has
        // no section, so no full name reaches it, but `entries` lists it.
        offset = (try variableEnd(text, offset)).at;
        const raw = text[start..offset];
        const variable = try parseVariableLine(raw);
        try out.append(gpa, .{
            .kind = .variable,
            .text = raw,
            // git lower-cases a variable's name as it reads it, and
            // `git config --list` prints it so.
            .name = try lowered(names, variable.name),
            .value_start = variable.value_start,
            .value_end = variable.value_end,
            .has_value = variable.has_value,
            // An unknown escape is git's "bad config line", here as there.
            .value = if (variable.has_value) try valueIn(names, raw[variable.value_start..variable.value_end]) else "",
        });
        start = offset;
    }
    if (start < text.len) try out.append(gpa, .{ .kind = .other, .text = text[start..] });
}

const VariableEnd = struct {
    at: usize,
    /// The line breaks the text ends without, which git's reader takes the
    /// end of a file for: one, or two after a last backslash, which takes
    /// the first with it.
    missing: u2,
};

/// Where the variable beginning at `start` ends: just past the line break
/// that is not escaped, inside quotes, or inside a trailing comment's line.
fn variableEnd(text: []const u8, start: usize) ParseError!VariableEnd {
    var in_quotes = false;
    var missing: u2 = 1;
    var i = start;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '\n') {
            if (in_quotes) return error.MalformedValue;
            return .{ .at = i + 1, .missing = 0 };
        }
        if (c == '\\') {
            // A backslash takes the next byte with it, a line break
            // included: that is how a value continues.
            if (i + 2 < text.len and text[i + 1] == '\r' and text[i + 2] == '\n') {
                i += 2;
            } else if (i + 1 < text.len) {
                i += 1;
            } else {
                missing = 2;
            }
            continue;
        }
        if (c == '"') {
            in_quotes = !in_quotes;
            continue;
        }
        if (!in_quotes and (c == '#' or c == ';')) {
            const nl = std.mem.findScalarPos(u8, text, i, '\n') orelse break;
            return .{ .at = nl + 1, .missing = 0 };
        }
    }
    return .{ .at = text.len, .missing = missing };
}

const SectionHeader = struct {
    /// Just past the `]`.
    end: usize,
    section: []const u8,
    subsection: []const u8,
    has_subsection: bool,
    spelled: []const u8,
    quoted: bool,
};

/// Read the header whose `[` is at `text[at]`, as git's `get_base_var` and
/// `get_extended_base_var` read one.
///
/// The name runs from the `[` to a `]` or a space, and holds letters,
/// digits, `-` and `.`; it is lower-cased, all of it, so the older
/// `[Section.Sub]` spelling reads as `section.sub`. A space begins a quoted
/// subsection: any further spaces, a `"`, bytes in which a backslash takes
/// the next byte as it is, a `"`, and the `]` at once. A line break
/// anywhere before the `]` is refused, which is why a subsection can never
/// hold one.
fn parseSectionHeader(names: Allocator, text: []const u8, at: usize) ParseError!SectionHeader {
    var i = at + 1;
    while (true) : (i += 1) {
        if (i >= text.len) return error.MalformedSectionHeader;
        const c = text[i];
        if (c == ']' or ctype.isSpace(c)) break;
        if (!isKeyChar(c) and c != '.') return error.MalformedSectionHeader;
    }
    const spelled = text[at + 1 .. i];
    const name = try lowered(names, spelled);
    const dot = std.mem.findScalar(u8, name, '.');
    const section = name[0 .. dot orelse name.len];

    if (text[i] == ']') {
        if (spelled.len == 0) return error.MalformedSectionHeader;
        return .{
            .end = i + 1,
            .section = section,
            .subsection = if (dot) |d| name[d + 1 ..] else "",
            .has_subsection = dot != null,
            .spelled = spelled,
            .quoted = false,
        };
    }

    while (i < text.len and ctype.isSpace(text[i])) : (i += 1) {
        if (text[i] == '\n') return error.MalformedSectionHeader;
    }
    if (i >= text.len or text[i] != '"') return error.MalformedSectionHeader;
    i += 1;
    const quoted_start = i;
    var escapes = false;
    while (true) : (i += 1) {
        if (i >= text.len or text[i] == '\n') return error.MalformedSectionHeader;
        if (text[i] == '"') break;
        if (text[i] == '\\') {
            escapes = true;
            i += 1;
            if (i >= text.len or text[i] == '\n') return error.MalformedSectionHeader;
        }
        // A carriage return before a line break is the line break's.
        if (text[i] == '\r' and i + 1 < text.len and text[i + 1] == '\n') return error.MalformedSectionHeader;
    }
    const quoted_raw = text[quoted_start..i];
    if (i + 1 >= text.len or text[i + 1] != ']') return error.MalformedSectionHeader;

    const quoted = if (escapes) try unescapeSubsection(names, quoted_raw) else quoted_raw;
    // `[a.b "c"]` is the section `a` with the subsection `b.c`: git
    // appends the quoted part to the name read so far.
    const subsection = if (dot) |d|
        try names.print("{s}.{s}", .{ name[d + 1 ..], quoted })
    else
        quoted;
    return .{
        .end = i + 2,
        .section = section,
        .subsection = subsection,
        .has_subsection = true,
        .spelled = spelled,
        .quoted = true,
    };
}

/// `name`, lower-cased, sliced when it already is.
fn lowered(names: Allocator, name: []const u8) Allocator.Error![]const u8 {
    for (name) |c| {
        if (std.ascii.isUpper(c)) return std.ascii.allocLowerString(names, name);
    }
    return name;
}

/// A quoted subsection's escapes undone: a backslash takes the next byte as
/// it is, whatever it is.
fn unescapeSubsection(names: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    var out = try names.alloc(u8, raw.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '\\') i += 1;
        out[n] = raw[i];
        n += 1;
    }
    return out[0..n];
}

const VariableLine = struct {
    name: []const u8,
    value_start: usize,
    value_end: usize,
    has_value: bool,
};

fn parseVariableLine(raw: []const u8) ParseError!VariableLine {
    var i: usize = 0;
    while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t')) i += 1;
    const name_start = i;
    while (i < raw.len and (std.ascii.isAlphanumeric(raw[i]) or raw[i] == '-')) i += 1;
    const name = raw[name_start..i];
    if (name.len == 0 or !std.ascii.isAlphabetic(name[0])) return error.InvalidVariableName;

    // After the name and any spaces or tabs, git takes nothing but a line
    // break, which makes the name a bare one, or an `=`. A comment there is
    // refused, as git refuses it.
    while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t')) i += 1;
    if (i >= raw.len or raw[i] == '\n' or std.mem.startsWith(u8, raw[i..], "\r\n")) {
        return .{ .name = name, .value_start = i, .value_end = i, .has_value = false };
    }
    if (raw[i] != '=') return error.InvalidVariableName;
    i += 1;
    while (i < raw.len and isValueSpace(raw[i])) i += 1;
    const value_start = i;

    // Walk to the end of the value, honouring quotes so that a `#` inside
    // one is not a comment. Only a line break ends it: a carriage return
    // that is not part of one is a byte of the value, as a tab is, and like
    // a tab it is dropped only at either end.
    var in_quotes = false;
    var end = i;
    var last_significant = i;
    while (end < raw.len) : (end += 1) {
        const c = raw[end];
        if (c == '\\') {
            // A backslash before a line break continues the value, and a
            // carriage return and a line feed are one line break.
            if (end + 2 < raw.len and raw[end + 1] == '\r' and raw[end + 2] == '\n') {
                end += 2;
                last_significant = end + 1;
            } else if (end + 1 < raw.len) {
                end += 1;
                last_significant = end + 1;
            } else {
                // The end of the file is that line break: the spaces before
                // the backslash are the value's.
                last_significant = end;
            }
            continue;
        }
        if (c == '"') {
            in_quotes = !in_quotes;
            last_significant = end + 1;
            continue;
        }
        if (!in_quotes) {
            if (c == '\n') break;
            if (c == '#' or c == ';') break;
            if (!isValueSpace(c)) last_significant = end + 1;
        } else {
            last_significant = end + 1;
        }
    }
    if (in_quotes) return error.MalformedValue;
    aegis.assert.invariant(value_start <= last_significant, "a value ends at or after its start");
    aegis.assert.invariant(last_significant <= raw.len, "a value ends within its line");
    return .{
        .name = name,
        .value_start = value_start,
        .value_end = last_significant,
        .has_value = true,
    };
}

/// A value as `valueIn` reads it, borrowed from `raw` when it holds nothing
/// to undo.
fn valueIn(names: Allocator, raw: []const u8) ParseError![]const u8 {
    if (std.mem.findAny(u8, raw, "\"\\") == null) return raw;
    return unquote(names, raw);
}

/// Errors from `unquote`.
pub const UnquoteError = Allocator.Error || ParseError;

/// A value as git's `parse_value` reads it, from the text between the `=`
/// and the line's end, ends already trimmed: quotes removed, the escapes
/// `\n`, `\t`, `\b`, `\\` and `\"` applied, a backslash before a line
/// break joining the lines, and the unquoted blanks before the value's
/// first byte dropped. Any other escape is
/// `error.MalformedValue`, as git refuses it. The result is the caller's.
///
/// `get` hands back values read this way already; this is for text that
/// is spelled as a value is and comes from elsewhere.
pub fn unquote(gpa: Allocator, raw: []const u8) UnquoteError![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var i: usize = 0;
    var in_quotes = false;
    while (i < raw.len) : (i += 1) {
        const c = raw[i];
        if (c == '"') {
            in_quotes = !in_quotes;
            continue;
        }
        if (c == '\\') {
            i += 1;
            if (i >= raw.len) return error.MalformedValue;
            const escaped: u8 = switch (raw[i]) {
                'n' => '\n',
                't' => '\t',
                'b' => 8,
                '\\' => '\\',
                '"' => '"',
                '\n' => continue,
                // git's get_next_char folds CR LF to LF, which joins the
                // lines; a CR alone is an escape git refuses.
                '\r' => if (i + 1 < raw.len and raw[i + 1] == '\n') {
                    i += 1;
                    continue;
                } else return error.MalformedValue,
                else => return error.MalformedValue,
            };
            out.writer.writeByte(escaped) catch return error.OutOfMemory;
            continue;
        }
        // An unquoted blank before the value's first byte is none of it,
        // past an empty pair of quotes or a line continued too.
        if (!in_quotes and isValueSpace(c) and out.written().len == 0) continue;
        out.writer.writeByte(c) catch return error.OutOfMemory;
    }
    if (in_quotes) return error.MalformedValue;
    return out.toOwnedSlice();
}

const testgit = @import("../testing/git.zig");

test "values read with the last one winning" {
    const gpa = std.testing.allocator;
    var config = try Config.parseText(gpa, "# a comment\n" ++
        "[core]\n" ++
        "\tautocrlf = input\n" ++
        "\tbare = false\n" ++
        "[core]\n" ++
        "\tautocrlf = true\n" ++
        "[remote \"origin\"]\n" ++
        "\turl = https://example.com/x.git\n" ++
        "\tfetch = +refs/heads/*:refs/remotes/origin/*\n" ++
        "\n", .local);
    defer config.deinit();

    try std.testing.expectEqualStrings("true", config.get("core.autocrlf").?);
    try std.testing.expectEqualStrings("false", config.get("core.bare").?);
    try std.testing.expectEqualStrings("https://example.com/x.git", config.get("remote.origin.url").?);
    try std.testing.expect(config.get("core.missing") == null);
    try std.testing.expect(try config.getBool("core.autocrlf", false) == true);
    try std.testing.expect(try config.getBool("core.bare", true) == false);

    const values = try config.all("core.autocrlf");
    defer gpa.free(values);
    try expect.equal(@as(usize, 2), values.len);
    try std.testing.expectEqualStrings("input", values[0]);

    const subs = try config.subsections(gpa, "remote");
    defer gpa.free(subs);
    try expect.equal(@as(usize, 1), subs.len);
    try std.testing.expectEqualStrings("origin", subs[0]);
}

test "an unsigned value reads as git_parse_unsigned reads it" {
    try expect.equal(@as(u32, 3), try parseInteger(u32, "3"));
    try expect.equal(@as(u32, 16), try parseInteger(u32, "0x10"));
    try expect.equal(@as(u32, 8), try parseInteger(u32, "010"));
    try expect.equal(@as(u32, 2048), try parseInteger(u32, " +2k"));
    try expect.equal(@as(u32, 1 << 30), try parseInteger(u32, "1g"));
    try expect.failure(error.OutOfRange, parseInteger(u32, "4g"));
    try expect.failure(error.NotAnInteger, parseInteger(u32, "-0"));
    try expect.failure(error.NotAnInteger, parseInteger(u32, ""));
    try expect.failure(error.NotAnInteger, parseInteger(u32, "3x"));
}

test "a boolean or a count reads as git_config_bool_or_int reads it" {
    try expect.equal(BoolOrInt{ .boolean = true }, try parseBoolOrInt(null));
    try expect.equal(BoolOrInt{ .boolean = false }, try parseBoolOrInt(""));
    try expect.equal(BoolOrInt{ .boolean = true }, try parseBoolOrInt("Yes"));
    try expect.equal(BoolOrInt{ .integer = 1 }, try parseBoolOrInt("1"));
    try expect.equal(BoolOrInt{ .integer = 2048 }, try parseBoolOrInt("2k"));
    try expect.equal(BoolOrInt{ .integer = -3 }, try parseBoolOrInt("-3"));
    try expect.failure(error.OutOfRange, parseBoolOrInt("2g"));
    try expect.failure(error.NotAnInteger, parseBoolOrInt("maybe"));
}

test "an iteration over names read as one setting meets every entry of either, in order" {
    const gpa = std.testing.allocator;
    var config = try Config.parseText(gpa, "[core]\n\tcommentString = //\n\tcommentChar = \";\"\n[merge]\n\tlog = 3\n\tsummary\n", .local);
    defer config.deinit();
    var it = config.iterate(&.{ "core.commentstring", "core.commentchar" });
    try std.testing.expectEqualStrings("//", it.next().?.value.?);
    try std.testing.expectEqualStrings(";", it.next().?.value.?);
    try std.testing.expect(it.next() == null);
    var logs = config.iterate(&.{ "merge.log", "merge.summary" });
    try std.testing.expectEqualStrings("3", logs.next().?.value.?);
    try std.testing.expect(logs.next().?.value == null);
    try std.testing.expect(logs.next() == null);
    var none = config.iterate(&.{"core.missing"});
    try std.testing.expect(none.next() == null);
}

test "a bare name is true and an empty value is false" {
    const gpa = std.testing.allocator;
    var config = try Config.parseText(gpa, "[core]\n" ++
        "\tbare\n" ++
        "\tsparse =\n" ++
        "\n", .local);
    defer config.deinit();
    try std.testing.expect(try config.getBool("core.bare", false));
    try std.testing.expect(!try config.getBool("core.sparse", true));
}

test "quotes, escapes and inline comments" {
    const gpa = std.testing.allocator;
    var config = try Config.parseText(gpa, "[user]\n" ++
        "\tname = \"Ada  Lovelace\" # not a comment inside quotes\n" ++
        "\temail = ada@example.com ; trailing comment\n" ++
        "\tsig = \"a\\tb\"\n" ++
        "\n", .local);
    defer config.deinit();
    const name = try gpa.dupe(u8, config.get("user.name").?);
    defer gpa.free(name);
    try std.testing.expectEqualStrings("Ada  Lovelace", name);
    try std.testing.expectEqualStrings("ada@example.com", config.get("user.email").?);
    const sig = try gpa.dupe(u8, config.get("user.sig").?);
    defer gpa.free(sig);
    try std.testing.expectEqualStrings("a\tb", sig);
}

test "get hands back the value git reads, quotes and escapes undone once, and an unknown escape is git's bad config line" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    // What `git config core.commentChar ';'` writes, and the escapes git
    // takes.
    try git.exec(io, &.{ "config", "-f", "probe.config", "core.commentChar", ";" });
    try git.exec(io, &.{ "config", "-f", "probe.config", "a.path", "C:\\dir\\x \"y\"" });
    const written = try git.readFile(io, "probe.config");
    defer gpa.free(written);
    var config = try Config.parseText(gpa, written, .local);
    defer config.deinit();
    try std.testing.expectEqualStrings(";", config.get("core.commentchar").?);
    try std.testing.expectEqualStrings("C:\\dir\\x \"y\"", config.get("a.path").?);

    for ([_][]const u8{ "[a]\n\tx = a\\qb\n", "[a]\n\tx = \"a\\ \"\n", "[a]\n\tx = a\\\n", "[a]\n\tx = \"a\\nb\\tc\\\\d\\\"\"\n" }) |text| {
        try git.writeFile(io, "probe.config", text);
        git.report_failures = false;
        const theirs = git.run(io, &.{ "config", "-f", "probe.config", "-z", "--get", "a.x" });
        git.report_failures = true;
        const parsed = Config.parseText(gpa, text, .local);
        if (theirs) |value| {
            defer gpa.free(value);
            var ours = try parsed;
            defer ours.deinit();
            try std.testing.expectEqualStrings(value[0 .. value.len - 1], ours.get("a.x").?);
        } else |_| try expect.failure(error.MalformedValue, parsed);
    }
}

test "path settings read as git config --type=path reads them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    git.report_failures = false;
    try git.writeFile(io, "here", "");
    try git.writeFile(io, "sub/file", "");
    const home = try git.home.?.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    try git.home.?.dir.writeFile(io, .{ .sub_path = "in-home", .data = "" });
    // `%(prefix)/` is git's own install directory, which relic has none of
    // (`interpolatePath`): left out.
    const values = [_][]const u8{
        "here",             ":(optional)here",            ":(optional)gone",     ":(optional)",
        ":(optional)sub",   ":(optional)sub/file",        ":(optional)sub/gone", ":(optional)gone/x",
        "~/in-home",        ":(optional)~/in-home",       ":(optional)~/gone",   "~",
        ":(optional)~",     ":(Optional)gone",            " :(optional)gone",    ":(optional) here",
        "::(optional)gone", ":(optional):(optional)here",
    };
    for (values) |value| {
        const text = try gpa.print("[p]\n\tv = \"{s}\"\n", .{value});
        defer gpa.free(text);
        try git.writeFile(io, "probe.config", text);
        var theirs = try git.capture(io, &.{ "config", "-f", "probe.config", "--type=path", "p.v" });
        defer theirs.deinit(gpa);
        var config = try Config.parseText(gpa, text, .local);
        defer config.deinit();
        config.sources.home = home;
        const ours = config.getPath(gpa, io, git.dir, "p.v");
        defer if (ours) |path| {
            if (path) |p| gpa.free(p);
        } else |_| {};
        errdefer std.debug.print("value: {s}\ngit: {d} {s}{s}\n", .{ value, theirs.code, theirs.stdout, theirs.stderr });
        // git prints the path, exits 1 for no value, dies for a bad one.
        switch (theirs.code) {
            0 => {
                try std.testing.expect(std.mem.endsWith(u8, theirs.stdout, "\n"));
                try std.testing.expectEqualStrings(theirs.stdout[0 .. theirs.stdout.len - 1], (try ours).?);
            },
            1 => try expect.equal(@as(?[]u8, null), try ours),
            else => try std.testing.expect(std.meta.isError(ours)),
        }
    }
}

test "integers and booleans read as git config --type reads them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    git.report_failures = false;
    for ([_][]const u8{ "0x10", "010", "08", "1_000", "2", "0", "-0x8k", "+3m", "1k ", "0x", "true", "Off", "", "nope" }) |value| {
        for ([_][]const u8{ "int", "bool" }) |kind| {
            const text = try gpa.print("[a]\n\tx = \"{s}\"\n", .{value});
            defer gpa.free(text);
            try git.writeFile(io, "probe.config", text);
            const flag = try gpa.print("--type={s}", .{kind});
            defer gpa.free(flag);
            const theirs = git.run(io, &.{ "config", "-f", "probe.config", flag, "a.x" });
            defer if (theirs) |t| gpa.free(t) else |_| {};
            var config = try Config.parseText(gpa, text, .local);
            defer config.deinit();
            var buf: [64]u8 = undefined;
            const ours: anyerror![]const u8 = if (kind[0] == 'i')
                (if (config.getInt(i64, "a.x", 0)) |n| std.mem.print(&buf, "{d}\n", .{n}) else |err| err)
            else
                (if (config.getBool("a.x", false)) |b| std.mem.print(&buf, "{}\n", .{b}) else |err| err);
            if (theirs) |t| {
                std.testing.expectEqualStrings(t, try ours) catch |err| {
                    std.debug.print("{s} as {s}\n", .{ value, kind });
                    return err;
                };
            } else |_| std.testing.expect(std.meta.isError(ours)) catch |err| {
                std.debug.print("{s} as {s}: git refuses it\n", .{ value, kind });
                return err;
            };
        }
    }
}

test "integers take git's size suffixes" {
    try expect.equal(@as(i64, 1024), try parseInteger(i64, "1k"));
    try expect.equal(@as(i64, 5 * 1024 * 1024), try parseInteger(i64, "5M"));
    try expect.equal(@as(i64, -7), try parseInteger(i64, "-7"));
    try expect.failure(error.NotAnInteger, parseInteger(i64, "x"));
    // git's `int` stops at its range, as `git_parse_signed` does.
    try expect.equal(@as(c_int, std.math.maxInt(c_int)), try parseInteger(c_int, "2147483647"));
    try expect.failure(error.OutOfRange, parseInteger(c_int, "2g"));
    try expect.failure(error.OutOfRange, parseInteger(c_int, "-2147483649"));
    try expect.failure(error.OutOfRange, parseInteger(i64, "9223372036854775808"));
}

test "typed getters unquote values before parsing them" {
    const gpa = std.testing.allocator;
    var config = try Config.parseText(gpa, "[typed]\n" ++
        "\tflag = \"true\"\n" ++
        "\tsize = \"5k\"\n" ++
        "\tpath = \"~/a b\"\n", .local);
    defer config.deinit();
    config.sources.home = "/home/ada";

    try std.testing.expect(try config.getBool("typed.flag", false));
    try expect.equal(@as(i64, 5 * 1024), try config.getInt(i64, "typed.size", 0));
    const path = (try config.getPath(gpa, std.testing.io, Io.Dir.cwd(), "typed.path")).?;
    defer gpa.free(path);
    try std.testing.expectEqualStrings("/home/ada/a b", path);
}

test "path settings read as git_config_pathname: :(optional), bare names, a stat failing" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "here", .data = "" });

    const Case = struct { []const u8, PathSettingError!?[]const u8 };
    const cases = [_]Case{
        .{ "[p]\n\tv = :(optional)here\n", "here" },
        .{ "[p]\n\tv = :(optional)gone\n", null },
        .{ "[p]\n\tv = :(optional)\n", null },
        .{ "[p]\n\tv = :(optional)~/x\n", null },
        .{ "[p]\n\tv = ~/x\n", "/home/ada/x" },
        .{ "[p]\n\tv = gone\n", "gone" },
        .{ "[p]\n\tv = ~nosuchuser-relic/x\n", error.UnexpandablePath },
        .{ "[p]\n\tv\n", error.MissingPath },
        // Every value is read, as git's callback reads it: a bad one stops
        // the reading wherever it is, a missing optional file is no value.
        .{ "[p]\n\tv\n\tv = here\n", error.MissingPath },
        .{ "[p]\n\tv = here\n\tv = :(optional)gone\n", null },
        .{ "[p]\n\tv = :(optional)gone\n\tv = :(optional)here\n", "here" },
    };
    for (cases) |case| {
        var config = try Config.parseText(gpa, case[0], .local);
        defer config.deinit();
        config.sources.home = "/home/ada";
        const got = config.getPath(gpa, io, tmp.dir, "p.v");
        defer if (got) |path| {
            if (path) |p| gpa.free(p);
        } else |_| {};
        if (case[1]) |want| {
            const path = try got;
            if (want) |w| try std.testing.expectEqualStrings(w, path.?) else try expect.equal(@as(?[]u8, null), path);
        } else |err| try expect.failure(err, got);
    }

    // A stat failing other than ENOENT is a setting git dies on: a
    // directory that cannot be searched, and a file standing where a
    // directory would be (ENOTDIR, which std's macOS stat reads as
    // `FileNotFound` and airlock's tells apart).
    if (builtin.target.os.tag == .windows) return;
    try tmp.dir.createDir(io, "shut", .fromMode(0));
    defer tmp.dir.setFilePermissions(io, "shut", .fromMode(0o755), .{}) catch {};
    var unstatable: std.ArrayList([]const u8) = .empty;
    defer unstatable.deinit(gpa);
    // Root searches any directory.
    const euid = if (builtin.target.os.tag == .linux) std.os.linux.geteuid() else std.c.geteuid();
    if (euid != 0) try unstatable.append(gpa, "[p]\n\tv = :(optional)shut/x\n");
    try unstatable.append(gpa, "[p]\n\tv = :(optional)here/below\n");
    for (unstatable.items) |text| {
        var config = try Config.parseText(gpa, text, .local);
        defer config.deinit();
        try expect.failure(error.UnstatablePath, config.getPath(gpa, io, tmp.dir, "p.v"));
    }
}

test "relative includes start beside the including file" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "cfg", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "cfg/main", .data = "[include]\n\tpath = child\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "cfg/child", .data = "[fixture]\n\tvalue = nested\n" });

    var config = try Config.openFile(gpa, io, .{ .dir = .of(tmp.dir), .sub_path = "cfg/main" }, .{ .level = .local });
    defer config.deinit();
    try std.testing.expectEqualStrings("nested", config.get("fixture.value").?);
    try std.testing.expectEqualStrings("cfg/child", config.origin("fixture.value").?.path);
}

test "an include is read as git's handle_path_include reads it: a missing file skipped, a broken one an error, a path expanded" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "cfg", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "cfg/broken", .data = "[unclosed\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "cfg/child", .data = "[fixture]\n\tvalue = nested\n" });
    const Case = struct { main: []const u8, want: ?[]const u8 = null, err: ?anyerror = null };
    for ([_]Case{
        .{ .main = "[include]\n\tpath = missing\n[fixture]\n\tvalue = own\n", .want = "own" },
        .{ .main = "[include]\n\tpath = broken\n", .err = error.MalformedSectionHeader },
        .{ .main = "[include]\n\tpath = %(prefix)/etc/x\n", .err = error.UnexpandablePath },
        .{ .main = "[include]\n\tpath = ~/child\n", .want = "nested" },
    }) |case| {
        try tmp.dir.writeFile(io, .{ .sub_path = "cfg/main", .data = case.main });
        const home = try tmp.dir.realPathFileAlloc(io, "cfg", gpa);
        defer gpa.free(home);
        var config = Config.openFile(gpa, io, .{ .dir = .of(tmp.dir), .sub_path = "cfg/main" }, .{ .level = .local, .home = home }) catch |err| {
            try expect.equal(case.err.?, err);
            continue;
        };
        defer config.deinit();
        try std.testing.expect(case.err == null);
        try std.testing.expectEqualStrings(case.want.?, config.get("fixture.value").?);
    }
    // From the command line, a relative path names no file.
    try expect.failure(error.RelativeIncludeOutsideFile, Config.open(gpa, io, .{ .pairs = &.{.{ .name = "include.path", .value = "child" }} }, .{}));
    try expect.failure(error.RelativeIncludeOutsideFile, Config.open(gpa, io, .{ .pairs = &.{.{ .name = "includeIf.gitdir:./x/.path", .value = "/child" }} }, .{}));
}

test "an included file is read where its include stands, and a value written after it wins, as in git" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "inc", "[probe]\n\tv = inc one\n[include]\n\tpath = deeper\n[probe]\n\tv = inc two\n");
    try git.writeFile(io, "deeper", "[probe]\n\tv = deeper\n");
    for ([_][]const u8{
        "[include]\n\tpath = inc\n[probe]\n\tv = after\n",
        "[probe]\n\tv = before\n[include]\n\tpath = inc\n",
        "[probe]\n\tv = before\n[include]\n\tpath = inc\n\tpath = missing\n\tpath = deeper\n[probe]\n\tv = after\n",
        "[includeIf \"onbranch:none\"]\n\tpath = inc\n[include]\n\tpath = deeper\n[probe]\n\tv = after\n",
    }) |text| {
        try git.writeFile(io, "main", text);
        const theirs = try git.run(io, &.{ "config", "--includes", "-f", "main", "--get-all", "probe.v" });
        defer gpa.free(theirs);
        var config = try Config.openFile(gpa, io, .{ .dir = .of(git.dir), .sub_path = "main" }, .{ .level = .local });
        defer config.deinit();
        try expectAll(&config, "probe.v", theirs);
        // The last value git reads is the one that decides.
        const last = std.mem.trimEnd(u8, theirs, "\n");
        const start = if (std.mem.findScalarLast(u8, last, '\n')) |nl| nl + 1 else 0;
        try std.testing.expectEqualStrings(last[start..], config.get("probe.v").?);
    }
}

/// Every value of `name` in `config`, a line each, against `want`.
fn expectAll(config: *const Config, name: []const u8, want: []const u8) !void {
    const gpa = std.testing.allocator;
    const values = try config.all(name);
    defer gpa.free(values);
    var ours: std.Io.Writer.Allocating = .init(gpa);
    defer ours.deinit();
    for (values) |value| try ours.writer.print("{s}\n", .{value});
    try std.testing.expectEqualStrings(want, ours.written());
}

test "an included file's values keep their place through an edit, a renamed section and new command-line values" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "inc", .data = "[probe]\n\tv = included\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "main", .data = "[old]\n\tpath = inc\n[include]\n\tpath = inc\n[probe]\n\tv = after\n" });
    var config = try Config.open(gpa, io, .{ .local = .{ .dir = .of(tmp.dir), .sub_path = "main" } }, .{});
    defer config.deinit();
    try config.setIn(.local, "old.other", "x");
    try expectAll(&config, "probe.v", "included\nafter\n");
    _ = try config.renameSectionIn(.local, "old", "new");
    try expectAll(&config, "probe.v", "included\nafter\n");

    var published = try config.withCommandValues(io, &.{}, &.{.{ .name = "probe.v", .value = "command" }});
    defer published.deinit();
    try expectAll(&published, "probe.v", "included\nafter\ncommand\n");

    // The file goes with the line that brought it in.
    try config.unsetIn(.local, "include.path");
    try expectAll(&config, "probe.v", "after\n");
}

test "a full name splits at the first dot and the last" {
    const a = splitFullName("core.autocrlf").?;
    try std.testing.expectEqualStrings("core", a.section);
    try std.testing.expect(a.subsection == null);
    try std.testing.expectEqualStrings("autocrlf", a.name);

    const b = splitFullName("url.https://example.com/.insteadOf").?;
    try std.testing.expectEqualStrings("url", b.section);
    try std.testing.expectEqualStrings("https://example.com/", b.subsection.?);
    try std.testing.expectEqualStrings("insteadOf", b.name);
}

test "setting a value rewrites one line and leaves the rest alone" {
    const gpa = std.testing.allocator;
    const original =
        "# keep me\n" ++
        "[core]\n" ++
        "\t; and me\n" ++
        "\tautocrlf = input\n" ++
        "\tbare = false\n" ++
        "\n" ++
        "[user]\n" ++
        "\tname = Ada\n" ++
        "\n";
    var config = try Config.parseText(gpa, original, .local);
    defer config.deinit();
    config.files.items[0].writable = true;

    try config.set("core.autocrlf", "true");
    const after = try config.renderWritable();
    defer gpa.free(after);
    try std.testing.expectEqualStrings("# keep me\n" ++
        "[core]\n" ++
        "\t; and me\n" ++
        "\tautocrlf = true\n" ++
        "\tbare = false\n" ++
        "\n" ++
        "[user]\n" ++
        "\tname = Ada\n" ++
        "\n", after);
    try std.testing.expectEqualStrings("true", config.get("core.autocrlf").?);
}

test "setting a bare variable inserts an equals sign, as git does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try expectSetsAgree(&git, "[core]\n\tbare\n", &.{.{ "core.bare", "false" }});

    var config = try Config.parseText(gpa, "[core]\n\tbare\n", .local);
    defer config.deinit();
    config.files.items[0].writable = true;
    try config.set("core.bare", "true");
    const after = try config.renderWritable();
    defer gpa.free(after);
    try std.testing.expectEqualStrings("[core]\n\tbare = true\n", after);
    try std.testing.expectEqualStrings("true", config.get("core.bare").?);
}

test "a name is followed by a line break or an equals sign, and by nothing else git refuses" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    const lines = [_][]const u8{
        "\tbare # c\n", "\tbare ; c\n", "\tbare\r\n",     "\tbare x\n",  "\tbare \r= 1\n",
        "\tbare\t\n",   "\tbare",       "\tbare\r",       "\tb-1 = 2\n", "\t1b = 2\n",
        "\tb_1 = 2\n",  "\tbare=\n",    "\tbare = # c\n",
    };
    for (lines) |line| {
        const text = try gpa.print("[core]\n{s}", .{line});
        defer gpa.free(text);
        try git.writeFile(io, "probe.config", text);
        git.report_failures = false;
        const git_ok = if (git.run(io, &.{ "config", "-f", "probe.config", "--list" })) |out| blk: {
            gpa.free(out);
            break :blk true;
        } else |err| switch (err) {
            error.GitFailed => false,
            else => return err,
        };
        const ours_ok = if (Config.parseText(gpa, text, .local)) |parsed| blk: {
            var c = parsed;
            c.deinit();
            break :blk true;
        } else |_| false;
        if (git_ok != ours_ok) {
            std.debug.print("line {any}: git says {}, this says {}\n", .{ line, git_ok, ours_ok });
            return error.TestExpectedEqual;
        }
    }
}

test "a new value joins its section and a new section is appended" {
    const gpa = std.testing.allocator;
    var config = try Config.parseText(gpa, "[core]\n" ++
        "\tbare = false\n", .local);
    defer config.deinit();
    config.files.items[0].writable = true;

    try config.set("core.autocrlf", "input");
    try config.set("user.name", "Ada Lovelace");
    const after = try config.renderWritable();
    defer gpa.free(after);
    try std.testing.expectEqualStrings("[core]\n" ++
        "\tbare = false\n" ++
        "\tautocrlf = input\n" ++
        "[user]\n" ++
        "\tname = Ada Lovelace\n", after);
    try std.testing.expectEqualStrings("input", config.get("core.autocrlf").?);
    try std.testing.expectEqualStrings("Ada Lovelace", config.get("user.name").?);
}

test "a new section owns its parsed name" {
    const gpa = std.testing.allocator;
    var config = try Config.parseText(gpa, "[core]\n\tbare = false\n", .local);
    defer config.deinit();
    config.files.items[0].writable = true;
    const full_name = try gpa.dupe(u8, "fresh.value");
    try config.set(full_name, "kept");
    @memset(full_name, 'x');
    gpa.free(full_name);

    try std.testing.expectEqualStrings("kept", config.get("fresh.value").?);
    const rendered = try config.renderWritable();
    defer gpa.free(rendered);
    try std.testing.expect(std.mem.find(u8, rendered, "[fresh]\n\tvalue = kept\n") != null);
}

test "unsetting removes only the matching lines" {
    const gpa = std.testing.allocator;
    var config = try Config.parseText(gpa, "[core]\n" ++
        "\tbare = false\n" ++
        "\tautocrlf = input\n" ++
        "# a comment\n" ++
        "[user]\n" ++
        "\tname = Ada\n" ++
        "\n", .local);
    defer config.deinit();
    config.files.items[0].writable = true;
    try config.unset("core.autocrlf");
    const after = try config.renderWritable();
    defer gpa.free(after);
    try std.testing.expectEqualStrings("[core]\n" ++
        "\tbare = false\n" ++
        "# a comment\n" ++
        "[user]\n" ++
        "\tname = Ada\n" ++
        "\n", after);
    try std.testing.expect(config.get("core.autocrlf") == null);
}

test "a value set at one level lands in that level's file, not the last writable one" {
    const gpa = std.testing.allocator;
    var config = try Config.parseText(gpa, "[core]\n\tbare = false\n", .local);
    defer config.deinit();
    config.files.items[0].writable = true;
    var worktree = try Config.parseText(gpa, "[core]\n\tsparseCheckout = true\n", .worktree);
    defer worktree.deinit();
    // The second file joins the first, as `Repository.open` reads them.
    const text = try gpa.dupe(u8, worktree.files.items[0].text);
    const path = gpa.dupe(u8, "config.worktree") catch |err| {
        gpa.free(text);
        return err;
    };
    _ = try config.addParsedFile(path, text, .worktree, true);

    try config.setIn(.local, "submodule.lib.url", "../lib");
    const local = try config.files.items[0].render();
    defer gpa.free(local);
    try std.testing.expectEqualStrings("[core]\n\tbare = false\n[submodule \"lib\"]\n\turl = ../lib\n", local);
    try std.testing.expectEqualStrings("../lib", config.get("submodule.lib.url").?);

    try config.unsetIn(.local, "submodule.lib.url");
    try std.testing.expect(config.get("submodule.lib.url") == null);
    try expect.failure(error.NoWritableSource, config.setIn(.global, "user.name", "x"));
}

test "a section is one to edit exactly where git finds one, and both edits then find it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    git.report_failures = false;
    const cases = [_]struct { text: []const u8, name: []const u8 = "s.a", found: bool }{
        .{ .text = "[s \"a\"]\n\tx = 1\n", .found = true },
        .{ .text = "[y]\n  [s \"a\"] x = 1\n", .found = true },
        .{ .text = "[s.a]\n\tx = 1\n", .found = true },
        .{ .text = "\xEF\xBB\xBF[s \"a\"]\n\tx = 1\n", .found = false },
        .{ .text = "[y] [s \"a\"]\n\tx = 1\n", .found = false },
        .{ .text = "[S \"a\"]\n\tx = 1\n", .found = false },
        .{ .text = "[s \"a]b\"]\n\tx = 1\n", .name = "s.a]b", .found = false },
    };
    for (cases) |case| {
        errdefer std.debug.print("in {s}", .{case.text});
        for ([_][]const []const u8{ &.{ "config", "rename-section", "-f", "probe.config", case.name, "s.n" }, &.{ "config", "remove-section", "-f", "probe.config", case.name } }) |args| {
            try git.writeFile(io, "probe.config", case.text);
            if (case.found) try git.exec(io, args) else try expect.failure(error.GitFailed, git.exec(io, args));
        }
        for ([_]bool{ true, false }) |rename| {
            var config = try Config.parseText(gpa, case.text, .local);
            defer config.deinit();
            config.files.items[0].writable = true;
            try expect.equal(case.found, config.hasSectionIn(.local, case.name));
            if (!case.found) continue;
            const edited = if (rename) try config.renameSectionIn(.local, case.name, "s.n") != 0 else try config.removeSectionIn(.local, "s", case.name["s.".len..]);
            try std.testing.expect(edited);
        }
    }
}

test "removing a section takes its header and every line up to the next one, as git does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const text = "[core]\n\tbare = false\n" ++
        "[submodule \"lib\"]\n\tactive = true\n# kept by nobody\n\turl = ../lib\n" ++
        "[submodule \"other\"]\n\turl = ../other\n" ++
        "[submodule \"lib\"]\n\tupdate = none\n\n" ++
        "[user]\n\tname = Ada\n";
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "probe.config", text);
    try git.exec(io, &.{ "config", "-f", "probe.config", "--remove-section", "submodule.lib" });
    const theirs = try git.readFile(io, "probe.config");
    defer gpa.free(theirs);

    var config = try Config.parseText(gpa, text, .local);
    defer config.deinit();
    config.files.items[0].writable = true;
    try std.testing.expect(try config.removeSectionIn(.local, "submodule", "lib"));
    try std.testing.expect(!try config.removeSectionIn(.local, "submodule", "lib"));
    const ours = try config.renderWritable();
    defer gpa.free(ours);
    try std.testing.expectEqualStrings(theirs, ours);
    try std.testing.expectEqualStrings("../other", config.get("submodule.other.url").?);
}

test "a section is renamed and copied as git renames and copies it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // Headers in each spelling git matches or passes over, a value on a
    // header's own line, blanks after one, and the section twice.
    const text = "[core]\n\tbare = false\n" ++
        "[branch \"topic\"]\n\tremote = origin\n# about topic\n\tmerge = refs/heads/topic\n" ++
        "  [branch \"topic\"] rebase = true\n" ++
        "[branch \"topic\"]   \n\tdescription = twice\n" ++
        "[Branch \"topic\"]\n\tkept = as spelled\n" ++
        "[branch \"topical\"]\n\tremote = elsewhere\n" ++
        "[branch \"to\\\"pic\"]\n\tremote = quoted\n" ++
        "[branch \"topic\"] # last\n\tremote = again";
    const cases = [_]struct { old: []const u8, new: []const u8 }{
        .{ .old = "branch.topic", .new = "branch.moved" },
        .{ .old = "branch.to\"pic", .new = "branch.back\\slash" },
    };
    for (cases) |case| {
        var git = try testgit.Repo.init(gpa, io, &.{});
        defer git.deinit();
        try git.writeFile(io, "probe.config", text);
        try git.exec(io, &.{ "config", "rename-section", "-f", "probe.config", case.old, case.new });
        const theirs = try git.readFile(io, "probe.config");
        defer gpa.free(theirs);
        var config = try Config.parseText(gpa, text, .local);
        defer config.deinit();
        config.files.items[0].writable = true;
        _ = try config.renameSectionIn(.local, case.old, case.new);
        const ours = try config.renderWritable();
        defer gpa.free(ours);
        try std.testing.expectEqualStrings(theirs, ours);
    }
    {
        // git's command dies on a section that is not there; the
        // rename under it finds none and changes nothing.
        var config = try Config.parseText(gpa, text, .local);
        defer config.deinit();
        config.files.items[0].writable = true;
        try expect.equal(@as(usize, 0), try config.renameSectionIn(.local, "branch.none", "branch.still"));
        const ours = try config.renderWritable();
        defer gpa.free(ours);
        try std.testing.expectEqualStrings(text, ours);
    }

    // git copies a section only for `git branch -c`, which copies the
    // branch's. The last line is a whole one: after one that is not, git
    // writes the copy's header into its value.
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    try git.exec(io, &.{ "branch", "topic" });
    const local = try git.readFile(io, ".git/config");
    defer gpa.free(local);
    const before = try std.mem.concat(gpa, u8, &.{ local, text, "\n" });
    defer gpa.free(before);
    try git.writeFile(io, ".git/config", before);
    try git.exec(io, &.{ "branch", "-c", "topic", "copied" });
    const theirs = try git.readFile(io, ".git/config");
    defer gpa.free(theirs);
    var config = try Config.parseText(gpa, before, .local);
    defer config.deinit();
    config.files.items[0].writable = true;
    try expect.equal(@as(usize, 4), try config.copySectionIn(.local, "branch.topic", "branch.copied"));
    const ours = try config.renderWritable();
    defer gpa.free(ours);
    try std.testing.expectEqualStrings(theirs, ours);
    try std.testing.expectEqualStrings("again", config.get("branch.copied.remote").?);

    try expect.failure(error.InvalidSectionName, config.renameSectionIn(.local, "branch.copied", "bad name.x"));
    try expect.failure(error.InvalidSectionName, config.copySectionIn(.local, "branch.copied", ""));
}

test "a header reads as git reads it, and a header git refuses is refused" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    const headers = [_][]const u8{
        "[s \"a\\\"b\"]",      "[s \"a\\\\b\"]",   "[s \"a\\qb\"]",  "[S.Sub]",
        "[S.Sub.Deep]",        "[ core]",          "[core ]",        "[ \"x\"]",
        "[core.]",             "[.a]",             "[.]",            "[]",
        "[s  \t \"a\"]",       "[s \"a\" ]",       "[s\"a\"]",       "[s \"a\\\nb\"]",
        "[s \"a\nb\"]",        "[s \"a\rb\"]",     "[s \"a\r\nb\"]", "[core] bare = true",
        "[core] # c",          "[core]]",          "[core][user]",   "[Core_x]",
        "[s \"a]b\"]",         "[s \"a\"b\"]",     "[s \"\" ]",      "[s \"\"]",
        "[s.]",                "[s \"a\"\n]",      "[s \"a\\\"]",    "[a.B \"C\"]",
        "[Remote \"Origin\"]", "[s \"a;b#c\"]",    "[s \"t\tb\"]",   "[s \"\xc3\xa9\"]",
        "\xEF\xBB\xBF[core]",  "[core]\r",         "# c \\\n[core]", "[s \"a b\"]",
        "[s \"a\\",            "[core",            "[s \"a",         "[a-b.C-d]",
        "; x\n[core]\t; y",    "[s \"a\\\r\nb\"]", "[s\t\"a\"]",     "[s \"x\"]]",
    };
    for (headers) |header| {
        const text = try gpa.print("{s}\n\tx = 1\n", .{header});
        defer gpa.free(text);
        try git.writeFile(io, "probe.config", text);
        git.report_failures = false;
        const listed: ?[]u8 = git.run(io, &.{ "config", "-f", "probe.config", "--list", "-z" }) catch |err| switch (err) {
            error.GitFailed => null,
            else => return err,
        };
        defer if (listed) |l| gpa.free(l);

        var config = Config.parseText(gpa, text, .local) catch |err| {
            if (listed == null) continue;
            std.debug.print("{any}: git reads it, this says {t}\n", .{ header, err });
            return error.TestExpectedEqual;
        };
        defer config.deinit();
        const theirs = listed orelse {
            std.debug.print("{any}: git refuses it, this reads it\n", .{header});
            return error.TestExpectedEqual;
        };
        var ours: std.Io.Writer.Allocating = .init(gpa);
        defer ours.deinit();
        for (config.entries.items) |entry| {
            try ours.writer.writeAll(entry.section);
            if (entry.has_subsection) try ours.writer.print(".{s}", .{entry.subsection});
            const value = try gpa.dupe(u8, entry.value orelse "");
            defer gpa.free(value);
            try ours.writer.print(".{s}\n{s}\x00", .{ entry.name, value });
        }
        std.testing.expectEqualStrings(theirs, ours.written()) catch |err| {
            std.debug.print("header {any}\n", .{header});
            return err;
        };
    }
}

test "a value reads as git reads it, carriage returns and all" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // A carriage return inside a value is git 2.45's to read as this does.
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    const lines = [_][]const u8{
        "\ty = p\rq\n",        "\ty = p\r",           "\ty = p\r \n",         "\ty = \rp\n",
        "\ty = p\r\r\n",       "\ty = p \r q\n",      "\ty = p\t\n",          "\ty = p\rq # c\n",
        "\ty = p\tq  r\n",     "\ty = \"q\r\" x\r\n", "\ty = a\\\r\nb\r\n",   "\ty = a\\\nb\n",
        "\ty = \" p \"\t\n",   "\ty = p;q\n",         "\ty = \"p;q\"\n",      "\ty =\r\n",
        // Blanks before the value's first byte, whatever stands between.
        "\ty = \\\n\t\tp q\n", "\ty = \\\r\n  p\r\n", "\ty = \"\"  p\n",      "\ty = \"\" \\\n p\n",
        "\ty = \\\n \\\n p\n", "\ty = \\\n  \n",      "\ty = \"\" \"  p\"\n", "\ty = \\\n # c\n",
        "\ty = a \\\n  b\n",   "\ty = a \"\" \n",
    };
    for (lines) |line| {
        const text = try gpa.print("[a]\n{s}", .{line});
        defer gpa.free(text);
        try git.writeFile(io, "probe.config", text);
        const theirs = try git.run(io, &.{ "config", "-f", "probe.config", "-z", "--get", "a.y" });
        defer gpa.free(theirs);

        var config = try Config.parseText(gpa, text, .local);
        defer config.deinit();
        const ours = try gpa.dupe(u8, config.get("a.y").?);
        defer gpa.free(ours);
        const ours_z = try gpa.print("{s}\x00", .{ours});
        defer gpa.free(ours_z);
        std.testing.expectEqualStrings(theirs, ours_z) catch |err| {
            std.debug.print("line {any}\n", .{line});
            return err;
        };
    }
}

test "a name git refuses to write is refused here, and every other one is written" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    const keys = [_][]const u8{
        "s.a\nb.x", ".a.x",    "s_x.y",  "s.a.1y", "s.a.",    "sx",       "s.a.y_z",  ".x",
        "a..x",     "a.b c.x", "a b.x",  "a.x-y",  "a.-x",    "A.B.C.D",  "a.\"\\.x", "a.b\r.x",
        "a.b.x.",   "a.x",     "1a.b.x", "a.1x",   "a-b.c-d", "a.b\tc.x",
    };
    for (keys) |key| {
        git.report_failures = false;
        const git_ok = if (git.run(io, &.{ "config", "-f", "probe.config", key, "1" })) |out| blk: {
            gpa.free(out);
            break :blk true;
        } else |err| switch (err) {
            error.GitFailed => false,
            else => return err,
        };
        const ours_ok = if (checkKey(key)) |_| true else |_| false;
        if (git_ok != ours_ok) {
            std.debug.print("key {any}: git says {}, this says {}\n", .{ key, git_ok, ours_ok });
            return error.TestExpectedEqual;
        }
    }
}

/// Run each `git config -f probe.config <key> <value>` in `git`, and the
/// same `set` here over the same starting text; the two files must be the
/// same bytes, and git must read back every value set here.
fn expectSetsAgree(git: *testgit.Repo, start: []const u8, sets: []const [2][]const u8) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    try git.writeFile(io, "probe.config", start);
    var config = try Config.parseText(gpa, start, .local);
    defer config.deinit();
    config.files.items[0].writable = true;
    for (sets) |pair| {
        try git.exec(io, &.{ "config", "-f", "probe.config", pair[0], pair[1] });
        try config.set(pair[0], pair[1]);
    }
    const theirs = try git.readFile(io, "probe.config");
    defer gpa.free(theirs);
    const ours = try config.renderWritable();
    defer gpa.free(ours);
    try std.testing.expectEqualStrings(theirs, ours);

    // The other direction: git reads what this wrote.
    try git.writeFile(io, "ours.config", ours);
    for (sets) |pair| {
        // git adds `a.B.x` to `[a.b]`, where it reads as `a.b.x`: a name
        // git cannot read back after setting it is one this cannot either.
        git.report_failures = false;
        const read = git.run(io, &.{ "config", "-f", "ours.config", "--get-all", pair[0] }) catch |err| switch (err) {
            error.GitFailed => {
                try std.testing.expect(config.get(pair[0]) == null);
                continue;
            },
            else => return err,
        };
        defer gpa.free(read);
        const want = try gpa.print("{s}\n", .{pair[1]});
        defer gpa.free(want);
        // A name git adds a line for rather than replaces reads back as more
        // than one value; the last is the one set.
        try std.testing.expect(std.mem.endsWith(u8, read, want));
        const value = try gpa.dupe(u8, config.get(pair[0]).?);
        defer gpa.free(value);
        try std.testing.expectEqualStrings(pair[1], value);
    }
}

test "setting values writes the bytes git config writes, headers and escapes included" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // git quotes a value holding a carriage return from 2.45 on.
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();

    try expectSetsAgree(&git, "", &.{
        .{ "Core.AutoCRLF", "true" },
        .{ "s.a\"b\\c.X", "1" },
        .{ "S.Sub.x", "2" },
        .{ "v.q.v1", "a\"b\\c" },
        .{ "v.q.v2", " lead" },
        .{ "v.q.v3", "tab\tx" },
        .{ "v.q.v4", "semi;x" },
        .{ "v.q.v5", "cr\rx" },
        .{ "v.q.v6", "nl\nx" },
        .{ "v.q.v7", "" },
        .{ "v.q.v8", "trail " },
        .{ "v.q.v9", "hash#x" },
        .{ "s..y", "3" },
        .{ ".a.x", "4" },
        .{ "a.b c.x", "5" },
        .{ "url.https://example.com/a\"b.insteadOf", "x" },
        .{ "s.a\rb.x", "6" },
        .{ "Section.x", "7" },
        .{ "core.x", "8" },
    });
    // Into sections that are there: the older dotted spelling takes a new
    // name without regard to case, a quoted one only exactly; an empty
    // section takes it straight after its header; a header followed by a
    // comment, and a last line with no line break, gain one first.
    try expectSetsAgree(&git, "[a.b]\n\tx = 1\n[c \"D\"]\n\tx = 1\n", &.{
        .{ "a.B.y", "2" },
        .{ "a.B.x", "3" },
        .{ "c.d.x", "4" },
        .{ "A.b.z", "5" },
        .{ "C.D.z", "6" },
    });
    try expectSetsAgree(&git, "[core]\n\ta=1\n[user]\n[core]\n[x]\n", &.{.{ "core.c", "1" }});
    try expectSetsAgree(&git, "[core]\n\ta=1\n[user]\n[core]\n\tb=1\n[x]\n", &.{.{ "core.c", "1" }});
    try expectSetsAgree(&git, "[core] # c\n[user]\n", &.{.{ "core.x", "1" }});
    try expectSetsAgree(&git, "[core][user]\n", &.{.{ "core.x", "1" }});
    try expectSetsAgree(&git, "[core]", &.{.{ "core.x", "1" }});
    try expectSetsAgree(&git, "[a]\n\tx = 1", &.{ .{ "a.y", "1" }, .{ "b.y", "2" } });
    try expectSetsAgree(&git, "[s \"a\\\"b\"]\n\tx = 1\n[s \"a\\\\b\"]\n\tx = 1\n", &.{
        .{ "s.a\"b.x", "2" },
        .{ "s.a\\b.y", "3" },
        .{ "s.a\\\"b.z", "4" },
    });
    try expectSetsAgree(&git, "[s]\n\tx = 1\n[s \"\"]\n\tx = 1\n", &.{
        .{ "s..x", "2" },
        .{ "s.x", "3" },
    });
    try expectSetsAgree(&git, "\xEF\xBB\xBF[core]\r\n\tx = 1\r\n", &.{.{ "core.y", "2" }});
    try expectSetsAgree(&git, "\xEF\xBB\xBF[core]\r\n", &.{.{ "core.y", "2" }});
}

test "a section is removed and a value unset as git config matches them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    const start = "[Sub \"x\"]\n\ty=1\n[sub \"X\"]\n\ty=2\n[a.b]\n\tz=1\n[A.B]\n\tz=2\n[a \"b\"]\n\tz=3\n" ++
        "[s \"a\\\"b\"]\n\ty=1\n[a.b \"c\"]\n\tx=1\n[s \"\"]\n\tq=1\n[s]\n\tq=1\n";
    const Removal = struct { section: []const u8, subsection: ?[]const u8, full: []const u8 };
    const removals = [_]Removal{
        .{ .section = "Sub", .subsection = "x", .full = "Sub.x" },
        .{ .section = "sub", .subsection = "X", .full = "sub.X" },
        .{ .section = "sub", .subsection = "x", .full = "sub.x" },
        .{ .section = "a", .subsection = "b", .full = "a.b" },
        .{ .section = "s", .subsection = "a\"b", .full = "s.a\"b" },
        .{ .section = "a", .subsection = "b.c", .full = "a.b.c" },
        .{ .section = "s", .subsection = "", .full = "s." },
        .{ .section = "s", .subsection = null, .full = "s" },
    };
    for (removals) |removal| {
        try git.writeFile(io, "probe.config", start);
        git.report_failures = false;
        const git_removed = if (git.run(io, &.{ "config", "-f", "probe.config", "--remove-section", removal.full })) |out| blk: {
            gpa.free(out);
            break :blk true;
        } else |err| switch (err) {
            error.GitFailed => false,
            else => return err,
        };
        const theirs = try git.readFile(io, "probe.config");
        defer gpa.free(theirs);

        var config = try Config.parseText(gpa, start, .local);
        defer config.deinit();
        config.files.items[0].writable = true;
        const removed = try config.removeSectionIn(.local, removal.section, removal.subsection);
        const ours = try config.renderWritable();
        defer gpa.free(ours);
        expect.equal(git_removed, removed) catch |err| {
            std.debug.print("--remove-section {s}\n", .{removal.full});
            return err;
        };
        try std.testing.expectEqualStrings(theirs, ours);
    }

    // `--unset` matches the subsection exactly, even under the dotted
    // spelling that takes a new value without regard to case.
    const unset_start = "[a.b]\n\tx = 1\n\ty = 1\n[s \"a\\\"b\"]\n\tx = 1\n\ty = 1\n[s \"\"]\n\tx = 1\n\ty = 1\n";
    const unsets = [_][]const u8{ "a.B.x", "a.b.x", "s.a\"b.x", "s..x", "s.x" };
    for (unsets) |key| {
        try git.writeFile(io, "probe.config", unset_start);
        git.report_failures = false;
        if (git.run(io, &.{ "config", "-f", "probe.config", "--unset", key })) |out| gpa.free(out) else |err| switch (err) {
            error.GitFailed => {},
            else => return err,
        }
        const theirs = try git.readFile(io, "probe.config");
        defer gpa.free(theirs);
        var config = try Config.parseText(gpa, unset_start, .local);
        defer config.deinit();
        config.files.items[0].writable = true;
        try config.unset(key);
        const ours = try config.renderWritable();
        defer gpa.free(ours);
        try std.testing.expectEqualStrings(theirs, ours);
    }
}

test "a value given on the command line is taken as it is, under any subsection" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var config = try Config.open(gpa, io, .{ .command = &.{
        "s.a\"b\\c.x=semi;colon # not a comment",
        "core.bare",
    } }, .{});
    defer config.deinit();
    const value = try gpa.dupe(u8, config.get("s.a\"b\\c.x").?);
    defer gpa.free(value);
    try std.testing.expectEqualStrings("semi;colon # not a comment", value);
    try std.testing.expect(try config.getBool("core.bare", false));
    try expect.failure(error.InvalidKey, Config.open(gpa, io, .{ .command = &.{"core_x.y=1"} }, .{}));
}

test "a variable's name reads lower-cased, as git config --list prints it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    const text = "[Core]\n\tAutoCRLF = true\n\tIgnoreCase\n[Remote \"Origin\"]\n\tURL = x\n";
    try git.writeFile(io, "probe.config", text);
    const theirs = try git.run(io, &.{ "config", "-f", "probe.config", "--list", "-z" });
    defer gpa.free(theirs);

    var config = try Config.parseText(gpa, text, .local);
    defer config.deinit();
    var ours: std.Io.Writer.Allocating = .init(gpa);
    defer ours.deinit();
    for (config.entries.items) |entry| {
        try ours.writer.print("{s}.", .{entry.section});
        if (entry.has_subsection) try ours.writer.print("{s}.", .{entry.subsection});
        try ours.writer.writeAll(entry.name);
        if (entry.value) |v| try ours.writer.print("\n{s}", .{v});
        try ours.writer.writeByte(0);
    }
    try std.testing.expectEqualStrings(theirs, ours.written());

    // A name set here is written as it was given, as git writes it, and
    // read back lower-cased.
    config.files.items[0].writable = true;
    try config.set("core.FileMode", "false");
    try config.set("core.AUTOcrlf", "input");
    const rendered = try config.renderWritable();
    defer gpa.free(rendered);
    try std.testing.expect(std.mem.find(u8, rendered, "\tFileMode = false\n") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "\tAutoCRLF = input\n") != null);
    try std.testing.expectEqualStrings("filemode", config.find("core.filemode").?.name);
}

test "a variable before any section is read as git reads it, under no name a lookup reaches" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    const texts = [_][]const u8{
        "x = 1\n[core]\n\ty = 2\n",
        "x\n",
        "  X = a b # c\n[a]\n\tZ = 3\nw = 4\n",
        "\xEF\xBB\xBFx = 1\n",
    };
    for (texts) |text| {
        try git.writeFile(io, "probe.config", text);
        const theirs = try git.run(io, &.{ "config", "-f", "probe.config", "--list", "-z" });
        defer gpa.free(theirs);
        var config = try Config.parseText(gpa, text, .local);
        defer config.deinit();
        var ours: std.Io.Writer.Allocating = .init(gpa);
        defer ours.deinit();
        for (config.entries.items) |entry| {
            if (entry.section.len != 0 or entry.has_subsection) try ours.writer.print("{s}.", .{entry.section});
            if (entry.has_subsection) try ours.writer.print("{s}.", .{entry.subsection});
            try ours.writer.print("{s}", .{entry.name});
            if (entry.value) |v| try ours.writer.print("\n{s}", .{v});
            try ours.writer.writeByte(0);
        }
        try std.testing.expectEqualStrings(theirs, ours.written());
        // git will not look one up either: the name has no section.
        try std.testing.expect(config.get("x") == null);
    }
}

test "fuzz: any bytes are a configuration or a named error" {
    try shakedown.check(std.testing.allocator, {}, fuzzConfig, .{
        .regressions = &.{
            // `\tA=`, twelve zero bytes and a last backslash.
            "10:9:41:3d:0:0:0:0:0:0:0:0:0:0:0:0:5c",
        },
    });
}

/// What git reads `text` as, its `config --list -z`. Caller-owned.
fn gitReads(git: *testgit.Repo, io: std.Io, text: []const u8) ![]u8 {
    try git.writeFile(io, "probe.config", text);
    return git.run(io, &.{ "config", "-f", "probe.config", "--list", "-z" });
}

test "a setting written after a file's unfinished last line leaves that line's value as it was" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    const Text = struct { text: []const u8, value: []const u8 };
    // A backslash at the end of a file, or before its last line break, leaves
    // the value open: git 2.56 itself writes the next header into it.
    const texts = [_]Text{
        .{ .text = "[a]\n\tb = x\\", .value = "x" },
        .{ .text = "[a]\n\tb = x \\", .value = "x " },
        .{ .text = "[a]\n\tb = x\\\n", .value = "x" },
        .{ .text = "[a]\n\tb = x\\\r\n", .value = "x" },
        .{ .text = "[a]\n\tb = x\\\n\\", .value = "x" },
        .{ .text = "[a] b=\\", .value = "" },
        .{ .text = "[a]\n\tb = x", .value = "x" },
        .{ .text = "[a]\n\tb = x # c\\", .value = "x" },
        .{ .text = "[a]\n\tb = x\\\\", .value = "x\\" },
    };
    const Write = enum { new_section, same_section, in_place, copy };
    for (texts) |case| for (std.enums.values(Write)) |write| {
        // git copies nothing of a header's own line.
        if (write == .copy and std.mem.startsWith(u8, case.text, "[a] ")) continue;
        errdefer std.debug.print("{t} after {f}\n", .{ write, std.zig.fmtString(case.text) });
        const before = try gitReads(&git, io, case.text);
        defer gpa.free(before);
        const kept = try gpa.print("a.b\n{s}\x00", .{case.value});
        defer gpa.free(kept);
        try std.testing.expectEqualStrings(kept, before);

        var config = try Config.parseText(gpa, case.text, .local);
        defer config.deinit();
        try std.testing.expectEqualStrings(case.value, config.get("a.b").?);
        config.files.items[0].writable = true;
        switch (write) {
            .new_section => try config.set("c.d", "v"),
            .same_section => try config.set("a.z", "v"),
            .in_place => try config.set("a.b", "v"),
            .copy => try std.testing.expect(try config.copySectionIn(.local, "a", "c") == 1),
        }
        // A second write finds the first one's file whole.
        try config.set("e.f", "w");
        const written = try config.renderWritable();
        defer gpa.free(written);
        const after = try gitReads(&git, io, written);
        defer gpa.free(after);
        const wanted = switch (write) {
            .new_section => try gpa.print("{s}c.d\nv\x00e.f\nw\x00", .{kept}),
            .same_section => try gpa.print("{s}a.z\nv\x00e.f\nw\x00", .{kept}),
            .in_place => try gpa.dupe(u8, "a.b\nv\x00e.f\nw\x00"),
            .copy => try gpa.print("{s}c.b\n{s}\x00e.f\nw\x00", .{ kept, case.value }),
        };
        defer gpa.free(wanted);
        try std.testing.expectEqualStrings(wanted, after);
        var again = try Config.parseText(gpa, written, .local);
        defer again.deinit();
        try std.testing.expectEqualStrings("w", again.get("e.f").?);
    };
}

fn fuzzConfig(_: void, case: *shakedown.Case) anyerror!void {
    const gpa = std.testing.allocator;
    var scratch: [2048]u8 = undefined;
    const input = scratch[0..shakedown.gen.intRange(case.source, usize, 0, scratch.len)];
    case.source.bytes(input);
    var name_scratch: [64]u8 = undefined;
    const subsection = name_scratch[0..shakedown.gen.intRange(case.source, usize, 0, name_scratch.len)];
    case.source.bytes(subsection);
    var value_scratch: [64]u8 = undefined;
    const value = value_scratch[0..shakedown.gen.intRange(case.source, usize, 0, value_scratch.len)];
    case.source.bytes(value);

    var config = Config.parseText(gpa, input, .local) catch |err| switch (err) {
        error.OutOfMemory => return err,
        // A malformed input is refused with its name: the fuzzer's case ends.
        else => return,
    };
    defer config.deinit();
    _ = config.get("core.autocrlf");
    // A malformed value is refused with its name; only a crash or a leak
    // fails the fuzzer.
    if (config.getBool("core.bare", false)) |_| {} else |err| switch (err) {
        error.NotABoolean, error.NotAnInteger, error.OutOfRange => {},
        error.OutOfMemory => return err,
    }
    if (config.getInt(c_ulong, "core.bigfilethreshold", 0)) |_| {} else |err| switch (err) {
        error.NotABoolean, error.NotAnInteger, error.OutOfRange => {},
        error.OutOfMemory => return err,
    }
    const values = try config.all("core.autocrlf");
    gpa.free(values);

    // Whatever subsection and value are set, the file written reads back
    // with that value under that name, and the file it was written into
    // still parses. Only a line break in the subsection is refused.
    config.files.items[0].writable = true;
    const key = try gpa.print("fuzz.{s}.name", .{subsection});
    defer gpa.free(key);
    config.set(key, value) catch |err| switch (err) {
        error.InvalidKey => {
            try std.testing.expect(std.mem.findScalar(u8, subsection, '\n') != null);
            return;
        },
        else => return err,
    };
    const rendered = try config.renderWritable();
    defer gpa.free(rendered);
    var again = try Config.parseText(gpa, rendered, .local);
    defer again.deinit();
    // Except git's own quirk: `[fuzz.sub]` takes a new `fuzz.SUB.name`,
    // where it reads as `fuzz.sub.name`.
    const raw = again.get(key) orelse {
        for (subsection) |c| {
            if (std.ascii.isUpper(c)) return;
        }
        return error.TestUnexpectedResult;
    };
    const decoded = try gpa.dupe(u8, raw);
    defer gpa.free(decoded);
    try std.testing.expectEqualStrings(value, decoded);
    // Removing the section leaves a file that still parses.
    again.files.items[0].writable = true;
    _ = try again.removeSectionIn(.local, "fuzz", subsection);
    const removed = try again.renderWritable();
    defer gpa.free(removed);
    var third = try Config.parseText(gpa, removed, .local);
    third.deinit();
}

test "configuration sources have one owner when allocation stops" {
    const Check = struct {
        fn run(gpa: Allocator) !void {
            var config = try Config.open(gpa, std.testing.io, .{
                .command = &.{"test.one=1"},
                .pairs = &.{.{ .name = "test.two", .value = "2" }},
            }, .{});
            defer config.deinit();
            try std.testing.expectEqualStrings("1", config.get("test.one").?);
            try std.testing.expectEqualStrings("2", config.get("test.two").?);
        }
    };
    {
        var no_resize = shakedown.alloc.NoResize.init(std.testing.allocator);
        try std.testing.checkAllAllocationFailures(no_resize.allocator(), Check.run, .{});
    }
}

test "configuration source paths enter their owner only after copying succeeds" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "config", .data = "[test]\nvalue = kept\n" });
    const Check = struct {
        fn run(gpa: Allocator, dir: Io.Dir) !void {
            const path: Sources.Path = .{ .dir = .of(dir), .sub_path = "config" };
            var config = try Config.open(gpa, std.testing.io, .{
                .system = path,
                .xdg = path,
                .global = path,
                .local = path,
                .worktree = path,
            }, .{});
            defer config.deinit();
            try std.testing.expectEqualStrings("kept", config.get("test.value").?);
            inline for (.{ "system", "xdg", "global", "local", "worktree" }) |field| {
                try std.testing.expectEqualStrings("config", @field(config.sources, field).?.sub_path);
            }
        }
    };
    {
        var no_resize = shakedown.alloc.NoResize.init(std.testing.allocator);
        try std.testing.checkAllAllocationFailures(no_resize.allocator(), Check.run, .{tmp.dir});
    }
}

test "replacing an inserted setting keeps its name under the new line owner" {
    const gpa = std.testing.allocator;
    var config = try Config.parseText(gpa, "[core]\n", .local);
    defer config.deinit();
    config.files.items[0].writable = true;
    try config.set("core.ignorecase", "maybe");
    try config.set("core.ignorecase", "true");
    try std.testing.expectEqualStrings("true", config.get("core.ignorecase") orelse "missing");
    try std.testing.expect(try config.getBool("core.ignorecase", false));
    try config.set("core.ignorecase", "false");
    try std.testing.expectEqualStrings("false", config.get("core.ignorecase") orelse "missing");
    try std.testing.expect(!try config.getBool("core.ignorecase", true));
}

test "long includeIf patterns expand without a fixed buffer" {
    const gpa = std.testing.allocator;
    const name = try gpa.alloc(u8, 4200);
    defer gpa.free(name);
    @memset(name, 'a');
    const directory = try gpa.print("/home/{s}/repo/.git", .{name});
    defer gpa.free(directory);
    var config = Config.initEmpty(gpa);
    defer config.deinit();
    try config.keepContext(.{ .git_dir = directory, .branch = directory }, "/home");
    const home_pattern = try gpa.print("gitdir:~/{s}/", .{name});
    defer gpa.free(home_pattern);
    try std.testing.expect(try config.conditionHolds(home_pattern));
    const relative = try gpa.print("gitdir:./{s}/", .{name});
    defer gpa.free(relative);
    try std.testing.expect(try config.conditionHoldsFrom(relative, "/home"));
    const branch = try gpa.print("onbranch:/home/{s}/", .{name});
    defer gpa.free(branch);
    try std.testing.expect(try config.conditionHolds(branch));
}

/// All errors reported by this namespace.
pub const Error = ParseError || ValueError || PathError || Config.IsStaleError || Config.SetError || CheckKeyError || UnquoteError || Allocator.Error || Self.ParseError || Self.ValueError;
