//! The working tree: staging it, writing a tree out of it, putting a tree
//! into it, and saying how the three views differ.
//!
//! Every path that comes out of a tree or an index is validated before it
//! becomes a filesystem path, because a tree entry's name is written by
//! whoever wrote the tree.

const ErrorNamespace = @This();
const Self = @This();

// The modules relic's API puts under this one, as `relic.worktree.<name>`.

const sparse = @import("../patterns.zig").sparse;
const pathspec = @import("../patterns.zig").pathspec;

const ignore = @import("../patterns.zig").ignore;
const attributes = @import("../patterns.zig").attributes;

const convert = @import("convert.zig");
const two_way = @import("two_way.zig");
const fsmonitor = @import("fsmonitor.zig");
const filter = @import("filter.zig");
const dir_scan = @import("dir_scan.zig");
const safe_path = @import("../names.zig").path;
const ctype = @import("../text.zig").ctype;

const std = @import("std");
const aegis = @import("aegis");
const assert = aegis.assert;
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const odb_mod = @import("../odb/odb.zig");
const index_mod = @import("../index/index.zig");
const fs = @import("../fs/fs.zig");
const disk_names = @import("../fs.zig").disk_names;
const input = @import("input.zig");
const sparse_index = @import("../index/sparse_index.zig");
const FoldedNames = @import("../index/folded_names.zig").FoldedNames;
const rule_files = @import("../index/rule_files.zig");
const pack_mod = @import("../odb/pack.zig");
const gitlink = @import("../discover.zig").gitlink;
const native = @import("native.zig");
const program = @import("../process.zig").program;
const config_mod = @import("../config/config.zig");
const order = @import("../text.zig").order;

const Oid = hash.Oid;
const Index = index_mod.Index;
const Odb = odb_mod.Odb;

/// Errors from working-tree operations.
pub const Error = error{
    /// A path in a tree or an index that must never become a filesystem
    /// path. `refusedPath` on the outcome says which and why.
    UnsafePath,
    /// The attributes name a setting this release cannot honour, so the
    /// blob it would write is not the blob git would write.
    UnsupportedAttribute,
    /// A tree entry named a type the working tree cannot hold here.
    UnsupportedEntry,
    /// Line-ending normalization would not round-trip and `core.safecrlf`
    /// requires staging to stop.
    IrreversibleConversion,
    /// The same path appeared twice with different case on a filesystem
    /// that folds case, so one would silently overwrite the other.
    CaseCollision,
    /// An untracked file stands where the update puts one, or a directory
    /// with untracked content where it puts a file: git's "untracked
    /// working tree files would be overwritten". `Obstructions` lists them.
    UntrackedWouldBeOverwritten,
    /// A `SubmoduleProbe` could not read a submodule's repository. The probe
    /// says which and why.
    SubmoduleUnreadable,
    /// A `SubmoduleMover` could not move a submodule, or found before
    /// anything was written that it could not: git's "Cannot update
    /// submodule", with every such path in `Obstructions`. The mover says
    /// why.
    SubmoduleNotUpdated,
    /// A repository inside the working tree has no commit checked out, so a
    /// gitlink for it would have nothing to record. git's `add` stops there
    /// too. `AddOptions.refusal` says which.
    NoCommitCheckedOut,
    /// One of `AddOptions.paths` names no file on the disk and none of the
    /// index: git's "pathspec did not match any files". `AddOptions.refusal`
    /// says which, as it was given.
    PathspecUnmatched,
    /// A tracked file the update changes or removes has changes of its own
    /// in the working tree: git's "your local changes would be
    /// overwritten". `Obstructions` lists them.
    LocalChangesWouldBeOverwritten,
    /// The index has conflicts, which a checkout that keeps local changes
    /// cannot start from.
    UnmergedIndex,
} || Allocator.Error || odb_mod.Error || index_mod.ReadError || fsmonitor.Error ||
    index_mod.WriteError || fs.StatError || Io.Dir.Iterator.Error ||
    Io.Dir.OpenError || Io.Dir.DeleteFileError || Io.Dir.DeleteDirError ||
    Io.Dir.CreateDirError || Io.Dir.CreateDirPathError || Io.Dir.SymLinkError ||
    Io.Dir.ReadLinkError || Io.Writer.Error || fs.SyncError ||
    Io.File.SetPermissionsError || object.Tree.Builder.AddError ||
    object.TreeParseError || convert.Error || sparse_index.Error || gitlink.Error ||
    ignore.FileError || pathspec.MatchError;

/// What the caller supplies so that a blob is hashed the way git would hash
/// it, and so that ignore rules are the ones git would apply. A repository's
/// are `Repository.loadWorktree`'s, and those of a directory that has none
/// are `folder`'s: a setting left out is not one of git's.
pub const Rules = struct {
    /// Ignore rules, already loaded for the root. The walk pushes and pops
    /// deeper levels itself. An update replaces an ignored file in its way,
    /// as git's checkout and merge do, and refuses any other; with `null`
    /// nothing is ignored, so every untracked file in the way is refused.
    ignore: ?*ignore.Stack,
    /// Attributes, already loaded for the root. With `null` no file is
    /// converted or filtered, whatever `core` and `filters` say.
    attrs: ?*attributes.Attrs,
    /// The `core` settings that take part in line-ending conversion.
    core: attributes.CoreSettings,
    /// The filter drivers and relic's own LFS, from `Repository.loadFilters`,
    /// or the required ones, refused where none runs.
    filters: filter.Selected,
    /// Whether the filesystem folds case, from `core.ignoreCase`.
    ignore_case: bool,
    /// `core.precomposeUnicode`, which git acts on only on macOS: a name
    /// read from the working tree in its decomposed spelling is taken
    /// composed (`fs.readName`), as git's `readdir` gives it.
    precompose_unicode: bool,
    /// How much of a cached stat to believe, from `core.checkStat`.
    check_stat: fs.Stat.Check,
    /// `core.protectNTFS` and `core.protectHFS`: the spellings of `.git`
    /// another file system opens as it, refused in what is written.
    protect: safe_path.Protect,
    /// `core.trustCtime`.
    trust_ctime: bool,
    /// How fine a modification time the working tree's filesystem records:
    /// `Repository.timestampResolution`. `.nanosecond` believes every
    /// nanosecond.
    timestamp_resolution: fs.Resolution,
    /// `core.bigFileThreshold`: past it, a regular file that nothing
    /// converts is read in pieces to be stored, never whole (`streamsIn`).
    big_file_bytes: aegis.units.Bytes(u64),
    /// Whether the executable bit on the disk says anything, from
    /// `core.fileMode`. When false the index's mode is preserved rather
    /// than taken from the disk. An executable file is written as one
    /// either way, as git writes it.
    file_mode: bool,
    /// Whether symlinks can be created, from `core.symlinks`. When false a
    /// symlink is written as a file holding its target, which is what that
    /// setting means, and the outcome records it.
    symlinks: bool,
    /// git for Windows' `core.hideDotFiles`: which files and directories a
    /// checkout makes are hidden. Nothing outside Windows.
    hide_dot_files: fs.HideDotFiles,
    /// `core.ignoreStat`: an entry an add or a write takes the stat of is
    /// marked `assume_valid`, which nothing compares against the disk.
    ignore_stat: bool,
    /// The index whose `.gitattributes` and `.gitignore` stand in for those
    /// the working tree has not. What is given an index beside these rules
    /// takes that one, whatever this says; this is for `writeEntry` and
    /// `writeBytes`, which are given none. `over` sets it; with `null` only
    /// the working tree's own are read.
    behind: ?attributes.Behind,
    /// A sparse checkout's patterns, for `addAll`, which stages nothing
    /// they leave out; `null` leaves nothing out. Nothing else goes by it: a
    /// checkout is told in `CheckoutOptions.left_out`.
    sparse: ?*const sparse.Patterns,
    /// `--recurse-submodules` and `submodule.recurse`: what moves the
    /// submodules whose gitlinks are written or removed. Without one a
    /// gitlink is written as an empty directory.
    submodules: ?*SubmoduleMover = null,

    /// The rules of a directory with no repository: git's own value for
    /// every setting, and what the caller gives for the rest.
    pub fn folder(ignore_rules: ?*ignore.Stack, attrs: ?*attributes.Attrs, filters: filter.Selected) Rules {
        return .{
            .ignore = ignore_rules,
            .attrs = attrs,
            .core = .{},
            .filters = filters,
            .ignore_case = false,
            .precompose_unicode = false,
            .check_stat = .full,
            .protect = .{},
            .trust_ctime = true,
            .timestamp_resolution = .nanosecond,
            .big_file_bytes = (odb_mod.PackOptions{}).big_file_bytes,
            .file_mode = Io.File.Permissions.has_executable_bit,
            .symlinks = builtin.target.os.tag != .windows,
            .hide_dot_files = .dot_git_only,
            .ignore_stat = false,
            .behind = null,
            .sparse = null,
        };
    }

    /// Where the files these rules are kept in are read.
    pub fn from(r: Rules, wt: Io.Dir) attributes.From {
        return .{ .wt = .of(wt), .behind = r.behind };
    }

    /// These rules, with `index` behind the working tree.
    pub fn over(r: Rules, index: *const Index, db: *Odb) Rules {
        var out = r;
        out.behind = rule_files.behind(index, db);
        return out;
    }

    /// Put the stat an add or a write found into `entry`: git's
    /// `fill_stat_cache_info`, which under `ignore_stat` marks the entry
    /// assume-valid.
    pub fn fillStat(r: Rules, entry: *index_mod.Entry, stat: fs.Stat) void {
        entry.stat = stat;
        if (r.ignore_stat) entry.assume_valid = true;
    }

    /// How a cached stat is compared with the disk under these rules.
    pub fn statCompare(r: Rules) fs.Stat.Compare {
        return .{ .check = r.check_stat, .trust_ctime = r.trust_ctime, .resolution = r.timestamp_resolution };
    }

    /// The mode of what is on the disk, where the index has the path as
    /// `tracked`.
    pub fn modeOnDisk(rules: Rules, found: fs.Entry, tracked: ?object.Mode) object.Mode {
        if (found.kind == .sym_link) return .symlink;
        if (!rules.symlinks and tracked == .symlink) return .symlink;
        if (rules.file_mode) return if (found.executable) .exec else .file;
        return if (tracked == .exec) .exec else .file;
    }
};

/// What `addAll` changed.
pub const AddOutcome = struct {
    added: u32 = 0,
    modified: u32 = 0,
    removed: u32 = 0,
    /// Entries whose cached stat matched, so nothing was read or hashed.
    unchanged: u32 = 0,
    /// Files whose stat matched but which the racy rule made this read
    /// anyway. A number a benchmark watches.
    racy_checked: u32 = 0,
    /// How many times a file was opened and hashed.
    hashed: u32 = 0,
    /// The pack the new blobs went into, when `AddOptions.new_blobs` asked
    /// for one and there was anything to write.
    pack: ?pack_mod.WriteReport = null,
    /// The pack the files past `core.bigFileThreshold` that nothing
    /// converts went into, as git's add streams such a file into a pack
    /// (`index_fd`): one for the call, where new blobs go loose.
    streamed_pack: ?pack_mod.WriteReport = null,
    /// Repositories inside the working tree that the index had nothing for,
    /// staged as gitlinks to the commit each has checked out. Counted in
    /// `added` too. git stages them the same way and warns about each, since
    /// a clone of the superproject gets a gitlink and no url to fill it
    /// from; a caller says so from this.
    nested_repositories: u32 = 0,
    /// Gitlinks whose submodule has another commit checked out than the
    /// index records, and which now record that one. Counted in `modified`
    /// too.
    gitlinks_moved: u32 = 0,
    /// Paths the working tree holds that a tree must never carry — a name
    /// that reaches `.git` on some filesystem, a DOS device name, a
    /// component ending in a dot or a space. They are skipped rather than
    /// staged, and counted here so a caller can say so.
    unsafe_paths: u32 = 0,
    /// Files staged after `core.safecrlf=warn` found a line-ending conversion
    /// that would not round-trip.
    safecrlf_warnings: u32 = 0,
    /// Files skipped under `AddOptions.ignore_errors`. `error_report` names
    /// each path and the error that prevented staging it.
    skipped_errors: u32 = 0,
    /// Files, and repositories inside the working tree, that the index has
    /// nothing for and that were left alone because the sparse patterns
    /// (`Rules.sparse`) leave them out. `git add` names them and exits
    /// with 1, the rest staged.
    outside_sparse: u32 = 0,
};

/// Where the blobs a staging pass writes are put.
pub const NewBlobs = enum {
    /// One loose object per blob, which is what git writes.
    loose,
    /// One pack for the whole call.
    ///
    /// A loose object costs two filesystem calls nothing can avoid -- the
    /// exclusive create of its temporary and the rename that finishes it --
    /// and on a staging pass over a few thousand new files those two are most
    /// of the time. A pack is one file, so it costs them once.
    ///
    /// What it gives up is what a pack gives up: the objects are not
    /// visible to a reader until the pass is over, and nothing is deltified,
    /// because a delta wants the object before it and a walk hands them over
    /// one at a time. `Odb.repack` is what deltifies.
    pack,
    /// Loose until the call has written `unpack_limit` new blobs, and the
    /// rest into one pack: a pass that brings a few new files leaves no
    /// pack behind it, and one that brings thousands pays for few of them.
    auto,

    /// git's `fetch.unpackLimit`: the number of objects at which a fetch
    /// keeps what it received as a pack rather than as loose objects.
    pub const unpack_limit = 100;
};

/// `add.ignoreErrors`, or its older spelling `add.ignore-errors`, the last
/// of either deciding, as git's `add_config` reads them: what
/// `AddOptions.ignore_errors` is for `git add` when the command line says
/// neither `--ignore-errors` nor `--no-ignore-errors`. Off when unset.
pub fn ignoreErrorsConfigured(config: *const config_mod.Config) config_mod.ValueError!bool {
    var on = false;
    var it = config.iterate(&.{ "add.ignoreerrors", "add.ignore-errors" });
    while (it.next()) |entry| on = if (entry.value) |value| try config_mod.parseBool(value) else true;
    return on;
}

/// How `addAll` behaves.
pub const AddOptions = struct {
    rules: Rules,
    /// Where new blobs go.
    new_blobs: NewBlobs = .loose,
    /// How the pack is written, where `new_blobs` asks for one.
    pack: odb_mod.PackOptions = .{ .delta = .none },
    /// Whether to stage deletions for index entries whose file is gone.
    /// `git add -A` does; `git add .` without `-A` does not.
    stage_deletions: bool = true,
    /// Skip files that cannot be read or hashed and keep staging the rest,
    /// as `git add --ignore-errors` does, a repository inside the working
    /// tree that has no commit checked out or names its objects with the
    /// other hash among them. `error_report` records each path and error;
    /// `AddOutcome.skipped_errors` counts them. Without this,
    /// the first such error stops the walk; a filter process that breaks
    /// the protocol stops it all the same. `ignoreErrorsConfigured` is
    /// what `git add` takes when its command line does not say.
    ignore_errors: bool = false,
    /// Where files skipped under `ignore_errors` are reported.
    error_report: ?*AddErrorReport = null,
    /// `git add <pathspec>...`: only the paths these name, `null` for all.
    /// Each is staged as a walk of the whole tree would stage it: under the
    /// ignore and attribute files of every directory above it, an ignored
    /// one not at all, a submodule as its commit. One past a symbolic link,
    /// or in a submodule, is `error.UnsafePath`, as git refuses it. One that
    /// names nothing is `error.PathspecUnmatched`, and nothing is staged; an
    /// ignored file or an empty directory given by its name is something,
    /// though it is not staged.
    paths: ?*const pathspec.Pathspec = null,
    /// `--sparse`: what the sparse patterns (`Rules.sparse`) leave out is
    /// staged like the rest. Without it nothing there is, as in git: not a
    /// new file, a change, a removal or a conflict's resolution.
    sparse: bool = false,
    /// Where the objects the index names are, for the `.gitattributes` and
    /// `.gitignore` read from it, where that is not the database new ones go
    /// to.
    indexed_db: ?*Odb = null,
    /// The permission to run the filter programs `rules.filters` names.
    programs: ?program.Programs,
    /// Where filters passed over are reported.
    filter_report: ?*filter.Report = null,
    /// Where the path is written when a repository inside the working tree
    /// stops the walk with `error.NoCommitCheckedOut` or
    /// `error.ObjectFormatMismatch`, or the link or the submodule one of
    /// `paths` is past, with `error.UnsafePath`, or the first of `paths`
    /// that names nothing, with `error.PathspecUnmatched`.
    refusal: ?*Refusal = null,
};

/// Files a staging pass skipped under `AddOptions.ignore_errors`.
/// The caller owns this report and hands it in through `error_report`.
pub const AddErrorReport = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    /// Paths and errors in the order the walk met them. Paths are owned by
    /// this report and remain valid after `addAll` returns.
    failures: std.ArrayList(Failure) = .empty,

    pub const Failure = struct {
        path: []u8,
        err: ErrorNamespace.Error,
    };

    /// An empty report allocated from `gpa`.
    pub fn init(gpa: Allocator) AddErrorReport {
        return .{ .gpa = gpa };
    }

    /// Release the paths and the list.
    pub fn deinit(r: *AddErrorReport) void {
        for (r.failures.items) |failure| r.gpa.free(failure.path);
        r.failures.deinit(r.gpa);
        r.* = undefined;
    }

    fn record(r: *AddErrorReport, path: []const u8, err: ErrorNamespace.Error) Allocator.Error!void {
        const owned = try r.gpa.dupe(u8, path);
        errdefer r.gpa.free(owned);
        try r.failures.append(r.gpa, .{ .path = owned, .err = err });
    }
};

pub const Inputs = struct { index: *Index, db: *Odb };
pub const CheckoutInputs = struct { index: *Index, db: *Odb, tree: Oid, mode: CheckoutMode };

/// What a checkout does with what is staged and with the files' own changes.
/// The first two refuse, before anything is touched, a checkout that would
/// lose a file's own changes or an untracked file, with every such path in
/// `CheckoutOptions.obstructions`; a file the tree does not change keeps its
/// changes.
pub const CheckoutMode = union(enum) {
    /// `git checkout <branch>`, `read-tree -m -u <old> <new>`: a move from
    /// the tree the index and the working tree stand on, `HEAD`'s; `null` is
    /// the empty tree, an unborn branch's or that of a clone nothing was
    /// checked out in. What is staged otherwise than that tree has it stays
    /// where the two trees agree, and is
    /// `error.LocalChangesWouldBeOverwritten` where they do not, unless it
    /// is what the new tree has. `merge.three_way.fastForward` makes the
    /// same move with a repository's own settings.
    switch_from: ?Oid,
    /// `read-tree -m -u <tree>`: the index becomes the tree, and whatever
    /// is staged goes, its content with it where nothing else names it. Only
    /// a file that is not as the index has it is refused.
    replace_staged,
    /// `git checkout -f`, `read-tree --reset -u <tree>`: files with changes
    /// of their own are rewritten, and an untracked file gives way where the
    /// tree puts one. A path marked `skip-worktree` or assume-unchanged is
    /// not given up so: where the tree changes it and its file has changes,
    /// the checkout is `error.LocalChangesWouldBeOverwritten`. Where the tree
    /// leaves it, the file at one marked `skip-worktree` stays as it is, there
    /// or gone, unless a sparse pattern includes it.
    force,
};

pub const PathInputs = struct {
    index: *Index,
    db: *Odb,
    writes: []const PathWrite,
    /// Whether a file or a link gives way where a path needs a directory.
    force: bool = false,
    /// Whether a directory gives way where a path needs a file or a link,
    /// with the files the index has in it, changed or not, and the ignored
    /// ones. One that holds anything else, an untracked file or a repository,
    /// is `error.UntrackedWouldBeOverwritten` with nothing touched. `false`
    /// lets go only of a directory with no file in it.
    replace_directories: bool = false,
};
/// The index, what an update does to it, and the objects the index names,
/// for what `CompareInputs.db` says of them.
pub const VerifyInputs = struct { index: *const Index, updates: *const std.array_hash_map.String(?TreeEntry), db: ?*Odb = null };
/// The entry a file is compared with, and what the comparison may use.
pub const CompareInputs = struct {
    index: *const Index,
    entry: index_mod.Entry,
    /// The objects the index names. Where the content decides whether a
    /// file is text, one whose blob has CRLF endings keeps them, as in git;
    /// without the objects it is compared as though normalised.
    db: ?*Odb = null,
    /// The permission to run the clean filters' programs. Without it a
    /// required filter is `error.UnsupportedAttribute`, and any other is
    /// passed over.
    programs: ?program.Programs,
    /// What the filters did, for a caller that asks.
    report: ?*filter.Report = null,
};
pub const SparseInputs = struct { index: *Index, db: *Odb, patterns: *const sparse.Patterns };

/// `git add -A`: walk the working tree, stage what changed, stage deletions,
/// and keep the cache tree true.
///
/// The stat shortcut is what makes a warm call cheap: an entry whose
/// recorded stat still matches the file is neither opened nor hashed. git's
/// racy rule is what keeps it correct: an entry whose modification time is
/// not older than the index's own is read anyway, because a file rewritten
/// inside one second without changing size is invisible to a stat.
///
/// A repository inside the working tree that the index has nothing for is
/// staged as git stages it, as a gitlink to the commit it has checked out,
/// and counted in `AddOutcome.nested_repositories`; one with no commit
/// checked out is `error.NoCommitCheckedOut`, where git's `add` stops too,
/// and one whose objects are named with the other hash
/// `error.ObjectFormatMismatch`, a submodule the index has among them.
/// A conflicted submodule whose directory is there is staged and refused the
/// same way.
///
/// In a sparse checkout what the patterns leave out stays in the index as it
/// is, whatever the disk has there, unless `AddOptions.sparse` says
/// otherwise; `AddOutcome.outside_sparse` counts what git would name.
///
/// A file that a filter, its line endings, its encoding or `ident` converts
/// is read whole, 2 GiB of it at most, but for one relic's own LFS keeps. A
/// longer one is not staged: `error.StreamTooLong`, or under
/// `AddOptions.ignore_errors` a file passed over like any other that cannot
/// be read, the rest staged.
pub fn addAll(
    gpa: Allocator,
    io: Io,
    wt: Io.Dir,
    inputs: Inputs,
    options: AddOptions,
) Self.Error!AddOutcome {
    if (options.paths) |paths| try refuseElsewhere(io, wt, inputs.index, paths, options.refusal);
    return addFrom(gpa, io, wt, inputs, options, .{ .named = options.paths });
}

fn addFrom(
    gpa: Allocator,
    io: Io,
    wt: Io.Dir,
    inputs: Inputs,
    options: AddOptions,
    scope: AddScope,
) Error!AddOutcome {
    const index = inputs.index;
    const db = inputs.db;
    var outcome: AddOutcome = .{};
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);

    var scratch_instance: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_instance.deinit();

    var fresh: std.ArrayList(index_mod.Entry) = .empty;
    defer fresh.deinit(gpa);
    var restaged: std.ArrayList(Restaged) = .empty;
    defer restaged.deinit(gpa);

    // A sparse directory the working tree has after all is expanded first,
    // so that what is in it is compared and staged against its own entries.
    if (index.sparse) try sparse_index.expandPresent(gpa, io, wt, index, db);

    // One pack for the whole call, where the caller asked for one. It is
    // opened before the walk so that an object written early in it is in
    // the same file as one written late, and finished after, so that a
    // reader sees all of them or none.
    var filling: ?Odb.OpenPack = null;
    errdefer if (filling) |open| db.abortPack(io, open);
    if (options.new_blobs == .pack) filling = try db.beginPack(io, options.pack);
    // `.auto` opens it on the way, once enough new blobs have gone loose.
    var streamed: ?Odb.OpenPack = null;
    errdefer if (streamed) |open| db.abortPack(io, open);

    var conv: convert.Session = .open(gpa, io, .{
        .wt = .of(wt),
        .kind = db.objectFormat(),
        .core = options.rules.core,
        .filters = options.rules.filters,
        .programs = options.programs,
        .report = options.filter_report,
        .index = index,
        .db = db,
    });
    defer conv.deinit(io);

    var folded: FoldedNames = .init(gpa, index, options.rules.ignore_case);
    defer folded.deinit();
    var walker: Walker = .{
        .gpa = gpa,
        .conv = &conv,
        .folded = &folded,
        .arena = &arena_instance,
        .scratch = &scratch_instance,
        .io = io,
        .wt = .of(wt),
        .index = index,
        .db = db,
        .options = options,
        .outcome = &outcome,
        .seen = &seen,
        .fresh = &fresh,
        .restaged = &restaged,
        .filling = &filling,
        .streamed = &streamed,
        .scope = scope,
    };
    walker.options.rules.behind = rule_files.behind(index, options.indexed_db orelse db).changedBy(&walker.changes);
    if (scope.single()) |path| try walker.walkTo(path) else try walker.walk("", 0);
    try walker.takeSpelledOtherwise();
    if (scope == .named) if (options.paths) |paths| {
        try refuseUnmatched(arena_instance.allocator(), io, wt, .{ .index = index, .met = &seen, .fresh = fresh.items }, paths, options.refusal);
    };
    const gone: []const []const u8 = if (options.stage_deletions) try walker.gone(arena_instance.allocator()) else &.{};
    try walker.nameFresh(gone);
    if (filling) |open| {
        // Out of the errdefer's reach before it is closed, because closing
        // it releases it whether it succeeded or not.
        filling = null;
        outcome.pack = try db.finishPack(io, open);
    }
    if (streamed) |open| {
        streamed = null;
        outcome.streamed_pack = try db.finishPack(io, open);
    }
    try db.syncBatch(io);
    // The index names an object only once it is there to be read: until
    // here an error or a cancel leaves it as it was.
    for (fresh.items) |entry| try index.verifyPath(entry);
    for (restaged.items) |each| each.apply(index);
    // What is gone leaves before anything joins, as in git.
    try index.resolveMany(gone);
    const replaced = try replacedBy(arena_instance.allocator(), index, fresh.items);
    // New entries go in once, sorted once. A walk produces paths in tree
    // order and the index is in path order, so inserting them one at a time
    // would move the tail of the list on almost every file. One that
    // resolves a conflict replaces its stages, which the index remembers,
    // as git's `add_index_entry` does.
    try index.addMany(fresh.items);
    index.removeMany(replaced);
    outcome.removed += @intCast(gone.len + replaced.len);
    for (fresh.items) |entry| _ = try index.resolveStages(entry.path);
    return outcome;
}

/// The paths of the index that `joining` takes the place of, sorted: a file
/// where one of them has a directory, and everything under one, as git's
/// `add_index_entry` replaces them whether or not deletions are staged.
fn replacedBy(arena: Allocator, index: *const Index, joining: []const index_mod.Entry) Allocator.Error![]const []const u8 {
    var replaced: std.array_hash_map.String(void) = .empty;
    var under: std.StringHashMapUnmanaged(void) = .empty;
    for (joining) |entry| {
        var above = entry.path;
        while (std.Io.Dir.path.dirnamePosix(above)) |parent| : (above = parent) {
            if (index.find(parent) != null) try replaced.put(arena, parent, {});
        }
        if (index.hasDirectory(entry.path)) try under.put(arena, entry.path, {});
    }
    if (under.count() != 0) for (index.entries.items) |entry| {
        if (entry.stage != 0) continue;
        var above: []const u8 = entry.path;
        while (std.Io.Dir.path.dirnamePosix(above)) |parent| : (above = parent) {
            if (under.contains(parent)) break;
        } else continue;
        try replaced.put(arena, try arena.dupe(u8, entry.path), {});
    };
    const paths = try arena.dupe([]const u8, replaced.keys());
    order.bytes([]const u8, paths);
    return paths;
}

/// A tracked path the walk has something new to say of: its entry, which
/// stays where it is until the walk is over, and what it becomes.
const Restaged = struct {
    entry: *index_mod.Entry,
    now: index_mod.Entry,

    /// Make the change in `index`. The entry changes in place, so the cache
    /// tree is told of it here, unless only the stat is new. An entry only
    /// intended until now was in no tree.
    fn apply(r: Restaged, index: *Index) void {
        const was = r.entry.*;
        const same = was.oid.eql(r.now.oid) and was.mode == r.now.mode and was.intent_to_add == r.now.intent_to_add;
        if (!same) if (index.cache_tree) |*tree| tree.invalidate(was.path);
        r.entry.* = r.now;
    }
};

// Every filesystem walk uses the same distinction: a vanished directory
// can be absent, but a directory that could not be read cannot be empty.
// The top is opened again, once a walk, so every level is a handle of its
// own.
fn openWalkDirectory(io: Io, wt: Io.Dir, path: []const u8) Error!?fs.OwnedDir {
    return fs.OwnedDir.init(disk_names.openDir(io, wt, if (path.len == 0) "." else path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    });
}

/// What a staging pass is limited to.
const AddScope = union(enum) {
    /// `AddOptions.paths`, none of them past a symbolic link or in a
    /// submodule (`refuseElsewhere`).
    named: ?*const pathspec.Pathspec,
    /// A path of the index and what is under it, wherever a link leads, as
    /// `git add --resolved` follows the paths it finds there.
    at: []const u8,

    /// The one path a walk may go straight to, `null` where it has to look
    /// for what is named.
    fn single(s: AddScope) ?[]const u8 {
        const paths = switch (s) {
            .at => |path| return path,
            .named => |named| named orelse return null,
        };
        if (paths.items.len != 1 or !paths.isExact()) return null;
        const path = paths.items[0].match;
        return if (path.len == 0 or path[path.len - 1] == '/') null else path;
    }

    /// Whether the file at `path`, or the submodule where `is_gitlink`, is
    /// the pass's to stage.
    fn names(s: AddScope, io: Io, path: []const u8, is_gitlink: bool) pathspec.MatchError!bool {
        return switch (s) {
            .named => |named| if (named) |paths| try paths.matchesEntry(io, path, is_gitlink) else true,
            .at => |top| isUnder(path, top),
        };
    }

    /// Whether the pass looks for files in `dir`, which ends in a `/` and
    /// of which the index has nothing.
    fn entersUntracked(s: AddScope, io: Io, dir: []const u8) pathspec.MatchError!bool {
        return switch (s) {
            .named => |named| if (named) |paths| try paths.entersUntracked(io, dir) else true,
            .at => true,
        };
    }

    /// Whether anything in the directory at `path` could be.
    fn reaches(s: AddScope, path: []const u8) bool {
        return switch (s) {
            .named => |named| if (named) |paths| paths.matchesDir(path) or paths.couldMatchUnder(path) else true,
            .at => true,
        };
    }
};

/// Refuse a pathspec past a symbolic link, or in a submodule of the index,
/// as `git add` refuses one before it stages anything (`parse_pathspec`'s
/// `PATHSPEC_SYMLINK_LEADING_PATH`, `die_path_inside_submodule`).
fn refuseElsewhere(io: Io, wt: Io.Dir, index: *const Index, paths: *const pathspec.Pathspec, refusal: ?*Refusal) Error!void {
    for (paths.items) |item| {
        var at: usize = 0;
        while (std.mem.findScalarPos(u8, item.match[0..item.nowildcard_len], at, '/')) |slash| : (at = slash + 1) {
            const above = item.match[0..slash];
            if (above.len == 0) continue;
            const entry: ?*const index_mod.Entry = index.find(above) orelse unmergedEntry(index, above);
            if (entry != null and entry.?.mode == .gitlink) {
                // `sub/` is the submodule itself.
                if (slash + 1 == item.match.len) break;
                if (refusal) |r| r.set(null, above);
                return error.UnsafePath;
            }
            const found = (try fs.statAt(io, wt, above)) orelse break;
            if (found.kind == .directory) continue;
            // A file where the directory was: nothing is under it.
            if (found.kind != .sym_link) break;
            if (refusal) |r| r.set(.beyond_symlink, above);
            return error.UnsafePath;
        }
    }
}

/// What a pathspec of an add may name besides a file on the disk.
const Nameable = struct {
    index: *const Index,
    /// The paths the walk took, one it could not read among them.
    met: ?*const std.StringHashMapUnmanaged(void) = null,
    fresh: []const index_mod.Entry = &.{},
};

