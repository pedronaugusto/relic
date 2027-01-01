//! The front door: open or create a repository and reach everything in it.
//!
//! A repository is a local directory. Nothing here talks to a network or
//! reads a clock. Signing a write needs the caller's `program.Programs`.

const ErrorNamespace = @This();
const Self = @This();

// The modules relic's API puts under this one, as `relic.repo.<name>`.
const hooks = @import("../hooks.zig");
const program = @import("../process.zig").program;

const fs = @import("../fs/fs.zig");
const disk_names = @import("../fs.zig").disk_names;
const names_path = @import("../names/path.zig");
const names_ref = @import("../names.zig").ref;
const discover_directory = @import("../discover/directory.zig");
const safe = @import("safe.zig");
const rev_parse = @import("rev_parse.zig");
const grants = @import("grants.zig");
const path_attributes = @import("path_attributes.zig");

const std = @import("std");
const expect = @import("shakedown").expect;
const builtin = @import("builtin");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const odb_mod = @import("../odb/odb.zig");
const odb_policy = @import("../odb/policy.zig");
const odb_unsynced = @import("../odb/unsynced.zig");
const pack_mod = @import("../odb/pack.zig");
const index_mod = @import("../index/index.zig");
const untracked_mod = @import("../index/untracked.zig");
const refs_mod = @import("../refs/refs.zig");
const config_mod = @import("../config/config.zig");
const config_write = @import("../config/write.zig");
const commit_cache = @import("cache.zig");
const shallow = @import("../walk/shallow.zig");
const ignore = @import("../patterns.zig").ignore;
const attributes = @import("../patterns.zig").attributes;
const pathspec = @import("../patterns.zig").pathspec;
const sparse = @import("../patterns.zig").sparse;
const worktree = @import("../checkout/checkout.zig");
const worktrees = @import("../checkout/worktrees.zig");
const filter = @import("../checkout/filter.zig");
const reftable_stack = @import("../refs/reftable/stack.zig");
const signing = @import("../object/signing.zig");
const message = @import("../object/message.zig");
const encoding = @import("../text.zig").encoding;
const date_mod = @import("../text.zig").date;
const diagnostic_mod = @import("../report.zig").diagnostic;
const repository_format = @import("../discover.zig").format;
const gitfile = @import("../discover.zig").gitfile;
const RepositoryFormat = repository_format.Format;

const Oid = hash.Oid;

/// Errors from opening, creating or refreshing a repository and reading its objects.
pub const Error = error{
    /// No `.git` directory or file at the path or above it.
    NotARepository,
    /// `.git/shallow` holds a line that is not an object name.
    MalformedShallowFile,
    /// `core.repositoryFormatVersion` is a number this release does not
    /// know. `OpenOptions.diagnostics` names the setting on a failed open;
    /// the caller-owned diagnostic does so on a failed refresh.
    UnsupportedRepositoryVersion,
    /// An `extensions.*` this release does not implement, at format version
    /// 1 where git requires every extension to be understood.
    /// The caller-owned diagnostic names it.
    UnsupportedExtension,
    /// `extensions.refStorage` names a format other than `files` and
    /// `reftable`. The refs are somewhere this release does not read, and
    /// reporting the repository as having none would be worse than refusing
    /// it.
    UnsupportedRefStorage,
    /// `extensions.objectFormat` names a hash this release does not have.
    UnknownObjectFormat,
    /// The `.git` file's `gitdir:` line points nowhere.
    BrokenGitFile,
    /// `init` was given a path that already holds a repository.
    RepositoryExists,
    /// Peeling crossed the maximum annotated-tag chain without reaching a
    /// non-tag object.
    TagDepthExceeded,
    /// The configuration read again by `refreshConfig` names another hash
    /// than the one the repository was opened with. Every object name it
    /// holds would change, so it is opened again rather than refreshed.
    ObjectFormatChanged,
    /// The configuration read again by `refreshConfig` names another ref
    /// backend. The store and its cache were opened for the old one, so
    /// the repository must be reopened.
    RefStorageChanged,
    /// A memory-only edit (`editConfig`) names the repository's format:
    /// `core.repositoryFormatVersion` or an `extensions.*`, which only the
    /// repository's own file says. `writeConfig` writes it there.
    FormatEditInMemory,
    /// The repository discovered belongs to another user and
    /// `safe.directory` does not name it: git's "detected dubious
    /// ownership".
    DubiousOwnership,
    /// A bare repository discovered where `safe.bareRepository` is
    /// `explicit`: git's "cannot use bare repository".
    ImplicitBareRepository,
    /// `core.worktree` names a directory that cannot be opened: git's
    /// "cannot chdir to". See `Repository.OpenOptions.core_worktree`.
    UnusableWorkTree,
    /// `core.sharedRepository` is a mode that leaves the owner unable to
    /// read or write.
    InvalidSharedMode,
    /// The tree `attr.tree` names nests deeper than `core.maxTreeDepth`.
    TreeTooDeep,
    /// `attr.tree` names its tree by `@{<date>}`: no clock is given where
    /// attributes are read.
    DateNeedsClock,
} || object.ParseError || discover_directory.Error || Allocator.Error || Io.Dir.OpenError || aegis.own.ReadFileError ||
    Io.Dir.CreateDirError || Io.Dir.CreateDirPathError || Io.Dir.WriteFileError ||
    Io.File.OpenError || Io.Writer.Error || Io.File.SyncError ||
    config_mod.ParseError || config_mod.ValueError || config_mod.PathSettingError || odb_mod.Error ||
    refs_mod.ReadError || refs_mod.TransactionError || worktrees.Error || ignore.FileError;

/// Errors from writing a commit or a tag, which may be signed.
pub const WriteError = Error || signing.Error || object.Commit.WriteError || error{
    /// `i18n.commitEncoding` set with no value, which git dies on.
    InvalidEncodingSetting,
    /// A commit message holding a NUL byte, which git refuses.
    NulInMessage,
};

/// How deep `open` walks upwards looking for a `.git`.
pub const max_discovery_depth: u8 = 64;

/// Caller-owned output for repository and history operations.
pub const Diagnostic = diagnostic_mod.Diagnostic;

/// Errors from `templateDir`.
pub const TemplateDirError = Allocator.Error || Io.Cancelable || error{ UnexpandablePath, UnstatablePath };

/// `init.templateDir` in `config`, as git's `template_dir_cb` reads it for
/// `git init`: every value in order, a bare name unsetting it, the rest a
/// path setting (`config.pathSetting`) found from `base`, the directory
/// being made into a repository, where git init runs; an `:(optional)`
/// directory that is not there is the value as written, `:(optional)`
/// and all, as git keeps it. `null` when it is not set. The path is
/// `gpa`'s.
pub fn templateDir(gpa: Allocator, io: Io, base: Io.Dir, config: *const config_mod.Config) TemplateDirError!?[]u8 {
    var found: ?[]u8 = null;
    errdefer if (found) |path| gpa.free(path);
    var it = config.iterate(&.{"init.templatedir"});
    while (it.next()) |entry| {
        const path: ?[]u8 = if (entry.value) |value| (config_mod.pathSetting(gpa, io, base, config.sources.home, value) catch |err| return switch (err) {
            error.MissingPath => aegis.assert.never("a value is passed, so its path is never missing"),
            else => |e| e,
        }) orelse try gpa.dupe(u8, value) else null;
        if (found) |old| gpa.free(old);
        found = path;
    }
    return found;
}

/// An open repository.
/// What `.lfsconfig` was last found from: see `Repository.lfsconfigText`.
const LfsconfigCache = struct {
    key: LfsconfigKey,
    text: ?[]u8,
    /// When the key was taken, by the wall clock files are stamped from.
    seen_at: Wall,

    /// Whether the key can prove nothing changed since: each file in it
    /// was stamped well before it was looked at. A file stamped close to
    /// that moment can be rewritten at the same size inside one tick of
    /// the filesystem's clock and keep every time it had, git's racy-clean
    /// case, so it is read again instead.
    fn settled(cache: LfsconfigCache) bool {
        const cutoff = cache.seen_at.saturatingSub(racy_window);
        if (cache.key.worktree) |w| if (!w.before(cutoff)) return false;
        if (cache.key.index) |ix| if (!ix.file.before(cutoff)) return false;
        return true;
    }
};

/// How far behind the moment it was looked at a file's times must lie for
/// a rewrite to be sure to move them: filesystems stamp from a coarse clock
/// (a scheduler tick on Linux, about 16ms on Windows, two seconds on FAT).
const racy_window = aegis.units.Duration(.nanosecond, i96).literal("2s");

/// The wall clock files are stamped from, to the nanosecond: what `stat`
/// and `Io.Clock.real` give, held whole.
const Wall = aegis.units.Instant(.real, .nanosecond, i96);

const LfsconfigKey = struct {
    /// The working tree's `.lfsconfig`, when there is one: nothing else
    /// is looked at then.
    worktree: ?FileStamp = null,
    index: ?IndexStamp = null,
    head: ?hash.Oid = null,
};

/// A file as `stat` sees it, for knowing it has not changed.
const FileStamp = struct {
    size: u64,
    mtime: Wall,
    ctime: Wall,
    inode: Io.File.INode,

    fn of(st: Io.File.Stat) FileStamp {
        return .{ .size = st.size, .mtime = .fromTimestamp(st.mtime, .exact), .ctime = .fromTimestamp(st.ctime, .exact), .inode = st.inode };
    }
    fn before(stamp: FileStamp, cutoff: Wall) bool {
        return stamp.mtime.compare(cutoff) == .lt and stamp.ctime.compare(cutoff) == .lt;
    }
};

/// The index as `stat` sees it, and the checksum it ends with, which is
/// zero when `index.skipHash` leaves it out.
const IndexStamp = struct {
    file: FileStamp,
    checksum: [hash.max_raw_len]u8 = @splat(0),
};

const config_owner = @import("../config/state.zig");
const kernel = @import("kernel.zig");
const input = @import("input.zig");

/// The directories `Repository.open` found, before the repository is read,
/// each with its one owner.
const Discovered = struct {
    git_dir: fs.OwnedDir,
    /// The shared directory where it is a handle of its own, a linked
    /// worktree's; `null` where it is `git_dir`.
    common_dir: ?fs.OwnedDir,
    work_dir: ?fs.OwnedDir,
    git_dir_is: GitDirIs = .elsewhere,
    /// Whether the repository and its main worktree are bare, where another
    /// handle on it has settled that and where the working tree is; `null`
    /// where its configuration is to say.
    bareness: ?Bareness = null,

    /// Where the git directory was found, for the path git knows it by
    /// before any link is resolved.
    const GitDirIs = union(enum) {
        /// The directory `open` was given.
        start,
        /// The `.git` in it.
        in_start,
        /// The `.git` of a directory above it.
        in_parent,
        /// Named by a `.git` file, a bare one above the start, or one just
        /// made: known by its resolved path alone.
        elsewhere,
        /// Known by this path to the handle this one is opened from, whose
        /// it is.
        at: []const u8,
    };

    fn close(d: *Discovered, io: Io) void {
        if (d.common_dir) |*common| common.deinit(io);
        d.git_dir.deinit(io);
        if (d.work_dir) |*work| work.deinit(io);
    }
};

/// Whether a repository is bare, for the worktree opened and for the main
/// one.
const Bareness = struct { own: bool, main: bool };

/// Where `Repository.loadIgnore` reads its two levels, as absolute paths on
/// the caller's `gpa`: what a caller watching for a rule to change watches
/// beside the working tree's own `.gitignore` files. Neither file need
/// exist.
pub const IgnoreSources = struct {
    pub const Error = ErrorNamespace.Error;

    /// `core.excludesFile`, a relative one taken from the repository's top
    /// as `loadIgnore` reads it, or `ignore` in the person's git directory
    /// (`config.Sources.xdg_dir`) while it is unset; `null` without either.
    excludes_file: ?[]u8,
    /// `info/exclude` in the common directory.
    info_exclude: []u8,

    pub fn deinit(sources: *IgnoreSources, gpa: Allocator) void {
        if (sources.excludes_file) |path| gpa.free(path);
        gpa.free(sources.info_exclude);
        sources.* = undefined;
    }
};

const RepositoryData = struct {
    gpa: Allocator,
    /// The per-worktree directory: `.git`, or a linked worktree's
    /// administrative directory.
    git_dir: fs.OwnedDir,
    /// The shared directory where it is a handle of its own: the main
    /// `.git` of a linked worktree. `null` in a repository with no linked
    /// worktrees, where it is `git_dir`.
    common_dir: ?fs.OwnedDir,
    /// The working tree, or `null` where there is none.
    work_dir: ?fs.OwnedDir,
    /// What `core.bare` said when the repository was opened.
    bareness: Bareness = .{ .own = false, .main = false },
    /// Owned ref store, allocated by `finish`. Its format and cache are
    /// reached only through `refStore`.
    refs_state: *refs_mod.Store,
    /// Opaque ownership of the published configuration: what the files
    /// held at `open`, or when `refreshConfig` last found one changed, or
    /// when `writeConfig` last wrote one, with `editConfig`'s values over
    /// them. Nothing reads the files again behind the caller's back, so
    /// another process's `git config` is seen after a `refreshConfig` and
    /// not before; a write reads its own file again under its lock, so
    /// what another process wrote there stays. An `includeIf` is decided
    /// against this repository's `.git` directory and the branch `HEAD`
    /// was on when the files were read.
    config_state: *config_owner.State,
    odb: odb_mod.Odb,
    /// What `core.sharedRepository` asked of permissions when the
    /// repository was opened: the objects, refs, logs, index and
    /// configuration it writes are given them.
    shared: fs.Shared = .umask,
    /// `core.fsync`, `core.fsyncMethod` and `core.fsyncObjectFiles`, as the
    /// published configuration says: which of the objects, packs, refs and
    /// index are synced, and how.
    fsync: fs.Fsync = .default,
    /// What `lfsconfigText` last found, and what it was found from.
    lfsconfig_cache: aegis.BlockingGuarded(?LfsconfigCache) = .init(null),
    /// What `Repository.timestampResolution` measured; `null` until asked.
    timestamp_resolution: aegis.BlockingGuarded(?fs.Resolution) = .init(null),
    /// The engines' `core` settings, from the published configuration.
    settings: Settings = undefined,
    /// The shallow file as it was read or last written: a write over
    /// another writer's change is refused.
    shallow_seen: shallow.Seen = null,
    /// Commits read through `commitInfo` and `commitTree`, kept.
    commits: commit_cache.Cache = .{},
    /// Where an untracked cache made here says it was made: git's
    /// "Location <working tree>, system <kernel>". `null` without a
    /// working tree.
    untracked_ident: ?[]u8 = null,
    /// `extensions.submodulePathConfig`, from the repository's format.
    submodule_path_config: bool = false,
    /// git for Windows' `core.unsetenvvars`, each name owned: what
    /// `Repository.programs` takes out of every program's environment.
    unset_env_vars: [][]u8 = &.{},
    /// `OpenOptions.replace_objects`: whether replace refs may be followed
    /// at all, whatever `core.useReplaceRefs` says.
    replace_objects: bool = true,
    /// `OpenOptions.replace_ref_base`, owned.
    replace_ref_base: []u8 = &.{},
    /// What the ref store asks of the objects: `Repository.refObjects`.
    ref_objects: refs_mod.Peeler = .{ .vtable = &.{ .peel = Repository.peelForRefs, .exists = Repository.existsForRefs, .sync = Repository.syncForRefs } },
    /// What lists the replace refs for the object database.
    replacement_lister: odb_mod.Odb.Replacements.Lister = .{ .vtable = &.{ .list = Repository.listReplacements } },

    fn closeDirectories(d: *RepositoryData, io: Io) void {
        if (d.common_dir) |*common| common.deinit(io);
        d.git_dir.deinit(io);
        if (d.work_dir) |*work| work.deinit(io);
    }
};

/// The `core` settings engines take, read once from a published
/// configuration with git's defaults: what the working tree is like and how
/// far to believe it.
/// `core.createObject`: `rename` or `link`, git's default; anything else, a
/// bare name among them, git's "invalid mode for object creation".
fn createObjectOf(config: *const config_mod.Config) ErrorNamespace.Error!odb_policy.CreateObject {
    const entry = config.find("core.createobject") orelse return .link;
    const value = entry.value orelse return error.MalformedValue;
    if (std.mem.eql(u8, value, "rename")) return .rename;
    if (std.mem.eql(u8, value, "link")) return .link;
    return error.MalformedValue;
}

/// git for Windows' `core.unsetenvvars`: its names, split at each comma as
/// git's `do_unset_environment_variables` splits them, `PERL5LIB` unset;
/// none outside Windows. Owned.
fn unsetEnvVarsOf(gpa: Allocator, config: *const config_mod.Config) Allocator.Error![][]u8 {
    if (builtin.target.os.tag != .windows) return &.{};
    const value = config.get("core.unsetenvvars") orelse "PERL5LIB";
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    var parts = std.mem.splitScalar(u8, value, ',');
    while (parts.next()) |name| {
        if (name.len == 0) continue;
        try names.ensureUnusedCapacity(gpa, 1);
        names.appendAssumeCapacity(try gpa.dupe(u8, name));
    }
    return names.toOwnedSlice(gpa);
}

fn freeNames(gpa: Allocator, names: [][]u8) void {
    for (names) |n| gpa.free(n);
    if (names.len != 0) gpa.free(names);
}

/// git for Windows' `core.hideDotFiles` (`mingw_core_config`): `dotGitOnly`
/// in any case, else a boolean; `dotGitOnly` unset. Outside Windows git
/// reads none of it and nothing is hidden.
fn hideDotFilesOf(config: *const config_mod.Config) ErrorNamespace.Error!fs.HideDotFiles {
    if (builtin.target.os.tag != .windows) return .none;
    const entry = config.find("core.hidedotfiles") orelse return .dot_git_only;
    const value = entry.value orelse return .all;
    if (std.ascii.eqlIgnoreCase(value, "dotgitonly")) return .dot_git_only;
    return if (try config_mod.parseBool(value)) .all else .none;
}

/// `core.logAllRefUpdates` as git's `git_default_core_config` reads it:
/// `always` in any case, else a boolean, a name with no value true. `null`
/// where it is not set.
fn logRefsOf(config: *const config_mod.Config) ErrorNamespace.Error!?refs_mod.LogPolicy {
    const entry = config.find("core.logallrefupdates") orelse return null;
    const value = entry.value orelse return .standard;
    if (std.ascii.eqlIgnoreCase(value, "always")) return .always;
    return if (try config_mod.parseBool(value)) .standard else .existing_only;
}

