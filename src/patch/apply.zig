//! `git apply`: a patch carried into the working tree, the index, or both.
//!
//! Every file the patch touches is checked and patched in memory first, and
//! has room where it goes; nothing is written until every one of them
//! applies, so a patch that does not apply leaves everything as it was,
//! which is git's own rule. A file changed under its own name is replaced in
//! one step, never taken away first. With
//! `reject` the files that apply are written and each rejected hunk goes
//! into `<file>.rej`; with `three_way` a file whose hunks do not apply is
//! merged from the blobs its `index` line names, its conflicts left in the
//! index and the file as a merge leaves them.
//!
//! A hunk is placed as git places one: at its own line first, then a line
//! further away on alternate sides until it fits, its context trimmed only
//! where `min_context` is given and as far as it allows; a hunk at the
//! start or the end of a file must stay there unless its context is gone.
//! Whitespace is checked and, under `.fix`, corrected with git's rules,
//! `core.whitespace` and the `whitespace` attribute; `ignore_space_change`
//! matches context lines regardless of their whitespace, and corrects the
//! context to the file's.
//! This is git's `apply.c` from `apply_one_fragment` down, decision for
//! decision. One check differs: with the index as a target, a file whose
//! stat no longer matches its entry is compared by content, and taken as
//! matching when the content does, where git says "does not match index"
//! until the index is refreshed.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const input = @import("input.zig");
const c_quote = @import("../text.zig").c_quote;
const ctype = @import("../text.zig").ctype;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const patchparse = @import("patch.zig");
const hunks = @import("parallax").patch;
const whitespace = @import("../text.zig").whitespace;
const binarypatch = @import("../diff/binary.zig");
const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const odb_mod = @import("../odb/odb.zig");
const index_mod = @import("../index/index.zig");
const sparse_index = @import("../index/sparse_index.zig");
const repo_mod = @import("../repo/repo.zig");
const worktree = @import("../checkout/checkout.zig");
const attributes = @import("../patterns.zig").attributes;
const convert = @import("../checkout/convert.zig");
const Grants = @import("../repo/grants.zig").Grants;
const granted = @import("../repo/granted.zig");
const blob_merge = @import("../merge/blob_merge.zig");
const diff = @import("../diff/diff.zig");
const fs = @import("../fs/fs.zig");
const disk_names = @import("../fs.zig").disk_names;
const safe_path = @import("../names.zig").path;
const glob_mod = @import("../text.zig").glob;
const rerere = @import("../merge/rerere.zig");
const order = @import("../text.zig").order;

const Oid = hash.Oid;
const Repository = repo_mod.Repository;
const Index = index_mod.Index;
const FilePatch = patchparse.FilePatch;
const Mode = patchparse.Mode;

/// Errors from applying a patch.
pub const Error = error{
    /// `merge.conflictStyle` is bare or names a style git does not know,
    /// which git dies on.
    InvalidConflictStyle,
    /// At least one file did not apply and `reject` was not asked for.
    /// Nothing was written; `Diagnostic.failures` says which and why.
    PatchDoesNotApply,
    /// The input holds no patch, and `allow_empty` was not asked for.
    NoValidPatches,
    /// `whitespace` is `.@"error"` or `.error_all` and an added line has a
    /// whitespace error. Nothing was written.
    WhitespaceErrors,
    /// `--index`, `--cached` or `--3way` in a repository with no working
    /// tree for the first, or the working tree asked of a bare repository.
    BareRepository,
    /// `reject` and `three_way` together, which git refuses.
    RejectWithThreeWay,
    /// A resolution for conflicts (`--ours`, `--theirs`, `--union`)
    /// without `three_way`.
    ResolveWithoutThreeWay,
    /// `core.whitespace` or a `whitespace` attribute names both
    /// `tab-in-indent` and `indent-with-non-tab`.
    ConflictingWhitespaceRules,
    /// The patch is `max_patch_size` or longer, which git refuses as "patch
    /// too large" before reading it, so that no count in it can overflow.
    PatchTooLarge,
} || patchparse.Error || worktree.Error || index_mod.ReadError || index_mod.WriteError || odb_mod.Error ||
    convert.Error || attributes.Error || rerere.Error || repo_mod.Error || aegis.own.ReadFileError ||
    Io.Dir.ReadLinkError || fs.StatError || Io.Dir.DeleteFileError || Io.Dir.CreateDirPathError ||
    Io.Dir.WriteFileError || Io.Dir.RenamePreserveError || fs.RemoveEmptyTreeError || Io.Dir.CreateDirError;

/// What `apply` does with whitespace errors in the lines a patch adds:
/// git's `--whitespace`.
pub const Whitespace = enum {
    /// Say nothing.
    nowarn,
    /// Report them and apply.
    warn,
    /// Correct them, in added lines and in the context they match.
    fix,
    /// Refuse the patch when there are any, reporting the first five.
    @"error",
    /// Refuse it, reporting all of them.
    error_all,

    /// The action a `--whitespace` or `apply.whitespace` word names;
    /// `strip` is `fix`'s old name.
    pub fn parse(text: []const u8) ?Whitespace {
        if (std.mem.eql(u8, text, "nowarn")) return .nowarn;
        if (std.mem.eql(u8, text, "warn")) return .warn;
        if (std.mem.eql(u8, text, "fix") or std.mem.eql(u8, text, "strip")) return .fix;
        if (std.mem.eql(u8, text, "error")) return .@"error";
        if (std.mem.eql(u8, text, "error-all")) return .error_all;
        return null;
    }
};

/// Where the patch goes.
pub const Target = enum {
    /// The working tree only: `git apply`.
    worktree,
    /// The working tree and the index, which must agree for every file
    /// the patch touches: `git apply --index`.
    index,
    /// The index only: `git apply --cached`.
    cached,
};

/// One `--include` or `--exclude`, in the order given; the first that
/// matches a path decides it.
pub const Limit = struct {
    pattern: []const u8,
    include: bool,
};

/// How a patch is applied.
pub const Options = struct {
    target: Target = .worktree,
    /// `--check`: see whether it applies, and write nothing.
    check: bool = false,
    /// `-R`.
    reverse: bool = false,
    /// `--reject`: write what applies, and the rest into `.rej` files. The
    /// index takes nothing unless everything applies, as in git.
    reject: bool = false,
    /// `--3way`: fall back to a three-way merge from the blobs the patch
    /// names. Implies the index.
    three_way: bool = false,
    /// `--ours`, `--theirs`, `--union` for the three-way merge's
    /// conflicts.
    resolve: blob_merge.Resolve = .markers,
    /// `--whitespace`; `null` reads `apply.whitespace` and falls back to
    /// `.warn` (`.nowarn` under `check`).
    whitespace: ?Whitespace = null,
    /// `--ignore-space-change`; `null` reads `apply.ignoreWhitespace`.
    ignore_space_change: ?bool = null,
    /// `-C<n>`: at least this many lines of context must match, the rest
    /// trimmed when a hunk finds no place; `null` trims none, so every line
    /// of context must match, as git has it without `-C`.
    min_context: ?usize = null,
    /// `-p<n>`; `null` is one, guessed for traditional patches.
    strip: ?usize = null,
    /// `--directory`: prepended to every path, without a trailing slash.
    directory: []const u8 = "",
    /// `--unidiff-zero`.
    unidiff_zero: bool = false,
    /// `--allow-overlap`.
    allow_overlap: bool = false,
    /// `--inaccurate-eof`.
    inaccurate_eof: bool = false,
    /// `--recount`.
    recount: bool = false,
    /// `--no-add`: removals only.
    no_add: bool = false,
    /// `--allow-empty`: an input with no patch is not an error.
    allow_empty: bool = false,
    /// `-N`: a file the patch creates is added to the index as intent to
    /// add. Only for `.worktree`, as in git: with the index as a target, or
    /// `three_way`, it says nothing.
    intent_to_add: bool = false,
    /// `--include` and `--exclude`.
    limits: []const Limit = &.{},
    /// The filters files are compared, read and written through. With none a
    /// required one is refused before anything is written, and any other
    /// passed over. No hook runs here.
    grants: Grants,
    /// Where a refusal is described.
    diagnostics: ?*Diagnostic = null,
    /// An index of the caller's to apply to in place of the repository's:
    /// read and changed here, unless `reject` left something out, and
    /// written by the caller. `git am` applies to such an index when it
    /// builds a three-way merge's sides.
    index: ?*index_mod.Index = null,
};

/// Why a file did not apply: git's message for it.
pub const Reason = enum {
    /// "patch does not apply": a hunk found no place.
    does_not_apply,
    /// The file the patch changes is not there.
    does_not_exist,
    /// "does not exist in index".
    not_in_index,
    /// "does not match index".
    does_not_match_index,
    /// "already exists in index", or "appears as both a file and as a
    /// directory": the index holds a file where a directory above it goes,
    /// or a file under its name.
    already_in_index,
    /// "already exists in working directory".
    already_in_worktree,
    /// "wrong type": a file where the patch expects a symlink, or the
    /// other way round.
    wrong_type,
    /// "has been renamed/deleted" by an earlier file of the same patch.
    renamed_or_deleted,
    /// "affected file is beyond a symbolic link".
    beyond_symlink,
    /// "reading from ... beyond a symbolic link": the old file of a
    /// change, rename, copy or deletion lies past a symlink in the working
    /// tree, which would read or remove what is outside it.
    reading_beyond_symlink,
    /// "invalid path".
    invalid_path,
    /// "new mode does not match old mode": a type change in one patch.
    mode_mismatch,
    /// "removal patch leaves file contents".
    removal_leaves_contents,
    /// "cannot apply binary patch without full index line".
    binary_needs_full_index,
    /// "the patch applies to ... which does not match the current
    /// contents".
    binary_preimage_mismatch,
    /// "the patch applies to an empty ... but it is not empty".
    binary_not_empty,
    /// "cannot reverse-apply a binary patch without the reverse hunk".
    binary_not_reversible,
    /// "binary patch to ... creates incorrect result".
    binary_wrong_result,
    /// "missing binary patch data": `Binary files ... differ` with no
    /// data, and no postimage in the repository.
    binary_missing_data,
    /// "corrupt patch for submodule".
    corrupt_submodule_patch,
    /// A write failed, and the old file of a rename or a deletion could not
    /// go back to its place, as another process had put something there or
    /// the file system refused: `Failure.path` is where it stands.
    old_file_kept_here,
};

/// One file that did not apply.
pub const Failure = struct {
    /// The old name where there is one, as git names it.
    path: []const u8,
    reason: Reason,
};

/// Where a refusal is described. Caller-owned; `apply` clears it.
pub const Diagnostic = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: std.heap.ArenaAllocator.State = .{},
    failures: std.ArrayList(Failure) = .empty,
    /// The patch line a parse refusal is about.
    line: usize = 0,

    pub fn init(gpa: Allocator) Diagnostic {
        return .{ .gpa = gpa };
    }

    pub fn deinit(d: *Diagnostic) void {
        d.failures.deinit(d.gpa);
        var arena = d.arena.promote(d.gpa);
        arena.deinit();
        d.* = undefined;
    }

    fn reset(d: *Diagnostic) void {
        d.failures.clearRetainingCapacity();
        var arena = d.arena.promote(d.gpa);
        _ = arena.reset(.free_all);
        d.arena = arena.state;
        d.line = 0;
    }

    fn add(d: *Diagnostic, path: []const u8, reason: Reason) Allocator.Error!void {
        var arena = d.arena.promote(d.gpa);
        defer d.arena = arena.state;
        const copy = try arena.allocator().dupe(u8, path);
        try d.failures.append(d.gpa, .{ .path = copy, .reason = reason });
    }
};

/// What git prints along the way, as values.
pub const Note = union(enum) {
    /// "Hunk #n succeeded at <line> (offset <k> lines)."
    offset: struct { path: []const u8, hunk: usize, at: usize, offset: isize },
    /// "Context reduced to (<leading>/<trailing>) to apply fragment at
    /// <line>".
    context_reduced: struct { path: []const u8, leading: usize, trailing: usize, at: usize },
    /// A whitespace error, at the patch line the added line is on, with
    /// git's description and the line's text. Only the first five are
    /// noted unless `.error_all`.
    whitespace: struct { line: usize, kinds: whitespace.Rule, text: []const u8 },
    /// "<path> has type <mode>, expected <mode>".
    mode_differs: struct { path: []const u8, has: Mode, expected: Mode },
    /// "file <path> becomes empty but is not deleted".
    becomes_empty: struct { path: []const u8 },
};

/// One file's result.
pub const File = struct {
    old_path: ?[]const u8,
    new_path: ?[]const u8,
    status: Status,
    /// The hunks, counting from one, that went to the `.rej` file.
    rejected_hunks: []const usize = &.{},

    pub const Status = enum {
        /// Every hunk applied.
        applied,
        /// Some hunks were rejected; the rest were written.
        partly_rejected,
        /// The whole file was rejected: it did not apply at all.
        rejected,
        /// Merged with conflicts by the three-way fallback.
        conflicted,
        /// Merged cleanly by the three-way fallback.
        merged,
    };
};