/// Refuse a pathspec that names nothing, as `git add` dies on one before it
/// stages anything. One without a wildcard names what the disk has there,
/// ignored or not. A file a sparse directory stands for is not looked for,
/// nor by git.
fn refuseUnmatched(arena: Allocator, io: Io, wt: Io.Dir, among: Nameable, paths: *const pathspec.Pathspec, refusal: ?*Refusal) Error!void {
    const seen = try arena.alloc(pathspec.How, paths.items.len);
    var all = true;
    for (paths.items, seen) |item, *how| {
        how.* = if (item.exclude or item.match.len == 0 or (!item.glob and !item.icase and try isOnDisk(io, wt, item.match))) .exactly else .none;
        if (how.* == .none) all = false;
    }
    if (all) return;
    for (among.index.entries.items) |entry| _ = try paths.howSeen(io, entry.path, .{ .directory = entry.mode == .gitlink }, seen);
    if (among.met) |met| {
        var it = met.keyIterator();
        while (it.next()) |path| _ = try paths.howSeen(io, path.*, .{}, seen);
    }
    for (among.fresh) |entry| if (entry.mode == .gitlink) {
        _ = try paths.howSeen(io, try arena.print("{s}/", .{entry.path}), .{}, seen);
    };
    for (paths.items, seen) |item, how| if (how == .none) {
        if (refusal) |r| r.set(null, item.given);
        return error.PathspecUnmatched;
    };
}

/// Whether the working tree has `path`, a pathspec's: `dir/` is a directory
/// only, and one that leads out of the tree names nothing in it.
fn isOnDisk(io: Io, wt: Io.Dir, path: []const u8) Error!bool {
    const name = std.mem.trimEnd(u8, path, "/");
    if (name.len == 0 or path[0] == '/') return false;
    var parts = std.mem.splitScalar(u8, name, '/');
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return false;
    const found = (fs.statAt(io, wt, name) catch |err| switch (err) {
        // No file here can be called so, as `*.txt` on Windows.
        error.BadPathName, error.NameTooLong => return false,
        else => |e| return e,
    }) orelse return false;
    return name.len == path.len or found.kind == .directory;
}

const Walker = struct {
    gpa: Allocator,
    /// The conversions, and the filter processes, for the whole walk.
    conv: *convert.Session,
    /// Lives for the whole walk: the paths `seen` holds.
    arena: *std.heap.ArenaAllocator,
    /// Reset after every file, so one file's temporary bytes do not
    /// accumulate over three thousand of them.
    scratch: *std.heap.ArenaAllocator,
    io: Io,
    wt: aegis.own.Unowned(Io.Dir),
    index: *Index,
    /// The index's names under `core.ignoreCase`.
    folded: *FoldedNames,
    db: *Odb,
    options: AddOptions,
    outcome: *AddOutcome,
    seen: *std.StringHashMapUnmanaged(void),
    /// Entries for paths the index did not have, added in one sorted pass
    /// at the end. Their paths live in `arena`.
    fresh: *std.ArrayList(index_mod.Entry),
    /// Changes to entries the index has, made at the end too.
    restaged: *std.ArrayList(Restaged),
    /// The pack the blobs go into, where the caller asked for one.
    /// The pack new blobs go into, once there is one; `addAll` finishes it.
    filling: *?Odb.OpenPack,
    /// The pack git streams big files into, opened at the first one.
    streamed: *?Odb.OpenPack,
    /// New blobs this pass has written loose, for `NewBlobs.auto`.
    loose_new: u32 = 0,
    scope: AddScope,
    /// The entries whose removal this pass stages.
    changes: attributes.Behind.Changes = .{ .find = takenOut },

    /// The walk from `top`, a directory or one file: what a walk of the
    /// whole tree does on reaching it, under the rules of every directory on
    /// the way down, and nothing where the walk would not have reached it.
    fn walkTo(w: *Walker, top: []const u8) Error!void {
        const ignore_mark = if (w.options.rules.ignore) |rules| rules.mark() else null;
        defer if (ignore_mark) |mark| w.options.rules.ignore.?.popTo(mark);
        defer if (w.options.rules.attrs) |attrs| attrs.popTo(1);
        var depth: u32 = 0;
        var at: usize = 0;
        while (true) : (depth += 1) {
            const dir_path = top[0..at -| 1];
            if (w.options.rules.ignore) |rules| try ignore.addDirectory(rules, w.io, w.options.rules.from(w.wt.get()), dir_path);
            if (w.options.rules.attrs) |attrs| try attrs.addDirectory(w.io, w.options.rules.from(w.wt.get()), dir_path, depth);
            const slash = std.mem.findScalarPos(u8, top, at, '/');
            const path = if (slash) |s| top[0..s] else top;
            const found = (try fs.statAt(w.io, w.wt.get(), path)) orelse return;
            if (slash) |s| {
                if (!try w.leadsOn(path, found)) return;
                at = s + 1;
                continue;
            }
            return switch (found.kind) {
                .directory => w.enterDirectory(path, depth, found),
                .sym_link, .file => w.stageFile(path, found),
                else => {},
            };
        }
    }

    /// Whether a walk goes through `path`, above the one asked for: past a
    /// link, or into a submodule, only for `AddScope.at`.
    fn leadsOn(w: *Walker, path: []const u8, found: fs.Entry) Error!bool {
        switch (found.kind) {
            .directory => {},
            .sym_link => return w.scope == .at,
            // A file where the directory was: nothing is under it.
            else => return false,
        }
        const entry: ?*const index_mod.Entry = w.index.find(path) orelse unmergedEntry(w.index, path);
        if (entry != null and entry.?.mode == .gitlink) return w.scope == .at;
        if (w.index.hasDirectory(path)) return true;
        const spelled = try w.folded.find(path);
        if (spelled.gitlink) return w.scope == .at;
        if (spelled.directory != null) return true;
        if (w.excluded(path, .dir)) return false;
        return !try gitlink.isRepository(w.gpa, w.io, w.wt.get(), path);
    }

    /// Take the files and submodules the disk spells in another case than
    /// the index, which are the same under `core.ignoreCase`: the walk
    /// passes them by, and each is looked for by its entry's name, which it
    /// keeps, as git's refresh of an index asks for each.
    fn takeSpelledOtherwise(w: *Walker) Error!void {
        const rules = w.options.rules;
        if (!rules.ignore_case) return;
        defer if (rules.attrs) |attrs| attrs.leave();
        for (w.index.items()) |entry| {
            if (unwatched(entry) or entry.isSparseDirectory() or w.seen.contains(entry.path)) continue;
            if (!try w.scope.names(w.io, entry.path, entry.mode == .gitlink)) continue;
            try w.io.checkCancel();
            const found = (try fs.statAt(w.io, w.wt.get(), entry.path)) orelse continue;
            if (w.scope != .at and try notDirectoryAbove(w.io, w.wt.get(), entry.path) != null) continue;
            switch (found.kind) {
                .directory => if (entry.mode == .gitlink) try w.enterDirectory(entry.path, 0, found),
                .sym_link, .file => {
                    if (rules.attrs) |attrs| try attrs.enter(w.io, rules.from(w.wt.get()), entry.path);
                    try w.stageFile(entry.path, found);
                },
                else => {},
            }
        }
    }

    /// Whether the sparse patterns leave `path` out, asked of it as of a
    /// file, a submodule too, as git's `path_in_sparse_checkout` is.
    fn outside(w: *const Walker, path: []const u8) bool {
        return !w.options.sparse and sparse.leavesOut(w.options.rules.sparse, path);
    }

    /// `outside` for a repository the index has nothing for, which git asks
    /// of as `sub/`: the patterns answer as for a file in it.
    fn repositoryOutside(w: *const Walker, path: []const u8) Allocator.Error!bool {
        if (w.options.sparse or w.options.rules.sparse == null) return false;
        const inside = try w.gpa.print("{s}/-", .{path});
        defer w.gpa.free(inside);
        return w.outside(inside);
    }

    /// Whether the rules leave out `path`, by its own name or a directory
    /// above it: one the index has files under is walked all the same.
    fn excluded(w: *Walker, path: []const u8, kind: ignore.Kind) bool {
        const rules = w.options.rules.ignore orelse return false;
        return rules.matchPath(path, kind).excluded;
    }

    fn walk(w: *Walker, dir_path: []const u8, depth: u32) Error!void {
        if (depth > w.db.maxTreeDepth()) return error.TreeTooDeep;
        var opened = (try openWalkDirectory(w.io, w.wt.get(), dir_path)) orelse return;
        defer opened.deinit(w.io);
        const dir = opened.borrow().*;

        const ignore_mark = if (w.options.rules.ignore) |rules| rules.mark() else null;
        if (w.options.rules.ignore) |rules| try ignore.addOpened(rules, w.io, dir, dir_path, w.options.rules.behind);
        defer if (ignore_mark) |at| w.options.rules.ignore.?.popTo(at);
        if (w.options.rules.attrs) |attrs| try attrs.addDirectory(w.io, w.options.rules.from(w.wt.get()), dir_path, depth);
        defer if (w.options.rules.attrs) |attrs| attrs.popTo(depth + 1);

        // The entries are collected first so the directory handle is not held
        // open across the work each one causes, which matters on Windows. The
        // stat comes with the name where the platform has a call that gives
        // both, and from a stat of its own where it does not.
        var entries: std.ArrayList(Found) = .empty;
        defer {
            for (entries.items) |e| w.gpa.free(e.name);
            entries.deinit(w.gpa);
        }
        var scan = try dir_scan.Scan.init(w.gpa, w.io, dir, .{ .precompose = w.options.rules.precompose_unicode });
        defer scan.deinit();
        while (try scan.next()) |item| {
            if (w.folded.isDotGit(item.name)) continue;
            const name = try w.gpa.dupe(u8, item.name);
            errdefer w.gpa.free(name);
            try entries.append(w.gpa, .{ .name = name, .entry = item.entry });
        }
        // Unique: a directory holds a name once.
        std.mem.sortUnstable(Found, entries.items, {}, lessThanFound);

        for (entries.items) |e| {
            // A step is one file: its stat came with the scan, and an
            // unchanged one reads nothing more.
            try w.io.checkCancel();
            const path = if (dir_path.len == 0)
                try w.gpa.dupe(u8, e.name)
            else
                try w.gpa.print("{s}/{s}", .{ dir_path, e.name });
            defer w.gpa.free(path);

            switch (e.entry.kind) {
                .directory => if (w.scope.reaches(path)) try w.enterDirectory(path, depth, e.entry),
                .sym_link, .file => if (try w.scope.names(w.io, path, false)) try w.stageFile(path, e.entry),
                // A socket, a fifo or a device is not something a tree can
                // hold, and git skips it silently.
                else => {},
            }
        }
    }

    fn enterDirectory(w: *Walker, path: []const u8, depth: u32, found: fs.Entry) Error!void {
        // A gitlink's directory is a submodule's, whatever it holds: nothing
        // in it is walked, and what is staged for it is the commit its
        // repository has checked out, which is git's `add -A`. One nobody
        // populated, or whose `HEAD` names nothing, stays as recorded.
        if (w.index.find(path)) |entry| {
            if (entry.mode == .gitlink) {
                if (!try w.scope.names(w.io, path, true)) return;
                try w.markSeen(path);
                if (unwatched(entry.*) or w.outside(path)) return;
                const checked_out = (w.checkedOut(path) catch |err| switch (err) {
                    error.ObjectFormatMismatch => return w.skipFile(path, err),
                    else => |e| return e,
                }) orelse {
                    w.outcome.unchanged += 1;
                    return;
                };
                if (checked_out.eql(entry.oid)) {
                    w.outcome.unchanged += 1;
                    return;
                }
                try w.restage(entry, checked_out, .gitlink, found.stat);
                w.outcome.modified += 1;
                w.outcome.gitlinks_moved += 1;
                return;
            }
        }
        // A directory the index has files under is walked like any other,
        // even when it holds a `.git` of its own: git descends into it too.
        if (!w.index.hasDirectory(path)) {
            // An excluded directory is not entered at all, so a negation
            // inside it cannot bring anything back — which is git's rule.
            const conflict = unmergedEntry(w.index, path);
            if (conflict == null) {
                const spelled = try w.folded.find(path);
                // `takeSpelledOtherwise` has the submodule by its own name.
                if (spelled.gitlink) return;
                if (spelled.directory != null) return w.walk(path, depth + 1);
                if (w.excluded(path, .dir)) return;
            }
            // A conflicted submodule's directory is a submodule's still:
            // with no commit checked out in it the conflict has no
            // resolution to stage, and its stages are not a deletion.
            const submodule = conflict != null and conflict.?.mode == .gitlink;
            // git asks for one the index does not have as `sub/`, which
            // `sub/*` names too (`treat_directory`).
            const as_directory = try w.gpa.print("{s}/", .{path});
            defer w.gpa.free(as_directory);
            if (submodule or try gitlink.isRepository(w.gpa, w.io, w.wt.get(), path)) {
                if (try w.scope.names(w.io, as_directory, false)) try w.stageRepository(path, found);
                return;
            }
            if (!try w.scope.entersUntracked(w.io, as_directory)) return;
        }
        try w.walk(path, depth + 1);
    }

    /// A repository inside the working tree that the index has nothing for,
    /// or a conflict, is staged as git's `add -A` stages it: a gitlink to
    /// the commit it has checked out, its directory never walked.
    fn stageRepository(w: *Walker, path: []const u8, found: fs.Entry) Error!void {
        _ = readable(path, w.options.rules.protect) catch {
            w.outcome.unsafe_paths += 1;
            return;
        };
        try w.markSeen(path);
        if (unmergedEntry(w.index, path) != null) {
            if (w.outside(path)) return;
        } else if (try w.repositoryOutside(path)) {
            w.outcome.outside_sparse += 1;
            return;
        }
        const checked_out = (w.checkedOut(path) catch |err| switch (err) {
            error.ObjectFormatMismatch => return w.skipFile(path, err),
            else => |e| return e,
        }) orelse {
            if (w.options.refusal) |r| r.set(null, path);
            return w.skipFile(path, error.NoCommitCheckedOut);
        };
        var added: index_mod.Entry = .{
            .path = try w.arena.allocator().dupe(u8, path),
            .oid = checked_out,
            .mode = .gitlink,
        };
        w.options.rules.fillStat(&added, found.stat);
        try w.fresh.append(w.gpa, added);
        w.outcome.added += 1;
        w.outcome.nested_repositories += 1;
    }

    /// The commit the repository at `path` has checked out, for a gitlink to
    /// record, or `null` where it has none. One named with another hash than
    /// this repository's objects is refused: no index can hold it.
    fn checkedOut(w: *Walker, path: []const u8) Error!?Oid {
        const commit = (try gitlink.head(w.gpa, w.io, w.wt.get(), path)) orelse return null;
        if (commit.kind == w.db.objectFormat()) return commit;
        if (w.options.refusal) |r| r.set(null, path);
        return error.ObjectFormatMismatch;
    }

    /// Remember that a path is still in the working tree, so the deletion
    /// pass does not stage its removal. The copy lives in the walk's arena
    /// because the caller's buffer does not outlive the iteration.
    fn markSeen(w: *Walker, path: []const u8) Error!void {
        const owned = try w.arena.allocator().dupe(u8, path);
        try w.seen.put(w.gpa, owned, {});
    }

    /// A `.gitattributes` or `.gitignore` this pass takes out of the index,
    /// or makes a link in it, says nothing of what is added with it, as git
    /// has it out of the index by then.
    fn takenOut(node: *const attributes.Behind.Changes, io: Io, path: []const u8) attributes.Error!?attributes.Behind.Change {
        const w: *const Walker = @alignCast(@fieldParentPtr("changes", node)); // takenOut is installed only on a Walker's node
        const entry: *const index_mod.Entry = w.index.find(path) orelse unmergedEntry(w.index, path) orelse return null;
        if (unwatched(entry.*) or w.outside(path)) return null;
        const named = w.scope.names(io, path, false) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.OutOfMemory => return error.OutOfMemory,
            // The pass asks the same when it comes to the path, and tells it.
            else => return null,
        };
        if (!named) return null;
        const found = fs.statAt(io, w.wt.get(), path) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            // There, and closed to this process: it stays as it is.
            else => return null,
        };
        if (found) |there| if (there.kind != .directory) return if (there.kind == .sym_link) .gone else null;
        return if (w.options.stage_deletions) .gone else null;
    }

    /// The paths of the entries, at any stage, whose file the walk was to
    /// meet and did not: their removal is to be staged.
    fn gone(w: *const Walker, arena: Allocator) Error![]const []const u8 {
        var paths: std.ArrayList([]const u8) = .empty;
        for (w.index.items()) |entry| {
            if (unwatched(entry) or entry.isSparseDirectory() or w.seen.contains(entry.path) or w.outside(entry.path)) continue;
            if (!try w.scope.names(w.io, entry.path, entry.mode == .gitlink)) continue;
            try paths.append(arena, try arena.dupe(u8, entry.path));
        }
        return paths.items;
    }

    /// Give each new entry the name it joins the index under: in the
    /// directories the index spells in another case, once those `leaving`
    /// have left it and those before it have joined, as git adds one file
    /// after the other.
    fn nameFresh(w: *Walker, leaving: []const []const u8) Allocator.Error!void {
        if (!w.options.rules.ignore_case or w.fresh.items.len == 0) return;
        const arena = w.arena.allocator();
        var left: std.StringHashMapUnmanaged(void) = .empty;
        for (leaving) |path| try left.put(arena, path, {});
        var names: FoldedNames = .{ .gpa = w.gpa, .index = w.index, .fold = true, .leaving = &left };
        defer names.deinit();
        std.mem.sortUnstable(index_mod.Entry, w.fresh.items, {}, struct {
            fn before(_: void, a: index_mod.Entry, b: index_mod.Entry) bool {
                return std.mem.lessThan(u8, a.path, b.path);
            }
        }.before);
        for (w.fresh.items) |*entry| {
            // A conflict is resolved under the name its stages have.
            if (unmergedEntry(w.index, entry.path) == null) entry.path = try names.joining(arena, entry.path);
        }
    }

    fn restage(w: *Walker, entry: *index_mod.Entry, oid: Oid, mode: object.Mode, stat: fs.Stat) Error!void {
        var now = entry.*;
        now.oid = oid;
        now.mode = mode;
        now.intent_to_add = false;
        w.options.rules.fillStat(&now, stat);
        try w.restaged.append(w.gpa, .{ .entry = entry, .now = now });
    }

    fn stageFile(w: *Walker, path: []const u8, found: fs.Entry) Error!void {
        const tracked = w.index.find(path);
        // A conflicted path is in the index, at its stages, and is added
        // whatever the ignore rules say.
        const conflicted = tracked == null and unmergedEntry(w.index, path) != null;
        if (tracked == null) {
            if (!conflicted) {
                // `takeSpelledOtherwise` has the file by its entry's name.
                if ((try w.folded.find(path)).entry != null) return;
                if (w.excluded(path, .file)) return;
            }
        } else if (unwatched(tracked.?.*)) {
            try w.markSeen(path);
            return;
        }
        const checked = readable(path, w.options.rules.protect) catch {
            w.outcome.unsafe_paths += 1;
            return;
        };
        try w.markSeen(path);
        if (w.outside(path)) {
            if (tracked == null and !conflicted) w.outcome.outside_sparse += 1;
            return;
        }

        const mode = w.options.rules.modeOnDisk(found, if (tracked) |entry| entry.mode else null);

        if (tracked) |entry| {
            const racy = w.index.isRacy(entry.*);
            if (!racy and !entry.intent_to_add and
                entry.mode == mode and
                entry.matchesStat(found.stat, w.options.rules.statCompare()))
            {
                w.outcome.unchanged += 1;
                return;
            }
            if (racy) w.outcome.racy_checked += 1;
        }

        const read = w.readForAdd(checked, found) catch |err| {
            try w.skipFile(path, err);
            return;
        };
        const blob = w.store(checked, read) catch |err| switch (err) {
            error.CollisionAttack => {
                try w.skipFile(path, err);
                return;
            },
            // A failed object write, especially halfway through a pack,
            // cannot be recovered by passing over a working-tree file.
            else => return err,
        };
        w.outcome.hashed += 1;

        if (tracked) |entry| {
            if (entry.oid.eql(blob) and entry.mode == mode) {
                // The content did not change after all; refresh the stat so
                // the next call takes the shortcut.
                try w.restage(entry, blob, mode, found.stat);
                w.outcome.unchanged += 1;
                return;
            }
        }

        if (tracked) |entry| {
            try w.restage(entry, blob, mode, found.stat);
            w.outcome.modified += 1;
        } else {
            var added: index_mod.Entry = .{
                .path = try w.arena.allocator().dupe(u8, path),
                .oid = blob,
                .mode = mode,
            };
            w.options.rules.fillStat(&added, found.stat);
            try w.fresh.append(w.gpa, added);
            w.outcome.added += 1;
        }
    }

    fn skipFile(w: *Walker, path: []const u8, err: Error) Error!void {
        // Cancellation and allocation failure stop the operation even when
        // individual files may be passed over, and so does a filter process
        // that does not speak the protocol, which is no one file's failure
        // and which git dies on.
        if (!w.options.ignore_errors) return err;
        switch (err) {
            error.Canceled, error.OutOfMemory, error.FilterReply, error.FilterCapability => return err,
            else => {},
        }
        if (w.options.error_report) |report| try report.record(path, err);
        w.outcome.skipped_errors += 1;
    }

    /// A file's blob as it is stored, or, where git streams it into a pack
    /// (`streamsIn`), that it is read in pieces as it is stored.
    const Read = union(enum) { bytes: []const u8, streamed };

    fn readForAdd(w: *Walker, checked: safe_path.Checked, found: fs.Entry) Error!Read {
        const path = checked.bytes;
        _ = w.scratch.reset(.retain_capacity);
        const a = w.scratch.allocator();

        if (found.kind == .sym_link) {
            var buf: [input.max_link_len]u8 = undefined;
            return .{ .bytes = try a.dupe(u8, try input.link(w.io, w.wt.get(), path, &buf)) };
        }

        if (w.options.rules.attrs) |attrs| {
            const applied = try attrs.lookup(a, path, .file);
            if (try streamsIn(w.options.rules.big_file_bytes, found, .{ .session = w.conv, .path = path, .applied = applied })) return .streamed;
            const converted = try w.conv.toGitFile(a, .{ .path = path, .size = found.size, .applied = applied }, .{ .storing = .store });
            if (converted.irreversible) switch (w.options.rules.core.safecrlf) {
                .false => {},
                .true => return error.IrreversibleConversion,
                .warn => w.outcome.safecrlf_warnings += 1,
            };
            return .{ .bytes = converted.bytes };
        }
        if (try streamsIn(w.options.rules.big_file_bytes, found, null)) return .streamed;
        return .{ .bytes = try fs.readFileSized(a, w.io, w.wt.get(), path, .{ .size = found.size, .max_bytes = 1 << 31 }) };
    }

    /// Put a blob where this pass puts them: a streamed one into the pack
    /// for those, unless every blob goes into one.
    fn store(w: *Walker, path: safe_path.Checked, read: Read) Error!Oid {
        const bytes = switch (read) {
            .bytes => |bytes| bytes,
            .streamed => {
                const open = w.filling.* orelse blk: {
                    if (w.streamed.* == null) w.streamed.* = try w.db.beginPack(w.io, streamedPackOptions(w.db));
                    break :blk w.streamed.*.?;
                };
                return writeFileInto(w.io, w.wt.get(), w.db, open, path);
            },
        };
        if (w.filling.*) |open| return w.db.writeInto(w.io, open, .blob, bytes);
        const written = w.db.stats.loose_written;
        const oid = try w.db.write(w.io, .blob, bytes);
        if (w.db.stats.loose_written != written) w.loose_new += 1;
        if (w.options.new_blobs == .auto and w.loose_new >= NewBlobs.unpack_limit) {
            w.filling.* = try w.db.beginPack(w.io, w.options.pack);
        }
        return oid;
    }
};

/// The conversion a file would meet on its way in: its path, its
/// attributes, and the session that knows the drivers and settings.
pub const Conversion = struct { session: *convert.Session, path: []const u8, applied: attributes.Attributes };

/// Whether git reads the file `found` in pieces to store or name it, never
/// whole (`index_fd`): a regular file past `threshold`
/// (`core.bigFileThreshold`) that nothing converts on its way in.
/// `conversion` is null where the caller reads no attributes.
pub fn streamsIn(threshold: aegis.units.Bytes(u64), found: fs.Entry, conversion: ?Conversion) Error!bool {
    if (aegis.units.Bytes(u64).fromRaw(found.size).compare(threshold) != .gt) return false;
    return namedInPieces(found, conversion);
}

/// Whether the name the file `found` is stored under is that of its bytes as
/// they are: a regular file that nothing converts on its way in. `hashFile`
/// gives it, and the file is never held whole, whatever its size. A caller
/// that wants the bytes too asks `streamsIn`.
pub fn namedInPieces(found: fs.Entry, conversion: ?Conversion) Error!bool {
    if (found.kind != .file) return false;
    const c = conversion orelse return true;
    return !try c.session.wouldConvertToGit(c.path, c.applied);
}

/// The name the file at `path` has as a blob, hashed as it is read, as
/// git's `index_fd` names a file it streams: its length the opened file's,
/// so a file that changes as it is read is named as no blob.
pub fn hashFile(io: Io, wt: Io.Dir, kind: hash.Kind, path: safe_path.Checked) Error!Oid {
    const file = try wt.openFile(io, path.bytes, .{});
    defer file.close(io);
    const size = (try file.stat(io)).size;
    var buffer: [64 * 1024]u8 = undefined;
    var reader = input.fileReader(io, file, &buffer);
    var hasher: hash.Hasher = .init(kind);
    hasher.updateHeader("blob", size);
    var left = size;
    while (left != 0) {
        const piece = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return reader.err.?,
        };
        const n: usize = @intCast(@min(piece.len, left));
        hasher.update(piece[0..n]);
        reader.interface.toss(n);
        left -= n;
    }
    return hasher.final();
}

/// Write the file at `path` into `filling` as a blob read in pieces, as
/// git's add streams a file past `core.bigFileThreshold` into a pack
/// (`index_blob_bulk_checkin`): its length the opened file's, and taken
/// back out where the database or the pack holds it already.
pub fn writeFileInto(io: Io, wt: Io.Dir, db: *Odb, filling: Odb.OpenPack, path: safe_path.Checked) Error!Oid {
    const file = try wt.openFile(io, path.bytes, .{});
    defer file.close(io);
    const size = (try file.stat(io)).size;
    var buffer: [64 * 1024]u8 = undefined;
    var reader = input.fileReader(io, file, &buffer);
    return db.writeIntoFrom(io, filling, &reader.interface, .{ .type = .blob, .size = size }) catch |err| switch (err) {
        error.ReadFailed => reader.err.?,
        else => |e| e,
    };
}

/// How git's add writes the pack it streams big files into
/// (`stream_blob_to_pack`): each object whole, deflated at the pack's
/// compression, with a version 2 index and no reverse index.
pub fn streamedPackOptions(db: *Odb) odb_mod.PackOptions {
    var options = db.packOptions();
    options.delta = .none;
    options.index_version = 2;
    options.reverse_index = false;
    return options;
}

/// The mode a file on the disk is staged with, as git's `ce_mode_from_stat`
/// gives it: without `core.symlinks` a file where the index has a link is
/// the link, written as a file; without `core.fileMode` the index's
/// executable bit is kept, there being none on the disk to read.
/// A working tree's files beside the index entries that record them: the
/// objects those name, how a file is converted, and the rules it is read
/// by.
/// `path`, the index's or a tree's, as the working tree is read at it:
/// held to git's `verify_path` for a stored path, so no read leaves the
/// working tree or reaches a repository's own files, and to the length a
/// path has on this system. What a checkout
/// creates is held to the working tree's rules instead.
pub fn readable(path: []const u8, protect: safe_path.Protect) Error!safe_path.Checked {
    if (disk_names.tooLong(path)) return error.UnsafePath;
    return safe_path.checked(path, .{ .use = .stored, .protect = protect }) catch error.UnsafePath;
}

pub const Tracked = struct {
    pub const Error = ErrorNamespace.Error;

    io: Io,
    wt: aegis.own.Unowned(Io.Dir),
    index: *const Index,
    db: *Odb,
    conv: *convert.Session,
    rules: Rules,

    /// git's `ie_match_stat` with no options: whether the file `found` at
    /// `path` is what `entry` records -- of its kind and mode, its stat
    /// matching, and where the stat cannot vouch for it (the racy case) its
    /// content as it would be stored. An intent to add matches nothing.
    pub fn matches(t: Tracked, a: Allocator, entry: index_mod.Entry, path: safe_path.Checked, found: fs.Entry) Self.Error!bool {
        if (entry.intent_to_add) return false;
        if (entry.mode != t.rules.modeOnDisk(found, entry.mode)) return false;
        return t.sameContent(a, entry, path, found);
    }

    /// Whether a file of the entry's mode holds what the entry records: its
    /// stat, or where that cannot vouch for it, its content. One of another
    /// length does not (`resized`), and neither does one that is converted
    /// on its way in and is longer than the 2 GiB a conversion reads.
    pub fn sameContent(t: Tracked, a: Allocator, entry: index_mod.Entry, path: safe_path.Checked, found: fs.Entry) Self.Error!bool {
        if (!holdsContent(found)) return false;
        if (!t.index.isRacy(entry) and entry.matchesStat(found.stat, t.rules.statCompare())) return true;
        if (resized(entry, found)) return false;
        // The stat says it may have changed; the content says whether it
        // did. This is the racy rule doing its work.
        if (try namedInPieces(found, try t.conversion(a, path))) return (try hashFile(t.io, t.wt.get(), t.db.objectFormat(), path)).eql(entry.oid);
        const content = t.storedBytes(a, path, found) catch |err| switch (err) {
            error.StreamTooLong => return false,
            else => |e| return e,
        };
        return hash.Hasher.object(t.db.objectFormat(), "blob", content).eql(entry.oid);
    }

    /// Whether git reads the file `found` at `path` in pieces to store it
    /// (`streamsIn`).
    fn streams(t: Tracked, a: Allocator, path: safe_path.Checked, found: fs.Entry) ErrorNamespace.Error!bool {
        return streamsIn(t.rules.big_file_bytes, found, try t.conversion(a, path));
    }

    /// What the file at `path` would meet on its way in, `null` where no
    /// attributes are read.
    fn conversion(t: Tracked, a: Allocator, path: safe_path.Checked) ErrorNamespace.Error!?Conversion {
        const attrs = t.rules.attrs orelse return null;
        return .{ .session = t.conv, .path = path.bytes, .applied = try attrs.lookup(a, path.bytes, .file) };
    }

    /// What `path` would be stored as: a symlink's target, a file's bytes
    /// through its clean filter, encoding, line endings and `ident`, as
    /// git's `diff_populate_filespec` reads a working-tree file.
    pub fn storedBytes(t: Tracked, a: Allocator, path: safe_path.Checked, found: fs.Entry) Self.Error![]const u8 {
        if (found.kind == .sym_link) {
            var buf: [input.max_link_len]u8 = undefined;
            return a.dupe(u8, try input.link(t.io, t.wt.get(), path.bytes, &buf));
        }
        if (t.rules.attrs) |attrs| {
            const applied = try attrs.lookup(a, path.bytes, .file);
            return (try t.conv.toGitFile(a, .{ .path = path.bytes, .size = found.size, .applied = applied }, .{ .storing = .hash_only })).bytes;
        }
        return input.file(t.io, t.wt.get(), path.bytes, a, .blob);
    }
};

/// Whether what was found at a path is something a tree can hold: a file or
/// a symbolic link. A FIFO, a socket or a device is not: git lists none, takes
/// one in a tracked file's place for a change, and opens neither, since a
/// FIFO is not open until someone writes to it.
fn holdsContent(found: fs.Entry) bool {
    return found.kind == .file or found.kind == .sym_link;
}

/// Whether the length of the file `found` says by itself that it is not the
/// one `entry` records, as git's `ie_modified` takes it: whatever its line
/// endings or a filter make of it, the file was written since. A recorded
/// length of zero says nothing: a write of the index leaves it for a racy
/// entry whose content is to be looked at.
fn resized(entry: index_mod.Entry, found: fs.Entry) bool {
    return entry.stat.size != 0 and entry.stat.size != found.stat.size;
}

/// One entry of a directory, kept while the rest of it is read.
const Found = struct {
    name: []const u8,
    entry: fs.Entry,
};

fn lessThanFound(_: void, a: Found, b: Found) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

/// Build the tree the index describes, through the cache tree, and return
/// its name.
///
/// A cache-tree node that is still valid is used as it stands: no directory
/// under it is rebuilt and no tree object is written for it. That is the
/// difference between a warm call and a cold one.
pub fn writeTree(gpa: Allocator, io: Io, index: *Index, db: *Odb) Self.Error!Oid {
    return writeTreeInto(gpa, io, index, db, null);
}