pub const Settings = struct {
    /// `core.ignoreCase`: the working tree folds case.
    ignore_case: bool,
    /// `core.precomposeUnicode`, acted on on macOS only, as git acts on it:
    /// a name read from a directory in its decomposed spelling is taken
    /// composed.
    precompose_unicode: bool,
    /// `core.fileMode`: the executable bit is real (git's default where
    /// the platform has one).
    file_mode: bool,
    /// `core.symlinks`: links are made as links (not on Windows by default).
    symlinks: bool,
    /// `core.checkStat`: how much of a stat to compare.
    check_stat: fs.Stat.Check,
    /// `core.trustCtime`: whether a changed status-change time says the
    /// file may have changed (git's default: true).
    trust_ctime: bool,
    /// `core.ignoreStat`: what an add or a write takes the stat of is
    /// assumed unchanged from then on.
    ignore_stat: bool,
    /// `core.lockfilePid`: each lock names its holder in a `~pid.lock`
    /// beside it while it is held.
    lockfile_pid: bool,
    /// `core.configLockTimeout`: how long a configuration file's lock is
    /// waited for (git's default: a second).
    config_lock: fs.OnContention,
    /// `core.preferSymlinkRefs`: a symbolic ref written as a symbolic link.
    prefer_symlink_refs: bool,
    /// `core.logAllRefUpdates`: which ref updates are logged. `null` unset,
    /// where it goes by whether the repository is bare
    /// (`Repository.reflogPolicy`).
    log_refs: ?refs_mod.LogPolicy,
    /// `core.createObject`: how a new loose object takes its name.
    create_object: odb_policy.CreateObject,
    /// git for Windows' `core.hideDotFiles`: what is made hidden. Read on
    /// Windows alone, as git reads it; elsewhere nothing is hidden.
    hide_dot_files: fs.HideDotFiles,
    /// `core.commitGraph`: commits are read from the commit-graph where it
    /// may be believed (git's default: true).
    use_commit_graph: bool,
    /// `core.maxTreeDepth`: how deep a tree may nest (git's default 2048).
    max_tree_depth: u32,
    /// `core.protectNTFS` (on everywhere) and `core.protectHFS` (on macOS):
    /// the spellings of `.git` another file system opens as it.
    protect: names_path.Protect,
    /// `core.untrackedCache` as git's `prepare_repo_settings` reads it: a
    /// boolean writes or removes the cache an index carries, anything else
    /// keeps what it carries; unset, `feature.manyFiles` writes it.
    untracked_cache: UntrackedCacheSetting,
    /// The walk a new untracked cache serves, as git's
    /// `new_untracked_cache_flags` reads `status.showUntrackedFiles`.
    untracked_flags: u32,
    /// `core.splitIndex`: `true` splits the index on its next write,
    /// `false` writes it whole, `null` keeps what it is.
    split_index: ?bool,
    /// `core.useReplaceRefs`: objects are read through the replace refs
    /// (git's default: true).
    use_replace_refs: bool,

    pub const UntrackedCacheSetting = enum { keep, write, remove };

    /// The settings `config` gives, git's defaults where it gives none.
    pub fn of(config: *const config_mod.Config) ErrorNamespace.Error!Settings {
        const check: fs.Stat.Check = if (config.get("core.checkstat")) |text|
            (if (std.ascii.eqlIgnoreCase(text, "default")) .full else if (std.ascii.eqlIgnoreCase(text, "minimal")) .minimal else return error.MalformedValue)
        else
            .full;
        const depth = try config.getInt(c_int, "core.maxtreedepth", object.max_tree_depth);
        if (depth < 0 or depth > std.math.maxInt(u32)) return error.MalformedValue;
        return .{
            .ignore_case = try config.getBool("core.ignorecase", false),
            .use_replace_refs = try config.getBool("core.usereplacerefs", true),
            // git reads the setting everywhere, and refuses a bad value
            // everywhere, but composes on macOS alone
            .precompose_unicode = try config.getBool("core.precomposeunicode", false) and builtin.target.os.tag == .macos,
            .file_mode = try config.getBool("core.filemode", Io.File.Permissions.has_executable_bit),
            .symlinks = try config.getBool("core.symlinks", builtin.target.os.tag != .windows),
            .check_stat = check,
            .trust_ctime = try config.getBool("core.trustctime", true),
            .ignore_stat = try config.getBool("core.ignorestat", false),
            .lockfile_pid = try config.getBool("core.lockfilepid", false),
            .config_lock = try Repository.lockTimeout(config, "core.configlocktimeout", 1000),
            .hide_dot_files = try hideDotFilesOf(config),
            .prefer_symlink_refs = try config.getBool("core.prefersymlinkrefs", false),
            .log_refs = try logRefsOf(config),
            .create_object = try createObjectOf(config),
            .use_commit_graph = try config.getBool("core.commitgraph", true),
            .max_tree_depth = @intCast(depth),
            .protect = .{
                .ntfs = try config.getBool("core.protectntfs", true),
                .hfs = try config.getBool("core.protecthfs", builtin.target.os.tag == .macos),
            },
            .untracked_cache = untracked: {
                const fallback: UntrackedCacheSetting = if (try config.getBool("feature.manyfiles", false)) .write else .keep;
                const entry = config.find("core.untrackedcache") orelse break :untracked fallback;
                const value = entry.value orelse break :untracked fallback;
                // git_parse_maybe_bool: `keep`, or anything else it cannot read,
                // leaves the default (prepare_repo_settings).
                const on = config_mod.parseBool(value) catch break :untracked fallback;
                break :untracked if (on) .write else .remove;
            },
            // repo_config_get_maybe_bool: a value it cannot read is unset.
            .split_index = if (config.find("core.splitindex")) |entry|
                (if (entry.value) |value| (config_mod.parseBool(value) catch null) else true)
            else
                null,
            .untracked_flags = if (config.get("status.showuntrackedfiles")) |mode|
                (if (std.mem.eql(u8, mode, "all")) 0 else untracked_mod.show_other_directories | untracked_mod.hide_empty_directories)
            else
                untracked_mod.show_other_directories | untracked_mod.hide_empty_directories,
        };
    }
};

/// git's `get_ident_string`: "Location <the working tree's real path>,
/// system <the kernel's name>", which an untracked cache carries and is
/// trusted by.
fn untrackedIdent(gpa: Allocator, io: Io, work: Io.Dir) (Allocator.Error || Io.Dir.RealPathFileAllocError)![]u8 {
    const real = try fs.realPathAlloc(gpa, io, work, ".");
    defer gpa.free(real);
    if (builtin.target.os.tag == .windows) return gpa.print("Location {s}, system Windows", .{real});
    var buffer: kernel.Buffer = undefined;
    return gpa.print("Location {s}, system {s}", .{ real, kernel.name(&buffer) });
}

