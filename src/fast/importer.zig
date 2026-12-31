//! `git fast-import`: a stream in git's fast-import format read into a
//! repository, the objects and refs git's own makes from the same stream.
//!
//! Every command git reads is read: `blob`, `commit` with its `M`, `D`,
//! `C`, `R`, `deleteall` and `N` changes, `tag`, `reset`, `alias`,
//! `checkpoint`, `progress`, `done`, `get-mark`, `cat-blob`, `ls`,
//! `feature` and `option`. Paths are bare or C-quoted, data is counted or
//! delimited, dates are `raw`, `raw-permissive`, `rfc2822` or `now`, and
//! marks are read and written in git's marks files. Branches are kept as
//! git keeps them, in memory, each a tree changed in place and written out
//! at its next commit; a notes ref's fanout follows its count as git's
//! does. At the end — and at a `checkpoint` — the objects are one pack,
//! or loose objects when the pack holds no more than
//! `fastimport.unpackLimit` of them (else `transfer.unpackLimit`, else
//! 100), as git's `end_packfile` unpacks a small one;
//! each branch is updated when the new tip contains the old one (or
//! `force` says to), every tag is written, and the marks are saved.
//!
//! The answers to `get-mark`, `cat-blob` and `ls` go to `Options.responses`,
//! git's `--cat-blob-fd`, or with none to `Options.output`, git's standard
//! output, where `progress` lines go. A commit signature in the stream is
//! kept, dropped or refused (`SignMode`); checking it, git's `*-if-invalid`
//! modes, is not offered. `rewrite-submodules-*` and `export-pack-edges`
//! are refused by name.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const fast_input = @import("input.zig");
const config_mod = @import("../config/config.zig");
const claimed = @import("../codec.zig").claimed;
const decimal = @import("../text.zig").decimal;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const odb_mod = @import("../odb/odb.zig");
const refs_mod = @import("../refs/refs.zig");
const durability = @import("../refs/durability.zig");
const repo_mod = @import("../repo/repo.zig");
const hooks = @import("../hooks.zig");
const rev_walk = @import("../walk/walk.zig");
const rev_parse = @import("../repo/rev_parse.zig");
const c_quote = @import("../text.zig").c_quote;
const gitdate = @import("../text.zig").date;
const signing = @import("../object/signing.zig");
const safe_path = @import("../names.zig").path;
const ref_names = @import("../names.zig").ref;
const fs = @import("../fs/fs.zig");
const sorting = @import("../sorting.zig");

const Oid = hash.Oid;
const Repository = repo_mod.Repository;

/// Errors from an import. Each is where git's fast-import dies, by name.
pub const Error = error{
    /// A line naming no command git's fast-import has.
    UnsupportedCommand,
    /// A command whose arguments are not written as the format writes them:
    /// a missing space, something after a mark, a bad `data` count.
    MalformedCommand,
    /// A `commit` with no `committer`.
    MissingCommitter,
    /// A `data` command was expected and something else came, or the stream
    /// ended before it.
    MissingData,
    /// A `tag` with no `from`, or an `alias` with no `mark` or `to`.
    MissingFrom,
    /// An identity line git's `parse_ident` refuses.
    InvalidIdent,
    /// A date the chosen `DateFormat` does not read.
    InvalidDate,
    /// A mode git does not store.
    InvalidMode,
    /// A path git's `verify_path` refuses, an empty component, or one
    /// holding a NUL.
    InvalidPath,
    /// A mark used before it was set.
    UnknownMark,
    /// A data reference that is neither a mark nor a whole object name.
    InvalidDataref,
    /// A named object this repository does not have.
    ObjectMissing,
    /// An object of the wrong kind: a mark that is not a commit for `from`,
    /// a blob that is a tree, a tree-ish that is not one.
    WrongObjectType,
    /// A `from`, `merge` or note target that names nothing: git's "invalid
    /// ref name or SHA1 expression".
    BadRevision,
    /// A branch or tag whose name is not a ref name.
    InvalidRefName,
    /// A branch started from itself without `^0`.
    BranchFromItself,
    /// A tag or a note on a branch with no commit yet.
    EmptyBranch,
    /// A copy or rename from a path the branch does not have.
    PathNotInBranch,
    /// The root replaced by something that is not a directory.
    RootNotDirectory,
    /// A gitlink or a directory given `inline`.
    InlineNotAllowed,
    /// A signed commit or tag where `SignMode.abort` says to stop.
    SignedObject,
    /// A `gpgsig` command naming no hash git has or no signature format.
    InvalidSignature,
    /// A `feature` this does not have, or one refused by name.
    UnsupportedFeature,
    /// An `option git` this does not have.
    UnsupportedOption,
    /// A `feature` or `option` after the first command that is neither.
    LateFeature,
    /// A marks file feature in a stream not trusted with the filesystem:
    /// see `Options.allow_unsafe_features`.
    UnsafeFeature,
    /// A second `feature import-marks` in one stream.
    DuplicateImportMarks,
    /// The stream ended inside a `data`.
    TruncatedData,
    /// The stream ended without the `done` that `feature done` promised.
    StreamEndsEarly,
    /// A marks file line that is not `:<mark> <name>`.
    CorruptMarks,
    /// A path, or a tree a copy or rename builds, nesting deeper than
    /// `core.maxTreeDepth`. git's fast-import writes such a tree, which
    /// git's own walks then refuse; relic stops at the stream.
    TreeTooDeep,
} || Allocator.Error || config_mod.ValueError || odb_mod.Error || refs_mod.ReadError || refs_mod.TransactionError || rev_walk.Error ||
    Io.Reader.Error || Io.Writer.Error || aegis.own.ReadFileError || Io.Dir.CreateDirPathError || fs.LockError || fs.CommitError;

/// How the dates in identities are written: git's `--date-format`.
pub const DateFormat = enum {
    /// `<seconds> <±hhmm>`, the zone no more than 14 hours.
    raw,
    /// `raw` with no check on the numbers.
    raw_permissive,
    /// What a mail header carries, read as `git am` reads it.
    rfc2822,
    /// The literal `now`: the time `Options.now` gives.
    now,

    /// The format git names `text`, or `null`.
    pub fn parse(text: []const u8) ?DateFormat {
        if (std.mem.eql(u8, text, "raw")) return .raw;
        if (std.mem.eql(u8, text, "raw-permissive")) return .raw_permissive;
        if (std.mem.eql(u8, text, "rfc2822")) return .rfc2822;
        if (std.mem.eql(u8, text, "now")) return .now;
        return null;
    }
};

/// What becomes of a signature in the stream: git's `--signed-commits`
/// and `--signed-tags`, less the warning modes, whose warning is the
/// caller's to print, and the `*-if-invalid` ones.
pub const SignMode = enum {
    /// Keep it.
    verbatim,
    /// Drop it.
    strip,
    /// Stop with `error.SignedObject`.
    abort,

    /// The mode git names `text`, the warning modes as theirs; `null` for
    /// one not offered.
    pub fn parse(text: []const u8) ?SignMode {
        if (std.mem.eql(u8, text, "verbatim") or std.mem.eql(u8, text, "warn-verbatim")) return .verbatim;
        if (std.mem.eql(u8, text, "strip") or std.mem.eql(u8, text, "warn-strip")) return .strip;
        if (std.mem.eql(u8, text, "abort")) return .abort;
        return null;
    }
};

/// The time `DateFormat.now` writes.
pub const Now = struct {
    secs: i64,
    offset_minutes: i16 = 0,
};

/// How a stream is imported. The settings a stream may give itself with
/// `feature` and `option` are optional here: set, they win over the
/// stream's, as git's command line does.
pub const Options = struct {
    /// Who the ref logs say updated the refs.
    who: object.Signature,
    /// Told by `reference-transaction` of each branch in a transaction of
    /// its own and of the tags in one, or `null` for no hook.
    hooks: ?*hooks.Runner,
    /// `--force`: update a branch even where the new tip does not contain
    /// the old.
    force: bool = false,
    /// `--done`: the stream must end with `done`.
    require_done: bool = false,
    date_format: ?DateFormat = null,
    signed_commits: ?SignMode = null,
    signed_tags: ?SignMode = null,
    /// `--import-marks`: a marks file read before the first command.
    import_marks: ?[]const u8 = null,
    /// `--import-marks-if-exists`: `import_marks` may be missing.
    import_marks_if_exists: bool = false,
    /// `--export-marks`: where the marks are written at the end.
    export_marks: ?[]const u8 = null,
    /// `--relative-marks`: these marks files are named relative to
    /// `.git/info/fast-import` rather than to `cwd`. Those a stream names go
    /// by its own `feature relative-marks`.
    relative_marks: bool = false,
    /// What marks file paths are relative to, for both the options and the
    /// stream's features; `null` is the process's working directory.
    cwd: ?aegis.own.Unowned(Io.Dir) = null,
    /// `--allow-unsafe-features`: let the stream name marks files.
    allow_unsafe_features: bool = false,
    /// git's standard output: `progress` lines, and the answers to
    /// `get-mark`, `cat-blob` and `ls` when there is no `responses`.
    output: ?*Io.Writer = null,
    /// `--cat-blob-fd`: where the answers go. Each is flushed as it is
    /// written, since the frontend waits for it.
    responses: ?*Io.Writer = null,
    /// The time for `DateFormat.now`; `null` reads the `Io`'s clock, in UTC.
    now: ?Now = null,
};

/// A branch left as it was at the end.
pub const Rejected = struct {
    name: []const u8,
    new: Oid,
    old: Oid,
    reason: Reason,

    pub const Reason = enum {
        /// The new tip does not contain the old: git's "not updating".
        not_fast_forward,
        /// The old or the new value is not a commit: git's "is missing
        /// commits".
        missing_commits,
    };
};

/// What an import did.
pub const Report = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: std.heap.ArenaAllocator.State,
    /// The branches not updated; git's exit status is 1 when there are any.
    rejected: []Rejected,
    /// Every mark, as the import left them.
    marks: Marks,

    /// Release everything.
    pub fn deinit(r: *Report) void {
        r.marks.deinit(r.gpa);
        var arena = r.arena.promote(r.gpa);
        arena.deinit();
        r.* = undefined;
    }
};