/// `writeTree`, with the tree objects it writes going into a pack the
/// database is filling, when one is given.
pub fn writeTreeInto(gpa: Allocator, io: Io, index: *Index, db: *Odb, filling: ?Odb.OpenPack) Self.Error!Oid {
    _ = gpa;
    const tree = try index.cacheTree();
    const oid = try tree.rebuildInto(io, index.entries.items, db, filling);
    try db.syncBatch(io);
    return oid;
}

/// One path's difference between two of the three views.
pub const Change = enum {
    unmodified,
    added,
    modified,
    deleted,
    /// A file became a symlink, or a symlink a file, or a gitlink appeared.
    type_changed,
    /// Present in the working tree and in no index entry.
    untracked,
    /// Present in the working tree and excluded by an ignore rule.
    ignored,
    /// Under this path from `StatusEntry.source`, which is gone from that
    /// side: what `worktree.renames.find` finds among the staged changes,
    /// or among the working tree's.
    renamed,
    /// Under this path as a copy of `StatusEntry.source`.
    copied,
};

/// One path's status.
pub const StatusEntry = struct {
    /// Owned by the `Status`. A directory reported whole ends in `/`, as
    /// git prints it: a repository inside the working tree, an untracked
    /// directory under `Untracked.normal`, an ignored one.
    path: []const u8,
    /// HEAD against the index.
    staged: Change,
    /// The index against the working tree.
    unstaged: Change, // a comparison's answer, computed once and read; no lifecycle
    /// Set when the path has entries at stages 1 to 3.
    conflicted: bool = false,
    /// Where a `renamed` or `copied` path came from, and how alike the two
    /// are, in percent.
    source: ?[]const u8 = null,
    score: u8 = 0,
    /// Set when the path is a gitlink in `HEAD` or in the index: the path is
    /// a submodule, and this is what its working tree holds. It is the `S<c><m><u>` field of
    /// `git status --porcelain=v2`, where every other path has `N...`.
    submodule: ?SubmoduleState = null,
    /// For a file the index holds as an intent to add, when
    /// `StatusOptions.added_content` asks: what the working tree holds
    /// there. `null` for a file longer than a conversion reads, and for a
    /// FIFO, a socket or a device (`status`).
    added: ?Added = null,
    /// For a tracked path whose file in the working tree is not the index's,
    /// when `StatusOptions.changed_content` asks: what that file holds. Read
    /// once, so the name is that of the content beside it. `null` where there
    /// is no file, for a submodule, for a file longer than a conversion
    /// reads, and for a FIFO, a socket or a device (`status`).
    changed: ?Changed = null,

    /// A working-tree file as it would be stored: its mode, its bytes
    /// through the clean filter and line endings, and the blob they make.
    pub const Added = struct { mode: object.Mode, oid: Oid, bytes: []const u8 };

    /// A working-tree file as it would be stored.
    pub const Changed = struct {
        mode: object.Mode,
        oid: Oid,
        content: Content,

        pub const Content = union(enum) {
            /// A symlink's target, or a file's bytes through the clean
            /// filter, encoding, line endings and `ident`. The `Status` owns
            /// them.
            bytes: []const u8,
            /// The size of a file past `core.bigFileThreshold` that nothing
            /// converts, which is named as it is read and never held.
            large: u64,
        };
    };
};

/// What a submodule's working tree holds, as its superproject's status sees
/// it.
///
/// Any of the three makes the gitlink modified in the working tree, which
/// is the ` M` that `git status --porcelain` prints for all three alike.
pub const SubmoduleState = struct {
    /// Its `HEAD` is another commit than the one the index records.
    new_commits: bool = false,
    /// It has tracked changes, staged or not, or a submodule of its own
    /// does.
    modified_content: bool = false,
    /// It has untracked files, or a submodule of its own does.
    untracked_content: bool = false,

    /// Whether none of the three holds.
    pub fn isClean(s: SubmoduleState) bool {
        return !s.new_commits and !s.modified_content and !s.untracked_content;
    }
};

/// One move a checkout asks of a submodule: git's `submodule_move_head`,
/// its working tree and index taken from the commit `from` to the commit
/// `to`, its `HEAD` detached at `to`.
pub const SubmoduleMove = struct {
    /// Relative to the superproject's working tree.
    path: []const u8,
    from: From,
    /// `null` takes the submodule away: its `.git` file and, once empty,
    /// its directory go.
    to: ?Oid,
    /// `SUBMODULE_MOVE_HEAD_FORCE`: the submodule's own changes are
    /// overwritten, as `read-tree --reset` overwrites them, and its index
    /// is not asked to be clean.
    force: bool,
    /// `SUBMODULE_MOVE_HEAD_DRY_RUN`: only whether the move would go
    /// through, as `read-tree -n` answers it. Nothing is written.
    dry_run: bool = false,

    pub const From = union(enum) {
        /// Nothing: the submodule's working tree is made, from its
        /// repository in the superproject's `modules`.
        none,
        /// Its `HEAD`.
        head,
        /// This commit, as the superproject's index records it.
        commit: Oid,
    };
};

/// How a checkout moves the submodules it changes, as git does under
/// `--recurse-submodules`. Without one a gitlink is an empty directory to
/// the working tree, and a submodule's own checkout is left where it is.
///
/// The working-tree layer cannot open another repository, so the moves go
/// through here; `submodule.Mover` makes them the way git does, a
/// submodule's own submodules with them. A move that cannot be made is
/// `error.SubmoduleNotUpdated`, and the mover says which and why.
///
/// An interface its implementation holds, as `std.Io.Writer` is one.
pub const SubmoduleMover = struct {
    vtable: *const VTable,

    pub const VTable = struct {
        move: *const fn (mover: *SubmoduleMover, io: Io, move: SubmoduleMove) Error!void,
    };

    /// Make `move`, or with `move.dry_run` say whether it would go through.
    pub fn move(m: *SubmoduleMover, io: Io, request: SubmoduleMove) Self.Error!void {
        return m.vtable.move(m, io, request);
    }
};

/// What `status` asks of a populated submodule.
///
/// The working-tree layer cannot open another repository — that is the
/// layer above it — so the question goes through here.
/// `submodule.StatusProbe` answers it the way git does: it opens the
/// submodule, honours `submodule.<name>.ignore` and `diff.ignoreSubmodules`,
/// and runs a status inside, recursively.
///
/// An interface its implementation holds, as `std.Io.Writer` is one.
pub const SubmoduleProbe = struct {
    vtable: *const VTable,
    /// Whether a gitlink whose index entry differs from `HEAD`'s is left out
    /// too. `--ignore-submodules=all` asks for that and no configured
    /// setting can: git always shows a staged submodule, so that one added
    /// by hand is not committed unseen.
    ignore_staged: bool = false,

    pub const VTable = struct {
        inspect: *const fn (probe: *SubmoduleProbe, io: Io, path: []const u8, recorded: Oid) Error!SubmoduleState,
    };

    /// What the submodule at `path` holds, against the commit the index
    /// records for it, already filtered by what the settings ignore.
    pub fn inspect(p: *SubmoduleProbe, io: Io, path: []const u8, recorded: Oid) Self.Error!SubmoduleState {
        return p.vtable.inspect(p, io, path, recorded);
    }
};

/// What `status` found, sorted by path.
pub const Status = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: std.heap.ArenaAllocator.State,
    entries: []StatusEntry,

    /// Release the result.
    pub fn deinit(s: *Status) void {
        var arena = s.arena.promote(s.gpa);
        arena.deinit();
        s.* = undefined;
    }

    /// Whether nothing differs anywhere, ignoring untracked and ignored
    /// paths.
    pub fn isClean(s: *const Status) bool {
        for (s.entries) |entry| {
            if (entry.conflicted) return false;
            if (entry.staged != .unmodified) return false;
            switch (entry.unstaged) {
                .unmodified, .untracked, .ignored => {},
                else => return false,
            }
        }
        return true;
    }

    /// The entry for `path`, or `null`.
    pub fn find(s: *const Status, path: []const u8) ?StatusEntry {
        for (s.entries) |entry| {
            if (std.mem.eql(u8, entry.path, path)) return entry;
        }
        return null;
    }
};

/// How `status` behaves.
pub const StatusOptions = struct {
    rules: Rules,
    /// The tree `HEAD` points at, or `null` on an unborn branch, against
    /// which every file of the index is added.
    head_tree: ?Oid,
    /// Whether to list untracked files. `all` is what
    /// `--untracked-files=all` asks for; `normal` reports a directory
    /// holding only untracked files once, by its name. Under either, a
    /// repository inside the working tree is one entry, `sub/`, and is
    /// never looked into.
    untracked: Untracked = .all,
    /// Whether to list ignored paths too, as `--ignored` does: under
    /// `normal` an ignored directory is one entry and so is an untracked
    /// one holding nothing but ignored files; under `all` every ignored
    /// file is its own. Nothing is listed under `Untracked.no`, which is
    /// git's rule.
    include_ignored: bool = false,
    /// How a populated submodule is looked into. Without one, a gitlink's
    /// working-tree state is its `HEAD` against the recorded commit and
    /// nothing else: no content is inspected and no ignore setting is read.
    submodules: ?*SubmoduleProbe = null,
    /// The permission to run the clean filters `rules.filters` names, which
    /// is how a filtered file whose stat changed is compared.
    programs: ?program.Programs,
    /// Where filters passed over are reported.
    filter_report: ?*filter.Report = null,
    /// The file monitor to ask what changed: `fsmonitor.configured` for
    /// git's hook, or the caller's own. A file it vouches for is taken as
    /// the index has it and not looked at, and a file found unchanged is
    /// vouched for from then on, in `index`, which the caller writes to
    /// keep it -- git writes it when `Index.fsmonitor_changed` says. With `untracked = .no` only the files it does not vouch for
    /// are looked at, and no directory is read.
    fsmonitor: ?fsmonitor.Source = null,
    /// Whether to keep `StatusEntry.added` for each file the index holds as
    /// an intent to add: the bytes `worktree.renames.find` pairs the working
    /// tree's deletions with, read as git's rename detection reads such a
    /// file (`diff_populate_filespec`, `hash_filespec`).
    added_content: bool = false,
    /// Whether to keep `StatusEntry.changed` for each tracked file the
    /// working tree holds another version of: the side `git diff` reads from
    /// the disk, under the name it has there.
    changed_content: bool = false,
    /// A tracked file whose stat changed and whose content did not.
    stat_only: StatOnly = .refresh,

    /// What `status` makes of a tracked file whose stat changed and whose
    /// content did not.
    pub const StatOnly = enum {
        /// Unchanged, its new stat put in `index` (`Index.stat_refreshed`)
        /// for the caller to write: `git status`, and `git diff` under
        /// `diff.autoRefreshIndex`, git's default.
        refresh,
        /// Modified, its content not read: `git diff-files`, and the names
        /// `git diff --name-status` lists under `diff.autoRefreshIndex=false`
        /// (`skip_stat_unmatch` off), where its patch is empty.
        report,

        /// `diff.autoRefreshIndex`, as `git diff` reads it: `refresh`
        /// unless it is false.
        pub fn configured(config: *const config_mod.Config) config_mod.ValueError!StatOnly {
            return if (try config.getBool("diff.autorefreshindex", true)) .refresh else .report;
        }
    };

    /// How much of an untracked directory `status` reports: nothing, the
    /// directory itself, or every file under it. These are what `git status`
    /// takes in `--untracked-files`.
    pub const Untracked = enum {
        no,
        normal,
        all,

        /// git's `parse_untracked_setting_name`, for `--untracked-files`
        /// and `status.showUntrackedFiles`: `no`, `normal` or `all`, or a
        /// boolean, `false` for `no` and `true` (or no value) for `normal`.
        /// `null` for anything else.
        pub fn parse(text: ?[]const u8) ?Untracked {
            const value = text orelse return .normal;
            // A value that is no boolean is read as one of the names, as git reads it.
            const on = config_mod.parseBool(value) catch return std.meta.stringToEnum(Untracked, value);
            return if (on) .normal else .no;
        }

        /// `status.showUntrackedFiles`, `normal` when it says nothing, as
        /// `git status` reads it. A mode git does not know is
        /// `error.InvalidUntrackedMode`, which git stops on.
        pub fn configured(config: *const config_mod.Config) error{InvalidUntrackedMode}!Untracked {
            const entry = config.find("status.showuntrackedfiles") orelse return .normal;
            return parse(entry.value) orelse error.InvalidUntrackedMode;
        }
    };
};

/// HEAD against the index against the working tree, as values.
///
/// Never as text: `XY path` is presentation, and a caller that wants it can
/// write two characters from these two enums.
///
/// A tracked file of another length than the index records is modified, and
/// is not read, as git has it: one whose line endings alone changed is among
/// them. (Under `StatusOptions.changed_content` such a file is read, and is
/// listed only where it would be stored as something else, as `git diff`
/// lists it.) A file that is converted on its way in, by a filter, its line
/// endings, its encoding or `ident`, is read whole, 2 GiB of it at most: a
/// longer one whose stat does not vouch for it is modified, and the other
/// files are reported as ever.
///
/// A FIFO, a socket or a device is never opened: in a tracked file's place it
/// is a change, and one the index has nothing for is not listed.
pub fn status(
    gpa: Allocator,
    io: Io,
    wt: Io.Dir,
    inputs: Inputs,
    options: StatusOptions,
) Self.Error!Status {
    const index = inputs.index;
    const db = inputs.db;
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_instance.deinit();
    const arena = arena_instance.allocator();

    var entries: std.array_hash_map.String(StatusEntry) = .empty;
    const head = try headSide(arena, io, index, db, options.head_tree);
    try recordStaged(arena, index, &head, options, &entries);
    try recordUnstaged(gpa, arena, io, wt, index, db, options, &entries);
    const out = try keepChanged(arena, index, &head.paths, &entries);
    return .{ .gpa = gpa, .arena = arena_instance.state, .entries = out };
}

/// HEAD as `status` compares the index with it: its files, the directories
/// nothing under which is staged, and the files of each sparse directory
/// whose tree is not HEAD's.
const HeadSide = struct {
    /// HEAD's files, except under the directories in `unchanged` and the
    /// sparse directories HEAD has the same tree for.
    paths: std.StringHashMapUnmanaged(TreeEntry) = .empty,
    /// Directories the cache tree holds as HEAD's own tree; "" is the root.
    unchanged: std.StringHashMapUnmanaged(void) = .empty,
    /// The files of the index's sparse directories that differ from HEAD's.
    expanded: std.StringHashMapUnmanaged(TreeEntry) = .empty,
};

/// HEAD against the index. A sparse directory is a tree: where HEAD has the
/// same tree there, nothing under it differs and neither side is flattened;
/// where it does not, its files are flattened out of the index's tree and
/// compared one by one, as a full index would be.
fn headSide(arena: Allocator, io: Io, index: *const Index, db: *Odb, head_tree: ?Oid) Error!HeadSide {
    var head: HeadSide = .{};
    var sparse_dirs: std.StringHashMapUnmanaged(Oid) = .empty;
    for (index.entries.items) |entry| {
        if (entry.isSparseDirectory()) try sparse_dirs.put(arena, entry.path[0 .. entry.path.len - 1], entry.oid);
    }
    // The cache tree says which directories the index holds exactly as a
    // tree object it names; where HEAD has that same tree, nothing under it
    // is staged and HEAD's side is never read. With nothing staged at all
    // that is the root, and HEAD is not read at all — git's shortcut.
    var cached: std.StringHashMapUnmanaged(Oid) = .empty;
    if (index.cache_tree) |*tree| try validTrees(arena, &tree.root, "", &cached);
    if (head_tree) |tree_oid| {
        if (cached.get("")) |root| {
            if (root.eql(tree_oid)) try head.unchanged.put(arena, "", {});
        }
        if (!head.unchanged.contains("")) {
            try flattenStaged(arena, io, db, tree_oid, "", &head.paths, 0, &sparse_dirs, &cached, &head.unchanged);
        }
    }
    for (index.entries.items) |entry| {
        if (!entry.isSparseDirectory()) continue;
        const dir = entry.path[0 .. entry.path.len - 1];
        if (head_tree) |tree_oid| {
            if (try treeAt(io, db, tree_oid, dir)) |at| {
                if (at.eql(entry.oid)) continue;
            }
        }
        try flattenTree(arena, io, db, entry.oid, dir, &head.expanded, 1, null);
    }
    return head;
}

/// Record what is staged: each index path against HEAD's, a conflict as
/// conflicted, and a HEAD path the index does not have as deleted.
fn recordStaged(
    arena: Allocator,
    index: *const Index,
    head: *const HeadSide,
    options: StatusOptions,
    entries: *std.array_hash_map.String(StatusEntry),
) Allocator.Error!void {
    var expanded_it = head.expanded.iterator();
    while (expanded_it.next()) |pair| {
        const staged = compareToHead(&head.paths, pair.key_ptr.*, pair.value_ptr.mode, pair.value_ptr.oid);
        if (staged == .unmodified) continue;
        const slot = try entries.getOrPut(arena, pair.key_ptr.*);
        slot.value_ptr.* = .{ .path = slot.key_ptr.*, .staged = staged, .unstaged = .unmodified };
    }

    for (index.entries.items) |entry| {
        if (entry.isSparseDirectory()) continue;
        if (entry.stage != 0) {
            const slot = try entries.getOrPut(arena, try arena.dupe(u8, entry.path));
            if (!slot.found_existing) {
                slot.value_ptr.* = .{
                    .path = slot.key_ptr.*,
                    .staged = .unmodified,
                    .unstaged = .unmodified,
                };
            }
            slot.value_ptr.conflicted = true;
            continue;
        }
        // An intent to add is not staged: HEAD's side does not see it, as
        // git's `ita_invisible_in_index` has it, and the working tree's
        // side reports the file added.
        if (entry.intent_to_add) continue;
        if (options.submodules) |probe| {
            if (probe.ignore_staged) {
                const was_gitlink = if (head.paths.get(entry.path)) |e| e.mode == .gitlink else false;
                if (entry.mode == .gitlink or was_gitlink) continue;
            }
        }
        const staged = if (options.head_tree == null or !underAny(&head.unchanged, entry.path))
            compareToHead(&head.paths, entry.path, entry.mode, entry.oid)
        else
            .unmodified;
        if (staged == .unmodified) continue;
        const slot = try entries.getOrPut(arena, try arena.dupe(u8, entry.path));
        slot.value_ptr.* = .{
            .path = slot.key_ptr.*,
            .staged = staged,
            .unstaged = .unmodified,
        };
    }

    var head_it = head.paths.iterator();
    while (head_it.next()) |pair| {
        if (index.find(pair.key_ptr.*)) |e| {
            if (!e.intent_to_add) continue;
        }
        if (unmergedEntry(index, pair.key_ptr.*) != null) continue;
        if (head.expanded.contains(pair.key_ptr.*)) continue;
        if (options.submodules) |probe| {
            if (probe.ignore_staged and pair.value_ptr.mode == .gitlink) continue;
        }
        const slot = try entries.getOrPut(arena, pair.key_ptr.*);
        slot.value_ptr.* = .{
            .path = slot.key_ptr.*,
            .staged = .deleted,
            .unstaged = .unmodified,
        };
    }
}

/// The index against the working tree. A file whose stat changed is
/// compared through what it would be stored as, clean filter and all, and
/// an index path the scan never met is deleted.
fn recordUnstaged(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    wt: Io.Dir,
    index: *Index,
    db: *Odb,
    options: StatusOptions,
    entries: *std.array_hash_map.String(StatusEntry),
) Error!void {
    var conv: convert.Session = .open(gpa, io, .{
        .wt = .of(wt),
        .kind = db.objectFormat(),
        .core = options.rules.core,
        .filters = options.rules.filters,
        .programs = options.programs,
        .report = options.filter_report,
        .index = index,
        .db = db,
    });
    defer conv.deinit(io);
    if (options.fsmonitor) |source| try fsmonitor.refresh(gpa, io, wt, index, source);
    var scan: StatusScan = .{
        .gpa = gpa,
        .conv = &conv,
        .arena = arena,
        .io = io,
        .wt = .of(wt),
        .index = index,
        .db = db,
        .options = options,
        .entries = entries,
        .monitored = index.fsmonitor_token != null and index.fsmonitor_refreshed,
        .folded = .init(gpa, index, options.rules.ignore_case),
    };
    scan.options.rules = options.rules.over(index, db);
    defer scan.folded.deinit();
    defer scan.seen.deinit(gpa);
    if (scan.monitored and options.untracked == .no) {
        try scan.checkEntries(.unvouched);
    } else {
        try scan.walk("", 0);
        // What the disk spells in another case than the index the walk
        // passed by, and git, which asks for each entry by its name, finds.
        if (options.rules.ignore_case) try scan.checkEntries(.unseen);
    }

    for (index.entries.items) |entry| {
        if (entry.stage != 0 or unwatched(entry) or entry.isSparseDirectory()) continue;
        if (scan.seen.contains(entry.path)) continue;
        const slot = try entries.getOrPut(arena, try arena.dupe(u8, entry.path));
        if (!slot.found_existing) {
            slot.value_ptr.* = .{ .path = slot.key_ptr.*, .staged = .unmodified, .unstaged = .unmodified };
        }
        slot.value_ptr.unstaged = if (try scan.isRepositoryNow(entry)) .type_changed else .deleted;
    }
}

/// Only paths that differ somewhere are reported; an unchanged path is
/// absent, which is what makes the result the same shape as git's. The
/// paths come out sorted, a gitlink on either side marked a submodule.
fn keepChanged(
    arena: Allocator,
    index: *const Index,
    head_paths: *const std.StringHashMapUnmanaged(TreeEntry),
    entries: *const std.array_hash_map.String(StatusEntry),
) Allocator.Error![]StatusEntry {
    var kept: usize = 0;
    for (entries.values()) |value| {
        if (value.conflicted or value.staged != .unmodified or value.unstaged != .unmodified) kept += 1;
    }
    var out = try arena.alloc(StatusEntry, kept);
    var i: usize = 0;
    for (entries.values()) |value| {
        if (!(value.conflicted or value.staged != .unmodified or value.unstaged != .unmodified)) continue;
        out[i] = value;
        if (out[i].submodule == null) {
            const in_head = if (head_paths.get(value.path)) |e| e.mode == .gitlink else false;
            const in_index = if (index.find(value.path)) |e| e.mode == .gitlink else false;
            if (in_head or in_index) out[i].submodule = .{};
        }
        i += 1;
    }
    assert.invariant(i == kept, "every status entry kept is placed once");
    // Unique: the paths are a map's keys.
    std.mem.sortUnstable(StatusEntry, out, {}, lessThanStatus);
    return out;
}

/// HEAD's side of one index path: what `status` calls a staged change.
/// Every directory the cache tree holds valid, by path, with its tree.
fn validTrees(arena: Allocator, node: *const index_mod.CacheTreeNode, path: []const u8, out: *std.StringHashMapUnmanaged(Oid)) Allocator.Error!void {
    if (node.isValid()) try out.put(arena, path, node.oid.?);
    for (node.children.items) |*child| {
        const sub = if (path.len == 0) child.name else try arena.print("{s}/{s}", .{ path, child.name });
        try validTrees(arena, child, sub, out);
    }
}

/// HEAD's tree flattened, as `flattenTree`, but a directory whose tree the
/// index's cache tree names as its own is not descended into: it is
/// recorded in `unchanged`, nothing under it being staged.
fn flattenStaged(
    arena: Allocator,
    io: Io,
    db: *Odb,
    tree_oid: Oid,
    prefix: []const u8,
    out: *std.StringHashMapUnmanaged(TreeEntry),
    depth: u32,
    same: *const std.StringHashMapUnmanaged(Oid),
    cached: *const std.StringHashMapUnmanaged(Oid),
    unchanged: *std.StringHashMapUnmanaged(void),
) Error!void {
    if (depth > db.maxTreeDepth()) return error.TreeTooDeep;
    const found = try db.read(io, tree_oid);
    defer db.allocator().free(found.bytes);
    if (found.type != .tree) return error.UnsupportedEntry;
    const tree: object.Tree = .parse(db.objectFormat(), found.bytes);
    var it = tree.iterate();
    while (try it.next()) |entry| {
        const path = if (prefix.len == 0)
            try arena.dupe(u8, entry.name)
        else
            try arena.print("{s}/{s}", .{ prefix, entry.name });
        if (entry.mode == .tree) {
            if (same.get(path)) |oid| {
                if (oid.eql(entry.oid)) continue;
            }
            if (cached.get(path)) |oid| {
                if (oid.eql(entry.oid)) {
                    try unchanged.put(arena, path, {});
                    continue;
                }
            }
            try flattenStaged(arena, io, db, entry.oid, path, out, depth + 1, same, cached, unchanged);
            continue;
        }
        try out.put(arena, path, .{ .mode = entry.mode, .oid = entry.oid });
    }
}

/// Whether `path` lies under a directory in `dirs` ("" is the root).
fn underAny(dirs: *const std.StringHashMapUnmanaged(void), path: []const u8) bool {
    if (dirs.count() == 0) return false;
    if (dirs.contains("")) return true;
    var end: usize = 0;
    while (std.mem.findScalarPos(u8, path, end, '/')) |slash| : (end = slash + 1) {
        if (dirs.contains(path[0..slash])) return true;
    }
    return false;
}

fn compareToHead(head_paths: *const std.StringHashMapUnmanaged(TreeEntry), path: []const u8, mode: object.Mode, oid: Oid) Change {
    const in_head = head_paths.get(path) orelse return .added;
    if (!in_head.oid.eql(oid)) return .modified;
    if (in_head.mode != mode) return if (in_head.mode.isBlob() == mode.isBlob()) .modified else .type_changed;
    return .unmodified;
}

/// Whether git takes `entry` to be what the working tree holds without
/// looking: it is outside the sparse checkout, or marked assume-unchanged.
/// Neither a change nor a deletion of its file is seen, staged or stashed.
/// What would write over the file or remove it looks all the same:
/// `verifyUpdates`, and `verifyUnwatched` where changes are otherwise given
/// up.
pub fn unwatched(entry: index_mod.Entry) bool {
    return entry.skip_worktree or entry.assume_valid;
}

/// The first of the entries a conflict left `path` with, at stages 1 to 3,
/// or `null` when nothing conflicts there. Such a path is the index's, and
/// `Index.find`, which asks for stage 0, does not say so.
fn unmergedEntry(index: *const Index, path: []const u8) ?*const index_mod.Entry {
    for ([_]u2{ 1, 2, 3 }) |stage| {
        if (index.findStage(path, stage)) |entry| return entry;
    }
    return null;
}

/// The tree at the directory `dir` of `root`, or `null` where there is
/// none.
fn treeAt(io: Io, db: *Odb, root: Oid, dir: []const u8) Error!?Oid {
    const entry = (try db.treeEntry(io, root, dir)) orelse return null;
    return if (entry.mode.isTree()) entry.oid else null;
}

fn lessThanStatus(_: void, a: StatusEntry, b: StatusEntry) bool {
    return std.mem.order(u8, a.path, b.path) == .lt;
}

