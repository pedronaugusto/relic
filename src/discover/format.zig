//! A repository's format: the hash its objects are named with and where
//! its refs are kept, decided as git's `read_repository_format` and
//! `verify_repository_format` decide them, from the repository's own
//! `config` alone. No include, no other level and no `-c` has a say, and
//! every reader of a repository -- the repository itself, a submodule's
//! gitlink, a new worktree -- takes the format from here rather than from
//! what it finds on the disk.

const Self = @This();

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const config_mod = @import("../config/config.zig");
const fs = @import("../fs/fs.zig");
const diagnostic_mod = @import("../report.zig").diagnostic;
const refs = @import("../refs/value.zig");

const Diagnostic = diagnostic_mod.Diagnostic;

/// What a repository's own configuration says it is.
pub const Format = struct {
    /// The hash every object name is written with:
    /// `extensions.objectFormat`.
    kind: hash.Kind = .sha1,
    /// Where the refs are kept: `extensions.refStorage`.
    ref_storage: refs.Format = .files,
    /// Whether each worktree's `config.worktree` is read after the
    /// repository's own: `extensions.worktreeConfig`.
    worktree_config: bool = false,
    /// Whether a submodule's repository is where `submodule.<name>.gitdir`
    /// says rather than at `modules/<name>`: `extensions.submodulePathConfig`.
    submodule_path_config: bool = false,
};

/// Why a format was refused. `diagnostic`, when given, names the setting.
pub const Error = error{
    /// `core.repositoryFormatVersion` is neither 0 nor 1.
    UnsupportedRepositoryVersion,
    /// An extension this release does not know, or one git honours only
    /// at version 1 found at version 0.
    UnsupportedExtension,
    /// `extensions.objectFormat` names no hash this release has.
    UnknownObjectFormat,
    /// `extensions.refStorage` names neither `files` nor `reftable`.
    UnsupportedRefStorage,
} || config_mod.ValueError || Allocator.Error;

/// Errors from reading the format of a repository on the disk.
pub const ReadError = Error || config_mod.ParseError || aegis.own.ReadFileError;

/// Read `config` in `common_dir`, the repository's own and nothing it
/// includes, and decide the format from it. A repository with no
/// `config` is a version 0 repository with SHA-1 names and loose refs.
pub fn read(gpa: Allocator, io: Io, common_dir: Io.Dir, diagnostic: ?*Diagnostic) Self.ReadError!Format {
    const text = (try fs.readFileNoDirectory(gpa, io, common_dir, "config", config_mod.max_file_bytes)) orelse return .{};
    defer gpa.free(text);
    return parse(gpa, text, diagnostic);
}

/// What a repository's own configuration says of it for one of its
/// worktrees: the format, and what `core.bare` and `core.worktree` say.
pub const Layout = struct {
    format: Format = .{},
    /// `core.bare` for this worktree; `null` when it is not said.
    bare: ?bool = null,
    /// `core.bare` for the main worktree, whichever one this is; `null`
    /// when it is not said.
    main_bare: ?bool = null,
    /// `core.worktree` as written, relative to the git directory; `null`
    /// when it is not set.
    work_tree: ?[]const u8 = null,

    /// What `config` says, over what is known.
    fn take(layout: *Layout, config: *const config_mod.Config, diagnostic: ?*Diagnostic) Self.Error!void {
        layout.bare = if (config.find("core.bare") == null) layout.bare else config.getBool("core.bare", false) catch |err| {
            if (err == error.NotABoolean) try diagnostic_mod.refuse(diagnostic, "core.bare");
            return err;
        };
        // One with no `=` names no directory, as an empty one does: git
        // dies on both.
        if (config.find("core.worktree")) |entry| layout.work_tree = entry.value orelse "";
    }

    /// What the `config.worktree` in `git_dir` says, over what is known.
    fn takeFile(layout: *Layout, arena: Allocator, io: Io, git_dir: Io.Dir, diagnostic: ?*Diagnostic) Self.ReadError!void {
        const text = (try fs.readFileNoDirectory(arena, io, git_dir, "config.worktree", config_mod.max_file_bytes)) orelse return;
        const config = try config_mod.Config.parseText(arena, text, .worktree);
        try layout.take(&config, diagnostic);
    }
};