/// Marks: the numbers a stream names objects by, as git's marks files hold
/// them.
pub const Marks = struct {
    pub const Error = ErrorNamespace.Error;

    map: std.AutoHashMapUnmanaged(u64, Oid) = .empty,

    /// Release the table.
    pub fn deinit(m: *Marks, gpa: Allocator) void {
        m.map.deinit(gpa);
        m.* = undefined;
    }

    /// The object `mark` names, or `null`.
    pub fn get(m: *const Marks, mark: u64) ?Oid {
        return m.map.get(mark);
    }

    /// Name `oid` by `mark`, over whatever it named.
    pub fn put(m: *Marks, gpa: Allocator, mark: u64, oid: Oid) Allocator.Error!void {
        // Mark zero is no mark: `parse` refuses it, and a stream that names
        // none puts nothing.
        aegis.assert.invariant(mark != 0, "mark != 0");
        try m.map.put(gpa, mark, oid);
    }

    /// Errors from `parse`.
    pub const ParseError = Allocator.Error || error{CorruptMarks};

    /// Read a marks file's lines, `:<mark> <name>`, into the table; a mark
    /// read again takes the later name.
    pub fn parse(m: *Marks, gpa: Allocator, kind: hash.Kind, bytes: []const u8) ParseError!void {
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (line.len == 0 and lines.peek() == null) break;
            if (line.len < 2 or line[0] != ':') return error.CorruptMarks;
            const space = std.mem.findScalar(u8, line, ' ') orelse return error.CorruptMarks;
            const mark = decimal.whole(u64, line[1..space], 10) orelse return error.CorruptMarks;
            if (mark == 0) return error.CorruptMarks;
            const oid = Oid.parse(kind, line[space + 1 ..]) catch return error.CorruptMarks;
            try m.map.put(gpa, mark, oid);
        }
    }

    /// Errors from `write`.
    pub const WriteError = Allocator.Error || Io.Writer.Error;

    /// Write the table as git writes a marks file, lowest mark first.
    pub fn write(m: *const Marks, gpa: Allocator, w: *Io.Writer) WriteError!void {
        const keys = try gpa.alloc(u64, m.map.count());
        defer gpa.free(keys);
        var it = m.map.keyIterator();
        var i: usize = 0;
        while (it.next()) |k| : (i += 1) keys[i] = k.*;
        std.mem.sortUnstable(u64, keys, {}, std.sort.asc(u64));
        for (keys) |k| {
            aegis.assert.invariant(k != 0, "k != 0");
            try w.print(":{d} {f}\n", .{ k, m.map.get(k).? });
        }
    }
};

/// Read the fast-import stream `input` into `repo`.
pub fn import(gpa: Allocator, io: Io, repo: *Repository, input: *Io.Reader, options: Options) Self.Error!Report {
    return durability.toEnd(repo.refStore(), importSteps, .{ gpa, io, repo, input, options });
}

fn importSteps(gpa: Allocator, io: Io, repo: *Repository, input: *Io.Reader, options: Options) Self.Error!Report {
    var imp: Importer = try .init(gpa, io, repo, input, options);
    defer imp.deinit();
    try imp.run();
    return imp.report();
}

const dir_mode: u32 = 0o040000;
const gitlink_mode: u32 = 0o160000;

fn isDir(mode: u32) bool {
    return mode & 0o170000 == dir_mode;
}

/// A tree as git's fast-import holds one: `oid` is its name while nothing
/// in it has changed since, and `entries` are read on first use. One place
/// holds each node, a branch, an entry or a command, and gives it back with
/// `Importer.release`.
const Node = struct {
    oid: ?Oid,
    entries: ?std.ArrayList(Entry),
    /// Its place among the importer's nodes.
    link: std.DoublyLinkedList.Node = .{},
};

/// One entry of a held tree. A directory's contents are its `sub`; a mode
/// of zero is an entry deleted since the tree was last written, kept until
/// then as git keeps it, without its `sub`. The name is `Importer.names`'s.
const Entry = struct {
    name: []const u8,
    mode: u32,
    oid: Oid,
    sub: ?*Node = null,
};

const Branch = struct {
    name: []const u8,
    /// The tip; `null` for a branch with no commit.
    oid: ?Oid = null,
    root: *Node,
    /// A `from` of the null object: the ref is to go.
    delete: bool = false,
    num_notes: u64 = 0,
};

/// How many branches keep the trees they have read between commits: git's
/// `max_active_branches`.
const max_active_branches = 5;

const TagRef = struct { name: []const u8, oid: Oid };

const Pending = struct { type: object.Type, bytes: []u8 };

/// How many bytes of the objects last written are held in memory, past which
/// they are let go and read back from the pack they went into.
const default_pending_limit: usize = 64 << 20;

/// `fastimport.unpackLimit`, else `transfer.unpackLimit`, else git's 100.
fn unpackLimitOf(config: *const config_mod.Config) config_mod.ValueError!c_int {
    for ([_][]const u8{ "fastimport.unpacklimit", "transfer.unpacklimit" }) |key| {
        if (config.get(key) != null) return config.getInt(c_int, key, 100);
    }
    return 100;
}