const StatusScan = struct {
    gpa: Allocator,
    conv: *convert.Session,
    arena: Allocator,
    io: Io,
    wt: aegis.own.Unowned(Io.Dir),
    index: *Index,
    db: *Odb,
    options: StatusOptions,
    entries: *std.array_hash_map.String(StatusEntry),
    seen: std.StringHashMapUnmanaged(void) = .empty,
    /// Whether the file monitor was asked, so `Entry.fsmonitor_valid` holds.
    monitored: bool = false,
    /// The index's names under `core.ignoreCase`.
    folded: FoldedNames,
    /// The files of the sparse directories the walk has met on the disk,
    /// which a full index would hold with `skip-worktree` set. In `arena`.
    sparse_files: std.StringHashMapUnmanaged(TreeEntry) = .empty,
    /// The sparse directories whose files are in `sparse_files`.
    sparse_loaded: std.StringHashMapUnmanaged(void) = .empty,

    /// Whether the file the disk has at `on_disk`, which no index entry
    /// names, is one of a sparse directory, and so tracked and out of the
    /// working tree.
    fn inSparseDirectory(s: *StatusScan, on_disk: []const u8) Error!bool {
        if (!s.index.sparse) return false;
        const path = try s.folded.spelled(s.arena, on_disk);
        const dir_entry = sparse_index.containing(s.index, path) orelse return false;
        if (!s.sparse_loaded.contains(dir_entry.path)) {
            try s.sparse_loaded.put(s.arena, dir_entry.path, {});
            try flattenTree(s.arena, s.io, s.db, dir_entry.oid, dir_entry.path[0 .. dir_entry.path.len - 1], &s.sparse_files, 1, null);
        }
        return s.sparse_files.contains(path);
    }

    fn walk(s: *StatusScan, dir_path: []const u8, depth: u32) Error!void {
        if (depth > s.db.maxTreeDepth()) return error.TreeTooDeep;
        var opened = (try openWalkDirectory(s.io, s.wt.get(), dir_path)) orelse return;
        defer opened.deinit(s.io);
        const dir = opened.borrow().*;

        const ignore_mark = if (s.options.rules.ignore) |rules| rules.mark() else null;
        if (s.options.rules.ignore) |rules| try ignore.addOpened(rules, s.io, dir, dir_path, s.options.rules.behind);
        defer if (ignore_mark) |at| s.options.rules.ignore.?.popTo(at);
        if (s.options.rules.attrs) |attrs| try attrs.addDirectory(s.io, s.options.rules.from(s.wt.get()), dir_path, depth);
        defer if (s.options.rules.attrs) |attrs| attrs.popTo(depth + 1);

        var scan = try dir_scan.Scan.init(s.gpa, s.io, dir, .{ .precompose = s.options.rules.precompose_unicode });

        defer scan.deinit();
        while (try scan.next()) |item| {
            // A step is one file: the scan reads names in batches, and an
            // unchanged file reads nothing more.
            try s.io.checkCancel();
            if (s.folded.isDotGit(item.name)) continue;
            const path = if (dir_path.len == 0)
                try s.arena.dupe(u8, item.name)
            else
                try s.arena.print("{s}/{s}", .{ dir_path, item.name });

            const found = item.entry;
            if (found.kind == .directory) {
                if (s.index.find(path)) |entry| {
                    if (entry.mode == .gitlink) {
                        try s.seen.put(s.gpa, entry.path, {});
                        try s.inspectGitlink(entry, path);
                        continue;
                    }
                } else if (unmergedEntry(s.index, path)) |entry| {
                    if (entry.mode == .gitlink) continue;
                }
                // A directory the index has files under is walked, whatever
                // it holds; git descends into it too.
                if (s.index.hasDirectory(path)) {
                    try s.walk(path, depth + 1);
                    continue;
                }
                if (s.options.untracked == .no) continue;
                const spelled = try s.folded.find(path);
                if (spelled.gitlink) continue;
                if (spelled.directory != null) {
                    try s.walk(path, depth + 1);
                    continue;
                }
                const as_directory = try s.arena.print("{s}/", .{path});
                if (s.excluded(path, true)) {
                    if (s.options.include_ignored) try s.ignoredDirectory(path, as_directory, depth);
                    continue;
                }
                if (try gitlink.isRepository(s.gpa, s.io, s.wt.get(), path)) {
                    try s.recordDirectory(path, as_directory, .untracked);
                    continue;
                }
                if (s.options.untracked == .normal) {
                    try s.untrackedDirectory(path, as_directory, depth);
                    continue;
                }
                try s.walk(path, depth + 1);
                continue;
            }

            const tracked = s.index.find(path);
            if (tracked == null) {
                // `recordStaged` has said of a conflicted path all there is.
                if (unmergedEntry(s.index, path) != null) continue;
                // Tracked, in a sparse directory, and out of the working
                // tree whatever the disk says: what a full index says of a
                // `skip-worktree` entry.
                if (try s.inSparseDirectory(path)) continue;
                if (s.options.untracked == .no or !holdsContent(found)) continue;
                if ((try s.folded.find(path)).entry != null) continue;
                if (s.excluded(path, false)) {
                    if (s.options.include_ignored) try s.record(path, .ignored);
                    continue;
                }
                try s.record(path, .untracked);
                continue;
            }
            const entry_ptr = tracked.?;
            try s.seen.put(s.gpa, entry_ptr.path, {});
            if (unwatched(entry_ptr.*)) continue;
            if (s.monitored and entry_ptr.fsmonitor_valid) continue;

            const checked = try readable(path, s.options.rules.protect);
            try s.settle(entry_ptr, checked, found);
        }
    }

    /// A file found as the index has it is vouched for from now on, as git's
    /// refresh marks it.
    fn vouch(s: *StatusScan, entry: *index_mod.Entry) void {
        if (!s.monitored or entry.mode == .gitlink or entry.fsmonitor_valid) return;
        entry.fsmonitor_valid = true;
        s.index.fsmonitor_changed = true;
    }

    /// Look at the tracked files one by one, each by its entry's name, with
    /// no directory read: `unvouched`, those the monitor does not vouch for,
    /// as `git status -uno` does with a monitor, or those a walk has not
    /// `seen`.
    fn checkEntries(s: *StatusScan, which: enum { unvouched, unseen }) Error!void {
        // Each scan reads the `.gitattributes` as they are now, whatever an
        // operation before this one entered.
        if (s.options.rules.attrs) |attrs| attrs.leave();
        var not_directories: std.StringHashMapUnmanaged(void) = .empty;
        defer if (s.options.rules.attrs) |attrs| attrs.leave();
        for (s.index.entries.items) |*entry| {
            try s.io.checkCancel();
            if (entry.stage != 0 or unwatched(entry.*) or entry.isSparseDirectory()) continue;
            switch (which) {
                .unvouched => if (entry.fsmonitor_valid) {
                    try s.seen.put(s.gpa, entry.path, {});
                    continue;
                },
                .unseen => if (s.seen.contains(entry.path)) continue,
            }
            const found = (try fs.statAt(s.io, s.wt.get(), (try readable(entry.path, s.options.rules.protect)).bytes)) orelse continue;
            // Behind a symlink or a file is not in the working tree at all,
            // as the walk finds it.
            if (try s.behindNonDirectory(entry.path, &not_directories)) continue;
            // What is reported outlives the index.
            const path = try s.arena.dupe(u8, entry.path);
            if (found.kind == .directory) {
                if (entry.mode != .gitlink) continue;
                try s.seen.put(s.gpa, entry.path, {});
                try s.inspectGitlink(entry, path);
                continue;
            }
            try s.seen.put(s.gpa, entry.path, {});
            if (s.monitored and entry.fsmonitor_valid) continue;
            if (s.options.rules.attrs) |attrs| try attrs.enter(s.io, s.options.rules.from(s.wt.get()), entry.path);
            try s.settle(entry, try readable(path, s.options.rules.protect), found);
        }
    }

    /// Whether a directory above `path` is a symlink, a file or missing.
    fn behindNonDirectory(s: *StatusScan, path: []const u8, known: *std.StringHashMapUnmanaged(void)) Error!bool {
        var at: usize = 0;
        while (std.mem.findScalarPos(u8, path, at, '/')) |slash| : (at = slash + 1) {
            const dir = path[0..slash];
            if (known.contains(dir)) return true;
            const found = try fs.statAt(s.io, s.wt.get(), dir);
            if (found == null or found.?.kind != .directory) {
                try known.put(s.arena, dir, {});
                return true;
            }
        }
        return false;
    }

    /// Whether `path` is ignored, by its own name or a directory above it:
    /// one the index has files under is walked all the same.
    fn excluded(s: *const StatusScan, path: []const u8, is_dir: bool) bool {
        const rules = s.options.rules.ignore orelse return false;
        return rules.matchPath(path, if (is_dir) .dir else .file).excluded;
    }

    /// An ignored directory the index has nothing under. Under `normal` it
    /// is one entry, when it holds anything at all; under `all` each file
    /// in it is, though a repository in it is still one.
    fn ignoredDirectory(s: *StatusScan, path: []const u8, as_directory: []const u8, depth: u32) Error!void {
        if (depth > s.db.maxTreeDepth()) return error.TreeTooDeep;
        if (try gitlink.isRepository(s.gpa, s.io, s.wt.get(), path)) return s.recordDirectory(path, as_directory, .ignored);
        if (s.options.untracked == .normal) {
            if (try s.holdsAnything(path, depth + 1)) try s.recordDirectory(path, as_directory, .ignored);
            return;
        }
        var names = try s.readNames(path);
        defer names.deinit(s.gpa);
        for (names.items) |item| {
            const child = try s.arena.print("{s}/{s}", .{ path, item.name });
            if (item.kind == .directory) {
                try s.ignoredDirectory(child, try s.arena.print("{s}/", .{child}), depth + 1);
            } else if (item.kind == .file or item.kind == .sym_link) {
                try s.record(child, .ignored);
            }
        }
    }

    /// An untracked directory under `normal`: one entry, `dir/`, when
    /// anything in it is untracked, with the ignored paths inside listed
    /// beside it when they are asked for; one ignored entry when all it
    /// holds is ignored; nothing when it holds nothing.
    fn untrackedDirectory(s: *StatusScan, path: []const u8, as_directory: []const u8, depth: u32) Error!void {
        var ignored: std.ArrayList([]const u8) = .empty;
        defer ignored.deinit(s.gpa);
        if (try s.classify(path, depth + 1, &ignored)) {
            try s.recordDirectory(path, as_directory, .untracked);
            if (s.options.include_ignored) {
                for (ignored.items) |p| try s.record(p, .ignored);
            }
        } else if (ignored.items.len != 0 and s.options.include_ignored) {
            try s.recordDirectory(path, as_directory, .ignored);
        }
    }

    /// Whether anything in the untracked directory `path` is untracked,
    /// gathering into `ignored` the ignored paths in it the way git's
    /// `normal` listing names them: a file, or a directory that holds
    /// nothing but ignored paths, by its name. A repository inside counts
    /// as untracked content, whatever it holds, and is not looked into.
    fn classify(s: *StatusScan, path: []const u8, depth: u32, ignored: *std.ArrayList([]const u8)) Error!bool {
        if (depth > s.db.maxTreeDepth()) return error.TreeTooDeep;
        const ignore_mark = if (s.options.rules.ignore) |rules| rules.mark() else null;
        if (s.options.rules.ignore) |rules| try ignore.addDirectory(rules, s.io, s.options.rules.from(s.wt.get()), path);
        defer if (ignore_mark) |at| s.options.rules.ignore.?.popTo(at);

        var names = try s.readNames(path);
        defer names.deinit(s.gpa);
        var untracked = false;
        for (names.items) |item| {
            const child = try s.arena.print("{s}/{s}", .{ path, item.name });
            if (item.kind == .directory) {
                const as_directory = try s.arena.print("{s}/", .{child});
                if (s.excluded(child, true)) {
                    if (!s.options.include_ignored) continue;
                    if (try gitlink.isRepository(s.gpa, s.io, s.wt.get(), child) or try s.holdsAnything(child, depth + 1)) {
                        try ignored.append(s.gpa, as_directory);
                    }
                    continue;
                }
                if (try gitlink.isRepository(s.gpa, s.io, s.wt.get(), child)) {
                    untracked = true;
                } else {
                    const mark = ignored.items.len;
                    if (try s.classify(child, depth + 1, ignored)) {
                        untracked = true;
                    } else if (ignored.items.len != mark) {
                        ignored.shrinkRetainingCapacity(mark);
                        try ignored.append(s.gpa, as_directory);
                    }
                }
            } else if (item.kind == .file or item.kind == .sym_link) {
                if (s.excluded(child, false)) {
                    if (s.options.include_ignored) try ignored.append(s.gpa, child);
                } else {
                    untracked = true;
                }
            }
            // Nothing more can change the answer when the ignored paths
            // are not wanted.
            if (untracked and !s.options.include_ignored) return true;
        }
        return untracked;
    }

    /// Whether `path` holds a file, or a repository, anywhere below it: an
    /// ignored directory that holds nothing is not listed.
    fn holdsAnything(s: *StatusScan, path: []const u8, depth: u32) Error!bool {
        if (depth > s.db.maxTreeDepth()) return error.TreeTooDeep;
        var names = try s.readNames(path);
        defer names.deinit(s.gpa);
        for (names.items) |item| {
            if (item.kind == .file or item.kind == .sym_link) return true;
            if (item.kind != .directory) continue;
            const child = try s.arena.print("{s}/{s}", .{ path, item.name });
            if (try gitlink.isRepository(s.gpa, s.io, s.wt.get(), child)) return true;
            if (try s.holdsAnything(child, depth + 1)) return true;
        }
        return false;
    }

    const Name = struct { name: []const u8, kind: Io.File.Kind };

    /// The entries of `path` other than its `.git`, their names in the arena.
    /// Read whole before any is looked at, so no directory handle is held
    /// open across the recursion.
    fn readNames(s: *StatusScan, path: []const u8) Error!std.ArrayList(Name) {
        var out: std.ArrayList(Name) = .empty;
        errdefer out.deinit(s.gpa);
        var opened = (try openWalkDirectory(s.io, s.wt.get(), path)) orelse return out;
        defer opened.deinit(s.io);
        const dir = opened.borrow().*;
        var scan = try dir_scan.Scan.init(s.gpa, s.io, dir, .{ .precompose = s.options.rules.precompose_unicode });

        defer scan.deinit();
        while (try scan.next()) |item| {
            // The untracked directories' files, once each.
            try s.io.checkCancel();
            if (s.folded.isDotGit(item.name)) continue;
            try out.append(s.gpa, .{ .name = try s.arena.dupe(u8, item.name), .kind = item.entry.kind });
        }
        return out;
    }

    /// Compare the tracked file `found` at `path` with its entry, and record
    /// a change or vouch for the file.
    fn settle(s: *StatusScan, entry: *index_mod.Entry, path: safe_path.Checked, found: fs.Entry) Error!void {
        var scratch: std.heap.ArenaAllocator = .init(s.gpa);
        defer scratch.deinit();
        var read: ?StatusEntry.Changed = null;
        const change = try s.compare(scratch.allocator(), entry, path, found, &read);
        if (change == .unmodified) {
            // Not a file whose length says it was written since: the next
            // status has it as modified.
            if (!resized(entry.*, found)) s.vouch(entry);
            return;
        }
        try s.recordFound(entry, path, found, change);
        if (!s.options.changed_content) return;
        if (read == null) read = try s.readChanged(scratch.allocator(), entry, path, found);
        var changed = read orelse return;
        switch (changed.content) {
            .bytes => |bytes| changed.content = .{ .bytes = try s.arena.dupe(u8, bytes) },
            .large => {},
        }
        s.entries.getPtr(path.bytes).?.changed = changed;
    }

    /// The file `found` at `path` as it would be stored, in `a`; `null` for
    /// one longer than a conversion reads, and for a FIFO, a socket or a
    /// device.
    fn readChanged(s: *StatusScan, a: Allocator, entry: *const index_mod.Entry, path: safe_path.Checked, found: fs.Entry) Error!?StatusEntry.Changed {
        if (!holdsContent(found)) return null;
        const mode = s.options.rules.modeOnDisk(found, entry.mode);
        const files = s.trackedFiles();
        if (try files.streams(a, path, found)) return .{
            .mode = mode,
            .oid = try hashFile(s.io, s.wt.get(), s.db.objectFormat(), path),
            .content = .{ .large = found.size },
        };
        const bytes = files.storedBytes(a, path, found) catch |err| switch (err) {
            error.StreamTooLong => return null,
            else => |e| return e,
        };
        return .{ .mode = mode, .oid = hash.Hasher.object(s.db.objectFormat(), "blob", bytes), .content = .{ .bytes = bytes } };
    }

    /// What became of the tracked file `found` at `path`. Where its content
    /// decides and `StatusOptions.changed_content` asks, what was read is put
    /// in `read`, in `a`.
    fn compare(s: *StatusScan, a: Allocator, entry: *index_mod.Entry, path: safe_path.Checked, found: fs.Entry, read: *?StatusEntry.Changed) Error!Change {
        // An intent to add is the file added, whatever it holds: git's
        // `run_diff_files` under `ita_invisible_in_index`.
        if (entry.intent_to_add) return .added;
        const mode = s.options.rules.modeOnDisk(found, entry.mode);

        if (entry.mode.isBlob() != mode.isBlob() or
            (entry.mode == .symlink) != (mode == .symlink))
        {
            return .type_changed;
        }
        if (entry.mode != mode or !holdsContent(found)) return .modified;
        const stat_matches = entry.matchesStat(found.stat, s.options.rules.statCompare());
        if (!stat_matches and s.options.stat_only == .report) return .modified;
        if (s.options.changed_content and !(stat_matches and !s.index.isRacy(entry.*))) {
            read.* = try s.readChanged(a, entry, path, found);
            const now = read.* orelse return .modified;
            if (!now.oid.eql(entry.oid)) return .modified;
            // git's diff passes over a file whose length alone changed and
            // whose content would be stored as it is, and leaves its stat:
            // its status has the file as modified.
            if (resized(entry.*, found)) return .unmodified;
        } else if (!try s.trackedFiles().sameContent(a, entry.*, path, found)) return .modified;
        // git's refresh: the content is the index's, so its stat is too
        if (!stat_matches) {
            s.options.rules.fillStat(entry, found.stat);
            s.index.stat_refreshed = true;
        }
        return .unmodified;
    }

    fn trackedFiles(s: *StatusScan) Tracked {
        return .{ .io = s.io, .wt = s.wt, .index = s.index, .db = s.db, .conv = s.conv, .rules = s.options.rules };
    }

    /// Record a tracked file's change, and for a file added under an intent
    /// to add, when `StatusOptions.added_content` asks, what it holds.
    fn recordFound(s: *StatusScan, entry: *const index_mod.Entry, path: safe_path.Checked, found: fs.Entry, change: Change) Error!void {
        try s.record(path.bytes, change);
        if (change != .added or !s.options.added_content or !holdsContent(found)) return;
        const bytes = s.trackedFiles().storedBytes(s.arena, path, found) catch |err| switch (err) {
            error.StreamTooLong => return,
            else => |e| return e,
        };
        s.entries.getPtr(path.bytes).?.added = .{
            .mode = s.options.rules.modeOnDisk(found, entry.mode),
            .oid = hash.Hasher.object(s.db.objectFormat(), "blob", bytes),
            .bytes = bytes,
        };
    }

    /// A gitlink's directory is never walked. Its state is the probe's
    /// answer, or without one its `HEAD` against the recorded commit.
    fn inspectGitlink(s: *StatusScan, entry: *index_mod.Entry, path: []const u8) Error!void {
        if (unwatched(entry.*)) return;
        const state: SubmoduleState = if (s.options.submodules) |probe|
            try probe.inspect(s.io, path, entry.oid)
        else blk: {
            const checked_out = try gitlink.head(s.gpa, s.io, s.wt.get(), path);
            break :blk .{ .new_commits = checked_out != null and !checked_out.?.eql(entry.oid) };
        };
        if (state.isClean()) return;
        try s.record(path, .modified);
        s.entries.getPtr(path).?.submodule = state;
    }

    /// Whether a repository with a commit stands where `entry`'s file was:
    /// git's `check_removed`, which takes it for a submodule come in the
    /// file's place.
    fn isRepositoryNow(s: *StatusScan, entry: index_mod.Entry) Error!bool {
        if (entry.mode == .gitlink) return false;
        const path = readable(entry.path, s.options.rules.protect) catch return false;
        if (!try realLeadingPath(s.io, s.wt.get(), path.bytes)) return false;
        const found = try fs.statAt(s.io, s.wt.get(), path.bytes) orelse return false;
        if (found.kind != .directory) return false;
        return try gitlink.head(s.gpa, s.io, s.wt.get(), path.bytes) != null;
    }

    /// Record the directory `path`, listed as `as_directory`, unless the index
    /// has a file by its name, in conflict or not: what became of that file is
    /// all there is to say, as git's `index_name_is_other` has it.
    fn recordDirectory(s: *StatusScan, path: []const u8, as_directory: []const u8, change: Change) Error!void {
        if (s.index.find(path) != null or unmergedEntry(s.index, path) != null) return;
        try s.record(as_directory, change);
    }

    fn record(s: *StatusScan, path: []const u8, change: Change) Error!void {
        const slot = try s.entries.getOrPut(s.arena, path);
        if (!slot.found_existing) {
            slot.value_ptr.* = .{ .path = slot.key_ptr.*, .staged = .unmodified, .unstaged = .unmodified };
        }
        slot.value_ptr.unstaged = change;
    }
};

/// One flattened tree entry: a path's mode and object.
pub const TreeEntry = two_way.TreeEntry;

fn flattenTree(
    arena: Allocator,
    io: Io,
    db: *Odb,
    tree_oid: Oid,
    prefix: []const u8,
    out: *std.StringHashMapUnmanaged(TreeEntry),
    depth: u32,
    same: ?*const std.StringHashMapUnmanaged(Oid),
) Error!void {
    if (depth > db.maxTreeDepth()) return error.TreeTooDeep;
    const found = try db.read(io, tree_oid);
    defer db.allocator().free(found.bytes);
    if (found.type != .tree) return error.UnsupportedEntry;
    const tree: object.Tree = .parse(db.objectFormat(), found.bytes);
    var it = tree.iterate();
    while (try it.next()) |entry| {
        const path = if (prefix.len == 0)
            try arena.dupe(u8, entry.name)
        else
            try arena.print("{s}/{s}", .{ prefix, entry.name });
        if (entry.mode == .tree) {
            // A subtree a sparse directory already names, unchanged, has
            // nothing in it to compare.
            if (same) |dirs| {
                if (dirs.get(path)) |oid| {
                    if (oid.eql(entry.oid)) continue;
                }
            }
            try flattenTree(arena, io, db, entry.oid, path, out, depth + 1, same);
            continue;
        }
        try out.put(arena, path, .{ .mode = entry.mode, .oid = entry.oid });
    }
}

/// Every path a tree holds, flattened, as the caller's map from path to
/// mode and object name.
///
/// The map and its keys come from `arena`, so a caller frees them by
/// resetting it.
pub fn flatten(
    arena: Allocator,
    io: Io,
    db: *Odb,
    tree_oid: Oid,
) Self.Error!std.StringHashMapUnmanaged(TreeEntry) {
    var out: std.StringHashMapUnmanaged(TreeEntry) = .empty;
    try flattenTree(arena, io, db, tree_oid, "", &out, 0, null);
    return out;
}

/// What `resetIndex` changed.
pub const ResetOutcome = struct {
    /// Entries whose object name or mode came from the tree.
    updated: u32 = 0,
    /// Entries the tree does not have, which left the index.
    removed: u32 = 0,
    /// Entries that were already what the tree says.
    unchanged: u32 = 0,
};

/// What `resetIndex` changes and by what.
pub const ResetInputs = struct {
    index: *Index,
    db: *Odb,
    tree: Oid,
    /// The sparse patterns, `Rules.sparse`; `null` where every path belongs
    /// in the working tree, or `followPatterns` is asked after.
    patterns: ?*const sparse.Patterns,
};

/// Make the index describe the tree, and leave the working tree alone.
///
/// This is `git reset` with no paths and no `--hard`: what is staged goes
/// back to what the commit says, and the files on the disk are not touched.
/// An entry that keeps its object name and mode keeps its cached stat too,
/// so the next `addAll` still takes the stat shortcut over it. A path the
/// index did not have and the sparse patterns leave out comes back marked
/// `skip-worktree`, whatever is on the disk. The sides of a conflict stay in
/// the index's resolve-undo record, as git keeps them.
pub fn resetIndex(gpa: Allocator, io: Io, inputs: ResetInputs) Self.Error!ResetOutcome {
    const index = inputs.index;
    const db = inputs.db;
    const tree_oid = inputs.tree;
    var outcome: ResetOutcome = .{};
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    // The tree is compared path by path, so a sparse index is made full
    // first; a caller that wants it sparse again collapses it.
    try sparse_index.expand(gpa, io, index, db, null);
    var wanted = try flatten(arena, io, db, tree_oid);

    var gone: std.ArrayList([]const u8) = .empty;
    defer gone.deinit(gpa);
    for (index.entries.items) |entry| {
        if (entry.stage != 0) {
            // A conflict's stages are not part of any tree; a reset takes
            // them out, which is what makes the result clean.
            try gone.append(gpa, entry.path);
            continue;
        }
        if (!wanted.contains(entry.path)) try gone.append(gpa, entry.path);
    }

    // Every change is gathered first, and its path judged, so that a tree
    // the index cannot take leaves it as it was.
    var fresh: std.ArrayList(index_mod.Entry) = .empty;
    defer fresh.deinit(gpa);
    var it = wanted.iterator();
    while (it.next()) |pair| {
        const path = pair.key_ptr.*;
        const want = pair.value_ptr.*;
        if (index.find(path)) |entry| {
            if (entry.oid.eql(want.oid) and entry.mode == want.mode) {
                outcome.unchanged += 1;
                continue;
            }
            var now = entry.*;
            now.path = path;
            now.oid = want.oid;
            now.mode = want.mode;
            // The file on the disk is untouched and no longer matches, so
            // neither the cached stat nor the monitor's word for it may be
            // trusted against it.
            now.stat = .none;
            now.fsmonitor_valid = false;
            now.intent_to_add = false;
            try index.verifyPath(now);
            try fresh.append(gpa, now);
            outcome.updated += 1;
            continue;
        }
        const entry: index_mod.Entry = .{ .path = path, .oid = want.oid, .mode = want.mode, .stat = .none, .skip_worktree = sparse.leavesOut(inputs.patterns, path) };
        try index.verifyPath(entry);
        try fresh.append(gpa, entry);
        outcome.updated += 1;
    }
    outcome.removed = @intCast(gone.items.len);
    try index.resolveMany(gone.items);
    try index.addMany(fresh.items);

    try index.recordTree(tree_oid);
    return outcome;
}

/// What `checkout` did.
pub const CheckoutOutcome = struct {
    written: u32 = 0,
    removed: u32 = 0,
    unchanged: u32 = 0,
    /// Symlinks written as ordinary files holding their target, because the
    /// platform or `core.symlinks` refuses a real one.
    symlinks_as_files: u32 = 0,
    /// Gitlinks: a directory is made and nothing is put in it, because the
    /// submodule's own repository is the caller's business.
    gitlinks: u32 = 0,
    /// Native content written using its provider fallback.
    /// `CheckoutOptions.filter_report` names the unavailable objects.
    native_fallbacks: u32 = 0,
};

/// Where a refusal is written, so `error.UnsafePath` can say which path and
/// which rule without allocating.
pub const Refusal = struct {
    reason: ?safe_path.Reason = null,
    buffer: [512]u8 = undefined,
    len: usize = 0,

    /// The path that was refused. Empty when nothing was.
    pub fn path(r: *const Refusal) []const u8 {
        return r.buffer[0..r.len];
    }

    fn set(r: *Refusal, reason: ?safe_path.Reason, text: []const u8) void {
        r.reason = reason;
        r.len = @min(text.len, r.buffer.len);
        @memcpy(r.buffer[0..r.len], text[0..r.len]);
    }
};

/// What a sparse checkout leaves out of the working tree.
pub const LeftOut = struct {
    /// `info/sparse-checkout`'s, for the paths the index does not have yet;
    /// the caller's. With none each of them is written.
    patterns: ?*const sparse.Patterns,
    /// `sparse.expectFilesOutsideOfPatterns`: a file on the disk that its
    /// entry's mark says is not there is left alone.
    strays: bool = false,
};

/// How `checkout` behaves.
pub const CheckoutOptions = struct {
    /// Durable mode syncs selected file bytes, then all affected directories,
    /// before success. Off by default; this costs opens and storage barriers.
    durability: fs.Durability = .none,
    rules: Rules,
    /// Where a refusal lists the paths that caused it, and a checkout that
    /// went through those it left despite the sparse patterns.
    obstructions: ?*Obstructions = null,
    /// Whether to remove a directory once the last file in it is removed.
    remove_empty_directories: bool = true,
    /// Where to write the path and the rule when a tree entry is refused.
    refusal: ?*Refusal = null,
    /// `core.sparseCheckout`: an entry marked `skip-worktree` with no file
    /// on the disk changes in the index alone and keeps its mark, and a new
    /// path the patterns leave out joins the index so marked. Once the tree
    /// is there the patterns are applied to all of it: `followPatterns`. Read
    /// by `checkout`; `null` writes every path of the tree.
    left_out: ?LeftOut = null,
    /// The permission to run the smudge filters `rules.filters` names.
    programs: ?program.Programs,
    /// Where filters passed over, and LFS files left as pointers, are
    /// reported.
    filter_report: ?*filter.Report = null,
    /// How many tasks of the caller's `Io` write the files, as git's
    /// `checkout.workers`; zero is four, or the processors there are when
    /// fewer. The files written, the index and the error returned are the
    /// same whatever the count.
    workers: usize = 0,
};

/// Bring the working tree and the index to `tree`, as `mode` says.
///
/// Files the index has and the tree does not are removed; files whose
/// content or mode differ are rewritten; untracked and ignored files that
/// are in no path's way are left exactly as they are. Nothing about `HEAD`
/// moves: a caller that wants a branch moved does that with a ref
/// transaction, which is a separate decision from what is on the disk.
///
/// The `.gitattributes` files the tree carries are the ones the files are
/// written by, for as long as the call lasts, as they are in git: a
/// checkout into an empty directory has no other copy of them. A file a
/// filter hands over late, or whose LFS object has to be fetched, is
/// written after all the others.
pub fn checkout(
    gpa: Allocator,
    io: Io,
    wt: Io.Dir,
    inputs: CheckoutInputs,
    options: CheckoutOptions,
) Self.Error!CheckoutOutcome {
    const index = inputs.index;
    const db = inputs.db;
    const tree_oid = inputs.tree;
    const force = inputs.mode == .force;
    var outcome: CheckoutOutcome = .{};
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    // Every path of the tree gets an entry of its own, so a sparse index is
    // made full first, which is what this leaves behind anyway.
    try sparse_index.expand(gpa, io, index, db, null);
    if (!force) for (index.entries.items) |entry| {
        if (entry.stage != 0) return error.UnmergedIndex;
    };
    const goal = try goalOf(arena, io, inputs, options.obstructions);
    var wanted = goal.wanted;

    var conv: convert.Session = .open(gpa, io, .{
        .wt = .of(wt),
        .kind = db.objectFormat(),
        .core = options.rules.core,
        .filters = options.rules.filters,
        .programs = options.programs,
        .report = options.filter_report,
    });
    defer conv.deinit(io);

    const every_path = try refuseUnsafeTree(arena, &wanted, options);
    // Unique: a tree holds a path once.
    std.mem.sortUnstable(safe_path.Checked, every_path, {}, safe_path.Checked.lessThan);
    var updates = try checkoutUpdates(arena, index, &wanted);
    // What a sparse checkout leaves out is no part of what follows: only
    // its entries change, once the files are written.
    var staying: std.ArrayList(index_mod.Entry) = .empty;
    const paths = if (options.left_out) |left_out|
        try takeLeftOut(arena, io, wt, .{ .index = index, .wanted = &wanted, .left_out = left_out, .force = force }, every_path, &staying)
    else
        every_path;
    for (staying.items) |entry| _ = updates.swapRemove(entry.path);
    const inputs_checked: VerifyInputs = .{ .index = index, .updates = &updates, .db = db };
    var replaced: Replaced = .init(arena);
    if (force) {
        try verifyForced(gpa, io, wt, inputs_checked, .{ .paths = paths, .wanted = &wanted }, options, &replaced);
    } else {
        try verifyUpdates(gpa, io, wt, inputs_checked, .{
            .rules = options.rules,
            .obstructions = options.obstructions,
            .replaced = &replaced,
            .programs = options.programs,
            .filter_report = options.filter_report,
        });
    }
    // What is there was compared under the attributes it was written by;
    // from here on the tree's own decide.
    const attrs_before = if (options.rules.attrs) |attrs| attrs.checkpoint() else null;
    defer if (options.rules.attrs) |attrs| attrs.restore(attrs_before.?);
    if (options.rules.attrs) |attrs| try addTreeAttributes(arena, io, db, attrs, &wanted);

    var changes: IndexChanges = .{ .gpa = gpa, .index = index, .rules = options.rules, .keep_skipped = options.left_out == null };
    defer changes.deinit();
    const writing: CheckoutWrite = .{
        .gpa = gpa,
        .io = io,
        .wt = .of(wt),
        .index = index,
        .changes = &changes,
        .db = db,
        .conv = &conv,
        .tree_oid = tree_oid,
        .wanted = &wanted,
        .force = force,
        .options = options,
        .outcome = &outcome,
    };
    try writing.verifyConversions(paths);

    try replaced.remove(io, wt);
    var removed_dirs = try removeUnwanted(arena, io, wt, index, &wanted, options.rules, &outcome);
    // Before the writes, as git takes them away: a directory the tree spells
    // in another case is made by its new name.
    if (options.remove_empty_directories) {
        var dir_it = removed_dirs.valueIterator();
        while (dir_it.next()) |dir_path| {
            try removeEmptyDirectories(io, wt, dir_path.*);
        }
    }

    // Write what the tree has, in path order.
    if (options.rules.submodules != null) gitmodulesFirst(safe_path.Checked, paths);
    // Of the entries as they are before the writes.
    var skipped: std.ArrayList([]const u8) = .empty;
    if (force and options.durability == .durable) for (paths) |checked| {
        if (leavesSkipped(index, checked.bytes, wanted.get(checked.bytes).?, options.left_out)) try skipped.append(arena, checked.bytes);
    };
    try removeEmptiedDirectories(io, wt, index, paths, &wanted, if (force) .{ .force = options.left_out } else .keep);
    try changes.settle(writing.run(paths));
    try index.addMany(staying.items);
    outcome.native_fallbacks = conv.fallbackCount();

    if (options.durability == .durable) try syncCheckout(arena, io, wt, .{ .wanted = &wanted, .updates = if (force) null else &updates, .staying = staying.items, .skipped = skipped.items, .removed = &removed_dirs });

    if (options.left_out) |left_out| if (left_out.patterns) |patterns| {
        try followPatterns(gpa, io, wt, .{ .index = index, .db = db, .patterns = patterns }, options);
    };
    if (goal.exact) try index.recordTree(tree_oid);
    index.dropResolveUndo();
    return outcome;
}

/// What the index is to hold after a checkout, and whether that is the tree
/// and nothing else.
const Goal = struct { wanted: std.StringHashMapUnmanaged(TreeEntry), exact: bool };

/// What `inputs.mode` makes of the tree and the index. What is staged in a
/// switch's way goes into `obstructions`.
fn goalOf(arena: Allocator, io: Io, inputs: CheckoutInputs, obstructions: ?*Obstructions) Error!Goal {
    const index = inputs.index;
    var new = try flatten(arena, io, inputs.db, inputs.tree);
    const from = switch (inputs.mode) {
        .switch_from => |tree| tree,
        .replace_staged, .force => return .{ .wanted = new, .exact = true },
    };
    var old: std.StringHashMapUnmanaged(TreeEntry) = if (from) |tree| try flatten(arena, io, inputs.db, tree) else .empty;
    var changes: std.ArrayList(two_way.Change) = .empty;
    var it = new.iterator();
    while (it.next()) |item| {
        const had = old.get(item.key_ptr.*);
        if (had) |entry| if (entry.eql(item.value_ptr.*)) continue;
        try changes.append(arena, .{ .path = item.key_ptr.*, .old = had, .new = item.value_ptr.* });
    }
    it = old.iterator();
    while (it.next()) |item| {
        if (!new.contains(item.key_ptr.*)) try changes.append(arena, .{ .path = item.key_ptr.*, .old = item.value_ptr.*, .new = null });
    }
    const move = try two_way.move(arena, index, changes.items);
    if (move.staged.count() != 0) {
        if (obstructions) |out| {
            for (move.staged.keys()) |path| {
                try out.changed.ensureUnusedCapacity(out.gpa, 1);
                out.changed.appendAssumeCapacity(try out.gpa.dupe(u8, path));
            }
            order.bytes([]u8, out.changed.items);
        }
        return error.LocalChangesWouldBeOverwritten;
    }

    var wanted: std.StringHashMapUnmanaged(TreeEntry) = .empty;
    var exact = true;
    for (index.entries.items) |entry| {
        const want: ?TreeEntry = move.updates.get(entry.path) orelse staged: {
            const same = if (new.get(entry.path)) |there| there.eql(.{ .mode = entry.mode, .oid = entry.oid }) else false;
            if (!same or entry.intent_to_add) exact = false;
            break :staged .{ .mode = entry.mode, .oid = entry.oid };
        };
        if (want) |there| try wanted.put(arena, try arena.dupe(u8, entry.path), there);
    }
    for (move.updates.keys(), move.updates.values()) |path, want| if (want) |there| try wanted.put(arena, path, there);
    return .{ .wanted = wanted, .exact = exact and wanted.count() == new.count() };
}

const LeavingOut = struct {
    index: *const Index,
    wanted: *const std.StringHashMapUnmanaged(TreeEntry),
    left_out: LeftOut,
    /// `CheckoutMode.force`, which writes a marked path the patterns
    /// include over whatever stands there.
    force: bool,
};