/// What `apply` did.
pub const Outcome = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: std.heap.ArenaAllocator.State,
    /// Every file of the patch the limits kept, in the order applied.
    files: []const File,
    /// The paths left with conflicts, sorted: git's `U <path>` lines.
    conflicted: []const []const u8,
    notes: []const Note,
    /// Lines that added whitespace errors.
    whitespace_errors: usize,
    /// Lines whose whitespace errors were corrected under `.fix`.
    whitespace_fixed: usize,
    /// Whether anything was written: false under `check`, and for the
    /// index alone when `reject` left something out.
    written: bool,

    /// Whether everything applied with no rejected hunk and no conflict:
    /// git's exit status zero.
    pub fn clean(o: *const Outcome) bool {
        if (o.conflicted.len != 0) return false;
        for (o.files) |f| switch (f.status) {
            .applied, .merged => {},
            else => return false,
        };
        return true;
    }

    pub fn deinit(o: *Outcome) void {
        var arena = o.arena.promote(o.gpa);
        arena.deinit();
        o.* = undefined;
    }
};

//=========================================================================
// Images: a file as lines, each with a hash that ignores whitespace
//=========================================================================

const line_common: u8 = 1;
const line_patched: u8 = 2;

const Line = struct {
    len: usize,
    hash: u24,
    flag: u8,
};

fn hashLine(bytes: []const u8) u24 {
    var h: u32 = 0;
    for (bytes) |c| {
        if (!ctype.isSpace(c)) h = h *% 3 +% c;
    }
    return @truncate(h);
}

const Image = struct {
    buf: std.ArrayList(u8) = .empty,
    lines: std.ArrayList(Line) = .empty,

    fn deinit(img: *Image, gpa: Allocator) void {
        img.buf.deinit(gpa);
        img.lines.deinit(gpa);
        img.* = undefined;
    }

    fn clear(img: *Image) void {
        img.buf.clearRetainingCapacity();
        img.lines.clearRetainingCapacity();
    }

    fn addLine(img: *Image, gpa: Allocator, bytes: []const u8, flag: u8) Allocator.Error!void {
        try img.lines.append(gpa, .{ .len = bytes.len, .hash = hashLine(bytes), .flag = flag });
    }

    /// Take `bytes` as the image, with a line table unless `lines` is false.
    fn prepare(img: *Image, gpa: Allocator, bytes: []const u8, lines: bool) Allocator.Error!void {
        img.clear();
        try img.buf.appendSlice(gpa, bytes);
        if (!lines) return;
        var at: usize = 0;
        while (at < bytes.len) {
            var next = std.mem.findScalarPos(u8, bytes, at, '\n') orelse bytes.len;
            if (next < bytes.len) next += 1;
            try img.addLine(gpa, bytes[at..next], 0);
            at = next;
        }
    }

    /// The bytes the line table covers: all of `buf` once the table is
    /// made.
    fn tableLen(img: *const Image) usize {
        var n: usize = 0;
        for (img.lines.items) |l| n += l.len;
        return n;
    }

    fn removeFirstLine(img: *Image) void {
        const n = img.lines.items[0].len;
        @memmove(img.buf.items[0 .. img.buf.items.len - n], img.buf.items[n..]);
        img.buf.shrinkRetainingCapacity(img.buf.items.len - n);
        _ = img.lines.orderedRemove(0);
    }

    fn removeLastLine(img: *Image) void {
        const n = img.lines.items[img.lines.items.len - 1].len;
        img.buf.shrinkRetainingCapacity(img.buf.items.len - n);
        _ = img.lines.pop();
    }
};

//=========================================================================
// The state of one call
//=========================================================================

/// A file of the patch, with what applying it found.
const Entry = struct {
    p: FilePatch,
    ws_rule: whitespace.Rule = 0,
    result: ?[]u8 = null,
    rejected: bool = false,
    frag_rejected: []bool = &.{},
    conflicted_threeway: bool = false,
    direct_to_threeway: bool = false,
    merged_threeway: bool = false,
    threeway_stage: [3]?Oid = .{ null, null, null },
};

const PathState = union(enum) {
    patched: *Entry,
    was_deleted,
    to_be_deleted,
};

const WsAction = enum { nowarn, warn, die, correct };

const State = struct {
    gpa: Allocator,
    io: Io,
    a: Allocator,
    repo: *Repository,
    options: Options,
    rules: worktree.Rules,
    conv: convert.Session,
    ws_action: WsAction,
    ws_ignore_change: bool,
    squelch: usize,
    whitespace_error: usize = 0,
    applied_after_fixing_ws: usize = 0,
    apply: bool,
    check_index: bool,
    cached: bool,
    update_index: bool = false,
    /// The index applied to: the caller's, `owned_index` for a check, or
    /// `locked_index`'s for an update of the repository's.
    index: ?*Index = null,
    owned_index: ?Index = null,
    locked_index: ?Repository.LockedIndex = null,
    fn_table: std.StringHashMapUnmanaged(PathState) = .empty,
    /// The old files moved out of the way of the writes, in order.
    aside: std.ArrayList(Aside) = .empty,
    /// The files written where none stood, in order.
    created: std.ArrayList(Created) = .empty,
    removed_symlinks: std.StringHashMapUnmanaged(void) = .empty,
    kept_symlinks: std.StringHashMapUnmanaged(void) = .empty,
    notes: std.ArrayList(Note) = .empty,
    p_context: usize,

    /// The working tree, `null` in a bare repository: the repository's,
    /// which it keeps open.
    fn workTree(st: *const State) ?Io.Dir {
        return st.repo.workDirectory();
    }

    fn note(st: *State, n: Note) Allocator.Error!void {
        try st.notes.append(st.a, n);
    }

    fn fail(st: *State, entry: *Entry, reason: Reason) Error!bool {
        _ = entry.p;
        if (st.options.diagnostics) |d| try d.add(entry.p.name(), reason);
        return false;
    }
};

//=========================================================================
// The entry point
//=========================================================================

/// git's `MAX_APPLY_SIZE`: a patch this long or longer is refused.
pub const max_patch_size: usize = 1023 * 1024 * 1024;

/// Apply `text`, a patch or an email or anything else holding patches, to
/// `repo` as `options.target` says.
///
/// Returns what was done. A patch that does not apply is
/// `error.PatchDoesNotApply` with nothing written, unless `reject` or
/// `three_way` says otherwise, in which case `Outcome.clean` says whether
/// everything went in.
pub fn apply(gpa: Allocator, io: Io, repo: *Repository, text: []const u8, options: Options) Self.Error!Outcome {
    if (text.len >= max_patch_size) return error.PatchTooLarge;
    if (options.diagnostics) |d| d.reset();
    if (options.reject and options.three_way) return error.RejectWithThreeWay;
    if (options.resolve != .markers and !options.three_way) return error.ResolveWithoutThreeWay;

    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_instance.deinit();
    const a = arena_instance.allocator();

    const config = repo.configuration();
    const ws_option: ?Whitespace = options.whitespace orelse if (config.get("apply.whitespace")) |v| Whitespace.parse(v) else null;
    const ignore_change = options.ignore_space_change orelse blk: {
        const v = config.get("apply.ignorewhitespace") orelse break :blk false;
        break :blk std.mem.eql(u8, v, "change");
    };
    const check_index = options.target != .worktree or options.three_way;
    const cached = options.target == .cached;
    const writes = !options.check;
    const ws = wsPolicy(ws_option, writes);

    const wt: ?Io.Dir = repo.workDirectory();
    if (!cached and wt == null) return error.BareRepository;

    // git reads the attributes for the whitespace rule, line endings and
    // filters.
    var state = try repo.loadWorktree(io, .{
        .filters = options.grants.filters,
        .attributes = if (wt == null) .global else .working_tree,
    });
    defer state.deinit(io);
    var rules = state.rules();
    // With no working tree none is asked.
    if (wt == null) rules.attrs = null;
    const configured_ws = if (config.get("core.whitespace")) |v|
        whitespace.parse(v) catch return error.ConflictingWhitespaceRules
    else
        whitespace.default_rule;

    // git's `check_apply_state`: the index takes every file whole.
    var effective = options;
    effective.intent_to_add = options.intent_to_add and !check_index;
    effective.grants.filters = granted.lent(rules.filters);

    var st: State = .{
        .gpa = gpa,
        .io = io,
        .a = a,
        .repo = repo,
        .options = effective,
        .rules = rules,
        .conv = .open(gpa, io, .{
            .wt = .of(wt orelse repo.gitDirectory()),
            .kind = repo.objectFormat(),
            .core = rules.core,
            .filters = rules.filters,
            .programs = options.grants.programs,
        }),
        .ws_action = ws.action,
        .ws_ignore_change = ignore_change,
        .squelch = ws.squelch,
        .apply = writes,
        .check_index = check_index,
        .cached = cached,
        .p_context = options.min_context orelse std.math.maxInt(usize),
    };
    defer st.conv.deinit(io);
    defer if (st.owned_index) |*ix| ix.deinit();
    defer if (st.locked_index) |*locked| locked.deinit(io);
    defer if (rules.attrs) |attrs| attrs.leave();

    var parsed = try parsePatches(gpa, a, repo.objectFormat(), text, options);
    defer parsed.deinit();

    var list: std.ArrayList(*Entry) = .empty;
    const skipped = try keepEntries(&st, parsed.files, configured_ws, &list);
    if (list.items.len == 0 and skipped == 0) {
        if (!options.allow_empty) return error.NoValidPatches;
    }

    // whitespace, as git checks it while reading the hunks
    for (list.items) |entry| try checkPatchWhitespace(&st, entry);
    if (st.whitespace_error != 0 and st.ws_action == .die) st.apply = false;

    st.update_index = (st.check_index or st.options.intent_to_add) and st.apply;
    if (st.check_index or st.update_index) try useIndex(&st);
    const any_failed = try checkAll(&st, list.items);

    if (st.whitespace_error != 0 and st.ws_action == .die) {
        if (options.diagnostics) |d| d.line = 0;
        return error.WhitespaceErrors;
    }
    if (any_failed and !options.reject) return error.PatchDoesNotApply;
    // What is left out leaves the index as it was, as git drops its lock of
    // it: the files hold what applied, and nothing of it is staged.
    if (any_failed or anyRejected(list.items)) st.update_index = false;
    const conflicted = try writeAll(&st, list.items);

    const files = try resultFiles(a, list.items);
    try ownNames(&st, conflicted);
    return .{
        .gpa = gpa,
        .arena = arena_instance.state,
        .files = files,
        .conflicted = conflicted,
        .notes = st.notes.items,
        .whitespace_errors = st.whitespace_error,
        .whitespace_fixed = st.applied_after_fixing_ws,
        .written = st.apply and (!st.cached or st.update_index),
    };
}

/// Write what applies, the index with it where it takes it. The paths left
/// with conflicts, sorted.
fn writeAll(st: *State, list: []const *Entry) Error![][]const u8 {
    if (!st.apply) return &.{};
    try verifyConversions(st, list);
    var conflicted: std.ArrayList([]const u8) = .empty;
    try writeOutResults(st, list, &conflicted);
    order.bytes([]const u8, conflicted.items);
    if (conflicted.items.len != 0 and !st.cached and st.index != null) {
        _ = try rerere.afterStop(st.gpa, st.io, st.repo, .{ .arena = st.a, .grants = st.options.grants });
    }
    return conflicted.items;
}

/// Parse `text` as `options` says, the line of a malformed patch left in
/// the caller's diagnostic.
/// The files of a patch as `apply` takes them under `options`: read under
/// its directory, strip count and reversal, and kept by its limits.
pub const Kept = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: std.heap.ArenaAllocator.State,
    patch: patchparse.Patch,
    /// The files the limits kept, reversed under `reverse`.
    files: []const FilePatch,

    pub fn deinit(k: *Kept) void {
        k.patch.deinit();
        var arena = k.arena.promote(k.gpa);
        arena.deinit();
        k.* = undefined;
    }
};

/// Read `text` as `apply` would under `options`, applying nothing: the
/// files `git apply --build-fake-ancestor` takes, which `git am`'s
/// three-way fallback builds its base from, `index` lines read for
/// `object_format`'s names.
pub fn keptFiles(gpa: Allocator, object_format: hash.Kind, text: []const u8, options: Options) Self.Error!Kept {
    if (text.len >= max_patch_size) return error.PatchTooLarge;
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_instance.deinit();
    const a = arena_instance.allocator();
    var parsed = try parsePatches(gpa, a, object_format, text, options);
    errdefer parsed.deinit();
    var files: std.ArrayList(FilePatch) = .empty;
    for (parsed.files) |file| {
        var p = file;
        if (options.reverse) reversePatch(&p);
        if (!try usePatch(a, options.limits, &p)) continue;
        try files.append(a, p);
    }
    return .{ .gpa = gpa, .arena = arena_instance.state, .patch = parsed, .files = files.items };
}

