//! `git remote add`, `rename`, `remove` and `set-url`: the remotes a
//! repository's configuration has, changed.
//!
//! It is git 2.56's `builtin/remote.c`. A remote is its `[remote "<name>"]`
//! section, the refs under `refs/remotes/<name>/`, and every setting that
//! names it: `branch.<name>.remote` and `.pushRemote`, and
//! `remote.pushDefault`. A setting that names the remote is changed in the
//! repository's own `config`, and one in another file is left and told of
//! (`Setting`). Each call here writes what it changes in the
//! repository's own `config` in one write, where git writes the file once
//! for each setting, so a call that fails leaves no half of it there.
//!
//! Each call goes by what the configuration's files say as it begins, read
//! again where another process changed one, and puts its change in place only
//! over the `config` it was worked out from (`Repository.prepareConfig`).
//! Where another process writes the file in between, the change is worked out
//! again from what it says then, so a call answers as it would have had the
//! other come first: a remote that is gone by then is `NoSuchRemote`, one
//! that is there `RemoteExists`, a URL that is gone `NoSuchUrl` and one that
//! is the last by then `LastUrl`. The names and URLs a call is given may be
//! ones the repository's configuration lent, as `Config.subsections` lends
//! them: they are copied before it is read again.
//!
//! Reading a remote is `transport.remote`'s, and reaching one is a
//! `transport.Session`'s: nothing here goes to the network.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const c_quote = @import("../text.zig").c_quote;
const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const repo_mod = @import("../repo/repo.zig");
const hooks = @import("../hooks.zig");
const refs_mod = @import("../refs/refs.zig");
const durability = @import("../refs/durability.zig");
const config_mod = @import("../config/config.zig");
const remote_mod = @import("../wire.zig").remote;

const Repository = repo_mod.Repository;
const Config = config_mod.Config;

/// Errors from changing a repository's remotes.
pub const Error = error{
    /// No remote by that name in the repository's configuration: "No such
    /// remote: '<name>'".
    NoSuchRemote,
    /// "remote <name> already exists".
    RemoteExists,
    /// "'<name>' is not a valid remote name".
    InvalidRemoteName,
    /// One of the two names is a directory of the other, as `a` is of
    /// `a/b`: "remote name '<name>' is a subset of existing remote
    /// '<other>'".
    RemoteNamesOverlap,
    /// The remote is configured in a file the repository's `config`
    /// includes, or in `config.worktree`, and not in `config` itself, the
    /// one file written here, or its section is one that git's edits of a
    /// section do not find there, not spelled `remote` or not at the start
    /// of its line (`Config.hasSectionIn`): "Could not rename config
    /// section". Of `setUrl`, the URL to replace or to remove is in no
    /// other file than such a one.
    RemoteNotInConfig,
    /// `track` on a push mirror, or `head` on any mirror, which git refuses
    /// as making no sense.
    InvalidMirror,
    /// The URL to replace or to remove is none of the remote's: "No such
    /// URL found".
    NoSuchUrl,
    /// `config` has several URLs of the remote's and `set` was not told
    /// which to replace:
    /// git's "cannot overwrite multiple values with a single value".
    SeveralUrls,
    /// "Will not delete all non-push URLs".
    LastUrl,
    /// A remote-tracking ref that `rename` would move is damaged, its file
    /// holding no ref or an object name of zeros, or its name one that no ref
    /// may have; or one that `remove` would delete is damaged so that no
    /// deletion takes it: "cannot lock ref '<name>': reference broken".
    /// Nothing is written, and the options' `damaged` names the ref.
    DamagedRef,
} || remote_mod.Error || Repository.PrepareConfigError || refs_mod.Store.ReadLogError || refs_mod.TransactionError;

/// How many times a call works its change out where another process writes the
/// configuration each time before the change is in place. After the last the
/// call is `ConfigChanged`, and has changed nothing.
const max_tries = 5;

/// `err` given on, unless it is `ConfigChanged` and a try is left: then the
/// caller goes round once more.
fn orAgain(tries: *usize, err: Self.Error) Self.Error!void {
    tries.* += 1;
    if (err != error.ConfigChanged or tries.* == max_tries) return err;
}

/// Which way a mirror goes: `--mirror=fetch` or `--mirror=push`.
pub const Mirror = enum {
    /// Every ref of the remote is fetched under its own name.
    fetch,
    /// A push sends every ref here: `remote.<name>.mirror`.
    push,
};

/// The branch a new remote's `HEAD` names, `-m <branch>`:
/// `refs/remotes/<name>/HEAD`.
pub const Head = struct {
    branch: []const u8,
    /// Who its log's line is by.
    who: object.Signature,
    /// Told of the ref by `reference-transaction`, or `null` for no hook.
    hooks: ?*hooks.Runner,
};

/// How `add` sets a remote up.
pub const AddOptions = struct {
    /// `-t`: the branches a fetch brings, every one when there is none.
    track: []const []const u8 = &.{},
    /// `--mirror`.
    mirror: ?Mirror = null,
    /// `--tags` or `--no-tags`, kept as `remote.<name>.tagOpt`; `auto`
    /// writes nothing.
    tags: remote_mod.TagMode = .auto,
    head: ?Head = null,
};