/// Move the paths a sparse checkout leaves out of the working tree from
/// `paths`, which come back without them, to `staying`, as the entries they
/// are to have.
fn takeLeftOut(
    arena: Allocator,
    io: Io,
    wt: Io.Dir,
    inputs: LeavingOut,
    paths: []safe_path.Checked,
    staying: *std.ArrayList(index_mod.Entry),
) Error![]safe_path.Checked {
    var kept: usize = 0;
    for (paths) |checked| {
        const path = checked.bytes;
        const want = inputs.wanted.get(path).?;
        var entry: index_mod.Entry = .{ .path = path, .oid = want.oid, .mode = want.mode, .skip_worktree = true };
        const out = if (inputs.index.find(path)) |old| out: {
            if (old.oid.eql(want.oid) and old.mode == want.mode) entry = old.*;
            entry.path = path;
            if (inputs.force) if (inputs.left_out.patterns) |patterns| if (patterns.includes(path, .file)) break :out false;
            break :out try staysOut(io, wt, old.*, inputs.left_out.strays);
        } else
            // A conflicted path has files on the disk, and is written.
            unmergedEntry(inputs.index, path) == null and sparse.leavesOut(inputs.left_out.patterns, path);
        if (out) {
            try staying.append(arena, entry);
        } else {
            paths[kept] = checked;
            kept += 1;
        }
    }
    return paths[0..kept];
}

/// Every path out of the tree is checked before it becomes a filesystem
/// path. A tree is a file format and anyone may write one.
fn refuseUnsafeTree(arena: Allocator, wanted: *std.StringHashMapUnmanaged(TreeEntry), options: CheckoutOptions) Error![]safe_path.Checked {
    const paths = try refuseUnsafePaths(arena, wanted, options.rules.protect, options.refusal);
    if (options.rules.ignore_case) {
        try refuseCaseCollisions(arena, wanted);
    }
    try refuseCollidingPaths(arena, wanted, options.rules.ignore_case, options.refusal);
    return paths;
}

/// Refuse a tree whose paths git's `verify_path` refuses, before any of
/// them reaches the working tree, as unpack-trees refuses one: `refusal`
/// says which path and why. The paths come back as checked, in no order.
pub fn refuseUnsafePaths(arena: Allocator, wanted: *const std.StringHashMapUnmanaged(TreeEntry), protect: safe_path.Protect, refusal: ?*Refusal) Error![]safe_path.Checked {
    const paths = try arena.alloc(safe_path.Checked, wanted.count());
    var check_it = wanted.iterator();
    for (paths) |*out| {
        const entry = check_it.next().?;
        const path = entry.key_ptr.*;
        var refused: safe_path.Refusal = undefined;
        out.* = safe_path.checked(path, .{ .use = .worktree, .protect = protect, .symlink = entry.value_ptr.mode == .symlink, .refusal = &refused }) catch {
            if (refusal) |r| r.set(refused.reason, path);
            return error.UnsafePath;
        };
    }
    return paths;
}

/// An entry standing where another entry of the tree has its directory --
/// the same name twice in one tree, or a name the filesystem folds to the
/// other's -- is refused before anything is written: written in order, a
/// link of that name would carry the files under it out of the working
/// tree. git writes no such tree; relic does not try to.
fn refuseCollidingPaths(
    arena: Allocator,
    wanted: *const std.StringHashMapUnmanaged(TreeEntry),
    ignore_case: bool,
    refusal: ?*Refusal,
) Error!void {
    var dirs: std.StringHashMapUnmanaged(void) = .empty;
    var it = wanted.keyIterator();
    while (it.next()) |key| {
        const path = if (ignore_case) try std.ascii.allocLowerString(arena, key.*) else key.*;
        var at: usize = 0;
        while (std.mem.findScalarPos(u8, path, at, '/')) |slash| : (at = slash + 1) {
            try dirs.put(arena, path[0..slash], {});
        }
    }
    it = wanted.keyIterator();
    while (it.next()) |key| {
        const path = if (ignore_case) try std.ascii.allocLowerString(arena, key.*) else key.*;
        if (dirs.contains(path)) {
            if (refusal) |out| out.set(.path_collision, key.*);
            return error.UnsafePath;
        }
    }
}

/// Each path a checkout of `wanted` changes in `index`, to what the tree
/// has there, `null` where it has nothing. A conflicted one is changed
/// whatever the tree has.
fn checkoutUpdates(
    arena: Allocator,
    index: *const Index,
    wanted: *const std.StringHashMapUnmanaged(TreeEntry),
) Allocator.Error!std.array_hash_map.String(?TreeEntry) {
    var updates: std.array_hash_map.String(?TreeEntry) = .empty;
    for (index.entries.items) |entry| {
        const want = wanted.get(entry.path);
        if (entry.stage == 0 and want != null and want.?.mode == entry.mode and want.?.oid.eql(entry.oid)) continue;
        try updates.put(arena, entry.path, want);
    }
    var want_it = wanted.iterator();
    while (want_it.next()) |item| {
        if (index.find(item.key_ptr.*) != null) continue;
        try updates.put(arena, item.key_ptr.*, item.value_ptr.*);
    }
    return updates;
}

/// A tree to check out: its paths, checked and sorted, and what it has at
/// each.
const WantedTree = struct { paths: []const safe_path.Checked, wanted: *const std.StringHashMapUnmanaged(TreeEntry) };

/// What stops a forced checkout, asked before anything is touched, so that
/// none stops half way: a file the index takes unseen with changes of its own
/// (`verifyUnwatched`), a submodule that would not move, and a directory
/// where the tree has a file or a link, holding anything but ignored files
/// and tracked ones the checkout removes. A single file in the way is
/// overwritten, as `force` says.
fn verifyForced(
    gpa: Allocator,
    io: Io,
    wt: Io.Dir,
    inputs: VerifyInputs,
    tree: WantedTree,
    options: CheckoutOptions,
    replaced: *Replaced,
) Error!void {
    try verifyUnwatched(gpa, io, wt, inputs, .{
        .rules = options.rules,
        .obstructions = options.obstructions,
        .programs = options.programs,
        .filter_report = options.filter_report,
    });
    if (options.rules.submodules) |mover| try verifySubmoduleMoves(gpa, io, wt, inputs, .{
        .mover = mover,
        .force = true,
        .obstructions = options.obstructions,
    });
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    // the caller's rules go back to the caller as they were
    const ignore_mark = if (options.rules.ignore) |rules| rules.mark() else null;
    var ignores: ?ignore.Checker = if (options.rules.ignore) |rules| .init(rules.*, .{ .wt = .of(wt), .behind = if (inputs.db) |db| rule_files.behind(inputs.index, db) else options.rules.behind }) else null;
    defer if (ignores) |*checker| {
        options.rules.ignore.?.* = checker.toStack();
        options.rules.ignore.?.popTo(ignore_mark.?);
    };
    var way: InTheWay = .{
        .arena = arena_instance.allocator(),
        .io = io,
        .wt = .of(wt),
        .index = inputs.index,
        .updates = inputs.updates,
        .ignores = if (ignores) |*checker| checker else null,
        .precompose = options.rules.precompose_unicode,
        .folded = .init(arena_instance.allocator(), inputs.index, options.rules.ignore_case),
    };
    var leading: LeadingDirs = .{};
    for (tree.paths) |checked| {
        try io.checkCancel();
        if (tree.wanted.get(checked.bytes).?.mode == .gitlink) continue;
        // Past a link or a file nothing is the working tree's: the
        // directory that replaces it holds nothing yet.
        if (!try leading.real(io, wt, if (checked.dirname()) |parent| parent.bytes else "")) continue;
        const found = try fs.statAt(io, wt, checked.bytes) orelse continue;
        if (found.kind != .directory or leavesSkipped(inputs.index, checked.bytes, tree.wanted.get(checked.bytes).?, options.left_out)) continue;
        if (try way.directoryGoes(checked.bytes)) continue;
        if (options.obstructions) |out| try out.untracked.append(out.gpa, try out.gpa.dupe(u8, checked.bytes));
        return error.UntrackedWouldBeOverwritten;
    }
    for (way.ignored.items) |path| try replaced.add(path);
}

/// Remove what the index has and the tree does not, from both, a conflict
/// with every stage it left, as git's `read-tree --reset -u` does. The
/// directories they were in are returned, for removing once empty. What
/// stops this half way leaves the index without what the disk has lost, and
/// with the rest.
fn removeUnwanted(
    arena: Allocator,
    io: Io,
    wt: Io.Dir,
    index: *Index,
    wanted: *const std.StringHashMapUnmanaged(TreeEntry),
    rules: Rules,
    outcome: *CheckoutOutcome,
) Error!std.StringHashMapUnmanaged(safe_path.Checked) {
    var removed_dirs: std.StringHashMapUnmanaged(safe_path.Checked) = .empty;
    var leading: LeadingDirs = .{};
    // They leave the index together, in its own order.
    var gone: std.ArrayList([]const u8) = .empty;
    defer index.removeMany(gone.items);
    for (index.entries.items) |entry| {
        try io.checkCancel();
        if (wanted.contains(entry.path)) continue;
        // A conflict's stages are one path, and lie beside each other.
        if (gone.items.len != 0 and std.mem.eql(u8, gone.items[gone.items.len - 1], entry.path)) continue;
        const path = try readable(entry.path, rules.protect);
        if (path.dirname()) |parent| {
            const kept = try arena.dupe(u8, parent.bytes);
            try removed_dirs.put(arena, kept, .{ .bytes = kept });
        }
        try gone.ensureUnusedCapacity(arena, 1);
        if (!try leading.real(io, wt, if (path.dirname()) |parent| parent.bytes else "")) {
            // Past a symbolic link: nothing of the working tree's to remove.
        } else if (entry.mode == .gitlink) {
            try removeGitlink(io, wt, path.bytes, rules);
        } else fs.deleteFile(io, wt, path.bytes) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.IsDir => {},
            else => |e| return e,
        };
        gone.appendAssumeCapacity(entry.path);
        outcome.removed += 1;
    }
    return removed_dirs;
}

/// Tracked children have now gone. Remove the empty directories they
/// occupied before attempting the atomic file replacements. A path the
/// checkout keeps as it is needs no look at the disk.
fn removeEmptiedDirectories(
    io: Io,
    wt: Io.Dir,
    index: *const Index,
    paths: []const safe_path.Checked,
    wanted: *const std.StringHashMapUnmanaged(TreeEntry),
    unchanged: Unchanged,
) Error!void {
    var leading: LeadingDirs = .{};
    for (paths) |checked| {
        const path = checked.bytes;
        const want = wanted.get(path).?;
        if (want.mode == .gitlink) continue;
        switch (unchanged) {
            .keep => if (keeps(index, path, want)) continue,
            .force => |left_out| if (leavesSkipped(index, path, want, left_out)) continue,
        }
        if (!try leading.real(io, wt, std.Io.Dir.path.dirnamePosix(path) orelse "")) continue;
        if (try fs.statAt(io, wt, path)) |found| {
            if (found.kind == .directory) try removeEmptyTree(io, wt, path);
        }
    }
}

/// Remove the directory at `path` with the empty ones it holds, which git
/// does not count as holding anything. One that holds anything else, written
/// since the caller looked included, is someone's work, or a submodule's
/// checkout: it stays, and is `error.UntrackedWouldBeOverwritten`.
pub fn removeEmptyTree(io: Io, wt: Io.Dir, path: []const u8) Self.Error!void {
    if (!try fs.removeEmptyTree(io, wt, path)) return error.UntrackedWouldBeOverwritten;
}

const gitmodules_path = ".gitmodules";

/// Put `.gitmodules` first in the sorted `paths`, when it is there: git
/// checks it out before anything else when it moves submodules
/// (`load_gitmodules_file`), so every move reads the names the new one
/// gives. `Path` is `[]const u8`, or `names.path.Checked` for paths
/// already checked.
pub fn gitmodulesFirst(comptime Path: type, paths: []Path) void {
    for (paths, 0..) |path, i| {
        const bytes: []const u8 = if (Path == safe_path.Checked) path.bytes else path;
        if (!std.mem.eql(u8, bytes, gitmodules_path)) continue;
        std.mem.rotate(Path, paths[0 .. i + 1], i);
        return;
    }
}

/// What `checkout` writes the tree's paths with.
const CheckoutWrite = struct {
    gpa: Allocator,
    io: Io,
    wt: aegis.own.Unowned(Io.Dir),
    index: *Index,
    changes: *IndexChanges,
    db: *Odb,
    conv: *convert.Session,
    tree_oid: Oid,
    wanted: *const std.StringHashMapUnmanaged(TreeEntry),
    force: bool,
    options: CheckoutOptions,
    outcome: *CheckoutOutcome,

    /// Refuse a file of `paths` that no conversion can be made for
    /// (`convert.Session.verifyToWorktree`), before anything is removed or
    /// written.
    fn verifyConversions(c: *const CheckoutWrite, paths: []const safe_path.Checked) Error!void {
        const attrs = c.options.rules.attrs orelse return;
        var scratch: std.heap.ArenaAllocator = .init(c.gpa);
        defer scratch.deinit();
        for (paths) |checked| {
            try c.io.checkCancel();
            const path = checked.bytes;
            const want = c.wanted.get(path).?;
            if (want.mode != .file and want.mode != .exec) continue;
            _ = scratch.reset(.retain_capacity);
            const applied = try attrs.lookup(scratch.allocator(), path, .file);
            // Most files have no attribute, and none of theirs is asked about.
            if (applied.items.len == 0 or try c.unchanged(path, want)) continue;
            c.conv.verifyToWorktree(path, applied) catch |err| {
                if (c.options.refusal) |r| r.set(null, path);
                return err;
            };
        }
    }

    /// Write `paths`, sorted, and then what a filter hands over late.
    fn run(c: *const CheckoutWrite, paths: []const safe_path.Checked) Error!void {
        try c.all(paths);
        try c.late();
    }

    /// Write `paths`, sorted. Regular files are written on tasks, a batch
    /// at a time; everything else, and everything a batch needs first,
    /// here and in order.
    fn all(c: *const CheckoutWrite, paths: []const safe_path.Checked) Error!void {
        var batch: WriteBatch = .{ .gpa = c.gpa, .workers = checkoutWorkers(c.options.workers) };
        defer batch.deinit();
        c.walk(&batch, paths) catch |err| {
            // A path that fails here leaves every path before it written, as
            // a checkout one file at a time leaves them, a canceled one too.
            const protection = c.io.swapCancelProtection(.blocked);
            defer _ = c.io.swapCancelProtection(protection);
            batch.flush(c.io, c.wt.get(), c.changes, c.outcome) catch |earlier| {
                // The batch's paths come before the one that failed, so a
                // checkout one file at a time would have stopped at theirs
                // first; a cancel is still the cancel.
                return if (err == error.Canceled) err else earlier;
            };
            return err;
        };
        try batch.flush(c.io, c.wt.get(), c.changes, c.outcome);
    }

    /// `all`'s walk over `paths`, leaving in `batch` what it has not yet
    /// written.
    fn walk(c: *const CheckoutWrite, batch: *WriteBatch, paths: []const safe_path.Checked) Error!void {
        var leading: LeadingDirs = .{ .hide = c.options.rules.hide_dot_files };
        for (paths) |checked| {
            try c.io.checkCancel();
            const path = checked.bytes;
            const want = c.wanted.get(path).?;
            if (try c.unchanged(path, want)) {
                c.outcome.unchanged += 1;
                continue;
            }
            if (checked.dirname()) |parent| {
                try leading.make(c.io, c.wt.get(), parent, c.force, c.options.refusal);
            }
            try c.one(batch, &leading, checked, want);
            // The moves of submodules read it from the disk or the index.
            if (c.options.rules.submodules != null and std.mem.eql(u8, path, gitmodules_path)) {
                try batch.flush(c.io, c.wt.get(), c.changes, c.outcome);
                try c.changes.apply();
            }
        }
    }

    /// Whether `path` is left as it is: kept with its local changes, or,
    /// with `force`, a file whose stat says it is the one the index has or
    /// whatever stands, or does not, where the index says there is none.
    fn unchanged(c: *const CheckoutWrite, path: []const u8, want: TreeEntry) Error!bool {
        if (!c.force and keeps(c.index, path, want)) return true;
        // A forced checkout moves every submodule to its commit, as git's
        // `oneway_merge` updates every gitlink under `--recurse-submodules`.
        if (want.mode == .gitlink and c.options.rules.submodules != null) return false;
        const entry = c.index.find(path) orelse return false;
        if (!keeps(c.index, path, want)) return false;
        if (leavesSkipped(c.index, path, want, c.options.left_out)) return true;
        if (c.index.isRacy(entry.*)) return false;
        const on_disk = try fs.statAt(c.io, c.wt.get(), path) orelse return false;
        return entry.matchesStat(on_disk.stat, c.options.rules.statCompare());
    }

    /// Write one path, or hand a regular file to `batch`, or leave one a
    /// filter delays for `late`.
    fn one(c: *const CheckoutWrite, batch: *WriteBatch, leading: *LeadingDirs, checked: safe_path.Checked, want: TreeEntry) Error!void {
        const path = checked.bytes;
        switch (want.mode) {
            .gitlink => {
                try writeGitlink(c.gpa, c.io, c.wt.get(), leading, .{ .path = checked, .oid = want.oid, .rules = c.options.rules, .force = c.force, .refusal = c.options.refusal });
                c.outcome.gitlinks += 1;
            },
            .symlink => {
                const found = try c.db.read(c.io, want.oid);
                defer c.db.allocator().free(found.bytes);
                if (try writeLink(c.io, c.wt.get(), checked, found.bytes, c.options.rules.symlinks)) c.outcome.symlinks_as_files += 1;
                // A link where a proved directory's name folds to it is
                // looked at again before anything is written under it.
                leading.forget();
                c.outcome.written += 1;
            },
            .file, .exec => {
                var scratch: std.heap.ArenaAllocator = .init(c.gpa);
                defer scratch.deinit();
                const a = scratch.allocator();
                const executable = want.mode == .exec;
                const applied: ?attributes.Attributes = if (c.options.rules.attrs) |attrs| try attrs.lookup(a, path, .file) else null;
                var blob = try FileBlob.open(c.gpa, c.io, c.db, c.conv, path, want.oid, applied);
                defer blob.deinit(c.gpa, c.io, c.db);
                const smudged: native.Content = switch (blob) {
                    .streamed => |*streamed| {
                        try writeFile(c.io, c.wt.get(), checked, .{ .stream = streamed }, executable, null);
                        c.outcome.written += 1;
                        return c.changes.written(c.io, c.wt.get(), path, want);
                    },
                    .filtered => |bytes| .{ .bytes = bytes },
                    .whole => |bytes| if (applied) |found| try c.conv.toWorktree(a, .{ .path = path, .blob = bytes, .applied = found }, .{
                        .blob = want.oid,
                        .treeish = c.tree_oid,
                        .can_delay = true,
                    }) else .{ .bytes = bytes },
                };
                switch (smudged) {
                    // Its index entry is added when it arrives.
                    .delayed => return,
                    .bytes => |bytes| {
                        if (try batch.add(checked, want, bytes, executable)) {
                            try batch.flush(c.io, c.wt.get(), c.changes, c.outcome);
                        }
                        return;
                    },
                    .file => try writeSmudged(c.io, c.wt.get(), checked, smudged, executable, null),
                }
                c.outcome.written += 1;
            },
            .tree => return error.UnsupportedEntry,
        }
        try c.changes.written(c.io, c.wt.get(), path, want);
    }

    /// Write the files a filter delayed, as it hands them over.
    fn late(c: *const CheckoutWrite) Error!void {
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        var leading: LeadingDirs = .{ .hide = c.options.rules.hide_dot_files };
        while (try c.conv.nextReady(arena.allocator())) |ready| {
            defer _ = arena.reset(.retain_capacity);
            const wanted = c.wanted.getEntry(ready.path).?;
            const want = wanted.value_ptr.*;
            const path = safe_path.checked(wanted.key_ptr.*, .{ .use = .worktree, .protect = c.options.rules.protect }) catch return error.UnsafePath;
            try writeLate(c.io, c.wt.get(), &leading, path, ready.content, .{ .executable = want.mode == .exec, .refusal = c.options.refusal });
            c.outcome.written += 1;
            try c.changes.written(c.io, c.wt.get(), path.bytes, want);
        }
    }
};

/// The directories above what a write puts into the working tree, as
/// git's `create_directories` and `has_symlink_leading_path` see them: each
/// is a directory on the disk, never followed through a symbolic link, so a
/// tree that writes a link and then a path under the link's name writes
/// into the working tree and nowhere else. The last directory proved is
/// remembered, as git's lstat cache remembers it, so sorted paths cost one
/// look per new directory.
const LeadingDirs = struct {
    buf: [4096]u8 = undefined,
    len: usize = 0,
    /// `core.hideDotFiles`, for each directory this makes.
    hide: fs.HideDotFiles = .none,
    /// How long the path of the first directory `make` made is, the highest
    /// of those one call makes; `null` until it makes one.
    made: ?usize = null,

    /// Make `dir` and the directories above it. A symbolic link or a file
    /// standing as one is replaced when `force`, as git's forced checkout
    /// replaces it; otherwise a link is refused as `.beyond_symlink`, and a
    /// file is `error.NotDir`.
    fn make(l: *LeadingDirs, io: Io, wt: Io.Dir, checked: safe_path.Checked, force: bool, refusal: ?*Refusal) Error!void {
        const dir = checked.bytes;
        var start = l.provenUpTo(dir);
        while (start < dir.len) {
            const end = std.mem.findScalarPos(u8, dir, start, '/') orelse dir.len;
            const sub = dir[0..end];
            if (try fs.statAt(io, wt, sub)) |found| {
                if (found.kind != .directory) {
                    if (!force) {
                        if (found.kind != .sym_link) return error.NotDir;
                        if (refusal) |out| out.set(.beyond_symlink, sub);
                        return error.UnsafePath;
                    }
                    try fs.deleteFile(io, wt, sub);
                    try wt.createDir(io, sub, .default_dir);
                    l.made = l.made orelse end;
                    fs.hideIfAsked(io, wt, sub, l.hide);
                }
            } else if (wt.createDir(io, sub, .default_dir)) |_| {
                l.made = l.made orelse end;
                fs.hideIfAsked(io, wt, sub, l.hide);
            } else |err| switch (err) {
                // Made since the look by someone else: a directory is as
                // good, anything else is looked at again next time.
                error.PathAlreadyExists => {
                    const now = try fs.statAt(io, wt, sub) orelse return err;
                    if (now.kind != .directory) return error.NotDir;
                },
                else => |e| return e,
            }
            start = end + 1;
        }
        l.remember(dir);
    }

    /// Whether `dir` and every directory above it is a directory on the
    /// disk: `false` for a symbolic link or a missing one, under which
    /// nothing of the working tree's is to be removed.
    fn real(l: *LeadingDirs, io: Io, wt: Io.Dir, dir: []const u8) fs.StatError!bool {
        var start = l.provenUpTo(dir);
        while (start < dir.len) {
            const end = std.mem.findScalarPos(u8, dir, start, '/') orelse dir.len;
            const found = try fs.statAt(io, wt, dir[0..end]) orelse return false;
            if (found.kind != .directory) return false;
            start = end + 1;
        }
        l.remember(dir);
        return true;
    }

    /// Where in `dir` the components not yet proved start.
    fn provenUpTo(l: *const LeadingDirs, dir: []const u8) usize {
        const proven = l.buf[0..l.len];
        if (proven.len == 0 or !std.mem.startsWith(u8, dir, proven)) return 0;
        if (dir.len == proven.len) return dir.len;
        return if (dir[proven.len] == '/') proven.len + 1 else 0;
    }

    fn remember(l: *LeadingDirs, dir: []const u8) void {
        l.len = if (dir.len <= l.buf.len) dir.len else 0;
        @memcpy(l.buf[0..l.len], dir[0..l.len]);
    }

    /// Forget what was proved, after the disk may have changed under it.
    fn forget(l: *LeadingDirs) void {
        l.len = 0;
    }
};

/// Whether every directory above `path` is a directory on the disk, none a
/// symbolic link and none missing: git's `has_symlink_or_noent_leading_path`
/// turned around. A caller about to remove or replace `path` itself, as
/// relic's merge and patch do, removes nothing when this is `false`.
pub fn realLeadingPath(io: Io, wt: Io.Dir, path: []const u8) fs.StatError!bool {
    const parent = std.Io.Dir.path.dirnamePosix(path) orelse return true;
    var leading: LeadingDirs = .{};
    return leading.real(io, wt, parent);
}

/// Whether `entry` is marked `skip-worktree` and a clean change to it
/// leaves the working tree alone: it has no file there, it is a
/// submodule's, or a file there is expected (`strays`, as `LeftOut` has it).
/// Any other that is there, which the check found as the index has it,
/// changes with the index, as git changes it.
pub fn staysOut(io: Io, wt: Io.Dir, entry: index_mod.Entry, strays: bool) Self.Error!bool {
    if (!entry.skip_worktree) return false;
    if (entry.mode == .gitlink or strays) return true;
    if (!try realLeadingPath(io, wt, entry.path)) return true;
    return try fs.statAt(io, wt, entry.path) == null;
}

/// Make the directories above `path` for a write that replaces whatever is
/// at it, refusing a symbolic link among them.
fn makeLeadingDirs(io: Io, wt: Io.Dir, path: safe_path.Checked, hide: fs.HideDotFiles) Error!void {
    const parent = path.dirname() orelse return;
    var leading: LeadingDirs = .{ .hide = hide };
    try leading.make(io, wt, parent, false, null);
}

/// Write a symlink to `target` at `path`, replacing whatever is there; or,
/// where `symlinks` is off or the platform refuses one, an ordinary file
/// holding the target. `true` when it was written as a file.
fn writeLink(io: Io, wt: Io.Dir, path: safe_path.Checked, target: []const u8, symlinks: bool) Error!bool {
    // Whatever is at the path is replaced next: a file that would not go is
    // the error the link or the write reports, and only a cancel is this
    // step's own.
    fs.deleteFile(io, wt, path.bytes) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => {},
    };
    if (symlinks) {
        // a link's target is what the link holds, written as git writes it: nothing is opened through it here
        // A filesystem that refuses the link gets a file holding the target
        // below, as git writes one; a cancel is this step's own.
        if (disk_names.symLink(io, wt, target, path.bytes)) |_| return false else |err| if (err == error.Canceled) return error.Canceled;
    }
    try writeFile(io, wt, path, .{ .bytes = target }, false, null);
    return true;
}

/// What a checkout syncs: the tree's paths and the directories it took
/// files out of. `updates` is what it changed; a path not there it left as
/// it was, and may not be on the disk. `null` is a forced checkout, which
/// leaves every path there but `staying`, which a sparse one leaves out.
const CheckedOut = struct {
    wanted: *const std.StringHashMapUnmanaged(TreeEntry),
    updates: ?*const std.array_hash_map.String(?TreeEntry),
    staying: []const index_mod.Entry,
    /// The paths `leavesSkipped` left.
    skipped: []const []const u8,
    removed: *const std.StringHashMapUnmanaged(safe_path.Checked),
};

// Sync existing paths too: a skipped write is not evidence of durability.
// Symlink bytes live in their directory; gitlinks belong to another store.
fn syncCheckout(arena: Allocator, io: Io, wt: Io.Dir, result: CheckedOut) Error!void {
    var dirs: std.StringHashMap(bool) = .init(arena);
    try dirs.put(".", true);
    var files: std.ArrayList(fs.Named) = .empty;
    var out: std.StringHashMapUnmanaged(void) = .empty;
    for (result.staying) |entry| try out.put(arena, entry.path, {});
    for (result.skipped) |path| try out.put(arena, path, {});
    var paths = result.wanted.iterator();
    while (paths.next()) |entry| {
        const path = entry.key_ptr.*;
        const written = if (result.updates) |updates| updates.contains(path) else !out.contains(path);
        const found = try fs.statAt(io, wt, path);
        if (found) |st| {
            if (st.kind == .file) try files.append(arena, .{ .dir = .of(wt), .sub_path = path });
        } else if (written and entry.value_ptr.mode != .gitlink) return error.FileNotFound;
        try addSyncParents(&dirs, path, written);
    }
    // Parents of removed files may now be absent; syncing their first
    // surviving ancestor makes the deletion durable.
    var deleted = result.removed.keyIterator();
    while (deleted.next()) |path| {
        const slot = try dirs.getOrPut(path.*);
        if (!slot.found_existing) slot.value_ptr.* = false;
        try addSyncParents(&dirs, path.*, false);
    }
    var directories: std.ArrayList(fs.Named) = .empty;
    var names = dirs.iterator();
    while (names.next()) |entry| {
        // A directory the checkout removed, or found gone, is not there to
        // sync; one it wrote into is, and its absence is the error.
        if (!entry.value_ptr.*) {
            const found = try fs.statAt(io, wt, entry.key_ptr.*) orelse continue;
            if (found.kind != .directory) continue;
        }
        try directories.append(arena, .{ .dir = .of(wt), .sub_path = entry.key_ptr.* });
    }
    try fs.syncAll(arena, io, files.items, directories.items);
}

fn addSyncParents(dirs: *std.StringHashMap(bool), path: []const u8, required: bool) Allocator.Error!void {
    var parent = std.Io.Dir.path.dirnamePosix(path);
    while (parent) |p| {
        const slot = try dirs.getOrPut(p);
        slot.value_ptr.* = if (slot.found_existing) slot.value_ptr.* or required else required;
        parent = std.Io.Dir.path.dirnamePosix(p);
    }
}

/// Whether the index already has `path` as the tree has it. Without `force`
/// a checkout leaves such a file exactly as it is without looking at it,
/// with whatever local changes it has, as git's checkout keeps them.
fn keeps(index: *const Index, path: []const u8, want: TreeEntry) bool {
    const entry = index.find(path) orelse return false;
    return entry.oid.eql(want.oid) and entry.mode == want.mode;
}

/// Whether a forced checkout leaves `path` as it is, a file there or none:
/// the index has it as the tree has it, marked `skip-worktree`, and no sparse
/// pattern brings it back. git's `oneway_merge` writes no such entry again.
fn leavesSkipped(index: *const Index, path: []const u8, want: TreeEntry, left_out: ?LeftOut) bool {
    if (!keeps(index, path, want) or !index.find(path).?.skip_worktree) return false;
    const patterns = (left_out orelse return true).patterns orelse return true;
    return sparse.leavesOut(patterns, path);
}

/// What a checkout does at the paths the index has as the tree has them.
const Unchanged = union(enum) {
    /// Leave each: `keeps`.
    keep,
    /// `CheckoutMode.force`, with what a sparse checkout leaves out:
    /// `leavesSkipped`.
    force: ?LeftOut,
};

/// How many tasks write a checkout's files: zero is four, or fewer where
/// the machine has fewer processors. Past four, files created at once in
/// one tree cost more than they save on APFS.
fn checkoutWorkers(asked: usize) usize {
    if (asked != 0) return asked;
    const cpus = std.Thread.getCpuCount() catch 1;
    return @max(1, @min(cpus, 4));
}