fn parsePatches(gpa: Allocator, a: Allocator, object_format: hash.Kind, text: []const u8, options: Options) Error!patchparse.Patch {
    var parse_diag: patchparse.Diagnostic = .{};
    return patchparse.parse(gpa, text, .{
        .object_format = object_format,
        .strip = options.strip,
        .root = if (options.directory.len == 0) "" else try std.mem.concat(a, u8, &.{ std.mem.trimEnd(u8, options.directory, "/"), "/" }),
        .recount = options.recount,
        .inaccurate_eof = options.inaccurate_eof,
        .reverse = options.reverse,
        .diagnostics = &parse_diag,
    }) catch |err| {
        if (options.diagnostics) |d| d.line = parse_diag.line;
        return err;
    };
}

/// The index a check or an update reads: the caller's, or the
/// repository's, opened here. A patch names files, so a sparse directory's
/// have their entries, as git's apply expands the index to find them.
fn useIndex(st: *State) Error!void {
    if (st.options.index) |ix| {
        st.index = ix;
    } else if (st.update_index) {
        st.locked_index = try st.repo.lockIndex(st.io);
        st.index = &st.locked_index.?.index;
    } else {
        st.owned_index = try st.repo.openIndex(st.io);
        st.index = &st.owned_index.?;
    }
    const index = st.index.?;
    try sparse_index.expand(index.gpa, st.io, index, st.repo.objectDatabase(), null);
    // What was read before, for the whitespace rules, was read with no index,
    // as git has none yet while it parses the patch.
    if (st.rules.attrs) |attrs| attrs.leave();
    st.rules = st.rules.over(index, st.repo.objectDatabase());
}

/// Check every patch against what it applies to. Whether any failed;
/// nothing is checked when whitespace has refused the lot.
fn checkAll(st: *State, list: []const *Entry) Error!bool {
    if (!st.options.check and !st.apply and st.ws_action == .die) return false;
    if (!st.apply and !st.options.check) return false;
    try prepareSymlinkChanges(st, list);
    try prepareFnTable(st, list);
    var any_failed = false;
    for (list) |entry| {
        if (!try checkPatch(st, entry)) any_failed = true;
    }
    if (any_failed and !st.options.reject) return true;
    if (try refuseWithoutRoom(st, list)) any_failed = true;
    return any_failed;
}

/// Refuse each file that applies and has no room in the index or the working
/// tree, before anything is written. Whether any was. A refused rename
/// leaves its old file where it is, so the rest are asked again.
fn refuseWithoutRoom(st: *State, list: []const *Entry) Error!bool {
    var refused = false;
    var again = true;
    while (again) {
        again = false;
        const room: Room = try .of(st.a, list);
        for (list) |entry| {
            if (entry.rejected) continue;
            const on_disk = if (st.cached) null else try room.refusal(st, entry);
            const reason = on_disk orelse try room.refusalInIndex(st, entry) orelse continue;
            entry.rejected = true;
            _ = try st.fail(entry, reason);
            again = true;
            refused = true;
        }
    }
    return refused;
}

/// What the files that apply do to the paths of the index and the working
/// tree: the old files out of the way before anything is written, and the
/// directories the writes need.
const Room = struct {
    leaving: std.StringHashMapUnmanaged(void) = .empty,
    directories: std.StringHashMapUnmanaged(void) = .empty,

    fn of(a: Allocator, list: []const *Entry) Allocator.Error!Room {
        var room: Room = .{};
        for (list) |entry| {
            if (entry.rejected) continue;
            if (takesOldAway(&entry.p)) try room.leaving.put(a, entry.p.old_name.?, {});
            if (entry.p.is_delete == .yes) continue;
            const name = entry.p.new_name.?;
            var at: usize = 0;
            while (std.mem.findScalarPos(u8, name, at, '/')) |slash| : (at = slash + 1) {
                try room.directories.put(a, name[0..slash], {});
            }
        }
        return room;
    }

    /// Why the index has no room for the file `entry` puts there, or `null`:
    /// one name cannot be a file and a directory of it. git's
    /// `add_index_entry` refuses the second of them, with files written by
    /// then.
    fn refusalInIndex(room: *const Room, st: *State, entry: *const Entry) Allocator.Error!?Reason {
        const p = &entry.p;
        if (p.is_delete == .yes) return null;
        // As `createFile` adds an entry, and `setAside` takes one out.
        const intent = st.options.intent_to_add;
        if (!st.check_index and !(intent and p.is_new == .yes)) return null;
        const index = st.index orelse return null;
        const name = p.new_name.?;
        if (room.directories.contains(name)) return .already_in_index;
        var at: usize = 0;
        while (std.mem.findScalarPos(u8, name, at, '/')) |slash| : (at = slash + 1) {
            const above = name[0..slash];
            if (index.find(above) != null and (intent or !room.leaving.contains(above))) return .already_in_index;
        }
        const under: []const u8 = try st.a.print("{s}/", .{name});
        const items = index.items();
        const from = std.sort.lowerBound(index_mod.Entry, items, under, pathOrder);
        for (items[from..]) |held| {
            if (!std.mem.startsWith(u8, held.path, under)) break;
            if (held.stage == 0 and (intent or !room.leaving.contains(held.path))) return .already_in_index;
        }
        return null;
    }

    fn pathOrder(path: []const u8, held: index_mod.Entry) std.math.Order {
        return std.mem.order(u8, path, held.path);
    }

    /// Why the file `entry` writes has no room, or `null`: something the
    /// patch does not take away stands where the file goes, or where a
    /// directory above it goes.
    fn refusal(room: *const Room, st: *State, entry: *const Entry) Error!?Reason {
        const p = &entry.p;
        if (p.is_delete == .yes) return null;
        const wt = st.workTree().?;
        const name = p.new_name.?;
        const is_link = patchparse.isGitlink(p.new_mode);
        if (!is_link and room.directories.contains(name)) return .already_in_worktree;
        var at: usize = 0;
        while (std.mem.findScalarPos(u8, name, at, '/')) |slash| : (at = slash + 1) {
            const above = name[0..slash];
            if (room.leaving.contains(above)) return null;
            const found = try fs.statAt(st.io, wt, above) orelse return null;
            switch (found.kind) {
                .directory => {},
                .sym_link => return .beyond_symlink,
                else => return .already_in_worktree,
            }
        }
        const found = try fs.statAt(st.io, wt, name) orelse return null;
        if (found.kind == .directory) {
            if (is_link or try room.emptied(st, name, true)) return null;
            return .already_in_worktree;
        }
        // What a change replaces was checked as its preimage, and what a
        // three-way merge does as its side of the merge.
        const creates = p.is_new == .yes or p.is_rename or p.is_copy;
        if (!creates or entry.direct_to_threeway or room.leaving.contains(name)) return null;
        return .already_in_worktree;
    }

    /// Whether the directory at `path` is empty once the old files are
    /// taken away, each with the directories it leaves empty. One below the
    /// `top` with no file in it stays, and so does what holds it.
    fn emptied(room: *const Room, st: *State, path: []const u8, top: bool) Error!bool {
        var dir = try st.workTree().?.openDir(st.io, path, .{ .iterate = true });
        defer dir.close(st.io);
        var any = false;
        var names: fs.Names = .init(dir, st.rules.precompose_unicode);
        while (try names.next(st.io)) |item| {
            any = true;
            const under = try st.a.print("{s}/{s}", .{ path, item.name });
            const goes = if (item.kind == .directory) try room.emptied(st, under, false) else room.leaving.contains(under);
            if (!goes) return false;
        }
        return any or top;
    }
};

/// How whitespace errors are met, and after how many reports the rest go
/// unsaid: `apply.whitespace` or the caller's, else a warning when writing.
fn wsPolicy(option: ?Whitespace, writes: bool) struct { action: WsAction, squelch: usize } {
    const w = option orelse return .{ .action = if (writes) .warn else .nowarn, .squelch = 5 };
    return switch (w) {
        .nowarn => .{ .action = .nowarn, .squelch = 5 },
        .warn => .{ .action = .warn, .squelch = 5 },
        .fix => .{ .action = .correct, .squelch = 5 },
        .@"error" => .{ .action = .die, .squelch = 5 },
        .error_all => .{ .action = .die, .squelch = 0 },
    };
}

/// The files the limits keep into `list`, reversed and in reverse order
/// under `-R`. How many the limits left out.
fn keepEntries(st: *State, parsed: []const patchparse.FilePatch, configured_ws: whitespace.Rule, list: *std.ArrayList(*Entry)) Error!usize {
    const a = st.a;
    var skipped: usize = 0;
    for (parsed) |file| {
        var entry = try a.create(Entry);
        entry.* = .{ .p = file };
        if (st.options.reverse) reversePatch(&entry.p);
        if (!try usePatch(a, st.options.limits, &entry.p)) {
            skipped += 1;
            continue;
        }
        // A patch names its file on at least one side.
        entry.ws_rule = try wsRuleFor(st, entry.p.new_name orelse entry.p.old_name.?, configured_ws);
        entry.frag_rejected = try a.alloc(bool, entry.p.fragments.len);
        @memset(entry.frag_rejected, false);
        if (st.options.reverse) try list.insert(a, 0, entry) else try list.append(a, entry);
    }
    return skipped;
}

/// What became of each file, for the outcome: its names are copied by
/// `ownNames`.
fn resultFiles(a: Allocator, list: []const *Entry) Allocator.Error![]File {
    var files: std.ArrayList(File) = .empty;
    for (list) |entry| {
        var rejected_hunks: std.ArrayList(usize) = .empty;
        for (entry.frag_rejected, 0..) |r, i| if (r) try rejected_hunks.append(a, i + 1);
        const status: File.Status = if (entry.rejected)
            .rejected
        else if (entry.conflicted_threeway)
            .conflicted
        else if (rejected_hunks.items.len != 0)
            .partly_rejected
        else if (entry.merged_threeway)
            .merged
        else
            .applied;
        // Names in the outcome must outlive the parsed patch.
        try files.append(a, .{
            .old_path = if (entry.p.old_name) |p| try a.dupe(u8, p) else null,
            .new_path = if (entry.p.new_name) |p| try a.dupe(u8, p) else null,
            .status = status,
            .rejected_hunks = rejected_hunks.items,
        });
    }
    return files.items;
}

/// Copy the names the notes and the conflicts hold out of the parsed
/// patch, which goes before the outcome does.
fn ownNames(st: *State, conflicted: [][]const u8) Allocator.Error!void {
    const a = st.a;
    for (st.notes.items) |*n| switch (n.*) {
        .offset => |*x| x.path = try a.dupe(u8, x.path),
        .context_reduced => |*x| x.path = try a.dupe(u8, x.path),
        .whitespace => |*x| x.text = try a.dupe(u8, x.text),
        .mode_differs => |*x| x.path = try a.dupe(u8, x.path),
        .becomes_empty => |*x| x.path = try a.dupe(u8, x.path),
    };
    for (conflicted) |*c| c.* = try a.dupe(u8, c.*);
}

fn reversePatch(p: *FilePatch) void {
    std.mem.swap(?[]const u8, &p.new_name, &p.old_name);
    if (p.new_mode != 0 or p.is_delete == .yes) std.mem.swap(Mode, &p.new_mode, &p.old_mode);
    std.mem.swap(patchparse.Tri, &p.is_new, &p.is_delete);
    std.mem.swap(usize, &p.lines_added, &p.lines_deleted);
    std.mem.swap([]const u8, &p.old_oid_prefix, &p.new_oid_prefix);
    for (p.fragments) |*f| {
        std.mem.swap(usize, &f.new_pos, &f.old_pos);
        std.mem.swap(usize, &f.new_lines, &f.old_lines);
    }
}

fn usePatch(gpa: Allocator, limits: []const Limit, p: *const FilePatch) Allocator.Error!bool {
    const pathname = p.new_name orelse p.old_name.?;
    var has_include = false;
    for (limits) |limit| {
        if (limit.include) has_include = true;
    }
    for (limits) |limit| {
        if (try glob_mod.matches(gpa, limit.pattern, pathname, .{ .pathname = false })) return limit.include;
    }
    return !has_include;
}

fn wsRuleFor(st: *State, path: []const u8, configured: whitespace.Rule) Error!whitespace.Rule {
    const rule: diff.WhitespaceRule = .{ .attrs = st.rules.attrs, .work_dir = if (st.workTree()) |wt| .of(wt) else null, .configured = configured };
    return rule.of(st.a, st.io, path);
}

fn linelen(buf: []const u8) usize {
    if (std.mem.findScalar(u8, buf, '\n')) |i| return i + 1;
    return buf.len;
}