/// The remote `add` makes.
pub const AddInputs = struct { name: []const u8, url: []const u8 };

/// `git remote add`: the remote `name` at `url`, with git's fetch refspec
/// for every branch or one for each tracked. Nothing is fetched, which is
/// git's `-f`. A remote that the repository's configuration says anything of
/// by the time the new one is written is `RemoteExists`.
pub fn add(gpa: Allocator, io: Io, repo: *Repository, inputs: AddInputs, options: AddOptions) Self.Error!void {
    var kept: std.heap.ArenaAllocator = .init(gpa);
    defer kept.deinit();
    const arena = kept.allocator();
    const own: AddInputs = .{ .name = try arena.dupe(u8, inputs.name), .url = try arena.dupe(u8, inputs.url) };
    var given = options;
    const track = try arena.alloc([]const u8, options.track.len);
    for (options.track, track) |branch, *copy| copy.* = try arena.dupe(u8, branch);
    given.track = track;
    if (given.head) |*head| head.branch = try arena.dupe(u8, head.branch);
    var tries: usize = 0;
    while (true) return addOnce(gpa, io, repo, own, given) catch |err| {
        try orAgain(&tries, err);
        continue;
    };
}

fn addOnce(gpa: Allocator, io: Io, repo: *Repository, inputs: AddInputs, options: AddOptions) Self.Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const name = inputs.name;
    if (options.mirror) |mirror| {
        if (options.head != null) return error.InvalidMirror;
        if (mirror == .push and options.track.len != 0) return error.InvalidMirror;
    }
    _ = try repo.refreshConfig(io, .{});
    const config = repo.configuration();
    if (inRepository(config, name)) return error.RemoteExists;
    if (!remote_mod.validName(name)) return error.InvalidRemoteName;
    for (try remote_mod.names(arena, config)) |other| {
        if (isDirectoryOf(other, name) or isDirectoryOf(name, other)) return error.RemoteNamesOverlap;
    }

    var edits: std.ArrayList(Repository.ConfigEdit) = .empty;
    try edits.append(arena, .{ .set = .{ .name = try key(arena, name, "url"), .value = inputs.url } });
    if (options.mirror != .push) {
        const fetch = try key(arena, name, "fetch");
        const every = [_][]const u8{"*"};
        for (if (options.track.len == 0) &every else options.track) |branch| {
            const spec = if (options.mirror != null)
                try arena.print("+refs/{s}:refs/{s}", .{ branch, branch })
            else
                try arena.print("+refs/heads/{s}:refs/remotes/{s}/{s}", .{ branch, name, branch });
            try edits.append(arena, .{ .add = .{ .name = fetch, .value = spec } });
        }
    } else try edits.append(arena, .{ .set = .{ .name = try key(arena, name, "mirror"), .value = "true" } });
    switch (options.tags) {
        .auto => {},
        .all => try edits.append(arena, .{ .set = .{ .name = try key(arena, name, "tagOpt"), .value = "--tags" } }),
        .none => try edits.append(arena, .{ .set = .{ .name = try key(arena, name, "tagOpt"), .value = "--no-tags" } }),
    }
    const head = options.head orelse return writeSettings(io, repo, edits.items);
    // Checked and locked before the configuration is written, so a branch
    // that is no ref's name leaves no remote behind.
    var tx = repo.refStore().begin(gpa, head.hooks);
    defer tx.deinit(io);
    const target = try arena.print("refs/remotes/{s}/{s}", .{ name, head.branch });
    try tx.change(try arena.print("refs/remotes/{s}/HEAD", .{name}), .{ .symbolic = target }, .any, .{ .no_deref = true });
    try tx.prepare(io);
    try io.checkCancel();
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    try writeSettings(io, repo, edits.items);
    try tx.commit(io, .{ .who = head.who, .message = "remote add", .policy = repo.reflogPolicy() });
}

/// `edits`, worked out from the published configuration, put in `config`.
fn writeSettings(io: Io, repo: *Repository, edits: []const Repository.ConfigEdit) Self.Error!void {
    var write = try repo.prepareConfig(io, .local, edits, .{});
    defer write.deinit(io);
    _ = try write.commit(io);
}

/// A setting that still names the remote as it was, in a file that `rename`
/// and `remove` do not write: this worktree's `config.worktree`, a file that
/// a configuration includes, a person's own or the system's. One given for
/// this process alone, as `-c` gives it, is in no file and not told of.
///
/// `config` is changed by what it says itself: there a setting whose value is
/// the remote's name is changed, whatever another file says over it, and one
/// that names another remote never is. git goes by the value that counts of
/// all the files and writes `config` for it, so where another file's names
/// the remote it renames or deletes in `config` the setting of another one.
pub const Setting = struct {
    /// `branch.<name>.remote`, `branch.<name>.pushRemote` or
    /// `remote.pushDefault`.
    name: []const u8,
    level: config_mod.Level,
    /// The file it is in, as the configuration was given its name:
    /// `config.worktree`, or for an included one what the include says, taken
    /// from the including file's place.
    path: []const u8,
};