/// Regular files to write, gathered on the calling task and written on
/// tasks of its `Io`. A batch ends by its bytes and its count alone, so
/// which files are attempted together never depends on how many tasks
/// write them; every file in a batch is attempted, each one that was
/// written goes into the index, and the error a batch returns is its
/// first file's in path order.
const WriteBatch = struct {
    gpa: Allocator,
    workers: usize,
    arena: std.heap.ArenaAllocator.State = .{},
    jobs: std.ArrayList(Job) = .empty,
    bytes: usize = 0,

    const max_bytes = 16 << 20;
    const max_files = 1024;
    /// git's `checkout.thresholdForParallelism`.
    const parallel_threshold = 100;

    comptime {
        // A full batch is one worth spreading over tasks.
        assert.invariant(parallel_threshold < max_files, "a full batch is one worth spreading over tasks");
    }

    const Job = struct {
        path: safe_path.Checked,
        want: TreeEntry,
        bytes: []const u8,
        executable: bool,
        result: Error!?fs.Stat = error.Canceled,
    };

    fn deinit(b: *WriteBatch) void {
        b.jobs.deinit(b.gpa);
        var arena = b.arena.promote(b.gpa);
        arena.deinit();
        b.* = undefined;
    }

    /// Take a copy of a file to write; `true` when the batch is full.
    fn add(b: *WriteBatch, path: safe_path.Checked, want: TreeEntry, bytes: []const u8, executable: bool) Allocator.Error!bool {
        var arena = b.arena.promote(b.gpa);
        defer b.arena = arena.state;
        const owned = try arena.allocator().dupe(u8, bytes);
        // A full batch is flushed before another file is added.
        assert.invariant(b.jobs.items.len < max_files, "a full batch is flushed before another file is added");
        try b.jobs.append(b.gpa, .{ .path = path, .want = want, .bytes = owned, .executable = executable });
        b.bytes += bytes.len;
        return b.bytes >= max_bytes or b.jobs.items.len >= max_files;
    }

    fn flush(b: *WriteBatch, io: Io, wt: Io.Dir, changes: *IndexChanges, outcome: *CheckoutOutcome) Error!void {
        if (b.jobs.items.len == 0) return;
        defer {
            b.jobs.clearRetainingCapacity();
            b.bytes = 0;
            var arena = b.arena.promote(b.gpa);
            _ = arena.reset(.retain_capacity);
            b.arena = arena.state;
        }
        var next = Claimed.init(Claims.fromRaw(0));
        // A batch of a few files is written here, as git writes fewer than
        // its `checkout.thresholdForParallelism` of them.
        const tasks = if (b.jobs.items.len < parallel_threshold) 1 else @min(b.workers, b.jobs.items.len);
        var group: Io.Group = .init;
        var spawned: usize = 1;
        while (spawned < tasks) : (spawned += 1) {
            const started = if (group.concurrent(io, run, .{ io, wt, b.jobs.items, &next })) |_| true else |err| switch (err) {
                // Where no task more can be had, those started write the rest.
                error.ConcurrencyUnavailable => false,
            };
            if (!started) break;
        }
        // This task writes too; with no others it writes them all.
        run(io, wt, b.jobs.items, &next);
        // It stops only once every job is claimed, so none is read below
        // with the result it started with.
        assert.invariant(next.load(.monotonic).compare(Claims.fromRaw(b.jobs.items.len)) != .lt, "every job is claimed before the results are read");
        // A cancel that lands in the wait is returned once what was
        // written is recorded, though every job may have finished first.
        var first: ?Error = null;
        group.await(io) catch |err| {
            group.cancel(io);
            first = err;
        };
        for (b.jobs.items) |*job| {
            const stat = job.result catch |err| {
                if (first == null or err == error.Canceled) first = err;
                continue;
            };
            fs.hideIfAsked(io, wt, job.path.bytes, changes.rules.hide_dot_files);
            try changes.record(job.path.bytes, job.want, stat);
            outcome.written += 1;
        }
        if (first) |err| return err;
    }

    /// How many jobs the tasks have claimed: each takes the next one by
    /// its index until none is left.
    const Claims = aegis.units.Count(Job, usize);
    const Claimed = aegis.Atomic(Claims);

    fn run(io: Io, wt: Io.Dir, jobs: []Job, next: *Claimed) void {
        while (true) {
            const claim = next.fetchAddWrapping(Claims.fromRaw(1), .monotonic);
            if (claim.compare(.fromRaw(jobs.len)) != .lt) return;
            const at = claim.raw();
            const job = &jobs[at];
            job.result = write(io, wt, job);
        }
    }

    fn write(io: Io, wt: Io.Dir, job: *const Job) Error!?fs.Stat {
        try writeFile(io, wt, job.path, .{ .bytes = job.bytes }, job.executable, null);
        const after = try fs.statAt(io, wt, job.path.bytes);
        return if (after) |found| found.stat else null;
    }
};

/// What a checkout has written, on its way into the index. A path the index
/// has is changed where it is; those it does not have join it together, in
/// one pass, since each one joining alone moves every entry after it.
const IndexChanges = struct {
    gpa: Allocator,
    index: *Index,
    rules: Rules,
    /// Whether an entry keeps its `skip-worktree` mark when it changes or is
    /// written again, as git's `unpack_trees` has it where no sparse patterns
    /// say what the mark is to be.
    keep_skipped: bool = false,
    /// What `apply` adds, in place of any conflict there. The paths are the
    /// checkout's own.
    joining: std.ArrayList(index_mod.Entry) = .empty,

    fn deinit(c: *IndexChanges) void {
        c.joining.deinit(c.gpa);
        c.* = undefined;
    }

    /// Stat what was just written at `path` and record it.
    fn written(c: *IndexChanges, io: Io, wt: Io.Dir, path: []const u8, want: TreeEntry) Error!void {
        fs.hideIfAsked(io, wt, path, c.rules.hide_dot_files);
        const after = try fs.statAt(io, wt, path);
        try c.record(path, want, if (after) |found| found.stat else null);
    }

    /// Record a path just written with the stat it was found with. Where the
    /// index has what was written its entry stays, an assume-unchanged mark
    /// with it, as git's does. `path` is kept until `apply`.
    fn record(c: *IndexChanges, path: []const u8, want: TreeEntry, stat: ?fs.Stat) Error!void {
        var entry: index_mod.Entry = .{ .path = path, .oid = want.oid, .mode = want.mode };
        if (c.index.find(path)) |old| {
            if (old.mode == want.mode and old.oid.eql(want.oid)) {
                entry = old.*;
                entry.path = path;
                // It has content now, and no monitor has seen it.
                entry.intent_to_add = false;
                entry.fsmonitor_valid = false;
            }
            // It is on the disk now.
            entry.skip_worktree = old.skip_worktree and c.keep_skipped;
        }
        if (stat) |found| c.rules.fillStat(&entry, found);
        if (c.index.find(path) != null) return c.index.add(entry);
        // Refused here, so that one path no index takes keeps no other out.
        try c.index.verifyPath(entry);
        try c.joining.append(c.gpa, entry);
    }

    /// Bring the index up to everything recorded.
    fn apply(c: *IndexChanges) Error!void {
        defer c.joining.clearRetainingCapacity();
        try c.index.addMany(c.joining.items);
        for (c.joining.items) |entry| _ = try c.index.resolveStages(entry.path);
    }

    /// `apply` once the writing ended, as `result` says it did: what was
    /// written before an error is in the index all the same.
    fn settle(c: *IndexChanges, result: Error!void) Error!void {
        c.apply() catch |err| {
            result catch |first| if (first == error.Canceled) return first;
            return err;
        };
        return result;
    }
};

/// What `addResolved` did: the unmerged paths it staged, or, when a file
/// still holds a conflict marker, those files and nothing staged.
pub const ResolvedOutcome = struct {
    pub const Error = ErrorNamespace.Error;

    /// Paths staged, each unmerged before; empty when `unresolved` is not.
    staged: []const []const u8,
    /// Files still holding a conflict marker, git's "the following paths
    /// still have conflict markers".
    unresolved: []const []const u8,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(o: *ResolvedOutcome) void {
        o.arena.deinit();
        o.* = undefined;
    }
};

/// git 2.56's `add --resolved`: every unmerged path that `options.paths`
/// names staged as `addAll` stages it, its file or its removal,
/// and nothing else, so a local change elsewhere stays unstaged. A regular
/// file with a line that is a conflict marker of its `conflict-marker-size`
/// (seven unless set) stages nothing at all, and so does a path that names
/// nothing, `error.PathspecUnmatched`.
pub fn addResolved(
    gpa: Allocator,
    io: Io,
    wt: Io.Dir,
    inputs: Inputs,
    options: AddOptions,
) Self.Error!ResolvedOutcome {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();
    if (options.paths) |paths| try refuseUnmatched(arena, io, wt, .{ .index = inputs.index }, paths, options.refusal);
    var unmerged: std.ArrayList([]const u8) = .empty;
    for (inputs.index.entries.items) |entry| {
        if (entry.stage == 0) continue;
        if (options.paths) |paths| if (!try paths.matchesEntry(io, entry.path, entry.mode == .gitlink)) continue;
        if (unmerged.items.len != 0 and std.mem.eql(u8, unmerged.items[unmerged.items.len - 1], entry.path)) continue;
        try unmerged.append(arena, try arena.dupe(u8, entry.path));
    }
    var unresolved: std.ArrayList([]const u8) = .empty;
    {
        if (options.rules.attrs) |attrs| attrs.leave();
        defer if (options.rules.attrs) |attrs| attrs.leave();
        for (unmerged.items) |path| {
            const found = (try fs.statAt(io, wt, path)) orelse continue;
            if (found.kind != .file) continue;
            if (try hasConflictMarkers(arena, io, wt, path, try markerSize(arena, io, wt, options.rules.over(inputs.index, inputs.db), path))) try unresolved.append(arena, path);
        }
    }
    if (unresolved.items.len != 0) return .{ .staged = &.{}, .unresolved = unresolved.items, .arena = arena_state };
    for (unmerged.items) |path| {
        var each = options;
        each.stage_deletions = true;
        // git's `--resolved` does not ask the sparse patterns.
        each.sparse = true;
        _ = try addFrom(gpa, io, wt, inputs, each, .{ .at = path });
    }
    return .{ .staged = unmerged.items, .unresolved = &.{}, .arena = arena_state };
}

/// Whether `path` is `top` or lies under it.
fn isUnder(path: []const u8, top: []const u8) bool {
    return std.mem.startsWith(u8, path, top) and (path.len == top.len or path[top.len] == '/');
}

/// The length of a conflict marker in the file at `path`. Its directories'
/// `.gitattributes` are entered first; `addResolved` leaves them after its
/// scan.
fn markerSize(arena: Allocator, io: Io, wt: Io.Dir, rules: Rules, path: []const u8) Self.Error!u32 {
    const attrs = rules.attrs orelse return 7;
    try attrs.enter(io, rules.from(wt), path);
    return (try attrs.lookup(arena, path, .file)).conflictMarkerSize();
}

/// git's `has_conflict_markers`: a line of the file that is a conflict
/// marker, read until one is found or a line looks binary.
fn hasConflictMarkers(arena: Allocator, io: Io, wt: Io.Dir, path: []const u8, size: u32) Self.Error!bool {
    const bytes = (try fs.readFileAlloc(arena, io, wt, path, std.math.maxInt(u32))) orelse return false;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        // The line as git's `strbuf_getwholeline` has it: with its newline,
        // but for a last line without one.
        const whole = if (lines.index) |next| bytes[next - line.len - 1 .. next] else line;
        if (isConflictMarkerLine(whole, size)) return true;
        // git's `buffer_is_binary`: a NUL in the first 8000 bytes.
        if (std.mem.findScalar(u8, whole[0..@min(whole.len, 8000)], 0) != null) return false;
    }
    return false;
}

/// git's `is_conflict_marker_line`: `size` of one of `<=>|`, then a space
/// after `<` and `>`, whitespace after `=` and `|`.
fn isConflictMarkerLine(line: []const u8, size: u32) bool {
    if (line.len < size + 1) return false;
    const first = line[0];
    if (std.mem.findScalar(u8, "=><|", first) == null) return false;
    for (line[1..size]) |c| if (c != first) return false;
    if ((first == '<' or first == '>') and line[size] != ' ') return false;
    return ctype.isSpace(line[size]);
}

/// Put the tree's own `.gitattributes` files into `attrs`, each at the depth
/// its directory is at. The text lives in `arena`; the caller takes the
/// levels out again before the arena goes. A later `Attrs.enter` reads the
/// working tree's file only for a directory the tree has none in, which is
/// how git reads attributes while it checks a tree out: from the index it
/// is writing first.
pub fn addTreeAttributes(
    arena: Allocator,
    io: Io,
    db: *Odb,
    attrs: *attributes.Attrs,
    wanted: *const std.StringHashMapUnmanaged(TreeEntry),
) Self.Error!void {
    if (attrs.from_tree) return;
    var it = wanted.iterator();
    while (it.next()) |item| {
        const path = item.key_ptr.*;
        const base = if (std.mem.eql(u8, path, ".gitattributes"))
            ""
        else if (std.mem.endsWith(u8, path, "/.gitattributes"))
            path[0 .. path.len - "/.gitattributes".len]
        else
            continue;
        if (!item.value_ptr.mode.isBlob() or item.value_ptr.mode == .symlink) continue;
        const found = try db.read(io, item.value_ptr.oid);
        defer db.allocator().free(found.bytes);
        const depth: u32 = if (base.len == 0) 0 else @intCast(std.mem.count(u8, base, "/") + 1);
        try attrs.addText(try arena.dupe(u8, found.bytes), .{ .base = base, .source = path, .precedence = depth + 1, .form = .blob });
    }
}

fn writeSmudged(io: Io, wt: Io.Dir, path: safe_path.Checked, smudged: native.Content, executable: bool, replacing: ?Standing) Error!void {
    var content = smudged;
    switch (content) {
        .bytes => |bytes| try writeFile(io, wt, path, .{ .bytes = bytes }, executable, replacing),
        .file => |*file| {
            defer file.deinit(io);
            try writeFile(io, wt, path, .{ .file = .of(file.borrow().*) }, executable, replacing);
        },
        .delayed => unreachable,
    }
}

const LateWrite = struct { executable: bool, refusal: ?*Refusal };

/// Write a file a filter handed over after the others. `leading` starts
/// with nothing proved: a link written since the file was delayed may stand
/// where its directory did, by the same name or one the filesystem folds to
/// it, and then the file is refused, never written through the link nor in
/// its place.
fn writeLate(io: Io, wt: Io.Dir, leading: *LeadingDirs, path: safe_path.Checked, content: native.Content, options: LateWrite) Error!void {
    if (path.dirname()) |parent| leading.make(io, wt, parent, false, options.refusal) catch |err| {
        var refused = content;
        if (refused == .file) refused.file.deinit(io);
        return err;
    };
    try writeSmudged(io, wt, path, content, options.executable, null);
}

/// One path `writePaths` puts into the working tree.
pub const PathWrite = struct {
    path: []const u8,
    /// The mode and blob to write, or `null` to remove the file.
    blob: ?Blob,
    /// Whether the index follows: the path's entry becomes `blob` at stage
    /// zero, or leaves with the file, and the stages of a conflict there are
    /// remembered as `Index.recordResolveUndo` has them; and an entry whose
    /// name is a directory above it, or that is below it, goes, as git's
    /// index lets it replace them, but for the stages of a conflict, which
    /// stay. `false` leaves the index to the caller, which is how a
    /// conflict's stages sit beside the marked-up file.
    index: bool = true,

    /// A mode and a blob's name.
    pub const Blob = struct { mode: object.Mode, oid: Oid };
};

/// `checkout-index -f` for the named paths only: write each blob into the
/// working tree, or remove the file, and bring the index along. Nothing
/// else in either is touched, so a caller that has decided which paths may
/// change — a merge that has checked none of them holds local changes —
/// changes exactly those. Removals happen before writes, so a file may give
/// way to a directory of the same name. A file is written as a checkout
/// writes it, through the same line-ending conversion, smudge filters and
/// LFS, and one a filter hands over late is written after the others.
///
/// `git checkout [<tree>] -- <path>` is this with `force` and
/// `replace_directories`.
pub fn writePaths(
    gpa: Allocator,
    io: Io,
    wt: Io.Dir,
    inputs: PathInputs,
    options: CheckoutOptions,
) Self.Error!CheckoutOutcome {
    return writePathsWhere(gpa, io, wt, inputs, options, null);
}

/// The `.gitattributes` among the writes the index follows.
const StagedWrites = struct {
    now: std.StringHashMapUnmanaged(attributes.Behind.Change) = .empty,
    node: attributes.Behind.Changes = .{ .find = find },

    fn find(node: *const attributes.Behind.Changes, _: Io, path: []const u8) attributes.Error!?attributes.Behind.Change {
        const s: *const StagedWrites = @alignCast(@fieldParentPtr("node", node)); // find is installed only on a StagedWrites' node
        return s.now.get(path);
    }
};

/// What became of one write that goes only where nothing stands.
const Landed = union(enum) {
    /// Something stood at the path when its turn came, and was left alone.
    occupied,
    /// Written, with the stat the file had then: what is done to it later
    /// is a change.
    written: ?fs.Stat,
};

/// `writePaths`; with `landed`, one for each of the writes, a path where
/// something stands by its turn is left alone, however late a filter makes
/// that, and each one's end is put there.
fn writePathsWhere(
    gpa: Allocator,
    io: Io,
    wt: Io.Dir,
    inputs: PathInputs,
    options: CheckoutOptions,
    landed: ?[]Landed,
) Error!CheckoutOutcome {
    const index = inputs.index;
    const db = inputs.db;
    const writes = inputs.writes;
    var outcome: CheckoutOutcome = .{};
    if (options.rules.attrs) |attrs| attrs.leave();
    defer if (options.rules.attrs) |attrs| attrs.leave();
    // Each path as checked, for everything below to reach it by.
    const checked = try gpa.alloc(safe_path.Checked, writes.len);
    defer gpa.free(checked);
    for (writes, checked) |w, *out| {
        const symlink = if (w.blob) |b| b.mode == .symlink else false;
        var refused: safe_path.Refusal = undefined;
        out.* = safe_path.checked(w.path, .{ .use = .worktree, .protect = options.rules.protect, .symlink = symlink, .refusal = &refused }) catch {
            if (options.refusal) |r| r.set(refused.reason, w.path);
            return error.UnsafePath;
        };
    }

    var conv: convert.Session = .open(gpa, io, .{
        .wt = .of(wt),
        .kind = db.objectFormat(),
        .core = options.rules.core,
        .filters = options.rules.filters,
        .programs = options.programs,
        .report = options.filter_report,
    });
    defer conv.deinit(io);

    var going: Replaced = .init(gpa);
    defer going.deinit();
    if (inputs.replace_directories) try findReplaced(gpa, io, wt, inputs, options, &going);
    try removePaths(gpa, io, wt, index, writes, checked, options.remove_empty_directories, &outcome);
    try going.remove(io, wt);
    var changes: IndexChanges = .{ .gpa = gpa, .index = index, .rules = options.rules };
    defer changes.deinit();

    // A path's own index is what git reads by then: the writes' entries are
    // in it before the first file is written.
    var staged: StagedWrites = .{};
    defer staged.now.deinit(gpa);
    for (writes) |w| if (w.index and std.mem.eql(u8, std.Io.Dir.path.basenamePosix(w.path), ".gitattributes")) {
        try staged.now.put(gpa, w.path, if (w.blob) |b| .{ .blob = b.oid } else .gone);
    };
    var writes_options = options;
    writes_options.rules.behind = rule_files.behind(index, db).changedBy(&staged.node);

    const writing: PathsWrite = .{
        .gpa = gpa,
        .io = io,
        .wt = .of(wt),
        .changes = &changes,
        .db = db,
        .conv = &conv,
        .force = inputs.force,
        .options = writes_options,
        .outcome = &outcome,
        .landed = landed,
    };
    try changes.settle(writing.run(writes, checked));
    for (writes) |w| if (w.index and w.blob != null) try index.takeRoom(w.path);
    outcome.native_fallbacks = conv.fallbackCount();
    return outcome;
}

/// List in `going` what is to be gone before a directory gives way to a file
/// or a link of `inputs.writes`, as `PathInputs.replace_directories` says.
/// Every directory is asked about, and nothing is touched.
fn findReplaced(gpa: Allocator, io: Io, wt: Io.Dir, inputs: PathInputs, options: CheckoutOptions, going: *Replaced) Error!void {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var leading: LeadingDirs = .{};
    var directories: std.ArrayList([]const u8) = .empty;
    for (inputs.writes) |w| {
        try io.checkCancel();
        const want = w.blob orelse continue;
        if (want.mode == .gitlink) continue;
        // Past a link or a file nothing is the working tree's.
        if (!try leading.real(io, wt, std.Io.Dir.path.dirnamePosix(w.path) orelse "")) continue;
        const found = try fs.statAt(io, wt, w.path) orelse continue;
        if (found.kind == .directory) try directories.append(arena, w.path);
    }
    if (directories.items.len == 0) return;

    var updates: std.array_hash_map.String(?TreeEntry) = .empty;
    for (directories.items) |path| for (inputs.index.under(path)) |entry| try updates.put(arena, entry.path, null);
    for (inputs.writes) |w| try updates.put(arena, w.path, if (w.blob) |b| .{ .mode = b.mode, .oid = b.oid } else null);
    // the caller's rules go back to the caller as they were
    const ignore_mark = if (options.rules.ignore) |rules| rules.mark() else null;
    var ignores: ?ignore.Checker = if (options.rules.ignore) |rules| .init(rules.*, .{ .wt = .of(wt), .behind = rule_files.behind(inputs.index, inputs.db) }) else null;
    defer if (ignores) |*checker| {
        options.rules.ignore.?.* = checker.toStack();
        options.rules.ignore.?.popTo(ignore_mark.?);
    };
    var way: InTheWay = .{
        .arena = arena,
        .io = io,
        .wt = .of(wt),
        .index = inputs.index,
        .updates = &updates,
        .takes_untracked = true,
        .ignores = if (ignores) |*checker| checker else null,
        .precompose = options.rules.precompose_unicode,
        .folded = .init(arena, inputs.index, options.rules.ignore_case),
    };
    for (directories.items) |path| {
        if (try way.directoryGoes(path)) continue;
        if (options.obstructions) |out| try out.untracked.append(out.gpa, try out.gpa.dupe(u8, path));
        return error.UntrackedWouldBeOverwritten;
    }
    for (directories.items) |path| for (inputs.index.under(path)) |entry| {
        const file = try readable(entry.path, options.rules.protect);
        if (!try leading.real(io, wt, if (file.dirname()) |parent| parent.bytes else "")) continue;
        const found = try fs.statAt(io, wt, file.bytes) orelse continue;
        if (found.kind != .directory) try going.add(file.bytes);
    };
    for (way.ignored.items) |path| try going.add(path);
}

/// What `writePaths` writes its paths with.
const PathsWrite = struct {
    gpa: Allocator,
    io: Io,
    wt: aegis.own.Unowned(Io.Dir),
    changes: *IndexChanges,
    db: *Odb,
    conv: *convert.Session,
    /// `PathInputs.force`.
    force: bool,
    options: CheckoutOptions,
    outcome: *CheckoutOutcome,
    landed: ?[]Landed,

    /// Write what `writes` puts, each at its path in `checked`, in order,
    /// and then what a filter hands over late.
    fn run(p: *const PathsWrite, writes: []const PathWrite, checked: []const safe_path.Checked) Error!void {
        // What a filter delays, by its path: its place in `writes`.
        var waiting: std.StringHashMapUnmanaged(usize) = .empty;
        defer waiting.deinit(p.gpa);
        const io = p.io;
        const wt = p.wt.get();
        const options = p.options;
        var leading: LeadingDirs = .{ .hide = options.rules.hide_dot_files };
        for (writes, checked, 0..) |w, path, i| {
            try io.checkCancel();
            const want = w.blob orelse continue;
            if (path.dirname()) |parent| try leading.make(io, wt, parent, p.force, options.refusal);
            if (try fs.statAt(io, wt, path.bytes)) |found| {
                if (p.landed) |landed| {
                    landed[i] = .occupied;
                    continue;
                }
                // An empty directory gives way; one with anything in it is
                // someone's work, or a submodule's checkout.
                if (found.kind == .directory and want.mode != .gitlink) try removeEmptyTree(io, wt, path.bytes);
            }
            switch (want.mode) {
                .gitlink => {
                    try writeGitlink(p.gpa, io, wt, &leading, .{ .path = path, .oid = want.oid, .rules = options.rules, .force = p.force, .refusal = options.refusal });
                    p.outcome.gitlinks += 1;
                },
                .symlink => {
                    const found = try p.db.read(io, want.oid);
                    defer p.db.allocator().free(found.bytes);
                    if (try writeLink(io, wt, path, found.bytes, options.rules.symlinks)) p.outcome.symlinks_as_files += 1;
                    leading.forget();
                    p.outcome.written += 1;
                },
                .file, .exec => {
                    if (!try writePathFile(p.gpa, io, wt, p.db, p.conv, path, want, options.rules)) {
                        try waiting.put(p.gpa, w.path, i);
                        continue;
                    }
                    p.outcome.written += 1;
                },
                .tree => return error.UnsupportedEntry,
            }
            if (p.landed) |landed| landed[i] = try p.justWritten(path);
            if (!w.index) continue;
            try p.changes.written(io, wt, path.bytes, .{ .mode = want.mode, .oid = want.oid });
            // The moves of submodules read it from the disk or the index.
            if (options.rules.submodules != null and std.mem.eql(u8, path.bytes, gitmodules_path)) try p.changes.apply();
        }

        var late: std.heap.ArenaAllocator = .init(p.gpa);
        defer late.deinit();
        leading.forget();
        while (try p.conv.nextReady(late.allocator())) |ready| {
            defer _ = late.reset(.retain_capacity);
            const i = waiting.get(ready.path).?;
            const want = writes[i].blob.?;
            if (p.landed) |landed| if (try fs.statAt(io, wt, checked[i].bytes) != null) {
                var unused = ready.content;
                if (unused == .file) unused.file.deinit(io);
                landed[i] = .occupied;
                continue;
            };
            try writeLate(io, wt, &leading, checked[i], ready.content, .{ .executable = want.mode == .exec, .refusal = options.refusal });
            if (p.landed) |landed| landed[i] = try p.justWritten(checked[i]);
            p.outcome.written += 1;
            if (writes[i].index) try p.changes.written(io, wt, checked[i].bytes, .{ .mode = want.mode, .oid = want.oid });
        }
    }

    fn justWritten(p: *const PathsWrite, path: safe_path.Checked) Error!Landed {
        fs.hideIfAsked(p.io, p.wt.get(), path.bytes, p.options.rules.hide_dot_files);
        const after = try fs.statAt(p.io, p.wt.get(), path.bytes);
        return .{ .written = if (after) |found| found.stat else null };
    }
};

/// The removals of `writePaths`, made before any write so a file may give
/// way to a directory of the same name. The entries go together, and those
/// of the files already removed go when one fails.
fn removePaths(
    gpa: Allocator,
    io: Io,
    wt: Io.Dir,
    index: *Index,
    writes: []const PathWrite,
    checked: []const safe_path.Checked,
    remove_empty_directories: bool,
    outcome: *CheckoutOutcome,
) Error!void {
    var leading: LeadingDirs = .{};
    var gone: std.ArrayList([]const u8) = .empty;
    defer {
        order.bytes([]const u8, gone.items);
        index.removeMany(gone.items);
        gone.deinit(gpa);
    }
    for (writes, checked) |w, path| {
        if (w.blob != null) continue;
        try gone.ensureUnusedCapacity(gpa, 1);
        // A file past a symbolic link is not the working tree's to remove.
        if (try leading.real(io, wt, if (path.dirname()) |parent| parent.bytes else "")) fs.deleteFile(io, wt, path.bytes) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => {},
            else => |e| return e,
        };
        if (w.index) {
            for ([_]u2{ 1, 2, 3 }) |stage| if (index.findStage(w.path, stage)) |entry| try index.recordResolveUndo(entry.*);
            gone.appendAssumeCapacity(w.path);
        }
        outcome.removed += 1;
        if (remove_empty_directories) {
            if (path.dirname()) |parent| try removeEmptyDirectories(io, wt, parent);
        }
    }
}

/// Write one regular file of `writePaths` as a checkout writes it. `false`
/// when a filter delays it, to be handed over later.
fn writePathFile(
    gpa: Allocator,
    io: Io,
    wt: Io.Dir,
    db: *Odb,
    conv: *convert.Session,
    checked: safe_path.Checked,
    want: PathWrite.Blob,
    rules: Rules,
) Error!bool {
    const path = checked.bytes;
    aegis.assert.invariant(want.mode == .file or want.mode == .exec, "want.mode == .file or want.mode == .exec");
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const executable = want.mode == .exec;
    const applied: ?attributes.Attributes = if (rules.attrs) |attrs| blk: {
        try attrs.enter(io, rules.from(wt), path);
        break :blk try attrs.lookup(a, path, .file);
    } else null;
    var blob = try FileBlob.open(gpa, io, db, conv, path, want.oid, applied);
    defer blob.deinit(gpa, io, db);
    const smudged: native.Content = switch (blob) {
        .streamed => |*streamed| {
            try writeFile(io, wt, checked, .{ .stream = streamed }, executable, null);
            if (rules.attrs) |attrs| attrs.written(path);
            return true;
        },
        .filtered => |bytes| .{ .bytes = bytes },
        .whole => |bytes| if (applied) |found| try conv.toWorktree(a, .{ .path = path, .blob = bytes, .applied = found }, .{
            .blob = want.oid,
            .can_delay = true,
        }) else .{ .bytes = bytes },
    };
    if (smudged == .delayed) return false;
    try writeSmudged(io, wt, checked, smudged, executable, null);
    if (rules.attrs) |attrs| attrs.written(path);
    return true;
}

/// What `writeEntry` left on the disk.
pub const Written = struct {
    /// The file's stat after writing, for the index.
    stat: fs.Stat,
    /// A symlink written as an ordinary file holding its target, because the
    /// platform or `core.symlinks` refuses a real one.
    symlink_as_file: bool = false,
};

pub const WriteEntryOptions = struct {
    db: *Odb,
    conv: *convert.Session,
    path: []const u8,
    mode: object.Mode,
    oid: Oid,
    rules: Rules,
    /// What the caller last saw at the path. Anything else there once the
    /// entry is ready to take its place is left, and the write is
    /// `error.LocalChangesWouldBeOverwritten`. A write by another program
    /// between that look and the rename right after it is lost. A gitlink
    /// takes a directory that stood there as it is, with all it holds.
    replacing: ?Standing = null,
};

/// What stands at a path of the working tree, a file by its bytes as they
/// are on the disk and nothing converted: `WriteEntryOptions.replacing`.
pub const Standing = union(enum) {
    pub const Error = ErrorNamespace.Error;

    absent,
    directory,
    /// Its bytes hashed as a blob's.
    file: struct { oid: Oid, executable: bool },
    /// Its target hashed as a blob's.
    link: Oid,
    /// A socket, a device or the like.
    special,

    /// Look at `path`, hashing by `kind`. A path under a symbolic link has
    /// nothing at it, being no path of the working tree.
    pub fn at(io: Io, wt: Io.Dir, kind: hash.Kind, path: safe_path.Checked) Self.Error!Standing {
        return try reached(io, wt, kind, path) orelse .absent;
    }

    /// `at`, or `null` where one of the directories above `path` is missing
    /// or is no directory.
    fn reached(io: Io, wt: Io.Dir, kind: hash.Kind, path: safe_path.Checked) Self.Error!?Standing {
        if (!try realLeadingPath(io, wt, path.bytes)) return null;
        const found = (try fs.statAt(io, wt, path.bytes)) orelse return .absent;
        return switch (found.kind) {
            .directory => .directory,
            .file => .{ .file = .{ .oid = try hashFile(io, wt, kind, path), .executable = found.executable } },
            .sym_link => {
                var buf: [input.max_link_len]u8 = undefined;
                return .{ .link = hash.Hasher.object(kind, "blob", try input.link(io, wt, path.bytes, &buf)) };
            },
            else => .special,
        };
    }

    pub fn eql(a: Standing, b: Standing) bool {
        return switch (a) {
            .absent, .directory, .special => std.meta.activeTag(a) == std.meta.activeTag(b),
            .file => |file| b == .file and file.executable == b.file.executable and file.oid.eql(b.file.oid),
            .link => |oid| b == .link and oid.eql(b.link),
        };
    }

    /// `error.LocalChangesWouldBeOverwritten` where `path` holds anything
    /// else by now, and where a directory above it is missing or is a link:
    /// what is renamed to `path` then goes somewhere else.
    pub fn require(was: Standing, io: Io, wt: Io.Dir, path: safe_path.Checked) Self.Error!void {
        const kind = switch (was) {
            .file => |file| file.oid.kind,
            .link => |oid| oid.kind,
            // No name is compared.
            .absent, .directory, .special => .sha1,
        };
        const is = try reached(io, wt, kind, path) orelse return error.LocalChangesWouldBeOverwritten;
        if (!was.eql(is)) return error.LocalChangesWouldBeOverwritten;
    }

    /// What `path` holds once a file can be renamed to it: a directory, once
    /// it is found there still, is taken away with the empty ones it holds,
    /// and with anything else in it is
    /// `error.UntrackedWouldBeOverwritten`.
    fn cleared(was: Standing, io: Io, wt: Io.Dir, path: safe_path.Checked) Self.Error!Standing {
        if (was != .directory) return was;
        try was.require(io, wt, path);
        try removeEmptyTree(io, wt, path.bytes);
        return .absent;
    }
};