/// The whitespace checks `parse_fragment` makes, with the patch lines
/// they are on.
fn checkPatchWhitespace(st: *State, entry: *Entry) Error!void {
    var rule = entry.ws_rule;
    if (rule & whitespace.incomplete_line != 0) {
        const p = &entry.p;
        const mode = if (st.options.reverse) p.old_mode else if (p.new_mode != 0) p.new_mode else p.old_mode;
        if (mode != 0 and patchparse.isSymlink(mode)) rule &= ~whitespace.incomplete_line;
    }
    entry.ws_rule = rule;
    for (entry.p.fragments) |frag| {
        var lines: hunks.HunkLines = .init(frag.text[linelen(frag.text)..], .git);
        while (true) {
            const linenr = frag.line + 1 + lines.read;
            const line = lines.next() orelse break;
            switch (line.kind) {
                .context => if (!st.options.reverse and st.ws_action == .correct) {
                    // an empty context line has lost its space, and is checked as the line it stands for
                    const text = if (lines.bare) "\n" else line.text;
                    try recordWs(st, whitespace.check(text, rule), text, linenr);
                },
                .removed => if (st.options.reverse and st.ws_action != .nowarn) {
                    try recordWs(st, whitespace.check(line.text, rule), line.text, linenr);
                },
                .added => if (!st.options.reverse and st.ws_action != .nowarn) {
                    try recordWs(st, whitespace.check(line.text, rule), line.text, linenr);
                },
            }
        }
    }
}

fn recordWs(st: *State, result: whitespace.Rule, text: []const u8, linenr: usize) Allocator.Error!void {
    if (result == 0) return;
    st.whitespace_error += 1;
    if (st.squelch != 0 and st.squelch < st.whitespace_error) return;
    const shown = std.mem.trimEnd(u8, text, "\n");
    try st.note(.{ .whitespace = .{ .line = linenr, .kinds = result, .text = shown } });
}

//=========================================================================
// Matching and placing a hunk
//=========================================================================

/// Compare two lines regardless of the amount of whitespace in them, but
/// not of its presence.
fn fuzzyMatchLines(s1_in: []const u8, s2_in: []const u8) bool {
    var e1 = s1_in.len;
    var e2 = s2_in.len;
    while (e1 > 0 and (s1_in[e1 - 1] == '\r' or s1_in[e1 - 1] == '\n')) e1 -= 1;
    while (e2 > 0 and (s2_in[e2 - 1] == '\r' or s2_in[e2 - 1] == '\n')) e2 -= 1;
    const s1 = s1_in[0..e1];
    const s2 = s2_in[0..e2];
    var i: usize = 0;
    var j: usize = 0;
    while (i < s1.len and j < s2.len) {
        if (ctype.isSpace(s1[i])) {
            if (!ctype.isSpace(s2[j])) return false;
            while (i < s1.len and ctype.isSpace(s1[i])) i += 1;
            while (j < s2.len and ctype.isSpace(s2[j])) j += 1;
        } else {
            if (s1[i] != s2[j]) return false;
            i += 1;
            j += 1;
        }
    }
    return i == s1.len and j == s2.len;
}

/// Replace the preimage with `fixed`, and the context lines of the
/// postimage with the matching lines of it.
fn updatePrePostImages(gpa: Allocator, preimage: *Image, postimage: *Image, fixed: []const u8) Allocator.Error!void {
    var fixed_pre: Image = .{};
    errdefer fixed_pre.deinit(gpa);
    try fixed_pre.prepare(gpa, fixed, true);
    for (fixed_pre.lines.items, 0..) |*l, i| {
        if (i < preimage.lines.items.len) l.flag = preimage.lines.items[i].flag;
    }
    preimage.deinit(gpa);
    preimage.* = fixed_pre;

    var insert_pos: usize = 0;
    var ctx: usize = 0;
    var reduced: usize = 0;
    var fixed_at: usize = 0;
    var i: usize = 0;
    while (i < postimage.lines.items.len) : (i += 1) {
        const pl = &postimage.lines.items[i];
        if (pl.flag & line_common == 0) {
            insert_pos += pl.len;
            continue;
        }
        while (ctx < preimage.lines.items.len and preimage.lines.items[ctx].flag & line_common == 0) {
            fixed_at += preimage.lines.items[ctx].len;
            ctx += 1;
        }
        if (preimage.lines.items.len <= ctx) {
            reduced += 1;
            continue;
        }
        const l_len = preimage.lines.items[ctx].len;
        try postimage.buf.replaceRange(gpa, insert_pos, pl.len, preimage.buf.items[fixed_at .. fixed_at + l_len]);
        insert_pos += l_len;
        fixed_at += l_len;
        pl.len = l_len;
        ctx += 1;
    }
    postimage.lines.shrinkRetainingCapacity(postimage.lines.items.len - reduced);
}

fn lineByLineFuzzyMatch(gpa: Allocator, img: *const Image, preimage: *Image, postimage: *Image, current: usize, current_lno: usize, preimage_limit: usize) Allocator.Error!bool {
    var imgoff: usize = 0;
    var preoff: usize = 0;
    var i: usize = 0;
    while (i < preimage_limit) : (i += 1) {
        const prelen = preimage.lines.items[i].len;
        const imglen = img.lines.items[current_lno + i].len;
        if (!fuzzyMatchLines(img.buf.items[current + imgoff ..][0..imglen], preimage.buf.items[preoff..][0..prelen])) return false;
        imgoff += imglen;
        preoff += prelen;
    }
    const preimage_eof = preoff;
    while (i < preimage.lines.items.len) : (i += 1) preoff += preimage.lines.items[i].len;
    for (preimage.buf.items[preimage_eof..preoff]) |c| if (!ctype.isSpace(c)) return false;
    var fixed: std.ArrayList(u8) = .empty;
    defer fixed.deinit(gpa);
    try fixed.appendSlice(gpa, img.buf.items[current .. current + imgoff]);
    try fixed.appendSlice(gpa, preimage.buf.items[preimage_eof..preoff]);
    try updatePrePostImages(gpa, preimage, postimage, fixed.items);
    return true;
}

fn matchFragment(
    st: *State,
    img: *const Image,
    preimage: *Image,
    postimage: *Image,
    current: usize,
    current_lno: usize,
    ws_rule: whitespace.Rule,
    match_beginning: bool,
    match_end: bool,
) Allocator.Error!bool {
    const gpa = st.gpa;
    // `findPos` tries the lines from the first to one past the last.
    aegis.assert.invariant(current_lno <= img.lines.items.len, "current_lno <= img.lines.items.len");
    var preimage_limit: usize = undefined;
    if (preimage.lines.items.len + current_lno <= img.lines.items.len) {
        preimage_limit = preimage.lines.items.len;
        if (match_end and preimage.lines.items.len + current_lno != img.lines.items.len) return false;
    } else if (st.ws_action == .correct and ws_rule & whitespace.blank_at_eof != 0) {
        preimage_limit = img.lines.items.len - current_lno;
    } else return false;

    if (match_beginning and current_lno != 0) return false;

    var i: usize = 0;
    while (i < preimage_limit) : (i += 1) {
        const il = img.lines.items[current_lno + i];
        if (il.flag & line_patched != 0 or preimage.lines.items[i].hash != il.hash) return false;
    }

    if (preimage_limit == preimage.lines.items.len) {
        const fits = if (match_end) current + preimage.buf.items.len == img.buf.items.len else current + preimage.buf.items.len <= img.buf.items.len;
        if (fits and std.mem.eql(u8, img.buf.items[current .. current + preimage.buf.items.len], preimage.buf.items)) return true;
    } else {
        var end: usize = 0;
        i = 0;
        while (i < preimage_limit) : (i += 1) end += preimage.lines.items[i].len;
        var all_space = true;
        for (preimage.buf.items[0..end]) |c| {
            if (!ctype.isSpace(c)) {
                all_space = false;
                break;
            }
        }
        if (all_space) return false;
    }

    if (st.ws_ignore_change) return lineByLineFuzzyMatch(gpa, img, preimage, postimage, current, current_lno, preimage_limit);
    if (st.ws_action != .correct) return false;

    var fixed: std.Io.Writer.Allocating = .init(gpa);
    defer fixed.deinit();
    var orig: usize = 0;
    var target: usize = current;
    i = 0;
    while (i < preimage_limit) : (i += 1) {
        const oldlen = preimage.lines.items[i].len;
        const tgtlen = img.lines.items[current_lno + i].len;
        const fixstart = fixed.written().len;
        _ = whitespace.fixCopy(&fixed.writer, preimage.buf.items[orig .. orig + oldlen], ws_rule) catch return error.OutOfMemory;
        var tgtfix: std.Io.Writer.Allocating = .init(gpa);
        defer tgtfix.deinit();
        _ = whitespace.fixCopy(&tgtfix.writer, img.buf.items[target .. target + tgtlen], ws_rule) catch return error.OutOfMemory;
        if (!std.mem.eql(u8, tgtfix.written(), fixed.written()[fixstart..])) return false;
        orig += oldlen;
        target += tgtlen;
    }
    while (i < preimage.lines.items.len) : (i += 1) {
        const fixstart = fixed.written().len;
        const oldlen = preimage.lines.items[i].len;
        _ = whitespace.fixCopy(&fixed.writer, preimage.buf.items[orig .. orig + oldlen], ws_rule) catch return error.OutOfMemory;
        for (fixed.written()[fixstart..]) |c| if (!ctype.isSpace(c)) return false;
        orig += oldlen;
    }
    try updatePrePostImages(gpa, preimage, postimage, fixed.written());
    return true;
}

fn findPos(
    st: *State,
    img: *const Image,
    preimage: *Image,
    postimage: *Image,
    line_in: isize,
    ws_rule: whitespace.Rule,
    match_beginning_in: bool,
    match_end: bool,
) Allocator.Error!?usize {
    var match_beginning = match_beginning_in;
    const img_lines = img.lines.items.len;
    if (st.options.allow_overlap and match_beginning and match_end and img_lines != preimage.lines.items.len) match_beginning = false;
    // A line before the first, from the header or from the end, compares
    // as a huge unsigned one in git, and is held to the end as one past it.
    const start: usize = if (match_beginning)
        0
    else if (match_end)
        (if (preimage.lines.items.len <= img_lines) img_lines - preimage.lines.items.len else img_lines)
    else
        @min(std.math.cast(usize, line_in) orelse img_lines, img_lines);

    var current: usize = 0;
    for (img.lines.items[0..start]) |l| current += l.len;

    var backwards = current;
    var backwards_lno = start;
    var forwards = current;
    var forwards_lno = start;
    var current_lno = start;
    var i: usize = 0;
    while (true) : (i += 1) {
        if (try matchFragment(st, img, preimage, postimage, current, current_lno, ws_rule, match_beginning, match_end)) return current_lno;
        while (true) {
            if (backwards_lno == 0 and forwards_lno == img_lines) return null;
            if (i & 1 != 0) {
                if (backwards_lno == 0) {
                    i += 1;
                    continue;
                }
                backwards_lno -= 1;
                backwards -= img.lines.items[backwards_lno].len;
                current = backwards;
                current_lno = backwards_lno;
            } else {
                if (forwards_lno == img_lines) {
                    i += 1;
                    continue;
                }
                forwards += img.lines.items[forwards_lno].len;
                forwards_lno += 1;
                current = forwards;
                current_lno = forwards_lno;
            }
            break;
        }
    }
}

fn updateImage(st: *State, img: *Image, applied_pos: usize, preimage: *const Image, postimage: *const Image) Allocator.Error!void {
    const gpa = st.gpa;
    aegis.assert.invariant(applied_pos <= img.lines.items.len, "applied_pos <= img.lines.items.len");
    // The lines replaced and the lines put in their place are each whole.
    aegis.assert.invariant(preimage.tableLen() == preimage.buf.items.len, "the preimage's lines are its whole buffer");
    aegis.assert.invariant(postimage.tableLen() == postimage.buf.items.len, "the postimage's lines are its whole buffer");
    var preimage_limit = preimage.lines.items.len;
    if (preimage_limit > img.lines.items.len - applied_pos) preimage_limit = img.lines.items.len - applied_pos;
    var applied_at: usize = 0;
    for (img.lines.items[0..applied_pos]) |l| applied_at += l.len;
    var remove_count: usize = 0;
    for (img.lines.items[applied_pos .. applied_pos + preimage_limit]) |l| remove_count += l.len;
    aegis.assert.invariant(applied_at + remove_count <= img.buf.items.len, "the lines replaced are inside the image");
    try img.buf.replaceRange(gpa, applied_at, remove_count, postimage.buf.items);
    try img.lines.replaceRange(gpa, applied_pos, preimage_limit, postimage.lines.items);
    if (!st.options.allow_overlap) {
        for (img.lines.items[applied_pos .. applied_pos + postimage.lines.items.len]) |*l| l.flag |= line_patched;
    }
}

/// What reading a hunk into its images found.
const HunkRead = struct {
    /// Blank lines the hunk adds at the end of the file, and the hunk's
    /// line of the first.
    blanks: usize,
    first_blank_line: usize,
    /// The context lines both images begin with and end with, which are the
    /// lines there are to trim. A hunk's own count, `Fragment.leading` and
    /// `trailing`, takes in a line no image holds: an empty one a `\ No
    /// newline` marker follows.
    leading: usize,
    trailing: usize,
};