/// Where `rename` and `remove` write the name of the ref that a `DamagedRef`
/// is about.
pub const Damaged = struct {
    buffer: [512]u8 = undefined,
    len: usize = 0,

    /// The ref's full name, cut to the buffer, or empty when none is damaged.
    pub fn name(d: *const Damaged) []const u8 {
        return d.buffer[0..d.len];
    }

    fn set(d: *Damaged, text: []const u8) void {
        d.len = @min(text.len, d.buffer.len);
        @memcpy(d.buffer[0..d.len], text[0..d.len]);
    }
};

/// Which remote `rename` renames, and to what.
pub const RenameInputs = struct { old: []const u8, new: []const u8 };

/// How `rename` goes.
pub const RenameOptions = struct {
    /// Who the logs' lines are by.
    who: object.Signature,
    /// Told of the refs by `reference-transaction`, or `null` for no hook.
    hooks: ?*hooks.Runner,
    /// Given the name of the ref that a `DamagedRef` is about.
    damaged: ?*Damaged = null,
};

/// What `rename` did beside renaming the section.
pub const Renamed = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: std.heap.ArenaAllocator.State,
    /// How many remote-tracking refs moved.
    refs: usize = 0,
    /// The fetch refspecs that do not land under the old name's refs, left
    /// as they are: git's "Not updating non-default fetch refspec".
    refspecs_kept: []const []const u8 = &.{},
    /// The settings that still name the old remote. A `remote.pushDefault` in
    /// `config` is among them where no ref moves, as git leaves it then.
    settings_kept: []const Setting = &.{},

    /// Release everything.
    pub fn deinit(r: *Renamed) void {
        var arena = r.arena.promote(r.gpa);
        arena.deinit();
        r.* = undefined;
    }
};

/// `git remote rename`: the section, its fetch refspecs, the refs under
/// `refs/remotes/<old>/` with their logs, and the settings that name it,
/// `branch.<name>.remote` and `.pushRemote` and `remote.pushDefault`. Of
/// those, the ones in `config` whose value is the old name are changed, and
/// the ones in other files are `Renamed.settings_kept`, where git changes
/// those of `config` by what another file says (`Setting`).
///
/// The refs move, and `remote.pushDefault` is changed, only where a fetch
/// refspec lands under the old name, as in git. The refs are checked and
/// locked before the configuration is written, and written after it; from
/// the one to the other the task is not canceled. A ref that stands under a
/// new name already is `RefAlreadyExists`. A symbolic ref to one of them
/// names the new one after; one that names a ref elsewhere keeps what it
/// names, where git rewrites its text blindly.
///
/// A name that another remote's lies in, or that lies in another's, is
/// `RemoteNamesOverlap`, as in `add`: a branch of each could be fetched to
/// one ref. git renames.
///
/// An old name the configuration does not have is `NoSuchRemote`, and one
/// whose section in `config` no edit finds `RemoteNotInConfig`. A damaged ref
/// under `refs/remotes/<old>/` has no value to move and is `DamagedRef`, where
/// git stops halfway. In each of these nothing is written.
///
/// Where the refs cannot be written once the configuration is, the remote has
/// its new name, and the refs that did not move stand under
/// `refs/remotes/<old>/` as they were. They are no remote's any more, so
/// neither a second `rename` nor `remove` finds them: a fetch brings each
/// under the new name, and what is left under the old is the caller's to
/// delete. No log is lost.
pub fn rename(gpa: Allocator, io: Io, repo: *Repository, inputs: RenameInputs, options: RenameOptions) Self.Error!Renamed {
    return durability.toEnd(repo.refStore(), renameSteps, .{ gpa, io, repo, inputs, options });
}

fn renameSteps(gpa: Allocator, io: Io, repo: *Repository, inputs: RenameInputs, options: RenameOptions) Self.Error!Renamed {
    var kept: std.heap.ArenaAllocator = .init(gpa);
    defer kept.deinit();
    const arena = kept.allocator();
    const own: RenameInputs = .{ .old = try arena.dupe(u8, inputs.old), .new = try arena.dupe(u8, inputs.new) };
    var tries: usize = 0;
    while (true) return renameOnce(gpa, io, repo, own, options) catch |err| {
        try orAgain(&tries, err);
        continue;
    };
}