pub const Repository = struct {
    /// How `refreshConfig` reports.
    pub const RefreshConfigOptions = struct {
        /// Names a refusal; cleared on every call.
        diagnostics: ?*Diagnostic = null,
    };

    /// How `writeConfig` reports.
    pub const WriteConfigOptions = struct {
        /// Names a refusal; cleared on every call.
        diagnostics: ?*Diagnostic = null,
    };

    /// How `editConfig` reports.
    pub const EditConfigOptions = struct {
        /// Names a refusal; cleared on every call.
        diagnostics: ?*Diagnostic = null,
    };

    /// How `writeCommit` reports.
    pub const WriteCommitOptions = struct {
        /// Keeps the refused setting or signing stderr; cleared on every call.
        diagnostics: ?*Diagnostic = null,
    };

    /// How a repository is created.
    pub const CreateOptions = struct {
        /// The hash every object name is written with. `null` takes
        /// `init.defaultObjectFormat` from the configuration levels below,
        /// else SHA-1, as git's `repository_format_configure` does.
        object_format: ?hash.Kind = null,
        /// The branch `HEAD` points at before the first commit. `null` takes
        /// `init.defaultBranch` from the levels below and the template's own
        /// configuration, as git's `repo_default_branch_name` reads it after
        /// the template is copied, else git 2.55's `master`.
        default_branch: ?[]const u8 = null,
        /// A repository with no working tree.
        bare: bool = false,
        /// Whether `core.filemode` is recorded as true. The caller decides,
        /// because probing means writing a file.
        file_mode: bool = Io.File.Permissions.has_executable_bit,
        /// What the object database is opened with, including whether every
        /// SHA-1 name it takes is checked for a collision attack.
        odb: odb_mod.Options = .{},
        /// Where the refs are kept: loose files and `packed-refs`, or a
        /// reftable stack, which is `git init --ref-format=reftable` and which
        /// git 3.0 makes the default. `null` takes `init.defaultRefFormat`
        /// from the levels below, else a reftable under `feature.experimental`,
        /// else files.
        ref_format: ?refs_mod.Format = null,
        /// The person's configuration, which git's `init` reads its defaults
        /// from, as `OpenOptions.user_config` gives it. The repository
        /// returned holds its own configuration alone; `open` reads both.
        user_config: config_mod.Sources = .{},
        /// The template directory git copies into a new repository: what
        /// `--template`, `GIT_TEMPLATE_DIR`, `init.templateDir`
        /// (`templateDir` reads it) or git's own installed one names, opened by
        /// the caller. Everything in it but dotfiles is copied, nothing already
        /// there replaced, a `config` in it the start of the repository's own.
        template: ?aegis.own.Unowned(Io.Dir) = null,
        /// `--shared`: written as `core.sharedRepository`, with
        /// `receive.denyNonFastforwards`, and given to everything made. `null`
        /// takes the template configuration's.
        shared: ?fs.Shared = null,
        /// Whether `core.ignorecase` is recorded as true: git probes for a file
        /// system that folds case, and the caller decides here, as with
        /// `file_mode`.
        ignore_case: bool = false,
        /// Whether the file system holds symbolic links; git records
        /// `core.symlinks = false` where it does not.
        symlinks: bool = true,
        /// `core.precomposeunicode`, which git records on macOS from its probe
        /// of how the file system stores decomposed names; `null` records
        /// nothing.
        precompose_unicode: ?bool = null,
    };

    pub const Error = ErrorNamespace.Error;

    /// Private: handles, caches and live configuration, together.
    state: *anyopaque,

    fn data(repo: *const Repository) *RepositoryData {
        return @ptrCast(@alignCast(repo.state)); // a Repository's state is the RepositoryData its open allocated
    }

    pub fn allocator(repo: *const Repository) Allocator {
        return repo.data().gpa;
    }

    /// The per-worktree directory, lent until this repository is
    /// deinitialized.
    pub fn gitDirectory(repo: *const Repository) Io.Dir {
        return repo.data().git_dir.borrow().*;
    }

    /// The shared directory, lent until this repository is deinitialized:
    /// the git directory itself but in a linked worktree.
    pub fn commonDirectory(repo: *const Repository) Io.Dir {
        const d = repo.data();
        return if (d.common_dir) |*common| common.borrow().* else d.git_dir.borrow().*;
    }

    /// Whether this is a linked worktree with a distinct common directory.
    pub fn isLinkedWorktree(repo: *const Repository) bool {
        return repo.data().common_dir != null;
    }

    /// The working tree, lent until this repository is deinitialized: where
    /// `core.worktree` says, else the directory `.git` is in. `null` in a
    /// bare repository, and in one opened by its git directory alone.
    pub fn workDirectory(repo: *const Repository) ?Io.Dir {
        return if (repo.data().work_dir) |*work| work.borrow().* else null;
    }

    /// Where git runs for this repository, and so where a relative path in
    /// a setting is found from: the top of the working tree, else the git
    /// directory. Lent, as `gitDirectory` is.
    pub fn topDirectory(repo: *const Repository) Io.Dir {
        return repo.workDirectory() orelse repo.gitDirectory();
    }

    /// Borrowed until this repository is deinitialized.
    pub fn objectDatabase(repo: *const Repository) *odb_mod.Odb {
        return &repo.data().odb;
    }

    pub fn sharedPermissions(repo: *const Repository) fs.Shared {
        return repo.data().shared;
    }

    /// Open the repository at `path`, or the first one above it.
    ///
    /// `path` may be the working tree, the `.git` directory, or a linked
    /// worktree. A `.git` *file* is followed, which is how a linked worktree
    /// is opened.
    pub fn open(gpa: Allocator, io: Io, dir: Io.Dir, options: OpenOptions) Self.Error!Repository {
        diagnostic_mod.reset(options.diagnostics);
        var discovered = try discover(gpa, io, dir, options);
        return finish(gpa, io, &discovered, options);
    }

    /// A second handle on this repository, opened as this one was: its
    /// working tree, or its git directory when it has none, with the same
    /// configuration files and values, home and object database settings,
    /// for work that runs beside this handle -- a fetch from several
    /// remotes at once. Nothing is discovered or checked again: its
    /// directories are this handle's, wherever they were found. It borrows
    /// what this handle keeps open, and must be deinited before it.
    pub fn openAgain(repo: *const Repository, io: Io) Self.Error!Repository {
        var found = try repo.discoveredAgain(io);
        return finish(repo.data().gpa, io, &found, .{
            .odb = repo.objectDatabase().settings(),
            .user_config = repo.configuration().sources,
            .replace_objects = repo.data().replace_objects,
            .replace_ref_base = repo.data().replace_ref_base,
        });
    }

    /// Open the repository at `dir` without asking whose it is: for one
    /// reached from this repository, which is accepted already -- a
    /// submodule, or another working tree. A path from anywhere else goes to
    /// `open`, which asks. git asks where it finds a repository, and not of
    /// one it goes on to from there; `safe.bareRepository` is not asked
    /// about either, whatever `options` say. Nothing is looked for above
    /// `dir`, and `null` options are this handle's `user_config`.
    pub fn openReached(repo: *const Repository, gpa: Allocator, io: Io, dir: Io.Dir, options: ?OpenOptions) Self.Error!Repository {
        var reached = options orelse OpenOptions{ .user_config = repo.configuration().sources };
        reached.discover = false;
        reached.explicit = true;
        return open(gpa, io, dir, reached);
    }

    /// This handle's directories, each opened again, and what it has
    /// settled of them.
    fn discoveredAgain(repo: *const Repository, io: Io) ErrorNamespace.Error!Discovered {
        const again: Io.Dir.OpenOptions = .{ .iterate = true };
        var git_dir = fs.OwnedDir.init(try repo.gitDirectory().openDir(io, ".", again));
        errdefer git_dir.deinit(io);
        var common_dir: ?fs.OwnedDir = if (repo.isLinkedWorktree()) fs.OwnedDir.init(try repo.commonDirectory().openDir(io, ".", again)) else null;
        errdefer if (common_dir) |*common| common.deinit(io);
        const work_dir: ?fs.OwnedDir = if (repo.workDirectory()) |work| fs.OwnedDir.init(try work.openDir(io, ".", again)) else null;
        return .{
            .git_dir = git_dir.move(),
            .common_dir = if (common_dir) |*common| common.move() else null,
            .work_dir = work_dir,
            .git_dir_is = if (repo.configuration().context.git_dir_given) |path| .{ .at = path } else .elsewhere,
            .bareness = repo.data().bareness,
        };
    }

    /// The per-worktree directory `open` with the same `options` finds from
    /// `dir`, refused where `open` refuses it, without reading the
    /// repository: a `.git` folder, where a `.git` file points (a linked
    /// worktree, a submodule), or `dir` itself when it is a git directory.
    /// For a file of the caller's own kept beside the repository rather than
    /// in the working tree. The handle is the caller's.
    pub fn gitDirOf(gpa: Allocator, io: Io, dir: Io.Dir, options: OpenOptions) Self.Error!fs.OwnedDir {
        diagnostic_mod.reset(options.diagnostics);
        var discovered = try discover(gpa, io, dir, options);
        if (discovered.common_dir) |*common| common.deinit(io);
        if (discovered.work_dir) |*work| work.deinit(io);
        return discovered.git_dir.move();
    }

    /// How a repository is opened.
    pub const OpenOptions = struct {
        /// Caller-owned output for a refused repository format or extension.
        /// Cleared on every open, and never retained by the repository.
        diagnostics: ?*Diagnostic = null,
        /// Whether to walk upwards looking for a `.git`.
        discover: bool = true,
        /// The absolute path the directory was reached by, its symbolic
        /// links as they are, as git reads `PWD`; on Windows with either
        /// separator. An `includeIf "gitdir:"` that names a repository
        /// through a link holds by it; without it only the resolved path is
        /// matched.
        path: ?[]const u8 = null,
        /// What the object database is told. `shared`, `fsync`, `pid_file`,
        /// `create_object`, `use_commit_graph`, `max_tree_depth` and
        /// `packing` are not read here: the repository's configuration says
        /// them.
        odb: odb_mod.Options = .{},
        /// The person's configuration: the system, XDG and global files, the
        /// values that beat every file, and the home directory.
        /// `config.user.locate` finds them and `Locations.sources` gives them
        /// whole. This package reads no environment, so the default is none,
        /// and the repository then has no `user.name`, credential helpers,
        /// `insteadOf` rewrites or `core.excludesFile` but its own, nor the
        /// filters of `~/.gitconfig`. `local` and `worktree` are not read
        /// here: those files are the repository's. The names and values are
        /// copied. Each file's directory stays open while the repository
        /// does, because `refreshConfig` reads through it again.
        user_config: config_mod.Sources = .{},
        /// What is checked of who owns the repository found: git's own
        /// check unless asked otherwise. `safe.directory` is read from the
        /// system, global and command-line settings for a repository that is
        /// not the current user's. One reached from a repository that is
        /// open is not asked about (`openReached`).
        ownership: safe.Ownership = .check,
        /// `false` is git's `GIT_NO_REPLACE_OBJECTS` (`--no-replace-objects`):
        /// every object is read as stored, whatever `core.useReplaceRefs`
        /// says. This package reads no environment, so the caller says.
        replace_objects: bool = true,
        /// git's `GIT_REPLACE_REF_BASE`: where the replace refs are, each
        /// named by the object it replaces.
        replace_ref_base: []const u8 = "refs/replace/",
        /// The directory is the git directory, as git's `GIT_DIR` and
        /// `--git-dir` name one: git checks neither `safe.bareRepository`
        /// nor ownership for it.
        explicit: bool = false,
        /// What is made of `core.worktree`, which names the working tree of
        /// a repository whose git directory is somewhere else.
        core_worktree: CoreWorktree = .required,
        /// Absolute paths discovery does not walk up into, as git's
        /// `GIT_CEILING_DIRECTORIES`: the start is still looked at when it
        /// is one, and no directory at or above the nearest one above it
        /// is. Borrowed for the call.
        ceiling_directories: []const []const u8 = &.{},
        /// Whether discovery walks up past the filesystem the start is on,
        /// as git's `GIT_DISCOVERY_ACROSS_FILESYSTEM`; git stops there
        /// unless told.
        across_filesystems: bool = false,

        /// How `core.worktree` is taken.
        pub const CoreWorktree = enum {
            /// The working tree is the directory it names, and one that
            /// cannot be opened is `error.UnusableWorkTree`, as git dies
            /// there.
            required,
            /// The working tree is the directory it names, and there is none
            /// where that cannot be opened: what a server of the
            /// repository's objects and refs asks for, as git's
            /// `upload-pack` never goes there.
            optional,
            /// It is not looked at, for a repository read for its objects and
            /// refs with a working tree nobody asked about.
            ignored,
        };
    };

    fn discover(gpa: Allocator, io: Io, start: Io.Dir, options: OpenOptions) ErrorNamespace.Error!Discovered {
        var current = start;
        var current_owned = false;
        defer if (current_owned) current.close(io);
        // Where the walk stops climbing: the nearest ceiling above the
        // start, by the length of its path, and the start's filesystem.
        var path_buf: [4096]u8 = undefined;
        var path: []const u8 = "";
        var ceiling: ?usize = null;
        if (options.discover and options.ceiling_directories.len != 0) {
            path = try fs.realPath(io, start, &path_buf);
            ceiling = nearestCeiling(path, options.ceiling_directories);
        }
        const here = fs.statAt(io, start, ".") catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => null,
        };
        const device = if (here) |found| found.stat.dev else 0;
        var depth: u8 = 0;
        while (true) : (depth += 1) {
            if (depth > max_discovery_depth) break;

            // A `.git` here: a directory that is a git directory, or a file
            // naming one, which is what a linked worktree and a submodule
            // have. git's `read_gitfile_gently` and `is_git_directory`.
            var dot = try dotGit(gpa, io, current);
            if (dot) |*git_dir| {
                errdefer git_dir.deinit(io);
                var work = fs.OwnedDir.init(try current.openDir(io, ".", .{ .iterate = true }));
                errdefer work.deinit(io);
                const is_file = if (current.statFile(io, ".git", .{})) |st| st.kind == .file else |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    else => false,
                };
                try checkOwnership(gpa, io, options, if (is_file) work.borrow().* else null, work.borrow().*, git_dir.borrow().*);
                var found = try withCommon(io, git_dir, &work);
                found.git_dir_is = if (is_file) .elsewhere else if (depth == 0) .in_start else .in_parent;
                return found;
            }

            // The directory may itself be a git directory — a bare
            // repository, or `.git` handed in directly.
            if (try discover_directory.isGitDirectory(io, current)) {
                var git_dir = fs.OwnedDir.init(try current.openDir(io, ".", .{ .iterate = true }));
                errdefer git_dir.deinit(io);
                try checkBare(gpa, io, options, git_dir.borrow().*);
                try checkOwnership(gpa, io, options, null, null, git_dir.borrow().*);
                var found = try withCommon(io, &git_dir, null);
                if (depth == 0) found.git_dir_is = .start;
                return found;
            }

            if (!options.discover) break;
            if (ceiling) |stop| {
                const up = std.Io.Dir.path.dirnamePosix(path) orelse break;
                // The root's length counts as its slash's.
                if (@max(up.len, 1) <= stop) break;
                path = up;
            }
            const parent = current.openDir(io, "..", .{ .iterate = true }) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => break,
            };
            // The walk stops when `..` is the same directory, which is the
            // filesystem root, and where it would leave the start's
            // filesystem, as git's does unless told otherwise.
            const parent_stat = fs.statAt(io, parent, ".") catch |err| switch (err) {
                error.Canceled => {
                    parent.close(io);
                    return error.Canceled;
                },
                else => null,
            };
            const parent_device = if (parent_stat) |found| found.stat.dev else device;
            const same = sameDir(io, parent, current) catch |err| {
                parent.close(io);
                return err;
            };
            if (same or (!options.across_filesystems and parent_device != device)) {
                parent.close(io);
                break;
            }
            if (current_owned) current.close(io);
            current = parent;
            current_owned = true;
        }
        return error.NotARepository;
    }

    /// The length of the longest ceiling that is a directory above `path`,
    /// `path` itself excluded: git's `longest_ancestor_length`.
    fn nearestCeiling(path: []const u8, ceilings: []const []const u8) ?usize {
        var best: ?usize = null;
        for (ceilings) |raw| {
            const ceiling = if (raw.len > 1) std.mem.trimEnd(u8, raw, "/") else raw;
            if (ceiling.len == 0 or ceiling.len >= path.len) continue;
            if (!std.mem.startsWith(u8, path, ceiling)) continue;
            if (ceiling[ceiling.len - 1] != '/' and path[ceiling.len] != '/') continue;
            if (best == null or ceiling.len > best.?) best = ceiling.len;
        }
        return best;
    }

    /// The git directory a `.git` in `dir` stands for, or `null` when there
    /// is none to take, as git's discovery reads one: a directory that is a
    /// git directory is taken, one that is not is passed over; a file must
    /// be `gitdir: <path>` naming a git directory, and anything else --
    /// unreadable, malformed, naming nothing -- is `error.BrokenGitFile`,
    /// where git dies rather than look further up, as a submodule's damaged
    /// `.git` must never be taken for its superproject.
    fn dotGit(gpa: Allocator, io: Io, dir: Io.Dir) ErrorNamespace.Error!?fs.OwnedDir {
        const st = dir.statFile(io, ".git", .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return null,
        };
        if (st.kind != .file) {
            if (st.kind != .directory) return null;
            var git_dir = fs.OwnedDir.init(dir.openDir(io, ".git", .{ .iterate = true }) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return null,
            });
            const is_git = discover_directory.isGitDirectory(io, git_dir.borrow().*) catch |err| {
                git_dir.deinit(io);
                return err;
            };
            if (is_git) return git_dir.move();
            git_dir.deinit(io);
            return null;
        }
        const target = (gitfile.read(gpa, io, dir, ".git") catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => return error.BrokenGitFile,
        }) orelse return error.BrokenGitFile;
        defer gpa.free(target);
        var git_dir = gitfile.open(io, dir, target, .{ .iterate = true }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return error.BrokenGitFile,
        };
        const is_git = discover_directory.isGitDirectory(io, git_dir.borrow().*) catch |err| {
            git_dir.deinit(io);
            return err;
        };
        if (is_git) return git_dir.move();
        git_dir.deinit(io);
        return error.BrokenGitFile;
    }

    /// The settings a repository cannot write itself: the system, global
    /// and command-line ones, which git's `git_protected_config` reads.
    fn protectedConfig(gpa: Allocator, io: Io, options: OpenOptions) ErrorNamespace.Error!config_mod.Config {
        return config_mod.Config.open(gpa, io, withLocal(options.user_config, null), .{});
    }

    /// The person's configuration with `local` as the repository's own file,
    /// and no worktree file: neither is the person's to name.
    fn withLocal(user: config_mod.Sources, local: ?config_mod.Sources.Path) config_mod.Sources {
        var sources = user;
        sources.local = local;
        sources.worktree = null;
        return sources;
    }

    /// git's `ensure_valid_ownership` for a repository found by discovery:
    /// the `.git` file's directory (`gitfile_in`), the working tree and the
    /// git directory are the current user's, or `safe.directory` names the
    /// working tree, or the git directory where there is none.
    fn checkOwnership(gpa: Allocator, io: Io, options: OpenOptions, gitfile_in: ?Io.Dir, work: ?Io.Dir, git_dir: Io.Dir) ErrorNamespace.Error!void {
        if (options.explicit or options.ownership == .trust) return;
        if (options.ownership == .check) {
            const owned = (if (gitfile_in) |d| try fs.ownedByCurrentUser(io, d, ".git", options.user_config.home) else true) and
                (if (work) |w| try fs.ownedByCurrentUser(io, w, ".", options.user_config.home) else true) and
                try fs.ownedByCurrentUser(io, git_dir, ".", options.user_config.home);
            if (owned) return;
        }
        const path = fs.realPathAlloc(gpa, io, work orelse git_dir, ".") catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => return error.DubiousOwnership,
        };
        defer gpa.free(path);
        var protected = try protectedConfig(gpa, io, options);
        defer protected.deinit();
        if (!try safe.directoryIsSafe(gpa, io, &protected, path, options.user_config.home)) {
            try refuseSetting(options.diagnostics, "safe.directory");
            return error.DubiousOwnership;
        }
    }

    /// git's refusal of a bare repository found by discovery under
    /// `safe.bareRepository=explicit`.
    fn checkBare(gpa: Allocator, io: Io, options: OpenOptions, git_dir: Io.Dir) ErrorNamespace.Error!void {
        if (options.explicit) return;
        var protected = try protectedConfig(gpa, io, options);
        defer protected.deinit();
        // A value git does not know refuses, as git dies there.
        const allowed = safe.bareRepositories(&protected) catch .explicit;
        if (allowed == .all) return;
        const path = fs.realPathAlloc(gpa, io, git_dir, ".") catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => return error.ImplicitBareRepository,
        };
        defer gpa.free(path);
        if (!safe.isImplicitBare(path)) {
            try refuseSetting(options.diagnostics, "safe.bareRepository");
            return error.ImplicitBareRepository;
        }
    }

    /// The repository's directories, taking `git_dir` and `work_dir` from
    /// their owners when it returns them.
    fn withCommon(io: Io, git_dir: *fs.OwnedDir, work_dir: ?*fs.OwnedDir) ErrorNamespace.Error!Discovered {
        // `commondir` makes this a linked worktree: everything shared lives
        // where it points.
        const common = try discover_directory.openCommon(io, git_dir.borrow().*);
        return .{
            .git_dir = git_dir.move(),
            .common_dir = common,
            .work_dir = if (work_dir) |work| work.move() else null,
        };
    }

    /// Whether two handles are one directory.
    fn sameDir(io: Io, a: Io.Dir, b: Io.Dir) Io.Cancelable!bool {
        return fs.sameFile(io, a, ".", b, ".");
    }

    /// Take the working tree `layout` names in place of the one found beside
    /// the git directory, or none, and say whether that leaves the
    /// repository bare: git's `setup_discovered_git_dir` and
    /// `setup_explicit_git_dir`.
    fn placeWorkTree(io: Io, owned: *RepositoryData, layout: repository_format.Layout, options: OpenOptions) ErrorNamespace.Error!Bareness {
        const linked = owned.common_dir != null;
        // Said to be bare, it has no working tree, `core.worktree` or not:
        // git calls the two together an invalid configuration, and refuses
        // what needs one.
        const said_bare = layout.bare orelse false;
        const named = if (said_bare or options.core_worktree == .ignored) null else layout.work_tree;
        var chosen: ?fs.OwnedDir = null;
        if (named) |path| chosen = openWorkTree(io, owned.git_dir.borrow().*, path) catch |err| switch (err) {
            error.Canceled, error.SystemResources, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => |e| return e,
            else => if (options.core_worktree == .optional) null else {
                try refuseSetting(options.diagnostics, "core.worktree");
                return error.UnusableWorkTree;
            },
        };
        if (said_bare or named != null) {
            if (owned.work_dir) |*found| found.deinit(io);
            owned.work_dir = if (chosen) |*dir| dir.move() else null;
        }
        // With nothing said, one opened by its git directory alone is bare,
        // unless its working tree is named; a linked worktree never is.
        const own = layout.bare orelse (!linked and layout.work_tree == null and owned.work_dir == null);
        return .{ .own = own, .main = if (linked) layout.main_bare orelse false else own };
    }

    /// The directory `core.worktree` names, from the git directory `git_dir`.
    fn openWorkTree(io: Io, git_dir: Io.Dir, path: []const u8) Io.Dir.OpenError!fs.OwnedDir {
        // No path is not the git directory itself.
        if (path.len == 0) return error.FileNotFound;
        return gitfile.open(io, git_dir, path, .{ .iterate = true });
    }

    /// The repository `discovered` names, read. Its handles are taken
    /// whatever comes of it: held by the repository, or closed with the
    /// error.
    fn finish(gpa: Allocator, io: Io, discovered: *Discovered, options: OpenOptions) ErrorNamespace.Error!Repository {
        const owned = gpa.create(RepositoryData) catch |err| {
            discovered.close(io);
            return err;
        };
        owned.* = .{
            .gpa = gpa,
            .git_dir = discovered.git_dir.move(),
            .common_dir = if (discovered.common_dir) |*common| common.move() else null,
            .work_dir = if (discovered.work_dir) |*work| work.move() else null,
            .config_state = undefined,
            .odb = undefined,
            .refs_state = undefined,
        };
        errdefer {
            owned.closeDirectories(io);
            gpa.destroy(owned);
        }

        var repo: Repository = .{ .state = owned };

        // The configuration is read before anything else, because it says
        // which hash the object names are written with.
        // An `includeIf` asks where the `.git` directory and the work tree
        // are and which branch `HEAD` is on, so all three are known before
        // the first file is read.
        var path_buffer: [4096]u8 = undefined;
        const git_dir_path = try fs.realPath(io, repo.gitDirectory(), &path_buffer);
        var work_buffer: [4096]u8 = undefined;
        const windows = builtin.target.os.tag == .windows;
        const start_path: ?[]const u8 = if (options.path) |path| std.mem.trimEnd(u8, path, if (windows) "/\\" else "/") else null;
        const given: ?[]u8 = switch (discovered.git_dir_is) {
            .start => if (start_path) |path| try gpa.dupe(u8, path) else null,
            .in_start => try gpa.print("{s}/.git", .{start_path orelse try fs.realPath(io, repo.workDirectory().?, &work_buffer)}),
            .in_parent => try gpa.print("{s}/.git", .{try fs.realPath(io, repo.workDirectory().?, &work_buffer)}),
            .elsewhere => null,
            .at => |path| try gpa.dupe(u8, path),
        };
        defer if (given) |path| gpa.free(path);
        // git's `PWD` is `/`-separated on Windows too, as its patterns are.
        if (windows) if (given) |path| std.mem.replaceScalar(u8, path, '\\', '/');
        // The format is the repository's own file's to say, read alone, as
        // git's `read_repository_format` reads it: no include, no other
        // file and no `-c` decides which hash a repository's objects are
        // named with, or where its refs are kept. The same holds of
        // `core.bare` and `core.worktree`.
        var layout_arena: std.heap.ArenaAllocator = .init(gpa);
        defer layout_arena.deinit();
        const layout = try repository_format.readLayout(layout_arena.allocator(), io, repo.commonDirectory(), repo.gitDirectory(), repo.isLinkedWorktree(), options.diagnostics);
        const format = layout.format;
        owned.bareness = discovered.bareness orelse try placeWorkTree(io, owned, layout, options);
        const work_tree_path = if (repo.workDirectory()) |work| try fs.realPath(io, work, &work_buffer) else null;
        const branch = try currentBranch(gpa, io, repo.gitDirectory(), repo.commonDirectory(), format);
        defer if (branch) |b| gpa.free(b);
        const sources = withLocal(options.user_config, .{ .dir = .of(repo.commonDirectory()), .sub_path = "config" });
        const config = try repo.readConfig(io, sources, .{ .git_dir = git_dir_path, .git_dir_given = given, .work_tree = work_tree_path, .branch = branch }, format, null);
        repo.data().config_state = try config_owner.create(config);
        errdefer config_owner.destroy(repo.data().config_state);
        repo.data().shared = try sharedOf(repo.configuration());
        repo.data().fsync = try fsyncOf(repo.configuration());
        repo.data().settings = try Settings.of(repo.configuration());
        repo.data().replace_objects = options.replace_objects;
        repo.data().replace_ref_base = try gpa.dupe(u8, options.replace_ref_base);
        errdefer gpa.free(repo.data().replace_ref_base);
        repo.data().submodule_path_config = format.submodule_path_config;
        repo.data().unset_env_vars = try unsetEnvVarsOf(gpa, repo.configuration());
        errdefer freeNames(gpa, repo.data().unset_env_vars);
        if (repo.workDirectory()) |work| repo.data().untracked_ident = try untrackedIdent(gpa, io, work);
        errdefer if (repo.data().untracked_ident) |ident| gpa.free(ident);
        var odb_options = options.odb;
        odb_options.shared = repo.data().shared;
        odb_options.fsync = repo.data().fsync;
        odb_options.pid_file = repo.data().settings.lockfile_pid;
        odb_options.create_object = repo.data().settings.create_object;
        odb_options.use_commit_graph = repo.data().settings.use_commit_graph;
        odb_options.max_tree_depth = repo.data().settings.max_tree_depth;
        odb_options.packing = try packingOf(repo.configuration());
        repo.data().odb = try odb_mod.Odb.open(gpa, io, repo.commonDirectory(), format.kind, odb_options);
        errdefer repo.data().odb.deinit(io);
        repo.data().shallow_seen = try shallow.seen(io, repo.commonDirectory());
        repo.data().odb.shallow = try shallow.read(gpa, io, repo.commonDirectory(), format.kind);
        const store = try gpa.create(refs_mod.Store);
        errdefer gpa.destroy(store);
        var stack_options: reftable_stack.Options = if (format.ref_storage == .reftable) try reftableOptions(repo.configuration()) else .{};
        stack_options.shared = repo.data().shared;
        store.* = try refs_mod.Store.init(gpa, format.kind, repo.gitDirectory(), repo.commonDirectory(), .{
            .format = format.ref_storage,
            .reftable = stack_options,
            .shared = repo.data().shared,
            .fsync = repo.data().fsync,
            .locks = try refLocks(repo.configuration()),
            .precompose_unicode = repo.data().settings.precompose_unicode,
            .prefer_symlink_refs = repo.data().settings.prefer_symlink_refs,
            .objects = repo.refObjects(),
        });
        repo.data().refs_state = store;
        repo.data().odb.replacements = .{
            .lister = &repo.data().replacement_lister,
            .enabled = options.replace_objects and repo.data().settings.use_replace_refs,
        };
        return repo;
    }

    /// Read `sources`, with this worktree's `config.worktree` after the
    /// local file when the repository's `format` turns
    /// `extensions.worktreeConfig` on and none otherwise: the file has no
    /// say in the format. `worktree_contents`, when given, is read as that
    /// file's bytes: a write about to land there.
    fn readConfig(repo: *Repository, io: Io, sources: config_mod.Sources, context: config_mod.Context, format: RepositoryFormat, worktree_contents: ?[]const u8) ErrorNamespace.Error!config_mod.Config {
        var read = sources;
        read.worktree = if (format.worktree_config)
            .{ .dir = .of(repo.gitDirectory()), .sub_path = "config.worktree", .contents = worktree_contents }
        else
            null;
        return config_mod.Config.open(repo.data().gpa, io, read, context);
    }

    /// Read the configuration again if a file it came from has changed since
    /// it was read, or `HEAD` is on another branch than it was, which an
    /// `includeIf "onbranch:"` depends on, and say whether it read it.
    ///
    /// A daemon holding a repository for days calls this where it wants
    /// another process's `git config` to count — before an operation, say —
    /// and it costs a read of each file the configuration came from,
    /// includes among them, and of `HEAD`, and a parse only when one
    /// differs. Edits made through `editConfig` stay, read after the files
    /// as `-c` values are. A configuration that no longer passes `open`'s
    /// checks is that check's error, and the one held before is kept. A
    /// changed hash or ref backend requires reopening
    /// (`ObjectFormatChanged`, `RefStorageChanged`). `options.diagnostics`,
    /// when given, names the refusal and is cleared on every call.
    pub fn refreshConfig(repo: *Repository, io: Io, options: RefreshConfigOptions) Self.Error!bool {
        const diagnostic = options.diagnostics;
        diagnostic_mod.reset(diagnostic);
        // `onbranch:` makes the branch `HEAD` is on part of what was read.
        const short = try branchOf(repo.data().gpa, io, repo.refStore());
        defer if (short) |b| repo.data().gpa.free(b);
        const same_branch = if (repo.configuration().context.branch) |was|
            short != null and std.mem.eql(u8, was, short.?)
        else
            short == null;
        if (same_branch and !try repo.configuration().isStale(io)) return false;
        var context = repo.configuration().context;
        context.branch = short;
        const format = try repository_format.read(repo.data().gpa, io, repo.commonDirectory(), diagnostic);
        var fresh = try repo.readConfig(io, repo.configuration().sources, context, format, null);
        errdefer fresh.deinit();
        try repo.publishConfig(fresh, format, diagnostic);
        return true;
    }

    /// The branch `HEAD` is on, without `refs/heads/` and the caller's, or
    /// `null` when it is detached: read through a ref store over the
    /// directories in `format`, before the repository has its own. An
    /// unborn branch counts, as it does for git's `onbranch:`.
    fn currentBranch(gpa: Allocator, io: Io, git_dir: Io.Dir, common_dir: Io.Dir, format: RepositoryFormat) ErrorNamespace.Error!?[]u8 {
        var store = try refs_mod.Store.init(gpa, format.kind, git_dir, common_dir, .{ .format = format.ref_storage });
        defer store.deinit();
        return branchOf(gpa, io, &store);
    }

    /// The branch `HEAD` names in `store`, for `onbranch:`: a `HEAD` that
    /// cannot be read names none, as git's `include_by_branch` finds none,
    /// and the repository still opens.
    fn branchOf(gpa: Allocator, io: Io, store: *const refs_mod.Store) ErrorNamespace.Error!?[]u8 {
        return store.currentBranch(gpa, io) catch |err| switch (err) {
            error.MalformedRef, error.SymbolicRefLoop, error.InvalidRefName => null,
            else => |e| e,
        };
    }

    /// git's pack-objects and object-writer settings: `pack.window` and
    /// `pack.depth` (below 0 is 0; a depth past 4095 is 4095),
    /// `pack.windowMemory` (0 is no bound), `pack.compression` and
    /// `core.looseCompression`, each falling back to `core.compression`
    /// (-1 is zlib's default; anything else outside 0 to 9 refused, as git
    /// dies), `pack.indexVersion` (past 2 refused), `core.multiPackIndex` and
    /// `core.bigFileThreshold` (`odb_policy.bigFileThreshold`).
    fn packingOf(config: *const config_mod.Config) ErrorNamespace.Error!odb_policy.Packing {
        var packing: odb_policy.Packing = .{};
        if (config.has("pack.window")) packing.window = std.math.cast(u32, @max(try config.getInt(c_int, "pack.window", 10), 0)) orelse std.math.maxInt(u32);
        if (config.has("pack.depth")) packing.depth = @intCast(std.math.clamp(try config.getInt(c_int, "pack.depth", 50), 0, 4095));
        if (config.has("pack.windowmemory")) {
            const bytes = try config.getInt(c_ulong, "pack.windowmemory", 0);
            packing.window_bytes = .fromRaw(if (bytes <= 0) std.math.maxInt(usize) else std.math.cast(usize, bytes) orelse std.math.maxInt(usize));
        }
        const core_level: ?i64 = if (config.has("core.compression")) try config.getInt(c_int, "core.compression", -1) else null;
        if (config.has("pack.compression") or core_level != null) {
            const level = if (config.has("pack.compression")) try config.getInt(c_int, "pack.compression", -1) else core_level.?;
            packing.compression = pack_mod.Compression.fromLevel(level) orelse return error.MalformedValue;
        }
        if (config.has("core.loosecompression") or core_level != null) {
            const level = if (config.has("core.loosecompression")) try config.getInt(c_int, "core.loosecompression", -1) else core_level.?;
            packing.loose_compression = pack_mod.Compression.fromLevel(level) orelse return error.MalformedValue;
        }
        if (config.has("pack.indexversion")) {
            const version = try config.getInt(c_int, "pack.indexversion", 2);
            if (version < 0 or version > 2) return error.MalformedValue;
            packing.index_version = @intCast(@max(version, 1));
        }
        packing.multi_pack_index = try config.getBool("core.multipackindex", true);
        packing.big_file_bytes = try odb_policy.bigFileThreshold(config);
        return packing;
    }

    /// `core.fsync`, `core.fsyncMethod` and `core.fsyncObjectFiles`, read as
    /// git reads them: `core.fsync` over git's default, and when it is
    /// unset, git's default with the references and the index besides
    /// (`fs.Fsync.default`). `core.fsyncObjectFiles`, on by default on
    /// Windows alone, syncs loose objects whatever `core.fsync` says
    /// (`fs.Fsync.object_files`): one by one, flushed to the hardware under
    /// `fsync` and `batch` and written out under `writeout-only`, and batched
    /// only where `core.fsync` names them, as git's `close_loose_object`
    /// syncs them. A value git ignores is ignored.
    fn fsyncOf(config: *const config_mod.Config) ErrorNamespace.Error!fs.Fsync {
        var fsync: fs.Fsync = .default;
        if (config.find("core.fsync")) |entry| {
            const value = entry.value orelse return error.MalformedValue;
            fsync.components = fs.Fsync.parseComponents(value);
        }
        if (config.find("core.fsyncmethod")) |entry| {
            const value = entry.value orelse return error.MalformedValue;
            if (fs.Fsync.parseMethod(value)) |method| fsync.method = method;
        }
        fsync.object_files = try config.getBool("core.fsyncobjectfiles", fsync.object_files);
        return fsync;
    }

    /// How the index lock is taken and synced: `core.sharedRepository`'s
    /// permissions and `core.fsync`'s `index`.
    pub fn indexLock(repo: *const Repository) fs.LockFile.Options {
        return .{ .shared = repo.data().shared, .sync = repo.data().fsync.sync(.index), .write_pid = repo.data().settings.lockfile_pid };
    }

    /// `base` with git for Windows' `core.unsetenvvars` taken out of every
    /// program's environment (`PERL5LIB` unless set), as git's
    /// `mingw_spawnve_fd` takes them. Elsewhere `base` as it is.
    pub fn programs(repo: *const Repository, base: program.Programs) program.Programs {
        var with = base;
        with.unset = repo.data().unset_env_vars;
        return with;
    }

    /// How a configuration file of this repository is locked.
    pub fn configLock(repo: *const Repository) config_write.LockOptions {
        return .{ .shared = repo.data().shared, .pid_file = repo.data().settings.lockfile_pid, .on_contention = repo.data().settings.config_lock };
    }

    /// `core.lockfilePid`: whether a lock taken for this repository names
    /// its holder in a `~pid.lock` beside it.
    pub fn lockfilePid(repo: *const Repository) bool {
        return repo.data().settings.lockfile_pid;
    }

    /// How `index` is written, as git's `do_write_index` reads its settings:
    /// `index.version` for an index first written now (`feature.manyFiles`
    /// makes it 4; a value outside 2 to 4 is git's default, 3), the all-zero
    /// trailer of `index.skipHash` (on under `feature.manyFiles`), `EOIE` and
    /// `IEOT` as `index.recordEndOfIndexEntries` and
    /// `index.recordOffsetTable` say, each else on when `index.threads` asks
    /// for other than one thread; the table only with `index.threads`, in
    /// as many blocks as threads, or for `true` one per ten thousand entries
    /// up to one fewer than the processors.
    pub fn indexWriteOptions(repo: *const Repository, index: *const index_mod.Index) Self.Error!index_mod.WriteOptions {
        const config = repo.configuration();
        const many_files = try config.getBool("feature.manyfiles", false);
        const new_version: u32 = if (config.find("index.version")) |entry| blk: {
            const value = try config_mod.parseInteger(c_int, entry.value orelse return error.NotAnInteger);
            break :blk if (value >= 2 and value <= 4) @intCast(value) else 3;
        } else if (many_files) 4 else 3;
        // git's `repo_config_get_index_threads`: `true` is 0, as many as
        // the index wants; `false` is 1.
        const threads: ?u32 = if (config.find("index.threads")) |entry| switch (try config_mod.parseBoolOrInt(entry.value)) {
            .boolean => |on| if (on) 0 else 1,
            .integer => |n| std.math.cast(u32, n) orelse return error.NotAnInteger,
        } else null;
        const threaded = if (threads) |n| n != 1 else false;
        const end_of_index_entries = try config.getBool("index.recordendofindexentries", threaded);
        const blocks: u32 = blk: {
            const n = threads orelse break :blk 0;
            if (n == 1 or !try config.getBool("index.recordoffsettable", threaded)) break :blk 0;
            const entries: u32 = @intCast(index.entries.items.len);
            if (n != 0) break :blk @min(n, entries);
            const cpus: u32 = @intCast(std.Thread.getCpuCount() catch 1);
            break :blk @min(entries / 10_000, cpus -| 1);
        };
        return .{
            .new_version = new_version,
            .skip_hash = try config.getBool("index.skiphash", many_files),
            .end_of_index_entries = end_of_index_entries,
            .entry_offset_blocks = blocks,
        };
    }

    /// git's `tweak_split_index`: `core.splitIndex` makes the index split or
    /// whole, and unset leaves it as it is.
    fn tweakSplitIndex(repo: *const Repository, index: *index_mod.Index) void {
        const on = repo.data().settings.split_index orelse return;
        if (on) index.useSplit() else index.dropSplit();
    }

    /// git's split index on a write: one split, by `core.splitIndex` or
    /// already, with no shared index yet, or one where more entries
    /// than `splitIndex.maxPercentChange` allows (20 percent unless set; 0
    /// always, 100 never) are not in it, has a new shared index written
    /// first, and the old ones `splitIndex.sharedIndexExpire` (two weeks)
    /// has passed are to go. Returns those, for once the main file is in
    /// place, or null where no new one was due.
    fn writeSharedIfDue(repo: *Repository, io: Io, index: *index_mod.Index, options: index_mod.WriteOptions) WriteIndexError!?index_mod.Index.ExpiredShared {
        // An index put in the place of the one read has not been asked.
        repo.tweakSplitIndex(index);
        const split = index.split orelse return null;
        const config = repo.configuration();
        const max_percent: i64 = blk: {
            const value = try config.getInt(c_int, "splitindex.maxpercentchange", -1);
            break :blk if (value >= 0 and value <= 100) value else 20;
        };
        const entries: i64 = @intCast(index.entries.items.len);
        const not_shared: i64 = @intCast(index.notShared());
        const too_many = switch (max_percent) {
            0 => true,
            100 => false,
            else => entries * max_percent < not_shared * 100,
        };
        if (split.base != null and !too_many) return null;
        const written_at = try index.writeShared(io, repo.gitDirectory(), .{ .lock = repo.indexLock(), .format = options });
        const text = config.get("splitindex.sharedindexexpire") orelse "2.weeks.ago";
        const expire = date_mod.parseExpiry(text, .{ .now = written_at }) orelse return error.MalformedValue;
        return try index.expiredShared(io, repo.gitDirectory(), expire);
    }

    /// Which writes are synced, and how.
    pub fn fsyncPolicy(repo: *const Repository) fs.Fsync {
        return repo.data().fsync;
    }

    /// `core.sharedRepository`, as git reads it.
    fn sharedOf(config: *const config_mod.Config) ErrorNamespace.Error!fs.Shared {
        const entry = config.find("core.sharedrepository") orelse return .umask;
        const value = entry.value orelse return .group;
        return fs.Shared.parse(value) catch error.InvalidSharedMode;
    }

    /// The `reftable.*` settings, for the stack's writes and compactions.
    fn reftableOptions(config: *const config_mod.Config) ErrorNamespace.Error!reftable_stack.Options {
        var options: reftable_stack.Options = .{};
        const block_size = try config.getInt(c_ulong, "reftable.blocksize", options.write.block_size);
        if (block_size > 0 and block_size < (1 << 24)) options.write.block_size = @intCast(block_size);
        const restart = try config.getInt(c_ulong, "reftable.restartinterval", options.write.restart_interval);
        if (restart > 0 and restart <= std.math.maxInt(u16)) options.write.restart_interval = @intCast(restart);
        options.write.index_objects = try config.getBool("reftable.indexobjects", true);
        const factor = try config.getInt(c_ulong, "reftable.geometricfactor", options.geometric_factor);
        if (factor > 0 and factor <= std.math.maxInt(u8)) options.geometric_factor = @intCast(factor);
        options.lock = try lockTimeout(config, "reftable.locktimeout", 100);
        options.pid_file = try config.getBool("core.lockfilepid", false);
        return options;
    }

    /// How the refs' locks wait and name their holders, as `config` says.
    fn refLocks(config: *const config_mod.Config) ErrorNamespace.Error!refs_mod.Locks {
        return .{
            .packed_refs = try lockTimeout(config, "core.packedrefstimeout", 1000),
            .loose = try lockTimeout(config, "core.filesreflocktimeout", 100),
            .pid_file = try config.getBool("core.lockfilepid", false),
        };
    }

    /// A lock timeout in milliseconds, as git reads one: zero means try
    /// once, a negative number means wait for ever, which here is as long
    /// as a wait can be written down.
    fn lockTimeout(config: *const config_mod.Config, key: []const u8, default: c_int) ErrorNamespace.Error!fs.OnContention {
        const timeout = try config.getInt(c_int, key, default);
        if (timeout == 0) return .fail;
        if (timeout < 0) return .{ .wait = .max };
        return .{ .wait = aegis.units.Duration(.millisecond, c_int).fromRaw(timeout).toIoDuration() };
    }

    fn refuseSetting(diagnostic: ?*Diagnostic, text: []const u8) Allocator.Error!void {
        try diagnostic_mod.refuse(diagnostic, text);
    }

    /// Create a repository at `dir`.
    ///
    /// Writes `HEAD`, `config`, `objects/`, `refs/heads`, `refs/tags` and
    /// `info/`, which is what a repository needs to be one. A failure or a
    /// cancel takes the `.git` it made away again. In a bare one, where
    /// `dir` is the caller's, what was written stays: until `objects/`, which
    /// comes last, is there it is no repository and the same call finishes
    /// it, and from then on it is one, which `open` opens.
    ///
    /// What it made is not durable when it returns, in either ref format: a
    /// power cut may leave none of it or a part, as with git's `init`. A
    /// caller that must keep it syncs its files and directories, and `dir`.
    pub fn create(gpa: Allocator, io: Io, dir: Io.Dir, options: CreateOptions) Self.Error!Repository {
        if (options.default_branch) |name| try checkInitialBranch(gpa, name);
        if (options.bare) {
            if (try discover_directory.isGitDirectory(io, dir)) return error.RepositoryExists;
        } else dir.createDir(io, ".git", .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => return error.RepositoryExists,
            else => |e| return e,
        };
        errdefer if (!options.bare) fs.removeLeftoverTree(io, dir, ".git");
        var discovered: Discovered = .{ .git_dir = try layOut(gpa, io, dir, options), .common_dir = null, .work_dir = null };
        if (!options.bare) discovered.work_dir = fs.OwnedDir.init(dir.openDir(io, ".", .{ .iterate = true }) catch |err| {
            discovered.close(io);
            return err;
        });
        var repo = try finish(gpa, io, &discovered, .{ .discover = false, .odb = options.odb });
        errdefer repo.deinit(io);
        // A pack is durable, name and all, only where `objects/pack` is.
        if (repo.data().fsync.sync(.pack) != .none) try fs.syncDirectory(io, repo.gitDirectory(), "objects");
        return repo;
    }

    /// `create`'s git directory, which is there, written, and its handle.
    fn layOut(gpa: Allocator, io: Io, dir: Io.Dir, options: CreateOptions) ErrorNamespace.Error!fs.OwnedDir {
        // git's `repository_format_configure` reads the levels above the
        // repository; `repo_default_branch_name` reads the template's too.
        var user = try config_mod.Config.open(gpa, io, withLocal(options.user_config, null), .{});
        defer user.deinit();

        const git_path = if (options.bare) "." else ".git";
        // git for Windows' `mingw_mkdir` hides it, as `core.hideDotFiles`
        // says.
        if (!options.bare) fs.hideIfAsked(io, dir, ".git", try hideDotFilesOf(&user));
        var owned = fs.OwnedDir.init(try dir.openDir(io, git_path, .{ .iterate = true }));
        errdefer owned.deinit(io);
        const git_dir = owned.borrow().*;

        // git copies the templates first, and reads the configuration they
        // leave before it writes its own
        var shared: fs.Shared = options.shared orelse .umask;
        var logs_set = false;
        if (options.template) |lent| {
            const template = lent.get();
            if (try templateUsable(gpa, io, template)) {
                // Walked through a handle of its own: where a lent handle
                // stands in its directory is the lender's, and clones
                // beside each other copy the same template.
                var from = try template.openDir(io, ".", .{ .iterate = true });
                defer from.close(io);
                try copyTemplate(gpa, io, from, git_dir, shared);
            }
            if (try fs.readFileAlloc(gpa, io, git_dir, "config", config_mod.max_file_bytes)) |text| {
                defer gpa.free(text);
                var template_config = try config_mod.Config.parseText(gpa, text, .local);
                defer template_config.deinit();
                if (options.shared == null) shared = template_config.sharedPermissions();
                // a template's own choice stands
                logs_set = template_config.has("core.logallrefupdates");
            }
        }
        try fs.adjustShared(io, git_dir, ".", shared);

        const object_format = options.object_format orelse initObjectFormat(&user);
        const ref_format = options.ref_format orelse try initRefFormat(&user);
        const choices = try initChoices(gpa, io, git_dir, options);
        const branch = choices.branch;
        defer gpa.free(branch);

        try git_dir.createDirPath(io, "info");

        // The refs as the format lays them down, then `HEAD` on the unborn
        // branch, written as the first ref and logged nowhere, as git's
        // `init` writes it.
        try refs_mod.create(io, git_dir, ref_format, .{ .shared = shared });
        {
            const target = try std.mem.concat(gpa, u8, &.{ "refs/heads/", branch });
            defer gpa.free(target);
            var store = try refs_mod.Store.init(gpa, object_format, owned.borrow().*, owned.borrow().*, .{
                .format = ref_format,
                .reftable = .{ .shared = shared },
                .shared = shared,
            });
            defer store.deinit();
            // Making a repository takes no hooks, and tells none.
            var tx = store.begin(gpa, null);
            defer tx.deinit(io);
            try tx.update("HEAD", .{ .symbolic = target }, .any);
            try tx.commit(io, null);
        }

        try initConfig(gpa, io, git_dir, options, .{ .object_format = object_format, .ref_format = ref_format, .submodule_path_config = choices.submodule_path_config }, shared, logs_set);

        // Last, as git makes them: with `objects` there it is a repository.
        try fs.makeDirs(io, git_dir, "objects/pack", shared);
        try fs.makeDirs(io, git_dir, "objects/info", shared);

        return owned.move();
    }

    /// `init.defaultObjectFormat`, the last one deciding, an unknown name
    /// SHA-1 (git warns), as git's `read_default_format_config` reads it.
    fn initObjectFormat(config: *const config_mod.Config) hash.Kind {
        const name = config.get("init.defaultobjectformat") orelse return .sha1;
        return hash.Kind.parse(name) catch .sha1;
    }

    /// `init.defaultRefFormat`, and `feature.experimental` for a reftable
    /// while no known format is named yet, in the configuration's order, as
    /// git's `read_default_format_config` reads them; files when none.
    fn initRefFormat(config: *const config_mod.Config) config_mod.ValueError!refs_mod.Format {
        var chosen: ?refs_mod.Format = null;
        var it = config.iterate(&.{ "init.defaultrefformat", "feature.experimental" });
        while (it.next()) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.name, "defaultrefformat")) {
                chosen = refs_mod.Format.parse(entry.value orelse "");
            } else if (chosen == null) {
                // git_config_bool: a value it cannot read dies.
                const on = if (entry.value) |v| try config_mod.parseBool(v) else true;
                if (on) chosen = .reftable;
            }
        }
        return chosen orelse .files;
    }

    /// What git's `init` reads once the template is in place, from the
    /// configuration with the template's own: the initial branch --
    /// `CreateOptions.default_branch`, else `init.defaultBranch`, else
    /// `master`, a name no branch can have refused as git's "invalid branch
    /// name" -- and `init.defaultSubmodulePathConfig`. The branch is the
    /// caller's.
    fn initChoices(gpa: Allocator, io: Io, git_dir: Io.Dir, options: CreateOptions) ErrorNamespace.Error!struct { branch: []u8, submodule_path_config: bool } {
        var config = try config_mod.Config.open(gpa, io, withLocal(options.user_config, .{ .dir = .of(git_dir), .sub_path = "config" }), .{});
        defer config.deinit();
        const submodule_path_config = try config.getBool("init.defaultsubmodulepathconfig", false);
        const name = if (options.default_branch) |given| try gpa.dupe(u8, given) else blk: {
            const entry = config.find("init.defaultbranch") orelse break :blk try gpa.dupe(u8, "master");
            break :blk try gpa.dupe(u8, entry.value orelse return error.MalformedValue);
        };
        errdefer gpa.free(name);
        try checkInitialBranch(gpa, name);
        return .{ .branch = name, .submodule_path_config = submodule_path_config };
    }

    /// Whether a new repository's `HEAD` can be on `name`.
    fn checkInitialBranch(gpa: Allocator, name: []const u8) (Allocator.Error || error{InvalidBranchName})!void {
        const ref = try std.mem.concat(gpa, u8, &.{ "refs/heads/", name });
        defer gpa.free(ref);
        if (!names_ref.checkFormat(ref, .{})) return error.InvalidBranchName;
    }

    /// The configuration of a new repository: the values git's `init` sets
    /// one by one, as `git config` would, in its order, in the template's
    /// file when there is one and a new one when not.
    fn initConfig(gpa: Allocator, io: Io, git_dir: Io.Dir, options: CreateOptions, format: struct { object_format: hash.Kind, ref_format: refs_mod.Format, submodule_path_config: bool }, shared: fs.Shared, logs_set: bool) ErrorNamespace.Error!void {
        var edits: std.ArrayList(ConfigEdit) = .empty;
        defer edits.deinit(gpa);
        // The extensions before the version, as git's
        // `initialize_repository_version` sets them.
        if (format.object_format != .sha1) try edits.append(gpa, .{ .set = .{ .name = "extensions.objectformat", .value = format.object_format.name() } });
        if (format.ref_format != .files) try edits.append(gpa, .{ .set = .{ .name = "extensions.refstorage", .value = format.ref_format.name() } });
        if (format.submodule_path_config) try edits.append(gpa, .{ .set = .{ .name = "extensions.submodulepathconfig", .value = "true" } });
        const version = if (format.object_format == .sha1 and format.ref_format == .files and !format.submodule_path_config) "0" else "1";
        try edits.append(gpa, .{ .set = .{ .name = "core.repositoryformatversion", .value = version } });
        try edits.append(gpa, .{ .set = .{ .name = "core.filemode", .value = if (options.file_mode) "true" else "false" } });
        try edits.append(gpa, .{ .set = .{ .name = "core.bare", .value = if (options.bare) "true" else "false" } });
        if (!options.bare and !logs_set) try edits.append(gpa, .{ .set = .{ .name = "core.logallrefupdates", .value = "true" } });
        if (!options.symlinks) try edits.append(gpa, .{ .set = .{ .name = "core.symlinks", .value = "false" } });
        if (options.ignore_case) try edits.append(gpa, .{ .set = .{ .name = "core.ignorecase", .value = "true" } });
        if (options.precompose_unicode) |p| try edits.append(gpa, .{ .set = .{ .name = "core.precomposeunicode", .value = if (p) "true" else "false" } });
        var shared_buf: [8]u8 = undefined;
        if (sharedSetting(shared, &shared_buf)) |value| {
            try edits.append(gpa, .{ .set = .{ .name = "core.sharedrepository", .value = value } });
            try edits.append(gpa, .{ .set = .{ .name = "receive.denyNonFastforwards", .value = "true" } });
        }
        _ = config_write.editFile(gpa, io, git_dir, "config", .local, .{ .shared = shared }, edits.items) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidKey, error.NoWritableSource, error.InvalidSectionName => aegis.assert.never("every key is one of git's own, the one file read is the one written, and no section is renamed or copied"),
            else => |e| return e,
        };
    }

    /// How `git init` writes a shared mode: `1` and `2` for the old names,
    /// `0` and the octal digits for a mode.
    fn sharedSetting(shared: fs.Shared, buf: *[8]u8) ?[]const u8 {
        return switch (shared) {
            .umask => null,
            .group => "1",
            .everybody => "2",
            .mode => |m| blk: {
                // A u16 is at most six octal digits after the zero.
                buf[0] = '0';
                break :blk buf[0 .. 1 + std.fmt.printInt(buf[1..], m, 8, .lower, .{})];
            },
        };
    }

    /// Whether a template's own `config`, when it has one, is of a format
    /// git copies from: a `core.repositoryformatversion` of 0 or 1, or
    /// none. A template that is not is neither copied nor read: its
    /// configuration is not the new repository's.
    pub fn templateUsable(gpa: Allocator, io: Io, template: Io.Dir) ErrorNamespace.Error!bool {
        const text = (try fs.readFileAlloc(gpa, io, template, "config", config_mod.max_file_bytes)) orelse return true;
        defer gpa.free(text);
        var config = config_mod.Config.parseText(gpa, text, .local) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        defer config.deinit();
        if (!config.has("core.repositoryformatversion")) return true;
        const version = config.getInt(c_int, "core.repositoryformatversion", 0) catch return false;
        return version == 0 or version == 1;
    }

    /// git's `copy_templates_1`: every entry of `from` but a dotfile, into
    /// `to`, a directory merged, anything already there kept, a symbolic
    /// link copied as one and a file with its executable bit.
    fn copyTemplate(gpa: Allocator, io: Io, from: Io.Dir, to: Io.Dir, shared: fs.Shared) ErrorNamespace.Error!void {
        var it: fs.Names = .init(from, false);
        while (try it.next(io)) |entry| {
            if (entry.name.len == 0 or entry.name[0] == '.') continue;
            const exists = if (fs.statAt(io, to, entry.name)) |there| there != null else |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => false,
            };
            switch (entry.kind) {
                .directory => {
                    if (!exists) {
                        try to.createDir(io, entry.name, .default_dir);
                        try fs.adjustShared(io, to, entry.name, shared);
                    }
                    var sub_from = try from.openDir(io, entry.name, .{ .iterate = true });
                    defer sub_from.close(io);
                    var sub_to = try to.openDir(io, entry.name, .{ .iterate = true });
                    defer sub_to.close(io);
                    try copyTemplate(gpa, io, sub_from, sub_to, shared);
                },
                .sym_link => {
                    if (exists) continue;
                    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
                    const target = input.link(io, from, entry.name, &buf) catch |err| switch (err) {
                        error.Canceled => return error.Canceled,
                        else => continue,
                    };
                    disk_names.symLink(io, to, target, entry.name) catch |err| switch (err) {
                        error.Canceled => return error.Canceled,
                        else => continue,
                    };
                },
                .file => {
                    if (exists) continue;
                    const stat = try from.statFile(io, entry.name, .{});
                    const executable = fs.isExecutable(stat.permissions);
                    const bytes = try input.file(io, from, entry.name, gpa, .template_file);
                    defer gpa.free(bytes);
                    const file = try to.createFile(io, entry.name, .{ .exclusive = true, .permissions = fs.permissionsFor(executable) });
                    defer file.close(io);
                    try file.writeStreamingAll(io, bytes);
                    try fs.adjustShared(io, to, entry.name, shared);
                },
                else => {},
            }
        }
    }

    /// Close everything the repository holds.
    pub fn deinit(repo: *Repository, io: Io) void {
        if (repo.data().lfsconfig_cache.teardown().*) |c| if (c.text) |t| repo.data().gpa.free(t);
        repo.data().commits.deinit(repo.data().gpa);
        repo.refStore().deinit();
        repo.data().gpa.destroy(repo.refStore());
        repo.data().odb.deinit(io);
        config_owner.destroy(repo.data().config_state);
        repo.data().closeDirectories(io);
        const gpa = repo.data().gpa;
        if (repo.data().untracked_ident) |ident| gpa.free(ident);
        freeNames(gpa, repo.data().unset_env_vars);
        gpa.free(repo.data().replace_ref_base);
        gpa.destroy(repo.data());
        repo.* = undefined;
    }

    /// The hash chosen when the repository was opened. A change requires reopening.
    pub fn objectFormat(repo: *const Repository) hash.Kind {
        return repo.refStore().objectFormat();
    }

    /// Where the replace refs are: `OpenOptions.replace_ref_base`.
    pub fn replaceRefBase(repo: *const Repository) []const u8 {
        return repo.data().replace_ref_base;
    }

    /// The object database's `Odb.Replacements.Lister`: git's
    /// `prepare_replace_object`, every ref under the replace ref base
    /// registered as replacing the object its last name component names
    /// (`register_replace_ref`). A ref that names no object is passed over,
    /// where git warns of it; a broken one, or a symbolic one that leads
    /// nowhere, replaces with no object, so a read of what it replaces finds
    /// nothing, as git's does.
    fn listReplacements(lister: *odb_mod.Odb.Replacements.Lister, io: Io, gpa: Allocator, map: *Oid.Map(Oid)) odb_mod.Odb.Replacements.ListError!void {
        const d: *RepositoryData = @alignCast(@fieldParentPtr("replacement_lister", lister)); // this function is installed only on a RepositoryData's replacement_lister
        const repo: Repository = .{ .state = d };
        const store = repo.refStore();
        const kind = repo.objectFormat();
        var listing = store.list(gpa, io, d.replace_ref_base) catch |err| return unreadable(err);
        defer listing.deinit();
        for (listing.entries) |entry| {
            const original = replacedBy(kind, entry.name[d.replace_ref_base.len..]) orelse continue;
            const replacement = switch (entry.target) {
                .direct => |oid| oid,
                .symbolic => blk: {
                    const resolved = (store.resolve(gpa, io, entry.name) catch |err| return unreadable(err)) orelse break :blk Oid.zero(kind);
                    gpa.free(resolved.name);
                    break :blk resolved.oid;
                },
            };
            try registerReplacement(gpa, map, original, replacement);
        }
        for (listing.broken) |broken| if (broken.why == .bad_content) {
            if (!std.mem.startsWith(u8, broken.name, d.replace_ref_base)) continue;
            const original = replacedBy(kind, broken.name[d.replace_ref_base.len..]) orelse continue;
            try registerReplacement(gpa, map, original, Oid.zero(kind));
        };
    }

    fn unreadable(err: refs_mod.ReadError) odb_mod.Odb.Replacements.ListError {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled => error.Canceled,
            else => error.ReplaceRefsUnreadable,
        };
    }

    /// The object a replace ref names, from its name past the base: the hex
    /// at the start of its last component, as git's `get_oid_hex_algop`
    /// reads it.
    fn replacedBy(kind: hash.Kind, name: []const u8) ?Oid {
        const last = name[if (std.mem.findScalarLast(u8, name, '/')) |slash| slash + 1 else 0..];
        if (last.len < kind.hexLen()) return null;
        return Oid.parse(kind, last[0..kind.hexLen()]) catch null;
    }

    fn registerReplacement(gpa: Allocator, map: *Oid.Map(Oid), original: Oid, replacement: Oid) odb_mod.Odb.Replacements.ListError!void {
        const slot = try map.getOrPut(gpa, original);
        if (slot.found_existing) return error.DuplicateReplaceRef;
        slot.value_ptr.* = replacement;
    }

    /// The repository owns this store; callers borrow it for ref operations.
    /// Its backend and cache cannot be assigned separately.
    pub fn refStore(repo: *const Repository) *refs_mod.Store {
        return repo.data().refs_state;
    }

    /// The last published configuration, borrowed until an edit, a write,
    /// a refresh or the repository's close. Change it through the
    /// repository (`writeConfig`, `editConfig`) to keep its stores and
    /// configuration policy in agreement.
    pub fn configuration(repo: *const Repository) *const config_mod.Config {
        return config_owner.get(repo.data().config_state);
    }

    /// One change `writeConfig` makes to a configuration file.
    pub const ConfigEdit = config_write.Edit;

    /// Which of the repository's own configuration files `writeConfig`
    /// writes.
    pub const ConfigFile = enum {
        /// `config` in the common directory, which every worktree shares.
        local,
        /// This worktree's own `config.worktree`; with
        /// `extensions.worktreeConfig` off, the shared file, as git's
        /// `repo_config_set_worktree_gently` falls back.
        worktree,
    };

    /// Errors from writing a configuration file.
    pub const WriteConfigError = ErrorNamespace.Error || config_write.Error;

    /// Errors from `prepareConfig`: `ConfigChanged` where the file is no
    /// longer what `configuration()` was read from.
    pub const PrepareConfigError = WriteConfigError || config_write.SeenError;

    /// What a configuration write did beside setting values.
    pub const WriteOutcome = config_write.Outcome;

    /// Persist `edits` to one of this repository's configuration files, as
    /// git's `repo_config_set_multivar_in_file_gently` does, and publish
    /// what the files then say.
    ///
    /// The file is read again under its lock and only `edits` are applied
    /// to it, so what another process wrote since this repository read it
    /// stays. Before the file is replaced the configuration it would leave
    /// is read whole and checked as `refreshConfig` checks it: a change of
    /// hash or ref backend (`ObjectFormatChanged`, `RefStorageChanged`), or
    /// a setting `open` would refuse, writes nothing. Then the file keeps
    /// its mode, is put in place, and that configuration is published,
    /// memory-only edits replayed over it. `options.diagnostics`, when given,
    /// names a refusal and is cleared on every call.
    ///
    /// The edits must hold whatever the file says by then. Those worked out
    /// from what it said are `prepareConfig`'s.
    pub fn writeConfig(repo: *Repository, io: Io, file: ConfigFile, edits: []const ConfigEdit, options: WriteConfigOptions) WriteConfigError!WriteOutcome {
        var write = repo.stageConfig(io, file, edits, .blind, options) catch |err| switch (err) {
            error.ConfigChanged => aegis.assert.never("nothing was expected of the file"),
            else => |e| return e,
        };
        defer write.deinit(io);
        return write.commit(io);
    }

    /// `writeConfig` for edits worked out from what `configuration()` says,
    /// up to the point where nothing is left that could refuse them: the
    /// file's lock held, the edits applied to the file as it is under it, and
    /// the configuration it would leave checked. `PendingConfig.commit` puts
    /// it in place, once what goes with it is ready.
    ///
    /// `error.ConfigChanged` where the file no longer holds what
    /// `configuration()` was read from: another process wrote it since, and
    /// what the edits rest on, a section it had, a value, how many there
    /// were, may not be so any more. Nothing is written; `refreshConfig`,
    /// and work the edits out again.
    pub fn prepareConfig(repo: *Repository, io: Io, file: ConfigFile, edits: []const ConfigEdit, options: WriteConfigOptions) PrepareConfigError!PendingConfig {
        return repo.stageConfig(io, file, edits, .seen, options);
    }

    /// What `prepareConfig` made ready: one configuration file's lock and new
    /// text, and the configuration that is published with it.
    pub const PendingConfig = struct {
        pub const Error = WriteConfigError;

        /// The repository it is of, which outlives it.
        repo: *Repository,
        write: config_write.Pending,
        /// The configuration with the edits, this write's until it is
        /// published.
        fresh: config_mod.Config,
        policy: ConfigPolicy,
        published: bool = false,

        /// Put the file in place and publish the configuration, once.
        pub fn commit(p: *PendingConfig, io: Io) WriteConfigError!WriteOutcome {
            aegis.assert.invariant(!p.published, "a configuration write is committed once");
            p.write.commit(io) catch |err| switch (err) {
                error.WriteFailed => return error.WriteFailed,
                else => |e| return e,
            };
            p.repo.installConfig(p.fresh, p.policy);
            p.published = true;
            return p.write.outcome;
        }

        /// Let the lock go; a write not committed leaves the file and the
        /// published configuration as they were.
        pub fn deinit(p: *PendingConfig, io: Io) void {
            if (!p.published) {
                freeNames(p.repo.data().gpa, p.policy.unset_env_vars);
                p.fresh.deinit();
            }
            p.write.deinit(io);
            p.* = undefined;
        }
    };

    /// The write of `edits` to `file`, checked and not in place. `basis` says
    /// whether they rest on the published configuration.
    fn stageConfig(repo: *Repository, io: Io, file: ConfigFile, edits: []const ConfigEdit, basis: enum { blind, seen }, options: WriteConfigOptions) PrepareConfigError!PendingConfig {
        const diagnostic = options.diagnostics;
        diagnostic_mod.reset(diagnostic);
        const gpa = repo.data().gpa;
        const current = repo.configuration();
        const worktree_file = file == .worktree and current.sources.worktree != null;
        const dir = if (worktree_file) repo.gitDirectory() else repo.commonDirectory();
        const sub_path: []const u8 = if (worktree_file) "config.worktree" else "config";
        const level: config_mod.Level = if (worktree_file) .worktree else .local;
        var pending = switch (basis) {
            .blind => try config_write.prepare(gpa, io, dir, sub_path, level, repo.configLock(), edits),
            .seen => try config_write.prepareSeen(gpa, io, dir, sub_path, level, repo.configLock(), current.textAt(level), edits),
        };
        errdefer pending.deinit(io);

        var sources = current.sources;
        if (!worktree_file) sources.local.?.contents = pending.contents();
        // The format is the shared file's to say: the bytes about to land
        // there, or the file as it is.
        const format = if (worktree_file)
            try repository_format.read(gpa, io, repo.commonDirectory(), diagnostic)
        else
            try repository_format.parse(gpa, pending.contents(), diagnostic);
        // `onbranch:` is decided against the branch `HEAD` is on now, as a
        // refresh decides it.
        const branch = try branchOf(gpa, io, repo.refStore());
        defer if (branch) |b| gpa.free(b);
        var context = current.context;
        context.branch = branch;
        var fresh = try repo.readConfig(io, sources, context, format, if (worktree_file) pending.contents() else null);
        errdefer fresh.deinit();
        const policy = try repo.checkConfig(&fresh, format, diagnostic);
        return .{ .repo = repo, .write = pending, .fresh = fresh, .policy = policy };
    }

    /// Persist `edits` to a configuration file that is not this
    /// repository's own: a submodule's under `modules/`, or the main
    /// worktree's `config.worktree` seen from a linked one. The file is
    /// read again under its lock and given this repository's permissions,
    /// as `writeConfig` does; what this repository publishes is unchanged.
    pub fn writeConfigFile(repo: *const Repository, io: Io, dir: Io.Dir, sub_path: []const u8, edits: []const ConfigEdit) config_write.Error!WriteOutcome {
        return config_write.editFile(repo.data().gpa, io, dir, sub_path, .local, repo.configLock(), edits);
    }

    /// Errors from `editConfig`.
    pub const EditConfigError = ErrorNamespace.Error || config_mod.Config.SetError;

    /// Set `values` in memory, over every file and every `-c` value given
    /// at open, as later `-c` values are: never written, and kept through
    /// `refreshConfig` and `writeConfig`, which read them after the files.
    /// A name set again replaces what memory held for it. No file is read:
    /// the published configuration takes the values, and the whole batch is
    /// checked as `open` checks a configuration before it replaces the one
    /// published. The repository's format is its own file's to say, so a
    /// value for `core.repositoryFormatVersion` or an `extensions.*` is
    /// refused (`FormatEditInMemory`); `writeConfig` writes one.
    pub fn editConfig(repo: *Repository, io: Io, values: []const config_mod.Sources.Pair, options: EditConfigOptions) EditConfigError!void {
        const diagnostic = options.diagnostics;
        diagnostic_mod.reset(diagnostic);
        for (values) |value| {
            const key = try config_mod.checkKey(value.name);
            const format_key = (std.ascii.eqlIgnoreCase(key.section, "extensions") and key.subsection == null) or
                (std.ascii.eqlIgnoreCase(key.section, "core") and key.subsection == null and std.ascii.eqlIgnoreCase(key.name, "repositoryformatversion"));
            if (format_key) {
                try refuseSetting(diagnostic, value.name);
                return error.FormatEditInMemory;
            }
        }
        const current = repo.configuration();
        var pairs: std.ArrayList(config_mod.Sources.Pair) = .empty;
        defer pairs.deinit(repo.data().gpa);
        for (current.sources.pairs) |pair| {
            const replaced = for (values) |value| {
                if (sameKey(pair.name, value.name)) break true;
            } else false;
            if (!replaced) try pairs.append(repo.data().gpa, pair);
        }
        try pairs.appendSlice(repo.data().gpa, values);
        var next = try current.withCommandValues(io, current.sources.command, pairs.items);
        errdefer next.deinit();
        try repo.publishConfig(next, repo.publishedFormat(), diagnostic);
    }

    /// The format the published configuration was read in, every field of
    /// it: what a change that reads no file leaves as it is.
    fn publishedFormat(repo: *const Repository) RepositoryFormat {
        return .{
            .kind = repo.objectFormat(),
            .ref_storage = repo.refStore().refFormat(),
            .worktree_config = repo.configuration().sources.worktree != null,
            .submodule_path_config = repo.submodulePathConfig(),
        };
    }

    /// Whether two full names are one key: section and name without case,
    /// the subsection exactly, as git compares them.
    fn sameKey(a: []const u8, b: []const u8) bool {
        const x = config_mod.splitFullName(a) orelse return false;
        const y = config_mod.splitFullName(b) orelse return false;
        if (!std.ascii.eqlIgnoreCase(x.section, y.section) or !std.ascii.eqlIgnoreCase(x.name, y.name)) return false;
        const xs = x.subsection orelse return y.subsection == null;
        const ys = y.subsection orelse return false;
        return std.mem.eql(u8, xs, ys);
    }

    /// What publishing a configuration changes beside it: the ref store's
    /// write policy, checked before anything is replaced. `PendingConfig`'s.
    pub const ConfigPolicy = struct {
        ref_options: reftable_stack.Options,
        shared: fs.Shared,
        fsync: fs.Fsync,
        settings: Settings,
        packing: odb_policy.Packing,
        submodule_path_config: bool,
        locks: refs_mod.Locks,
        /// Owned until installed.
        unset_env_vars: [][]u8,
    };

    /// Whether `next` may be published, and the policy it sets: the same
    /// hash and ref backend the repository was opened with, and settings
    /// the stores can take.
    fn checkConfig(repo: *const Repository, next: *const config_mod.Config, format: RepositoryFormat, diagnostic: ?*Diagnostic) ErrorNamespace.Error!ConfigPolicy {
        if (format.kind != repo.objectFormat()) {
            try refuseSetting(diagnostic, "extensions.objectFormat");
            return error.ObjectFormatChanged;
        }
        if (format.ref_storage != repo.refStore().refFormat()) {
            try refuseSetting(diagnostic, "extensions.refStorage");
            return error.RefStorageChanged;
        }
        return .{
            .ref_options = if (format.ref_storage == .reftable)
                try reftableOptions(next)
            else
                repo.refStore().reftableOptions(),
            .shared = try sharedOf(next),
            .fsync = try fsyncOf(next),
            .settings = try Settings.of(next),
            .packing = try packingOf(next),
            .submodule_path_config = format.submodule_path_config,
            .locks = try refLocks(next),
            .unset_env_vars = try unsetEnvVarsOf(repo.data().gpa, next),
        };
    }

    /// Replace the published configuration with `next`, which it takes,
    /// and the policy `checkConfig` gave for it.
    fn installConfig(repo: *Repository, next: config_mod.Config, policy: ConfigPolicy) void {
        config_owner.get(repo.data().config_state).deinit();
        config_owner.get(repo.data().config_state).* = next;
        repo.refStore().configureReftable(policy.ref_options);
        // Every writer takes the new policy at once: a changed
        // `core.sharedRepository` used to reach none of them.
        repo.refStore().configureWrites(policy.shared, policy.fsync);
        repo.refStore().configureNames(policy.settings.precompose_unicode);
        repo.refStore().configureLocks(policy.locks);
        repo.refStore().configureSymlinkRefs(policy.settings.prefer_symlink_refs);
        repo.data().odb.configureWrites(policy.shared, policy.fsync);
        repo.data().odb.configureLockPid(policy.settings.lockfile_pid);
        repo.data().odb.configureCreateObject(policy.settings.create_object);
        repo.data().odb.configureReads(.{ .use_commit_graph = policy.settings.use_commit_graph, .max_tree_depth = policy.settings.max_tree_depth });
        repo.data().odb.configurePacking(policy.packing);
        repo.data().shared = policy.shared;
        repo.data().fsync = policy.fsync;
        repo.data().settings = policy.settings;
        repo.data().odb.replacements.enabled = repo.data().replace_objects and policy.settings.use_replace_refs;
        // The replace refs may have changed with the files.
        repo.data().odb.forgetReplacements();
        repo.data().submodule_path_config = policy.submodule_path_config;
        freeNames(repo.data().gpa, repo.data().unset_env_vars);
        repo.data().unset_env_vars = policy.unset_env_vars;
    }

    /// The `core` settings the engines take, as the published configuration
    /// says: parsed once each time one is published, so a malformed value
    /// refuses the configuration as git refuses it.
    pub fn settings(repo: *const Repository) Settings {
        return repo.data().settings;
    }

    fn publishConfig(repo: *Repository, next: config_mod.Config, format: RepositoryFormat, diagnostic: ?*Diagnostic) ErrorNamespace.Error!void {
        repo.installConfig(next, try repo.checkConfig(&next, format, diagnostic));
    }

    /// Whether a submodule's repository is where `submodule.<name>.gitdir`
    /// says, rather than at `modules/<name>`: `extensions.submodulePathConfig`.
    pub fn submodulePathConfig(repo: *const Repository) bool {
        return repo.data().submodule_path_config;
    }

    /// Whether the repository is bare, as its own `core.bare` said when it
    /// was opened. Where that is not set, one opened by its git directory
    /// alone is. One that is not bare may still have no `workDirectory`:
    /// a `.git` opened as it is, whose working tree is beside it. No other
    /// level, include or `-c` has a say, where git lets one answer for a
    /// repository it was given no working tree of.
    pub fn isBare(repo: *const Repository) bool {
        return repo.data().bareness.own;
    }

    /// Whether the main worktree is bare, whichever worktree this repository
    /// was opened from: when it is not, the branch its `HEAD` is on is
    /// checked out there.
    pub fn isMainBare(repo: *const Repository) bool {
        return repo.data().bareness.main;
    }

    /// The `core` settings that take part in line-ending conversion.
    /// Invalid settings and allocation failures are returned to the caller.
    pub fn coreSettings(repo: *const Repository) Self.Error!attributes.CoreSettings {
        return .{
            .autocrlf = try repo.coreChoice(attributes.CoreSettings.AutoCrlf, true, "core.autocrlf", .false),
            .eol = try repo.coreChoice(attributes.CoreSettings.Eol, false, "core.eol", .native),
            .safecrlf = try repo.coreChoice(attributes.CoreSettings.SafeCrlf, true, "core.safecrlf", .false),
            .check_roundtrip_encoding = if (repo.configuration().find("core.checkroundtripencoding")) |entry|
                entry.value orelse return error.MalformedValue
            else
                "SHIFT-JIS",
        };
    }

    fn coreChoice(repo: *const Repository, comptime T: type, comptime boolean: bool, setting: []const u8, fallback: T) ErrorNamespace.Error!T {
        const text = repo.configuration().get(setting) orelse return fallback;
        inline for (@typeInfo(T).@"enum".field_names) |name| {
            if ((!boolean or (!std.mem.eql(u8, name, "true") and !std.mem.eql(u8, name, "false"))) and std.ascii.eqlIgnoreCase(text, name)) return @field(T, name);
        }
        if (boolean) return if (try repo.configuration().getBool(setting, false)) .true else .false;
        return error.MalformedValue;
    }

    /// How `loadWorktree` loads.
    pub const LoadWorktreeOptions = struct {
        /// What the files are read and written through.
        filters: grants.Filters,
        attributes: Reading = .working_tree,

        /// Where the attributes are read from, besides
        /// `core.attributesFile` and `info/attributes`.
        pub const Reading = enum {
            /// The working tree, as its files are met, or `attr.tree`.
            working_tree,
            /// Nowhere: for a tree read apart from the working tree, as an
            /// archive reads one. No ignore rules are loaded, and nothing is
            /// written into the repository: the rules' times are taken as
            /// exact, not measured.
            global,
        };
    };

    /// Errors from `loadWorktree`.
    pub const LoadWorktreeError = ErrorNamespace.Error || LoadFiltersError || config_mod.ValueError;

    /// How this repository's working tree is read and written, as its
    /// configuration, attributes and ignore files say. For one task at a
    /// time: a walk enters and leaves directories in it. The repository must
    /// outlive it, and so must the drivers `LoadWorktreeOptions.filters`
    /// lent; a `refreshConfig` meanwhile changes nothing here.
    pub const WorktreeState = struct {
        /// The ignore rules above any directory of the tree. Owned.
        ignore: ignore.Stack,
        /// The attributes above any directory of the tree. Owned.
        attributes: attributes.Attrs,
        /// Private: what `arena` and the drivers came from.
        gpa: Allocator,
        /// Private: the copies `base` holds of what the configuration says.
        arena: std.heap.ArenaAllocator.State,
        /// Private: the drivers loaded for `Filters.configured`. Owned.
        loaded: ?filter.Drivers,
        /// Private: a sparse checkout's patterns. Owned.
        sparse_patterns: ?sparse.Patterns,
        /// Private: the rules, but for what points into this.
        base: worktree.Rules,

        /// The engine's rules, for as long as the state stays where it is.
        /// A caller that wants no ignored file replaced, or listed as
        /// ignored, sets `ignore` to null in what this returns.
        pub fn rules(state: *WorktreeState) worktree.Rules {
            var out = state.base;
            out.ignore = &state.ignore;
            out.attrs = &state.attributes;
            if (state.loaded) |*drivers| out.filters = .{ .drivers = drivers };
            out.sparse = if (state.sparse_patterns) |*patterns| patterns else null;
            return out;
        }

        /// Release everything.
        pub fn deinit(state: *WorktreeState, io: Io) void {
            if (state.loaded) |*drivers| drivers.deinit(io);
            if (state.sparse_patterns) |*patterns| patterns.deinit();
            state.attributes.deinit();
            state.ignore.deinit();
            var arena = state.arena.promote(state.gpa);
            arena.deinit();
            state.* = undefined;
        }
    };

    /// Load what decides how the working tree's files are read and written.
    /// Invalid settings and resource failures are returned instead of
    /// replacing the configured policy with defaults. The index is
    /// `lockIndex`'s, to change it, or `openIndex`'s, to look.
    pub fn loadWorktree(repo: *Repository, io: Io, options: LoadWorktreeOptions) LoadWorktreeError!WorktreeState {
        const gpa = repo.data().gpa;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        var core = try repo.coreSettings();
        core.check_roundtrip_encoding = try arena.allocator().dupe(u8, core.check_roundtrip_encoding);
        const selected: filter.Selected = switch (options.filters) {
            .none => .{ .without = try repo.requiredFilters(arena.allocator()) },
            // `WorktreeState.rules` points at the drivers it holds.
            .configured => .{ .without = &.{} },
            .drivers => |drivers| .{ .drivers = drivers },
        };
        var loaded: ?filter.Drivers = if (options.filters == .configured) try repo.loadFilters(io, .{}) else null;
        errdefer if (loaded) |*drivers| drivers.deinit(io);
        var ignored = switch (options.attributes) {
            .working_tree => try repo.loadIgnore(io),
            .global => ignore.init(gpa, .{ .case_fold = repo.data().settings.ignore_case }),
        };
        errdefer ignored.deinit();
        var attrs = switch (options.attributes) {
            .working_tree => try repo.loadAttrs(io),
            .global => try repo.loadGlobalAttrs(io),
        };
        errdefer attrs.deinit();
        const resolution: fs.Resolution = switch (options.attributes) {
            .working_tree => try repo.timestampResolution(io),
            .global => .nanosecond,
        };
        var sparse_patterns: ?sparse.Patterns = switch (options.attributes) {
            .working_tree => try repo.loadSparse(io),
            .global => null,
        };
        errdefer if (sparse_patterns) |*patterns| patterns.deinit();
        return .{
            .ignore = ignored,
            .attributes = attrs,
            .gpa = gpa,
            .arena = arena.state,
            .loaded = loaded,
            .sparse_patterns = sparse_patterns,
            .base = repo.engineRules(core, selected, resolution),
        };
    }

    /// The patterns of `info/sparse-checkout` where `core.sparseCheckout`
    /// is on, read as a cone where `core.sparseCheckoutCone` asks for one.
    fn loadSparse(repo: *Repository, io: Io) LoadWorktreeError!?sparse.Patterns {
        const config = repo.configuration();
        if (!try config.getBool("core.sparsecheckout", false)) return null;
        return sparse.Patterns.load(repo.data().gpa, io, repo.gitDirectory(), .{
            .case_fold = repo.data().settings.ignore_case,
            .cone = try config.getBool("core.sparsecheckoutcone", false),
        });
    }

    /// The engine's rules as the published settings have them, with no
    /// ignore rules, no attributes and no sparse patterns.
    fn engineRules(repo: *Repository, core: attributes.CoreSettings, filters: filter.Selected, resolution: fs.Resolution) worktree.Rules {
        return .{
            .ignore = null,
            .attrs = null,
            .filters = filters,
            .core = core,
            .ignore_case = repo.data().settings.ignore_case,
            .precompose_unicode = repo.data().settings.precompose_unicode,
            .check_stat = repo.data().settings.check_stat,
            .trust_ctime = repo.data().settings.trust_ctime,
            .ignore_stat = repo.data().settings.ignore_stat,
            .hide_dot_files = repo.data().settings.hide_dot_files,
            .timestamp_resolution = resolution,
            .big_file_bytes = repo.data().odb.packOptions().big_file_bytes,
            .file_mode = repo.data().settings.file_mode,
            .symlinks = repo.data().settings.symlinks,
            .protect = repo.data().settings.protect,
            .behind = null,
            .sparse = null,
        };
    }

    /// Load the ignore rules for the working tree's root.
    ///
    /// The result is the caller's, and a walk pushes and pops deeper levels
    /// into it as it goes.
    pub fn loadIgnore(repo: *Repository, io: Io) Self.Error!ignore.Stack {
        var rules = ignore.init(repo.data().gpa, .{ .case_fold = repo.data().settings.ignore_case });
        errdefer rules.deinit();
        const excludes = try repo.excludesFile(repo.data().gpa, io);
        defer if (excludes) |p| repo.data().gpa.free(p);
        try ignore.loadGlobal(&rules, io, repo.commonDirectory(), excludes, repo.topDirectory());
        return rules;
    }

    /// The file `core.excludesFile` names, or the person's `ignore`: the
    /// caller's, relative to `topDirectory`.
    fn excludesFile(repo: *const Repository, gpa: Allocator, io: Io) config_mod.PathSettingError!?[]u8 {
        return repo.configuration().personalFile(gpa, io, repo.topDirectory(), .excludes);
    }

    /// Errors from naming one of the repository's files as a path.
    pub const PathError = Allocator.Error || Io.Dir.RealPathFileAllocError ||
        config_mod.PathSettingError;

    /// The files `loadIgnore` reads, named.
    pub fn ignoreSources(repo: *const Repository, gpa: Allocator, io: Io) PathError!IgnoreSources {
        const common = try repo.commonDirectory().realPathFileAlloc(io, ".", gpa);
        defer gpa.free(common);
        const info_exclude = try std.Io.Dir.path.join(gpa, &.{ common, "info", "exclude" });
        errdefer gpa.free(info_exclude);
        const configured = try repo.excludesFile(gpa, io);
        defer if (configured) |path| gpa.free(path);
        const excludes_file: ?[]u8 = if (configured) |path| blk: {
            if (std.Io.Dir.path.isAbsolute(path)) break :blk try gpa.dupe(u8, path);
            const top = try repo.topDirectory().realPathFileAlloc(io, ".", gpa);
            defer gpa.free(top);
            break :blk try std.Io.Dir.path.join(gpa, &.{ top, path });
        } else null;
        return .{ .excludes_file = excludes_file, .info_exclude = info_exclude };
    }

    /// The index `openIndex` reads, as an absolute path on `gpa`: `index`
    /// in the per-worktree directory, so a linked worktree's own. It need
    /// not exist.
    pub fn indexPath(repo: *const Repository, gpa: Allocator, io: Io) PathError![]u8 {
        const git_dir = try repo.gitDirectory().realPathFileAlloc(io, ".", gpa);
        defer gpa.free(git_dir);
        return std.Io.Dir.path.join(gpa, &.{ git_dir, "index" });
    }

    /// Load the attributes for the working tree's root.
    /// The attributes a working-tree operation reads before the working
    /// tree's own: `core.attributesFile` and `info/attributes`, and, where
    /// `attr.tree` names a tree (`attrTree`), every `.gitattributes` of that
    /// tree, which then stand in for the working tree's and any other
    /// tree's (`Attrs.from_tree`), as git reads them.
    pub fn loadAttrs(repo: *Repository, io: Io) Self.Error!attributes.Attrs {
        var attrs = try repo.loadGlobalAttrs(io);
        errdefer attrs.deinit();
        try repo.addAttrTree(io, &attrs, null);
        return attrs;
    }

    /// Where the `attr:` items of a pathspec find the attributes they ask
    /// for, by what the paths it is asked of come from.
    pub const PathspecUse = union(enum) {
        /// The working tree or the index, read now: a `.gitattributes` the
        /// working tree does not have is the index's.
        working_tree,
        /// The same with an index the caller has read, which outlives the
        /// pathspec.
        index: *const index_mod.Index,
        /// Commits: a log, a comparison of two trees, a search of one. git
        /// reads the working tree's files for these too, and no index.
        history,
    };

    /// Errors from `parsePathspec`.
    pub const ParsePathspecError = pathspec.Error || Self.Error || index_mod.ReadError;

    /// Parse `specs` as `pathspec.parse` does, with this repository to
    /// answer for an `attr:` item. It is for one operation, as a git command
    /// reads each file of attributes once, and the repository outlives it.
    /// Without an `attr:` item nothing is read.
    pub fn parsePathspec(repo: *Repository, gpa: Allocator, io: Io, specs: []const []const u8, use: PathspecUse) ParsePathspecError!pathspec.Pathspec {
        var parsed = try pathspec.parse(gpa, specs);
        errdefer parsed.deinit();
        if (!parsed.asksAttributes()) return parsed;
        var attrs = try repo.loadAttrs(io);
        const behind: path_attributes.Behind = behind: {
            errdefer attrs.deinit();
            break :behind switch (use) {
                .working_tree => .{ .read = try repo.openIndex(io) },
                .index => |index| .{ .lent = index },
                .history => .none,
            };
        };
        parsed.reader = try path_attributes.PathAttributes.reader(gpa, .{
            .wt = if (repo.workDirectory()) |dir| .of(dir) else null,
            .db = repo.objectDatabase(),
            .attrs = attrs,
            .behind = behind,
        });
        return parsed;
    }

    /// Directories of a tree by path, `""` its top.
    const Directories = std.StringHashMapUnmanaged(void);

    /// The attributes `loadAttrs` gives, for the racily clean entries of
    /// `index` alone: of `attr.tree`, only the directories above one are
    /// read. `null` where no entry is racily clean.
    fn loadRacyAttrs(repo: *Repository, io: Io, index: *const index_mod.Index) Self.Error!?attributes.Attrs {
        const gpa = repo.data().gpa;
        var above: Directories = .empty;
        defer above.deinit(gpa);
        for (index.entries.items) |entry| {
            if (!index.isRacyBySecond(entry)) continue;
            // A directory already there has all those above it there too.
            var dir: []const u8 = entry.path;
            while (dir.len != 0) {
                dir = std.Io.Dir.path.dirnamePosix(dir) orelse "";
                if ((try above.getOrPut(gpa, dir)).found_existing) break;
            }
        }
        if (above.count() == 0) return null;
        var attrs = try repo.loadGlobalAttrs(io);
        errdefer attrs.deinit();
        try repo.addAttrTree(io, &attrs, &above);
        return attrs;
    }

    /// The `.gitattributes` of the tree `attr.tree` names, where it names
    /// one, into `attrs`: every one, or those of the directories in `only`,
    /// which holds each one's parents too.
    fn addAttrTree(repo: *Repository, io: Io, attrs: *attributes.Attrs, only: ?*const Directories) Self.Error!void {
        const tree = (try repo.attrTree(io)) orelse return;
        var path: std.ArrayList(u8) = .empty;
        defer path.deinit(repo.data().gpa);
        try repo.addAttrsOfTree(io, attrs, tree, &path, 0, only);
        attrs.from_tree = true;
    }

    /// `attr.tree`, as git's `compute_default_attr_source` takes it: any
    /// revision expression (`repo_get_oid_treeish`), `HEAD` in a bare
    /// repository as git documents it, peeled to a tree as git's
    /// `get_tree_entry` peels it. `null` where it is unset or names nothing,
    /// which git then reads as though it were unset; the empty tree where it
    /// names an object that is no tree-ish, from which git reads nothing. A
    /// `@{<date>}` in it is `error.DateNeedsClock`.
    pub fn attrTree(repo: *Repository, io: Io) Self.Error!?Oid {
        const name = repo.configuration().get("attr.tree") orelse return null;
        const oid = rev_parse.resolve(repo.data().gpa, io, repo.revisionSource(), name, .{}) catch |err| return switch (err) {
            error.BadRevision, error.AmbiguousRevision, error.RelativePathUnsupported, error.InvalidPattern, error.PatternTooComplex => null,
            else => |e| e,
        };
        return (try repo.objectDatabase().peelTo(io, oid, .tree)) orelse repo.objectFormat().emptyTree();
    }

    /// The `.gitattributes` blobs under `tree`, which is at `path`, into
    /// `attrs`, at the precedence each one's depth gives, as git's
    /// `read_attr_from_blob` reads one for each directory. `path` is as it
    /// was when this returns; `attrs` keeps the paths of what it takes.
    fn addAttrsOfTree(repo: *Repository, io: Io, attrs: *attributes.Attrs, tree: Oid, path: *std.ArrayList(u8), depth: u32, only: ?*const Directories) Self.Error!void {
        const file_name = ".gitattributes";
        const db = repo.objectDatabase();
        if (depth > db.maxTreeDepth()) return error.TreeTooDeep;
        const found = try db.read(io, tree);
        defer db.allocator().free(found.bytes);
        if (found.type != .tree) return;
        const gpa = repo.data().gpa;
        const arena = attrs.arena.allocator();
        const base_len = path.items.len;
        var it = (object.Tree.parse(repo.objectFormat(), found.bytes)).iterate();
        while (try it.next()) |entry| {
            if (entry.mode == .tree) {
                defer path.shrinkRetainingCapacity(base_len);
                if (base_len != 0) try path.append(gpa, '/');
                try path.appendSlice(gpa, entry.name);
                if (only) |wanted| if (!wanted.contains(path.items)) continue;
                try repo.addAttrsOfTree(io, attrs, entry.oid, path, depth + 1, only);
            } else if (entry.mode.isBlob() and std.mem.eql(u8, entry.name, file_name)) {
                const blob = try db.read(io, entry.oid);
                defer db.allocator().free(blob.bytes);
                if (blob.type != .blob) continue;
                const base = try arena.dupe(u8, path.items);
                const source: []const u8 = if (base.len == 0) file_name else try arena.print("{s}/" ++ file_name, .{base});
                try attrs.addText(try arena.dupe(u8, blob.bytes), .{ .base = base, .source = source, .precedence = depth + 1, .form = .blob });
            }
        }
    }

    /// `core.attributesFile`, or the person's `attributes` while it is unset,
    /// and `info/attributes`, which git reads in every direction: for a
    /// caller that brings a tree's own files, as `git archive` reads them.
    pub fn loadGlobalAttrs(repo: *Repository, io: Io) Self.Error!attributes.Attrs {
        const case_fold = repo.data().settings.ignore_case;
        var attrs = try attributes.Attrs.init(repo.data().gpa, .{ .case_fold = case_fold });
        errdefer attrs.deinit();
        const file = try repo.configuration().personalFile(repo.data().gpa, io, repo.topDirectory(), .attributes);
        defer if (file) |p| repo.data().gpa.free(p);
        try attrs.loadGlobal(io, repo.commonDirectory(), file, repo.topDirectory());
        return attrs;
    }

    /// The filter names whose `filter.<name>.required` is true, for
    /// `filter.Selected.without`. They are copies, in `arena`: the
    /// configuration may be replaced under whoever holds them.
    fn requiredFilters(repo: *const Repository, arena: Allocator) config_mod.ValueError![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (try repo.configuration().subsections(arena, "filter")) |name| {
            const key = try arena.print("filter.{s}.required", .{name});
            if (try repo.configuration().getBool(key, false)) try out.append(arena, try arena.dupe(u8, name));
        }
        return out.items;
    }

    /// Configured filters and an optional caller-selected native provider,
    /// for `worktree.engine.Rules.filters`. The result is the caller's, and borrows
    /// the repository's directories for as long as it lives.
    pub fn loadFilters(repo: *Repository, io: Io, options: filter.Drivers.Options) LoadFiltersError!filter.Drivers {
        var with = options;
        var text: ?[]u8 = null;
        defer if (text) |t| repo.data().gpa.free(t);
        if (with.native_provider != null and with.config_text == null) {
            text = try repo.lfsconfigText(io);
            with.config_text = text;
        }
        return filter.Drivers.load(repo.data().gpa, io, repo.configuration(), .{ .common = .of(repo.commonDirectory()), .work = if (repo.workDirectory()) |dir| .of(dir) else null, .shared = repo.data().shared }, with);
    }

    /// Errors from `loadFilters`: the drivers', and those of finding
    /// `.lfsconfig` for relic's own LFS.
    pub const LoadFiltersError = filter.Drivers.LoadError || LfsconfigError;

    /// Errors from finding `.lfsconfig`.
    pub const LfsconfigError = Allocator.Error || aegis.own.ReadFileError ||
        index_mod.ReadError || odb_mod.Error || ErrorNamespace.Error || Io.Dir.StatFileError ||
        Io.File.OpenError || Io.File.StatError || Io.File.ReadPositionalError || Io.Cancelable;

    /// `.lfsconfig` as git-lfs finds it: the file at the top of the working
    /// tree, else its version in the index, else its version in `HEAD`;
    /// only `HEAD`'s in a bare repository. `null` when none of them has
    /// one. The text is the caller's, in the repository's allocator.
    ///
    /// What was found is kept with what it was found from — the working
    /// tree file's size, times and inode, the index's own checksum and
    /// stat, `HEAD`'s commit — and handed out again while those stay the
    /// same, so a status that asks each time reads neither the index nor
    /// `HEAD`'s tree again. A file stamped within two seconds of being
    /// looked at proves nothing yet and is read again.
    pub fn lfsconfigText(repo: *Repository, io: Io) LfsconfigError!?[]u8 {
        var guard = try repo.data().lfsconfig_cache.acquire(io);
        defer guard.deinit(io);
        const cache = guard.value();
        const seen_at: Wall = .fromTimestamp(Io.Clock.real.now(io), .exact);
        const key = try repo.lfsconfigKey(io);
        if (cache.*) |cached| {
            if (std.meta.eql(cached.key, key) and cached.settled()) {
                return if (cached.text) |t| try repo.data().gpa.dupe(u8, t) else null;
            }
        }
        const text = try repo.lfsconfigTextUncached(io, key);
        errdefer if (text) |t| repo.data().gpa.free(t);
        const kept = if (text) |t| try repo.data().gpa.dupe(u8, t) else null;
        if (cache.*) |old| if (old.text) |t| repo.data().gpa.free(t);
        cache.* = .{ .key = key, .text = kept, .seen_at = seen_at };
        return text;
    }

    fn lfsconfigKey(repo: *Repository, io: Io) LfsconfigError!LfsconfigKey {
        var key: LfsconfigKey = .{};
        if (repo.workDirectory()) |wd| {
            if (wd.statFile(io, ".lfsconfig", .{})) |st| {
                if (st.kind != .directory) {
                    key.worktree = .of(st);
                    return key;
                }
            } else |err| switch (err) {
                error.FileNotFound, error.NotDir => {},
                else => |e| return e,
            }
            if (repo.gitDirectory().openFile(io, "index", .{})) |file| {
                defer file.close(io);
                const st = try file.stat(io);
                var stamp: IndexStamp = .{ .file = .of(st) };
                const n = repo.objectFormat().rawLen();
                if (st.size >= n) _ = try input.at(io, file, stamp.checksum[0..n], st.size - n);
                key.index = stamp;
            } else |err| switch (err) {
                error.FileNotFound => {},
                else => |e| return e,
            }
        }
        if (try repo.head(io)) |h| {
            repo.data().gpa.free(h.name);
            key.head = h.oid;
        }
        return key;
    }

    fn lfsconfigTextUncached(repo: *Repository, io: Io, key: LfsconfigKey) LfsconfigError!?[]u8 {
        if (repo.workDirectory()) |wd| {
            if (key.worktree != null) {
                if (try fs.readFileAlloc(repo.data().gpa, io, wd, ".lfsconfig", 1 << 20)) |text| return text;
            }
            var index = repo.openIndex(io) catch |err| switch (err) {
                error.FileNotFound => null,
                else => |e| return e,
            };
            if (index) |*ix| {
                defer ix.deinit();
                if (ix.find(".lfsconfig")) |entry| {
                    if (entry.stage == 0 and (entry.mode == .file or entry.mode == .exec)) {
                        const found = try repo.data().odb.read(io, entry.oid);
                        return found.bytes;
                    }
                }
            }
        }
        const tree = (try repo.headTree(io)) orelse return null;
        const named = repo.data().odb.treeEntry(io, tree, ".lfsconfig") catch |err| switch (err) {
            // A tree that does not read as one names nothing.
            error.TruncatedTree, error.InvalidMode, error.InvalidEntryName => return null,
            else => |e| return e,
        };
        const entry = named orelse return null;
        if (entry.mode != .file and entry.mode != .exec) return null;
        const blob = try repo.data().odb.read(io, entry.oid);
        return blob.bytes;
    }

    /// Errors from `LockedIndex.commit`.
    pub const WriteIndexError = index_mod.WriteError || ErrorNamespace.Error;

    /// Errors from `writeShallow`.
    pub const WriteShallowError = shallow.Error;

    /// Write the shallow boundary the object database holds to
    /// `.git/shallow`, or remove the file when there is none, with the
    /// repository's shared mode: refused (`ShallowChanged`) when another
    /// writer changed the file since this repository read it, as git
    /// refuses it.
    pub fn writeShallow(repo: *Repository, io: Io) WriteShallowError!void {
        const d = repo.data();
        d.shallow_seen = try shallow.write(d.gpa, io, repo.commonDirectory(), &d.odb.shallow, .{ .seen = d.shallow_seen, .shared = d.shared, .pid_file = d.settings.lockfile_pid });
    }

    /// Errors from `rereadShallow`.
    pub const RereadShallowError = shallow.ReadError || fs.StatError;

    /// Take the shallow boundary `.git/shallow` holds now, after another
    /// handle on the repository wrote it, as opening the repository again
    /// would. What this handle holds stays when the file cannot be read.
    /// `maintenance`'s repack, prune, gc and reflog expiry ask it
    /// themselves.
    pub fn rereadShallow(repo: *Repository, io: Io) RereadShallowError!void {
        const d = repo.data();
        const seen = try shallow.seen(io, repo.commonDirectory());
        const boundary = try shallow.read(d.gpa, io, repo.commonDirectory(), repo.objectFormat());
        d.odb.shallow.deinit(d.gpa);
        d.odb.shallow = boundary;
        d.shallow_seen = seen;
    }

    /// Errors from `checkShallow`.
    pub const CheckShallowError = shallow.CheckError;

    /// Refuse (`ShallowChanged`) where another writer changed
    /// `.git/shallow` since this repository read or wrote it. A walk ends at
    /// the boundary, so what it did not reach may be history that a fetch
    /// has deepened to since: asked before any of it is taken away.
    pub fn checkShallow(repo: *const Repository, io: Io) CheckShallowError!void {
        try shallow.check(io, repo.commonDirectory(), repo.data().shallow_seen);
    }

    /// Errors from `lockIndex`.
    pub const LockIndexError = fs.LockFile.OpenError || index_mod.ReadError;

    /// The repository's index, held under `index.lock` from its read to its
    /// write, as git's `repo_hold_locked_index` holds it: no other writer's
    /// change lands between the two and is lost, and a second writer is
    /// refused while this one holds it.
    pub const LockedIndex = struct {
        /// The index as read under the lock. Change it, or put another in
        /// its place, then `commit`.
        index: index_mod.Index,
        /// Private: `index.lock`.
        lock: fs.LockFile,
        /// Private: the lock's write buffer.
        buffer: []u8,
        /// Private: the repository whose index this is.
        repo: *Repository,

        /// Write the index as git writes one, a racily clean entry smudged
        /// only where its file changed, read through the repository's own
        /// rules and attributes, and put it in place.
        pub fn commit(locked: *LockedIndex, io: Io) WriteIndexError!void {
            const repo = locked.repo;
            var options = try repo.indexWriteOptions(&locked.index);
            var attrs: ?attributes.Attrs = null;
            defer if (attrs) |*a| a.deinit();
            var names: std.heap.ArenaAllocator = .init(repo.data().gpa);
            defer names.deinit();
            var check: worktree.RacyCheck = undefined;
            if (repo.workDirectory()) |wt| {
                attrs = try repo.loadRacyAttrs(io, &locked.index);
                // No filter runs: a racily clean file under a required one is
                // refused, which counts as changed, and one under any other
                // is compared unfiltered. Either is looked at again.
                const required: []const []const u8 = if (attrs != null) try repo.requiredFilters(names.allocator()) else &.{};
                var rules = repo.engineRules(try repo.coreSettings(), .{ .without = required }, try repo.timestampResolution(io));
                rules.attrs = if (attrs) |*a| a else null;
                check = .{ .gpa = repo.data().gpa, .io = io, .wt = .of(wt), .rules = rules, .db = repo.objectDatabase() };
                options.racy = check.racy();
            }
            // What the index names is durable before the index is, as before a
            // ref (`refs.Transaction.commit`).
            try repo.objectDatabase().syncBatch(io);
            var expired = try repo.writeSharedIfDue(io, &locked.index, options);
            defer if (expired) |*files| files.deinit();
            try locked.index.commitTo(io, &locked.lock, options);
            // Only now that the main file stands on its shared index: what
            // it stood on before may go, and what it stands on still is
            // dated now, a failure there a warning, as git's.
            if (expired) |*files| return files.remove(io, repo.gitDirectory());
            locked.index.freshenShared(io, repo.gitDirectory()) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => std.log.warn("could not freshen the shared index: {t}", .{err}),
            };
        }

        /// Give the lock up, the index file as it was unless `commit` put
        /// this one in its place, and release the index.
        pub fn deinit(locked: *LockedIndex, io: Io) void {
            locked.lock.deinit(io);
            locked.repo.data().gpa.free(locked.buffer);
            locked.index.deinit();
            locked.* = undefined;
        }
    };

    /// Take `index.lock` and read the index under it.
    pub fn lockIndex(repo: *Repository, io: Io) LockIndexError!LockedIndex {
        const gpa = repo.data().gpa;
        const buffer = try gpa.alloc(u8, 64 * 1024);
        errdefer gpa.free(buffer);
        var lock = try fs.LockFile.open(gpa, io, repo.gitDirectory(), .{ .sub_path = "index", .buffer = buffer }, repo.indexLock());
        errdefer lock.deinit(io);
        const index = try repo.openIndex(io);
        return .{ .index = index, .lock = lock, .buffer = buffer, .repo = repo };
    }

    /// How finely the git directory's filesystem keeps times, which is how
    /// much of an index's times to believe. Measured once, at the first
    /// call, by writing and removing a file; a directory that cannot be
    /// written is taken as exact. `openIndex`, `openIndexAt`, `lockIndex`
    /// and `loadWorktree`, for the working tree's own attributes, ask it;
    /// `open` never does.
    pub fn timestampResolution(repo: *Repository, io: Io) Io.Cancelable!fs.Resolution {
        var guard = try repo.data().timestamp_resolution.acquire(io);
        defer guard.deinit(io);
        const kept = guard.value();
        if (kept.*) |measured| return measured;
        const measured = try fs.probeTimestampResolution(io, repo.gitDirectory());
        kept.* = measured;
        return measured;
    }

    /// How this repository's index files are read.
    fn indexReadOptions(repo: *const Repository, resolution: fs.Resolution) index_mod.ReadOptions {
        return .{ .git_dir = .of(repo.gitDirectory()), .kind = repo.objectFormat(), .timestamp_resolution = resolution, .protect = repo.settings().protect };
    }

    /// The stores a revision expression is read against (`rev_parse`).
    pub fn revisionSource(repo: *Repository) rev_parse.Source {
        return .{
            .gpa = repo.data().gpa,
            .config = repo.configuration(),
            .odb = repo.objectDatabase(),
            .refs = repo.refStore(),
            .commits = &repo.data().commits,
            // `:<path>` compares no times.
            .index = repo.indexReadOptions(.nanosecond),
        };
    }

    /// Read the index, as `core.splitIndex` and `core.untrackedCache` have
    /// it (git's `tweak_split_index` and `tweak_untracked_cache`).
    pub fn openIndex(repo: *Repository, io: Io) index_mod.ReadError!index_mod.Index {
        return repo.openIndexAt(io, repo.gitDirectory(), "index");
    }

    /// git's `tweak_untracked_cache`: `core.untrackedCache=true` gives the
    /// index a cache, a new one where it has none or one made elsewhere
    /// (`add_untracked_cache`); `false` takes it away.
    fn tweakUntrackedCache(repo: *const Repository, index: *index_mod.Index) Allocator.Error!void {
        switch (repo.data().settings.untracked_cache) {
            .keep => {},
            .remove => if (index.untracked) |*cache| {
                cache.deinit();
                index.untracked = null;
            },
            .write => {
                // A bare repository has no working tree to cache.
                const ident = repo.data().untracked_ident orelse return;
                if (index.untracked) |*cache| {
                    if (cache.madeFor(ident)) return;
                    cache.deinit();
                    index.untracked = null;
                }
                index.untracked = try untracked_mod.UntrackedCache.init(repo.data().gpa, ident, repo.data().settings.untracked_flags);
            },
        }
    }

    /// Open an index anywhere.
    ///
    /// A private index is a first-class argument and not an environment
    /// variable: a caller that keeps its own staging area passes its path.
    pub fn openIndexAt(
        repo: *Repository,
        io: Io,
        dir: Io.Dir,
        sub_path: []const u8,
    ) index_mod.ReadError!index_mod.Index {
        var index = try index_mod.Index.read(repo.data().gpa, io, dir, sub_path, repo.indexReadOptions(try repo.timestampResolution(io)));
        errdefer index.deinit();
        repo.tweakSplitIndex(&index);
        try repo.tweakUntrackedCache(&index);
        return index;
    }

    /// What `HEAD` resolves to, or `null` on an unborn branch.
    ///
    /// The returned name is the caller's.
    pub fn head(repo: *Repository, io: Io) refs_mod.ReadError!?refs_mod.Resolved {
        return repo.refStore().head(repo.data().gpa, io);
    }

    /// The tree `HEAD` points at, or `null` on an unborn branch.
    pub fn headTree(repo: *Repository, io: Io) Self.Error!?Oid {
        const resolved = (try repo.head(io)) orelse return null;
        defer repo.data().gpa.free(resolved.name);
        const tree = try repo.commitTree(io, resolved.oid);
        return tree;
    }

    /// The tree a commit points at.
    pub fn commitTree(repo: *Repository, io: Io, commit_oid: Oid) Self.Error!Oid {
        return (try repo.commitInfo(io, commit_oid, null)).tree;
    }

    /// A commit's tree and parents, as its object records them, the
    /// parents copied with `out` (none without it). Each commit is read
    /// once per repository handle and kept, a bounded number of them.
    pub fn commitInfo(repo: *Repository, io: Io, commit_oid: Oid, out: ?Allocator) Self.Error!commit_cache.Info {
        return repo.data().commits.get(repo.data().gpa, io, &repo.data().odb, commit_oid, .{ .out = out });
    }

    /// What `commit` needs from the caller: who, when, and what to say.
    ///
    /// The time is the caller's, because nothing in this package reads a
    /// clock.
    pub const CommitRequest = struct {
        tree: Oid,
        parents: []const Oid = &.{},
        author: object.Signature,
        /// An existing commit's author line, copied in place of `author`
        /// (`object.Commit.Fields.author_line`).
        author_line: ?[]const u8 = null,
        committer: object.Signature,
        /// The message, in `i18n.commitEncoding` (`message.commitEncoding`),
        /// which the commit's `encoding` header names when it is not UTF-8,
        /// as git's `commit_tree` writes it.
        message: []const u8,
        extra: []const object.ExtraHeader = &.{},
        /// Whether and how to sign it. By default `commit.gpgSign` decides,
        /// as it does for `git commit-tree`.
        signing: signing.Request = .{ .programs = null },
    };

    /// Write a commit object. No ref is moved and no log is written: that is
    /// a ref transaction, and keeping the two apart is what makes
    /// `commit-tree` a usable primitive.
    ///
    /// A commit that is to be signed and comes with no `Programs` to sign it
    /// is `error.SigningRequiresPrograms`, never an unsigned commit.
    /// `options.diagnostics`, when given, keeps the refused setting or signing
    /// stderr and is cleared on every call.
    pub fn writeCommit(repo: *Repository, io: Io, request: CommitRequest, options: WriteCommitOptions) Self.WriteError!Oid {
        const diagnostic = options.diagnostics;
        diagnostic_mod.reset(diagnostic);
        const commit_encoding = message.commitEncoding(repo.configuration()) catch |err| {
            try refuseSetting(diagnostic, "i18n.commitEncoding");
            return err;
        };
        if (std.mem.findScalar(u8, request.message, 0) != null) return error.NulInMessage;
        var fields: object.Commit.Fields = .{
            .tree = request.tree,
            .parents = request.parents,
            .author = request.author,
            .author_line = request.author_line,
            .committer = request.committer,
            .encoding = if (encoding.isUtf8(commit_encoding)) null else commit_encoding,
            .extra = request.extra,
            .message = request.message,
        };
        // git's `commit_tree`: in UTF-8, what is not UTF-8 is taken as
        // Latin-1, the people and the headers too; the separators between
        // the pieces are ASCII, so each piece converts as the whole would
        var arena: std.heap.ArenaAllocator = .init(repo.data().gpa);
        defer arena.deinit();
        if (fields.encoding == null) {
            const a = arena.allocator();
            fields.author.name = try encoding.ensureUtf8(a, fields.author.name);
            fields.author.email = try encoding.ensureUtf8(a, fields.author.email);
            if (fields.author_line) |line| fields.author_line = try encoding.ensureUtf8(a, line);
            fields.committer.name = try encoding.ensureUtf8(a, fields.committer.name);
            fields.committer.email = try encoding.ensureUtf8(a, fields.committer.email);
            fields.message = try encoding.ensureUtf8(a, fields.message);
            const extra = try a.dupe(object.ExtraHeader, fields.extra);
            for (extra) |*h| h.value = try encoding.ensureUtf8(a, h.value);
            fields.extra = extra;
        }
        var signer = try repo.signerFor(io, request.signing, .commit, diagnostic);
        defer if (signer) |*s| s.deinit();
        const bytes = (if (signer) |*s|
            signing.signCommit(io, s, repo.objectFormat(), fields, request.signing.key)
        else
            object.Commit.build(repo.data().gpa, repo.objectFormat(), fields)) catch |err| {
            if (err == error.SigningFailed) try diagnostic_mod.signingFailure(diagnostic, signer.?.diagnostics.items);
            return err;
        };
        defer repo.data().gpa.free(bytes);
        return repo.data().odb.write(io, .commit, bytes);
    }

    pub const TagOptions = struct {
        signing: signing.Request = .{ .programs = null },
        diagnostics: ?*Diagnostic = null,
    };

    /// Write an annotated tag object, signed as `options.signing` and the
    /// configuration say, with the signature after the message. Where
    /// `tag.gpgSign` or `tag.forceSignAnnotated` asks for one and
    /// `options.signing` has no programs, it is
    /// `error.SigningRequiresPrograms`.
    /// `diagnostics` has the same lifetime as it does for `writeCommit`.
    pub fn writeTag(repo: *Repository, io: Io, fields: object.Tag.Fields, options: TagOptions) Self.WriteError!Oid {
        const request = options.signing;
        const diagnostic = options.diagnostics;
        diagnostic_mod.reset(diagnostic);
        var signer = try repo.signerFor(io, request, .tag, diagnostic);
        defer if (signer) |*s| s.deinit();
        const bytes = (if (signer) |*s|
            signing.signTag(io, s, repo.objectFormat(), fields, request.key)
        else
            object.Tag.build(repo.data().gpa, repo.objectFormat(), fields)) catch |err| {
            if (err == error.SigningFailed) try diagnostic_mod.signingFailure(diagnostic, signer.?.diagnostics.items);
            return err;
        };
        defer repo.data().gpa.free(bytes);
        return repo.data().odb.write(io, .tag, bytes);
    }

    /// The signer a write needs, or `null` when it is not to be signed.
    /// The same decision names the setting that requires programs.
    fn signerFor(repo: *Repository, io: Io, request: signing.Request, target: enum { commit, tag }, diagnostic: ?*Diagnostic) WriteError!?signing.Signer {
        const primary = switch (target) {
            .commit => "commit.gpgSign",
            .tag => "tag.gpgSign",
        };
        const setting = switch (request.sign) {
            .always => "",
            .never => return null,
            .config => configured: {
                if (try settingBool(repo.configuration(), primary, diagnostic)) break :configured primary;
                if (target == .tag and try settingBool(repo.configuration(), "tag.forceSignAnnotated", diagnostic))
                    break :configured "tag.forceSignAnnotated";
                return null;
            },
        };
        const granted = request.programs orelse {
            if (setting.len != 0) try refuseSetting(diagnostic, setting);
            return error.SigningRequiresPrograms;
        };
        return signing.Signer.init(repo.data().gpa, io, repo.configuration(), repo.topDirectory(), granted) catch |err| {
            switch (err) {
                error.UnknownSignatureFormat => try refuseSetting(diagnostic, "gpg.format"),
                error.UnknownTrustLevel => try refuseSetting(diagnostic, "gpg.minTrustLevel"),
                else => {},
            }
            return err;
        };
    }

    fn settingBool(config: *const config_mod.Config, setting: []const u8, diagnostic: ?*Diagnostic) config_mod.ValueError!bool {
        return config.getBool(setting, false) catch |err| {
            if (err == error.NotABoolean) try refuseSetting(diagnostic, setting);
            return err;
        };
    }

    /// The reflog policy `core.logAllRefUpdates` asks for.
    ///
    /// A repository with a working tree defaults to writing logs for
    /// branches; a bare one defaults to writing them only where one already
    /// exists, which is git's rule.
    pub fn reflogPolicy(repo: *const Repository) refs_mod.LogPolicy {
        return repo.data().settings.log_refs orelse if (repo.isBare()) .existing_only else .standard;
    }

    /// Begin a ref transaction over this repository.
    ///
    /// The transaction peels an annotated tag it writes through this
    /// repository's objects, which a reftable records beside the tag as git
    /// does, and makes the objects written before it durable, as far as
    /// `core.fsync` asks, before a ref names one. The repository must
    /// outlive the transaction, and so must `runner`, whose
    /// `reference-transaction` hook is told of it: `hookRunner` makes one,
    /// and `null` runs no hook.
    pub fn beginRefs(repo: *Repository, runner: ?*hooks.Runner) refs_mod.Transaction {
        return repo.refStore().begin(repo.data().gpa, runner);
    }

    /// What the ref store asks of this repository's objects: what an
    /// annotated tag peels to, whether an object exists, and that those
    /// written are durable. The repository must outlive it.
    pub fn refObjects(repo: *Repository) *refs_mod.Peeler {
        return &repo.data().ref_objects;
    }

    fn existsForRefs(peeler: *refs_mod.Peeler, io: Io, oid: Oid) (Io.Cancelable || Allocator.Error)!bool {
        const d: *RepositoryData = @alignCast(@fieldParentPtr("ref_objects", peeler)); // this function is installed only on a RepositoryData's ref_objects
        // An object the database cannot read is one a ref does not resolve to.
        return d.odb.exists(io, oid) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => |e| e,
            else => false,
        };
    }

    fn syncForRefs(peeler: *refs_mod.Peeler, io: Io) refs_mod.TransactionError!void {
        const d: *RepositoryData = @alignCast(@fieldParentPtr("ref_objects", peeler)); // this function is installed only on a RepositoryData's ref_objects
        return odb_unsynced.sync(d.odb.state, d.odb.objectsDirectory(), io);
    }

    fn peelForRefs(peeler: *refs_mod.Peeler, io: Io, oid: Oid) (Io.Cancelable || Allocator.Error)!?Oid {
        const d: *RepositoryData = @alignCast(@fieldParentPtr("ref_objects", peeler)); // this function is installed only on a RepositoryData's ref_objects
        // An object that cannot be read is recorded unpeeled.
        const end = d.odb.peelTo(io, oid, .any) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => |e| return e,
            else => return null,
        };
        return if (end.?.eql(oid)) null else end;
    }

    /// Errors from `readLog`.
    pub const ReadLogError = refs_mod.ReadError || refs_mod.LogReadError;

    /// A ref's log, oldest first, whichever format the refs are kept in.
    pub fn readLog(repo: *Repository, io: Io, name: []const u8) ReadLogError!refs_mod.Log {
        return repo.refStore().readLog(repo.data().gpa, io, name);
    }

    /// A runner for this repository's hooks, carrying the caller's
    /// permission to start them. It is what an operation that may run a
    /// hook takes; the configuration is read now and not again.
    pub fn hookRunner(
        repo: *Repository,
        io: Io,
        granted: program.Programs,
        options: hooks.Options,
    ) hooks.InitError!hooks.Runner {
        return hooks.Runner.init(repo.data().gpa, io, .{
            .config = repo.configuration(),
            .git_dir = .of(repo.gitDirectory()),
            .common_dir = .of(repo.commonDirectory()),
            .work_dir = if (repo.workDirectory()) |work| .of(work) else null,
        }, granted, options);
    }

    /// Every linked worktree.
    pub fn listWorktrees(repo: *Repository, io: Io) worktrees.Error!worktrees.Listing {
        return worktrees.list(repo.data().gpa, io, repo.refStore());
    }

    /// Whether a linked worktree's paths are written relative, as
    /// `worktree.useRelativePaths` says (git's default: no), for
    /// `relative_paths` in what `worktree.add`, `move` and `repair` are
    /// given. Where they are, `extensions.relativeWorktrees` is set before
    /// one is written, in a repository of format version 1, as git sets it:
    /// a git that reads only absolute ones then refuses the repository. An
    /// extension relic does not know is refused, not taken into version 1.
    pub fn useRelativeWorktreePaths(repo: *Repository, io: Io) (WriteConfigError || config_mod.ValueError)!bool {
        const config = repo.configuration();
        if (!try config.getBool("worktree.userelativepaths", false)) return false;
        const settled = try config.getInt(c_int, "core.repositoryformatversion", 0) == 1 and
            try config.getBool("extensions.relativeworktrees", false);
        if (!settled) _ = try repo.writeConfig(io, .local, &.{
            .{ .set = .{ .name = "core.repositoryformatversion", .value = "1" } },
            .{ .set = .{ .name = "extensions.relativeWorktrees", .value = "true" } },
        }, .{});
        return true;
    }

    /// git's `worktree prune`: the administrative directories that hold no
    /// worktree go, but for any with a `locked` file, as `options` asks;
    /// `core.ignoreCase` in place of `options.ignore_case`.
    pub fn pruneWorktrees(repo: *Repository, io: Io, options: worktrees.PruneOptions) (worktrees.Error || config_mod.ValueError)!worktrees.PruneOutcome {
        var asked = options;
        asked.ignore_case = try repo.configuration().getBool("core.ignorecase", false);
        return worktrees.prune(repo.data().gpa, io, repo.refStore(), asked);
    }
};