/// Read a hunk into the lines it expects, `pre`, and the lines it leaves,
/// `post`.
fn hunkImages(st: *State, frag: patchparse.Fragment, inaccurate_eof: bool, ws_rule: whitespace.Rule, pre: *Image, post: *Image) Error!HunkRead {
    const gpa = st.gpa;
    var leading: usize = 0;
    var trailing: usize = 0;
    var changes = false;
    var new_blank_lines_at_end: usize = 0;
    var found_new_blank_lines_at_end: usize = 0;
    var lines: hunks.HunkLines = .init(frag.text[linelen(frag.text)..], .git);
    while (true) {
        // the patch line this one is on, the header's being the hunk's first
        const hunk_linenr = frag.line + 1 + lines.read;
        const line = lines.next() orelse break;
        const kind: hunks.Line.Kind = if (!st.options.reverse) line.kind else switch (line.kind) {
            .context => .context,
            .removed => .added,
            .added => .removed,
        };
        const data = line.text;
        var added_blank_line = false;
        var is_blank_context = false;
        if (kind != .context) {
            changes = true;
            trailing = 0;
        } else if (!lines.bare or !line.no_newline) {
            if (changes) trailing += 1 else leading += 1;
        }
        switch (kind) {
            .context => {
                if (lines.bare) {
                    // an empty context line: git leaves out one with no newline at all
                    if (!line.no_newline) {
                        try pre.buf.append(gpa, '\n');
                        try post.buf.append(gpa, '\n');
                        try pre.addLine(gpa, "\n", line_common);
                        try post.addLine(gpa, "\n", line_common);
                        is_blank_context = true;
                    }
                } else {
                    if (data.len > 0 and ws_rule & whitespace.blank_at_eof != 0 and whitespace.blankLine(data)) is_blank_context = true;
                    try pre.buf.appendSlice(gpa, data);
                    try pre.addLine(gpa, data, line_common);
                    try post.buf.appendSlice(gpa, data);
                    try post.addLine(gpa, data, line_common);
                }
            },
            .removed => {
                try pre.buf.appendSlice(gpa, data);
                try pre.addLine(gpa, data, 0);
            },
            .added => if (!st.options.no_add) {
                const start = post.buf.items.len;
                if (st.whitespace_error == 0 or st.ws_action != .correct) {
                    try post.buf.appendSlice(gpa, data);
                } else {
                    var w: std.Io.Writer.Allocating = .fromArrayList(gpa, &post.buf);
                    const changed = whitespace.fixCopy(&w.writer, data, ws_rule);
                    post.buf = w.toArrayList();
                    if (changed catch return error.OutOfMemory) st.applied_after_fixing_ws += 1;
                }
                try post.addLine(gpa, post.buf.items[start..], 0);
                if (ws_rule & whitespace.blank_at_eof != 0 and whitespace.blankLine(data)) added_blank_line = true;
            },
        }
        if (added_blank_line) {
            if (new_blank_lines_at_end == 0) found_new_blank_lines_at_end = hunk_linenr;
            new_blank_lines_at_end += 1;
        } else if (!is_blank_context) {
            new_blank_lines_at_end = 0;
        }
    }
    if (inaccurate_eof and pre.buf.items.len > 0 and pre.buf.items[pre.buf.items.len - 1] == '\n' and
        post.buf.items.len > 0 and post.buf.items[post.buf.items.len - 1] == '\n')
    {
        _ = pre.buf.pop();
        _ = post.buf.pop();
        pre.lines.items[pre.lines.items.len - 1].len -= 1;
        post.lines.items[post.lines.items.len - 1].len -= 1;
    }
    // Each line's bytes are in the image's buffer, and nothing else is:
    // `updateImage` splices by these lengths.
    aegis.assert.invariant(pre.tableLen() == pre.buf.items.len, "the preimage's lines are its whole buffer");
    aegis.assert.invariant(post.tableLen() == post.buf.items.len, "the postimage's lines are its whole buffer");
    return .{ .blanks = new_blank_lines_at_end, .first_blank_line = found_new_blank_lines_at_end, .leading = leading, .trailing = trailing };
}

/// Place one hunk in `img`. Returns whether it applied.
fn applyOneFragment(st: *State, img: *Image, frag: patchparse.Fragment, inaccurate_eof: bool, ws_rule: whitespace.Rule, nth: usize, path: []const u8) Error!bool {
    const gpa = st.gpa;
    var preimage: Image = .{};
    defer preimage.deinit(gpa);
    var postimage: Image = .{};
    defer postimage.deinit(gpa);
    const read = try hunkImages(st, frag, inaccurate_eof, ws_rule, &preimage, &postimage);
    var new_blank_lines_at_end = read.blanks;
    const found_new_blank_lines_at_end = read.first_blank_line;

    var leading = read.leading;
    var trailing = read.trailing;
    var match_beginning = frag.old_pos == 0 or (frag.old_pos == 1 and !st.options.unidiff_zero);
    var match_end = !st.options.unidiff_zero and frag.trailing == 0;
    // git keeps the position in an `int`: a header past one is cut to its
    // low 32 bits there, and here, rather than overflowing.
    var pos: isize = if (frag.new_pos != 0) @as(i32, @bitCast(@as(u32, @truncate(frag.new_pos - 1)))) else 0;

    var applied_pos: ?usize = null;
    while (true) {
        applied_pos = try findPos(st, img, &preimage, &postimage, pos, ws_rule, match_beginning, match_end);
        if (applied_pos != null) break;
        if (leading <= st.p_context and trailing <= st.p_context) break;
        if (match_beginning or match_end) {
            match_beginning = false;
            match_end = false;
            continue;
        }
        if (leading >= trailing) {
            preimage.removeFirstLine();
            postimage.removeFirstLine();
            pos -= 1;
            leading -= 1;
        }
        if (trailing > leading) {
            preimage.removeLastLine();
            postimage.removeLastLine();
            trailing -= 1;
        }
    }
    const at = applied_pos orelse return false;

    if (new_blank_lines_at_end != 0 and preimage.lines.items.len + at >= img.lines.items.len and
        ws_rule & whitespace.blank_at_eof != 0 and st.ws_action != .nowarn)
    {
        try recordWs(st, whitespace.blank_at_eof, "", found_new_blank_lines_at_end);
        if (st.ws_action == .correct) {
            while (new_blank_lines_at_end > 0) : (new_blank_lines_at_end -= 1) postimage.removeLastLine();
        }
        if (st.ws_action == .die) st.apply = false;
    }
    const want: isize = pos;
    if (@as(isize, @intCast(at)) != want) {
        var offset: isize = @as(isize, @intCast(at)) - want;
        if (st.options.reverse) offset = -offset;
        try st.note(.{ .offset = .{ .path = path, .hunk = nth, .at = at + 1, .offset = offset } });
    }
    if (leading != read.leading or trailing != read.trailing) {
        try st.note(.{ .context_reduced = .{ .path = path, .leading = leading, .trailing = trailing, .at = at + 1 } });
    }
    try updateImage(st, img, at, &preimage, &postimage);
    return true;
}

//=========================================================================
// Binary patches
//=========================================================================

fn hashBlob(st: *State, bytes: []const u8) Oid {
    return hash.Hasher.object(st.repo.objectFormat(), "blob", bytes);
}

fn parseFullOid(st: *State, hex: []const u8) ?Oid {
    return Oid.parse(st.repo.objectFormat(), hex) catch null;
}

fn applyBinary(st: *State, img: *Image, entry: *Entry) Error!?Reason {
    const p = &entry.p;
    const old_oid = parseFullOid(st, p.old_oid_prefix);
    const new_oid = parseFullOid(st, p.new_oid_prefix);
    if (old_oid == null or new_oid == null) return .binary_needs_full_index;
    if (p.old_name != null) {
        if (!hashBlob(st, img.buf.items).eql(old_oid.?)) return .binary_preimage_mismatch;
    } else if (img.buf.items.len != 0) return .binary_not_empty;
    if (new_oid.?.isZero()) {
        img.clear();
        return null;
    }
    if (try st.repo.objectDatabase().exists(st.io, new_oid.?)) {
        const found = try st.repo.objectDatabase().read(st.io, new_oid.?);
        defer st.repo.objectDatabase().allocator().free(found.bytes);
        try img.prepare(st.gpa, found.bytes, false);
        return null;
    }
    const bin = p.binary orelse return .binary_missing_data;
    const hunk = if (st.options.reverse) (bin.reverse orelse return .binary_not_reversible) else bin.forward;
    const result = binarypatch.applyHunk(st.gpa, img.buf.items, hunk.method, hunk.data) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .binary_wrong_result,
    };
    defer st.gpa.free(result);
    if (!hashBlob(st, result).eql(new_oid.?)) return .binary_wrong_result;
    try img.prepare(st.gpa, result, false);
    return null;
}

/// Apply every hunk of `entry` to `img`. Returns the reason it failed, or
/// `null`; under `reject` a hunk that does not apply is marked and the
/// rest go on.
fn applyFragments(st: *State, img: *Image, entry: *Entry) Error!?Reason {
    if (entry.p.is_binary) return applyBinary(st, img, entry);
    const name = entry.p.name();
    for (entry.p.fragments, 0..) |frag, i| {
        if (!try applyOneFragment(st, img, frag, entry.p.inaccurate_eof, entry.ws_rule, i + 1, name)) {
            if (!st.options.reject) return .does_not_apply;
            entry.frag_rejected[i] = true;
        }
    }
    return null;
}

fn anyRejected(list: []const *Entry) bool {
    for (list) |entry| if (anyHunkRejected(entry)) return true;
    return false;
}

fn anyHunkRejected(entry: *const Entry) bool {
    for (entry.frag_rejected) |rejected| if (rejected) return true;
    return false;
}

//=========================================================================
// Reading what a patch applies to
//=========================================================================

fn previousPatch(st: *State, entry: *Entry, gone: *bool) ?PathState {
    gone.* = false;
    if (entry.p.is_copy or entry.p.is_rename) return null;
    const old = entry.p.old_name orelse return null;
    const previous = st.fn_table.get(old) orelse return null;
    switch (previous) {
        .to_be_deleted => return null,
        .was_deleted => gone.* = true,
        .patched => {},
    }
    return previous;
}

fn readBlobFor(st: *State, oid: Oid, mode: Mode, out: *std.ArrayList(u8)) Error!void {
    if (patchparse.isGitlink(mode)) {
        var hex: [hash.max_hex_len]u8 = undefined;
        try out.print(st.gpa, "Subproject commit {s}\n", .{oid.hex(&hex)});
        return;
    }
    const found = try st.repo.objectDatabase().read(st.io, oid);
    defer st.repo.objectDatabase().allocator().free(found.bytes);
    try out.appendSlice(st.gpa, found.bytes);
}

/// Read the working tree's copy of `path` as the repository would store
/// it: a symlink's target, or a file through the clean filters, its
/// encoding, `ident` and line endings, the last of which `crlf_in_old`
/// keeps as they are, as git's `read_old_data` does.
fn readOldData(st: *State, raw_path: []const u8, found: fs.Entry, crlf_in_old: bool, out: *std.ArrayList(u8)) Error!void {
    const wt = st.workTree().?;
    // A patch's name reaches the working tree only as a checked path.
    const path = (try worktree.readable(raw_path, st.rules.protect)).bytes;
    switch (found.kind) {
        .sym_link => {
            var buf: [4096]u8 = undefined;
            try out.appendSlice(st.gpa, try input.link(st.io, wt, path, &buf));
        },
        .file => {
            const bytes = try input.file(st.io, wt, path, st.gpa, .worktree_file);
            defer st.gpa.free(bytes);
            if (st.rules.attrs == null) {
                try out.appendSlice(st.gpa, bytes);
                return;
            }
            var scratch: std.heap.ArenaAllocator = .init(st.gpa);
            defer scratch.deinit();
            const attrs = st.rules.attrs.?;
            try attrs.enter(st.io, st.rules.from(wt), path);
            const applied = try attrs.lookup(scratch.allocator(), path, .file);
            const converted = try st.conv.toGit(scratch.allocator(), .{ .path = path, .bytes = bytes, .applied = applied }, .{ .storing = .hash_only, .keep_crlf = crlf_in_old });
            try out.appendSlice(st.gpa, converted.bytes);
        },
        else => return error.UnsupportedEntry,
    }
}

const Loaded = enum { ok, submodule_without_index, beyond_symlink };

fn loadPatchTarget(st: *State, out: *std.ArrayList(u8), ce: ?index_mod.Entry, found: ?fs.Entry, entry: *Entry, name: ?[]const u8, expected_mode: Mode) Error!Loaded {
    if (st.cached or st.check_index) {
        if (ce) |e| try readBlobFor(st, e.oid, @backingInt(e.mode), out);
    } else if (name) |n| {
        if (patchparse.isGitlink(expected_mode)) {
            if (ce) |e| {
                try readBlobFor(st, e.oid, @backingInt(e.mode), out);
                return .ok;
            }
            return .submodule_without_index;
        }
        // git's `has_symlink_leading_path`: a file past a symlink is not
        // the working tree's to read, nor, for a deletion, to remove.
        if (try hasSymlinkLeadingPath(st, n)) return .beyond_symlink;
        try readOldData(st, n, found orelse return error.FileNotFound, entry.p.crlf_in_old, out);
    }
    return .ok;
}