fn renameOnce(gpa: Allocator, io: Io, repo: *Repository, inputs: RenameInputs, options: RenameOptions) Self.Error!Renamed {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();
    _ = try repo.refreshConfig(io, .{});
    const config = repo.configuration();
    var renamed: Renamed = .{ .gpa = gpa, .arena = undefined };
    if (!inRepository(config, inputs.old)) return error.NoSuchRemote;
    if (inRepository(config, inputs.new)) return error.RemoteExists;
    if (!remote_mod.validName(inputs.new)) return error.InvalidRemoteName;
    for (try remote_mod.names(arena, config)) |other| {
        if (std.mem.eql(u8, other, inputs.old)) continue;
        if (isDirectoryOf(other, inputs.new) or isDirectoryOf(inputs.new, other)) return error.RemoteNamesOverlap;
    }
    if (!try inConfigFile(arena, config, inputs.old)) return error.RemoteNotInConfig;

    var edits: std.ArrayList(Repository.ConfigEdit) = .empty;
    try edits.append(arena, .{ .rename_section = .{
        .old = try arena.print("remote.{s}", .{inputs.old}),
        .new = try arena.print("remote.{s}", .{inputs.new}),
    } });
    const landing = try arena.print(":refs/remotes/{s}/", .{inputs.old});
    const fetch = try key(arena, inputs.new, "fetch");
    const specs = try config.all(try key(arena, inputs.old, "fetch"));
    defer config.gpa.free(specs);
    var moves_refs = false;
    var kept: std.ArrayList([]const u8) = .empty;
    if (specs.len != 0) try edits.append(arena, .{ .unset = .{ .name = fetch } });
    for (specs) |spec| {
        const value = if (std.mem.find(u8, spec, landing)) |at| value: {
            moves_refs = true;
            break :value try arena.print("{s}:refs/remotes/{s}/{s}", .{ spec[0..at], inputs.new, spec[at + landing.len ..] });
        } else value: {
            const own = try arena.dupe(u8, spec);
            try kept.append(arena, own);
            break :value own;
        };
        try edits.append(arena, .{ .add = .{ .name = fetch, .value = value } });
    }
    renamed.refspecs_kept = kept.items;
    var settings_kept: std.ArrayList(Setting) = .empty;
    for (try settingsNaming(arena, config, inputs.old)) |naming| {
        if (naming.in_config and (moves_refs or naming.kind != .push_default)) {
            try edits.append(arena, .{ .replace = .{ .name = naming.setting.name, .old = inputs.old, .value = inputs.new } });
        } else try settings_kept.append(arena, naming.setting);
    }
    renamed.settings_kept = settings_kept.items;
    if (!moves_refs) {
        try writeSettings(io, repo, edits.items);
        renamed.arena = arena_state.state;
        return renamed;
    }

    var moving: Moving = .{ .store = repo.refStore(), .gpa = gpa, .arena = arena, .who = options.who, .damaged = options.damaged };
    try moving.plan(io, inputs);
    // Before the transaction, so that its lock, which is the logs' own in a
    // reftable, is given up by the time they are taken away.
    // Once the configuration names the new remote its logs stay, whatever
    // becomes of the refs.
    var written = false;
    errdefer if (!written) moving.dropLogs(io);
    var tx = repo.refStore().begin(gpa, options.hooks);
    defer tx.deinit(io);
    for (moving.refs.items) |ref| {
        try tx.change(ref.old, null, switch (ref.value) {
            .direct => |oid| .{ .matches = oid },
            .symbolic => .any,
        }, .{ .no_deref = true });
        try tx.change(ref.new, ref.value, .must_not_exist, .{ .no_deref = true });
    }
    // A reftable has one lock for refs and logs, so the logs are written
    // before the transaction takes it. A log with no ref is no harm. The
    // files format has a lock for each ref: on a disk that folds case they
    // say that two names are one file before a log of either is touched.
    switch (repo.refStore().refFormat()) {
        .files => {
            try tx.prepare(io);
            try moving.writeLogs(io);
        },
        .reftable => {
            try moving.writeLogs(io);
            try tx.prepare(io);
        },
    }
    try io.checkCancel();
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    try writeSettings(io, repo, edits.items);
    written = true;
    try tx.commit(io, null);
    renamed.refs = moving.refs.items.len;
    renamed.arena = arena_state.state;
    return renamed;
}