test "reading a signing policy allocates nothing of the configuration's" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var repo = try Self.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
    defer repo.deinit(io);
    try repo.editConfig(io, &.{.{ .name = "tag.gpgSign", .value = "true" }}, .{});
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    const config_gpa = &config_owner.get(repo.data().config_state).gpa;
    config_gpa.* = failing.allocator();
    defer config_gpa.* = gpa;
    var diagnostic = Self.Diagnostic.init(gpa);
    defer diagnostic.deinit();
    // The policy is read, and a tag it says to sign has nothing to sign
    // with.
    try expect.failure(error.SigningRequiresPrograms, repo.writeTag(io, .{
        .target = hash.Hasher.object(.sha1, "tree", ""),
        .target_type = .tree,
        .name = "t",
        .message = "m",
    }, .{ .diagnostics = &diagnostic }));
    try std.testing.expectEqualStrings("tag.gpgSign", diagnostic.unsupported_setting);
}

test "a malformed core setting is refused when it is published, as git dies reading it, and a quoted one is read without allocating" {
    const Adapter = struct {
        fn core(r: *const Self.Repository) !attributes.CoreSettings {
            return r.coreSettings();
        }
        fn load(run_io: Io, r: *Self.Repository) !void {
            var state = try r.loadWorktree(run_io, .{ .filters = .none });
            state.deinit(run_io);
        }
    };
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var repo = try Self.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
    defer repo.deinit(io);
    // The engines' settings are read once, as a configuration is published.
    inline for (.{ "core.ignorecase", "core.filemode", "core.symlinks", "core.trustctime" }) |setting| {
        try expect.failure(error.NotABoolean, repo.editConfig(io, &.{.{ .name = setting, .value = "maybe" }}, .{}));
    }
    try expect.failure(error.MalformedValue, repo.editConfig(io, &.{.{ .name = "core.checkstat", .value = "unknown" }}, .{}));
    // The line-ending settings are asked for by the conversions that use them.
    inline for (.{ "core.autocrlf", "core.safecrlf" }) |setting| {
        try repo.editConfig(io, &.{.{ .name = setting, .value = "maybe" }}, .{});
        try expect.failure(error.NotABoolean, Adapter.load(io, &repo));
        try repo.editConfig(io, &.{.{ .name = setting, .value = "false" }}, .{});
    }
    try repo.editConfig(io, &.{.{ .name = "core.eol", .value = "unknown" }}, .{});
    try expect.failure(error.MalformedValue, Adapter.load(io, &repo));
    try repo.editConfig(io, &.{.{ .name = "core.eol", .value = "native" }}, .{});
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/config", .data = "[core]\n autocrlf = \"input\"\n" });
    var reread = try Self.Repository.open(gpa, io, tmp.dir, .{});
    defer reread.deinit(io);
    try expect.equal(attributes.CoreSettings.AutoCrlf.input, (try Adapter.core(&reread)).autocrlf);
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    const config_gpa = &config_owner.get(reread.data().config_state).gpa;
    config_gpa.* = failing.allocator();
    defer config_gpa.* = gpa;
    // The value was read once, quotes and all, when the file was.
    try expect.equal(attributes.CoreSettings.AutoCrlf.input, (try Adapter.core(&reread)).autocrlf);
}