/// Write one tree entry into the working tree the way `checkout` writes it:
/// a file through `conv` -- `ident`, line endings and the smudge filter or
/// relic's own LFS, as the attributes say, those of the directories above
/// `path` read here -- with the executable bit set where the platform has
/// one, a symlink made or written as a file holding its target, a gitlink's
/// submodule moved by `rules.submodules` or else made as an empty
/// directory. Whatever is at `path` is replaced; the directories above it
/// are made. `conv` must not be one that may hand a file over late.
pub fn writeEntry(gpa: Allocator, io: Io, wt: Io.Dir, options: WriteEntryOptions) Self.Error!Written {
    const db = options.db;
    const conv = options.conv;
    const mode = options.mode;
    const checked = safe_path.checked(options.path, .{ .use = .worktree, .protect = options.rules.protect, .symlink = mode == .symlink }) catch return error.UnsafePath;
    const path = checked.bytes;
    const oid = options.oid;
    const rules = options.rules;
    try makeLeadingDirs(io, wt, checked, rules.hide_dot_files);
    defer fs.hideIfAsked(io, wt, path, rules.hide_dot_files);
    // A gitlink goes where a directory stands, so none is cleared for one.
    const replacing: ?Standing = if (options.replacing) |was| (if (mode == .gitlink) was else try was.cleared(io, wt, checked)) else null;
    var written: Written = .{ .stat = .none };
    switch (mode) {
        .gitlink => {
            var leading: LeadingDirs = .{ .hide = rules.hide_dot_files };
            if (replacing) |was| try was.require(io, wt, checked);
            try writeGitlink(gpa, io, wt, &leading, .{ .path = checked, .oid = oid, .rules = rules });
        },
        .symlink => {
            const found = try db.read(io, oid);
            defer db.allocator().free(found.bytes);
            if (replacing) |was| try was.require(io, wt, checked);
            written.symlink_as_file = try writeLink(io, wt, checked, found.bytes, rules.symlinks);
        },
        .file, .exec => {
            var scratch: std.heap.ArenaAllocator = .init(gpa);
            defer scratch.deinit();
            const a = scratch.allocator();
            const applied: attributes.Attributes = if (rules.attrs) |attrs| blk: {
                try attrs.enter(io, rules.from(wt), path);
                break :blk try attrs.lookup(a, path, .file);
            } else .{ .items = &.{} };
            const executable = mode == .exec;
            var blob = try FileBlob.open(gpa, io, db, conv, path, oid, applied);
            defer blob.deinit(gpa, io, db);
            switch (blob) {
                .whole => |bytes| {
                    const smudged = try conv.toWorktree(a, .{ .path = path, .blob = bytes, .applied = applied }, .{ .blob = oid });
                    try writeSmudged(io, wt, checked, smudged, executable, replacing);
                },
                .filtered => |bytes| try writeFile(io, wt, checked, .{ .bytes = bytes }, executable, replacing),
                .streamed => |*streamed| try writeFile(io, wt, checked, .{ .stream = streamed }, executable, replacing),
            }
            if (rules.attrs) |attrs| attrs.written(path);
        },
        .tree => return error.UnsupportedEntry,
    }
    if (try fs.statAt(io, wt, path)) |after| written.stat = after.stat;
    return written;
}

pub const WriteBytesOptions = struct {
    conv: *convert.Session,
    path: []const u8,
    mode: object.Mode,
    bytes: []const u8,
    rules: Rules,
    /// As `WriteEntryOptions.replacing`.
    replacing: ?Standing = null,
    /// Told what the write puts in the working tree as it does, for a caller
    /// that takes back what a failed one left.
    progress: ?*Progress = null,

    /// What a write has put in the working tree, whether or not it fails
    /// after.
    pub const Progress = struct {
        /// The highest directory made above the path, the beginning of the
        /// path given; `null` where every one was there.
        made: ?[]const u8 = null,
        /// Whether what the write was asked for stands at the path. It never
        /// stands there in part.
        placed: bool = false,
    };
};

/// Write `bytes`, a blob's contents already in memory, at `path` the way
/// `writeEntry` writes a blob of `mode`: through `conv` for a file, as a
/// link for a symlink, as an empty directory for a gitlink. For a caller
/// that made the contents itself and stores no object for them, which is
/// what `git apply` without `--index` does.
pub fn writeBytes(gpa: Allocator, io: Io, wt: Io.Dir, options: WriteBytesOptions) Self.Error!Written {
    const conv = options.conv;
    const mode = options.mode;
    const checked = safe_path.checked(options.path, .{ .use = .worktree, .protect = options.rules.protect, .symlink = mode == .symlink }) catch return error.UnsafePath;
    const path = checked.bytes;
    const bytes = options.bytes;
    const rules = options.rules;
    var above: LeadingDirs = .{ .hide = rules.hide_dot_files };
    defer if (options.progress) |p| if (above.made) |len| {
        p.made = path[0..len];
    };
    if (checked.dirname()) |parent| try above.make(io, wt, parent, false, null);
    defer fs.hideIfAsked(io, wt, path, rules.hide_dot_files);
    const replacing = if (options.replacing) |was| try was.cleared(io, wt, checked) else null;
    if (replacing == null) if (try fs.statAt(io, wt, path)) |found| {
        if (found.kind == .directory and mode != .gitlink) try removeEmptyTree(io, wt, path);
    };
    var written: Written = .{ .stat = .none };
    switch (mode) {
        .gitlink => {
            var leading: LeadingDirs = .{ .hide = rules.hide_dot_files };
            try leading.make(io, wt, checked, false, null);
        },
        .symlink => {
            if (replacing) |was| try was.require(io, wt, checked);
            written.symlink_as_file = try writeLink(io, wt, checked, bytes, rules.symlinks);
        },
        .file, .exec => {
            var scratch: std.heap.ArenaAllocator = .init(gpa);
            defer scratch.deinit();
            const a = scratch.allocator();
            const applied: attributes.Attributes = if (rules.attrs) |attrs| blk: {
                try attrs.enter(io, rules.from(wt), path);
                break :blk try attrs.lookup(a, path, .file);
            } else .{ .items = &.{} };
            const smudged = try conv.toWorktree(a, .{ .path = path, .blob = bytes, .applied = applied }, .{});
            try writeSmudged(io, wt, checked, smudged, mode == .exec, replacing);
            if (rules.attrs) |attrs| attrs.written(path);
        },
        .tree => return error.UnsupportedEntry,
    }
    if (options.progress) |p| p.placed = true;
    if (try fs.statAt(io, wt, path)) |after| written.stat = after.stat;
    return written;
}

/// Write the gitlink at `path`: git's `checkout_entry` on one. Without a
/// mover it is an empty directory, or the one there as it is; a file or a
/// link there gives way. With one, a populated submodule there
/// is moved from its `HEAD` to `oid`, forced, as git's `check_updates`
/// forces every entry it writes: what would lose work was refused before
/// anything was written, and a change the move does not touch goes with
/// the rest. Anything else there gives way to the submodule's directory,
/// and the submodule is made in it from its repository, unforced where
/// something was there, as git makes it.
fn writeGitlink(gpa: Allocator, io: Io, wt: Io.Dir, leading: *LeadingDirs, link: GitlinkWrite) Error!void {
    const found = try fs.statAt(io, wt, link.path.bytes);
    if (found) |there| {
        if (there.kind != .directory) try fs.deleteFile(io, wt, link.path.bytes);
    }
    const mover = link.rules.submodules orelse return leading.make(io, wt, link.path, link.force, link.refusal);
    if (found) |there| {
        if (there.kind == .directory and try gitlink.isRepository(gpa, io, wt, link.path.bytes)) {
            return mover.move(io, .{ .path = link.path.bytes, .from = .head, .to = link.oid, .force = true });
        }
    }
    try leading.make(io, wt, link.path, link.force, link.refusal);
    try mover.move(io, .{ .path = link.path.bytes, .from = .none, .to = link.oid, .force = found == null });
}

/// `force` is the checkout's, for the directories made on the way.
const GitlinkWrite = struct { path: safe_path.Checked, oid: Oid, rules: Rules, force: bool = false, refusal: ?*Refusal = null };

/// Take the submodule at `path` away, as git's `unlink_entry` does: with
/// `rules.submodules`, the mover takes its working tree away, forced, and
/// what it could not is left; then its directory goes once empty. A
/// populated submodule without a mover keeps its directory, as git keeps
/// it with a warning.
pub fn removeGitlink(io: Io, wt: Io.Dir, raw_path: []const u8, rules: Rules) Self.Error!void {
    const path = (safe_path.checked(raw_path, .{ .use = .worktree, .protect = rules.protect }) catch return error.UnsafePath).bytes;
    if (!try realLeadingPath(io, wt, path)) return;
    if (rules.submodules) |mover| {
        if (try fs.statAt(io, wt, path) != null) {
            mover.move(io, .{ .path = path, .from = .head, .to = null, .force = true }) catch |err| switch (err) {
                // git's `unlink_entry` goes on whatever the move says.
                error.SubmoduleNotUpdated => {},
                else => |e| return e,
            };
        }
    }
    disk_names.deleteDir(io, wt, path) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.DirNotEmpty => {},
        else => |e| return e,
    };
}

/// Remove one file from the working tree, and every directory above it that
/// it leaves empty. A file that is already gone is not an error.
pub fn removeEntry(io: Io, wt: Io.Dir, raw_path: []const u8, protect: safe_path.Protect) Self.Error!void {
    const checked = safe_path.checked(raw_path, .{ .use = .worktree, .protect = protect }) catch return error.UnsafePath;
    const path = checked.bytes;
    // A file past a symbolic link is not the working tree's: git's
    // `unlink_entry` leaves it.
    if (!try realLeadingPath(io, wt, path)) return;
    wt.deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => {},
        // As git's remove_path: a directory with something in it stays, and only an empty one goes.
        error.IsDir => _ = try fs.removeIfEmpty(io, wt, path),
        else => |e| return e,
    };
    if (checked.dirname()) |parent| try removeEmptyDirectories(io, wt, parent);
}

/// The paths an update would lose work at, as git lists them.
pub const Obstructions = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    /// Tracked paths with changes of their own that the update would
    /// overwrite or remove, sorted.
    changed: std.ArrayList([]u8) = .empty,
    /// Untracked paths the update would overwrite, sorted.
    untracked: std.ArrayList([]u8) = .empty,
    /// Submodules the `Rules.submodules` mover could not move, sorted.
    submodules: std.ArrayList([]u8) = .empty,
    /// Paths an update that went through left otherwise than the sparse
    /// patterns say, sorted, as `followPatterns` lists them. They refused
    /// nothing, and `first` does not name them.
    despite_patterns: std.ArrayList([]u8) = .empty,

    /// An empty list, allocating from `gpa`.
    pub fn init(gpa: Allocator) Obstructions {
        return .{ .gpa = gpa };
    }

    /// Release the lists.
    pub fn deinit(o: *Obstructions) void {
        for (o.changed.items) |p| o.gpa.free(p);
        for (o.untracked.items) |p| o.gpa.free(p);
        for (o.submodules.items) |p| o.gpa.free(p);
        for (o.despite_patterns.items) |p| o.gpa.free(p);
        o.changed.deinit(o.gpa);
        o.untracked.deinit(o.gpa);
        o.submodules.deinit(o.gpa);
        o.despite_patterns.deinit(o.gpa);
        o.* = undefined;
    }

    /// The first path listed, changed ones first, then untracked ones, or
    /// `null`.
    pub fn first(o: *const Obstructions) ?[]const u8 {
        if (o.changed.items.len != 0) return o.changed.items[0];
        if (o.untracked.items.len != 0) return o.untracked.items[0];
        if (o.submodules.items.len != 0) return o.submodules.items[0];
        return null;
    }
};

/// What `verifyUpdates` is told.
pub const VerifyOptions = struct {
    rules: Rules,
    obstructions: ?*Obstructions = null,
    /// Whether what stands in the way of a new path is looked for. An
    /// update that writes nothing, `read-tree` without `-u`, does not look:
    /// git's `verify_absent` asks only of one that updates the working tree.
    untracked: bool = true,
    /// Where the ignored paths go that must be gone before the update
    /// writes, for the caller to `remove` once every check has passed.
    /// Without it nothing would remove them, and they are obstructions.
    replaced: ?*Replaced = null,
    /// The permission to run the filters' programs, and what they did: a
    /// file whose stat no longer matches is compared through its clean
    /// filter.
    programs: ?program.Programs,
    filter_report: ?*filter.Report = null,
};

/// The ignored files and directories that give way to an update: a file
/// where it puts a directory, and what a directory holds where it puts a
/// file. `verifyUpdates` lists them and touches none.
pub const Replaced = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    paths: std.ArrayList([]u8) = .empty,

    /// An empty list, allocating from `gpa`.
    pub fn init(gpa: Allocator) Replaced {
        return .{ .gpa = gpa };
    }

    /// Release the list.
    pub fn deinit(r: *Replaced) void {
        for (r.paths.items) |p| r.gpa.free(p);
        r.paths.deinit(r.gpa);
        r.* = undefined;
    }

    fn add(r: *Replaced, path: []const u8) Allocator.Error!void {
        const owned = try r.gpa.dupe(u8, path);
        errdefer r.gpa.free(owned);
        try r.paths.append(r.gpa, owned);
    }

    /// Remove them from the working tree `wt`, an ignored directory with
    /// all it holds, as git's checkout removes what it overwrites.
    pub fn remove(r: *const Replaced, io: Io, wt: Io.Dir) Self.Error!void {
        for (r.paths.items) |path| {
            try io.checkCancel();
            if (!try realLeadingPath(io, wt, path)) continue;
            const found = try fs.statAt(io, wt, path) orelse continue;
            if (found.kind == .directory) try disk_names.deleteTree(io, wt, path) else try fs.deleteFile(io, wt, path);
        }
    }
};

/// What stands where an update puts its new paths, and whether it may go:
/// git's `verify_absent` and `verify_clean_subdirectory`. The one place
/// that decides what of the working tree an update may overwrite.
const InTheWay = struct {
    arena: Allocator,
    io: Io,
    wt: aegis.own.Unowned(Io.Dir),
    index: *const Index,
    /// Each path the update changes, `null` where it removes one.
    updates: *const std.array_hash_map.String(?TreeEntry),
    /// Whether a path the update removes goes where the index has none of it.
    takes_untracked: bool = false,
    /// Without rules, nothing is ignored.
    ignores: ?*ignore.Checker,
    precompose: bool,
    /// The index's names under `core.ignoreCase`.
    folded: FoldedNames,
    /// The ignored paths met that the update's own writes do not replace.
    /// In `arena`.
    ignored: std.ArrayList([]const u8) = .empty,

    /// The path that stops `want` from being put at `path`: `path` itself
    /// or a directory above it, `null` when nothing stops it. The first
    /// thing on the way that is not a directory answers for all below it,
    /// a link too: what lies past one is not where the update writes.
    fn blocking(w: *InTheWay, path: []const u8, want: TreeEntry) Error!?[]const u8 {
        var at: usize = 0;
        while (true) {
            const slash = std.mem.findScalarPos(u8, path, at, '/');
            const prefix = if (slash) |s| path[0..s] else path;
            const found = try fs.statAt(w.io, w.wt.get(), prefix) orelse return null;
            if (found.kind != .directory) {
                // A tracked one the update writes at the path itself, or
                // removes from above it, is asked about its own changes as
                // itself; one above it that stays has no room for the path
                // under it. One where the index has a submodule is no
                // entry's, and only a submodule's own directory may take
                // its place.
                const name = try w.tracked(prefix);
                const recorded = if (name) |n| w.index.find(n) else null;
                const at_submodule = recorded != null and recorded.?.mode == .gitlink and (slash != null or want.mode != .gitlink);
                if (name) |n| {
                    // Under another spelling it is this update's only where
                    // it goes; kept, it is another file's name.
                    const own = (slash == null and std.mem.eql(u8, n, prefix)) or w.goes(n);
                    if (!own) return prefix;
                    if (!at_submodule) return null;
                }
                if (!try w.isIgnored(prefix, .file)) return prefix;
                // What is written at the path itself replaces it; the
                // directory above one needs it gone.
                if (slash != null) try w.giveWay(prefix);
                return null;
            }
            // A submodule's directory stays whatever it holds, as git leaves
            // it; `Rules.submodules` is asked about its submodule.
            if (slash == null) return if (want.mode == .gitlink or try w.directoryGoes(path)) null else path;
            at = slash.? + 1;
        }
    }

    /// Whether everything under the directory at `dir_path` is a file the
    /// update removes or an ignored one, so the directory may go. A
    /// repository in it that is not ignored, or is a submodule, is
    /// someone's.
    fn directoryGoes(w: *InTheWay, dir_path: []const u8) Error!bool {
        const untracked = try w.tracked(dir_path) == null and !w.index.hasDirectory(dir_path) and (try w.folded.find(dir_path)).directory == null;
        if (untracked and try w.isIgnored(dir_path, .dir)) {
            try w.giveWay(dir_path);
            return true;
        }
        var dir = try disk_names.openDir(w.io, w.wt.get(), dir_path, .{ .iterate = true });
        defer dir.close(w.io);
        var it: fs.Names = .init(dir, w.precompose);
        while (try it.next(w.io)) |item| {
            if (w.folded.isDotGit(item.name)) return false;
            const path = try w.arena.print("{s}/{s}", .{ dir_path, item.name });
            if (item.kind == .directory) {
                if (!try w.directoryGoes(path)) return false;
                continue;
            }
            if (try w.tracked(path)) |name| {
                if (!w.goes(name)) return false;
                continue;
            }
            if (w.takes_untracked and w.goes(path)) continue;
            if (!try w.isIgnored(path, .file)) return false;
            try w.giveWay(path);
        }
        return true;
    }

    /// The name the index has for `path`, conflicted or not: `path`, or
    /// under `core.ignoreCase` one that differs in case alone, as git's
    /// `icase_exists` finds it. `null` where it has none.
    fn tracked(w: *InTheWay, path: []const u8) Error!?[]const u8 {
        if (w.index.find(path) != null or unmergedEntry(w.index, path) != null) return path;
        return (try w.folded.find(path)).entry;
    }

    /// Whether the update removes `name`, which the index has.
    fn goes(w: *const InTheWay, name: []const u8) bool {
        const want = w.updates.get(name) orelse return false;
        return want == null;
    }

    fn isIgnored(w: *InTheWay, path: []const u8, kind: ignore.Kind) Error!bool {
        const checker = w.ignores orelse return false;
        return (try checker.match(w.io, path, kind)).excluded;
    }

    fn giveWay(w: *InTheWay, path: []const u8) Allocator.Error!void {
        // Paths come sorted, so those one file stands above come together.
        const listed = w.ignored.items;
        if (listed.len != 0 and std.mem.eql(u8, listed[listed.len - 1], path)) return;
        try w.ignored.append(w.arena, path);
    }
};

/// The first of the directories above `path` that something other than a
/// directory stands for, a file or a link, or `null`.
pub fn notDirectoryAbove(io: Io, wt: Io.Dir, path: []const u8) Self.Error!?[]const u8 {
    var at: usize = 0;
    while (std.mem.findScalarPos(u8, path, at, '/')) |slash| : (at = slash + 1) {
        const found = try fs.statAt(io, wt, path[0..slash]) orelse return null;
        if (found.kind != .directory) return path[0..slash];
    }
    return null;
}

/// `verify_uptodate` and `verify_absent` from git's `unpack-trees`, over
/// every path an update changes: `updates` maps each path whose index
/// entry the update rewrites, adds or removes to what it will hold, `null`
/// for removal.
///
/// A tracked path there whose file has changes of its own is
/// `error.LocalChangesWouldBeOverwritten`, one marked `skip-worktree` or
/// assume-unchanged too: what stands there is someone's all the same, as
/// git's `verify_uptodate` has it, and one whose directory is a file or a
/// link now, which the update would write or remove past. A new path where
/// an untracked, unignored file stands -- or stands where a directory above
/// it goes, or where a directory holding anything but ignored files and
/// ones the update removes stands in the way -- is
/// `error.UntrackedWouldBeOverwritten`, and so is a submodule's checkout, or
/// a file standing in its place, where the update puts a file or a symlink;
/// a directory where a gitlink goes is left as it is and stops nothing. A path the index holds in conflict is
/// the update's to give up, whatever its file holds: the merge wrote it.
/// Every path refused is listed in `options.obstructions` before the error
/// comes back, changed ones taking precedence; nothing on the disk is
/// touched either way.
pub fn verifyUpdates(
    gpa: Allocator,
    io: Io,
    wt: Io.Dir,
    inputs: VerifyInputs,
    options: VerifyOptions,
) Self.Error!void {
    const index = inputs.index;
    const updates = inputs.updates;
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    var changed: std.ArrayList([]const u8) = .empty;
    var untracked: std.ArrayList([]const u8) = .empty;
    // the caller's rules go back to the caller as they were, without the
    // `.gitignore` files read along the way, which the update may change;
    // one that cannot be read counts as absent
    const ignore_mark = if (options.rules.ignore) |rules| rules.mark() else null;
    var ignores: ?ignore.Checker = if (options.rules.ignore) |rules| .init(rules.*, .{ .wt = .of(wt), .behind = if (inputs.db) |db| rule_files.behind(inputs.index, db) else options.rules.behind }) else null;
    defer if (ignores) |*checker| {
        options.rules.ignore.?.* = checker.toStack();
        options.rules.ignore.?.popTo(ignore_mark.?);
    };

    var way: InTheWay = .{
        .arena = arena,
        .io = io,
        .wt = .of(wt),
        .index = index,
        .updates = updates,
        .ignores = if (ignores) |*checker| checker else null,
        .precompose = options.rules.precompose_unicode,
        .folded = .init(arena, index, options.rules.ignore_case),
    };
    const paths = try arena.dupe([]const u8, updates.keys());
    order.bytes([]const u8, paths);
    var leading: LeadingDirs = .{};
    for (paths) |path| {
        try io.checkCancel();
        const want = updates.get(path).?;
        if (index.find(path)) |entry| {
            const lost = if (try leading.real(io, wt, std.Io.Dir.path.dirnamePosix(path) orelse ""))
                try differsFromIndex(gpa, io, wt, .{
                    .index = index,
                    .entry = entry.*,
                    .db = inputs.db,
                    .programs = options.programs,
                    .report = options.filter_report,
                }, options.rules)
            else
                try notDirectoryAbove(io, wt, path) != null;
            if (lost) try changed.append(arena, path);
            // A file has no use for a submodule's directory, which goes
            // only when nothing in it would be lost.
            if (lost or entry.mode != .gitlink) continue;
        }
        if (!options.untracked) continue;
        if (try way.blocking(path, want orelse continue)) |prefix| try untracked.append(arena, prefix);
    }
    if (options.replaced == null) {
        try untracked.appendSlice(arena, way.ignored.items);
        order.bytes([]const u8, untracked.items);
    }
    var submodules: std.ArrayList([]const u8) = .empty;
    if (options.rules.submodules) |mover| try refusedMoves(arena, io, wt, inputs, .{ .mover = mover }, paths, &submodules);
    if (changed.items.len == 0 and untracked.items.len == 0 and submodules.items.len == 0) {
        if (options.replaced) |out| for (way.ignored.items) |p| try out.add(p);
        return;
    }
    if (options.obstructions) |out| {
        for (changed.items) |p| try out.changed.append(out.gpa, try out.gpa.dupe(u8, p));
        for (untracked.items) |p| try out.untracked.append(out.gpa, try out.gpa.dupe(u8, p));
        for (submodules.items) |p| try out.submodules.append(out.gpa, try out.gpa.dupe(u8, p));
    }
    if (changed.items.len != 0) return error.LocalChangesWouldBeOverwritten;
    if (untracked.items.len != 0) return error.UntrackedWouldBeOverwritten;
    return error.SubmoduleNotUpdated;
}

/// What a forced update asks before it writes, git's `verify_uptodate` under
/// `--reset`: it gives up the changes of a file, but not of one the index
/// takes unseen (`unwatched`), whose changes nothing has shown. Such a file
/// that holds something other than its entry, or whose directory is a file
/// now, is `error.LocalChangesWouldBeOverwritten` where `inputs.updates`
/// changes or removes the entry, with every such path in
/// `options.obstructions`, sorted. One that is gone has nothing to lose, and
/// a file past a symbolic link is looked at where the link leads, as git
/// looks at it. Nothing on the disk is touched.
pub fn verifyUnwatched(
    gpa: Allocator,
    io: Io,
    wt: Io.Dir,
    inputs: VerifyInputs,
    options: VerifyOptions,
) Self.Error!void {
    var changed: std.ArrayList([]const u8) = .empty;
    defer changed.deinit(gpa);
    for (inputs.updates.keys()) |path| {
        try io.checkCancel();
        const entry = inputs.index.find(path) orelse continue;
        if (!unwatched(entry.*)) continue;
        const lost = try isUnderFile(io, wt, path) or try differsFromIndex(gpa, io, wt, .{
            .index = inputs.index,
            .entry = entry.*,
            .db = inputs.db,
            .programs = options.programs,
            .report = options.filter_report,
        }, options.rules);
        if (lost) try changed.append(gpa, path);
    }
    if (changed.items.len == 0) return;
    order.bytes([]const u8, changed.items);
    if (options.obstructions) |out| {
        try out.changed.ensureUnusedCapacity(out.gpa, changed.items.len);
        for (changed.items) |path| out.changed.appendAssumeCapacity(try out.gpa.dupe(u8, path));
    }
    return error.LocalChangesWouldBeOverwritten;
}

/// Whether the first thing above `path` that is no directory is a file.
fn isUnderFile(io: Io, wt: Io.Dir, path: []const u8) Error!bool {
    const above = try notDirectoryAbove(io, wt, path) orelse return false;
    const found = try fs.statAt(io, wt, above) orelse return false;
    return found.kind != .sym_link and found.kind != .directory;
}

/// What `verifySubmoduleMoves` is told.
pub const SubmoduleCheck = struct {
    mover: *SubmoduleMover,
    /// `read-tree --reset`: each move asked as a forced one, and a
    /// submodule's `HEAD` not asked to be where its gitlink was.
    force: bool = false,
    obstructions: ?*Obstructions = null,
};

/// git's `check_submodule_move_head` over the gitlinks an update changes:
/// every move the mover would make, asked of it as a dry run before
/// anything is written. `verifyUpdates` does this itself when its rules
/// carry a mover; a forced update, which checks nothing else, asks here.
/// A refused move is `error.SubmoduleNotUpdated`, with every such path in
/// `options.obstructions`.
pub fn verifySubmoduleMoves(
    gpa: Allocator,
    io: Io,
    wt: Io.Dir,
    inputs: VerifyInputs,
    options: SubmoduleCheck,
) Self.Error!void {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const paths = try arena.dupe([]const u8, inputs.updates.keys());
    order.bytes([]const u8, paths);
    var refused: std.ArrayList([]const u8) = .empty;
    try refusedMoves(arena, io, wt, inputs, options, paths, &refused);
    if (refused.items.len == 0) return;
    if (options.obstructions) |out| {
        for (refused.items) |p| try out.submodules.append(out.gpa, try out.gpa.dupe(u8, p));
    }
    return error.SubmoduleNotUpdated;
}

/// The paths of `paths`, sorted, whose submodule would not move: git asks
/// a gitlink the update changes or removes to be at the commit the index
/// records (`verify_uptodate`), unless forced; one it removes, or one it
/// writes where the index had nothing, to give way, from that commit to
/// nothing (`verify_absent`); and one it writes to take the move from the
/// old one (`merged_entry`). A path with nothing on the disk has no
/// submodule to ask.
fn refusedMoves(
    arena: Allocator,
    io: Io,
    wt: Io.Dir,
    inputs: VerifyInputs,
    check: SubmoduleCheck,
    paths: []const []const u8,
    refused: *std.ArrayList([]const u8),
) Error!void {
    for (paths) |path| {
        const want = inputs.updates.get(path).?;
        const old = inputs.index.find(path);
        const old_link: ?Oid = if (old != null and old.?.mode == .gitlink) old.?.oid else null;
        const new_link: ?Oid = if (want != null and want.?.mode == .gitlink) want.?.oid else null;
        if (old_link == null and new_link == null) continue;
        if (try fs.statAt(io, wt, path) == null) continue;
        var moves: [3]?SubmoduleMove = .{ null, null, null };
        if (old_link) |recorded| {
            if (!check.force) moves[0] = .{ .path = path, .from = .head, .to = recorded, .force = false, .dry_run = true };
            if (want == null) moves[1] = .{ .path = path, .from = .{ .commit = recorded }, .to = null, .force = check.force, .dry_run = true };
        } else if (old == null and new_link != null) {
            moves[1] = .{ .path = path, .from = .{ .commit = new_link.? }, .to = null, .force = check.force, .dry_run = true };
        }
        if (new_link) |to| {
            // A file the index has there is no submodule to move from.
            if (old == null or old_link != null) moves[2] = .{
                .path = path,
                .from = if (old_link) |from| .{ .commit = from } else .none,
                .to = to,
                .force = check.force,
                .dry_run = true,
            };
        }
        for (moves) |maybe| {
            const move = maybe orelse continue;
            check.mover.move(io, move) catch |err| switch (err) {
                error.SubmoduleNotUpdated => {
                    try refused.append(arena, path);
                    break;
                },
                else => |e| return e,
            };
        }
    }
}

/// The check `index.WriteOptions.racy` asks for, over the working tree at
/// `wt` read by `rules`: a racily clean entry is smudged only when its file
/// holds something else. A file that cannot be read counts as changed. No
/// filter's program runs: a filtered file mostly counts as changed too, which
/// costs a later look at it. A file of another length than the entry records
/// is not one a stat can miss, so its entry is left as it is.
pub const RacyCheck = struct {
    gpa: Allocator,
    io: Io,
    wt: aegis.own.Unowned(Io.Dir),
    rules: Rules,
    /// The objects the index names: `CompareInputs.db`.
    db: ?*Odb = null,
    node: index_mod.WriteOptions.Racy = .{ .changed = changed },

    pub fn racy(c: *const RacyCheck) *const index_mod.WriteOptions.Racy {
        return &c.node;
    }

    fn changed(node: *const index_mod.WriteOptions.Racy, index: *const Index, entry: index_mod.Entry) (Allocator.Error || Io.Cancelable)!bool {
        const c: *const RacyCheck = @alignCast(@fieldParentPtr("node", node)); // changed is installed only on a RacyCheck's node
        return c.unseen(index, entry) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => |e| e,
            else => true,
        };
    }

    /// Whether the file holds something else that its length does not tell.
    fn unseen(c: *const RacyCheck, index: *const Index, entry: index_mod.Entry) Error!bool {
        if (entry.mode == .gitlink) return false;
        const path = try readable(entry.path, c.rules.protect);
        const found = (try fs.statAt(c.io, c.wt.get(), path.bytes)) orelse return false;
        if (resized(entry, found)) return false;
        return foundDiffers(c.gpa, c.io, c.wt.get(), path, found, .{ .index = index, .entry = entry, .db = c.db, .programs = null }, c.rules);
    }
};

/// Whether the file at `entry.path` holds something other than the index
/// says. A file that is not there has nothing to lose, which is how git
/// treats one deleted by hand; a submodule's checkout is its own.
pub fn differsFromIndex(
    gpa: Allocator,
    io: Io,
    wt: Io.Dir,
    inputs: CompareInputs,
    rules: Rules,
) Self.Error!bool {
    if (inputs.entry.mode == .gitlink) return false;
    const path = try readable(inputs.entry.path, rules.protect);
    const found = (try fs.statAt(io, wt, path.bytes)) orelse return false;
    return foundDiffers(gpa, io, wt, path, found, inputs, rules);
}

/// `differsFromIndex`, or the file at `entry.path` is not there: whether it
/// has to be written to hold what the index says. A submodule's directory
/// is its own to have or not.
pub fn missingOrDiffers(
    gpa: Allocator,
    io: Io,
    wt: Io.Dir,
    inputs: CompareInputs,
    rules: Rules,
) Self.Error!bool {
    if (inputs.entry.mode == .gitlink) return false;
    const path = try readable(inputs.entry.path, rules.protect);
    const found = (try fs.statAt(io, wt, path.bytes)) orelse return true;
    return foundDiffers(gpa, io, wt, path, found, inputs, rules);
}