/// The remote-tracking refs `rename` moves, and their logs.
const Moving = struct {
    store: *refs_mod.Store,
    gpa: Allocator,
    arena: Allocator,
    who: object.Signature,
    damaged: ?*Damaged,
    refs: std.ArrayList(One) = .empty,
    /// The new names whose log this call wrote.
    made: std.ArrayList([]const u8) = .empty,
    /// The logs that stood under a new name, as they were.
    stood: std.ArrayList(refs_mod.Store.InitialLog) = .empty,

    const One = struct { old: []const u8, new: []const u8, value: refs_mod.Ref };

    /// Every ref under the old name with what it will be under the new,
    /// `RefAlreadyExists` where a ref has the new name, and
    /// `RefNameConflict` where a new name is a directory of a ref that is
    /// there or has one for its own: a remote nested in itself. A damaged ref
    /// is there as any other is, and one under the old name is `DamagedRef`.
    fn plan(m: *Moving, io: Io, names: RenameInputs) Self.Error!void {
        const from = try m.arena.print("refs/remotes/{s}/", .{names.old});
        const to = try m.arena.print("refs/remotes/{s}/", .{names.new});
        var listing = try m.store.list(m.gpa, io, "refs/remotes/");
        defer listing.deinit();
        var there: std.StringHashMapUnmanaged(void) = .empty;
        var coming: std.StringHashMapUnmanaged(void) = .empty;
        for (listing.entries) |entry| {
            const name = try m.arena.dupe(u8, entry.name);
            try there.put(m.arena, name, {});
            if (!std.mem.startsWith(u8, name, from)) continue;
            const new = try std.mem.concat(m.arena, u8, &.{ to, name[from.len..] });
            try coming.put(m.arena, new, {});
            try m.refs.append(m.arena, .{ .old = name, .new = new, .value = switch (entry.target) {
                .direct => |oid| .{ .direct = oid },
                .symbolic => |target| .{ .symbolic = if (std.mem.startsWith(u8, target, from))
                    try std.mem.concat(m.arena, u8, &.{ to, target[from.len..] })
                else
                    try m.arena.dupe(u8, target) },
            } });
        }
        for (listing.broken) |broken| {
            if (std.mem.startsWith(u8, broken.name, from)) {
                if (m.damaged) |damaged| damaged.set(broken.name);
                return error.DamagedRef;
            }
            try there.put(m.arena, try m.arena.dupe(u8, broken.name), {});
        }
        for (m.refs.items) |ref| {
            if (there.contains(ref.new)) return error.RefAlreadyExists;
            if (hasParentIn(ref.new, &there)) return error.RefNameConflict;
        }
        var all = there.keyIterator();
        while (all.next()) |name| if (hasParentIn(name.*, &coming)) return error.RefNameConflict;
    }

    fn hasParentIn(name: []const u8, set: *const std.StringHashMapUnmanaged(void)) bool {
        var at: usize = "refs/remotes/".len;
        while (std.mem.findScalarPos(u8, name, at, '/')) |slash| : (at = slash + 1) {
            if (set.contains(name[0..slash])) return true;
        }
        return false;
    }

    /// Each log written whole under its new name, with git's line for the
    /// move. A log already there, left from a ref that is gone, goes on:
    /// it is taken away only once every other is written, and is put back
    /// by `dropLogs`.
    fn writeLogs(m: *Moving, io: Io) Self.Error!void {
        var logs: std.ArrayList(refs_mod.Store.InitialLog) = .empty;
        var joined: std.ArrayList(refs_mod.Store.InitialLog) = .empty;
        for (m.refs.items) |ref| {
            if (!try m.store.logExists(m.gpa, io, ref.old)) continue;
            var entries: std.ArrayList(refs_mod.LogEntry) = .empty;
            // The entries borrow their log, which the arena keeps.
            const stands = try m.store.logExists(m.gpa, io, ref.new);
            if (stands) {
                const log = try m.store.readLog(m.arena, io, ref.new);
                try m.stood.append(m.arena, .{ .name = ref.new, .entries = log.entries });
                try entries.appendSlice(m.arena, log.entries);
            }
            try entries.appendSlice(m.arena, (try m.store.readLog(m.arena, io, ref.old)).entries);
            const oid = switch (ref.value) {
                .direct => |oid| oid,
                .symbolic => hash.Oid.zero(m.store.objectFormat()),
            };
            try entries.append(m.arena, .{ .old = oid, .new = oid, .who = m.who, .message = try m.arena.print("remote: renamed {s} to {s}", .{ ref.old, ref.new }) });
            try (if (stands) &joined else &logs).append(m.arena, .{ .name = ref.new, .entries = entries.items });
        }
        try m.made.ensureTotalCapacity(m.arena, m.refs.items.len);
        for (logs.items) |log| m.made.appendAssumeCapacity(log.name);
        try m.store.writeInitialLogs(m.gpa, io, logs.items);
        for (joined.items) |log| {
            m.made.appendAssumeCapacity(log.name);
            try m.store.deleteLog(m.gpa, io, log.name);
            try m.store.writeInitialLogs(m.gpa, io, &.{log});
        }
    }

    /// The logs this call wrote taken away again, and those that stood in
    /// their place put back; one that will not go or come back is said.
    fn dropLogs(m: *Moving, io: Io) void {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        for (m.made.items) |name| {
            m.store.deleteLog(m.gpa, io, name) catch |err| std.log.scoped(.relic).warn("could not remove the log of {f}: {t}", .{ c_quote.forMessage(name), err });
        }
        for (m.stood.items) |log| {
            const touched = for (m.made.items) |name| {
                if (std.mem.eql(u8, name, log.name)) break true;
            } else false;
            if (touched) m.store.writeInitialLogs(m.gpa, io, &.{log}) catch |err| std.log.scoped(.relic).warn("could not put the log of {f} back: {t}", .{ c_quote.forMessage(log.name), err });
        }
    }
};

/// How `remove` goes.
pub const RemoveOptions = struct {
    /// Told of the refs by `reference-transaction`, or `null` for no hook.
    hooks: ?*hooks.Runner,
    /// Given the name of the ref that a `DamagedRef` is about.
    damaged: ?*Damaged = null,
};