fn loadPreimage(st: *State, img: *Image, entry: *Entry, found: ?fs.Entry, ce: ?index_mod.Entry) Error!?Reason {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(st.gpa);
    var gone = false;
    const previous = previousPatch(st, entry, &gone);
    if (gone) return .renamed_or_deleted;
    if (previous) |prev| {
        try buf.appendSlice(st.gpa, prev.patched.result.?);
    } else {
        switch (try loadPatchTarget(st, &buf, ce, found, entry, entry.p.old_name, entry.p.old_mode)) {
            .ok => {},
            .submodule_without_index => entry.p.fragments = &.{},
            .beyond_symlink => return .reading_beyond_symlink,
        }
    }
    try img.prepare(st.gpa, buf.items, !entry.p.is_binary);
    return null;
}

fn writeBlob(st: *State, bytes: []const u8) Error!Oid {
    return st.repo.objectDatabase().write(st.io, .blob, bytes);
}

/// git's `three_way_merge`: a side that left the file alone gives way to
/// the other, and `ll_merge` makes the rest, by the `merge` and
/// `conflict-marker-size` attributes of `path`. Whether it conflicts.
fn threeWayMerge(st: *State, img: *Image, path: []const u8, base: Oid, ours: Oid, theirs: Oid) Error!bool {
    const db = st.repo.objectDatabase();
    if (base.eql(ours)) {
        try resolveTo(st, img, theirs);
        return false;
    }
    if (base.eql(theirs) or ours.eql(theirs)) {
        try resolveTo(st, img, ours);
        return false;
    }
    var applied: ?attributes.Attributes = null;
    if (st.rules.attrs) |attrs| if (st.workTree()) |wt| {
        try attrs.enter(st.io, st.rules.from(wt), path);
        applied = try attrs.lookup(st.a, path, .file);
    };
    const drivers: blob_merge.Drivers = try .read(st.a, st.repo.configuration());
    const driver = try drivers.of(applied);
    const resolve: blob_merge.Resolve = if (driver.kind == .union_) .both else st.options.resolve;
    const b = try db.read(st.io, base);
    defer db.allocator().free(b.bytes);
    const o = try db.read(st.io, ours);
    defer db.allocator().free(o.bytes);
    const t = try db.read(st.io, theirs);
    defer db.allocator().free(t.bytes);
    const style = try blob_merge.configuredStyle(st.repo.configuration());
    if (driver.kind == .binary) return keepSide(st, img, resolve, o.bytes, t.bytes);
    var result = blob_merge.blobs(st.gpa, st.io, .{ .ancestor = b.bytes, .ours = o.bytes, .theirs = t.bytes }, .{
        .conflict_style = style,
        .marker_size = driver.marker_size,
        .resolve = resolve,
    }) catch |err| switch (err) {
        error.BinaryBlob => return keepSide(st, img, resolve, o.bytes, t.bytes),
        else => |e| return e,
    };
    defer result.deinit();
    try img.prepare(st.gpa, result.bytes, false);
    return !result.isClean();
}

/// `ll_merge`'s binary driver: ours, or the favoured side, with a conflict
/// unless a side was favoured.
fn keepSide(st: *State, img: *Image, resolve: blob_merge.Resolve, ours: []const u8, theirs: []const u8) Allocator.Error!bool {
    try img.prepare(st.gpa, if (resolve == .theirs) theirs else ours, false);
    return resolve == .markers or resolve == .both;
}

fn resolveTo(st: *State, img: *Image, oid: Oid) Error!void {
    const found = try st.repo.objectDatabase().read(st.io, oid);
    defer st.repo.objectDatabase().allocator().free(found.bytes);
    try img.prepare(st.gpa, found.bytes, false);
}

/// git's `load_current`: our side of a merge with a file the patch creates,
/// the index's, where the working tree's is the same. For the index alone a
/// file that is not there is not brought back, and a bare repository has
/// none to ask.
fn loadCurrent(st: *State, img: *Image, entry: *Entry) Error!bool {
    const name = entry.p.new_name.?;
    const ix = st.index.?;
    const ce = (ix.find(name) orelse return false).*;
    var found: ?fs.Entry = null;
    if (st.workTree()) |wt| {
        if (!st.cached and try hasSymlinkLeadingPath(st, name)) return false;
        found = try fs.statAt(st.io, wt, name);
        if (found == null and !st.cached) found = try checkoutTarget(st, ce);
        if (try worktree.differsFromIndex(st.gpa, st.io, wt, .{ .index = ix, .entry = ce, .db = st.repo.objectDatabase(), .programs = st.conv.options.programs }, st.rules)) return false;
    }
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(st.gpa);
    switch (try loadPatchTarget(st, &buf, ce, found, entry, name, entry.p.new_mode)) {
        .ok => {},
        .submodule_without_index, .beyond_symlink => return false,
    }
    try img.prepare(st.gpa, buf.items, !entry.p.is_binary);
    return true;
}

/// git's `try_threeway`: `true` when the merge was made, conflicts or not.
fn tryThreeway(st: *State, img: *Image, entry: *Entry, found: ?fs.Entry, ce: ?index_mod.Entry) Error!bool {
    const p = &entry.p;
    if (p.is_delete == .yes or patchparse.isGitlink(p.old_mode) or patchparse.isGitlink(p.new_mode) or
        (p.is_new == .yes and !entry.direct_to_threeway) or
        (p.is_rename and p.lines_added == 0 and p.lines_deleted == 0)) return false;

    var pre_oid: Oid = undefined;
    var tmp: Image = .{};
    defer tmp.deinit(st.gpa);
    if (p.is_new == .yes) {
        pre_oid = try writeBlob(st, "");
        try tmp.prepare(st.gpa, "", true);
    } else {
        pre_oid = st.repo.objectDatabase().findPrefix(st.io, p.old_oid_prefix) catch |err| switch (err) {
            error.ObjectNotFound, error.AmbiguousPrefix => return false,
            else => |e| return e,
        };
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(st.gpa);
        readBlobFor(st, pre_oid, p.old_mode, &buf) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        try tmp.prepare(st.gpa, buf.items, true);
    }
    // the postimage the patch was made to give
    const saved_reject = st.options.reject;
    st.options.reject = false;
    const reason = try applyFragments(st, &tmp, entry);
    st.options.reject = saved_reject;
    if (reason != null) return false;
    const post_oid = try writeBlob(st, tmp.buf.items);

    var ours: Image = .{};
    defer ours.deinit(st.gpa);
    if (p.is_new == .yes) {
        if (!try loadCurrent(st, &ours, entry)) return false;
    } else {
        if (try loadPreimage(st, &ours, entry, found, ce) != null) return false;
    }
    const our_oid = try writeBlob(st, ours.buf.items);
    const conflicted = try threeWayMerge(st, img, p.new_name.?, pre_oid, our_oid, post_oid);
    if (conflicted) {
        entry.conflicted_threeway = true;
        entry.threeway_stage = .{ if (p.is_new == .yes) null else pre_oid, our_oid, post_oid };
    } else {
        entry.merged_threeway = true;
    }
    return true;
}

fn applyData(st: *State, entry: *Entry, found: ?fs.Entry, ce: ?index_mod.Entry) Error!?Reason {
    var img: Image = .{};
    defer img.deinit(st.gpa);
    if (try loadPreimage(st, &img, entry, found, ce)) |reason| return reason;
    var merged = false;
    if (st.options.three_way) {
        var merged_img: Image = .{};
        defer merged_img.deinit(st.gpa);
        if (try tryThreeway(st, &merged_img, entry, found, ce)) {
            merged = true;
            std.mem.swap(Image, &img, &merged_img);
        }
    }
    if (!merged) {
        if (entry.direct_to_threeway) return .does_not_apply;
        if (try applyFragments(st, &img, entry)) |reason| return reason;
    }
    entry.result = try st.a.dupe(u8, img.buf.items);
    try addToFnTable(st, entry);
    if (entry.p.is_delete == .yes) {
        if (entry.result.?.len != 0) return .removal_leaves_contents;
        // A deletion goes in whole or not at all: a hunk with no place says
        // the file is not the one it deletes, empty or not.
        if (anyHunkRejected(entry)) return .does_not_apply;
    }
    if (entry.p.is_delete != .yes and entry.result.?.len == 0 and entry.p.fragments.len != 0 and
        entry.p.lines_added == 0 and entry.p.is_new != .yes)
    {
        try st.note(.{ .becomes_empty = .{ .path = entry.p.new_name orelse entry.p.name() } });
    }
    return null;
}

fn addToFnTable(st: *State, entry: *Entry) Allocator.Error!void {
    if (entry.p.new_name) |n| try st.fn_table.put(st.a, n, .{ .patched = entry });
    if (entry.p.new_name == null or entry.p.is_rename) try st.fn_table.put(st.a, entry.p.old_name.?, .was_deleted);
}

fn prepareFnTable(st: *State, list: []const *Entry) Allocator.Error!void {
    for (list) |entry| {
        if (entry.p.new_name == null or entry.p.is_rename) try st.fn_table.put(st.a, entry.p.old_name.?, .to_be_deleted);
    }
}

fn prepareSymlinkChanges(st: *State, list: []const *Entry) Allocator.Error!void {
    for (list) |entry| {
        const p = &entry.p;
        if (p.old_name != null and patchparse.isSymlink(p.old_mode) and (p.is_rename or p.is_delete == .yes)) {
            try st.removed_symlinks.put(st.a, p.old_name.?, {});
        }
        if (p.new_name != null and patchparse.isSymlink(p.new_mode)) try st.kept_symlinks.put(st.a, p.new_name.?, {});
    }
}

fn pathIsBeyondSymlink(st: *State, name: []const u8) Error!bool {
    var len = name.len;
    while (true) {
        while (len > 0) {
            len -= 1;
            if (name[len] == '/') break;
        }
        if (len == 0) return false;
        const dir = name[0..len];
        if (st.kept_symlinks.contains(dir)) return true;
        if (st.removed_symlinks.contains(dir)) continue;
        if (st.check_index) {
            if (st.index.?.find(dir)) |e| {
                if (e.mode == .symlink) return true;
            }
        } else if (st.workTree()) |wt| {
            if (try fs.statAt(st.io, wt, dir)) |found| {
                if (found.kind == .sym_link) return true;
            }
        }
    }
}

fn modeOf(m: object.Mode) Mode {
    return @backingInt(m);
}

/// The mode a file on the disk stands for, as git's `ce_mode_from_stat`
/// decides it.
fn modeFromStat(st: *State, found: fs.Entry, ce: ?index_mod.Entry) Mode {
    switch (found.kind) {
        .sym_link => return patchparse.mode_symlink,
        .directory => return patchparse.mode_gitlink,
        else => {},
    }
    if (!st.rules.symlinks) if (ce) |e| if (e.mode == .symlink) return patchparse.mode_symlink;
    if (!st.rules.file_mode) {
        if (ce) |e| if (e.mode == .file or e.mode == .exec) return modeOf(e.mode);
        return patchparse.mode_file;
    }
    return if (found.executable) patchparse.mode_exec else patchparse.mode_file;
}

fn checkoutTarget(st: *State, ce: index_mod.Entry) Error!?fs.Entry {
    const wt = st.workTree().?;
    const written = try worktree.writeEntry(st.gpa, st.io, wt, .{ .db = st.repo.objectDatabase(), .conv = &st.conv, .path = ce.path, .mode = ce.mode, .oid = ce.oid, .rules = st.rules });
    if (st.index.?.find(ce.path)) |e| st.rules.fillStat(e, written.stat);
    return fs.statAt(st.io, wt, ce.path);
}

const PreimageCheck = struct { reason: ?Reason = null, found: ?fs.Entry = null, ce: ?index_mod.Entry = null };