/// Whether `found`, the stat of what is at `path`, or its content where the
/// stat does not settle it, is something other than the index says.
fn foundDiffers(
    gpa: Allocator,
    io: Io,
    wt: Io.Dir,
    path: safe_path.Checked,
    found: fs.Entry,
    inputs: CompareInputs,
    given: Rules,
) Error!bool {
    const index = inputs.index;
    const entry = inputs.entry;
    const rules = if (inputs.db) |db| given.over(index, db) else given;
    if (!holdsContent(found)) return true;
    if (rules.modeOnDisk(found, entry.mode) != entry.mode) return true;
    if (!index.isRacy(entry) and entry.matchesStat(found.stat, rules.statCompare())) {
        return false;
    }
    if (resized(entry, found)) return true;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    if (found.kind == .sym_link) {
        var buf: [input.max_link_len]u8 = undefined;
        return !hash.Hasher.object(index.kind, "blob", try input.link(io, wt, path.bytes, &buf)).eql(entry.oid);
    }
    const attrs = rules.attrs orelse {
        if (try namedInPieces(found, null)) return !try namedAs(io, wt, path, entry);
        const bytes = input.file(io, wt, path.bytes, a, .blob) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => return true,
        };
        return !hash.Hasher.object(index.kind, "blob", bytes).eql(entry.oid);
    };
    // The whole way in, as the file would be added: the filter, line
    // endings and `ident`, under the attributes the working tree gives it.
    // Anything less takes a checked-out `$Id: ... $` or CRLF for a change
    // whenever the stat stops matching, which a touch does, and which a
    // filesystem whose clock is coarser than the time between writing a
    // file and the index does to them all.
    var conv: convert.Session = .open(gpa, io, .{
        .wt = .of(wt),
        .kind = index.kind,
        .core = rules.core,
        .filters = rules.filters,
        .programs = inputs.programs,
        .report = inputs.report,
        .index = index,
        .db = inputs.db,
    });
    defer conv.deinit(io);
    // The `.gitattributes` on the way down to the file, which a lookup
    // alone does not read. What this enters, it leaves; a caller already
    // going path by path keeps what it entered.
    const entered = attrs.entered_any;
    try attrs.enter(io, rules.from(wt), entry.path);
    defer if (!entered) attrs.leave();
    const applied = try attrs.lookup(a, entry.path, .file);
    if (try namedInPieces(found, .{ .session = &conv, .path = entry.path, .applied = applied })) return !try namedAs(io, wt, path, entry);
    const converted = conv.toGitFile(a, .{ .path = entry.path, .size = found.size, .applied = applied }, .{ .storing = .hash_only }) catch |err| switch (err) {
        // One that cannot be read is not what the entry says.
        error.FileNotFound, error.NotDir, error.IsDir, error.SymLinkLoop, error.AccessDenied, error.PermissionDenied, error.FileBusy, error.InputOutput, error.StreamTooLong => return true,
        else => |e| return e,
    };
    const content = converted.bytes;
    return !hash.Hasher.object(index.kind, "blob", content).eql(entry.oid);
}

/// Whether the file at `entry.path`, read in pieces, is the blob `entry`
/// names; one that cannot be read is not.
fn namedAs(io: Io, wt: Io.Dir, path: safe_path.Checked, entry: index_mod.Entry) Error!bool {
    const oid = hashFile(io, wt, entry.oid.kind, path) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.IsDir, error.SymLinkLoop, error.AccessDenied, error.PermissionDenied, error.FileBusy, error.InputOutput => return false,
        else => |e| return e,
    };
    return oid.eql(entry.oid);
}

fn refuseCaseCollisions(arena: Allocator, wanted: *std.StringHashMapUnmanaged(TreeEntry)) Error!void {
    var folded: std.StringHashMapUnmanaged(void) = .empty;
    var it = wanted.keyIterator();
    while (it.next()) |key| {
        const lowered = try arena.dupe(u8, key.*);
        for (lowered) |*c| c.* = std.ascii.toLower(c.*);
        const slot = try folded.getOrPut(arena, lowered);
        // Two tree entries differing only in case become one file on a
        // filesystem that folds case, and the second silently wins. Saying
        // so is the minimum honest behaviour.
        if (slot.found_existing) return error.CaseCollision;
    }
}

/// What a file is written from: bytes in memory, or an open file copied in
/// pieces.
const Source = union(enum) {
    bytes: []const u8,
    file: aegis.own.Unowned(Io.File),
    stream: *Streamed,
};

/// A blob written from the object database's stream through git's stream
/// filters: `FileBlob.streamed`.
const Streamed = struct {
    gpa: Allocator,
    stream: *Odb.Stream,
    filter: convert.StreamFilter,
};

/// A regular file's blob as the working tree is given it, as git's
/// `write_entry` gives it: where its conversion streams (git's
/// `get_stream_filter`), through git's stream filters whatever its size --
/// from the object database's stream past `core.bigFileThreshold`, from
/// memory below -- and otherwise read whole, within
/// `odb.Options.max_object_bytes`, for `convert.Session.toWorktree`.
const FileBlob = union(enum) {
    /// The blob, for the in-core conversion: the object database's
    /// allocation.
    whole: []u8,
    /// The file's bytes, through the stream filters already: `gpa`'s.
    filtered: []u8,
    streamed: Streamed,

    /// `oid`, for `path` with the attributes `applied` (`null` converting
    /// nothing).
    fn open(gpa: Allocator, io: Io, db: *Odb, conv: *convert.Session, path: []const u8, oid: Oid, applied: ?attributes.Attributes) Error!FileBlob {
        const through: ?convert.StreamFilter = if (applied) |a| try conv.streamFilter(path, a, oid) else .{};
        var f = through orelse return .{ .whole = (try db.read(io, oid)).bytes };
        switch (try db.readOrStream(io, oid, db.packOptions().big_file_bytes.raw())) {
            .stream => |stream| return .{ .streamed = .{ .gpa = gpa, .stream = stream, .filter = f } },
            .whole => |found| {
                if (f.changesNothing()) return .{ .whole = found.bytes };
                defer db.allocator().free(found.bytes);
                defer f.deinit(gpa);
                var out: Io.Writer.Allocating = .init(gpa);
                errdefer out.deinit();
                f.write(gpa, &out.writer, found.bytes) catch return error.OutOfMemory;
                f.finish(gpa, &out.writer) catch return error.OutOfMemory;
                return .{ .filtered = try out.toOwnedSlice() };
            },
        }
    }

    fn deinit(b: *FileBlob, gpa: Allocator, io: Io, db: *Odb) void {
        switch (b.*) {
            .whole => |bytes| db.allocator().free(bytes),
            .filtered => |bytes| gpa.free(bytes),
            .streamed => |*streamed| {
                streamed.filter.deinit(streamed.gpa);
                streamed.stream.close(io);
            },
        }
        b.* = undefined;
    }
};

fn writeFile(io: Io, wt: Io.Dir, path: safe_path.Checked, source: Source, executable: bool, replacing: ?Standing) Error!void {
    // A file that is there is replaced rather than opened for writing, so a
    // reader sees the old bytes or the new ones.
    var name_buf: [256]u8 = undefined;
    const temp_name = fs.tempName(io, &name_buf, ".relic-");
    const dir_path = std.Io.Dir.path.dirnamePosix(path.bytes);
    var temp_path_buf: [4096]u8 = undefined;
    const temp_path = if (dir_path) |parent|
        std.mem.print(&temp_path_buf, "{s}/{s}", .{ parent, temp_name }) catch return error.UnsafePath
    else
        temp_name;

    // Created with git's mode, 0666 or 0777, which the umask then trims
    // as it trims git's: no change of mode after.
    const file = try wt.createFile(io, temp_path, .{
        .exclusive = true,
        .permissions = fs.permissionsFor(executable),
    });
    var failed = true;
    defer if (failed) {
        // The write's error is the one to report; a temporary left behind is what git's own checkout leaves too.
        fs.removeLeftover(io, wt, temp_path);
    };
    {
        defer file.close(io);
        var buf: [16 * 1024]u8 = undefined;
        var fw = file.writer(io, &buf);
        switch (source) {
            .bytes => |bytes| fw.interface.writeAll(bytes) catch return fw.err.?,
            .file => |from| {
                var in_buf: [64 * 1024]u8 = undefined;
                var reader = input.fileReader(io, from.get(), &in_buf);
                _ = reader.interface.streamRemaining(&fw.interface) catch |err| switch (err) {
                    error.ReadFailed => return reader.err.?,
                    error.WriteFailed => return fw.err.?,
                };
            },
            .stream => |streamed| {
                const r = streamed.stream.reader();
                while (true) {
                    const chunk = r.peekGreedy(1) catch |err| switch (err) {
                        error.EndOfStream => break,
                        error.ReadFailed => return streamed.stream.err().?,
                    };
                    streamed.filter.write(streamed.gpa, &fw.interface, chunk) catch |err| switch (err) {
                        error.WriteFailed => return fw.err.?,
                        error.OutOfMemory => |e| return e,
                    };
                    r.toss(chunk.len);
                }
                streamed.filter.finish(streamed.gpa, &fw.interface) catch |err| switch (err) {
                    error.WriteFailed => return fw.err.?,
                    error.OutOfMemory => |e| return e,
                };
            },
        }
        fw.interface.flush() catch return fw.err.?;
    }
    if (replacing) |was| try was.require(io, wt, path);
    try fs.rename(io, wt, temp_path, path.bytes);
    failed = false;
}

fn removeEmptyDirectories(io: Io, wt: Io.Dir, path: safe_path.Checked) Io.Cancelable!void {
    // Only directories of the working tree's own go: none reached through
    // a symbolic link.
    var leading: LeadingDirs = .{};
    const real = leading.real(io, wt, path.bytes) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => false,
    };
    if (!real) return;
    var current = path.bytes;
    while (current.len != 0) {
        if (!try fs.removeIfEmpty(io, wt, current)) return;
        current = std.Io.Dir.path.dirnamePosix(current) orelse return;
    }
}

/// What `applySparse` changed.
pub const SparseOutcome = struct {
    /// Entries that left the working tree.
    skipped: u32 = 0,
    /// Entries that came back into it.
    restored: u32 = 0,
    /// Entries left alone because the file on the disk does not match the
    /// index's stat, or its content where that stat is racy, so removing it
    /// might lose work.
    kept_dirty: u32 = 0,
    /// Entries that came back where something was already on the disk at
    /// their path. What is there is not overwritten; the entry comes back
    /// with it, and a status says whether the two differ, as in git.
    already_present: u32 = 0,
    /// As `CheckoutOutcome.native_fallbacks`, of the entries that came back.
    native_fallbacks: u32 = 0,
};

/// Make the working tree hold exactly the paths the sparse patterns
/// include.
///
/// A path that leaves gets `skip-worktree` and its file is removed; a path
/// that returns loses the flag and its file is written as a checkout writes
/// it, through its filters, under the attributes the index has, which is
/// where git reads them while it writes. A file that does not match the
/// index -- by its stat, or by its content where the stat matches but is
/// racy -- is left where it is and counted, because removing it would throw
/// away work nobody asked to throw away; and a returning path where
/// something is already on the disk is not written over, for the same
/// reason, which is git's rule for both. A submodule that leaves is marked
/// whatever it has checked out, and its directory is removed only when
/// empty.
///
/// What can be refused is refused before anything is touched: a path no
/// working tree takes, and a returning file whose required filter cannot be
/// run. Files return before any is removed, so a filter that fails on the
/// way leaves every file that was there; the ones already back stay, their
/// entries `skip-worktree` still.
pub fn applySparse(
    gpa: Allocator,
    io: Io,
    wt: Io.Dir,
    inputs: SparseInputs,
    options: CheckoutOptions,
) Self.Error!SparseOutcome {
    const index = inputs.index;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    if (options.rules.attrs) |attrs| attrs.leave();
    defer if (options.rules.attrs) |attrs| attrs.leave();

    // A sparse index is expanded as far as the new patterns reach into it,
    // which for a cone is the directories it now includes and for anything
    // else is everything. What stays collapsed stays out.
    if (index.sparse) try sparse_index.expand(gpa, io, index, inputs.db, inputs.patterns);

    var update: SparseUpdate = .{ .gpa = gpa, .arena = arena.allocator(), .io = io, .wt = .of(wt), .index = index, .db = inputs.db, .options = options };
    update.options.rules = options.rules.over(index, inputs.db);
    try update.choose(inputs.patterns, null);
    try update.keepChanged();
    if (update.returning.items.len != 0) try update.bringBack();
    try update.takeOut();
    return update.outcome;
}

/// What `followPatterns` brings back to the patterns.
pub const FollowInputs = struct {
    index: *Index,
    db: *Odb,
    patterns: *const sparse.Patterns,
    /// Paths left as the move put them, whatever the patterns say: a stash's
    /// files come back wherever they are.
    except: ?*const std.array_hash_map.String(?TreeEntry) = null,
};

/// The end of a move to another tree in a sparse checkout, the index already
/// saying what it moved to: what git's `unpack_trees` does with
/// `skip-worktree` before it returns, for every entry and not the changed
/// ones alone. A file the patterns leave out is removed and its entry marked,
/// and a path they include that was marked is written again.
///
/// `applySparse` refuses and this does not, since the move is made: a file
/// that holds something other than its entry says stays, unmarked, and so
/// does one that something other than a directory stands above; what stands
/// where a file returns stays, that entry's mark gone; and a file whose
/// conversion cannot be made stays out, marked. Each is listed in
/// `options.obstructions`, where git warns. A file is held against its entry
/// by its content where its stat does not settle it, as git's refresh before
/// a move has done.
pub fn followPatterns(
    gpa: Allocator,
    io: Io,
    wt: Io.Dir,
    inputs: FollowInputs,
    options: CheckoutOptions,
) Self.Error!void {
    const index = inputs.index;
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    if (options.rules.attrs) |attrs| attrs.leave();
    defer if (options.rules.attrs) |attrs| attrs.leave();
    try sparse_index.expand(gpa, io, index, inputs.db, null);

    var update: SparseUpdate = .{ .gpa = gpa, .arena = arena, .io = io, .wt = .of(wt), .index = index, .db = inputs.db, .options = options, .moved = true };
    update.options.rules = options.rules.over(index, inputs.db);
    try update.choose(inputs.patterns, inputs.except);
    try update.keepDiffering();
    if (update.returning.items.len != 0) try update.bringBack();
    try update.takeOut();
    if (options.durability == .durable) try update.sync();

    const out = options.obstructions orelse return;
    order.bytes([]const u8, update.despite.items);
    for (update.despite.items) |path| {
        const kept = try out.gpa.dupe(u8, path);
        errdefer out.gpa.free(kept);
        try out.despite_patterns.append(out.gpa, kept);
    }
}

/// The entries `applySparse` and `followPatterns` move across the patterns'
/// edge, and the moving. The entries are the index's own, whose list stays as
/// it is.
const SparseUpdate = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    wt: aegis.own.Unowned(Io.Dir),
    index: *Index,
    db: *Odb,
    options: CheckoutOptions,
    leaving: std.ArrayList(*index_mod.Entry) = .empty,
    returning: std.ArrayList(*index_mod.Entry) = .empty,
    /// The end of a move already made, which refuses nothing.
    moved: bool = false,
    /// The paths not brought to what the patterns say.
    despite: std.ArrayList([]const u8) = .empty,
    /// The entries whose files were written.
    brought: std.ArrayList(*const index_mod.Entry) = .empty,
    outcome: SparseOutcome = .{},

    /// Every entry on the wrong side of `patterns`, but those of `except`.
    fn choose(u: *SparseUpdate, patterns: *const sparse.Patterns, except: ?*const std.array_hash_map.String(?TreeEntry)) Allocator.Error!void {
        for (u.index.entries.items) |*entry| {
            if (entry.stage != 0 or entry.isSparseDirectory()) continue;
            if (patterns.includes(entry.path, .file) != entry.skip_worktree) continue;
            if (except) |paths| if (paths.contains(entry.path)) continue;
            const moving = if (entry.skip_worktree) &u.returning else &u.leaving;
            try moving.append(u.arena, entry);
        }
    }

    /// Drop from `leaving` each entry whose file holds something other than
    /// the entry says, or cannot be told to hold it, and give the others the
    /// stat their files have now, by which `takeOut` sees a later change.
    fn keepDiffering(u: *SparseUpdate) Error!void {
        const wt = u.wt.get();
        var kept: usize = 0;
        for (u.leaving.items) |entry| {
            if (entry.mode != .gitlink) {
                const found = if (try notDirectoryAbove(u.io, wt, entry.path) == null) try fs.statAt(u.io, wt, entry.path) else {
                    try u.despite.append(u.arena, entry.path);
                    continue;
                };
                if (found) |there| {
                    const differs = entry.intent_to_add or (differsFromIndex(u.gpa, u.io, wt, .{
                        .index = u.index,
                        .entry = entry.*,
                        .db = u.db,
                        .programs = u.options.programs,
                        .report = u.options.filter_report,
                    }, u.options.rules) catch |err| switch (err) {
                        error.OutOfMemory, error.Canceled => return err,
                        else => true,
                    });
                    if (differs) {
                        try u.despite.append(u.arena, entry.path);
                        continue;
                    }
                    entry.stat = there.stat;
                }
            }
            u.leaving.items[kept] = entry;
            kept += 1;
        }
        u.leaving.shrinkRetainingCapacity(kept);
    }

    /// Sync the files written and the directories that lost one.
    fn sync(u: *SparseUpdate) Error!void {
        var written: std.StringHashMapUnmanaged(TreeEntry) = .empty;
        for (u.brought.items) |entry| try written.put(u.arena, entry.path, .{ .mode = entry.mode, .oid = entry.oid });
        var emptied: std.StringHashMapUnmanaged(safe_path.Checked) = .empty;
        for (u.leaving.items) |entry| {
            if (!entry.skip_worktree) continue;
            const parent = (try readable(entry.path, u.options.rules.protect)).dirname() orelse continue;
            try emptied.put(u.arena, parent.bytes, parent);
        }
        if (written.count() == 0 and emptied.count() == 0) return;
        try syncCheckout(u.arena, u.io, u.wt.get(), .{ .wanted = &written, .updates = null, .staying = &.{}, .skipped = &.{}, .removed = &emptied });
    }

    fn session(u: *const SparseUpdate) convert.Session {
        return .open(u.gpa, u.io, .{
            .wt = u.wt,
            .kind = u.db.objectFormat(),
            .core = u.options.rules.core,
            .filters = u.options.rules.filters,
            .programs = u.options.programs,
            .report = u.options.filter_report,
            .index = u.index,
            .db = u.db,
        });
    }

    /// Drop from `leaving` each racy entry whose file holds something other
    /// than the entry says though its stat matches. Every other entry's
    /// stat decides, where the file is removed.
    fn keepChanged(u: *SparseUpdate) Error!void {
        var conv = u.session();
        defer conv.deinit(u.io);
        var scratch: std.heap.ArenaAllocator = .init(u.gpa);
        defer scratch.deinit();
        var kept: usize = 0;
        for (u.leaving.items) |entry| {
            const path = try readable(entry.path, u.options.rules.protect);
            if (entry.mode != .gitlink and u.index.isRacy(entry.*)) {
                _ = scratch.reset(.retain_capacity);
                if (try u.changedUnseen(scratch.allocator(), &conv, path, entry)) {
                    u.outcome.kept_dirty += 1;
                    try u.despite.append(u.arena, entry.path);
                    continue;
                }
            }
            u.leaving.items[kept] = entry;
            kept += 1;
        }
        u.leaving.shrinkRetainingCapacity(kept);
    }

    /// Whether the file at `path` holds something other than `entry` says
    /// under a stat that matches it.
    fn changedUnseen(u: *const SparseUpdate, a: Allocator, conv: *convert.Session, path: safe_path.Checked, entry: *const index_mod.Entry) Error!bool {
        const io = u.io;
        const wt = u.wt.get();
        const rules = u.options.rules;
        const kind = u.db.objectFormat();
        const found = (try fs.statAt(io, wt, path.bytes)) orelse return false;
        if (!entry.matchesStat(found.stat, rules.statCompare())) return false;
        if (found.kind == .sym_link) {
            var buf: [input.max_link_len]u8 = undefined;
            return !hash.Hasher.object(kind, "blob", try input.link(io, wt, path.bytes, &buf)).eql(entry.oid);
        }
        if (found.kind != .file) return true;
        const applied: ?attributes.Attributes = if (rules.attrs) |attrs| blk: {
            try attrs.enter(io, rules.from(wt), entry.path);
            break :blk try attrs.lookup(a, entry.path, .file);
        } else null;
        const conversion: ?Conversion = if (applied) |each| .{ .session = conv, .path = entry.path, .applied = each } else null;
        if (try namedInPieces(found, conversion)) return !(try hashFile(io, wt, kind, path)).eql(entry.oid);
        // What nothing converts was named above, so there are attributes.
        const converted = conv.toGitFile(a, .{ .path = entry.path, .size = found.size, .applied = conversion.?.applied }, .{ .storing = .hash_only }) catch |err| switch (err) {
            error.StreamTooLong => return true,
            else => |e| return e,
        };
        return !hash.Hasher.object(kind, "blob", converted.bytes).eql(entry.oid);
    }

    /// Write the files that return, once none of them is refused, and take
    /// their entries' marks away.
    fn bringBack(u: *SparseUpdate) Error!void {
        const attrs = u.options.rules.attrs;
        const before: ?attributes.Attrs.Checkpoint = if (attrs) |each| blk: {
            each.leave();
            break :blk each.checkpoint();
        } else null;
        defer if (attrs) |each| {
            each.leave();
            each.restore(before.?);
        };
        if (attrs) |each| try addTreeAttributes(u.arena, u.io, u.db, each, &(try u.indexAttributes()));

        var present: std.ArrayList(*index_mod.Entry) = .empty;
        var absent: std.ArrayList(*index_mod.Entry) = .empty;
        var writes: std.ArrayList(PathWrite) = .empty;
        for (u.returning.items) |entry| {
            var refused: safe_path.Refusal = undefined;
            const path = safe_path.checked(entry.path, .{ .use = .worktree, .protect = u.options.rules.protect, .symlink = entry.mode == .symlink, .refusal = &refused }) catch {
                if (u.moved) {
                    try u.despite.append(u.arena, entry.path);
                    continue;
                }
                if (u.options.refusal) |out| out.set(refused.reason, entry.path);
                return error.UnsafePath;
            };
            // What stands where one of its directories goes is in its way as
            // much as what stands at its own path.
            if (try notDirectoryAbove(u.io, u.wt.get(), path.bytes) != null or try fs.statAt(u.io, u.wt.get(), path.bytes) != null) {
                try present.append(u.arena, entry);
                continue;
            }
            try absent.append(u.arena, entry);
        }
        try u.refuseUnfiltered(&absent);
        // The index's entries stay where they are: only their marks and
        // stats change, below.
        for (absent.items) |entry| try writes.append(u.arena, .{ .path = entry.path, .blob = .{ .mode = entry.mode, .oid = entry.oid }, .index = false });

        var options = u.options;
        // A submodule's commit is in its own repository: its directory comes
        // back empty.
        options.rules.submodules = null;
        const landed = try u.arena.alloc(Landed, writes.items.len);
        @memset(landed, .{ .written = null });
        const written = try writePathsWhere(u.gpa, u.io, u.wt.get(), .{ .index = u.index, .db = u.db, .writes = writes.items }, options, landed);
        u.outcome.native_fallbacks = written.native_fallbacks;
        for (absent.items, landed) |entry, end| {
            switch (end) {
                .occupied => {
                    u.outcome.already_present += 1;
                    try u.despite.append(u.arena, entry.path);
                },
                .written => |stat| {
                    if (stat) |found| options.rules.fillStat(entry, found);
                    u.outcome.restored += 1;
                    if (entry.mode != .gitlink) try u.brought.append(u.arena, entry);
                },
            }
            entry.skip_worktree = false;
        }
        for (present.items) |entry| {
            entry.skip_worktree = false;
            u.outcome.already_present += 1;
            try u.despite.append(u.arena, entry.path);
        }
    }

    /// Refuse the first of `entries` whose conversion cannot be made with
    /// what the caller gave, or after a move drop each such one, which stays
    /// out.
    fn refuseUnfiltered(u: *SparseUpdate, entries: *std.ArrayList(*index_mod.Entry)) Error!void {
        const attrs = u.options.rules.attrs orelse return;
        var conv = u.session();
        defer conv.deinit(u.io);
        var scratch: std.heap.ArenaAllocator = .init(u.gpa);
        defer scratch.deinit();
        var kept: usize = 0;
        for (entries.items) |entry| {
            if (entry.mode == .file or entry.mode == .exec) {
                _ = scratch.reset(.retain_capacity);
                try attrs.enter(u.io, u.options.rules.from(u.wt.get()), entry.path);
                conv.verifyToWorktree(entry.path, try attrs.lookup(scratch.allocator(), entry.path, .file)) catch |err| {
                    if (!u.moved or err == error.OutOfMemory or err == error.Canceled) return err;
                    try u.despite.append(u.arena, entry.path);
                    continue;
                };
            }
            entries.items[kept] = entry;
            kept += 1;
        }
        entries.shrinkRetainingCapacity(kept);
    }

    /// The index's `.gitattributes` in each directory above a returning
    /// file.
    fn indexAttributes(u: *const SparseUpdate) Allocator.Error!std.StringHashMapUnmanaged(TreeEntry) {
        var found: std.StringHashMapUnmanaged(TreeEntry) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (u.returning.items) |entry| {
            if (entry.mode != .file and entry.mode != .exec) continue;
            var dir = std.Io.Dir.path.dirnamePosix(entry.path) orelse "";
            while (!(try seen.getOrPut(u.arena, dir)).found_existing) {
                const name: []const u8 = if (dir.len == 0) ".gitattributes" else try u.arena.print("{s}/.gitattributes", .{dir});
                if (u.index.find(name)) |there| try found.put(u.arena, name, .{ .mode = there.mode, .oid = there.oid });
                if (dir.len == 0) break;
                dir = std.Io.Dir.path.dirnamePosix(dir) orelse "";
            }
        }
        return found;
    }

    /// Remove the files that leave, each whose stat still says it is the
    /// entry's, and mark their entries.
    fn takeOut(u: *SparseUpdate) Error!void {
        const io = u.io;
        const wt = u.wt.get();
        const options = u.options;
        for (u.leaving.items) |entry| {
            const path = try readable(entry.path, options.rules.protect);
            if (entry.mode == .gitlink) {
                try leaveGitlink(io, wt, path, options);
            } else if (try fs.statAt(io, wt, path.bytes)) |found| {
                // git's `verify_uptodate`: a stat that does not match is a
                // change, without reading the file.
                if (!entry.matchesStat(found.stat, options.rules.statCompare())) {
                    u.outcome.kept_dirty += 1;
                    try u.despite.append(u.arena, entry.path);
                    continue;
                }
                if (try realLeadingPath(io, wt, path.bytes)) fs.deleteFile(io, wt, path.bytes) catch |err| switch (err) {
                    error.FileNotFound, error.NotDir, error.IsDir => {},
                    else => |e| return e,
                };
                if (options.remove_empty_directories) {
                    if (path.dirname()) |parent| try removeEmptyDirectories(io, wt, parent);
                }
            }
            entry.skip_worktree = true;
            u.outcome.skipped += 1;
        }
    }
};

/// Take a submodule the sparse patterns leave out of the working tree: its
/// directory goes when it is empty, and one that is checked out stays, as
/// git's `unlink_entry` leaves it. Its commit is not asked about, and it is
/// never moved.
fn leaveGitlink(io: Io, wt: Io.Dir, path: safe_path.Checked, options: CheckoutOptions) Error!void {
    var rules = options.rules;
    rules.submodules = null;
    try removeGitlink(io, wt, path.bytes, rules);
    if (!options.remove_empty_directories) return;
    if (path.dirname()) |parent| try removeEmptyDirectories(io, wt, parent);
}

/// What `list` found.
pub const Listing = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: std.heap.ArenaAllocator.State,
    /// Paths in the index, then untracked ones, each group sorted.
    paths: []const []const u8,
    /// How many of `paths` are tracked; the rest are untracked.
    tracked_count: usize,

    /// Release the listing.
    pub fn deinit(l: *Listing) void {
        var arena = l.arena.promote(l.gpa);
        arena.deinit();
        l.* = undefined;
    }

    /// The tracked paths.
    pub fn tracked(l: *const Listing) []const []const u8 {
        return l.paths[0..l.tracked_count];
    }

    /// The untracked paths.
    pub fn untracked(l: *const Listing) []const []const u8 {
        return l.paths[l.tracked_count..];
    }
};

/// The index's paths plus the untracked ones, with the ignore rules applied:
/// what `git ls-files --cached --others --exclude-standard --deduplicate`
/// lists, a conflicted path once among the index's. A repository inside the
/// working tree that the index has nothing for is one untracked path ending
/// in `/`; a FIFO, a socket or a device is none.
///
/// A sparse directory is listed as itself, with its trailing slash, which
/// is what `git ls-files --sparse` prints, and the walk for untracked paths
/// does not go into one: what is there is outside the sparse checkout.
pub fn list(
    gpa: Allocator,
    io: Io,
    wt: Io.Dir,
    inputs: Inputs,
    rules: Rules,
) Self.Error!Listing {
    const index = inputs.index;
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_instance.deinit();
    const arena = arena_instance.allocator();

    var paths: std.ArrayList([]const u8) = .empty;
    for (index.entries.items) |entry| {
        // A conflict's stages are one path, and lie beside each other.
        if (entry.stage != 0 and paths.items.len != 0 and std.mem.eql(u8, paths.items[paths.items.len - 1], entry.path)) continue;
        try paths.append(arena, try arena.dupe(u8, entry.path));
    }
    const tracked_count = paths.items.len;

    var scan: ListScan = .{
        .gpa = gpa,
        .arena = arena,
        .io = io,
        .wt = .of(wt),
        .index = index,
        .folded = .init(gpa, index, rules.ignore_case),
        .rules = rules.over(index, inputs.db),
        .out = &paths,
    };
    defer scan.folded.deinit();
    try scan.walk("", 0);

    order.bytes([]const u8, paths.items[0..tracked_count]);
    order.bytes([]const u8, paths.items[tracked_count..]);

    return .{
        .gpa = gpa,
        .arena = arena_instance.state,
        .paths = paths.items,
        .tracked_count = tracked_count,
    };
}

const ListScan = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    wt: aegis.own.Unowned(Io.Dir),
    index: *Index,
    /// The index's names under `core.ignoreCase`.
    folded: FoldedNames,
    rules: Rules,
    out: *std.ArrayList([]const u8),

    fn walk(s: *ListScan, dir_path: []const u8, depth: u32) Error!void {
        if (depth > object.max_tree_depth) return error.TreeTooDeep;
        var opened = (try openWalkDirectory(s.io, s.wt.get(), dir_path)) orelse return;
        defer opened.deinit(s.io);
        const dir = opened.borrow().*;

        const ignore_mark = if (s.rules.ignore) |rules| rules.mark() else null;
        if (s.rules.ignore) |rules| try ignore.addOpened(rules, s.io, dir, dir_path, s.rules.behind);
        defer if (ignore_mark) |at| s.rules.ignore.?.popTo(at);

        var scan = try dir_scan.Scan.init(s.gpa, s.io, dir, .{ .precompose = s.rules.precompose_unicode });

        defer scan.deinit();
        while (try scan.next()) |item| {
            // A step is one file: the scan reads names in batches, and an
            // unchanged file reads nothing more.
            try s.io.checkCancel();
            if (s.folded.isDotGit(item.name)) continue;
            const path = if (dir_path.len == 0)
                try s.arena.dupe(u8, item.name)
            else
                try s.arena.print("{s}/{s}", .{ dir_path, item.name });
            const found = item.entry;
            if (found.kind == .directory) {
                // A submodule's directory is its own repository's to list.
                const entry_there: ?*const index_mod.Entry = s.index.find(path) orelse unmergedEntry(s.index, path);
                if (entry_there) |entry| {
                    if (entry.mode == .gitlink) continue;
                }
                // Spelled as the index has it, where it has files under it.
                var tracked: ?[]const u8 = path;
                if (!s.index.hasDirectory(path)) {
                    const spelled = try s.folded.find(path);
                    if (entry_there == null and spelled.gitlink) continue;
                    tracked = spelled.directory;
                }
                if (tracked == null) {
                    if (s.rules.ignore) |rules| {
                        if (rules.matchPath(path, .dir).excluded) continue;
                    }
                    // A repository inside the working tree is its own to
                    // list: git names it once, as `sub/`.
                    if (try gitlink.isRepository(s.gpa, s.io, s.wt.get(), path)) {
                        try s.out.append(s.arena, try s.arena.print("{s}/", .{path}));
                        continue;
                    }
                }
                if (s.index.sparse) {
                    const as_dir = try s.arena.print("{s}/", .{tracked orelse path});
                    if (s.index.find(as_dir)) |entry| {
                        if (entry.isSparseDirectory()) continue;
                    }
                }
                try s.walk(path, depth + 1);
                continue;
            }
            if (s.index.find(path) != null or unmergedEntry(s.index, path) != null) continue;
            if (!holdsContent(found) or (try s.folded.find(path)).entry != null) continue;
            if (s.rules.ignore) |rules| {
                if (rules.matchPath(path, .file).excluded) continue;
            }
            try s.out.append(s.arena, path);
        }
    }
};