/// Read `Layout` for the worktree whose git directory is `git_dir`, a linked
/// one where `linked`, as git's `check_repository_format_gently` does:
/// `config` in `common_dir`, then under `extensions.worktreeConfig` the
/// worktree's own `config.worktree`. Without that extension a linked
/// worktree is said nothing of: `core.bare` and `core.worktree` are the
/// main one's. No include, no other level and no `-c` has a say. What is
/// returned is `arena`'s, which holds the files read as well.
pub fn readLayout(arena: Allocator, io: Io, common_dir: Io.Dir, git_dir: Io.Dir, linked: bool, diagnostic: ?*Diagnostic) Self.ReadError!Layout {
    const text = (try fs.readFileNoDirectory(arena, io, common_dir, "config", config_mod.max_file_bytes)) orelse return .{};
    const config = try config_mod.Config.parseText(arena, text, .local);
    var main: Layout = .{ .format = try decide(&config, diagnostic) };
    try main.take(&config, diagnostic);
    var own: Layout = if (linked and !main.format.worktree_config) .{ .format = main.format } else main;
    if (main.format.worktree_config) {
        if (linked) try own.takeFile(arena, io, git_dir, diagnostic);
        try main.takeFile(arena, io, common_dir, diagnostic);
        if (!linked) own = main;
    }
    own.main_bare = main.bare;
    return own;
}

/// Errors from `parse`.
pub const ParseError = Self.Error || config_mod.ParseError;

/// Decide the format from the text of a repository's own `config`: what
/// `read` decides once it has the file, and what a write about to replace
/// the file would leave.
pub fn parse(gpa: Allocator, text: []const u8, diagnostic: ?*Diagnostic) ParseError!Format {
    var config = try config_mod.Config.parseText(gpa, text, .local);
    defer config.deinit();
    return decide(&config, diagnostic);
}

/// The extensions git takes only from a version 1 repository: one of
/// them at version 0 is git's "v1-only extension found" and refused.
const v1_only_extensions = [_][]const u8{ "noop-v1", "objectformat", "compatobjectformat", "refstorage", "relativeworktrees", "submodulepathconfig" };

/// The extensions this release understands at format version 1.
///
/// Anything else is refused by name rather than ignored, which is what
/// git's own format document requires: an extension exists precisely
/// because a reader that does not know it would read the repository
/// wrongly.
const known_extensions = [_][]const u8{
    "noop",
    "noop-v1",
    "objectformat",
    "preciousobjects",
    "worktreeconfig",
    "relativeworktrees",
    "refstorage",
    "submodulepathconfig",
    // A partial clone's promisor remote, as git before 2.44 names it;
    // the objects it may be asked for are read as any others.
    "partialclone",
};