const Importer = struct {
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    kind: hash.Kind,
    input: *Io.Reader,
    options: Options,
    /// What lasts as long as the import: each branch, tag and entry name
    /// once.
    arena_state: std.heap.ArenaAllocator,
    /// What one command says, released when the next begins.
    command_state: std.heap.ArenaAllocator,
    /// Every held tree, wherever it hangs, so that a stream refused halfway
    /// through a change leaves none behind.
    nodes: std.DoublyLinkedList = .{},
    /// The held trees given back while a walk may still be in them:
    /// `changeFanout`'s.
    retired: std.DoublyLinkedList = .{},
    walking: bool = false,
    /// Each name an entry of a held tree has had, once, as git's `to_atom`
    /// keeps them.
    names: std.StringHashMapUnmanaged(void) = .empty,
    /// The branches whose trees are kept, the one last committed to first.
    active: [max_active_branches]?*Branch = @splat(null),
    line: Io.Writer.Allocating,
    unread: bool = false,
    eof: bool = false,
    seen_data_command: bool = false,

    marks: Marks = .{},
    types: Oid.Map(object.Type) = .empty,
    pending: Oid.Map(Pending) = .empty,
    pending_bytes: usize = 0,
    pending_limit: usize = default_pending_limit,
    pack: ?odb_mod.Odb.OpenPack = null,
    branches: std.array_hash_map.String(*Branch) = .empty,
    tags: std.ArrayList(TagRef) = .empty,
    rejected: std.ArrayList(Rejected) = .empty,
    next_mark: u64 = 0,

    date_format: DateFormat, // an option, from the command line or a feature line
    signed_commits: SignMode,
    signed_tags: SignMode, // an option, from the command line or a feature line
    force: bool,
    require_done: bool,
    relative_marks: bool = false,
    import_marks: ?MarksFile = null,
    import_marks_if_exists: bool = false,
    import_marks_from_stream: bool = false,
    import_marks_done: bool = false,
    export_marks: ?MarksFile = null,
    ignore_case: bool,
    quote_path: bool,
    empty_tree: Oid,
    /// `fastimport.unpackLimit`, else `transfer.unpackLimit`, else 100: a
    /// pack of no more objects than this is written loose.
    unpack_limit: i64,

    fn init(gpa: Allocator, io: Io, repo: *Repository, input: *Io.Reader, options: Options) Error!Importer {
        const config = repo.configuration();
        const kind = repo.objectFormat();
        return .{
            .gpa = gpa,
            .io = io,
            .repo = repo,
            .kind = kind,
            .input = input,
            .options = options,
            .arena_state = .init(gpa),
            .command_state = .init(gpa),
            .line = .init(gpa),
            .date_format = options.date_format orelse .raw,
            .signed_commits = options.signed_commits orelse .verbatim,
            .signed_tags = options.signed_tags orelse .verbatim,
            .force = options.force,
            .require_done = options.require_done,
            .ignore_case = try config.getBool("core.ignorecase", false),
            .quote_path = try config.getBool("core.quotepath", true),
            .empty_tree = kind.emptyTree(),
            .unpack_limit = try unpackLimitOf(config),
        };
    }

    fn deinit(imp: *Importer) void {
        if (imp.pack) |p| imp.repo.objectDatabase().abortPack(imp.io, p);
        imp.dropPending();
        imp.pending.deinit(imp.gpa);
        imp.types.deinit(imp.gpa);
        imp.marks.deinit(imp.gpa);
        imp.branches.deinit(imp.gpa);
        imp.tags.deinit(imp.gpa);
        imp.rejected.deinit(imp.gpa);
        imp.line.deinit();
        for ([_]*std.DoublyLinkedList{ &imp.nodes, &imp.retired }) |list| while (list.popFirst()) |link| {
            const node = nodeOf(link);
            if (node.entries) |*entries| entries.deinit(imp.gpa);
            imp.gpa.destroy(node);
        };
        imp.names.deinit(imp.gpa);
        imp.command_state.deinit();
        imp.arena_state.deinit();
        imp.* = undefined;
    }

    fn arena(imp: *Importer) Allocator {
        return imp.arena_state.allocator();
    }

    fn commandArena(imp: *Importer) Allocator {
        return imp.command_state.allocator();
    }

    fn report(imp: *Importer) Error!Report {
        var out_arena: std.heap.ArenaAllocator = .init(imp.gpa);
        errdefer out_arena.deinit();
        const a = out_arena.allocator();
        const rejected = try a.alloc(Rejected, imp.rejected.items.len);
        for (imp.rejected.items, rejected) |r, *out| {
            out.* = r;
            out.name = try a.dupe(u8, r.name);
        }
        const marks = imp.marks;
        imp.marks = .{};
        return .{ .gpa = imp.gpa, .arena = out_arena.state, .rejected = rejected, .marks = marks };
    }

    //=================================================================
    // Reading the stream
    //=================================================================

    /// The next command line, comments skipped, or `null` at the end: git's
    /// `read_next_command`.
    fn next(imp: *Importer) Error!?[]const u8 {
        if (imp.eof) {
            imp.unread = false;
            return null;
        }
        while (true) {
            if (imp.unread) {
                imp.unread = false;
            } else {
                if (!try imp.readLine()) {
                    imp.eof = true;
                    return null;
                }
                const text = imp.line.written();
                if (!imp.seen_data_command and !std.mem.startsWith(u8, text, "feature ") and !std.mem.startsWith(u8, text, "option ")) {
                    try imp.startData();
                }
            }
            const text = imp.line.written();
            if (text.len > 0 and text[0] == '#') continue;
            return text;
        }
    }

    /// The current line, which `next` returned last.
    fn current(imp: *Importer) []const u8 {
        return imp.line.written();
    }

    fn readLine(imp: *Importer) Error!bool {
        imp.line.clearRetainingCapacity();
        _ = imp.input.streamDelimiterEnding(&imp.line.writer, '\n') catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            error.ReadFailed => return error.ReadFailed,
        };
        if (imp.input.bufferedLen() > 0) {
            imp.input.toss(1);
            return true;
        }
        return imp.line.written().len > 0;
    }

    fn skipOptionalLf(imp: *Importer) Error!void {
        const c = imp.input.peekByte() catch |err| switch (err) {
            error.EndOfStream => return,
            else => |e| return e,
        };
        if (c == '\n') imp.input.toss(1);
    }

    /// `data <n>` or `data <<<delim>`, at the current line; the bytes are
    /// the caller's.
    fn readData(imp: *Importer) Error![]u8 {
        const text = imp.current();
        if (!std.mem.startsWith(u8, text, "data ")) return error.MissingData;
        const arg = text["data ".len..];
        if (std.mem.startsWith(u8, arg, "<<")) {
            const term = try imp.gpa.dupe(u8, arg[2..]);
            defer imp.gpa.free(term);
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(imp.gpa);
            while (true) {
                if (!try imp.readLine()) return error.TruncatedData;
                const l = imp.line.written();
                if (std.mem.eql(u8, l, term)) break;
                try out.appendSlice(imp.gpa, l);
                try out.append(imp.gpa, '\n');
            }
            try imp.skipOptionalLf();
            return out.toOwnedSlice(imp.gpa);
        }
        const len = std.math.cast(usize, leadingNumber(arg) orelse 0) orelse return error.MalformedCommand;
        var bytes: std.ArrayList(u8) = .empty;
        errdefer bytes.deinit(imp.gpa);
        while (bytes.items.len < len) {
            const have = bytes.items.len;
            const room = claimed.room(have, len);
            try bytes.ensureTotalCapacityPrecise(imp.gpa, room);
            imp.input.readSliceAll(bytes.addManyAsSliceAssumeCapacity(room - have)) catch |err| switch (err) {
                error.EndOfStream => return error.TruncatedData,
                else => |e| return e,
            };
        }
        try imp.skipOptionalLf();
        return bytes.toOwnedSlice(imp.gpa);
    }

    /// git's `parse_argv`: the settings take effect and the marks are read
    /// once the first command that is not a `feature` or an `option` comes.
    fn startData(imp: *Importer) Error!void {
        const o = imp.options;
        if (o.date_format) |f| imp.date_format = f;
        if (o.signed_commits) |m| imp.signed_commits = m;
        if (o.signed_tags) |m| imp.signed_tags = m;
        if (o.force) imp.force = true;
        if (o.require_done) imp.require_done = true;
        if (o.relative_marks) imp.relative_marks = true;
        if (o.export_marks) |p| imp.export_marks = try imp.marksFile(p);
        if (o.import_marks) |p| {
            imp.import_marks = try imp.marksFile(p);
            imp.import_marks_if_exists = o.import_marks_if_exists;
        }
        imp.seen_data_command = true;
        if (imp.import_marks != null) try imp.readMarks();
    }

    /// A marks file: its path, from the repository where the name was given
    /// under `relative-marks`, else from the working directory.
    const MarksFile = struct {
        path: []const u8,
        in_repository: bool,

        fn directory(f: MarksFile, imp: *const Importer) Io.Dir {
            if (f.in_repository) return imp.repo.commonDirectory();
            return if (imp.options.cwd) |cwd| cwd.get() else Io.Dir.cwd();
        }
    };

    /// git's `make_fast_import_path`: what `name` names, by the setting in
    /// force where it is given.
    fn marksFile(imp: *Importer, name: []const u8) Error!MarksFile {
        if (!imp.relative_marks or std.Io.Dir.path.isAbsolute(name)) return .{ .path = try imp.arena().dupe(u8, name), .in_repository = false };
        return .{ .path = try imp.arena().print("info/fast-import/{s}", .{name}), .in_repository = true };
    }

    fn readMarks(imp: *Importer) Error!void {
        const from = imp.import_marks.?;
        const bytes = fast_input.file(imp.io, from.directory(imp), from.path, imp.gpa, .marks) catch |err| switch (err) {
            error.FileNotFound => {
                if (!imp.import_marks_if_exists) return error.FileNotFound;
                imp.import_marks_done = true;
                return;
            },
            else => |e| return e,
        };
        defer imp.gpa.free(bytes);
        var read: Marks = .{};
        defer read.deinit(imp.gpa);
        try read.parse(imp.gpa, imp.kind, bytes);
        var it = read.map.iterator();
        while (it.next()) |e| {
            // git's `insert_object_entry`: a marked object must be here.
            _ = try imp.typeOf(e.value_ptr.*) orelse return error.ObjectMissing;
            try imp.marks.put(imp.gpa, e.key_ptr.*, e.value_ptr.*);
        }
        imp.import_marks_done = true;
    }

    fn dumpMarks(imp: *Importer) Error!void {
        const to = imp.export_marks orelse return;
        if (imp.import_marks != null and !imp.import_marks_done) return;
        // A mark may name an object no ref does: durable first, as before a ref.
        try imp.repo.objectDatabase().syncBatch(imp.io);
        const dir = to.directory(imp);
        if (std.Io.Dir.path.dirname(to.path)) |parent| try fs.makeDirs(imp.io, dir, parent, .umask);
        var buffer: [4096]u8 = undefined;
        var lock = try fs.LockFile.open(imp.gpa, imp.io, dir, .{ .sub_path = to.path, .buffer = &buffer }, .{ .sync = .none });
        defer lock.deinit(imp.io);
        imp.marks.write(imp.gpa, lock.writer()) catch |err| return lock.failure(err);
        try lock.commit(imp.io);
    }

    //=================================================================
    // The commands
    //=================================================================

    fn run(imp: *Importer) Error!void {
        var done = false;
        while (try imp.next()) |text| {
            _ = imp.command_state.reset(.retain_capacity);
            if (std.mem.eql(u8, text, "blob")) {
                try imp.blob();
            } else if (std.mem.startsWith(u8, text, "commit ")) {
                try imp.commit(try imp.commandArena().dupe(u8, text["commit ".len..]));
            } else if (std.mem.startsWith(u8, text, "tag ")) {
                try imp.tag(try imp.arena().dupe(u8, text["tag ".len..]));
            } else if (std.mem.startsWith(u8, text, "reset ")) {
                try imp.reset(try imp.commandArena().dupe(u8, text["reset ".len..]));
            } else if (std.mem.startsWith(u8, text, "ls ")) {
                try imp.ls(text["ls ".len..], null);
            } else if (std.mem.startsWith(u8, text, "cat-blob ")) {
                try imp.catBlob(text["cat-blob ".len..]);
            } else if (std.mem.startsWith(u8, text, "get-mark ")) {
                try imp.getMark(text["get-mark ".len..]);
            } else if (std.mem.eql(u8, text, "checkpoint")) {
                try imp.skipOptionalLf();
                try imp.checkpoint();
            } else if (std.mem.eql(u8, text, "done")) {
                done = true;
                break;
            } else if (std.mem.eql(u8, text, "alias")) {
                try imp.alias();
            } else if (std.mem.startsWith(u8, text, "progress ")) {
                if (imp.options.output) |w| {
                    try w.writeAll(text);
                    try w.writeByte('\n');
                    try w.flush();
                }
                try imp.skipOptionalLf();
            } else if (std.mem.startsWith(u8, text, "feature ")) {
                if (imp.seen_data_command) return error.LateFeature;
                try imp.feature(text["feature ".len..]);
            } else if (std.mem.startsWith(u8, text, "option git ")) {
                if (imp.seen_data_command) return error.LateFeature;
                try imp.option(text["option git ".len..]);
            } else if (std.mem.startsWith(u8, text, "option ")) {
                // another program's option
            } else return error.UnsupportedCommand;
        }
        if (!imp.seen_data_command) try imp.startData();
        if (imp.require_done and !done) return error.StreamEndsEarly;
        try imp.closePack();
        try imp.dumpBranches();
        try imp.dumpTags();
        try imp.dumpMarks();
    }

    fn checkpoint(imp: *Importer) Error!void {
        try imp.closePack();
        try imp.dumpBranches();
        try imp.dumpTags();
        try imp.dumpMarks();
    }

    fn feature(imp: *Importer, text: []const u8) Error!void {
        if (afterPrefix(text, "date-format=")) |arg| {
            imp.date_format = DateFormat.parse(arg) orelse return error.UnsupportedFeature;
        } else if (afterPrefix(text, "import-marks=")) |arg| {
            try imp.importMarksFeature(arg, false);
        } else if (afterPrefix(text, "import-marks-if-exists=")) |arg| {
            try imp.importMarksFeature(arg, true);
        } else if (afterPrefix(text, "export-marks=")) |arg| {
            if (!imp.options.allow_unsafe_features) return error.UnsafeFeature;
            imp.export_marks = try imp.marksFile(arg);
        } else if (std.mem.eql(u8, text, "relative-marks")) {
            imp.relative_marks = true;
        } else if (std.mem.eql(u8, text, "no-relative-marks")) {
            imp.relative_marks = false;
        } else if (std.mem.eql(u8, text, "done")) {
            imp.require_done = true;
        } else if (std.mem.eql(u8, text, "force")) {
            imp.force = true;
        } else if (std.mem.eql(u8, text, "alias") or std.mem.eql(u8, text, "get-mark") or
            std.mem.eql(u8, text, "cat-blob") or std.mem.eql(u8, text, "notes") or std.mem.eql(u8, text, "ls"))
        {
            // had
        } else return error.UnsupportedFeature;
    }

    fn importMarksFeature(imp: *Importer, path: []const u8, if_exists: bool) Error!void {
        if (!imp.options.allow_unsafe_features) return error.UnsafeFeature;
        if (imp.import_marks != null and imp.import_marks_from_stream) return error.DuplicateImportMarks;
        imp.import_marks = try imp.marksFile(path);
        imp.import_marks_if_exists = if_exists;
        imp.import_marks_from_stream = true;
    }

    fn option(imp: *Importer, text: []const u8) Error!void {
        if (afterPrefix(text, "signed-commits=")) |arg| {
            imp.signed_commits = SignMode.parse(arg) orelse return error.UnsupportedOption;
        } else if (afterPrefix(text, "signed-tags=")) |arg| {
            imp.signed_tags = SignMode.parse(arg) orelse return error.UnsupportedOption;
        } else if (afterPrefix(text, "max-pack-size=") != null or afterPrefix(text, "big-file-threshold=") != null or
            afterPrefix(text, "depth=") != null or afterPrefix(text, "active-branches=") != null or
            std.mem.eql(u8, text, "quiet") or std.mem.eql(u8, text, "stats") or std.mem.eql(u8, text, "allow-unsafe-features"))
        {
            // how git packs and reports, which says nothing of what is imported
        } else return error.UnsupportedOption;
    }

    /// `mark :<n>`, if the current line is one: git's `parse_mark`.
    fn parseMark(imp: *Importer) Error!void {
        if (afterPrefix(imp.current(), "mark :")) |arg| {
            imp.next_mark = leadingNumber(arg) orelse 0;
            _ = try imp.next();
        } else imp.next_mark = 0;
    }

    fn skipOriginalOid(imp: *Importer) Error!void {
        if (std.mem.startsWith(u8, imp.current(), "original-oid ")) _ = try imp.next();
    }

    fn blob(imp: *Importer) Error!void {
        _ = try imp.next();
        try imp.parseMark();
        try imp.skipOriginalOid();
        _ = try imp.storeData(imp.next_mark);
    }

    /// The `data` at the current line, stored as a blob.
    fn storeData(imp: *Importer, mark: u64) Error!Oid {
        const bytes = try imp.readData();
        defer imp.gpa.free(bytes);
        return imp.store(.blob, bytes, mark);
    }

    fn commit(imp: *Importer, name: []const u8) Error!void {
        const b = imp.branches.get(name) orelse try imp.newBranch(name);
        imp.use(b);
        _ = try imp.next();
        try imp.parseMark();
        const mark = imp.next_mark;
        try imp.skipOriginalOid();
        var author: ?[]const u8 = null;
        var committer: ?[]const u8 = null;
        if (afterPrefix(imp.current(), "author ")) |v| {
            author = try imp.ident(v);
            _ = try imp.next();
        }
        if (afterPrefix(imp.current(), "committer ")) |v| {
            committer = try imp.ident(v);
            _ = try imp.next();
        }
        const who = committer orelse return error.MissingCommitter;

        var sig_sha1: ?[]const u8 = null;
        var sig_sha256: ?[]const u8 = null;
        while (afterPrefix(imp.current(), "gpgsig ")) |v| {
            if (imp.signed_commits == .abort) return error.SignedObject;
            const space = std.mem.findScalar(u8, v, ' ') orelse return error.InvalidSignature;
            const algo = v[0..space];
            const format = v[space + 1 ..];
            if (!std.mem.eql(u8, algo, "sha1") and !std.mem.eql(u8, algo, "sha256")) return error.InvalidSignature;
            if (!validSignatureFormat(format)) return error.InvalidSignature;
            const is_sha1 = std.mem.eql(u8, algo, "sha1");
            _ = try imp.next();
            const data = try imp.readData();
            const slot = if (is_sha1) &sig_sha1 else &sig_sha256;
            // A second signature for one hash is ignored, as git ignores it.
            if (imp.signed_commits == .verbatim and slot.* == null) {
                slot.* = try imp.commandArena().dupe(u8, data);
            }
            imp.gpa.free(data);
            _ = try imp.next();
        }
        var encoding: ?[]const u8 = null;
        if (afterPrefix(imp.current(), "encoding ")) |v| {
            encoding = try imp.commandArena().dupe(u8, v);
            _ = try imp.next();
        }
        const message = try imp.readData();
        defer imp.gpa.free(message);
        _ = try imp.next();
        if (afterPrefix(imp.current(), "from ")) |from| {
            try imp.parseObjectish(b, try imp.gpa.dupe(u8, from));
        }
        var merges: std.ArrayList(Oid) = .empty;
        defer merges.deinit(imp.gpa);
        while (afterPrefix(imp.current(), "merge ")) |from| {
            try merges.append(imp.gpa, try imp.mergeParent(from));
            _ = try imp.next();
        }

        var prev_fanout = fanoutFor(b.num_notes);
        while (imp.current().len > 0 and !imp.eof) {
            const text = imp.current();
            if (afterPrefix(text, "M ")) |v| {
                try imp.fileModify(b, try imp.gpa.dupe(u8, v));
            } else if (afterPrefix(text, "D ")) |v| {
                const path = try imp.parsePathEol(v);
                defer imp.gpa.free(path);
                _ = try imp.removePath(&b.root, path, null, true);
            } else if (afterPrefix(text, "R ")) |v| {
                try imp.copyOrRename(b, v, true);
            } else if (afterPrefix(text, "C ")) |v| {
                try imp.copyOrRename(b, v, false);
            } else if (afterPrefix(text, "N ")) |v| {
                try imp.noteModify(b, try imp.gpa.dupe(u8, v), &prev_fanout);
            } else if (std.mem.eql(u8, text, "deleteall")) {
                imp.setRoot(b, try imp.newNode(null));
                b.num_notes = 0;
            } else if (afterPrefix(text, "ls ")) |v| {
                try imp.ls(v, b);
            } else if (afterPrefix(text, "cat-blob ")) |v| {
                try imp.catBlob(v);
            } else {
                imp.unread = true;
                break;
            }
            if (try imp.next() == null) break;
        }
        const new_fanout = fanoutFor(b.num_notes);
        if (new_fanout != prev_fanout) b.num_notes = try imp.changeFanout(b.root, new_fanout);

        const tree = try imp.storeTree(b.root);
        var out: Io.Writer.Allocating = .init(imp.gpa);
        defer out.deinit();
        const w = &out.writer;
        w.print("tree {f}\n", .{tree}) catch return error.OutOfMemory;
        if (b.oid) |p| w.print("parent {f}\n", .{p}) catch return error.OutOfMemory;
        for (merges.items) |p| w.print("parent {f}\n", .{p}) catch return error.OutOfMemory;
        w.print("author {s}\ncommitter {s}\n", .{ author orelse who, who }) catch return error.OutOfMemory;
        if (encoding) |e| w.print("encoding {s}\n", .{e}) catch return error.OutOfMemory;
        if (sig_sha1) |s| writeSignatureHeader(w, "gpgsig ", s) catch return error.OutOfMemory;
        if (sig_sha256) |s| writeSignatureHeader(w, "gpgsig-sha256 ", s) catch return error.OutOfMemory;
        w.writeByte('\n') catch return error.OutOfMemory;
        w.writeAll(message) catch return error.OutOfMemory;
        b.oid = try imp.store(.commit, out.written(), mark);
    }

    fn tag(imp: *Importer, name: []const u8) Error!void {
        _ = try imp.next();
        try imp.parseMark();
        const mark = imp.next_mark;
        const from = afterPrefix(imp.current(), "from ") orelse return error.MissingFrom;
        var target: Oid = undefined;
        var target_type: object.Type = undefined;
        if (imp.branches.get(from)) |s| {
            target = s.oid orelse return error.EmptyBranch;
            target_type = .commit;
        } else if (from.len > 0 and from[0] == ':') {
            target = try imp.markRefEol(from);
            target_type = try imp.typeOf(target) orelse return error.ObjectMissing;
        } else {
            target = try imp.resolve(from);
            target_type = try imp.typeOf(target) orelse return error.ObjectMissing;
        }
        _ = try imp.next();
        try imp.skipOriginalOid();
        var tagger: ?[]const u8 = null;
        if (afterPrefix(imp.current(), "tagger ")) |v| {
            tagger = try imp.ident(v);
            _ = try imp.next();
        }
        const message = try imp.readData();
        defer imp.gpa.free(message);
        var body: []const u8 = message;
        const sig_offset = signing.signedOffset(message);
        if (sig_offset < message.len) switch (imp.signed_tags) {
            .verbatim => {},
            .strip => body = message[0..sig_offset],
            .abort => return error.SignedObject,
        };
        var out: Io.Writer.Allocating = .init(imp.gpa);
        defer out.deinit();
        const w = &out.writer;
        w.print("object {f}\ntype {s}\ntag {s}\n", .{ target, target_type.name(), name }) catch return error.OutOfMemory;
        if (tagger) |t| w.print("tagger {s}\n", .{t}) catch return error.OutOfMemory;
        w.writeByte('\n') catch return error.OutOfMemory;
        w.writeAll(body) catch return error.OutOfMemory;
        const oid = try imp.store(.tag, out.written(), mark);
        try imp.tags.append(imp.gpa, .{ .name = name, .oid = oid });
    }

    fn reset(imp: *Importer, name: []const u8) Error!void {
        const b = if (imp.branches.get(name)) |b| blk: {
            b.oid = null;
            imp.setRoot(b, try imp.newNode(null));
            break :blk b;
        } else try imp.newBranch(name);
        _ = try imp.next();
        if (afterPrefix(imp.current(), "from ")) |from| try imp.parseObjectish(b, try imp.gpa.dupe(u8, from));
        if (b.delete) if (afterPrefix(b.name, "refs/tags/")) |tag_name| {
            // The tag list is written after the branches, so a deleted tag
            // leaves it, as git takes it out.
            for (imp.tags.items, 0..) |t, i| if (std.mem.eql(u8, t.name, tag_name)) {
                _ = imp.tags.orderedRemove(i);
                break;
            };
        };
        if (imp.current().len > 0 and !imp.eof) imp.unread = true;
    }

    fn alias(imp: *Importer) Error!void {
        try imp.skipOptionalLf();
        _ = try imp.next();
        try imp.parseMark();
        if (imp.next_mark == 0) return error.MissingFrom;
        const mark = imp.next_mark;
        const to = afterPrefix(imp.current(), "to ") orelse return error.MissingFrom;
        var scratch: Branch = .{ .name = "", .root = try imp.newNode(null) };
        defer imp.release(scratch.root);
        try imp.parseObjectish(&scratch, try imp.gpa.dupe(u8, to));
        try imp.marks.put(imp.gpa, mark, scratch.oid orelse Oid.zero(imp.kind));
    }

    fn newBranch(imp: *Importer, name: []const u8) Error!*Branch {
        if (!ref_names.checkFormat(name, .{ .allow_onelevel = true })) return error.InvalidRefName;
        const b = try imp.arena().create(Branch);
        const owned = try imp.arena().dupe(u8, name);
        b.* = .{ .name = owned, .root = try imp.newNode(null) };
        try imp.branches.put(imp.gpa, owned, b);
        return b;
    }

    /// `from` for `b`: git's `parse_objectish`. Takes `text`, which is the
    /// importer's to free; the next line is read.
    fn parseObjectish(imp: *Importer, b: *Branch, text: []u8) Error!void {
        defer imp.gpa.free(text);
        if (imp.branches.get(text)) |s| {
            if (s == b) return error.BranchFromItself;
            b.oid = s.oid;
            try imp.startFrom(b, s.root.oid);
        } else if (text.len > 0 and text[0] == ':') {
            const oid = try imp.markRefEol(text);
            if (try imp.typeOf(oid) != .commit) return error.WrongObjectType;
            if (b.oid == null or !b.oid.?.eql(oid)) {
                b.oid = oid;
                try imp.startFrom(b, try imp.commitTree(oid));
            }
        } else {
            const oid = try imp.resolve(text);
            if (oid.isZero()) {
                b.oid = null;
                try imp.startFrom(b, null);
                b.delete = true;
            } else {
                const peeled = try imp.peelToCommit(oid);
                b.oid = peeled;
                try imp.startFrom(b, try imp.commitTree(peeled));
            }
        }
        _ = try imp.next();
    }

    /// Give `b` the tree `tree`, or an empty one; what is held of it already
    /// stays, as git keeps it.
    fn startFrom(imp: *Importer, b: *Branch, tree: ?Oid) Error!void {
        if (tree) |new| if (b.root.oid) |held| if (new.eql(held)) return;
        imp.setRoot(b, try imp.newNode(tree));
    }

    /// Put `root` where `b`'s tree was, which goes.
    fn setRoot(imp: *Importer, b: *Branch, root: *Node) void {
        const old = b.root;
        b.root = root;
        imp.release(old);
    }

    /// Note that `b` is committed to, and let go of what is held of the tree
    /// of the branch committed to longest ago when more than
    /// `max_active_branches` keep theirs: git's `unload_one_branch`.
    fn use(imp: *Importer, b: *Branch) void {
        var carried: ?*Branch = b;
        for (&imp.active) |*slot| {
            std.mem.swap(?*Branch, slot, &carried);
            if (carried == null or carried == b) return;
        }
        imp.unload(carried.?.root);
    }

    fn mergeParent(imp: *Importer, text: []const u8) Error!Oid {
        if (imp.branches.get(text)) |s| return s.oid orelse Oid.zero(imp.kind);
        if (text.len > 0 and text[0] == ':') {
            const oid = try imp.markRefEol(text);
            if (try imp.typeOf(oid) != .commit) return error.WrongObjectType;
            return oid;
        }
        return imp.peelToCommit(try imp.resolve(text));
    }

    /// A commit-ish that is not a branch or a mark: git's `get_oid`.
    fn resolve(imp: *Importer, text: []const u8) Error!Oid {
        // Text that is no full object id is a name, which rev_parse resolves below.
        const full: ?Oid = Oid.parse(imp.kind, text) catch null;
        if (full) |oid| return oid;
        return rev_parse.resolve(imp.gpa, imp.io, imp.repo.revisionSource(), text, .{ .clock = .{ .now = gitdate.timestamp(imp.options.who.when_secs), .local_offset_minutes = imp.options.who.offset_minutes } }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => return error.BadRevision,
        };
    }

    //=================================================================
    // File changes
    //=================================================================

    fn fileModify(imp: *Importer, b: *Branch, text: []u8) Error!void {
        defer imp.gpa.free(text);
        const space = std.mem.findScalar(u8, text, ' ') orelse return error.InvalidMode;
        var mode = parseOctal(text[0..space]) orelse return error.InvalidMode;
        switch (mode) {
            0o644, 0o755 => mode |= 0o100000,
            0o100644, 0o100755, 0o120000, dir_mode, gitlink_mode => {},
            else => return error.InvalidMode,
        }
        var p: []const u8 = text[space + 1 ..];
        var oid: Oid = undefined;
        var inline_data = false;
        var known: ?object.Type = null;
        if (p.len > 0 and p[0] == ':') {
            const r = try imp.markRefSpace(p);
            oid = r.oid;
            p = r.rest;
            known = try imp.typeOf(oid);
        } else if (afterPrefix(p, "inline ")) |rest| {
            inline_data = true;
            p = rest;
        } else {
            const hex_len = imp.kind.hexLen();
            if (p.len < hex_len) return error.InvalidDataref;
            oid = Oid.parse(imp.kind, p[0..hex_len]) catch return error.InvalidDataref;
            if (p.len == hex_len or p[hex_len] != ' ') return error.MalformedCommand;
            p = p[hex_len + 1 ..];
        }
        const path = try imp.parsePathEol(p);
        defer imp.gpa.free(path);

        // Git does not track empty directories below the top.
        if (isDir(mode) and !inline_data and oid.eql(imp.empty_tree) and path.len > 0) {
            _ = try imp.removePath(&b.root, path, null, false);
            return;
        }
        if (mode == gitlink_mode) {
            if (inline_data) return error.InlineNotAllowed;
            if (known) |t| if (t != .commit) return error.WrongObjectType;
        } else if (inline_data) {
            if (isDir(mode)) return error.InlineNotAllowed;
            // The answers a frontend asks for before it gives the data. The
            // stream may not end here: the entry has no name without it.
            while (afterPrefix(try imp.next() orelse return error.MissingData, "cat-blob ")) |v| try imp.catBlob(v);
            oid = try imp.storeData(0);
        } else {
            const expected: object.Type = if (isDir(mode)) .tree else .blob;
            const t = try imp.typeOf(oid) orelse return error.ObjectMissing;
            if (t != expected) return error.WrongObjectType;
        }
        if (path.len == 0) {
            if (!isDir(mode)) return error.RootNotDirectory;
            imp.setRoot(b, try imp.newNode(oid));
            return;
        }
        if (!validPath(path, mode, imp.repo.settings().protect)) return error.InvalidPath;
        _ = try imp.setPath(b.root, path, oid, mode, null);
    }

    fn copyOrRename(imp: *Importer, b: *Branch, text: []const u8, rename: bool) Error!void {
        const source = try imp.parsePath(text, false);
        defer imp.gpa.free(source.path);
        if (source.rest.len == 0 or source.rest[0] != ' ') return error.MalformedCommand;
        const dest = try imp.parsePathEol(source.rest[1..]);
        defer imp.gpa.free(dest);
        var leaf: Entry = .{ .name = "", .mode = 0, .oid = Oid.zero(imp.kind) };
        if (rename) {
            _ = try imp.removePath(&b.root, source.path, &leaf, true);
        } else {
            _ = try imp.getPath(b.root, source.path, &leaf, true);
        }
        if (leaf.mode == 0) return error.PathNotInBranch;
        if (dest.len == 0) {
            if (!isDir(leaf.mode)) return error.RootNotDirectory;
            imp.setRoot(b, leaf.sub orelse try imp.newNode(leaf.oid));
            return;
        }
        if (!validPath(dest, leaf.mode, imp.repo.settings().protect)) return error.InvalidPath;
        _ = try imp.setPath(b.root, dest, leaf.oid, leaf.mode, leaf.sub);
    }

    fn noteModify(imp: *Importer, b: *Branch, text: []u8, old_fanout: *u8) Error!void {
        defer imp.gpa.free(text);
        // A notes ref read in has an uncounted tree; count it the first
        // time, as git does.
        if (b.num_notes == 0 and old_fanout.* == 0) {
            b.num_notes = try imp.changeFanout(b.root, 0xff);
            old_fanout.* = fanoutFor(b.num_notes);
        }
        var p: []const u8 = text;
        var oid: Oid = undefined;
        var inline_data = false;
        var known: ?object.Type = null;
        if (p.len > 0 and p[0] == ':') {
            const r = try imp.markRefSpace(p);
            oid = r.oid;
            p = r.rest;
            known = try imp.typeOf(oid);
        } else if (afterPrefix(p, "inline ")) |rest| {
            inline_data = true;
            p = rest;
        } else {
            const hex_len = imp.kind.hexLen();
            if (p.len < hex_len) return error.InvalidDataref;
            oid = Oid.parse(imp.kind, p[0..hex_len]) catch return error.InvalidDataref;
            if (p.len == hex_len or p[hex_len] != ' ') return error.MalformedCommand;
            p = p[hex_len + 1 ..];
            if (!oid.isZero()) known = try imp.typeOf(oid) orelse return error.ObjectMissing;
        }
        var commit_oid: Oid = undefined;
        if (imp.branches.get(p)) |s| {
            commit_oid = s.oid orelse return error.EmptyBranch;
        } else if (p.len > 0 and p[0] == ':') {
            commit_oid = try imp.markRefEol(p);
            if (try imp.typeOf(commit_oid) != .commit) return error.WrongObjectType;
        } else {
            commit_oid = try imp.peelToCommit(try imp.resolve(p));
        }
        if (inline_data) {
            _ = try imp.next();
            oid = try imp.storeData(0);
        } else if (known) |t| {
            if (t != .blob) return error.WrongObjectType;
        }

        var hex_buf: [hash.max_hex_len]u8 = undefined;
        const hex = commit_oid.hex(&hex_buf);
        var path_buf: [hash.max_hex_len * 3 / 2]u8 = undefined;
        if (try imp.removePath(&b.root, fanoutPath(hex, old_fanout.*, &path_buf), null, false)) b.num_notes -%= 1;
        if (oid.isZero()) return;
        // A note deleted and added again in one commit is counted out twice,
        // as its entry stands until the tree is written: git's count wraps
        // below nothing and back.
        b.num_notes +%= 1;
        _ = try imp.setPath(b.root, fanoutPath(hex, fanoutFor(b.num_notes), &path_buf), oid, 0o100644, null);
    }

    /// Move every note in `root` to where `fanout` puts it, and count them;
    /// a fanout of 0xff only counts. git's `change_note_fanout`.
    fn changeFanout(imp: *Importer, root: *Node, fanout: u8) Error!u64 {
        var hex: [hash.max_hex_len]u8 = undefined;
        var full: [hash.max_hex_len * 3 / 2]u8 = undefined;
        // A note moved can empty the very tree the walk is in, which has to
        // outlast the walk.
        imp.walking = true;
        defer {
            imp.walking = false;
            imp.free(&imp.retired);
        }
        return imp.changeFanoutIn(root, root, &hex, 0, &full, 0, fanout);
    }

    fn changeFanoutIn(
        imp: *Importer,
        orig_root: *Node,
        node: *Node,
        hex: *[hash.max_hex_len]u8,
        hex_len: usize,
        full: *[hash.max_hex_len * 3 / 2]u8,
        full_len: usize,
        fanout: u8,
    ) Error!u64 {
        const hexsz = imp.kind.hexLen();
        try imp.load(node);
        var count: u64 = 0;
        var i: usize = 0;
        while (i < node.entries.?.items.len) : (i += 1) {
            const e = node.entries.?.items[i];
            const tmp_hex_len = hex_len + e.name.len;
            if (e.mode == 0 or tmp_hex_len > hexsz or e.name.len % 2 != 0) continue;
            @memcpy(hex[hex_len..tmp_hex_len], e.name);
            var tmp_full_len = full_len;
            if (tmp_full_len > 0) {
                full[tmp_full_len] = '/';
                tmp_full_len += 1;
            }
            @memcpy(full[tmp_full_len..][0..e.name.len], e.name);
            tmp_full_len += e.name.len;
            if (tmp_hex_len == hexsz and isHex(hex[0..hexsz])) {
                if (fanout == 0xff) {
                    count += 1;
                    continue;
                }
                var real_buf: [hash.max_hex_len * 3 / 2]u8 = undefined;
                const real = fanoutPath(hex[0..hexsz], fanout, &real_buf);
                if (std.mem.eql(u8, full[0..tmp_full_len], real)) {
                    count += 1;
                    continue;
                }
                const from = try imp.gpa.dupe(u8, full[0..tmp_full_len]);
                defer imp.gpa.free(from);
                var leaf: Entry = .{ .name = "", .mode = 0, .oid = Oid.zero(imp.kind) };
                var root_slot = orig_root;
                if (!try imp.removePath(&root_slot, from, &leaf, false)) return error.PathNotInBranch;
                _ = try imp.setPath(orig_root, real, leaf.oid, leaf.mode, leaf.sub);
            } else if (isDir(e.mode)) {
                count += try imp.changeFanoutIn(orig_root, e.sub.?, hex, tmp_hex_len, full, tmp_full_len, fanout);
            }
        }
        return count;
    }

    //=================================================================
    // Queries
    //=================================================================

    fn responder(imp: *Importer) ?*Io.Writer {
        return imp.options.responses orelse imp.options.output;
    }

    fn getMark(imp: *Importer, text: []const u8) Error!void {
        if (text.len == 0 or text[0] != ':') return error.InvalidDataref;
        const oid = try imp.markRefEol(text);
        const w = imp.responder() orelse return;
        try w.print("{f}\n", .{oid});
        try w.flush();
    }

    fn catBlob(imp: *Importer, text: []const u8) Error!void {
        const oid = if (text.len > 0 and text[0] == ':')
            try imp.markRefEol(text)
        else blk: {
            if (text.len != imp.kind.hexLen()) return error.InvalidDataref;
            break :blk Oid.parse(imp.kind, text) catch return error.InvalidDataref;
        };
        const w = imp.responder() orelse return;
        const found = imp.readObject(oid) catch |err| switch (err) {
            error.ObjectNotFound => {
                try w.print("{f} missing\n", .{oid});
                try w.flush();
                return;
            },
            else => |e| return e,
        };
        defer imp.repo.objectDatabase().allocator().free(found.bytes);
        if (found.type != .blob) return error.WrongObjectType;
        try w.print("{f} blob {d}\n", .{ oid, found.bytes.len });
        try w.writeAll(found.bytes);
        try w.writeByte('\n');
        try w.flush();
    }

    fn ls(imp: *Importer, text: []const u8, b: ?*Branch) Error!void {
        var root: *Node = undefined;
        // The tree a tree-ish names, read for this answer alone.
        var named: ?*Node = null;
        defer if (named) |node| imp.release(node);
        var p = text;
        if (p.len > 0 and p[0] == '"') {
            root = (b orelse return error.MalformedCommand).root;
        } else {
            var oid: Oid = undefined;
            if (p.len > 0 and p[0] == ':') {
                const r = try imp.markRefSpace(p);
                oid = r.oid;
                p = r.rest;
            } else {
                const hex_len = imp.kind.hexLen();
                if (p.len < hex_len) return error.InvalidDataref;
                oid = Oid.parse(imp.kind, p[0..hex_len]) catch return error.InvalidDataref;
                if (p.len == hex_len or p[hex_len] != ' ') return error.MalformedCommand;
                p = p[hex_len + 1 ..];
            }
            root = try imp.newNode(try imp.peelToTree(oid));
            named = root;
        }
        const path = try imp.parsePathEol(p);
        defer imp.gpa.free(path);
        var leaf: Entry = .{ .name = "", .mode = 0, .oid = Oid.zero(imp.kind) };
        _ = try imp.getPath(root, path, &leaf, true);
        if (leaf.sub) |copy| {
            defer imp.release(copy);
            leaf.oid = try imp.storeTree(copy);
        }
        const w = imp.responder() orelse return;
        if (leaf.mode == 0) {
            try w.writeAll("missing ");
        } else {
            const type_name = if (leaf.mode == gitlink_mode) "commit" else if (isDir(leaf.mode)) "tree" else "blob";
            try w.print("{o:0>6} {s} {f}\t", .{ leaf.mode, type_name, leaf.oid });
        }
        try c_quote.write(w, path, imp.quote_path);
        try w.writeByte('\n');
        try w.flush();
    }

    //=================================================================
    // Paths, marks and identities
    //=================================================================

    const Parsed = struct { path: []u8, rest: []const u8 };

    /// A path at the start of `text`: quoted, or bare up to a space (or to
    /// the end when it is the last field). The path is the importer's.
    fn parsePath(imp: *Importer, text: []const u8, last: bool) Error!Parsed {
        if (text.len > 0 and text[0] == '"') {
            const unquoted = try c_quote.unquote(imp.gpa, text) orelse return error.InvalidPath;
            if (std.mem.findScalar(u8, unquoted.name, 0) != null) {
                imp.gpa.free(unquoted.name);
                return error.InvalidPath;
            }
            return .{ .path = unquoted.name, .rest = text[unquoted.consumed..] };
        }
        const end = if (last) text.len else std.mem.findScalar(u8, text, ' ') orelse text.len;
        return .{ .path = try imp.gpa.dupe(u8, text[0..end]), .rest = text[end..] };
    }

    fn parsePathEol(imp: *Importer, text: []const u8) Error![]u8 {
        const parsed = try imp.parsePath(text, true);
        if (parsed.rest.len != 0) {
            imp.gpa.free(parsed.path);
            return error.MalformedCommand;
        }
        return parsed.path;
    }

    fn markNumber(text: []const u8) Error!struct { mark: u64, len: usize } {
        if (text.len == 0 or text[0] != ':') return error.MalformedCommand;
        var i: usize = 1;
        while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) {}
        if (i == 1) return error.MalformedCommand;
        const mark = decimal.digits(u64, text[1..i]) orelse return error.MalformedCommand;
        return .{ .mark = mark, .len = i };
    }

    fn markRefEol(imp: *Importer, text: []const u8) Error!Oid {
        const n = try markNumber(text);
        if (n.len != text.len) return error.MalformedCommand;
        return imp.marks.get(n.mark) orelse error.UnknownMark;
    }

    fn markRefSpace(imp: *Importer, text: []const u8) Error!struct { oid: Oid, rest: []const u8 } {
        const n = try markNumber(text);
        if (n.len >= text.len or text[n.len] != ' ') return error.MalformedCommand;
        return .{ .oid = imp.marks.get(n.mark) orelse return error.UnknownMark, .rest = text[n.len + 1 ..] };
    }

    /// An identity as git's `parse_ident` keeps it: the name and address as
    /// written, the date as the format makes it. The text is the command's.
    fn ident(imp: *Importer, text_in: []const u8) Error![]const u8 {
        // A missing name keeps the space before the `<`.
        var owned: std.ArrayList(u8) = .empty;
        if (text_in.len > 0 and text_in[0] == '<') try owned.append(imp.commandArena(), ' ');
        try owned.appendSlice(imp.commandArena(), text_in);
        const text = owned.items;
        const lt = std.mem.findAny(u8, text, "<>") orelse return error.InvalidIdent;
        if (text[lt] != '<') return error.InvalidIdent;
        if (lt != 0 and text[lt - 1] != ' ') return error.InvalidIdent;
        const gt = std.mem.findAnyPos(u8, text, lt + 1, "<>") orelse return error.InvalidIdent;
        if (text[gt] != '>') return error.InvalidIdent;
        if (gt + 1 >= text.len or text[gt + 1] != ' ') return error.InvalidIdent;
        const head = text[0 .. gt + 2];
        const when = text[gt + 2 ..];
        switch (imp.date_format) {
            .raw, .raw_permissive => {
                if (!validRawDate(when, imp.date_format == .raw)) return error.InvalidDate;
                return text;
            },
            .rfc2822 => {
                const parsed = gitdate.parse(when, .{ .now = .zero }) orelse return error.InvalidDate;
                return imp.withDate(head, parsed.secs, parsed.offset_minutes);
            },
            .now => {
                if (!std.mem.eql(u8, when, "now")) return error.InvalidDate;
                const now = imp.options.now orelse Now{ .secs = gitdate.seconds(Io.Clock.real.now(imp.io)) };
                return imp.withDate(head, now.secs, now.offset_minutes);
            },
        }
    }

    fn withDate(imp: *Importer, head: []const u8, secs: i64, offset_minutes: i32) Error![]const u8 {
        const sign: u8 = if (offset_minutes < 0) '-' else '+';
        const abs: u32 = @abs(offset_minutes);
        return imp.commandArena().print("{s}{d} {c}{d:0>2}{d:0>2}", .{ head, secs, sign, abs / 60, abs % 60 });
    }

    //=================================================================
    // Trees held in memory
    //=================================================================

    fn newNode(imp: *Importer, oid: ?Oid) Error!*Node {
        const n = try imp.gpa.create(Node);
        n.* = .{ .oid = oid, .entries = if (oid == null) .empty else null };
        imp.nodes.append(&n.link);
        return n;
    }

    fn nodeOf(link: *std.DoublyLinkedList.Node) *Node {
        return @alignCast(@fieldParentPtr("link", link)); // only a Node's own link is ever in a list
    }

    /// Give back a held tree and every one under it.
    fn release(imp: *Importer, node: *Node) void {
        imp.nodes.remove(&node.link);
        if (imp.walking) return imp.retired.append(&node.link);
        var going: std.DoublyLinkedList = .{};
        going.append(&node.link);
        imp.free(&going);
    }

    /// Free the held trees in `going` and what is under them. They wait in
    /// the list, not on the stack: copies and renames stack trees deeper
    /// than any one path reaches.
    fn free(imp: *Importer, going: *std.DoublyLinkedList) void {
        while (going.popFirst()) |link| {
            const node = nodeOf(link);
            if (node.entries) |*entries| {
                for (entries.items) |e| if (e.sub) |sub| {
                    imp.nodes.remove(&sub.link);
                    going.append(&sub.link);
                };
                entries.deinit(imp.gpa);
            }
            imp.gpa.destroy(node);
        }
    }

    /// Let go of what is held of a tree that is written, to be read again on
    /// its next use.
    fn unload(imp: *Importer, node: *Node) void {
        if (node.oid == null) return;
        const entries = if (node.entries) |*held| held else return;
        for (entries.items) |e| if (e.sub) |sub| imp.release(sub);
        entries.deinit(imp.gpa);
        node.entries = null;
    }

    /// `name` as the entries of held trees carry it: one copy of each.
    fn entryName(imp: *Importer, name: []const u8) Error![]const u8 {
        if (imp.names.getKey(name)) |held| return held;
        const owned = try imp.arena().dupe(u8, name);
        try imp.names.put(imp.gpa, owned, {});
        return owned;
    }

    /// Read a held tree's entries on first use: git's `load_tree`.
    fn load(imp: *Importer, node: *Node) Error!void {
        if (node.entries != null) return;
        node.entries = .empty;
        const oid = node.oid orelse return;
        if (oid.eql(imp.empty_tree)) return;
        const found = try imp.readObject(oid);
        defer imp.repo.objectDatabase().allocator().free(found.bytes);
        if (found.type != .tree) return error.WrongObjectType;
        var it = object.Tree.parse(imp.kind, found.bytes).iterate();
        while (try it.next()) |e| {
            const mode = e.mode.raw();
            try node.entries.?.append(imp.gpa, .{
                .name = try imp.entryName(e.name),
                .mode = mode,
                .oid = e.oid,
                .sub = if (isDir(mode)) try imp.newNode(e.oid) else null,
            });
        }
    }

    fn nameEql(imp: *const Importer, a: []const u8, b: []const u8) bool {
        if (imp.ignore_case) return std.ascii.eqlIgnoreCase(a, b);
        return std.mem.eql(u8, a, b);
    }

    /// git's `tree_content_set`: whether anything changed.
    fn setPath(imp: *Importer, node: *Node, path: []const u8, oid: Oid, mode: u32, subtree: ?*Node) Error!bool {
        try checkDepth(path, imp.repo.objectDatabase().maxTreeDepth());
        return imp.setPathIn(node, path, oid, mode, subtree);
    }

    fn setPathIn(imp: *Importer, node: *Node, path: []const u8, oid: Oid, mode: u32, subtree: ?*Node) Error!bool {
        const slash = std.mem.findScalar(u8, path, '/');
        const name = path[0 .. slash orelse path.len];
        if (name.len == 0) return error.InvalidPath;
        try imp.load(node);
        for (node.entries.?.items) |*e| {
            if (!imp.nameEql(e.name, name)) continue;
            if (slash == null) {
                if (!isDir(mode) and e.mode == mode and e.oid.eql(oid)) return false;
                const sub: ?*Node = if (isDir(mode)) subtree orelse try imp.newNode(oid) else null;
                if (e.sub) |old| imp.release(old);
                e.mode = mode;
                e.oid = oid;
                e.sub = sub;
                node.oid = null;
                return true;
            }
            if (!isDir(e.mode)) {
                e.sub = try imp.newNode(null);
                e.mode = dir_mode;
            }
            if (try imp.setPathIn(e.sub.?, path[slash.? + 1 ..], oid, mode, subtree)) {
                node.oid = null;
                return true;
            }
            return false;
        }
        var e: Entry = .{ .name = try imp.entryName(name), .mode = mode, .oid = oid };
        if (slash) |s| {
            e.mode = dir_mode;
            e.sub = try imp.newNode(null);
            _ = try imp.setPathIn(e.sub.?, path[s + 1 ..], oid, mode, subtree);
        } else if (isDir(mode)) {
            e.sub = subtree orelse try imp.newNode(oid);
        }
        try node.entries.?.append(imp.gpa, e);
        node.oid = null;
        return true;
    }

    /// git's `tree_content_remove`: whether the path is gone. `backup`
    /// takes the entry removed, its held tree with it. The root itself goes
    /// when `allow_root` and the path is empty.
    fn removePath(imp: *Importer, slot: **Node, path: []const u8, backup: ?*Entry, allow_root: bool) Error!bool {
        const node = slot.*;
        try imp.load(node);
        if (path.len == 0 and allow_root) {
            slot.* = try imp.newNode(null);
            if (backup) |out| {
                out.* = .{ .name = "", .mode = dir_mode, .oid = node.oid orelse Oid.zero(imp.kind), .sub = node };
            } else imp.release(node);
            return true;
        }
        try checkDepth(path, imp.repo.objectDatabase().maxTreeDepth());
        return imp.removeIn(node, path, backup);
    }

    fn removeIn(imp: *Importer, node: *Node, path: []const u8, backup_in: ?*Entry) Error!bool {
        var backup = backup_in;
        try imp.load(node);
        const slash = std.mem.findScalar(u8, path, '/');
        const name = path[0 .. slash orelse path.len];
        for (node.entries.?.items) |*e| {
            if (!imp.nameEql(e.name, name)) continue;
            // A file standing where a directory of the path would be: the
            // path cannot exist, and need not be deleted.
            if (slash != null and !isDir(e.mode)) return true;
            if (slash != null) {
                if (try imp.removeIn(e.sub.?, path[slash.? + 1 ..], backup)) {
                    for (e.sub.?.entries.?.items) |child| if (child.mode != 0) {
                        node.oid = null;
                        return true;
                    };
                    backup = null;
                } else return false;
            }
            if (backup) |out| {
                out.* = e.*;
            } else if (e.sub) |sub| imp.release(sub);
            e.mode = 0;
            e.sub = null;
            node.oid = null;
            return true;
        }
        return false;
    }

    /// git's `tree_content_get`: the entry at `path`, a held tree copied so
    /// changes to one do not reach the other.
    fn getPath(imp: *Importer, node: *Node, path: []const u8, leaf: *Entry, allow_root: bool) Error!bool {
        try checkDepth(path, imp.repo.objectDatabase().maxTreeDepth());
        return imp.getPathIn(node, path, leaf, allow_root);
    }

    fn getPathIn(imp: *Importer, node: *Node, path: []const u8, leaf: *Entry, allow_root: bool) Error!bool {
        const slash = std.mem.findScalar(u8, path, '/');
        const name = path[0 .. slash orelse path.len];
        if (name.len == 0 and !allow_root) return error.InvalidPath;
        try imp.load(node);
        if (name.len == 0) {
            leaf.* = .{ .name = "", .mode = dir_mode, .oid = node.oid orelse Oid.zero(imp.kind), .sub = try imp.copyNode(node) };
            return true;
        }
        for (node.entries.?.items) |e| {
            if (!imp.nameEql(e.name, name)) continue;
            if (slash == null) {
                leaf.* = e;
                if (e.sub) |sub| leaf.sub = try imp.copyNode(sub);
                return true;
            }
            if (!isDir(e.mode)) return false;
            return imp.getPathIn(e.sub.?, path[slash.? + 1 ..], leaf, false);
        }
        return false;
    }

    fn copyNode(imp: *Importer, node: *Node) Error!*Node {
        return imp.copyNodeAt(node, 0);
    }

    fn copyNodeAt(imp: *Importer, node: *Node, depth: u32) Error!*Node {
        if (node.oid) |oid| return imp.newNode(oid);
        if (depth > imp.repo.objectDatabase().maxTreeDepth()) return error.TreeTooDeep;
        const copy = try imp.newNode(null);
        for (node.entries.?.items) |e| {
            var c = e;
            if (e.sub) |sub| c.sub = try imp.copyNodeAt(sub, depth + 1);
            try copy.entries.?.append(imp.gpa, c);
        }
        return copy;
    }

    /// Write a held tree and everything changed under it: git's
    /// `store_tree`.
    fn storeTree(imp: *Importer, node: *Node) Error!Oid {
        return imp.storeTreeAt(node, 0);
    }

    /// `storeTree` for a node `depth` trees down. Copies and renames can
    /// stack held trees deeper than any one path reaches, so the depth is
    /// counted here too.
    fn storeTreeAt(imp: *Importer, node: *Node, depth: u32) Error!Oid {
        if (node.oid) |oid| return oid;
        if (depth > imp.repo.objectDatabase().maxTreeDepth()) return error.TreeTooDeep;
        try imp.load(node);
        const entries = &node.entries.?;
        // The trees below first, each entry where it was: one that cannot be
        // written leaves every held tree in one entry alone.
        for (entries.items) |*e| if (e.sub) |sub| {
            e.oid = try imp.storeTreeAt(sub, depth + 1);
        };
        var kept: usize = 0;
        for (entries.items) |e| {
            if (e.mode == 0) continue;
            entries.items[kept] = e;
            kept += 1;
        }
        entries.shrinkRetainingCapacity(kept);
        try sorting.stable(Entry, imp.gpa, entries.items, {}, entryLessThan);
        var out: Io.Writer.Allocating = .init(imp.gpa);
        defer out.deinit();
        for (entries.items) |e| {
            out.writer.print("{o} {s}\x00", .{ e.mode, e.name }) catch return error.OutOfMemory;
            out.writer.writeAll(e.oid.raw()) catch return error.OutOfMemory;
        }
        const oid = try imp.store(.tree, out.written(), 0);
        node.oid = oid;
        return oid;
    }

    //=================================================================
    // Objects
    //=================================================================

    /// Write an object, into the pack this import is filling, and name it
    /// by `mark` when that is not zero.
    fn store(imp: *Importer, t: object.Type, bytes: []const u8, mark: u64) Error!Oid {
        const oid = hash.Hasher.object(imp.kind, t.name(), bytes);
        if (mark != 0) try imp.marks.put(imp.gpa, mark, oid);
        try imp.types.put(imp.gpa, oid, t);
        if (imp.pending.contains(oid)) return oid;
        const db = imp.repo.objectDatabase();
        if (imp.pack == null) imp.pack = try db.beginPack(imp.io, .{});
        // What goes to memory (`holdWrites`) is read from there.
        const writer = if (imp.pack.?.file) |file| file.writer else return db.writeInto(imp.io, imp.pack.?, t, bytes);
        const held = writer.count();
        _ = try db.writeInto(imp.io, imp.pack.?, t, bytes);
        // One the pack or the repository has already is read from there, and
        // one longer than all that is held from the pack.
        if (writer.count() == held or bytes.len > imp.pending_limit) return oid;
        if (bytes.len > imp.pending_limit - imp.pending_bytes) imp.dropPending();
        try imp.pending.ensureUnusedCapacity(imp.gpa, 1);
        imp.pending.putAssumeCapacity(oid, .{ .type = t, .bytes = try imp.gpa.dupe(u8, bytes) });
        imp.pending_bytes += bytes.len;
        return oid;
    }

    /// Let go of the objects held in memory: each is in the open pack, or in
    /// the repository once that is closed.
    fn dropPending(imp: *Importer) void {
        var it = imp.pending.valueIterator();
        while (it.next()) |v| imp.gpa.free(v.bytes);
        imp.pending.clearRetainingCapacity();
        imp.pending_bytes = 0;
    }

    /// Finish the pack being filled, so what is in it reads from the
    /// repository: git's `end_packfile`.
    fn closePack(imp: *Importer) Error!void {
        const p = imp.pack orelse return;
        const db = imp.repo.objectDatabase();
        const small = if (p.file) |file| file.writer.count() <= imp.unpack_limit else false;
        if (small) {
            // git's `loosen_small_pack`: `unpack-objects` of the pack, which
            // is then dropped.
            for (p.file.?.writer.entries.items) |entry| {
                const found = try imp.readObject(entry.oid);
                defer db.allocator().free(found.bytes);
                _ = try db.write(imp.io, found.type, found.bytes);
            }
            imp.pack = null;
            db.abortPack(imp.io, p);
        } else {
            imp.pack = null;
            _ = try db.finishPack(imp.io, p);
        }
        imp.dropPending();
    }

    /// An object's type and bytes, from the open pack or the repository.
    /// The bytes are the caller's, in the object database's allocator
    /// whichever it came from.
    fn readObject(imp: *Importer, oid: Oid) Error!odb_mod.Odb.Read {
        const db = imp.repo.objectDatabase();
        if (imp.pending.get(oid)) |p| return .{ .type = p.type, .bytes = try db.allocator().dupe(u8, p.bytes) };
        if (imp.pack) |p| if (p.file) |file| if (try file.writer.read(imp.io, oid)) |found| return .{ .type = found.type, .bytes = found.bytes };
        return db.read(imp.io, oid);
    }

    fn typeOf(imp: *Importer, oid: Oid) Error!?object.Type {
        if (imp.types.get(oid)) |t| return t;
        const header = imp.repo.objectDatabase().readHeader(imp.io, oid) catch |err| switch (err) {
            error.ObjectNotFound => return null,
            else => |e| return e,
        };
        try imp.types.put(imp.gpa, oid, header.type);
        return header.type;
    }

    fn commitTree(imp: *Importer, oid: Oid) Error!Oid {
        const found = try imp.readObject(oid);
        defer imp.repo.objectDatabase().allocator().free(found.bytes);
        if (found.type != .commit) return error.WrongObjectType;
        const hex_len = imp.kind.hexLen();
        if (found.bytes.len < 5 + hex_len or !std.mem.startsWith(u8, found.bytes, "tree ")) return error.WrongObjectType;
        return Oid.parse(imp.kind, found.bytes[5..][0..hex_len]) catch error.WrongObjectType;
    }

    /// The commit `peeled` reached, or null where it reached none, as a
    /// ref update's check takes it; a cancel and a want of memory are
    /// returned.
    fn commitOrNull(peeled: Error!Oid) (Io.Cancelable || Allocator.Error)!?Oid {
        return peeled catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => |e| e,
            else => null,
        };
    }

    fn peelToCommit(imp: *Importer, start: Oid) Error!Oid {
        var oid = start;
        var depth: usize = 0;
        while (depth < 64) : (depth += 1) {
            const t = try imp.typeOf(oid) orelse return error.ObjectMissing;
            switch (t) {
                .commit => return oid,
                .tag => oid = try imp.tagTarget(oid),
                else => return error.WrongObjectType,
            }
        }
        return error.WrongObjectType;
    }

    fn peelToTree(imp: *Importer, start: Oid) Error!Oid {
        var oid = start;
        var depth: usize = 0;
        while (depth < 64) : (depth += 1) {
            const t = try imp.typeOf(oid) orelse return error.ObjectMissing;
            switch (t) {
                .tree => return oid,
                .commit => oid = try imp.commitTree(oid),
                .tag => oid = try imp.tagTarget(oid),
                else => return error.WrongObjectType,
            }
        }
        return error.WrongObjectType;
    }

    fn tagTarget(imp: *Importer, oid: Oid) Error!Oid {
        const found = try imp.readObject(oid);
        defer imp.repo.objectDatabase().allocator().free(found.bytes);
        const hex_len = imp.kind.hexLen();
        if (found.bytes.len < 7 + hex_len or !std.mem.startsWith(u8, found.bytes, "object ")) return error.WrongObjectType;
        return Oid.parse(imp.kind, found.bytes[7..][0..hex_len]) catch error.WrongObjectType;
    }

    //=================================================================
    // Refs
    //=================================================================

    /// Update every branch: git's `dump_branches` and `update_branch`.
    fn dumpBranches(imp: *Importer) Error!void {
        const db = imp.repo.objectDatabase();
        const branches = try imp.gpa.dupe(*Branch, imp.branches.values());
        defer imp.gpa.free(branches);
        if (imp.options.hooks != null) {
            // The order git's table of branches is read in, which is the
            // order its hook is told of them: by slot, the latest first.
            std.mem.reverse(*Branch, branches);
            try sorting.stable(*Branch, imp.gpa, branches, {}, slotLessThan);
        }
        for (branches) |b| {
            const store_refs = imp.repo.refStore();
            if (afterPrefix(b.name, "refs/replace/")) |rest| if (b.oid) |oid| {
                var hex_buf: [hash.max_hex_len]u8 = undefined;
                if (std.mem.eql(u8, rest, oid.hex(&hex_buf))) {
                    // A replacement of itself is dropped.
                    try imp.deleteRef(b.name);
                    continue;
                }
            };
            const new = b.oid orelse {
                if (b.delete) try imp.deleteRef(b.name);
                continue;
            };
            const old: ?Oid = if (try store_refs.resolve(imp.gpa, imp.io, b.name)) |r| blk: {
                imp.gpa.free(r.name);
                break :blk r.oid;
            } else null;
            if (!imp.force) if (old) |o| {
                const old_commit = try commitOrNull(imp.peelToCommit(o));
                const new_commit = try commitOrNull(imp.peelToCommit(new));
                if (old_commit == null or new_commit == null) {
                    try imp.rejected.append(imp.gpa, .{ .name = b.name, .new = new, .old = o, .reason = .missing_commits });
                    continue;
                }
                if (!try rev_walk.isAncestor(imp.gpa, imp.io, db, .{ .ancestor = old_commit.?, .descendant = new_commit.? }, .{})) {
                    try imp.rejected.append(imp.gpa, .{ .name = b.name, .new = new, .old = o, .reason = .not_fast_forward });
                    continue;
                }
            };
            var tx = imp.repo.beginRefs(imp.options.hooks);
            defer tx.deinit(imp.io);
            try tx.update(b.name, .{ .direct = new }, if (old) |o| .{ .matches = o } else .must_not_exist);
            try tx.commit(imp.io, imp.logMessage());
        }
    }

    fn dumpTags(imp: *Importer) Error!void {
        // git commits its transaction of tags with none in it too, and its
        // hook is told.
        if (imp.tags.items.len == 0 and imp.options.hooks == null) return;
        var tx = imp.repo.beginRefs(imp.options.hooks);
        defer tx.deinit(imp.io);
        // A tag made twice is the later one.
        var last: std.StringHashMapUnmanaged(usize) = .empty;
        defer last.deinit(imp.gpa);
        for (imp.tags.items, 0..) |t, i| try last.put(imp.gpa, t.name, i);
        for (imp.tags.items, 0..) |t, i| {
            if (last.get(t.name).? != i) continue;
            const name = try imp.gpa.print("refs/tags/{s}", .{t.name});
            defer imp.gpa.free(name);
            try tx.update(name, .{ .direct = t.oid }, .any);
        }
        try tx.commit(imp.io, imp.logMessage());
    }

    fn deleteRef(imp: *Importer, name: []const u8) Error!void {
        if (try imp.repo.refStore().read(imp.gpa, imp.io, name)) |found| switch (found) {
            .symbolic => |target| imp.gpa.free(target),
            .direct => {},
        } else if (imp.options.hooks == null) return;
        var tx = imp.repo.beginRefs(imp.options.hooks);
        defer tx.deinit(imp.io);
        try tx.delete(name, .any);
        try tx.commit(imp.io, imp.logMessage());
    }

    fn logMessage(imp: *Importer) refs_mod.LogMessage {
        return .{ .who = imp.options.who, .message = "fast-import", .policy = imp.repo.reflogPolicy() };
    }
};