/// git's `check_preimage`: what the patch changes must be there, of the
/// right type, and, with the index, unchanged from it.
fn checkPreimage(st: *State, entry: *Entry) Error!PreimageCheck {
    var out: PreimageCheck = .{};
    const p = &entry.p;
    const old_name = p.old_name orelse return out;
    var gone = false;
    const previous = previousPatch(st, entry, &gone);
    if (gone) return .{ .reason = .renamed_or_deleted };
    var st_mode: Mode = 0;
    var stat_missing = false;
    if (previous) |prev| {
        st_mode = prev.patched.p.new_mode;
    } else if (!st.cached) {
        out.found = try fs.statAt(st.io, st.workTree().?, old_name);
        stat_missing = out.found == null;
    }
    if (st.check_index and previous == null) {
        const e = st.index.?.find(old_name) orelse {
            if (p.is_new == .unknown) return isNew(p, out);
            return .{ .reason = .not_in_index };
        };
        out.ce = e.*;
        // What stands past a symbolic link is not the index's file, whatever
        // it holds, as git's refresh of the index has it.
        if (!st.cached and try hasSymlinkLeadingPath(st, old_name)) return .{ .reason = .does_not_match_index };
        if (stat_missing) out.found = try checkoutTarget(st, e.*);
        if (!st.cached) {
            if (out.found) |f| {
                if (e.mode == .gitlink) {
                    if (f.kind != .directory) return .{ .reason = .does_not_match_index };
                } else if (try worktree.differsFromIndex(st.gpa, st.io, st.workTree().?, .{ .index = st.index.?, .entry = e.*, .db = st.repo.objectDatabase(), .programs = st.conv.options.programs }, st.rules)) {
                    return .{ .reason = .does_not_match_index };
                }
            }
        }
        if (st.cached) st_mode = modeOf(e.mode);
    } else if (stat_missing) {
        if (p.is_new == .unknown) return isNew(p, out);
        return .{ .reason = .does_not_exist };
    }
    if (!st.cached and previous == null) {
        st_mode = modeFromStat(st, out.found.?, out.ce);
    }
    if (p.is_new == .unknown) p.is_new = .no;
    if (p.old_mode == 0) p.old_mode = st_mode;
    if (patchparse.kind(st_mode) != patchparse.kind(p.old_mode)) return .{ .reason = .wrong_type };
    if (st_mode != p.old_mode) try st.note(.{ .mode_differs = .{ .path = old_name, .has = st_mode, .expected = p.old_mode } });
    if (p.new_mode == 0 and p.is_delete != .yes) p.new_mode = st_mode;
    return out;
}

fn isNew(p: *FilePatch, out: PreimageCheck) PreimageCheck {
    p.is_new = .yes;
    p.is_delete = .no;
    p.old_name = null;
    return out;
}

const CreateCheck = enum { ok, in_index, in_index_as_ita, in_worktree };

fn checkToCreate(st: *State, new_name: []const u8, ok_if_exists: bool) Error!CreateCheck {
    if (st.check_index and (!ok_if_exists or !st.cached)) {
        if (st.index.?.find(new_name)) |e| {
            if (!ok_if_exists and !e.intent_to_add) return .in_index;
            if (!st.cached and e.intent_to_add) return .in_index_as_ita;
        }
    }
    if (st.cached) return .ok;
    if (try fs.statAt(st.io, st.workTree().?, new_name)) |found| {
        if (found.kind == .directory or ok_if_exists) return .ok;
        if (try hasSymlinkLeadingPath(st, new_name)) return .ok;
        return .in_worktree;
    }
    return .ok;
}

/// Whether a three-way merge may put a renamed or a copied file over what
/// is at `name`. The merge is of the old file and never reads what it
/// replaces, so only a file the index holds as it is may go, as git
/// replaces one; a file git does not track, or one with changes of its own,
/// is refused, where git replaces that too.
fn mayReplace(st: *State, name: []const u8, there: CreateCheck) Error!bool {
    if (there != .in_index) return false;
    if (st.cached) return true;
    const entry = st.index.?.find(name).?;
    return !try worktree.differsFromIndex(st.gpa, st.io, st.workTree().?, .{ .index = st.index.?, .entry = entry.*, .db = st.repo.objectDatabase(), .programs = st.conv.options.programs }, st.rules);
}

fn hasSymlinkLeadingPath(st: *State, name: []const u8) Error!bool {
    var at: usize = 0;
    while (std.mem.findScalarPos(u8, name, at, '/')) |slash| {
        if (try fs.statAt(st.io, st.workTree().?, name[0..slash])) |f| {
            if (f.kind == .sym_link) return true;
        }
        at = slash + 1;
    }
    return false;
}

fn checkUnsafePath(p: *const FilePatch, protect: safe_path.Protect) bool {
    var old_name: ?[]const u8 = null;
    var new_name: ?[]const u8 = null;
    if (p.is_delete == .yes) {
        old_name = p.old_name;
    } else if (p.is_new != .yes and !p.is_copy) old_name = p.old_name;
    if (p.is_delete != .yes) new_name = p.new_name;
    // git's `verify_path(name, mode)`: the mode decides whether the name
    // may be `.gitmodules`.
    if (old_name) |n| _ = safe_path.checked(n, .{ .use = .worktree, .protect = protect, .symlink = patchparse.kind(p.old_mode) == patchparse.mode_symlink }) catch return false;
    if (new_name) |n| _ = safe_path.checked(n, .{ .use = .worktree, .protect = protect, .symlink = patchparse.kind(p.new_mode) == patchparse.mode_symlink }) catch return false;
    return true;
}

/// git's `check_patch`. Returns whether the file applies.
fn checkPatch(st: *State, entry: *Entry) Error!bool {
    entry.rejected = true;
    const pre = try checkPreimage(st, entry);
    if (pre.reason) |r| return st.fail(entry, r);
    const p = &entry.p;
    const old_name = p.old_name;
    const new_name = p.new_name;
    var ok_if_exists = false;
    if (new_name) |n| {
        if (st.fn_table.get(n)) |t| switch (t) {
            .was_deleted, .to_be_deleted => ok_if_exists = true,
            .patched => {},
        };
    }
    if (new_name) |n| {
        if (p.is_new == .yes or p.is_rename or p.is_copy) {
            const err = try checkToCreate(st, n, ok_if_exists);
            if (err != .ok and st.options.three_way and (p.is_new == .yes or try mayReplace(st, n, err))) {
                entry.direct_to_threeway = true;
            } else switch (err) {
                .ok => {},
                .in_index => return st.fail(entry, .already_in_index),
                .in_index_as_ita => return st.fail(entry, .does_not_match_index),
                .in_worktree => return st.fail(entry, .already_in_worktree),
            }
            if (p.new_mode == 0) p.new_mode = if (p.is_new == .yes) patchparse.mode_file else p.old_mode;
        }
    }
    if (new_name != null and old_name != null) {
        if (p.new_mode == 0) p.new_mode = p.old_mode;
        if (patchparse.kind(p.old_mode) != patchparse.kind(p.new_mode)) return st.fail(entry, .mode_mismatch);
    }
    if (!checkUnsafePath(p, st.rules.protect)) return st.fail(entry, .invalid_path);
    if (p.is_delete != .yes) {
        if (try pathIsBeyondSymlink(st, p.new_name.?)) return st.fail(entry, .beyond_symlink);
    }
    if (try applyData(st, entry, pre.found, pre.ce)) |reason| return st.fail(entry, reason);
    entry.rejected = false;
    return true;
}

//=========================================================================
// Writing the results
//=========================================================================

fn objectMode(mode: Mode) object.Mode {
    return switch (patchparse.kind(mode)) {
        0o120000 => .symlink,
        0o160000 => .gitlink,
        else => if (mode & 0o100 != 0) .exec else .file,
    };
}

/// An old file the patch takes away, out of the way of what is written and
/// whole until all of it is: what it holds may be nowhere else, so a write
/// that fails puts it back.
const Aside = struct {
    old: safe_path.Checked,
    /// Where it stands meanwhile, or `null` for a submodule's directory,
    /// which goes only when empty and is made again.
    kept: ?[]const u8,
    /// Whether the directories it leaves empty go once it does. Off where
    /// it stands in another directory than its own: they are gone by then.
    prune: bool,
};

/// A file the patch writes where none stood, noted before the write.
const Created = struct {
    path: safe_path.Checked,
    /// The file as it was once written, `null` where the write failed.
    stat: ?fs.Stat = null,
    /// What the write put in the working tree, failed or not.
    progress: worktree.WriteBytesOptions.Progress = .{},
};

/// Move the old file of `entry` out of the way, and its entry out of the
/// index. `written` holds the names the patch writes, as `foldName` has them.
fn setAside(st: *State, entry: *Entry, written: *const std.StringHashMapUnmanaged(void)) Error!void {
    const rmdir_empty = entry.p.is_delete == .yes or entry.p.is_rename;
    // A patch's name reaches the working tree only as a checked path, as
    // the files apply writes are.
    const checked = safe_path.checked(entry.p.old_name.?, .{
        .use = .worktree,
        .protect = st.rules.protect,
        .symlink = patchparse.kind(entry.p.old_mode) == patchparse.mode_symlink,
    }) catch return error.UnsafePath;
    const old = checked.bytes;
    if (st.update_index and !st.options.intent_to_add) {
        _ = st.index.?.remove(old);
    }
    if (st.cached) return;
    const wt = st.workTree().?;
    // Past a symbolic link nothing is the working tree's to remove.
    if (!try worktree.realLeadingPath(st.io, wt, old)) return;
    try st.aside.ensureUnusedCapacity(st.a, 1);
    var prune_now = rmdir_empty;
    if (patchparse.isGitlink(entry.p.old_mode)) {
        if (disk_names.deleteDir(st.io, wt, old)) |_| {
            st.aside.appendAssumeCapacity(.{ .old = checked, .kept = null, .prune = false });
        } else |err| switch (err) {
            error.DirNotEmpty, error.FileNotFound, error.NotDir => {},
            else => return err,
        }
    } else if (try fs.statAt(st.io, wt, old)) |found| {
        if (found.kind == .directory) return error.IsDir;
        const parent = std.Io.Dir.path.dirnamePosix(old);
        const place = try asidePlace(st, old, written);
        const beside = (place == null) == (parent == null) and (place == null or place.?.len == parent.?.len);
        var name_buf: [64]u8 = undefined;
        const name = fs.tempName(st.io, &name_buf, ".relic-");
        const kept = if (place) |dir| try st.a.print("{s}/{s}", .{ dir, name }) else try st.a.dupe(u8, name);
        try fs.rename(st.io, wt, old, kept);
        st.aside.appendAssumeCapacity(.{ .old = checked, .kept = kept, .prune = rmdir_empty and beside });
        if (beside) prune_now = false;
    }
    if (prune_now) {
        if (checked.dirname()) |parent| try removeEmptyDirectories(st.io, wt, parent);
    }
}

/// The directory an old file waits in, `null` for the working tree's root:
/// its own, or the one above the highest directory a file of the patch takes
/// the place of, which has to be empty by then. Both are directories the
/// patch changes, on the file's own file system.
fn asidePlace(st: *State, old: []const u8, written: *const std.StringHashMapUnmanaged(void)) Allocator.Error!?[]const u8 {
    var at: usize = 0;
    while (std.mem.findScalarPos(u8, old, at, '/')) |slash| : (at = slash + 1) {
        if (written.contains(try foldName(st, old[0..slash]))) return std.Io.Dir.path.dirnamePosix(old[0..slash]);
    }
    return std.Io.Dir.path.dirnamePosix(old);
}

/// `name` as the file system tells names apart: `core.ignoreCase`.
fn foldName(st: *State, name: []const u8) Allocator.Error![]const u8 {
    return if (st.rules.ignore_case) try std.ascii.allocLowerString(st.a, name) else name;
}

/// Every new file is written: the old ones go, with the directories they
/// leave empty. One that will not go is the error once the rest are gone.
fn dropAside(st: *State) Error!void {
    const wt = st.workTree() orelse return;
    var failure: ?Error = null;
    for (st.aside.items) |aside| {
        const kept = aside.kept orelse continue;
        fs.deleteFile(st.io, wt, kept) catch |err| switch (err) {
            error.FileNotFound => {},
            else => |e| {
                failure = failure orelse e;
                continue;
            },
        };
        if (!aside.prune) continue;
        if (aside.old.dirname()) |parent| try removeEmptyDirectories(st.io, wt, parent);
    }
    if (failure) |err| return err;
}

/// A write failed: the files written where none stood go, the one whose
/// write failed too where it was put in place, unless another process has
/// changed them since; so do the directories made for them, and the old
/// files come back. A cancel does not cut it short.
fn putBack(st: *State) void {
    const wt = st.workTree() orelse return;
    const protection = st.io.swapCancelProtection(.blocked);
    defer _ = st.io.swapCancelProtection(protection);
    while (st.created.pop()) |created| takeBack(st, wt, created) catch |err|
        std.log.scoped(.relic).warn("{f}, which a patch that failed made, stays: {t}", .{ c_quote.forMessage(created.path.bytes), err });
    while (st.aside.pop()) |aside| restore(st, wt, aside) catch |err| {
        const kept = aside.kept orelse {
            std.log.scoped(.relic).warn("could not make the directory {f} again: {t}", .{ c_quote.forMessage(aside.old.bytes), err });
            continue;
        };
        if (!diagnosed(st, kept)) std.log.scoped(.relic).warn("could not put {f} back, which is kept at {f}: {t}", .{ c_quote.forMessage(aside.old.bytes), c_quote.forMessage(kept), err });
    };
}

/// Whether the caller's diagnostics say that an old file is at `kept`: there
/// may be none, or no memory for it.
fn diagnosed(st: *State, kept: []const u8) bool {
    const d = st.options.diagnostics orelse return false;
    return if (d.add(kept, .old_file_kept_here)) |_| true else |err| switch (err) {
        error.OutOfMemory => false,
    };
}