/// What `remove` did beside removing the section.
pub const Removed = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: std.heap.ArenaAllocator.State,
    /// The remote-tracking refs deleted, by their full names.
    refs: []const []const u8 = &.{},
    /// The local branches the remote's refspecs land on, which stay: git's
    /// "A branch outside the refs/remotes/ hierarchy was not removed".
    branches_kept: []const []const u8 = &.{},
    /// The settings that still name the remote.
    settings_kept: []const Setting = &.{},

    /// Release everything.
    pub fn deinit(r: *Removed) void {
        var arena = r.arena.promote(r.gpa);
        arena.deinit();
        r.* = undefined;
    }
};

/// `git remote remove`: the refs under `refs/remotes/` the remote's fetch
/// refspecs land on and no other remote's do, its section, and the settings
/// that name it: `branch.<name>.remote` with its `.merge`, `.pushRemote`,
/// and `remote.pushDefault`. Of those, the ones in `config` whose value is
/// the name go, and the ones in other files are `Removed.settings_kept`, where
/// git deletes those of `config` by what another file says (`Setting`). A
/// `.merge` goes with the last `.remote` that `config` gives its branch. A
/// branch with several loses them all, where git leaves them for a remote that
/// is gone.
///
/// A damaged ref goes with the others where its name is one no ref may have or
/// its file holds an object name of zeros, as in git. One whose file holds no
/// ref is `DamagedRef`: git deletes no such ref, and takes the settings of the
/// branches before it finds out.
///
/// A name the configuration does not have is `NoSuchRemote`, and one whose
/// section in `config` no edit finds `RemoteNotInConfig`. The refs are locked
/// and `config` with them, what it says checked under its lock, before
/// either is changed: whatever refuses one leaves both as they were. Then the
/// refs go and `config` after them, the task not canceled from the one to the
/// other, so a call that fails between them can be made again.
pub fn remove(gpa: Allocator, io: Io, repo: *Repository, name: []const u8, options: RemoveOptions) Self.Error!Removed {
    return durability.toEnd(repo.refStore(), removeSteps, .{ gpa, io, repo, name, options });
}

fn removeSteps(gpa: Allocator, io: Io, repo: *Repository, name: []const u8, options: RemoveOptions) Self.Error!Removed {
    var kept: std.heap.ArenaAllocator = .init(gpa);
    defer kept.deinit();
    const arena = kept.allocator();
    const own = try arena.dupe(u8, name);
    var tries: usize = 0;
    while (true) return removeOnce(gpa, io, repo, own, options) catch |err| {
        try orAgain(&tries, err);
        continue;
    };
}

fn removeOnce(gpa: Allocator, io: Io, repo: *Repository, name: []const u8, options: RemoveOptions) Self.Error!Removed {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();
    _ = try repo.refreshConfig(io, .{});
    const config = repo.configuration();
    var removed: Removed = .{ .gpa = gpa, .arena = undefined };
    if (!inRepository(config, name)) return error.NoSuchRemote;
    if (!try inConfigFile(arena, config, name)) return error.RemoteNotInConfig;

    const own = try remote_mod.Remote.get(arena, config, repo.objectFormat(), name);
    var others: std.ArrayList(remote_mod.Remote) = .empty;
    for (try remote_mod.names(arena, config)) |other| {
        if (!std.mem.eql(u8, other, name)) try others.append(arena, try .get(arena, config, repo.objectFormat(), other));
    }
    var doomed: std.ArrayList([]const u8) = .empty;
    var kept: std.ArrayList([]const u8) = .empty;
    {
        var listing = try repo.refStore().list(gpa, io, "refs/");
        defer listing.deinit();
        var found: std.ArrayList([]const u8) = .empty;
        for (listing.entries) |entry| try found.append(arena, entry.name);
        const sound = found.items.len;
        for (listing.broken) |broken| try found.append(arena, broken.name);
        for (found.items, 0..) |ref, i| {
            if (try own.sourceOf(arena, ref) == null) continue;
            const shared = for (others.items) |*other| {
                if (try other.sourceOf(arena, ref) != null) break true;
            } else false;
            if (shared) continue;
            if (std.mem.startsWith(u8, ref, "refs/remotes/")) {
                if (i >= sound) try expectDeletable(gpa, io, repo, ref, options.damaged);
                try doomed.append(arena, try arena.dupe(u8, ref));
            } else if (std.mem.cutPrefix(u8, ref, "refs/heads/")) |branch| {
                try kept.append(arena, try arena.dupe(u8, branch));
            }
        }
    }
    removed.refs = doomed.items;
    removed.branches_kept = kept.items;

    var edits: std.ArrayList(Repository.ConfigEdit) = .empty;
    var settings_kept: std.ArrayList(Setting) = .empty;
    for (try settingsNaming(arena, config, name)) |naming| {
        if (!naming.in_config) {
            try settings_kept.append(arena, naming.setting);
            continue;
        }
        try edits.append(arena, .{ .unset = .{ .name = naming.setting.name, .value = name } });
        const branch = switch (naming.kind) {
            .remote_of => |branch| branch,
            .push_remote, .push_default => continue,
        };
        if (!std.mem.eql(u8, remoteInConfig(config, branch) orelse continue, name)) continue;
        try edits.append(arena, .{ .unset = .{ .name = try arena.print("branch.{s}.merge", .{branch}) } });
    }
    removed.settings_kept = settings_kept.items;
    try edits.append(arena, .{ .remove_section = .{ .section = "remote", .subsection = try arena.dupe(u8, name) } });

    var tx = repo.refStore().begin(gpa, options.hooks);
    defer tx.deinit(io);
    // Each ref goes itself, not a ref it names.
    for (doomed.items) |ref| try tx.change(ref, null, .any, .{ .no_deref = true });
    if (doomed.items.len != 0) try tx.prepare(io);
    try io.checkCancel();
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    var write = try repo.prepareConfig(io, .local, edits.items, .{});
    defer write.deinit(io);
    if (doomed.items.len != 0) try tx.commit(io, null);
    _ = try write.commit(io);
    removed.arena = arena_state.state;
    return removed;
}