/// The slot of git's table of branches that `name` is in: `hc_str`, over its
/// 1039 slots.
fn branchSlot(name: []const u8) u32 {
    var code: u32 = 0;
    for (name) |c| code = code *% 31 +% @as(u32, @bitCast(@as(i32, @as(i8, @bitCast(c)))));
    return code % 1039;
}

fn slotLessThan(_: void, a: *Branch, b: *Branch) bool {
    return branchSlot(a.name) < branchSlot(b.name);
}

fn entryLessThan(_: void, a: Entry, b: Entry) bool {
    return baseNameCompare(a.name, a.mode, b.name, b.mode) == .lt;
}

/// git's `base_name_compare`: a directory sorts as its name and a `/`.
fn baseNameCompare(a: []const u8, a_mode: u32, b: []const u8, b_mode: u32) std.math.Order {
    const len = @min(a.len, b.len);
    const order = std.mem.order(u8, a[0..len], b[0..len]);
    if (order != .eq) return order;
    const c1: u8 = if (len < a.len) a[len] else if (isDir(a_mode)) '/' else 0;
    const c2: u8 = if (len < b.len) b[len] else if (isDir(b_mode)) '/' else 0;
    return std.math.order(c1, c2);
}

fn afterPrefix(text: []const u8, prefix: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, text, prefix)) return null;
    return text[prefix.len..];
}