test "a malformed case policy is refused when it is published, and the rule loaders read the published one without the configuration allocating" {
    const Load = struct {
        fn ignoreRules(io: Io, r: *Self.Repository) !void {
            var rules = try r.loadIgnore(io);
            defer rules.deinit();
        }
        fn attributesRules(io: Io, r: *Self.Repository) !void {
            var rules = try r.loadAttrs(io);
            defer rules.deinit();
        }
    };
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var r = try Self.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
    defer r.deinit(io);
    try expect.failure(error.NotABoolean, r.editConfig(io, &.{.{ .name = "core.ignorecase", .value = "maybe" }}, .{}));
    try r.editConfig(io, &.{.{ .name = "core.ignorecase", .value = "true" }}, .{});
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    const config_gpa = &config_owner.get(r.data().config_state).gpa;
    config_gpa.* = failing.allocator();
    defer config_gpa.* = gpa;
    try Load.ignoreRules(io, &r);
    try Load.attributesRules(io, &r);
}

test "required filter discovery keeps full names, and reads the policy without the configuration allocating" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var r = try Self.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
    defer r.deinit(io);
    const long_name = &@as([300]u8, @splat('x'));
    try r.editConfig(io, &.{.{ .name = "filter." ++ long_name ++ ".required", .value = "true" }}, .{});
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const names = try r.requiredFilters(arena.allocator());
    try expect.equal(@as(usize, 1), names.len);
    try std.testing.expectEqualStrings(long_name, names[0]);
    // The values were read when the file was: asking for them allocates
    // nothing of the configuration's.
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    const config_gpa = &config_owner.get(r.data().config_state).gpa;
    config_gpa.* = failing.allocator();
    defer config_gpa.* = gpa;
    try expect.equal(@as(usize, 1), (try r.requiredFilters(arena.allocator())).len);
}

const shakedown = @import("shakedown");
const testgit = @import("../testing/git.zig");

test "a cancel that lands in discovering a repository's start or its .git is returned, not taken for no device or no file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    // The start's device, read before the walk, then `.git` looked at.
    const at = [_]shakedown.IoPlan.At{
        .{ .nth = .{ .call = .checkCancel, .n = 1 } },
        .{ .nth = .{ .call = .dirStatFile, .n = 2, .path = .{ .suffix = ".git" } } },
    };
    for (at) |where| {
        const plan = [_]shakedown.IoPlan.Entry{.{ .at = where, .fault = .cancel, .times = 1 }};
        const faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
        defer faults.deinit();
        if (Repository.open(gpa, faults.io(), git.dir, .{})) |opened| {
            var repo = opened;
            repo.deinit(io);
            return error.TestUnexpectedResult;
        } else |err| try expect.equal(error.Canceled, err);
    }
}