/// `DamagedRef`, named in `damaged`, where no deletion takes `ref`, a ref the
/// store lists as broken: one of it alone is prepared and given up, which is
/// told to no hook.
fn expectDeletable(gpa: Allocator, io: Io, repo: *Repository, ref: []const u8, damaged: ?*Damaged) Self.Error!void {
    var tx = repo.refStore().begin(gpa, null);
    defer tx.deinit(io);
    prepareDeletion(&tx, io, ref) catch |err| switch (err) {
        error.MalformedRef, error.InvalidRefName => {
            if (damaged) |d| d.set(ref);
            return error.DamagedRef;
        },
        else => |e| return e,
    };
}

fn prepareDeletion(tx: *refs_mod.Transaction, io: Io, ref: []const u8) refs_mod.TransactionError!void {
    try tx.change(ref, null, .any, .{ .no_deref = true });
    try tx.prepare(io);
}

/// What `setUrl` does with a remote's URLs.
pub const UrlChange = union(enum) {
    /// `set-url <name> <new>`: the one URL there is, or one where there is
    /// none.
    set: []const u8,
    /// `set-url --add <name> <new>`: one more.
    add: []const u8,
    /// `set-url <name> <new> <old>`: `old` alone, where it stands.
    replace: struct { old: []const u8, new: []const u8 },
    /// `set-url --delete <name> <old>`.
    remove: []const u8,
};

/// Which of a remote's URLs `setUrl` changes.
pub const UrlOptions = struct {
    /// `--push`: the ones only a push uses, `remote.<name>.pushurl`.
    push: bool = false,
};

/// The remote whose URLs `setUrl` changes, and how.
pub const UrlInputs = struct { name: []const u8, change: UrlChange };

/// `git remote set-url`: a URL as the configuration has it, before any
/// `insteadOf`. An old URL is named whole, where git's command takes an
/// extended regular expression that may match more than one. One that only
/// another file has is `RemoteNotInConfig`: git adds the new URL beside it,
/// or fails to remove it. The URLs are the ones there are as the change is
/// written: of two calls that each remove one of the last two, one is
/// `LastUrl`.
pub fn setUrl(gpa: Allocator, io: Io, repo: *Repository, inputs: UrlInputs, options: UrlOptions) Self.Error!void {
    var kept: std.heap.ArenaAllocator = .init(gpa);
    defer kept.deinit();
    const arena = kept.allocator();
    const own: UrlInputs = .{ .name = try arena.dupe(u8, inputs.name), .change = switch (inputs.change) {
        .set => |url| .{ .set = try arena.dupe(u8, url) },
        .add => |url| .{ .add = try arena.dupe(u8, url) },
        .replace => |r| .{ .replace = .{ .old = try arena.dupe(u8, r.old), .new = try arena.dupe(u8, r.new) } },
        .remove => |url| .{ .remove = try arena.dupe(u8, url) },
    } };
    var tries: usize = 0;
    while (true) return setUrlOnce(gpa, io, repo, own, options) catch |err| {
        try orAgain(&tries, err);
        continue;
    };
}

fn setUrlOnce(gpa: Allocator, io: Io, repo: *Repository, inputs: UrlInputs, options: UrlOptions) Self.Error!void {
    _ = try repo.refreshConfig(io, .{});
    const config = repo.configuration();
    if (!inRepository(config, inputs.name)) return error.NoSuchRemote;
    const full = try key(gpa, inputs.name, if (options.push) "pushurl" else "url");
    defer gpa.free(full);
    const urls = try config.all(full);
    defer config.gpa.free(urls);
    // Those in the one file an edit reaches.
    var own: std.ArrayList([]const u8) = .empty;
    defer own.deinit(gpa);
    for (config.entries.items) |entry| {
        if (!isInConfigFile(config, entry) or !entry.matches("remote", inputs.name, if (options.push) "pushurl" else "url")) continue;
        try own.append(gpa, entry.value orelse continue);
    }
    const edit: Repository.ConfigEdit = switch (inputs.change) {
        .add => |url| .{ .add = .{ .name = full, .value = url } },
        .set => |url| if (own.items.len > 1) return error.SeveralUrls else .{ .set = .{ .name = full, .value = url } },
        .replace => |r| replace: {
            if (count(urls, r.old) == 0) return error.NoSuchUrl;
            if (count(own.items, r.old) == 0) return error.RemoteNotInConfig;
            break :replace .{ .replace = .{ .name = full, .old = r.old, .value = r.new } };
        },
        .remove => |url| remove: {
            const found = count(urls, url);
            if (found == 0) return error.NoSuchUrl;
            if (found == urls.len and !options.push) return error.LastUrl;
            if (count(own.items, url) == 0) return error.RemoteNotInConfig;
            break :remove .{ .unset = .{ .name = full, .value = url } };
        },
    };
    try writeSettings(io, repo, &.{edit});
}