/// The decimal number `text` begins with, as `strtoumax` reads it.
fn leadingNumber(text: []const u8) ?u64 {
    var i: usize = 0;
    while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) {}
    if (i == 0) return null;
    return decimal.digits(u64, text[0..i]);
}

fn parseOctal(text: []const u8) ?u32 {
    if (text.len == 0 or text.len > 6) return null;
    var value: u32 = 0;
    for (text) |c| {
        if (c < '0' or c > '7') return null;
        value = value * 8 + (c - '0');
    }
    return value;
}

fn isHex(text: []const u8) bool {
    for (text) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

/// git's `validate_raw_date`: `<seconds> <±zone>`, the zone no more than
/// 1400 when `strict`.
fn validRawDate(text: []const u8, strict: bool) bool {
    const space = std.mem.findScalar(u8, text, ' ') orelse return false;
    if (space == 0) return false;
    const seconds = decimal.strtoul(text, 10, 64);
    if (seconds.overflow or seconds.end == 0 or seconds.end != space) return false;
    const zone = text[space + 1 ..];
    if (zone.len < 2 or (zone[0] != '+' and zone[0] != '-')) return false;
    const read = decimal.strtoul(zone[1..], 10, 64);
    if (read.overflow or read.end == 0 or read.end != zone.len - 1) return false;
    const value: u64 = @intCast(read.value);
    return !(strict and value > 1400);
}

/// A path deeper than `limit` is refused before a walk along it recurses
/// once per component.
fn checkDepth(path: []const u8, limit: u32) Error!void {
    if (std.mem.countScalar(u8, path, '/') >= limit) return error.TreeTooDeep;
}

/// git's `verify_path`, as the repository's `core.protectNTFS` and
/// `core.protectHFS` say: no empty, `.` or `..` component, no spelling of
/// `.git` a protected file system opens as it, nor of `.gitmodules` for a
/// symlink.
fn validPath(path: []const u8, mode: u32, protect: safe_path.Protect) bool {
    _ = safe_path.checked(path, .{ .use = .stored, .protect = protect, .symlink = mode == 0o120000 }) catch return false;
    return true;
}

fn validSignatureFormat(text: []const u8) bool {
    for ([_][]const u8{ "openpgp", "x509", "ssh", "unknown" }) |f| if (std.mem.eql(u8, text, f)) return true;
    return false;
}

/// A signature as a commit header: its lines joined by a newline and a
/// space, as git's `add_gpgsig_to_commit` writes them.
fn writeSignatureHeader(w: *Io.Writer, header: []const u8, signature: []const u8) Io.Writer.Error!void {
    try w.writeAll(header);
    var it = std.mem.splitScalar(u8, signature, '\n');
    var first = true;
    while (it.next()) |line| {
        if (!first) try w.writeAll("\n ");
        try w.writeAll(line);
        first = false;
    }
    try w.writeByte('\n');
}

/// git's `convert_num_notes_to_fanout`: one level per byte of the count.
fn fanoutFor(num_notes: u64) u8 {
    var n = num_notes;
    var fanout: u8 = 0;
    while (true) {
        n >>= 8;
        if (n == 0) break;
        fanout += 1;
    }
    return fanout;
}

/// git's `construct_path_with_fanout`.
fn fanoutPath(hex: []const u8, fanout: u8, buf: []u8) []const u8 {
    var i: usize = 0;
    var j: usize = 0;
    var f = fanout;
    while (f > 0) : (f -= 1) {
        buf[i] = hex[j];
        buf[i + 1] = hex[j + 1];
        buf[i + 2] = '/';
        i += 3;
        j += 2;
    }
    @memcpy(buf[i..][0 .. hex.len - j], hex[j..]);
    return buf[0 .. i + hex.len - j];
}

test "a tree's entries sort as git sorts them, a directory as its name and a slash" {
    try expect.equal(std.math.Order.lt, baseNameCompare("a.c", 0o100644, "a", dir_mode));
    try expect.equal(std.math.Order.gt, baseNameCompare("a0", 0o100644, "a", dir_mode));
    try expect.equal(std.math.Order.lt, baseNameCompare("a", 0o100644, "a.c", 0o100644));
}

test "a note's path splits a byte off per level of fanout" {
    var buf: [hash.max_hex_len * 3 / 2]u8 = undefined;
    const hex = "0123456789abcdef0123456789abcdef01234567";
    try std.testing.expectEqualStrings(hex, fanoutPath(hex, 0, &buf));
    try std.testing.expectEqualStrings("01/23456789abcdef0123456789abcdef01234567", fanoutPath(hex, 1, &buf));
    try std.testing.expectEqualStrings("01/23/456789abcdef0123456789abcdef01234567", fanoutPath(hex, 2, &buf));
    try expect.equal(@as(u8, 0), fanoutFor(255));
    try expect.equal(@as(u8, 1), fanoutFor(256));
    try expect.equal(@as(u8, 2), fanoutFor(65536));
}

test "a raw date is seconds and a zone, the zone no more than fourteen hours unless permissive" {
    try std.testing.expect(validRawDate("1700000000 +0100", true));
    try std.testing.expect(validRawDate("0 -0000", true));
    try std.testing.expect(!validRawDate("1700000000 +1500", true));
    try std.testing.expect(validRawDate("1700000000 +1500", false));
    try std.testing.expect(!validRawDate("1700000000 0100", true));
    try std.testing.expect(!validRawDate("1700000000", true));
}

test "an import writes one pack however many bytes its objects take, and reads back from it what it no longer holds in memory" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // More objects than are written loose, and no more: `count` of them, each
    // a third of what is held in memory, before a commit naming the first.
    for ([_]struct { count: usize, packs: usize }{ .{ .count = 120, .packs = 1 }, .{ .count = 20, .packs = 0 } }) |case| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var repo = try Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
        defer repo.deinit(io);
        var stream: std.ArrayList(u8) = .empty;
        defer stream.deinit(gpa);
        for (1..case.count + 1) |i| try stream.print(gpa, "blob\nmark :{d}\ndata 1000\n{d:0>1000}\n", .{ i, i });
        try stream.appendSlice(gpa, "commit refs/heads/main\ncommitter A <a> 1 +0000\ndata 0\nM 100644 :1 f\n\ncat-blob :1\n");
        var input: Io.Reader = .fixed(stream.items);
        var answers: Io.Writer.Allocating = .init(gpa);
        defer answers.deinit();
        var imp: Importer = try .init(gpa, io, &repo, &input, .{ .who = .{ .name = "A", .email = "a", .when_secs = 1, .offset_minutes = 0 }, .output = &answers.writer, .hooks = null });
        defer imp.deinit();
        imp.pending_limit = 3000;
        try imp.run();

        const db = repo.objectDatabase();
        try expect.equal(case.packs, db.packCount());
        var want: [1000]u8 = undefined;
        // The answer: the object's header, its bytes, and a newline.
        const answered = answers.written();
        try std.testing.expectEqualStrings(try std.mem.print(&want, "{d:0>1000}", .{1}), answered[answered.len - 1001 ..][0..1000]);
        for (1..case.count + 1) |i| {
            const got = try db.read(io, imp.marks.get(i).?);
            defer db.allocator().free(got.bytes);
            try std.testing.expectEqualStrings(try std.mem.print(&want, "{d:0>1000}", .{i}), got.bytes);
        }
    }
}

// The input seam's own tests, reached from here as preflight's test imports ask.
test {
    _ = @import("input.zig");
}