/// Decide the format from a repository's own configuration, already
/// parsed: the configuration shared by its worktrees, none of whose
/// settings has a say.
pub fn decide(config: *const config_mod.Config, diagnostic: ?*Diagnostic) Self.Error!Format {
    const version = try config.getInt(c_int, "core.repositoryformatversion", 0);
    if (version < 0 or version > 1) {
        try diagnostic_mod.refuse(diagnostic, "core.repositoryFormatVersion");
        return error.UnsupportedRepositoryVersion;
    }
    if (version == 1) try checkExtensions(config, diagnostic) else {
        for (config.entries.items) |entry| {
            if (!std.ascii.eqlIgnoreCase(entry.section, "extensions") or entry.has_subsection) continue;
            for (v1_only_extensions) |name| {
                if (!std.ascii.eqlIgnoreCase(entry.name, name)) continue;
                try diagnostic_mod.refuse(diagnostic, entry.name);
                return error.UnsupportedExtension;
            }
        }
    }
    const kind = if (config.get("extensions.objectformat")) |text|
        hash.Kind.parse(text) catch {
            try diagnostic_mod.refuse(diagnostic, "extensions.objectFormat");
            return error.UnknownObjectFormat;
        }
    else
        hash.Kind.sha1;
    const storage: refs.Format = if (config.get("extensions.refstorage")) |text| refs.Format.parse(text) orelse .files else .files;
    const worktree_config = config.getBool("extensions.worktreeconfig", false) catch |err| {
        if (err == error.NotABoolean) try diagnostic_mod.refuse(diagnostic, "extensions.worktreeConfig");
        return err;
    };
    const submodule_path_config = config.getBool("extensions.submodulepathconfig", false) catch |err| {
        if (err == error.NotABoolean) try diagnostic_mod.refuse(diagnostic, "extensions.submodulePathConfig");
        return err;
    };
    return .{
        .kind = kind,
        .ref_storage = if (version == 1) storage else .files,
        .worktree_config = worktree_config,
        .submodule_path_config = version == 1 and submodule_path_config,
    };
}

fn checkExtensions(config: *const config_mod.Config, diagnostic: ?*Diagnostic) Error!void {
    for (config.entries.items) |entry| {
        if (!std.ascii.eqlIgnoreCase(entry.section, "extensions")) continue;
        var known = false;
        for (known_extensions) |name| {
            if (std.ascii.eqlIgnoreCase(entry.name, name)) known = true;
        }
        if (!known) {
            try diagnostic_mod.refuse(diagnostic, entry.name);
            return error.UnsupportedExtension;
        }
        if (std.ascii.eqlIgnoreCase(entry.name, "refstorage")) {
            const value = entry.value orelse "";
            if (refs.Format.parse(value) == null) {
                try diagnostic_mod.refuse(diagnostic, "extensions.refStorage");
                return error.UnsupportedRefStorage;
            }
        }
    }
}

fn decideText(text: []const u8) Self.Error!Format {
    var config = config_mod.Config.parseText(std.testing.allocator, text, .local) catch return error.UnsupportedExtension;
    defer config.deinit();
    return decide(&config, null);
}

test "a format is what the repository's own configuration says, as git's verify_repository_format decides it" {
    try expect.equal(Format{}, try decideText(""));
    try expect.equal(Format{ .kind = .sha256, .ref_storage = .reftable }, try decideText("[core]\n\trepositoryformatversion = 1\n[extensions]\n\tobjectformat = sha256\n\trefStorage = reftable\n"));
    // A format's name exactly, as git's `ref_storage_format_by_name` and
    // `hash_algo_by_name` match them.
    try expect.failure(error.UnsupportedRefStorage, decideText("[core]\n\trepositoryformatversion = 1\n[extensions]\n\trefStorage = Reftable\n"));
    try expect.failure(error.UnknownObjectFormat, decideText("[core]\n\trepositoryformatversion = 1\n[extensions]\n\tobjectformat = SHA256\n"));
    try expect.equal(Format{ .worktree_config = true }, try decideText("[extensions]\n\tworktreeConfig = true\n"));
    // version 1's extensions at version 0, and what no release knows
    try expect.failure(error.UnsupportedExtension, decideText("[extensions]\n\trefstorage = reftable\n"));
    try expect.failure(error.UnsupportedExtension, decideText("[core]\n\trepositoryformatversion = 1\n[extensions]\n\tsomethingnew = yes\n"));
    try expect.failure(error.UnsupportedRefStorage, decideText("[core]\n\trepositoryformatversion = 1\n[extensions]\n\trefstorage = mystery\n"));
    try expect.failure(error.UnknownObjectFormat, decideText("[core]\n\trepositoryformatversion = 1\n[extensions]\n\tobjectformat = md5\n"));
    try expect.failure(error.UnsupportedRepositoryVersion, decideText("[core]\n\trepositoryformatversion = 2\n"));
    try expect.failure(error.NotABoolean, decideText("[extensions]\n\tworktreeConfig = maybe\n"));
}