fn count(urls: []const []const u8, url: []const u8) usize {
    var n: usize = 0;
    for (urls) |each| n += @intFromBool(std.mem.eql(u8, each, url));
    return n;
}

fn key(gpa: Allocator, name: []const u8, setting: []const u8) Allocator.Error![]u8 {
    return gpa.print("remote.{s}.{s}", .{ name, setting });
}

/// Whether `name` begins with `parent` and a slash.
fn isDirectoryOf(parent: []const u8, name: []const u8) bool {
    return name.len > parent.len and name[parent.len] == '/' and std.mem.startsWith(u8, name, parent);
}

fn isRemote(entry: config_mod.Entry, name: []const u8) bool {
    return entry.has_subsection and std.ascii.eqlIgnoreCase(entry.section, "remote") and std.mem.eql(u8, entry.subsection, name);
}

/// git's `remote_is_configured(remote, 1)`: whether the repository's own
/// configuration says anything of a remote `name`, the files it includes
/// among it. One the person's or the system's configuration has does not
/// count.
fn inRepository(config: *const Config, name: []const u8) bool {
    if (std.mem.startsWith(u8, name, "/")) return false;
    for (config.entries.items) |entry| switch (entry.level) {
        .local, .worktree => if (isRemote(entry, name)) return true,
        .system, .global, .command => {},
    };
    return false;
}

/// Whether the `config` these calls write has a section of it that an edit
/// of a section finds.
fn inConfigFile(arena: Allocator, config: *const Config, name: []const u8) Allocator.Error!bool {
    return config.hasSectionIn(.local, try arena.print("remote.{s}", .{name}));
}

/// Whether `entry` is from the `config` these calls write.
fn isInConfigFile(config: *const Config, entry: config_mod.Entry) bool {
    return entry.level == .local and !config.files.items[entry.file_index.raw()].included;
}

/// A setting whose value is a remote's name, and whether `config` has it.
const Naming = struct {
    setting: Setting,
    kind: Kind,
    in_config: bool,

    const Kind = union(enum) {
        /// `branch.<name>.remote`, of this branch.
        remote_of: []const u8,
        push_remote,
        push_default,

        /// What `entry` sets, `null` where that names no remote.
        fn of(entry: config_mod.Entry) ?Kind {
            if (entry.matches("remote", null, "pushdefault")) return .push_default;
            if (entry.subsection.len == 0 or !std.ascii.eqlIgnoreCase(entry.section, "branch")) return null;
            if (std.ascii.eqlIgnoreCase(entry.name, "remote")) return .{ .remote_of = entry.subsection };
            if (std.ascii.eqlIgnoreCase(entry.name, "pushremote")) return .push_remote;
            return null;
        }
    };
};

/// Every setting of a file whose value is `name`, in the order the files are
/// read. The names and paths are `arena`'s; a `Kind`'s branch borrows
/// `config`.
fn settingsNaming(arena: Allocator, config: *const Config, name: []const u8) Allocator.Error![]const Naming {
    var out: std.ArrayList(Naming) = .empty;
    for (config.entries.items) |entry| {
        if (entry.level == .command) continue;
        if (!std.mem.eql(u8, entry.value orelse continue, name)) continue;
        const kind = Naming.Kind.of(entry) orelse continue;
        const full: []const u8 = switch (kind) {
            .remote_of => try arena.print("branch.{s}.remote", .{entry.subsection}),
            .push_remote => try arena.print("branch.{s}.pushRemote", .{entry.subsection}),
            .push_default => "remote.pushDefault",
        };
        const path = try arena.dupe(u8, config.files.items[entry.file_index.raw()].path);
        try out.append(arena, .{ .setting = .{ .name = full, .level = entry.level, .path = path }, .kind = kind, .in_config = isInConfigFile(config, entry) });
    }
    return out.items;
}

/// The last `branch.<branch>.remote` that `config` itself gives.
fn remoteInConfig(config: *const Config, branch: []const u8) ?[]const u8 {
    var last: ?[]const u8 = null;
    for (config.entries.items) |entry| {
        if (isInConfigFile(config, entry) and entry.matches("branch", branch, "remote")) last = entry.value;
    }
    return last;
}