fn takeBack(st: *State, wt: Io.Dir, created: Created) Error!void {
    if (created.progress.placed) try takeFileBack(st, wt, created);
    // One that was there before stays, empty or not.
    const made = created.progress.made orelse return;
    var above = created.path.dirname();
    while (above) |dir| : (above = dir.dirname()) {
        if (dir.bytes.len < made.len) return;
        // Not made before the write failed, or past a link put there since.
        if (!try worktree.realLeadingPath(st.io, wt, dir.bytes)) continue;
        _ = try fs.removeIfEmpty(st.io, wt, dir.bytes);
    }
}

fn takeFileBack(st: *State, wt: Io.Dir, created: Created) Error!void {
    const path = created.path.bytes;
    if (!try worktree.realLeadingPath(st.io, wt, path)) return;
    const found = try fs.statAt(st.io, wt, path) orelse return;
    if (found.kind == .directory) {
        _ = try fs.removeIfEmpty(st.io, wt, path);
        return;
    }
    if (created.stat) |stat| {
        if (!stat.matches(found.stat, .{ .trust_ctime = false, .resolution = st.rules.timestamp_resolution })) return;
    }
    try fs.deleteFile(st.io, wt, path);
}

fn restore(st: *State, wt: Io.Dir, aside: Aside) Error!void {
    const old = aside.old.bytes;
    if (aside.old.dirname()) |parent| {
        try wt.createDirPath(st.io, parent.bytes);
        if (!try worktree.realLeadingPath(st.io, wt, old)) return error.UnsafePath;
    }
    const kept = aside.kept orelse return wt.createDir(st.io, old, .default_dir);
    // Empty directories in its place give way.
    if (try fs.statAt(st.io, wt, old)) |found| {
        if (found.kind != .directory or !try fs.removeEmptyTree(st.io, wt, old)) return error.PathAlreadyExists;
    }
    Io.Dir.renamePreserve(wt, kept, wt, old, st.io) catch |err| switch (err) {
        // Windows denies std a read-only file; the name was free above.
        error.OperationUnsupported, error.AccessDenied => try fs.rename(st.io, wt, kept, old),
        else => |e| return e,
    };
}

fn removeEmptyDirectories(io: Io, wt: Io.Dir, path: safe_path.Checked) Io.Cancelable!void {
    var current: ?safe_path.Checked = path;
    while (current) |dir| : (current = dir.dirname()) {
        // As git's remove_path: the first directory that is not empty ends it.
        if (!try fs.removeIfEmpty(io, wt, dir.bytes)) return;
    }
}

fn addIndexFile(st: *State, path: []const u8, mode: Mode, buf: []const u8, stat: fs.Stat) Error!void {
    const ix = st.index.?;
    var e: index_mod.Entry = .{ .path = path, .oid = undefined, .mode = objectMode(mode) };
    if (st.options.intent_to_add) {
        e.intent_to_add = true;
        e.oid = try writeBlob(st, "");
    } else if (patchparse.isGitlink(mode)) {
        const prefix = "Subproject commit ";
        if (!std.mem.startsWith(u8, buf, prefix)) return error.UnsupportedEntry;
        const hex_len = st.repo.objectFormat().hexLen();
        if (buf.len < prefix.len + hex_len) return error.UnsupportedEntry;
        e.oid = Oid.parse(st.repo.objectFormat(), buf[prefix.len..][0..hex_len]) catch return error.UnsupportedEntry;
    } else {
        if (!st.cached) st.rules.fillStat(&e, stat);
        e.oid = try writeBlob(st, buf);
    }
    // The stages of a conflict it replaces are remembered, as git does.
    _ = try ix.resolveStages(path);
    _ = ix.remove(path);
    try ix.add(e);
}

fn addConflictedStages(st: *State, entry: *Entry) Error!void {
    if (!st.update_index) return;
    const ix = st.index.?;
    const name = entry.p.new_name.?;
    const mode = if (entry.p.new_mode != 0) entry.p.new_mode else patchparse.mode_file;
    _ = try ix.resolveStages(name);
    _ = ix.remove(name);
    for (entry.threeway_stage, 0..) |maybe, i| {
        const oid = maybe orelse continue;
        try ix.add(.{ .path = name, .oid = oid, .mode = objectMode(mode), .stage = @intCast(i + 1) });
    }
}

fn createFile(st: *State, entry: *Entry) Error!void {
    const path = entry.p.new_name.?;
    var mode = entry.p.new_mode;
    if (mode == 0) mode = patchparse.mode_file;
    const buf = entry.result.?;
    var stat: fs.Stat = .none;
    if (!st.cached) {
        if (try pathIsBeyondSymlink(st, path)) return error.UnsafePath;
        const wt = st.workTree().?;
        const checked = safe_path.checked(path, .{ .use = .worktree, .protect = st.rules.protect, .symlink = objectMode(mode) == .symlink }) catch return error.UnsafePath;
        try st.created.ensureUnusedCapacity(st.a, 1);
        // What gives way to the file is an empty directory; a submodule's
        // stays the directory it is.
        const before = try fs.statAt(st.io, wt, path);
        const creates = before == null or (before.?.kind == .directory and objectMode(mode) != .gitlink);
        var replaced: Created = undefined;
        const created: *Created = if (creates) st.created.addOneAssumeCapacity() else &replaced;
        created.* = .{ .path = checked };
        const written = try worktree.writeBytes(st.gpa, st.io, wt, .{
            .conv = &st.conv,
            .path = path,
            .mode = objectMode(mode),
            .bytes = buf,
            .rules = st.rules,
            .progress = &created.progress,
        });
        stat = written.stat;
        created.stat = stat;
    }
    if (entry.conflicted_threeway) return addConflictedStages(st, entry);
    if (st.check_index or (st.options.intent_to_add and entry.p.is_new == .yes)) {
        if (st.update_index) try addIndexFile(st, path, mode, buf, stat);
    }
}

/// Whether the patch takes the old file of `p` away: a deletion, or a
/// change written under another name. A file changed under its own name is
/// replaced where it stands.
fn takesOldAway(p: *const FilePatch) bool {
    if (p.is_delete == .yes) return true;
    if (p.is_new == .yes or p.is_copy) return false;
    return p.is_rename or !std.mem.eql(u8, p.old_name.?, p.new_name.?);
}

fn writeOutOneReject(st: *State, entry: *Entry) Error!void {
    var count: usize = 0;
    for (entry.frag_rejected) |r| count += @intFromBool(r);
    if (count == 0) return;
    // A deletion with a rejected hunk does not apply, and is not written.
    const name = entry.p.new_name.?;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(st.gpa);
    try out.print(st.gpa, "diff a/{s} b/{s}\t(rejected hunks)\n", .{ name, name });
    for (entry.p.fragments, entry.frag_rejected) |frag, rejected| {
        if (!rejected) continue;
        try out.appendSlice(st.gpa, frag.text);
        if (frag.text.len == 0 or frag.text[frag.text.len - 1] != '\n') try out.append(st.gpa, '\n');
    }
    const rej = try st.a.print("{s}.rej", .{name});
    fs.deleteFile(st.io, st.workTree().?, rej) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
    try st.workTree().?.writeFile(st.io, .{ .sub_path = rej, .data = out.items, .flags = .{ .exclusive = true } });
}

/// Refuse a patch that would write a file no conversion can be made for
/// (`convert.Session.verifyToWorktree`): a required filter that cannot run,
/// found before anything is removed or written. A `.gitattributes` the patch
/// itself brings is not read here.
fn verifyConversions(st: *State, list: []const *Entry) Error!void {
    if (st.cached) return;
    const attrs = st.rules.attrs orelse return;
    for (list) |entry| {
        const p = &entry.p;
        if (entry.rejected or p.is_delete == .yes) continue;
        switch (objectMode(p.new_mode)) {
            .symlink, .gitlink => continue,
            else => {},
        }
        const path = p.new_name.?;
        try attrs.enter(st.io, st.rules.from(st.workTree().?), path);
        try st.conv.verifyToWorktree(path, try attrs.lookup(st.a, path, .file));
    }
}

/// The old files move out of the way before any new one is written, so a
/// file may take a directory's place, a directory a file's, and two files
/// each other's, and go once every new one is there. A write that fails
/// brings them back.
fn writeOutResults(st: *State, list: []const *Entry, conflicted: *std.ArrayList([]const u8)) Error!void {
    try moveResults(st, list, conflicted);
    // The files are the patch's by now: a cancel comes too late to leave old
    // ones standing aside, or the index behind them. An old file that will
    // not go is reported with the index written, as git warns of one.
    const protection = st.io.swapCancelProtection(.blocked);
    defer _ = st.io.swapCancelProtection(protection);
    const dropped: Error!void = if (st.cached) {} else dropAside(st);
    if (st.locked_index) |*locked| if (st.update_index) try locked.commit(st.io);
    return dropped;
}

fn moveResults(st: *State, list: []const *Entry, conflicted: *std.ArrayList([]const u8)) Error!void {
    errdefer if (!st.cached) putBack(st);
    var written: std.StringHashMapUnmanaged(void) = .empty;
    for (list) |entry| {
        if (entry.rejected or entry.p.is_delete == .yes) continue;
        try written.put(st.a, try foldName(st, entry.p.new_name.?), {});
    }
    for (list) |entry| {
        if (!entry.rejected and takesOldAway(&entry.p)) try setAside(st, entry, &written);
    }
    for (list) |entry| {
        if (entry.rejected) continue;
        if (entry.p.is_delete != .yes) try createFile(st, entry);
        if (st.options.reject and !st.cached) try writeOutOneReject(st, entry);
        if (entry.conflicted_threeway) try conflicted.append(st.a, entry.p.new_name.?);
    }
}

//=========================================================================
// Tests
//=========================================================================

const testgit = @import("../testing/git.zig");

const Fixture = struct {
    git: testgit.Repo,
    repo: Repository,

    fn init(gpa: Allocator, io: Io) !Fixture {
        var git = try testgit.Repo.init(gpa, io, &.{});
        errdefer git.deinit();
        const repo = try Repository.open(gpa, io, git.dir, .{});
        return .{ .git = git, .repo = repo };
    }

    fn deinit(f: *Fixture, io: Io) void {
        f.repo.deinit(io);
        f.git.deinit();
        f.* = undefined;
    }

    fn reopen(f: *Fixture, gpa: Allocator, io: Io) !void {
        f.repo.deinit(io);
        f.repo = try Repository.open(gpa, io, f.git.dir, .{});
    }
};

fn writeFiles(io: Io, dir: Io.Dir, files: []const [2][]const u8) !void {
    for (files) |f| {
        if (std.Io.Dir.path.dirnamePosix(f[0])) |parent| try dir.createDirPath(io, parent);
        try dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    }
}

test "a patch git made applies here to the bytes git apply leaves, and a stale one leaves everything as it was" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit(io);
    const base = "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\n";
    try writeFiles(io, f.git.dir, &.{ .{ "a.txt", base }, .{ "gone.txt", "bye\n" }, .{ "dir/old.txt", "moved\n" } });
    try f.git.exec(io, &.{ "add", "-A" });
    try f.git.exec(io, &.{ "commit", "-q", "-m", "base" });
    try writeFiles(io, f.git.dir, &.{
        .{ "a.txt", "zero\none\ntwo\nthree\nFOUR\nfive\nsix\nseven\neight\nnine\nten\neleven\n" },
        .{ "new.txt", "fresh\n" },
    });
    try f.git.dir.deleteFile(io, "gone.txt");
    try f.git.exec(io, &.{ "mv", "dir/old.txt", "dir/new.txt" });
    try f.git.exec(io, &.{ "add", "-A" });
    const patch = try f.git.run(io, &.{ "diff", "--cached", "-M", "HEAD" });
    defer gpa.free(patch);
    try f.git.exec(io, &.{ "commit", "-q", "-m", "change" });
    const expected = try f.git.run(io, &.{ "ls-tree", "-r", "HEAD" });
    defer gpa.free(expected);
    try f.git.exec(io, &.{ "reset", "-q", "--hard", "HEAD~1" });
    try f.reopen(gpa, io);

    var outcome = try apply(gpa, io, &f.repo, patch, .{ .target = .index, .grants = .none });
    defer outcome.deinit();
    try std.testing.expect(outcome.clean());
    try expect.equal(@as(usize, 4), outcome.files.len);
    const tree = try f.git.run(io, &.{"write-tree"});
    defer gpa.free(tree);
    const listed = try f.git.run(io, &.{ "ls-tree", "-r", std.mem.trimEnd(u8, tree, "\n") });
    defer gpa.free(listed);
    try std.testing.expectEqualStrings(expected, listed);
    const status = try f.git.run(io, &.{ "status", "--porcelain" });
    defer gpa.free(status);
    try std.testing.expectEqualStrings("M  a.txt\nR  dir/old.txt -> dir/new.txt\nD  gone.txt\nA  new.txt\n", status);

    // the same patch again does not apply, and nothing moves
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    try expect.failure(error.PatchDoesNotApply, apply(gpa, io, &f.repo, patch, .{ .diagnostics = &diag, .grants = .none }));
    try std.testing.expect(diag.failures.items.len >= 1);
    const after = try f.git.run(io, &.{ "status", "--porcelain" });
    defer gpa.free(after);
    try std.testing.expectEqualStrings(status, after);
}
