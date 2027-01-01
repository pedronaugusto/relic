//! The file protocol git uses, and nothing else.
//!
//! Every replacement goes through `LockFile` or `atomicWrite`: a temp beside
//! the target, written, made durable as the policy asks and renamed over it,
//! which is [airlock](https://github.com/pedronaugusto/airlock)'s publish. What
//! is relic's is git's protocol on top of it: the lock is `<path>.lock`, taken
//! exclusively with git's backoff and the holder's pid in its first bytes, and
//! the policy is git's `core.sharedRepository` and a `Sync` per file. No
//! advisory lock is taken anywhere, because git takes none and a lock that is
//! not the lock git holds is a lock that does not stop it.
//!
//! A lock another process holds is reported, never broken — with the holder's
//! process id where it can be found, which is what git itself now writes.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const expect = @import("shakedown").expect;
const c_quote = @import("../text.zig").c_quote;
const decimal = @import("../text.zig").decimal;
const encoding = @import("../text.zig").encoding;
const airlock_mod = @import("airlock.testing");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");

const platstat = @import("stat.zig");
const platform = @import("platform.zig");
const disk_names = @import("disk_names.zig");
const input = @import("input.zig");

test {
    _ = platform;
    _ = input;
}
const conduit = @import("conduit");

/// The end-of-operation policy for selected objects and checkout.
pub const Durability = enum { none, durable };
const airlock = @import("airlock");
const aegis = @import("aegis");
const reactor = @import("reactor");
const order = @import("../text.zig").order;

/// A directory handle with its one owner, which closes it once: what an
/// opener hands its caller, and what a struct keeping a handle open holds.
/// Each is aegis's owner type of that handle, so a handle relic hands back
/// passes to any package (conduit's, reactor's) as the same type.
pub const OwnedDir = aegis.own.Dir;
/// A file handle with its one owner, as `OwnedDir`.
pub const OwnedFile = aegis.own.File;
/// A connected socket with its one owner, as `OwnedDir`.
pub const OwnedStream = aegis.own.Stream;
/// A listening socket with its one owner, as `OwnedDir`.
pub const OwnedServer = aegis.own.Server;

/// A requested durability level was refused by the filesystem.
pub const SyncError = airlock.DirSyncError || airlock.SyncPathError || error{LevelUnavailable};

/// Where airlock makes each raw sync: on a reactor runtime's `sync` lane for a
/// task of one, which a flush of the disk would otherwise keep from its other
/// tasks, and on the calling thread anywhere else. It holds no state.
var sync_lane = reactor.syncLaneFor(airlock.Blocking);

fn syncFileLevel(io: Io, file: Io.File, level: airlock.Level) SyncError!void {
    const reached = try airlock.syncFile(io, file, .{ .level = level, .blocking = &sync_lane });
    if (!reached.atLeast(level)) return error.LevelUnavailable;
}

pub const FileSyncOptions = struct { policy: Sync = .per_file };

/// Sync an open descriptor under relic's policy, refusing a weaker level.
/// Batch writes request ordering; the operation's final barrier requests data.
pub fn syncFile(io: Io, file: Io.File, options: FileSyncOptions) SyncError!void {
    switch (options.policy) {
        .none => {},
        .batch, .ordered => try syncFileLevel(io, file, .ordered),
        .per_file => try syncFileLevel(io, file, .data),
    }
}

pub fn syncDirectory(io: Io, dir: Io.Dir, path: []const u8) SyncError!void {
    // A directory opened to be synced is opened for reading: Linux opens a plain
    // directory handle `O_PATH`, which fsync refuses, so the sync would be one
    // refused call and a reopen.
    const opened = try dir.openDir(io, path, .{ .iterate = true });
    defer opened.close(io);
    try syncDir(io, opened);
}

/// A file or a directory, as `sub_path` below `dir`.
pub const Named = struct { dir: aegis.own.Unowned(Io.Dir), sub_path: []const u8 };

/// Errors from `syncAll`.
pub const SyncAllError = airlock.Pending.CommitError || airlock.SyncPathError || airlock.DirSyncError || Io.File.StatError || Allocator.Error || error{LevelUnavailable};

/// Make `files` and the names changed in `directories` durable together:
/// each file is synced, the device is flushed once per volume, and each
/// directory once, where `files.len + directories.len` separate syncs would
/// flush the device each time. A filesystem that cannot keep that is
/// `error.LevelUnavailable`. The paths are borrowed until it returns.
pub fn syncAll(gpa: Allocator, io: Io, files: []const Named, directories: []const Named) SyncAllError!void {
    if (files.len + directories.len == 0) return;
    const slots = try gpa.alloc(airlock.Batch.Slot, files.len + directories.len);
    defer gpa.free(slots);
    var batch: airlock.Batch = .init(slots);
    defer batch.reset(io);
    // A slot for each file and each directory: every add has its room.
    for (files) |file| batch.addPath(file.dir.get(), file.sub_path);
    for (directories) |directory| batch.addDirPath(directory.dir.get(), directory.sub_path);
    _ = try batch.commitOrRefuse(io, .{ .level = .data, .blocking = &sync_lane });
}

/// How hard one file is pushed towards the disk. airlock does the syncing
/// and says what the filesystem reached; a level the filesystem cannot keep
/// is `error.LevelUnavailable`, never a weaker promise kept in silence.
/// Which writes are synced, and how, is `Fsync`: git's `core.fsync` and
/// `core.fsyncMethod`.
pub const Sync = enum {
    /// Write and rename. The operating system decides when the bytes land.
    none,
    /// Order each file's bytes before its name appears, and nothing more:
    /// after a power cut the old file or the whole new one, never a torn
    /// one. git's `core.fsyncMethod = writeout-only` promises less; this is
    /// the cheapest level that makes a promise at all.
    ordered,
    /// Order each file's bytes before its name appears, and leave the end of
    /// the batch to make them durable, once for the directories that
    /// received them rather than once per file (`Odb.syncBatch`). This is
    /// git's `core.fsyncMethod = batch`, and where git leaves the barrier to
    /// a throwaway file, airlock flushes the volume.
    batch,
    /// Make each file durable before its name appears, as git's
    /// `core.fsyncMethod = fsync` does; the name itself is the directory's
    /// to make durable, which a lock asks for with `sync_directory`.
    per_file,
};

/// Which of a repository's files are synced, and how: git's `core.fsync`,
/// `core.fsyncMethod` and `core.fsyncObjectFiles`, read as git reads them.
pub const Fsync = struct {
    components: std.EnumSet(Component),
    method: Method = .fsync,
    /// `core.fsyncObjectFiles`: loose objects are synced whatever
    /// `components` says, one by one unless `components` names them.
    object_files: bool = false,

    /// What git names the files it may sync.
    pub const Component = enum { loose_object, pack, pack_metadata, commit_graph, index, reference };

    /// `core.fsyncMethod`.
    pub const Method = enum { fsync, writeout_only, batch };

    /// git's when nothing is set: packs, their metadata and the
    /// commit-graph (`FSYNC_COMPONENTS_DEFAULT`), and on Windows the loose
    /// objects, by a `core.fsyncObjectFiles` that is on unless it is set off.
    pub const git_default: Fsync = gitDefault(builtin.target.os.tag);
    /// relic's when nothing is set: git's, and the references and the index
    /// besides, which git leaves unsynced and whose loss is the one the
    /// field reports (an empty ref, a truncated index).
    pub const default: Fsync = .{
        .components = git_default.components.unionWith(.initMany(&.{ .index, .reference })),
        .object_files = git_default.object_files,
    };
    /// Nothing synced.
    pub const off: Fsync = .{ .components = .empty };

    /// `git_default` on `os`: git's `compat/mingw.c` sets
    /// `fsync_object_files` as it starts.
    fn gitDefault(os: std.Target.Os.Tag) Fsync {
        return .{ .components = .initMany(&.{ .pack, .pack_metadata, .commit_graph }), .object_files = os == .windows };
    }

    /// The names `core.fsync` takes, each with what it stands for.
    const names = [_]struct { []const u8, []const Component }{
        .{ "loose-object", &.{.loose_object} },
        .{ "pack", &.{.pack} },
        .{ "pack-metadata", &.{.pack_metadata} },
        .{ "commit-graph", &.{.commit_graph} },
        .{ "index", &.{.index} },
        .{ "reference", &.{.reference} },
        .{ "objects", &.{ .loose_object, .pack } },
        .{ "derived-metadata", &.{ .pack_metadata, .commit_graph } },
        .{ "committed", &.{ .loose_object, .pack, .reference } },
        .{ "added", &.{ .loose_object, .pack, .reference, .index } },
        .{ "all", &.{ .loose_object, .pack, .reference, .index, .pack_metadata, .commit_graph } },
    };

    /// `core.fsync`'s value over git's default for the system, as git's
    /// `parse_fsync_components` reads it: comma-separated names, a `-`
    /// before one taking it away from the default (never from what the value
    /// itself adds), `none` (as the last word) starting from
    /// nothing. A word selects every name it begins, as git compares only
    /// its length (`pack` is `pack` and `pack-metadata`); one that begins no
    /// name is ignored, as git ignores it after a warning.
    pub fn parseComponents(value: []const u8) std.EnumSet(Component) {
        return componentsOn(builtin.target.os.tag, value);
    }

    fn componentsOn(os: std.Target.Os.Tag, value: []const u8) std.EnumSet(Component) {
        // `FSYNC_COMPONENTS_PLATFORM_DEFAULT`, where the value starts: with
        // the loose objects on Windows.
        var current = gitDefault(os).components;
        if (os == .windows) current.insert(.loose_object);
        var positive: std.EnumSet(Component) = .empty;
        var negative: std.EnumSet(Component) = .empty;
        var rest = value;
        while (true) {
            const skip = std.mem.findNone(u8, rest, ", \t\n\r") orelse rest.len;
            rest = rest[skip..];
            const end = std.mem.findScalar(u8, rest, ',') orelse rest.len;
            // git compares the whole rest of the value with `none`.
            if (std.mem.eql(u8, rest, "none")) {
                current = .empty;
            } else {
                var word = rest[0..end];
                const negated = word.len != 0 and word[0] == '-';
                if (negated) word = word[1..];
                if (word.len == 0) break;
                for (names) |entry| {
                    if (!std.mem.startsWith(u8, entry[0], word)) continue;
                    for (entry[1]) |c| if (negated) negative.insert(c) else positive.insert(c);
                }
            }
            if (end == rest.len) break;
            rest = rest[end..];
        }
        return current.differenceWith(negative).unionWith(positive);
    }

    /// `core.fsyncMethod`'s value; `null` for one git ignores.
    pub fn parseMethod(value: []const u8) ?Method {
        if (std.mem.eql(u8, value, "fsync")) return .fsync;
        if (std.mem.eql(u8, value, "writeout-only")) return .writeout_only;
        if (std.mem.eql(u8, value, "batch")) return .batch;
        return null;
    }

    /// How a file of `component` is synced. `batch` is git's for loose
    /// objects alone; the rest are synced one by one under it, as git
    /// syncs them.
    ///
    /// A loose object `components` leaves out is still synced under
    /// `object_files`, as git's `close_loose_object` does: it batches only
    /// when `core.fsync` names `loose-object` (`batch_fsync_enabled`), and
    /// otherwise calls `fsync_or_die`, whose `maybe_fsync` writes out alone
    /// under `writeout-only` and flushes the hardware under `fsync` and
    /// `batch` alike.
    pub fn sync(f: Fsync, component: Component) Sync {
        if (!f.components.contains(component)) {
            if (component != .loose_object or !f.object_files) return .none;
            return switch (f.method) {
                .writeout_only => .ordered,
                .fsync, .batch => .per_file,
            };
        }
        return switch (f.method) {
            .fsync => .per_file,
            .writeout_only => .ordered,
            .batch => if (component == .loose_object) .batch else .per_file,
        };
    }
};

test "core.fsync is read as git reads it" {
    const testing = std.testing;
    const C = Fsync.Component;
    const set = struct {
        fn of(items: []const C) std.EnumSet(C) {
            return .initMany(items);
        }
    }.of;
    const linux = struct {
        fn of(value: []const u8) std.EnumSet(C) {
            return Fsync.componentsOn(.linux, value);
        }
    };
    try testing.expect(linux.of("").eql(Fsync.gitDefault(.linux).components));
    try testing.expect(linux.of("reference").eql(set(&.{ .pack, .pack_metadata, .commit_graph, .reference })));
    try testing.expect(linux.of("-pack-metadata, index").eql(set(&.{ .pack, .commit_graph, .index })));
    // `pack` begins `pack-metadata` too; `commit` begins `commit-graph` and `committed`.
    try testing.expect(linux.of("-pack").eql(set(&.{.commit_graph})));
    try testing.expect(linux.of("-pack,commit").eql(set(&.{ .commit_graph, .loose_object, .pack, .reference })));
    try testing.expect(linux.of("none").eql(set(&.{})));
    try testing.expect(linux.of("reference,none").eql(set(&.{.reference})));
    // `none` before another word is a word that begins no name.
    try testing.expect(linux.of("none,reference").eql(set(&.{ .pack, .pack_metadata, .commit_graph, .reference })));
    // A `-` takes from the default, never from what the value adds.
    try testing.expect(linux.of("all,-loose-object").eql(.full));
    try testing.expect(linux.of("-commit-graph,index").eql(set(&.{ .pack, .pack_metadata, .index })));
    try testing.expect(linux.of("bogus").eql(Fsync.gitDefault(.linux).components));
    // On Windows loose objects are in what a value starts from, and synced
    // without one: `none` and `-loose-object` leave that to
    // `core.fsyncObjectFiles`.
    try testing.expect(Fsync.componentsOn(.windows, "").eql(set(&.{ .loose_object, .pack, .pack_metadata, .commit_graph })));
    try testing.expect(Fsync.componentsOn(.windows, "-loose-object").eql(Fsync.gitDefault(.windows).components));
    try testing.expect(Fsync.componentsOn(.windows, "none").eql(set(&.{})));
    try expect.equal(Sync.per_file, Fsync.gitDefault(.windows).sync(.loose_object));
    try expect.equal(Sync.none, Fsync.gitDefault(.linux).sync(.loose_object));
    try expect.equal(Sync.none, Fsync.gitDefault(.macos).sync(.loose_object));
    try expect.equal(Fsync.Method.writeout_only, Fsync.parseMethod("writeout-only").?);
    try expect.equal(@as(?Fsync.Method, null), Fsync.parseMethod("Fsync"));
    const batch: Fsync = .{ .components = set(&.{ .loose_object, .reference }), .method = .batch };
    try expect.equal(Sync.batch, batch.sync(.loose_object));
    try expect.equal(Sync.per_file, batch.sync(.reference));
    try expect.equal(Sync.none, batch.sync(.index));
    try expect.equal(Sync.ordered, (Fsync{ .components = set(&.{.pack}), .method = .writeout_only }).sync(.pack));
    // core.fsyncObjectFiles syncs loose objects by the method, batched only
    // when core.fsync names them, as git's close_loose_object does.
    const objects: Fsync = Fsync.gitDefault(.windows);
    try expect.equal(Sync.per_file, objects.sync(.loose_object));
    try expect.equal(Sync.ordered, (Fsync{ .components = objects.components, .method = .writeout_only, .object_files = true }).sync(.loose_object));
    try expect.equal(Sync.per_file, (Fsync{ .components = objects.components, .method = .batch, .object_files = true }).sync(.loose_object));
    try expect.equal(Sync.batch, (Fsync{ .components = set(&.{.loose_object}), .method = .batch, .object_files = true }).sync(.loose_object));
    try expect.equal(Sync.none, (Fsync{ .components = .empty, .method = .batch, .object_files = true }).sync(.index));
}

/// The nanoseconds in a second, which is the coarsest `Resolution` and what
/// a nanosecond field counts within.
const second_ns: u64 = aegis.units.Unit.second.nanoseconds();

/// How fine a modification time a filesystem records.
///
/// The old assumption here was that a nanosecond reported is a nanosecond
/// kept. It is not: APFS and ext4 keep nanoseconds, HFS+ and most network
/// filesystems keep whole seconds, and several keep something between. Both
/// ends of that are wrong to assume. Believing nanoseconds a filesystem does
/// not keep makes every entry look changed; ignoring nanoseconds a
/// filesystem does keep throws away the precision that tells a rewritten
/// file from an untouched one inside the same second.
///
/// So it is measured, once, where the file being compared lives.
pub const Resolution = struct {
    /// The smallest unit every modification time seen was a multiple of.
    /// One means every nanosecond is kept.
    ns: u64 = 1,
    /// Whether this was measured or assumed. An unmeasured resolution is
    /// what a directory nothing could be written into leaves behind.
    measured: bool = false,

    /// Every nanosecond kept, which is what this package assumed before it
    /// measured.
    pub const nanosecond: Resolution = .{ .ns = 1 };
    /// Whole seconds only, which is what a filesystem that reports zero
    /// nanoseconds has.
    pub const second: Resolution = .{ .ns = second_ns };

    /// Whether the filesystem keeps anything below a second.
    pub fn hasSubsecond(r: Resolution) bool {
        return r.ns < second_ns;
    }

    /// Two nanosecond fields, as the filesystem can tell them apart.
    fn sameSubsecond(r: Resolution, a: u32, b: u32) bool {
        if (!r.hasSubsecond()) return true;
        return a / r.ns == b / r.ns;
    }
};

/// Measure how fine a modification time `dir`'s filesystem records.
///
/// One file is created there, written to three times, and stat'd after each
/// write; the answer is the largest power of ten that divides every
/// nanosecond field reported, capped at a second. A filesystem that keeps
/// whole seconds reports zero every time and is a second; one that keeps
/// milliseconds reports multiples of a million; one that keeps nanoseconds
/// reports three values whose only common divisor is one.
///
/// Three samples is what makes the answer trustworthy: a filesystem that
/// keeps nanoseconds would have to report three times that are all multiples
/// of the same round number for this to say otherwise.
///
/// A directory nothing can be written into gives `Resolution.nanosecond`
/// with `measured` false, which is the assumption this replaces and the
/// lenient answer of the two. A cancel is returned, never taken for a
/// sample not taken.
pub fn probeTimestampResolution(io: Io, dir: Io.Dir) Io.Cancelable!Resolution {
    var name_buf: [64]u8 = undefined;
    const name = tempName(io, &name_buf, "relic_tres_");
    // The handle is opened for reading as well as writing because the stat
    // below is taken through it: Windows grants a write-only handle no right
    // to read the file's attributes, so `stat` there is `AccessDenied` and
    // the measurement never happens.
    const file = dir.createFile(io, name, .{ .exclusive = true, .read = true }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return .nanosecond,
    };
    defer {
        file.close(io);
        // Best effort, the granularity being measured. One the system will
        // not let go stays: nothing else removes it, and nothing reads it.
        removeLeftover(io, dir, name);
    }

    var divisor: u64 = 0;
    var samples: u8 = 0;
    for (0..3) |_| {
        file.writeStreamingAll(io, "relic") catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => break,
        };
        // Windows does not put a write's time on the file while the handle
        // that made it is still open: without this every sample would be the
        // time the file was created and the answer would be of nothing.
        // A write whose time cannot be put on the file is a sample not taken.
        if (builtin.target.os.tag == .windows) syncFile(io, file, .{ .policy = .per_file }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => break,
        };
        const s = file.stat(io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => break,
        };
        const nsec: u64 = Stat.splitNsec(s.mtime);
        // A zero is divisible by anything: it narrows nothing, and gcd
        // takes no pair of zeros.
        if (nsec != 0) divisor = std.math.gcd(divisor, nsec);
        samples += 1;
    }
    if (samples == 0) return .nanosecond;
    // Every sample reported zero: the filesystem keeps seconds and nothing
    // below them. That is a measurement and not an assumption, so it says so.
    if (divisor == 0) return .{ .ns = second_ns, .measured = true };

    var unit: u64 = second_ns;
    while (unit > 1 and divisor % unit != 0) unit /= 10;
    // A power of ten no coarser than a second, which is what a stat
    // comparison rounds a nanosecond field down to.
    aegis.assert.invariant(second_ns % unit == 0, "a resolution is a power of ten of nanoseconds within a second");
    return .{ .ns = unit, .measured = true };
}

/// The fields git's index carries about a file, and the ones a stat shortcut
/// compares.
pub const Stat = struct {
    ctime_sec: u32 = 0,
    ctime_nsec: u32 = 0,
    mtime_sec: u32 = 0,
    mtime_nsec: u32 = 0,
    dev: u32 = 0,
    ino: u32 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    /// The length modulo 2^32, which is the width the index has, but 2^31
    /// for a file of a whole number of 4 GiB: git's `munge_st_size`. Zero is
    /// an empty file's, or an entry's whose content has to be read.
    size: u32 = 0,

    /// All zeros — the stat of an entry whose file has not been looked at,
    /// which is what `git update-index --cacheinfo` leaves behind.
    pub const none: Stat = .{};

    /// Take the fields `std.Io` reports, and the three it does not from the
    /// platform.
    pub fn fromIo(s: Io.File.Stat, extra: platstat.Extra) Stat {
        return fromParts(
            s.mtime,
            s.ctime,
            inodeBits(s.inode),
            s.size,
            extra,
        );
    }

    /// The inode as 64 bits: Windows' signed file id by its bits, a POSIX
    /// one as it is. An unsigned inode past 2^63, which some file systems
    /// hand out, does not fit a signed one.
    fn inodeBits(inode: Io.File.INode) u64 {
        return switch (@typeInfo(Io.File.INode).int.signedness) {
            .signed => @bitCast(@as(i64, inode)),
            .unsigned => inode,
        };
    }

    /// Take every field from one platform stat.
    pub fn fromFull(f: platstat.Full) Stat {
        return fromParts(f.mtime, f.ctime, f.inode, f.size, f.extra);
    }

    fn fromParts(mtime: Io.Timestamp, ctime: Io.Timestamp, inode: u64, size: u64, extra: platstat.Extra) Stat {
        return .{
            .ctime_sec = splitSec(ctime),
            .ctime_nsec = splitNsec(ctime),
            .mtime_sec = splitSec(mtime),
            .mtime_nsec = splitNsec(mtime),
            .dev = extra.dev,
            .ino = @truncate(inode),
            .uid = extra.uid,
            .gid = extra.gid,
            .size = indexSize(size),
        };
    }

    /// A length as the index keeps it: git's `munge_st_size`.
    fn indexSize(length: u64) u32 {
        const low: u32 = @truncate(length);
        return if (low == 0 and length != 0) 1 << 31 else low;
    }

    /// How much of a stat to believe.
    ///
    /// git's `core.checkStat`, with the same two values and the same
    /// meaning. `full` is git's default on every platform but Windows.
    pub const Check = enum {
        /// Modification time, size, and the inode, owner and device where
        /// both sides report them.
        full,
        /// Modification time and size only. What to use on a filesystem
        /// whose inode numbers or owners are not stable.
        minimal,
    };

    /// How a cached stat is compared with the one on the disk.
    pub const Compare = struct {
        /// `core.checkStat`.
        check: Check = .full,
        /// `core.trustCtime`: compare the status-change time too, under a
        /// `full` check, as git does by default.
        trust_ctime: bool = true,
        /// How fine a time the filesystem keeps.
        resolution: Resolution,
    };

    /// Whether a cached stat still describes the file on the disk: git's
    /// `match_stat_data`. The status-change time counts only under
    /// `core.trustCtime` with a full check, as in git; a machine whose
    /// indexer changes it without the content changing turns it off.
    ///
    /// `resolution` is how fine a modification time the filesystem keeps,
    /// which decides how much of the nanosecond field means anything. A
    /// recorded zero on either side is still treated as "no nanoseconds
    /// here", because that is what an index written by an implementation
    /// without them looks like and re-hashing a whole working tree over it
    /// would be a poor trade.
    pub fn matches(cached: Stat, current: Stat, compare: Compare) bool {
        const resolution = compare.resolution;
        if (cached.mtime_sec != current.mtime_sec) return false;
        if (cached.mtime_nsec != 0 and current.mtime_nsec != 0 and
            !resolution.sameSubsecond(cached.mtime_nsec, current.mtime_nsec)) return false;
        if (compare.trust_ctime and compare.check == .full) {
            if (cached.ctime_sec != current.ctime_sec) return false;
            if (cached.ctime_nsec != 0 and current.ctime_nsec != 0 and
                !resolution.sameSubsecond(cached.ctime_nsec, current.ctime_nsec)) return false;
        }
        if (cached.size != current.size) return false;
        if (compare.check == .minimal) return true;
        if (cached.ino != 0 and current.ino != 0 and cached.ino != current.ino) return false;
        if (cached.uid != current.uid or cached.gid != current.gid) return false;
        // `st_dev` is deliberately not compared. git leaves it out of the
        // default comparison too, because it changes under a caller on a
        // network filesystem without anything about the file changing.
        return true;
    }

    const WholeSeconds = aegis.units.Instant(.real, .second, i96);

    // git's index keeps a time as its whole seconds and the nanoseconds
    // within them: the one place a time is split so.
    fn splitSec(t: Io.Timestamp) u32 {
        const whole = WholeSeconds.fromTimestamp(t, .down);
        if (whole.compare(.fromRaw(0)) == .lt) return 0;
        // 32 bits of it, as git's `(unsigned int)` keeps: the seconds past
        // the start of their span of 2^32.
        const span_start = whole.floor(.fromRaw(1 << 32));
        const within = span_start.saturatingDurationTo(whole).convert(.second, u32, .exact) catch
            aegis.assert.never("seconds within a span of 2^32 hold in 32 bits");
        return within.raw();
    }

    const Nanoseconds = aegis.units.Instant(.real, .nanosecond, i96);

    /// The nanoseconds `t` is past the start of its second, below a
    /// billion and so within the index's 32 bits.
    fn splitNsec(t: Io.Timestamp) u32 {
        const at = Nanoseconds.fromTimestamp(t, .exact);
        const second_start = at.floor(.fromRaw(second_ns));
        const within = second_start.saturatingDurationTo(at).convert(.nanosecond, u32, .exact) catch
            aegis.assert.never("the nanoseconds within a second are below a billion");
        return within.raw();
    }
};

/// What a path on the disk turned out to be.
pub const Entry = struct {
    /// What the index records of it, its length among it modulo 2^32.
    stat: Stat,
    /// Its length in full, as git's `st_size`: what decides how a file is
    /// read and stored (`core.bigFileThreshold`), where `stat.size` is the
    /// index's.
    size: u64,
    kind: Io.File.Kind,
    /// Whether the owner's execute bit is set. Always false where the
    /// filesystem has no executable bit, in which case the index's mode is
    /// preserved rather than invented.
    executable: bool,
};

/// Errors from looking at a path.
pub const StatError = airlock.StatError;

/// What `sub_path` is, or `null` if it is not there.
///
/// Symlinks are not followed: a symlink is a symlink, which is what a tree
/// entry with mode 120000 means.
///
/// One call where the platform reports all of it, two where it does not. A
/// walk over a working tree asks this once per entry, so the difference is a
/// syscall per file.
pub fn statAt(io: Io, dir: Io.Dir, sub_path: []const u8) Self.StatError!?Entry {
    return entryOf(platstat.full(io, dir, sub_path));
}

/// The entry a scan of `dir` (`airlock.scan`) found at `name`, as git takes
/// it; `null` if it went away since.
pub fn scannedEntry(io: Io, dir: Io.Dir, name: []const u8, stat: airlock.Stat) Self.StatError!?Entry {
    return entryOf(platstat.ofStat(io, dir, name, stat));
}

fn entryOf(result: platstat.FullResult) Self.StatError!?Entry {
    switch (result) {
        .absent => return null,
        .found => |f| return .{
            .stat = .fromFull(f),
            .size = f.size,
            .kind = f.kind,
            .executable = f.mode & 0o100 != 0,
        },
        .failed => |e| return e,
    }
}

/// The longest name a directory gives, in bytes: macOS's `d_name`, which
/// holds HFS+'s 255 UTF-16 units in UTF-8, and more than any other
/// platform's.
pub const name_max = 1024;

/// `name`, as a directory spelled it, under the name git reads it by: on
/// macOS under `core.precomposeUnicode` (`precompose`), composed as git's
/// `readdir` composes it (`text.encoding.precompose`); `name` itself
/// otherwise. The result is `name` or in `buffer`.
pub fn readName(name: []const u8, precompose: bool, buffer: *[name_max]u8) []const u8 {
    if (!precompose or name.len > buffer.len) return name;
    return encoding.precompose(name, buffer[0..name.len]) orelse name;
}

/// A directory's entries under the names git reads them by (`readName`):
/// what git's `opendir` and `readdir` give, which on macOS compose a
/// decomposed name under `core.precomposeUnicode`. Every name read from
/// the working tree's directories, the loose refs and the worktree ids
/// comes through this or through `worktree.dir_scan`, so a name means the
/// same in the index, in a ref and on the disk.
pub const Names = struct {
    iterator: Io.Dir.Iterator,
    precompose: bool,
    buffer: [name_max]u8 = undefined,

    /// Read `dir`, opened to iterate, composing names when `precompose`.
    pub fn init(dir: Io.Dir, precompose: bool) Names {
        return .{ .iterator = dir.iterate(), .precompose = precompose };
    }

    /// The next entry, its name valid until the next call; `.` and `..`
    /// are never given. Its kind is the entry's own, a link a link: where
    /// the filesystem lists names without their kinds (an NFS or FUSE
    /// mount, XFS made without `ftype`) the entry is asked for it, as git's
    /// `get_dtype` asks, and one gone since is passed over.
    pub fn next(names: *Names, io: Io) (Io.Dir.Iterator.Error || Io.Dir.StatFileError)!?Io.Dir.Entry {
        while (try names.iterator.next(io)) |entry| {
            const kind = if (entry.kind != .unknown) entry.kind else blk: {
                const stat = names.iterator.reader.dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    else => |e| return e,
                };
                break :blk stat.kind;
            };
            return .{ .name = readName(entry.name, names.precompose, &names.buffer), .kind = kind, .inode = entry.inode };
        }
        return null;
    }
};

/// Whether `sub_path` is there, as git's `stat(path) == 0` says, links
/// followed: a name that is not there is `false`, and a stat failing any
/// other way, a name on the way that is not a directory among them, is the
/// error git sees (`airlock.stat`, which tells ENOTDIR apart where std's
/// macOS stat does not).
pub fn existsFollowing(io: Io, dir: Io.Dir, sub_path: []const u8) Self.StatError!bool {
    _ = statFollowing(io, dir, sub_path) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    return true;
}

/// What `statFollowing` reports.
pub const Followed = airlock.Stat;

/// git's `stat(path)`, links followed, for a name that comes from outside: a
/// ref's, a setting's, an argument's. One too long for the filesystem is
/// `error.NameTooLong` on every system, where std's `Dir.statFile` takes a
/// component of 256 bytes or more for the caller's bug on Linux and panics.
/// A name a listing of `dir` gave, or a fixed one, can go to either.
pub fn statFollowing(io: Io, dir: Io.Dir, sub_path: []const u8) Self.StatError!Followed {
    if (disk_names.tooLong(sub_path)) return error.NameTooLong;
    return airlock.stat(io, dir, sub_path, .{ .follow_symlinks = true });
}

/// What `sub_path` is now, for telling whether it changed since it was last
/// looked at, as git's `stat_validity` does, a symbolic link followed to the
/// file a lock on it replaces: the index's stat, with the
/// platform's own file id as its inode where the index keeps none
/// (Windows), so a file replaced by a rename reads as changed even where
/// Windows carries the old creation time over to the new file.
pub fn validityAt(io: Io, dir: Io.Dir, sub_path: []const u8) Self.StatError!?Stat {
    switch (platstat.followed(io, dir, sub_path)) {
        .absent => return null,
        .found => |f| {
            var stat: Stat = .fromFull(f);
            stat.ino = @truncate(f.file_id);
            return stat;
        },
        .failed => |e| return e,
    }
}

/// Where `dir` is, absolute and every link resolved, as git's
/// `strbuf_realpath` names it, in `buffer`. On Windows that is
/// `/`-separated, as Git for Windows' is (`D:/a/tree`), which is how git
/// writes a path into a file (`objects/info/alternates`, a `gitdir`) and
/// compares one; on a POSIX filesystem a backslash is a character of a name
/// and is left as it is.
pub fn realPath(io: Io, dir: Io.Dir, buffer: []u8) Io.Dir.RealPathError![]u8 {
    const path = buffer[0..try dir.realPath(io, buffer)];
    if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, path, '\\', '/');
    return path;
}

/// `realPath` of `sub_path` in `dir`.
pub fn realPathFile(io: Io, dir: Io.Dir, sub_path: []const u8, buffer: []u8) Io.Dir.RealPathFileError![]u8 {
    if (disk_names.tooLong(sub_path)) return error.NameTooLong;
    const path = buffer[0..try dir.realPathFile(io, sub_path, buffer)];
    if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, path, '\\', '/');
    return path;
}

/// `realPath` of `sub_path` in `dir`, `gpa`'s.
pub fn realPathAlloc(gpa: Allocator, io: Io, dir: Io.Dir, sub_path: []const u8) Io.Dir.RealPathFileAllocError![:0]u8 {
    if (disk_names.tooLong(sub_path)) return error.NameTooLong;
    const path = try dir.realPathFileAlloc(io, sub_path, gpa);
    if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, path, '\\', '/');
    return path;
}

/// Whether `a_path` in `a` and `b_path` in `b` are one file: the same file
/// on the same device, by the platform's identity rather than the index's,
/// which has no inode on Windows. `false` when either cannot be looked at;
/// a cancel is returned.
pub fn sameFile(io: Io, a: Io.Dir, a_path: []const u8, b: Io.Dir, b_path: []const u8) Io.Cancelable!bool {
    const fa = (try identity(io, a, a_path)) orelse return false;
    const fb = (try identity(io, b, b_path)) orelse return false;
    return fa.id == fb.id and fa.device == fb.device;
}

fn identity(io: Io, dir: Io.Dir, sub_path: []const u8) Io.Cancelable!?struct { id: u64, device: u64 } {
    return switch (platstat.full(io, dir, sub_path)) {
        .found => |f| .{ .id = f.file_id, .device = f.device },
        .absent => null,
        .failed => |err| if (err == error.Canceled) error.Canceled else null,
    };
}

/// Whether a permission set has the owner's execute bit.
///
/// Only the owner's bit counts, which is what git compares.
pub fn isExecutable(p: Io.File.Permissions) bool {
    if (!@TypeOf(p).has_executable_bit) return false;
    return p.toMode() & 0o100 != 0;
}

/// The process's umask, as git reads it for `tar.umask=user`: set to zero
/// and put back at once, the only way POSIX gives to read it, so a file
/// another thread creates in that moment is made without it. Reads take
/// turns, so the umask put back is the process's. Windows has no umask, and
/// git there reads zero.
pub fn processUmask() u32 {
    return platform.processUmask();
}

/// Let whoever may read the file at `sub_path` run it too, or nobody: its
/// other permissions stay. Nothing where the platform has no executable bit.
pub fn setExecutable(io: Io, dir: Io.Dir, sub_path: []const u8, executable: bool) (Self.StatError || Io.Dir.SetFilePermissionsError)!void {
    if (!Io.File.Permissions.has_executable_bit) return;
    const now = (try permissionsAt(io, dir, sub_path)) orelse return error.FileNotFound;
    const mode = now.permissions.toMode();
    return setFilePermissions(io, dir, sub_path, .fromMode(if (executable) mode | ((mode & 0o444) >> 2) else mode & ~@as(std.posix.mode_t, 0o111)));
}

/// The permissions a blob's mode asks for: 0o777 when executable, 0o666
/// otherwise, before the process umask — which is what git creates files
/// with. Where the platform has no executable bit this is the default and
/// the index's mode is what carries the truth.
pub fn permissionsFor(executable: bool) Io.File.Permissions {
    if (!Io.File.Permissions.has_executable_bit) return .default_file;
    return @fromBackingInt(@intCast(@as(std.posix.mode_t, if (executable) 0o777 else 0o666)));
}

/// `fsync` on a directory, so a name that was created or renamed is durable.
///
/// A handle that cannot be synced, Linux's `O_PATH` one, is reopened by
/// airlock.
pub fn syncDir(io: Io, dir: Io.Dir) SyncError!void {
    const reached = try airlock.syncDir(io, dir, .{ .level = .data, .blocking = &sync_lane });
    if (!reached.atLeast(.data)) return error.LevelUnavailable;
}

/// What to do when the lock is already held.
pub const OnContention = union(enum) {
    /// Return `error.LockHeld` at once. What a caller that has something
    /// better to do wants.
    fail,
    /// Retry with a quadratic backoff starting at one millisecond and capped
    /// at a thousandfold, each wait spread a quarter either way, for up to
    /// this long in total, counted in whole milliseconds as git counts it.
    /// git's own constants; `Io.Duration.max` waits as long as there is.
    wait: Io.Duration,
};

/// Errors from taking a lock: airlock's. `error.LockHeld` is `<path>.lock`
/// already there: another writer, possibly a running git, holds it. It is
/// never removed on your behalf; `staleReport` says what can be found out
/// about the holder. `error.OwnerNotKept` never comes: relic asks airlock to
/// keep no file's owner.
pub const LockError = airlock.LockError;

/// A write to a lock: the file's own error, which a writer's
/// `error.WriteFailed` stands for, or that when the file kept none.
pub const WriteError = Io.Writer.Error || Io.File.Writer.Error;

/// Errors from finishing a lock. `error.LockLost` is a closed lock's
/// (`LockFile.close`): the file at `<path>.lock` is no longer the one this
/// lock made, and is left as it is, with nothing replaced.
pub const CommitError = WriteError || SyncError || Io.Dir.RenameError || Io.Dir.DeleteFileError || Io.Dir.OpenError || Io.File.SetLengthError || airlock.Lock.CommitError || airlock.Lock.CloseError;

/// git's lock file: `<path>.lock`, created with `O_CREAT|O_EXCL`, written,
/// made durable as the policy asks, and renamed over `<path>`. The protocol
/// is airlock's `Lock` (git's backoff, `core.lockfilePid`'s holder file, the
/// commit and the release); relic's policy is around it: `Sync` and
/// `sync_directory`, and `core.sharedRepository`'s permissions.
///
/// A reader of `<path>` sees either the old file or the new one and never
/// blocks. If this process dies the lock stays on the disk, exactly as git's
/// does, and the next writer reports it rather than removing it.
pub const LockFile = struct {
    pub const Error = ErrorNamespace.Error;

    /// The lock, airlock's: `<target>.lock`, and its holder file when asked.
    lock: airlock.Lock,
    /// The directory the lock is in, which the caller keeps open.
    dir: aegis.own.Unowned(Io.Dir),
    /// The name being replaced, relative to `dir` or absolute: the one asked
    /// for, or the file its links end at. A slice of `lock_name`.
    target: []const u8,
    /// `<target>.lock`, owned by this lock.
    lock_name: []u8,
    gpa: Allocator,
    file_writer: Io.File.Writer,
    sync: Sync,
    sync_directory: bool,
    /// How many bytes `settle` last made durable; null before it has.
    settled: ?u64 = null,
    /// Whether `close` let the descriptors go.
    closed: bool = false,
    /// Whether the new bytes are the file. A `commit` that then fails to
    /// sync the directory fails with this set: the rename stands, and only
    /// its surviving a power cut is not known.
    finished: bool = false,

    /// How a lock is taken.
    pub const Options = struct {
        /// What to do when the lock is already held.
        on_contention: OnContention = .fail,
        /// How hard to push the new bytes towards the disk before the
        /// rename: what `Fsync` says for the file's component, and `.none`
        /// for the files git syncs under none (config, state files), as git
        /// writes them. No default, so every lock says which it is.
        sync: Sync,
        /// git's `core.lockfilePid`: while the lock is held,
        /// `<target>~pid.lock` beside it says `pid <n>`, so that a later
        /// writer that meets it -- git or relic -- can say who holds it
        /// (`staleReport`). It goes with the lock. One a crash left is the
        /// new lock's to replace, or to remove when this is false.
        write_pid: bool = false,
        /// Sync the target's parent directory after the commit rename, so
        /// the new name is flushed too. Independent of the file sync policy.
        sync_directory: bool = false,
        /// The permissions `core.sharedRepository` asks for, given to the
        /// lock, and so to the file it becomes, as git's tempfiles get them.
        shared: Shared = .umask,
        /// Where the name is a symbolic link, lock and replace the file it
        /// leads to and keep the link, as git's `lock_file` does: a linked
        /// `config`, `packed-refs` or index is written where it lives, under
        /// the lock every other writer of it takes. False is git's
        /// `LOCK_NO_DEREF`, for a ref: the link itself is replaced.
        follow_links: bool = true,
        /// The lock, and so the file it becomes, its owner's alone from the
        /// moment it is made, as git makes a file under `umask(077)`; where
        /// the file system will not have it so, the lock is not taken.
        /// Nothing where the platform has no permission bits.
        private: bool = false,
    };

    /// The target name, and the caller-owned buffer, borrowed until deinit.
    pub const Inputs = struct { sub_path: []const u8, buffer: []u8 };

    /// Errors from `open`.
    pub const OpenError = LockError || Allocator.Error;

    /// Take `<sub_path>.lock` in `dir`, or the lock of the file `sub_path`
    /// links to (`Options.follow_links`).
    ///
    /// `buffer` is this lock's write buffer and must outlive it.
    pub fn open(
        gpa: Allocator,
        io: Io,
        dir: Io.Dir,
        inputs: Inputs,
        options: Options,
    ) OpenError!LockFile {
        var end_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        const end = if (options.follow_links) try linkEnd(io, dir, inputs.sub_path, &end_buffer) else inputs.sub_path;
        if (disk_names.tooLong(end)) return error.NameTooLong;
        const lock_name = try gpa.print("{s}.lock", .{end});
        errdefer gpa.free(lock_name);
        const sub_path = lock_name[0..end.len];

        var lock = try airlock.lock(io, dir, sub_path, .{
            .contention = switch (options.on_contention) {
                .fail => .fail,
                .wait => |d| .{ .wait = d },
            },
            .holder = if (options.write_pid) .pid_file else .none,
            .mode = if (Io.File.Permissions.has_executable_bit and options.private) .{ .exact = .fromMode(0o600) } else .default,
            .read = true,
        });
        errdefer lock.release(io);
        // A holder file that could not be written (`lock.holder`) is none,
        // the lock taken all the same: git 2.56 says nothing of it either.
        // git's tempfiles, the holder file among them, are given
        // `core.sharedRepository`'s permissions after the create, from the
        // ones the umask left (`adjust_shared_perm`).
        try adjustShared(io, dir, lock_name, options.shared);
        if (lock.holder == .recorded) {
            // airlock wrote the holder file, so its directory's path fit one
            // and its name the other; a link may lead to a path as long as both.
            var pid_buffer: [Io.Dir.max_path_bytes + Io.Dir.max_name_bytes]u8 = undefined;
            const pid_name = std.mem.print(&pid_buffer, "{s}~pid.lock", .{sub_path}) catch
                aegis.assert.never("a held lock's holder file name fits a path");
            try adjustShared(io, dir, pid_name, options.shared);
        }

        const file_writer = lock.file().writer(io, inputs.buffer);
        return .{
            // Its file was lent here: it moves to the lock's address.
            .lock = lock.move(),
            .dir = .of(dir),
            .target = sub_path,
            .lock_name = lock_name,
            .gpa = gpa,
            .file_writer = file_writer,
            .sync = options.sync,
            .sync_directory = options.sync_directory,
        };
    }

    /// The writer the new contents go through, until `close`. It fails as
    /// every writer does, with `error.WriteFailed`; `failure` says why.
    pub fn writer(lock: *LockFile) *Io.Writer {
        aegis.assert.invariant(!lock.closed, "a closed lock is not written to");
        return &lock.file_writer.interface;
    }

    /// What a write through `writer` failed with: for `error.WriteFailed`,
    /// the file's own error, a cancel among them; any other error as it is.
    pub fn failure(lock: *const LockFile, err: anytype) (@TypeOf(err) || Io.File.Writer.Error) {
        if (@as(anyerror, err) == error.WriteFailed) if (lock.file_writer.err) |cause| return cause;
        return err;
    }

    /// `bytes` through `writer`, failing with the file's own error.
    pub fn writeAll(lock: *LockFile, bytes: []const u8) Self.WriteError!void {
        lock.writer().writeAll(bytes) catch |err| return lock.failure(err);
    }

    /// `writer`'s `print`, failing with the file's own error.
    pub fn print(lock: *LockFile, comptime format: []const u8, args: anytype) Self.WriteError!void {
        lock.writer().print(format, args) catch |err| return lock.failure(err);
    }

    /// One byte through `writer`, failing with the file's own error.
    pub fn writeByte(lock: *LockFile, byte: u8) Self.WriteError!void {
        lock.writer().writeByte(byte) catch |err| return lock.failure(err);
    }

    /// Flush, and make the bytes written so far as durable as `commit` makes
    /// them, the target still as it was. A commit that has to be made under
    /// another lock then holds that one for a rename and not for a sync.
    pub fn settle(lock: *LockFile, io: Io) Self.CommitError!void {
        lock.file_writer.interface.flush() catch |err| return lock.failure(err);
        if (lock.settled) |bytes| if (bytes == lock.file_writer.pos) return;
        try syncFile(io, lock.lock.file(), .{ .policy = lock.sync });
        lock.settled = lock.file_writer.pos;
    }

    /// Let go of the lock's descriptors, the file's and its directory's, and
    /// keep the lock: `<target>.lock` alone holds it until `commit` or
    /// `deinit`, which look for it by its name first, so a caller holds as
    /// many as it likes. Once, after the last write: a lock to be committed
    /// is `settle`d before, and what one to be given up holds is nobody's.
    pub fn close(lock: *LockFile, io: Io) Self.CommitError!void {
        // `settle` made the sync the policy asks for.
        _ = try lock.lock.close(io, .{ .level = .none });
        lock.closed = true;
    }

    /// Flush, make durable, close and rename over the target. After this the
    /// lock is gone and the new bytes are the file. After a failure
    /// `finished` says whether they are.
    pub fn commit(lock: *LockFile, io: Io) Self.CommitError!void {
        aegis.assert.invariant(!lock.finished, "a lock is committed once");
        // The lock's own descriptor is synced before the rename, which is the
        // step that prevents every corruption the field reports: an empty
        // ref, a truncated index, a zero-length loose object. A batch differs
        // from a per-file sync in what happens at the end of the batch, not
        // here. A commit that fails before the name is visible leaves the
        // lock to `deinit`, which gives it up.
        try lock.settle(io);
        _ = try lock.lock.commit(io, .{ .level = .none });
        lock.finished = true;
        if (lock.sync_directory) {
            // `target` may be refs/heads/main relative to the repository: it
            // is heads, not the repository directory, that was changed.
            const parent = std.Io.Dir.path.dirname(lock.target) orelse ".";
            const dir = try lock.dir.get().openDir(io, parent, .{ .iterate = true });
            defer dir.close(io);
            try syncDir(io, dir);
        }
    }

    /// Give the lock up, leaving the target as it was. Safe to call after
    /// `commit`, which is what makes `defer lock.deinit(io)` the right shape.
    pub fn deinit(lock: *LockFile, io: Io) void {
        // airlock gives the lock up under cancel protection: a cancel that
        // arrives meanwhile stays for the caller's next point.
        lock.lock.release(io);
        lock.gpa.free(lock.lock_name);
        lock.* = undefined;
    }
};

/// How many links in a row a lock follows: git's `MAXDEPTH`.
const max_link_depth = 5;

/// The file `sub_path` leads to, as git's `resolve_symlink` finds the name to
/// lock: `sub_path` itself where it is no link or nothing, else the end of
/// its links, there or not, in `buffer`; a relative target is taken from the
/// link's directory.
fn linkEnd(io: Io, dir: Io.Dir, sub_path: []const u8, buffer: *[Io.Dir.max_path_bytes]u8) (Io.Cancelable || error{NameTooLong})![]const u8 {
    var path = sub_path;
    var target_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    for (0..max_link_depth) |_| {
        const target = input.linkTarget(io, dir, path, &target_buffer) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            // No link: what taking the lock then meets is its error.
            else => return path,
        };
        const above = if (Io.Dir.path.isAbsolute(target)) 0 else baseStart(path);
        if (above + target.len > buffer.len) return error.NameTooLong;
        @memmove(buffer[0..above], path[0..above]);
        @memcpy(buffer[above..][0..target.len], target);
        path = buffer[0 .. above + target.len];
    }
    return path;
}

/// git for Windows' `core.hideDotFiles`: which of what git makes is given
/// the hidden attribute. Nothing outside Windows.
pub const HideDotFiles = enum {
    /// `false`.
    none,
    /// `true`: every file and directory whose name starts with a dot.
    all,
    /// `dotGitOnly`, the default: `.git` alone, the directory or the file.
    dot_git_only,

    /// git's `needs_hiding`: whether `path`'s last name is one to hide.
    pub fn hides(h: HideDotFiles, path: []const u8) bool {
        if (h == .none) return false;
        const trimmed = std.mem.trimEnd(u8, path, "/\\");
        const start = baseStart(trimmed);
        const name = trimmed[start..];
        return switch (h) {
            .none => false,
            .all => name.len != 0 and name[0] == '.',
            .dot_git_only => std.ascii.eqlIgnoreCase(name, ".git"),
        };
    }
};

/// Give `sub_path` Windows' hidden attribute where `hide` asks for it, as
/// git for Windows' `set_hidden_flag` does after it makes a file or a
/// directory; a failure is said and the file kept. Nothing elsewhere. A
/// cancel that lands here is put back for the task's next cancelation point.
pub fn hideIfAsked(io: Io, dir: Io.Dir, sub_path: []const u8, hide: HideDotFiles) void {
    if (builtin.target.os.tag != .windows or !hide.hides(sub_path)) return;
    const found = (permissionsAt(io, dir, sub_path) catch |err| return attributeFailed(io, "hide", sub_path, err)) orelse return;
    const hidden: u32 = @as(u32, @backingInt(found.permissions)) | 0x2; // FILE_ATTRIBUTE_HIDDEN
    setFilePermissions(io, dir, sub_path, @fromBackingInt(@intCast(hidden))) catch |err|
        attributeFailed(io, "hide", sub_path, err);
}

/// A hidden attribute not given or taken: said, and a cancel put back.
fn attributeFailed(io: Io, comptime what: []const u8, sub_path: []const u8, err: anyerror) void {
    if (err == error.Canceled) return io.recancel();
    std.log.warn("could not " ++ what ++ " '{s}': {t}", .{ sub_path, err });
}

/// Take Windows' hidden attribute off `sub_path` where `hide` would give
/// it, before a write that replaces the file, which Windows refuses over a
/// hidden one: git for Windows' `set_hidden_flag(path, 0)`. A cancel is
/// put back.
pub fn showIfAsked(io: Io, dir: Io.Dir, sub_path: []const u8, hide: HideDotFiles) void {
    if (builtin.target.os.tag != .windows or !hide.hides(sub_path)) return;
    const found = (permissionsAt(io, dir, sub_path) catch |err| {
        if (err == error.Canceled) io.recancel();
        return;
    }) orelse return;
    const shown: u32 = @as(u32, @backingInt(found.permissions)) & ~@as(u32, 0x2);
    setFilePermissions(io, dir, sub_path, @fromBackingInt(@intCast(if (shown == 0) 0x80 else shown))) catch |err|
        attributeFailed(io, "show", sub_path, err);
}

test "core.hideDotFiles hides what git's needs_hiding says" {
    try std.testing.expect(HideDotFiles.dot_git_only.hides(".git"));
    try std.testing.expect(HideDotFiles.dot_git_only.hides("sub/.git"));
    try std.testing.expect(HideDotFiles.dot_git_only.hides("sub/.GIT/"));
    try std.testing.expect(!HideDotFiles.dot_git_only.hides(".gitignore"));
    try std.testing.expect(!HideDotFiles.dot_git_only.hides("repo.git"));
    try std.testing.expect(HideDotFiles.all.hides("dir/.gitignore"));
    try std.testing.expect(!HideDotFiles.all.hides("dir/file"));
    try std.testing.expect(!HideDotFiles.none.hides(".git"));
}

/// Where the last path component of `path` starts.
fn baseStart(path: []const u8) usize {
    const slash = std.mem.findScalarLast(u8, path, '/');
    const separator = if (builtin.target.os.tag == .windows) std.mem.findScalarLast(u8, path, '\\') else null;
    return @max(if (slash) |at| at + 1 else 0, if (separator) |at| at + 1 else 0);
}

/// Removes `name` from `dir` when a cleanup leaves it behind: a lock let
/// go, a temporary, a table a compaction replaced. It goes whether or not
/// the task is canceled: a cancel waits for the task's next cancelation
/// point. As with git's `unlink` there, a file the system will not let go
/// stays, and its error is not the caller's: a log line says so.
pub fn removeLeftover(io: Io, dir: Io.Dir, name: []const u8) void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    deleteFile(io, dir, name) catch |err| saidToStay(name, err);
}

/// `removeLeftover` for a file that a later run finds and removes again: one
/// that another process has open, which Windows keeps, is no news.
pub fn removeLeftoverOrLater(io: Io, dir: Io.Dir, name: []const u8) void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    deleteFile(io, dir, name) catch |err| if (err != error.FileBusy) saidToStay(name, err);
}

/// Say that a cleanup could not remove `name`. One that is gone already is
/// no news.
fn saidToStay(name: []const u8, err: (Io.Dir.DeleteTreeError || Io.Dir.DeleteFileError || Io.Dir.DeleteDirError)) void {
    switch (err) {
        error.FileNotFound => {},
        else => std.log.scoped(.relic).warn("could not remove {f}, which stays: {t}", .{ c_quote.forMessage(name), err }),
    }
}

/// `removeLeftover` for a directory, which goes when it is empty.
pub fn removeLeftoverDir(io: Io, dir: Io.Dir, name: []const u8) void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    disk_names.deleteDir(io, dir, name) catch |err| if (err != error.DirNotEmpty) saidToStay(name, err);
}

/// `removeLeftover` for what an operation that is ending without it made at
/// `name`, a file or a directory and all that is in it.
pub fn removeLeftoverTree(io: Io, dir: Io.Dir, name: []const u8) void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    disk_names.deleteTree(io, dir, name) catch |err| saidToStay(name, err);
}

/// Removes the directory `sub_path` when it is empty, as git's rmdir whose
/// failure is the answer: one still holding something, one gone, or one the
/// system refuses stays. Returns whether it went; a cancel is the caller's.
pub fn removeIfEmpty(io: Io, dir: Io.Dir, sub_path: []const u8) Io.Cancelable!bool {
    disk_names.deleteDir(io, dir, sub_path) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return false,
    };
    return true;
}

/// Errors from `removeEmptyTree`.
pub const RemoveEmptyTreeError = Io.Dir.OpenError || Io.Dir.DeleteFileError || Io.Dir.Iterator.Error || Io.Dir.StatFileError;

/// Remove the directory `sub_path` and every directory below it, when there
/// is nothing else there: git's `remove_dir_recursively` with
/// `REMOVE_DIR_EMPTY_ONLY`. Returns whether no directory stands at
/// `sub_path` now, one that was never there and a file included. Anything
/// below that is not a directory, a lock or a link too, stays, and so do the
/// directories above it.
pub fn removeEmptyTree(io: Io, dir: Io.Dir, sub_path: []const u8) RemoveEmptyTreeError!bool {
    // Again when another process puts a directory back meanwhile; one that
    // keeps doing so, or a directory that is empty and will not go, is in
    // the way.
    for (0..3) |_| {
        disk_names.deleteDir(io, dir, sub_path) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return true,
            error.DirNotEmpty => {
                if (!try removeEmptyBelow(io, dir, sub_path)) return false;
                continue;
            },
            else => |e| return e,
        };
        return true;
    }
    return false;
}

/// Remove every directory in `sub_path` that holds only directories;
/// whether nothing is left in it.
fn removeEmptyBelow(io: Io, dir: Io.Dir, sub_path: []const u8) RemoveEmptyTreeError!bool {
    var sub = dir.openDir(io, sub_path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return true,
        else => |e| return e,
    };
    defer sub.close(io);
    // Read again after a removal, which may move what the listing has not
    // given yet. The directory that led one listing and leads the next was
    // put back, or is gone and listed still, as Windows lists one that is
    // open: after the third time it is in the way.
    var led: ?u64 = null;
    var again: u8 = 0;
    while (true) {
        var leads: ?u64 = null;
        var entries: Names = .init(sub, false);
        while (try entries.next(io)) |entry| {
            if (entry.kind != .directory) return false;
            if (leads == null) leads = std.hash.Wyhash.hash(0, entry.name);
            if (!try removeEmptyTree(io, sub, entry.name)) return false;
        }
        if (leads == null) return true;
        if (leads == led) {
            again += 1;
            if (again == 3) return false;
        }
        led = leads;
    }
}

/// How long a rename is retried for while a scanner or an indexer holds a
/// name, as git for Windows' `mingw_rename` retries.
const rename_retry = aegis.units.Duration(.millisecond, i64).literal("2s");

/// Rename over the name `new_name`, as git renames: with no sync, and on
/// Windows retried while a scanner or indexer holds either name.
pub fn rename(io: Io, dir: Io.Dir, old_name: []const u8, new_name: []const u8) Io.Dir.RenameError!void {
    return renameInto(io, dir, old_name, dir, new_name);
}

/// `rename`, to a name in another directory. std's rename opens the file for
/// writing, which Windows refuses for a read-only one, as git's objects are;
/// this asks only to move it.
pub fn renameInto(io: Io, from: Io.Dir, old_name: []const u8, to: Io.Dir, new_name: []const u8) Io.Dir.RenameError!void {
    if (disk_names.tooLong(old_name)) return error.NameTooLong;
    if (disk_names.tooLong(new_name)) return error.NameTooLong;
    return airlock.renameUnsynced(io, from, old_name, to, new_name, rename_retry.toIoDuration());
}

/// Take off `sub_path`'s read-only attribute, when it has one, as git for
/// Windows does before it replaces or removes a file. Returns whether it
/// did. Elsewhere a file's own write bits do not stop either, and this does
/// nothing. A cancel is returned.
fn clearReadOnly(io: Io, dir: Io.Dir, sub_path: []const u8) Io.Cancelable!bool {
    if (builtin.target.os.tag != .windows) return false;
    const found = (permissionsAt(io, dir, sub_path) catch |err| return if (err == error.Canceled) error.Canceled else false) orelse return false;
    if (!isReadOnly(found.permissions)) return false;
    setFilePermissions(io, dir, sub_path, withReadOnly(found.permissions, false)) catch |err| return if (err == error.Canceled) error.Canceled else false;
    return true;
}

/// What a path's permissions are, and what it is.
pub const Permissions = struct {
    kind: Io.File.Kind,
    permissions: Io.File.Permissions,
};

/// The permissions of `sub_path` in `dir`, without following a link, or
/// `null` if nothing is there: the mode bits, or on Windows the file's
/// attributes, read-only among them, which `std.Io`'s stat leaves out in
/// 0.17 (it reports no attributes at all there).
pub fn permissionsAt(io: Io, dir: Io.Dir, sub_path: []const u8) Self.StatError!?Permissions {
    switch (platstat.full(io, dir, sub_path)) {
        .absent => return null,
        .found => |f| return .{ .kind = f.kind, .permissions = f.permissions },
        .failed => |e| return e,
    }
}

/// Whether nobody may write the file: no write bit at all, or Windows's
/// read-only attribute. The standard library's own test for it does not
/// compile for Windows in 0.16.
pub fn isReadOnly(p: Io.File.Permissions) bool {
    if (builtin.target.os.tag == .windows) return @backingInt(p) & 1 != 0;
    if (!Io.File.Permissions.has_executable_bit) return false;
    return p.toMode() & 0o222 == 0;
}

/// `p` with every write bit taken away, or the owner's given back — git-lfs's
/// two moves for a lockable file — or Windows's read-only attribute set or
/// cleared.
pub fn withReadOnly(p: Io.File.Permissions, read_only: bool) Io.File.Permissions {
    if (builtin.target.os.tag == .windows) {
        const attributes: u32 = @backingInt(p);
        if (read_only) return @fromBackingInt(@intCast(attributes | 1));
        // No attributes at all is written as `FILE_ATTRIBUTE_NORMAL`: to
        // `NtSetInformationFile` a zero means "leave them as they are".
        const cleared = attributes & ~@as(u32, 1);
        return @fromBackingInt(@intCast(if (cleared == 0) 0x80 else cleared));
    }
    if (!Io.File.Permissions.has_executable_bit) return p;
    const mode = p.toMode();
    return .fromMode(if (read_only) mode & ~@as(std.posix.mode_t, 0o222) else mode | 0o200);
}

/// What `core.sharedRepository` asks of the permissions of what a
/// repository writes: git's `PERM_*` values.
pub const Shared = union(enum) {
    /// `umask`, `false`, `0`: as the process umask leaves them.
    umask,
    /// `group`, `true`, `1`: read and write for the group too.
    group,
    /// `all`, `world`, `everybody`, `2`: and read for everyone.
    everybody,
    /// `0xxx`: exactly these bits, the owner always reading and writing.
    mode: u16,

    /// Errors from reading the setting.
    pub const ParseError = error{
        /// An octal mode that leaves the owner unable to read or write.
        InvalidSharedMode,
    };

    /// git's `git_config_perm` for `value`, `null` being the setting
    /// written with no value.
    pub fn parse(value: ?[]const u8) Shared.ParseError!Shared {
        const text = value orelse return .group;
        if (std.mem.eql(u8, text, "umask")) return .umask;
        if (std.mem.eql(u8, text, "group")) return .group;
        if (std.mem.eql(u8, text, "all") or std.mem.eql(u8, text, "world") or std.mem.eql(u8, text, "everybody")) return .everybody;
        const n = parseOctalPrefix(text) orelse return if (truthy(text)) .group else .umask;
        return switch (n) {
            0 => .umask,
            1 => .group,
            2 => .everybody,
            else => {
                if (n & 0o600 != 0o600) return error.InvalidSharedMode;
                // others never write
                const mode: u16 = @intCast(n & 0o666);
                // What `calc` builds on: the owner reads and writes, and
                // nobody is given execute, which `calc` copies from the file.
                aegis.assert.invariant(mode & 0o600 == 0o600, "mode & 0o600 == 0o600");
                aegis.assert.invariant(mode & 0o111 == 0, "mode & 0o111 == 0");
                return .{ .mode = mode };
            },
        };
    }

    /// C's `strtol(text, &end, 8)` with nothing left after the number.
    fn parseOctalPrefix(text: []const u8) ?u32 {
        var i: usize = 0;
        while (i < text.len and decimal.isSpace(text[i])) i += 1;
        var neg = false;
        if (i < text.len and (text[i] == '+' or text[i] == '-')) {
            neg = text[i] == '-';
            i += 1;
        }
        const start = i;
        var n: u32 = 0;
        while (i < text.len and text[i] >= '0' and text[i] <= '7') : (i += 1) n = n *% 8 +% (text[i] - '0');
        if (i != text.len) return null;
        if (i == start) return if (text.len == 0) 0 else null;
        return if (neg) 0 else n;
    }

    /// git's `git_config_bool` for a value that is not a number.
    fn truthy(text: []const u8) bool {
        for ([_][]const u8{ "true", "yes", "on" }) |word| if (std.ascii.eqlIgnoreCase(text, word)) return true;
        return false;
    }

    /// git's `calc_shared_perm`: the mode `mode` becomes.
    pub fn calc(shared: Shared, mode: u32) u32 {
        var tweak: u32 = switch (shared) {
            .umask => return mode,
            .group => 0o660,
            .everybody => 0o664,
            .mode => |m| m,
        };
        if (mode & 0o200 == 0) tweak &= ~@as(u32, 0o222);
        if (mode & 0o100 != 0) tweak |= (tweak & 0o444) >> 2;
        return switch (shared) {
            .mode => (mode & ~@as(u32, 0o777)) | tweak,
            else => mode | tweak,
        };
    }
};

/// Whether a shared directory takes the set-group-ID bit, so that what is made
/// in it takes its group: git's `FORCE_DIR_SET_GID`, which is 0 where its
/// build sets `DIR_HAS_BSD_GROUP_SEMANTICS` (config.mak.uname: FreeBSD and
/// OpenBSD), whose directories give their group to what is made in them.
const dir_takes_set_gid = switch (builtin.target.os.tag) {
    .freebsd, .openbsd => false,
    else => true,
};

/// git's `adjust_shared_perm` for `sub_path` in `dir`: its permissions as
/// `shared` asks, a directory's read bits copied to its search bits and,
/// where the group gains anything, set-group-ID set where git sets it
/// (`dir_takes_set_gid`). Nothing where the
/// platform has no permission bits. Permissions are a courtesy to the
/// group, and a file system that will not set them leaves the write as it
/// was rather than failing it. A cancel is returned.
pub fn adjustShared(io: Io, dir: Io.Dir, sub_path: []const u8, shared: Shared) Io.Cancelable!void {
    if (shared == .umask or !Io.File.Permissions.has_executable_bit) return;
    const found = switch (platstat.full(io, dir, sub_path)) {
        .found => |f| f,
        .absent => return,
        .failed => |err| {
            if (err == error.Canceled) return error.Canceled;
            return;
        },
    };
    const old = found.mode & 0o7777;
    var new = shared.calc(old);
    if (found.kind == .directory) {
        new |= (new & 0o444) >> 2;
        if (dir_takes_set_gid and new & 0o060 != 0) new |= 0o2000;
    }
    if (new != old) dir.setFilePermissions(io, sub_path, @fromBackingInt(@intCast(@as(std.posix.mode_t, @intCast(new)))), .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => {},
    };
}

/// A file git writes read-only into `objects` — a loose object, a pack and
/// its index and reverse index, a commit-graph — given git's mode for it:
/// the read bits it was made with, which are 0444 less the umask for a file
/// made with the default permissions, then as `shared` asks. The umask
/// itself is not asked for: reading it sets it for every thread. Nothing
/// where the platform has no permission bits. As `adjustShared`, a failure
/// leaves the file as it was, and a cancel is returned.
pub fn readOnlyObject(io: Io, dir: Io.Dir, sub_path: []const u8, shared: Shared) Io.Cancelable!void {
    if (!Io.File.Permissions.has_executable_bit) return;
    // The file a symbolic link leads to, whose permissions are the ones set.
    const found = switch (platstat.followed(io, dir, sub_path)) {
        .found => |f| f,
        .absent => return,
        .failed => |err| {
            if (err == error.Canceled) return error.Canceled;
            return;
        },
    };
    dir.setFilePermissions(io, sub_path, platstat.modePermissions(shared.calc(found.mode & 0o444)), .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => {},
    };
}

/// Make `sub_path` and the directories above it in `dir`, each one this
/// makes given `shared`'s permissions: git's
/// `safe_create_leading_directories` for a path in a repository. A `\` parts
/// names on Windows alone; elsewhere it is a character of one.
pub fn makeDirs(io: Io, dir: Io.Dir, sub_path: []const u8, shared: Shared) Io.Dir.CreateDirPathError!void {
    if (disk_names.tooLong(sub_path)) return error.NameTooLong;
    // Without permission bits there is nothing to give, and the standard
    // library knows which part of an absolute path is no directory to make.
    if (shared == .umask or !Io.File.Permissions.has_executable_bit) return dir.createDirPath(io, sub_path);
    var end: usize = 0;
    while (end < sub_path.len) {
        end = std.mem.findScalarPos(u8, sub_path, end + 1, '/') orelse sub_path.len;
        const part = sub_path[0..end];
        if (dir.createDir(io, part, .default_dir)) |_| {
            try adjustShared(io, dir, part, shared);
        } else |err| switch (err) {
            error.PathAlreadyExists => {},
            else => |e| return e,
        }
    }
}

/// `Dir.setFilePermissions`, on Windows as well, where the standard
/// library's has no implementation in 0.17: there the file's attributes are
/// written through a handle opened for nothing else, which Windows grants
/// on a read-only file too.
pub fn setFilePermissions(io: Io, dir: Io.Dir, sub_path: []const u8, permissions: Io.File.Permissions) Io.Dir.SetFilePermissionsError!void {
    if (builtin.target.os.tag != .windows) return dir.setFilePermissions(io, sub_path, permissions, .{});
    var file = try openAttributesWindows(dir, sub_path);
    defer file.deinit(io);
    // Only the attributes a program may set are written, as
    // `SetFileAttributes` takes them; what the file system keeps for itself
    // (a directory, a reparse point, compression) is not the caller's.
    const settable: u32 = 0x1 | 0x2 | 0x4 | 0x20 | 0x100 | 0x1000 | 0x2000;
    const wanted = @backingInt(permissions) & settable;
    // A zero would leave the attributes as they are: no attributes at all is
    // `FILE_ATTRIBUTE_NORMAL`.
    try file.borrow().*.setPermissions(io, @fromBackingInt(if (wanted == 0) 0x80 else wanted));
}

/// `Dir.setTimestamps`, on Windows as well, where the standard library's
/// has no implementation in 0.17: there the times are written through a
/// handle opened for nothing else.
pub const SetTimestampsError = Io.Dir.SetTimestampsError || error{FileNotFound};

pub fn setTimestamps(io: Io, dir: Io.Dir, sub_path: []const u8, options: Io.File.SetTimestampsOptions) SetTimestampsError!void {
    if (builtin.target.os.tag != .windows) return dir.setTimestamps(io, sub_path, .{
        .access_timestamp = options.access_timestamp,
        .modify_timestamp = options.modify_timestamp,
    });
    var file = try openAttributesWindows(dir, sub_path);
    defer file.deinit(io);
    try file.borrow().*.setTimestamps(io, options);
}

/// Link two paths in a directory. Zig 0.17's threaded I/O has no Windows
/// implementation of `Dir.hardLink`, although the filesystem supports it.
pub const HardLinkError = Io.Dir.HardLinkError || Io.Dir.RealPathError || std.mem.PrintError || Io.Threaded.Wtf8ToPrefixedFileWError || error{OperationUnsupported};

pub fn hardLink(io: Io, dir: Io.Dir, old_path: []const u8, new_path: []const u8) HardLinkError!void {
    if (builtin.target.os.tag != .windows) return dir.hardLink(old_path, dir, new_path, io, .{});
    var root_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];
    var old_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    var new_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const old_absolute = if (std.Io.Dir.path.isAbsolute(old_path)) old_path else try std.mem.print(&old_buf, "{s}/{s}", .{ root, old_path });
    const new_absolute = if (std.Io.Dir.path.isAbsolute(new_path)) new_path else try std.mem.print(&new_buf, "{s}/{s}", .{ root, new_path });
    const old_w = try Io.Threaded.sliceToPrefixedFileW(null, old_absolute, .{});
    const new_w = try Io.Threaded.sliceToPrefixedFileW(null, new_absolute, .{});
    if (!platform.createHardLink(new_w.span(), old_w.span())) return error.OperationUnsupported;
}

/// Whether `sub_path` in `dir` is the current user's: git's
/// `is_path_owned_by_current_user`. On POSIX its owner, not following a
/// symbolic link, is the effective user; on Windows its owner is the
/// user's SID, or the Administrators group when the user is one, and the
/// user's home (`home`, as git reads `HOME`) is always theirs. A path that
/// cannot be asked about is not owned: where the platform cannot say whose
/// a file is -- WASI, which has no users, or a POSIX build without libc
/// beyond Linux -- nothing is, and a caller that trusts its paths there
/// opens with `OpenOptions.ownership = .trust`. A cancel is returned.
pub fn ownedByCurrentUser(io: Io, dir: Io.Dir, sub_path: []const u8, home: ?[]const u8) Io.Cancelable!bool {
    switch (builtin.target.os.tag) {
        .windows => return ownedWindows(io, dir, sub_path, home),
        .wasi => return false,
        else => {
            const found = switch (platstat.full(io, dir, sub_path)) {
                .found => |f| f,
                .absent => return false,
                .failed => |err| return if (err == error.Canceled) error.Canceled else false,
            };
            const euid = platform.effectiveUid() orelse return false;
            return found.extra.uid == euid;
        },
    }
}

fn ownedWindows(io: Io, dir: Io.Dir, sub_path: []const u8, home: ?[]const u8) Io.Cancelable!bool {
    var root_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = dir.realPath(io, &root_buf) catch |err| return if (err == error.Canceled) error.Canceled else false;
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = if (std.mem.eql(u8, sub_path, "."))
        root_buf[0..root_len]
    else
        std.mem.print(&path_buf, "{s}\\{s}", .{ root_buf[0..root_len], sub_path }) catch return false;
    if (home) |h| if (std.ascii.eqlIgnoreCase(h, path)) return true;
    var wide_buf: [Io.Dir.max_path_bytes]u16 = undefined;
    const wide_len = std.unicode.wtf8ToWtf16Le(&wide_buf, path) catch return false;
    if (wide_len + 1 > wide_buf.len) return false;
    wide_buf[wide_len] = 0;
    return platform.ownedByCurrentUser(wide_buf[0..wide_len :0]);
}

/// A handle to `sub_path`, a file or a directory, that may read and write
/// its attributes and times and do nothing else.
fn openAttributesWindows(dir: Io.Dir, sub_path: []const u8) platform.OpenAttributesError!OwnedFile {
    return .init(try platform.openAttributes(dir, sub_path));
}

/// Remove a file, taking a read-only attribute off first where the
/// platform will not remove a read-only file, as git for Windows does.
///
/// A link to a directory is a directory to Windows's file calls, so there it
/// is removed as one, the link and not what it points at, as git for
/// Windows' `unlink` removes it.
///
/// A name no file on this system can have is `FileNotFound`.
pub fn deleteFile(io: Io, dir: Io.Dir, sub_path: []const u8) Io.Dir.DeleteFileError!void {
    if (disk_names.noFile(sub_path)) return error.FileNotFound;
    dir.deleteFile(io, sub_path) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => {
            if (!try clearReadOnly(io, dir, sub_path)) return err;
            return dir.deleteFile(io, sub_path);
        },
        error.IsDir => {
            if (builtin.target.os.tag != .windows) return err;
            const found = (statAt(io, dir, sub_path) catch |e| return if (e == error.Canceled) error.Canceled else err) orelse return error.FileNotFound;
            if (found.kind != .sym_link) return err;
            // A link holds nothing, so it is never `DirNotEmpty`.
            dir.deleteDir(io, sub_path) catch |e| return switch (e) {
                error.DirNotEmpty => err,
                else => |other| other,
            };
        },
        else => |e| return e,
    };
}

/// What can be found out about a lock this process did not take.
pub const StaleReport = struct {
    /// Whether `<path>.lock` is there at all.
    held: bool,
    /// The process id the lock names, when it names one.
    pid: ?u32,
    /// Whether that process still exists. `null` when there was no pid file
    /// or the platform cannot be asked.
    ///
    /// Process ids are reused, so `true` does not prove the lock is live and
    /// `false` does not license breaking it. The lock is never removed here.
    holder_alive: ?bool,
};

/// What is known about the lock on `sub_path`, or on the file it links to.
///
/// A caller shows this to a person. Nothing in this package ever removes a
/// lock it did not take, whatever the report says. A cancel is returned,
/// never taken for a lock that is not there.
pub fn staleReport(io: Io, dir: Io.Dir, sub_path: []const u8) Io.Cancelable!StaleReport {
    const none: StaleReport = .{ .held = false, .pid = null, .holder_alive = null };
    const held = try heldAt(io, dir, sub_path) orelse linked: {
        var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        const end = linkEnd(io, dir, sub_path, &buffer) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.NameTooLong => return none,
        };
        if (end.ptr == sub_path.ptr) return none;
        break :linked try heldAt(io, dir, end) orelse return none;
    };
    const pid = held.pid orelse return .{ .held = true, .pid = null, .holder_alive = null };
    return .{ .held = true, .pid = pid, .holder_alive = processAlive(io, pid) };
}

/// The holder of `<sub_path>.lock`, `null` where there is no such lock or it
/// cannot be asked about; airlock reads the holder file as git's
/// `read_lock_pid` does.
fn heldAt(io: Io, dir: Io.Dir, sub_path: []const u8) Io.Cancelable!?airlock.Lock.Held {
    return airlock.lockHolder(io, dir, sub_path) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
}

/// This process's id.
pub const currentPid = platform.currentPid;

/// Whether a process has the id `pid`, as conduit asks the system; a
/// number the platform's ids cannot hold names no process at all: the file
/// was written by something else. `null` where the system will not say, and
/// under `conduit.testing`'s `Io`, whose processes are none of the system's.
pub fn processAlive(io: Io, pid: u32) ?bool {
    const id = std.math.cast(conduit.Child.Id, pid) orelse return false;
    return conduit.processExists(io, id) catch |err| switch (err) {
        error.Unsupported => null,
    };
}

/// The longest host name `hostName` gives.
pub const max_host_name = conduit.max_host_name;

/// Failures of `hostName`.
pub const HostNameError = conduit.HostNameError;

/// This machine's name, as git's `xgethostname` reads it: what a lock
/// that names its holder by host and process says, as `gc.pid` does.
pub fn hostName(io: Io, buf: *[max_host_name]u8) HostNameError![]const u8 {
    return conduit.hostName(io, buf);
}

/// Whether `<sub_path>.lock` exists in `dir`. A cancel is returned.
pub fn lockHeld(io: Io, dir: Io.Dir, sub_path: []const u8) Io.Cancelable!bool {
    return (try staleReport(io, dir, sub_path)).held;
}

/// Errors from replacing a file whole. `error.OwnerNotKept` never comes, as in
/// `LockError`.
pub const AtomicWriteError = airlock.CreateError || Io.Writer.Error || Io.File.Writer.Error || SyncError || Io.Dir.RenameError || Io.Dir.DeleteFileError || airlock.Pending.CommitError;

/// `bytes` through `fw` and flushed, failing with the file's own error, a
/// cancel among them, where the interface says only `WriteFailed`.
pub fn writeAllFlushed(fw: *Io.File.Writer, bytes: []const u8) (Io.Writer.Error || Io.File.Writer.Error)!void {
    fw.interface.writeAll(bytes) catch return fw.err orelse error.WriteFailed;
    fw.interface.flush() catch return fw.err orelse error.WriteFailed;
}

pub const AtomicWriteOptions = struct {
    prefix: []const u8,
    sync: Sync = .none,
    /// Whose permissions the new file has.
    permissions: enum {
        /// A new file's: the umask decides.
        default,
        /// The file it replaces, as git's in-place rewrites keep them.
        destination,
    } = .default,
};

/// Replace `sub_path` with `bytes` through a uniquely-named neighbour.
///
/// Used where git writes a temporary rather than a `.lock` — a loose object,
/// whose name nobody waits on — so two writers of the same object never meet.
pub fn atomicWrite(
    io: Io,
    dir: Io.Dir,
    sub_path: []const u8,
    bytes: []const u8,
    options: AtomicWriteOptions,
) Self.AtomicWriteError!void {
    if (disk_names.tooLong(sub_path)) return error.NameTooLong;
    var pending = try airlock.create(io, dir, sub_path, .{ .temp = .{ .random = options.prefix }, .mode = switch (options.permissions) {
        .default => .default,
        .destination => .inherit,
    } });
    defer pending.discard(io);
    var write_buf: [4096]u8 = undefined;
    var fw = pending.file().writer(io, &write_buf);
    try writeAllFlushed(&fw, bytes);
    try syncFile(io, pending.file(), .{ .policy = options.sync });
    _ = try pending.commit(io, .{ .level = .none });
}

/// The newline a log's text lacks where a crash or a full disk cut its last
/// line short, else nothing. What is added to the log goes after it: joined
/// to such a line, it would be lost with it, as git loses it.
pub fn missingNewline(text: []const u8) []const u8 {
    return if (text.len == 0 or text[text.len - 1] == '\n') "" else "\n";
}

/// Errors from `appendLines`.
pub const AppendLinesError = Io.File.LengthError || Io.File.ReadPositionalError || Io.File.WritePositionalError;

/// Add `lines`, whole ones, to the end of a log, after the newline its last
/// line may lack, all in one write where the system takes it in one; an
/// append that fails takes back what it wrote.
///
/// `file` is open for reading too, and the caller holds its lock from before
/// this to after it, so another relic adding to the same log neither
/// overwrites these lines nor loses its own when these are taken back.
pub fn appendLines(io: Io, file: Io.File, lines: []const u8) AppendLinesError!void {
    const end = try file.length(io);
    var last: [1]u8 = undefined;
    const newline = missingNewline(try input.lastByte(io, file, end, &last));
    var written: usize = 0;
    while (written < newline.len + lines.len) {
        const rest = [_][]const u8{ newline[@min(written, newline.len)..], lines[written -| newline.len..] };
        written += file.writePositional(io, &rest, end + written) catch |err| {
            // A cancel here would leave half a line: it waits.
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);
            file.setLength(io, end) catch |kept| std.log.scoped(.relic).warn("part of a line may stay at the end of a log that could not be written: {t}", .{kept});
            return err;
        };
    }
}

/// A name no other process will pick, written into `buf`.
///
/// Randomness comes from the operating system, not from a clock: nothing in
/// this package reads one.
pub fn tempName(io: Io, buf: []u8, prefix: []const u8) []const u8 {
    var raw: [12]u8 = undefined;
    io.random(&raw);
    const hex = std.fmt.bytesToHex(raw, .lower);
    aegis.assert.invariant(buf.len >= prefix.len + hex.len, "a temporary name's buffer holds its prefix and twenty-four hex digits");
    @memcpy(buf[0..prefix.len], prefix);
    @memcpy(buf[prefix.len..][0..hex.len], &hex);
    return buf[0 .. prefix.len + hex.len];
}

/// Six letters or digits, as git's `git_mkstemps_mode` fills `XXXXXX`.
fn randomLetters(io: Io, out: *[6]u8) void {
    const letters = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    var raw: [6]u8 = undefined;
    io.random(&raw);
    for (out, raw) |*c, r| c.* = letters[r % letters.len];
}

/// A file in the temporary directory holding bytes a program reads by
/// name: `TMPDIR`, `TEMP` or `TMP` from the environment the program runs
/// in, else `/tmp`, as git's `mks_tempfile_ts` finds it. Its name is
/// `prefix`, six random letters or digits and `suffix`.
///
/// The temporary directory is everyone's, and the file holds a blob, a key
/// or a signature: both are made for their owner alone, as git's
/// `mks_tempfile_ts` and `mkdtemp` make them.
pub const TempFile = struct {
    path: []const u8,
    /// The directory made to hold it, for `Name.directory`.
    dir: ?[]const u8 = null,

    pub const Error = error{
        /// No temporary directory: none named on Windows, where there is
        /// no `/tmp` to fall back on.
        NoTemporaryDirectory,
    } || Io.File.OpenError || Io.File.WritePositionalError || Io.Dir.RealPathFileAllocError || Io.Dir.CreateDirError || Allocator.Error;

    /// The file's name: `<prefix><random><suffix>` (git's
    /// `mks_tempfile_ts`), or with `directory` a directory
    /// `<prefix><random>` made to hold a file named `suffix` (git's
    /// `mks_tempfile_dt`).
    /// `suffix` is part of one name, never a path: `nameOf` gives a
    /// repository path's.
    pub const Name = struct { prefix: []const u8 = "", suffix: []const u8 = "", directory: bool = false };

    /// Windows' temporary directory is the user's own, and its files have
    /// no such bits.
    const owner_only = Io.File.Permissions.has_executable_bit;
    const file_permissions: Io.File.Permissions = if (owner_only) .fromMode(0o600) else .default_file;
    const dir_permissions: Io.File.Permissions = if (owner_only) .fromMode(0o700) else .default_dir;

    /// The name a file standing for the repository's `path` is given: the
    /// path's last component by what this system takes for a separator, as
    /// git's `basename` cuts it, so that a program sees its extension.
    pub fn nameOf(path: []const u8) []const u8 {
        return lastName(path, builtin.target.os.tag == .windows);
    }

    /// `nameOf`, `windows` cutting at `\` too and before a `:`, after which
    /// a name is a stream's there. A component that names no file, `..`
    /// among them, is `blob`.
    fn lastName(path: []const u8, windows: bool) []const u8 {
        const separators: []const u8 = if (windows) "/\\" else "/";
        var name = if (std.mem.findLastAny(u8, path, separators)) |at| path[at + 1 ..] else path;
        if (windows) name = name[0 .. std.mem.findScalar(u8, name, ':') orelse name.len];
        // Dots and spaces at a name's end are no part of it on Windows.
        const kept = if (windows) std.mem.trimEnd(u8, name, ". ") else name;
        const names_none = kept.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..");
        return if (names_none) "blob" else name;
    }

    pub fn create(arena: Allocator, io: Io, environ: *const std.process.Environ.Map, name: Name, bytes: []const u8) TempFile.Error!TempFile {
        const dir_path = environ.get("TMPDIR") orelse
            environ.get("TEMP") orelse
            environ.get("TMP") orelse
            (if (builtin.target.os.tag == .windows) return error.NoTemporaryDirectory else "/tmp");
        // A relative `TMPDIR` is taken from where the process runs, made
        // absolute so the program reading the file finds it from anywhere.
        const dir_abs = if (std.Io.Dir.path.isAbsolute(dir_path)) dir_path else try Io.Dir.cwd().realPathFileAlloc(io, dir_path, arena);
        // git's `git_mkstemps_mode`: six letters or digits, a name taken
        // already tried again, up to `TMP_MAX` times.
        var attempt: u32 = 0;
        while (true) : (attempt += 1) {
            var letters: [6]u8 = undefined;
            randomLetters(io, &letters);
            const random = try std.mem.concat(arena, u8, &.{ name.prefix, &letters });
            const made = make(arena, io, dir_abs, random, name, bytes) catch |err| switch (err) {
                error.PathAlreadyExists => if (attempt + 1 < 16384) continue else return err,
                else => |e| return e,
            };
            return made;
        }
    }

    fn make(arena: Allocator, io: Io, dir_abs: []const u8, random: []const u8, name: Name, bytes: []const u8) TempFile.Error!TempFile {
        var holder: ?[]const u8 = null;
        if (name.directory) {
            holder = try std.Io.Dir.path.join(arena, &.{ dir_abs, random });
            try Io.Dir.createDirAbsolute(io, holder.?, dir_permissions);
        }
        errdefer if (holder) |h| removeLeftoverDir(io, Io.Dir.cwd(), h);
        const path = if (holder) |h|
            try std.Io.Dir.path.join(arena, &.{ h, name.suffix })
        else
            try std.Io.Dir.path.join(arena, &.{ dir_abs, try std.mem.concat(arena, u8, &.{ random, name.suffix }) });
        const file = try Io.Dir.createFileAbsolute(io, path, .{ .exclusive = true, .permissions = file_permissions });
        defer file.close(io);
        errdefer removeLeftover(io, Io.Dir.cwd(), path);
        try file.writePositionalAll(io, bytes, 0);
        return .{ .path = path, .dir = holder };
    }

    /// Remove the file, as git's `delete_tempfile`: one left behind holds
    /// only what a program was given to read, and the directory it made
    /// goes too, when it is empty. A cancel keeps neither.
    pub fn remove(f: *TempFile, io: Io) void {
        removeLeftover(io, Io.Dir.cwd(), f.path);
        if (f.dir) |d| removeLeftoverDir(io, Io.Dir.cwd(), d);
    }
};

test "a temporary file's name is one component of the path it stands for" {
    const Case = struct { path: []const u8, posix: []const u8, windows: []const u8 };
    for ([_]Case{
        .{ .path = "a.c", .posix = "a.c", .windows = "a.c" },
        .{ .path = "dir/sub/a.c", .posix = "a.c", .windows = "a.c" },
        .{ .path = "dir\\sub\\a.c", .posix = "dir\\sub\\a.c", .windows = "a.c" },
        .{ .path = "dir/..\\a.c", .posix = "..\\a.c", .windows = "a.c" },
        .{ .path = "dir/a.c:b", .posix = "a.c:b", .windows = "a.c" },
        .{ .path = "dir/c:", .posix = "c:", .windows = "c" },
        .{ .path = "dir/:b", .posix = ":b", .windows = "blob" },
        .{ .path = "dir/a\\", .posix = "a\\", .windows = "blob" },
        .{ .path = "dir/..", .posix = "blob", .windows = "blob" },
        .{ .path = "dir/a\\.. ", .posix = "a\\.. ", .windows = "blob" },
        .{ .path = "dir/...", .posix = "...", .windows = "blob" },
        .{ .path = "dir/.a", .posix = ".a", .windows = ".a" },
    }) |case| {
        try std.testing.expectEqualStrings(case.posix, TempFile.lastName(case.path, false));
        try std.testing.expectEqualStrings(case.windows, TempFile.lastName(case.path, true));
    }
}

/// Errors from reading a file whose length is already known.
pub const ReadSizedError = input.ReadSizedError;
/// How long a stat said the file is, and the most bytes the read takes.
pub const ReadSizedOptions = input.ReadSizedOptions;
/// Read a file a stat has already measured (`input.readFileSized`).
pub fn readFileSized(
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    sub_path: []const u8,
    options: ReadSizedOptions,
) Self.ReadSizedError![]u8 {
    return input.readFileSized(gpa, io, dir, sub_path, options);
}
/// Read a whole file, or `null` if it is not there (`input.readFileAlloc`).
pub const readFileAlloc = input.readFileAlloc;

/// `readFileAlloc`, a directory in the file's place being an error
/// (`input.readFileNoDirectory`).
pub const readFileNoDirectory = input.readFileNoDirectory;
/// A whole file and its stat (`input.Stated`).
pub const Stated = input.Stated;
/// Read a whole file and stat the same one, or `null` if it is not there
/// (`input.readFileStated`).
pub const readFileStated = input.readFileStated;
/// Read a whole file holding a secret into an owner that wipes it, or
/// `null` if it is not there (`input.readSecretFile`).
pub const readSecretFile = input.readSecretFile;

/// `name` under the directory `base` an environment variable gives, as git
/// puts the two together: a `/` between them unless `base` ends in one. So
/// with an empty `HOME` a path is one from the root of the file system, not
/// one in the current directory of the process, which `join` would make it.
pub fn beneath(gpa: Allocator, base: []const u8, name: []const u8) Allocator.Error![]u8 {
    const between = if (base.len != 0 and Io.Dir.path.isSep(base[base.len - 1])) "" else "/";
    return gpa.print("{s}{s}{s}", .{ base, between, name });
}

/// Join path components with `/`, which is the separator every git format
/// uses whatever the platform underneath. The result is the caller's.
pub fn join(gpa: Allocator, parts: []const []const u8) Allocator.Error![]u8 {
    var total: usize = 0;
    var count: usize = 0;
    for (parts) |p| {
        if (p.len == 0) continue;
        if (count != 0) total += 1;
        total += p.len;
        count += 1;
    }
    const out = try gpa.alloc(u8, total);
    var i: usize = 0;
    var first = true;
    for (parts) |p| {
        if (p.len == 0) continue;
        if (!first) {
            out[i] = '/';
            i += 1;
        }
        @memcpy(out[i..][0..p.len], p);
        i += p.len;
        first = false;
    }
    return out;
}

test "a name longer than any path is NameTooLong to every call that takes one from a file or a setting" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    const name: [40_000]u8 = @splat('a');
    var path: [Io.Dir.max_path_bytes]u8 = undefined;
    var buffer: [64]u8 = undefined;
    try expect.failure(error.NameTooLong, disk_names.openDir(io, dir, &name, .{}));
    try expect.failure(error.NameTooLong, disk_names.openFile(io, dir, &name, .{}));
    try expect.failure(error.NameTooLong, statFollowing(io, dir, &name));
    try expect.failure(error.NameTooLong, realPathFile(io, dir, &name, &path));
    try expect.failure(error.NameTooLong, realPathAlloc(gpa, io, dir, &name));
    try expect.failure(error.NameTooLong, makeDirs(io, dir, &name, .umask));
    try expect.failure(error.NameTooLong, renameInto(io, dir, &name, dir, "b"));
    try expect.failure(error.NameTooLong, renameInto(io, dir, "b", dir, &name));
    try expect.failure(error.NameTooLong, atomicWrite(io, dir, &name, "x", .{ .prefix = ".relic-test-" }));
    try expect.failure(error.NameTooLong, LockFile.open(gpa, io, dir, .{ .sub_path = &name, .buffer = &buffer }, .{ .sync = .none }));
    try expect.failure(error.NameTooLong, readFileSized(gpa, io, dir, &name, .{ .size = 1, .max_bytes = 1 }));
    try expect.failure(error.NameTooLong, readFileAlloc(gpa, io, dir, &name, 1));
    try expect.failure(error.NameTooLong, readFileNoDirectory(gpa, io, dir, &name, 1));
    try expect.failure(error.NameTooLong, readFileStated(gpa, io, dir, &name, 1));
    try expect.failure(error.NameTooLong, readSecretFile(gpa, io, dir, &name, 1));
}

test "a time is split as git's index keeps it: its seconds modulo 2^32, none before 1970, and its nanoseconds within the second" {
    const ns_per_s = std.time.ns_per_s;
    const past_wrap: Io.Timestamp = .{ .nanoseconds = ((1 << 32) + 7) * ns_per_s + 123 };
    try expect.equal(@as(u32, 7), Stat.splitSec(past_wrap));
    try expect.equal(@as(u32, 123), Stat.splitNsec(past_wrap));
    const last: Io.Timestamp = .{ .nanoseconds = ((1 << 32) - 1) * ns_per_s + ns_per_s - 1 };
    try expect.equal(@as(u32, (1 << 32) - 1), Stat.splitSec(last));
    try expect.equal(@as(u32, ns_per_s - 1), Stat.splitNsec(last));
    const before_epoch: Io.Timestamp = .{ .nanoseconds = -5 * ns_per_s + 250 };
    try expect.equal(@as(u32, 0), Stat.splitSec(before_epoch));
    try expect.equal(@as(u32, 250), Stat.splitNsec(before_epoch));
}

test "the filesystem's timestamp resolution is measured, not assumed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const measured = try probeTimestampResolution(io, tmp.dir);
    try std.testing.expect(measured.measured);
    // A round unit, no finer than a nanosecond and no coarser than a second.
    try std.testing.expect(measured.ns >= 1);
    try std.testing.expect(measured.ns <= std.time.ns_per_s);
    var unit: u64 = 1;
    while (unit < measured.ns) unit *= 10;
    try expect.equal(unit, measured.ns);
    try expect.equal(measured.ns < std.time.ns_per_s, measured.hasSubsecond());

    // The probe leaves nothing behind.
    var dir = try tmp.parent_dir.openDir(io, &tmp.sub_path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        try std.testing.expect(!std.mem.startsWith(u8, entry.name, "relic_tres_"));
    }
}

test "a stat shortcut believes exactly as many nanoseconds as were measured" {
    const a: Stat = .{ .mtime_sec = 1000, .mtime_nsec = 1_000_000, .size = 7 };
    const b: Stat = .{ .mtime_sec = 1000, .mtime_nsec = 1_000_500, .size = 7 };
    const c: Stat = .{ .mtime_sec = 1000, .mtime_nsec = 2_500_000, .size = 7 };

    // Every nanosecond kept: half a microsecond apart is a different file.
    try std.testing.expect(!a.matches(b, .{ .resolution = .nanosecond }));
    // Milliseconds kept: half a microsecond is below what the filesystem
    // records, a millisecond and a half is not.
    const millisecond: Resolution = .{ .ns = 1_000_000, .measured = true };
    try std.testing.expect(a.matches(b, .{ .resolution = millisecond }));
    try std.testing.expect(!a.matches(c, .{ .resolution = millisecond }));
    // Seconds kept: the nanosecond field says nothing at all.
    try std.testing.expect(a.matches(b, .{ .resolution = .second }));
    try std.testing.expect(a.matches(c, .{ .resolution = .second }));
    // And the size still decides, whatever the resolution.
    const bigger: Stat = .{ .mtime_sec = 1000, .mtime_nsec = 1_000_000, .size = 8 };
    try std.testing.expect(!a.matches(bigger, .{ .resolution = .second }));
}

test "a stat describes a path as std.Io's stat does, where both report it" {
    // Windows's stat is git for Windows' own: `std.Io`'s describes the file
    // otherwise by design. The next test holds it to git's.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;

    try dir.writeFile(io, .{ .sub_path = "plain", .data = "some bytes\n" });
    try dir.createDir(io, "sub", .default_dir);
    var has_link = true;
    dir.symLink(io, "plain", "link", .{}) catch {
        has_link = false;
    };

    const names: []const []const u8 = if (has_link)
        &.{ "plain", "sub", "link" }
    else
        &.{ "plain", "sub" };
    for (names) |name| {
        const one = (try statAt(io, dir, name)).?;
        const s = try dir.statFile(io, name, .{ .follow_symlinks = false });
        const two: Entry = .{
            .stat = .fromIo(s, .{ .dev = one.stat.dev, .uid = one.stat.uid, .gid = one.stat.gid }),
            .size = s.size,
            .kind = s.kind,
            .executable = isExecutable(s.permissions),
        };
        try expect.equal(two.kind, one.kind);
        try expect.equal(two.executable, one.executable);
        try expect.equal(two.stat.size, one.stat.size);
        try expect.equal(two.size, one.size);
        try expect.equal(two.stat.ino, one.stat.ino);
        try expect.equal(two.stat.mtime_sec, one.stat.mtime_sec);
        try expect.equal(two.stat.mtime_nsec, one.stat.mtime_nsec);
    }
    try std.testing.expect((try statAt(io, dir, "not-there")) == null);
}

test "on Windows a stat is git for Windows' own: no inode, the creation time, the read-only attribute as the write bit" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "some bytes\n" });
    const created = (try statAt(io, tmp.dir, "f")).?.stat;
    try std.Io.sleep(io, .fromMilliseconds(50), .awake);
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "more bytes, and more\n" });
    const ours = (try statAt(io, tmp.dir, "f")).?.stat;
    try expect.equal(@as(u32, 0), ours.ino);
    try expect.equal(@as(u32, 21), ours.size);
    // The change time git keeps is the creation, which a write leaves; the
    // last change, which `std.Io` reports, moved with the write.
    try expect.equal(created.ctime_sec, ours.ctime_sec);
    try expect.equal(created.ctime_nsec, ours.ctime_nsec);
    const changed = Stat.fromIo(try tmp.dir.statFile(io, "f", .{ .follow_symlinks = false }), .{});
    try std.testing.expect(changed.ctime_sec != ours.ctime_sec or changed.ctime_nsec != ours.ctime_nsec);

    const before = (try permissionsAt(io, tmp.dir, "f")).?;
    try std.testing.expect(!isReadOnly(before.permissions));
    try setFilePermissions(io, tmp.dir, "f", withReadOnly(before.permissions, true));
    const locked = (try permissionsAt(io, tmp.dir, "f")).?;
    try std.testing.expect(isReadOnly(locked.permissions));
    try std.testing.expect((try statAt(io, tmp.dir, "f")).?.stat.size == 21);
    try setFilePermissions(io, tmp.dir, "f", withReadOnly(locked.permissions, false));
    try std.testing.expect(!isReadOnly((try permissionsAt(io, tmp.dir, "f")).?.permissions));

    // A link is the link itself, its size its target's length, where
    // `std.Io` reports zero.
    tmp.dir.symLink(io, "f", "link", .{}) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return,
        else => |e| return e,
    };
    const link = (try statAt(io, tmp.dir, "link")).?;
    try expect.equal(Io.File.Kind.sym_link, link.kind);
    try expect.equal(@as(u32, 1), link.stat.size);
    try std.testing.expect(!link.executable);
}

test "a link to a directory is removed as a link, and what it points at stays" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "target");
    try tmp.dir.writeFile(io, .{ .sub_path = "target/keep", .data = "mine\n" });
    tmp.dir.symLink(io, "target", "link", .{ .is_directory = true }) catch |err| switch (err) {
        // A link needs a privilege Windows may not grant.
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => |e| return e,
    };
    try deleteFile(io, tmp.dir, "link");
    try std.testing.expect((try statAt(io, tmp.dir, "link")) == null);
    try tmp.dir.access(io, "target/keep", .{});
    // A directory itself is still refused, as a file removal must.
    if (builtin.target.os.tag == .windows) try expect.failure(error.IsDir, deleteFile(io, tmp.dir, "target"));
}

test "a lock is refused, not broken, and says who holds it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;

    try dir.writeFile(io, .{ .sub_path = "thing", .data = "old\n" });

    var buf: [64]u8 = undefined;
    var lock = try LockFile.open(gpa, io, dir, .{ .sub_path = "thing", .buffer = &buf }, .{ .sync = .per_file, .write_pid = true });
    defer lock.deinit(io);

    var buf2: [64]u8 = undefined;
    try expect.failure(
        error.LockHeld,
        LockFile.open(gpa, io, dir, .{ .sub_path = "thing", .buffer = &buf2 }, .{ .sync = .none }),
    );
    const report = try staleReport(io, dir, "thing");
    try std.testing.expect(report.held);
    if (builtin.target.os.tag != .wasi) try expect.equal(@as(?u32, currentPid()), report.pid);
    if (report.holder_alive) |alive| try std.testing.expect(alive);

    try lock.writer().writeAll("new\n");
    try lock.commit(io);

    var read_buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("new\n", try dir.readFile(io, "thing", &read_buf));
    try std.testing.expect(!try lockHeld(io, dir, "thing"));
}

test "a directory listed without the kinds of its entries is read with them" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "directory", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "" });
    const linked = if (tmp.dir.symLink(io, "directory", "link", .{ .is_directory = true })) |_| true else |_| false;
    var unknown: testing_io.UnknownKinds = .init(io, .{});
    var names: Names = .init(tmp.dir, false);
    var seen: usize = 0;
    while (try names.next(unknown.io())) |entry| : (seen += 1) {
        const want: Io.File.Kind = if (std.mem.eql(u8, entry.name, "directory")) .directory else if (std.mem.eql(u8, entry.name, "file")) .file else .sym_link;
        try expect.equal(want, entry.kind);
    }
    try expect.equal(@as(usize, if (linked) 3 else 2), seen);
    try expect.equal(seen, unknown.state.hidden);
}

test "a tree of empty directories goes whole, and one that holds anything keeps it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try std.testing.expect(try removeEmptyTree(io, tmp.dir, "absent"));
    var name: [32]u8 = undefined;
    for (0..40) |i| try tmp.dir.createDirPath(io, try std.mem.print(&name, "empty/{d}/below", .{i}));
    try std.testing.expect(try removeEmptyTree(io, tmp.dir, "empty"));
    try expect.failure(error.FileNotFound, tmp.dir.access(io, "empty", .{}));

    try tmp.dir.createDirPath(io, "held/a/b");
    try tmp.dir.writeFile(io, .{ .sub_path = "held/a/b/ref.lock", .data = "" });
    try std.testing.expect(!try removeEmptyTree(io, tmp.dir, "held"));
    try tmp.dir.access(io, "held/a/b/ref.lock", .{});
    // A file is no directory in the way, and stays.
    try std.testing.expect(try removeEmptyTree(io, tmp.dir, "held/a/b/ref.lock"));
    try tmp.dir.access(io, "held/a/b/ref.lock", .{});
}

test "a lock names its holder in ~pid.lock beside it only when asked, as git's core.lockfilePid, and the name goes with it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir = tmp.dir;
    for ([_]bool{ false, true }) |write_pid| for ([_]bool{ true, false }) |committed| {
        var buf: [64]u8 = undefined;
        var lock = try LockFile.open(gpa, io, dir, .{ .sub_path = "thing", .buffer = &buf }, .{ .sync = .per_file, .write_pid = write_pid });
        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |n| gpa.free(n);
            names.deinit(gpa);
        }
        var it = dir.iterate();
        while (try it.next(io)) |entry| if (!std.mem.eql(u8, entry.name, "thing")) try names.append(gpa, try gpa.dupe(u8, entry.name));
        order.bytes([]u8, names.items);
        try expect.equal(@as(usize, if (write_pid) 2 else 1), names.items.len);
        try std.testing.expectEqualStrings("thing.lock", names.items[0]);
        if (write_pid) {
            try std.testing.expectEqualStrings("thing~pid.lock", names.items[1]);
            var pid_buf: [32]u8 = undefined;
            var want: [32]u8 = undefined;
            try std.testing.expectEqualStrings(try std.mem.print(&want, "pid {d}\n", .{currentPid()}), try dir.readFile(io, "thing~pid.lock", &pid_buf));
        }
        if (committed) {
            try lock.writer().writeAll("x");
            try lock.commit(io);
        }
        lock.deinit(io);
        try expect.failure(error.FileNotFound, dir.access(io, "thing~pid.lock", .{}));
        try expect.failure(error.FileNotFound, dir.access(io, "thing.lock", .{}));
    };
}

test "a lock syncs the target's directory after rename only when asked" {
    const seam = airlock_mod;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "nested", .default_dir);
    for ([_][]const u8{ "thing", "nested/thing" }) |target| {
        for ([_]Sync{ .none, .ordered, .batch, .per_file }) |policy| {
            for ([_]bool{ false, true }) |sync_directory| {
                const h = try seam.Seam.create(std.testing.allocator, std.testing.io, .{});
                defer h.destroy();
                const io = h.io();
                var buf: [64]u8 = undefined;
                var lock = try LockFile.open(std.testing.allocator, io, tmp.dir, .{ .sub_path = target, .buffer = &buf }, .{
                    .sync = policy,
                    .sync_directory = sync_directory,
                });
                defer lock.deinit(io);
                try lock.writer().writeAll("new\n");
                try lock.commit(io);
                try expect.equal(@as(u32, @intFromBool(sync_directory)), h.count(.sync_dir));
                const ordered = policy == .batch or policy == .ordered;
                const file_call: seam.Call = if (ordered and builtin.target.os.tag.isDarwin()) .sync_barrier else seam.data_sync;
                try expect.equal(@as(u32, @intFromBool(policy != .none)), h.count(file_call));
                try expect.equal(@as(u32, @intFromBool(policy != .none) + @as(u32, @intFromBool(sync_directory))), h.syncs());
                var read_buf: [16]u8 = undefined;
                try std.testing.expectEqualStrings("new\n", try tmp.dir.readFile(io, target, &read_buf));
                try std.testing.expect(!try lockHeld(io, tmp.dir, target));
            }
        }
    }
}

test "airlock file failure prevents lock publication and directory failure is explicit" {
    const seam = airlock_mod;
    const gpa = std.testing.allocator;
    for ([_]bool{ false, true }) |directory_failure| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "thing", .data = "old\n" });
        const h = try seam.Seam.create(gpa, std.testing.io, .{
            .plan = &.{seam.fail(if (directory_failure) .sync_dir else seam.data_sync, 1, seam.io_error)},
        });
        defer h.destroy();
        const io = h.io();
        {
            var buffer: [64]u8 = undefined;
            var lock = try LockFile.open(gpa, io, tmp.dir, .{ .sub_path = "thing", .buffer = &buffer }, .{ .sync = .per_file, .sync_directory = true });
            defer lock.deinit(io);
            try lock.writer().writeAll("new\n");
            try expect.failure(error.InputOutput, lock.commit(io));
            var read_buf: [16]u8 = undefined;
            try std.testing.expectEqualStrings(if (directory_failure) "new\n" else "old\n", try tmp.dir.readFile(io, "thing", &read_buf));
            try expect.equal(!directory_failure, try lockHeld(io, tmp.dir, "thing"));
        }
        try std.testing.expect(!try lockHeld(io, tmp.dir, "thing"));
        try expect.equal(@as(u32, 1), h.count(if (directory_failure) .sync_dir else seam.data_sync));
    }
}

test "airlock refused durability never publishes weaker file data" {
    const seam = airlock_mod;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "thing", .data = "old\n" });
    const h = try seam.Seam.create(std.testing.allocator, std.testing.io, .{
        .plan = &.{ seam.always(seam.data_sync, seam.refused), seam.always(.sync_full, seam.refused), seam.always(.sync_plain, seam.refused) },
    });
    defer h.destroy();
    const io = h.io();
    var buffer: [64]u8 = undefined;
    var lock = try LockFile.open(std.testing.allocator, io, tmp.dir, .{ .sub_path = "thing", .buffer = &buffer }, .{ .sync = .per_file });
    defer lock.deinit(io);
    try lock.writer().writeAll("new\n");
    try expect.failure(error.LevelUnavailable, lock.commit(io));
    var read_buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("old\n", try tmp.dir.readFile(io, "thing", &read_buf));
}

test "a closed lock holds no descriptor, and is committed or given up by its name" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    try dir.createDirPath(io, "at");
    try dir.writeFile(io, .{ .sub_path = "at/thing", .data = "old\n" });
    const before = airlock_mod.openDescriptors();
    var read_buf: [16]u8 = undefined;
    for ([_]bool{ false, true }) |committed| {
        var buf: [64]u8 = undefined;
        var lock = try LockFile.open(gpa, io, dir, .{ .sub_path = "at/thing", .buffer = &buf }, .{ .sync = .per_file, .write_pid = true });
        defer lock.deinit(io);
        try lock.writeAll("new\n");
        try lock.settle(io);
        try lock.close(io);
        try expect.equal(before, airlock_mod.openDescriptors());
        var buf2: [64]u8 = undefined;
        try expect.failure(error.LockHeld, LockFile.open(gpa, io, dir, .{ .sub_path = "at/thing", .buffer = &buf2 }, .{ .sync = .none }));
        try std.testing.expectEqualStrings("old\n", try dir.readFile(io, "at/thing", &read_buf));
        if (committed) try lock.commit(io);
    }
    try expect.equal(before, airlock_mod.openDescriptors());
    try std.testing.expectEqualStrings("new\n", try dir.readFile(io, "at/thing", &read_buf));
    for ([_][]const u8{ "at/thing.lock", "at/thing~pid.lock" }) |name| try expect.failure(error.FileNotFound, dir.access(io, name, .{}));
}

test "a closed lock another file took the name of is lost, and that file stays" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    try dir.writeFile(io, .{ .sub_path = "thing", .data = "old\n" });
    {
        var buf: [64]u8 = undefined;
        var lock = try LockFile.open(std.testing.allocator, io, dir, .{ .sub_path = "thing", .buffer = &buf }, .{ .sync = .none });
        defer lock.deinit(io);
        try lock.writeAll("new\n");
        try lock.settle(io);
        try lock.close(io);
        // There beside the lock's own first, so the two are never one file.
        try dir.writeFile(io, .{ .sub_path = "other", .data = "theirs\n" });
        try rename(io, dir, "other", "thing.lock");
        try expect.failure(error.LockLost, lock.commit(io));
        try std.testing.expect(!lock.finished);
    }
    var read_buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("old\n", try dir.readFile(io, "thing", &read_buf));
    try std.testing.expectEqualStrings("theirs\n", try dir.readFile(io, "thing.lock", &read_buf));
}

test "a rolled-back lock changes nothing" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;

    try dir.writeFile(io, .{ .sub_path = "thing", .data = "old\n" });
    {
        var buf: [64]u8 = undefined;
        var lock = try LockFile.open(gpa, io, dir, .{ .sub_path = "thing", .buffer = &buf }, .{ .sync = .per_file });
        defer lock.deinit(io);
        try lock.writer().writeAll("never\n");
    }
    var read_buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("old\n", try dir.readFile(io, "thing", &read_buf));
    try std.testing.expect(!try lockHeld(io, dir, "thing"));
}

test "a lock on a symbolic link is the lock of the file it leads to, and the link stays" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    try dir.createDirPath(io, "at/below");
    dir.symLink(io, "below/file", "at/link", .{}) catch |err| switch (err) {
        // A link needs a privilege Windows may not grant.
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => |e| return e,
    };
    try dir.symLink(io, "at/link", "chain", .{});
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try dir.realPath(io, &path_buf)];
    const absolute = try Io.Dir.path.join(gpa, &.{ base, "at", "link" });
    defer gpa.free(absolute);
    try dir.symLink(io, absolute, "absolute", .{});
    // `at/below/file` is not there for the first: a link to nothing yet is
    // where the file is made, as git makes it.
    for ([_][]const u8{ "at/link", "chain", "absolute" }) |name| {
        var buf: [64]u8 = undefined;
        var lock = try LockFile.open(gpa, io, dir, .{ .sub_path = name, .buffer = &buf }, .{ .sync = .per_file, .sync_directory = true, .write_pid = true });
        defer lock.deinit(io);
        try dir.access(io, "at/below/file.lock", .{});
        try dir.access(io, "at/below/file~pid.lock", .{});
        const beside = try gpa.print("{s}.lock", .{name});
        defer gpa.free(beside);
        try expect.failure(error.FileNotFound, dir.access(io, beside, .{}));
        // Whoever comes by another name meets the same lock.
        var buf2: [64]u8 = undefined;
        try expect.failure(error.LockHeld, LockFile.open(gpa, io, dir, .{ .sub_path = "at/below/file", .buffer = &buf2 }, .{ .sync = .none }));
        const report = try staleReport(io, dir, name);
        try std.testing.expect(report.held);
        try expect.equal(@as(?u32, currentPid()), report.pid);

        try lock.writeAll(name);
        try lock.commit(io);
        try expect.equal(Io.File.Kind.sym_link, (try statAt(io, dir, name)).?.kind);
        var read_buf: [16]u8 = undefined;
        try std.testing.expectEqualStrings(name, try dir.readFile(io, "at/below/file", &read_buf));
        try std.testing.expect(!try lockHeld(io, dir, name));
    }
    // Asked not to follow, as for a ref, the link is what is replaced.
    var buf: [64]u8 = undefined;
    var lock = try LockFile.open(gpa, io, dir, .{ .sub_path = "chain", .buffer = &buf }, .{ .sync = .none, .follow_links = false });
    defer lock.deinit(io);
    try dir.access(io, "chain.lock", .{});
    try lock.writeAll("own");
    try lock.commit(io);
    try expect.equal(Io.File.Kind.file, (try statAt(io, dir, "chain")).?.kind);
    var read_buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("absolute", try dir.readFile(io, "at/below/file", &read_buf));
}

test "links that lead round to themselves are followed five deep, as git follows them" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    tmp.dir.symLink(io, "b", "a", .{}) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => |e| return e,
    };
    try tmp.dir.symLink(io, "a", "b", .{});
    // git follows five links and locks the name it is at then.
    var buf: [64]u8 = undefined;
    {
        var lock = try LockFile.open(std.testing.allocator, io, tmp.dir, .{ .sub_path = "a", .buffer = &buf }, .{ .sync = .none });
        defer lock.deinit(io);
        try tmp.dir.access(io, "b.lock", .{});
    }
    var it = tmp.dir.iterate();
    var left: usize = 0;
    while (try it.next(io)) |entry| : (left += 1) try expect.equal(Io.File.Kind.sym_link, entry.kind);
    try expect.equal(@as(usize, 2), left);
}

test "a failed lock rename removes the closed lock file" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    try dir.createDir(io, "thing", .default_dir);

    var buf: [64]u8 = undefined;
    var lock = try LockFile.open(gpa, io, dir, .{ .sub_path = "thing", .buffer = &buf }, .{ .sync = .per_file });
    try lock.writer().writeAll("cannot replace a directory\n");
    try expect.failure(error.IsDir, lock.commit(io));
    lock.deinit(io);

    try expect.failure(error.FileNotFound, dir.access(io, "thing.lock", .{}));
}

test "an allocation failure abandons no lock" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var buf: [64]u8 = undefined;

    try expect.failure(
        error.OutOfMemory,
        LockFile.open(failing.allocator(), io, tmp.dir, .{ .sub_path = "thing", .buffer = &buf }, .{ .sync = .per_file }),
    );
    try expect.failure(error.FileNotFound, tmp.dir.access(io, "thing.lock", .{}));
    try expect.equal(failing.allocated_bytes, failing.freed_bytes);
}

test "waiting for a lock gives up with the same named error" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;

    var buf: [64]u8 = undefined;
    var lock = try LockFile.open(gpa, io, dir, .{ .sub_path = "thing", .buffer = &buf }, .{ .sync = .per_file });
    defer lock.deinit(io);

    var buf2: [64]u8 = undefined;
    try expect.failure(
        error.LockHeld,
        LockFile.open(gpa, io, dir, .{ .sub_path = "thing", .buffer = &buf2 }, .{ .sync = .none, .on_contention = .{ .wait = .fromMilliseconds(5) } }),
    );
}

test "a lock waited for backs off on the caller's Io before it gives up, and one not waited for does not" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [64]u8 = undefined;
    var held = try LockFile.open(gpa, io, tmp.dir, .{ .sub_path = "thing", .buffer = &buf }, .{ .sync = .per_file });
    defer held.deinit(io);
    for ([_]OnContention{ .fail, .{ .wait = .fromMilliseconds(5) } }) |on_contention| {
        const faults = try shakedown.FaultIo.init(gpa, io, .{});
        defer faults.deinit();
        var buf2: [64]u8 = undefined;
        try expect.failure(
            error.LockHeld,
            LockFile.open(gpa, faults.io(), tmp.dir, .{ .sub_path = "thing", .buffer = &buf2 }, .{ .sync = .none, .on_contention = on_contention }),
        );
        try expect.equal(on_contention == .wait, faults.count(.sleep) > 0);
    }
}

test "a lock's holder file is given core.sharedRepository's permissions, as the lock is" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [64]u8 = undefined;
    var lock = try LockFile.open(std.testing.allocator, io, tmp.dir, .{ .sub_path = "thing", .buffer = &buf }, .{ .sync = .none, .write_pid = true, .shared = .{ .mode = 0o640 } });
    defer lock.deinit(io);
    for ([_][]const u8{ "thing.lock", "thing~pid.lock" }) |name| {
        const stat = try tmp.dir.statFile(io, name, .{});
        try expect.equal(@as(u32, 0o640), stat.permissions.toMode() & 0o777);
    }
}

test "a read-only object keeps the read bits its file was made with, and core.sharedRepository adds to them" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cases = [_]struct { made: std.posix.mode_t, shared: Shared, want: u32 }{
        .{ .made = 0o644, .shared = .umask, .want = 0o444 },
        // Two umasks at once: neither file takes the process's.
        .{ .made = 0o640, .shared = .umask, .want = 0o440 },
        .{ .made = 0o600, .shared = .umask, .want = 0o400 },
        .{ .made = 0o600, .shared = .group, .want = 0o440 },
        .{ .made = 0o600, .shared = .everybody, .want = 0o444 },
        .{ .made = 0o644, .shared = .{ .mode = 0o640 }, .want = 0o440 },
    };
    for (cases) |case| {
        try tmp.dir.writeFile(io, .{ .sub_path = "object", .data = "x" });
        defer tmp.dir.deleteFile(io, "object") catch {};
        try tmp.dir.setFilePermissions(io, "object", .fromMode(case.made), .{});
        try readOnlyObject(io, tmp.dir, "object", case.shared);
        try expect.equal(case.want, (try tmp.dir.statFile(io, "object", .{})).permissions.toMode() & 0o7777);
    }
    // By a symbolic link, the bits are those of the file it leads to.
    try tmp.dir.writeFile(io, .{ .sub_path = "object", .data = "x" });
    try tmp.dir.setFilePermissions(io, "object", .fromMode(0o600), .{});
    try tmp.dir.symLink(io, "object", "link", .{});
    try readOnlyObject(io, tmp.dir, "link", .umask);
    try expect.equal(@as(u32, 0o400), (try tmp.dir.statFile(io, "object", .{})).permissions.toMode() & 0o7777);
}

test "the umask read by several tasks at once is the process's own, and stays it" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const Reader = struct {
        fn run(want: u32) bool {
            for (0..20_000) |_| if (processUmask() != want) return false;
            return true;
        }
    };
    // Whatever a reader leaves behind, the next test has the umask it had.
    const before = processUmask();
    if (before == 0) return error.SkipZigTest;
    defer _ = std.c.umask(@intCast(before));
    var futures: [4]Io.Future(bool) = undefined;
    var started: usize = 0;
    defer for (futures[0..started]) |*future| {
        _ = future.await(io);
    };
    for (&futures) |*future| {
        future.* = io.concurrent(Reader.run, .{before}) catch return error.SkipZigTest;
        started += 1;
    }
    var same = true;
    for (&futures) |*future| same = future.await(io) and same;
    try std.testing.expect(same);
    try expect.equal(before, processUmask());
}

test "directories made with core.sharedRepository are the ones made without it, a backslash in a name kept" {
    // There a backslash parts two names.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    for ([_]Shared{ .umask, .group }) |shared| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try makeDirs(io, tmp.dir, "a\\b/c", shared);
        var it = tmp.dir.iterate();
        const only = (try it.next(io)).?;
        try std.testing.expectEqualStrings("a\\b", only.name);
        try std.testing.expect(try it.next(io) == null);
        try expect.equal(Io.File.Kind.directory, (try statAt(io, tmp.dir, "a\\b/c")).?.kind);
    }
}

test "a holder file that cannot be made leaves the lock taken, as git's" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A directory where `thing~pid.lock` goes: git 2.56 with core.lockfilePid
    // still takes the lock and writes the file.
    try tmp.dir.createDirPath(io, "thing~pid.lock/in");
    const before = try tmp.dir.statFile(io, "thing~pid.lock", .{});
    var buf: [64]u8 = undefined;
    var lock = try LockFile.open(std.testing.allocator, io, tmp.dir, .{ .sub_path = "thing", .buffer = &buf }, .{ .sync = .none, .write_pid = true, .shared = .{ .mode = 0o600 } });
    defer lock.deinit(io);
    // What stands where the holder file would be is not relic's: its
    // permissions are left as they were.
    try expect.equal(before.permissions, (try tmp.dir.statFile(io, "thing~pid.lock", .{})).permissions);
    try lock.writer().writeAll("new");
    try lock.commit(io);
    var out: [8]u8 = undefined;
    try std.testing.expectEqualStrings("new", try tmp.dir.readFile(io, "thing", &out));
    try expect.failure(error.FileNotFound, tmp.dir.access(io, "thing.lock", .{}));
}

test "a replacement keeps the permissions of the file it replaces only when asked" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "kept", .data = "old", .flags = .{ .permissions = .fromMode(0o600) } });
    try tmp.dir.writeFile(io, .{ .sub_path = "fresh", .data = "old", .flags = .{ .permissions = .fromMode(0o600) } });
    try atomicWrite(io, tmp.dir, "kept", "new", .{ .prefix = ".relic-test-", .permissions = .destination });
    try atomicWrite(io, tmp.dir, "fresh", "new", .{ .prefix = ".relic-test-" });
    try tmp.dir.writeFile(io, .{ .sub_path = "plain", .data = "x" });
    const kept = try tmp.dir.statFile(io, "kept", .{});
    const fresh = try tmp.dir.statFile(io, "fresh", .{});
    const plain = try tmp.dir.statFile(io, "plain", .{});
    try expect.equal(@as(u32, 0o600), kept.permissions.toMode() & 0o777);
    // A new file has the umask's say, as one made beside it.
    try expect.equal(plain.permissions.toMode() & 0o777, fresh.permissions.toMode() & 0o777);
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("new", try tmp.dir.readFile(io, "kept", &buf));
}

test "files and directories are made durable together, and a missing one is the error" {
    const seam = airlock_mod;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "a/b");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a/b/one", .data = "1" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "two", .data = "2" });
    const h = try seam.Seam.create(std.testing.allocator, std.testing.io, .{});
    defer h.destroy();
    const io = h.io();
    try syncAll(std.testing.allocator, io, &.{
        .{ .dir = .of(tmp.dir), .sub_path = "a/b/one" },
        .{ .dir = .of(tmp.dir), .sub_path = "two" },
    }, &.{
        .{ .dir = .of(tmp.dir), .sub_path = "a/b" },
        .{ .dir = .of(tmp.dir), .sub_path = "." },
    });
    // Linux syncs each file with a data sync of its own, and the BSDs with a plain fsync, their
    // full sync; macOS and Windows write each file and directory out and flush the volume once.
    const tag = builtin.target.os.tag;
    if (tag == .linux) {
        try expect.equal(@as(u32, 2), h.count(.sync_data));
    } else if (tag.isDarwin() or tag == .windows) {
        try std.testing.expect(h.count(.sync_writeout) >= 2);
    } else {
        try expect.equal(@as(u32, 2), h.count(.sync_plain));
    }
    h.reset();
    try syncAll(std.testing.allocator, io, &.{}, &.{});
    try expect.equal(@as(u32, 0), h.syncs());
    try expect.failure(error.FileNotFound, syncAll(std.testing.allocator, io, &.{.{ .dir = .of(tmp.dir), .sub_path = "missing" }}, &.{}));
}

/// One of relic's ways to make a file or a directory durable.
const LaneCase = enum {
    file,
    directory,
    together,

    fn sync(case: LaneCase, io: Io, dir: Io.Dir, file: Io.File) !void {
        switch (case) {
            .file => try syncFile(io, file, .{}),
            .directory => try syncDir(io, dir),
            .together => try syncAll(std.testing.allocator, io, &.{.{ .dir = .of(dir), .sub_path = "file" }}, &.{.{ .dir = .of(dir), .sub_path = "." }}),
        }
    }
};

test "a task of reactor's runtime makes each sync on the runtime's sync lane" {
    const gpa = std.testing.allocator;
    for (std.enums.values(LaneCase)) |case| {
        const runtime = try gpa.create(reactor.Runtime);
        defer gpa.destroy(runtime);
        runtime.init(gpa, .{ .workers = 1, .max_tasks = 64, .stack_size = .fromRaw(1 << 20), .report_after = null }) catch |err| switch (err) {
            error.BackendUnavailable => return error.SkipZigTest,
            else => |e| return e,
        };
        defer runtime.deinit();
        const io = runtime.io();
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const file = try tmp.dir.createFile(io, "file", .{});
        defer file.close(io);
        try file.writePositionalAll(io, "contents", 0);
        // The lane makes its threads for the first call it is given.
        const lane = @backingInt(reactor.Runtime.Lane.sync);
        try expect.equal(@as(u32, 0), runtime.stats().lanes[lane].threads);
        var task = try io.concurrent(LaneCase.sync, .{ case, io, tmp.dir, file });
        try task.await(io);
        try std.testing.expect(runtime.stats().lanes[lane].threads > 0);
    }
}

test "a read-only file is replaced and removed, as a lockable one nobody holds must be" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "locked.bin", .data = "old" });
    const st = try tmp.dir.statFile(io, "locked.bin", .{});
    try setFilePermissions(io, tmp.dir, "locked.bin", withReadOnly(st.permissions, true));
    try tmp.dir.writeFile(io, .{ .sub_path = "new.tmp", .data = "new" });
    try rename(io, tmp.dir, "new.tmp", "locked.bin");
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("new", try tmp.dir.readFile(io, "locked.bin", &buf));
    const again = try tmp.dir.statFile(io, "locked.bin", .{});
    try setFilePermissions(io, tmp.dir, "locked.bin", withReadOnly(again.permissions, true));
    try deleteFile(io, tmp.dir, "locked.bin");
    try expect.failure(error.FileNotFound, tmp.dir.access(io, "locked.bin", .{}));
}

/// All errors reported by this namespace.
pub const Error = SyncError || StatError || LockError || CommitError || LockFile.OpenError || Shared.ParseError || SetTimestampsError || HardLinkError || AtomicWriteError || ReadSizedError || Self.StatError || Self.CommitError || Io.Dir.RenameError || Io.Dir.CreateDirPathError || Io.Dir.SetFilePermissionsError || Io.Dir.DeleteFileError || Self.AtomicWriteError || Self.ReadSizedError || Allocator.Error;

test "a changed status-change time says a file may have changed under core.trustCtime and a full check, as in git" {
    const a: Stat = .{ .mtime_sec = 1000, .ctime_sec = 1000, .size = 7 };
    const b: Stat = .{ .mtime_sec = 1000, .ctime_sec = 1001, .size = 7 };
    try std.testing.expect(!a.matches(b, .{ .resolution = .nanosecond }));
    try std.testing.expect(a.matches(b, .{ .trust_ctime = false, .resolution = .nanosecond }));
    try std.testing.expect(a.matches(b, .{ .check = .minimal, .resolution = .nanosecond }));
}

test "a length is kept as git's index keeps it: modulo 2^32, and 2^31 where that is zero and the file is not empty" {
    try expect.equal(@as(u32, 0), Stat.indexSize(0));
    try expect.equal(@as(u32, 21), Stat.indexSize(21));
    try expect.equal(@as(u32, 21), Stat.indexSize((4 << 30) + 21));
    try expect.equal(@as(u32, 1 << 31), Stat.indexSize(4 << 30));
    try expect.equal(@as(u32, 1 << 31), Stat.indexSize(12 << 30));
}

test "an entry past 4 GiB gives its length in full, the index's stat modulo 2^32 and never an empty file's zero" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "big", .{});
    defer file.close(io);
    const cases = [_]struct { length: u64, in_index: u32 }{
        .{ .length = 0, .in_index = 0 },
        .{ .length = (4 << 30) + 21, .in_index = 21 },
        .{ .length = 4 << 30, .in_index = 1 << 31 },
        .{ .length = 8 << 30, .in_index = 1 << 31 },
    };
    for (cases) |case| {
        // Sparse: set long, never written.
        try file.setLength(io, case.length);
        const found = (try statAt(io, tmp.dir, "big")).?;
        try expect.equal(case.length, found.size);
        try expect.equal(case.in_index, found.stat.size);
    }
}

test "a leftover goes though the task is canceled, and the cancel reaches the task after it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "left.lock", .data = "" });
    const Remove = struct {
        fn run(task_io: Io, gate: *Io.Event, dir: Io.Dir) Io.Cancelable!void {
            // Out of the cancel's reach until the cancel is asked for.
            const before = task_io.swapCancelProtection(.blocked);
            gate.waitUncancelable(task_io);
            _ = task_io.swapCancelProtection(before);
            removeLeftover(task_io, dir, "left.lock");
            return task_io.checkCancel();
        }
    };
    var gate: Io.Event = .unset;
    var task = io.concurrent(Remove.run, .{ io, &gate, tmp.dir }) catch return error.SkipZigTest;
    const Open = struct {
        fn run(task_io: Io, g: *Io.Event) !void {
            try task_io.sleep(.fromMilliseconds(50), .awake);
            g.set(task_io);
        }
    };
    var opener = try io.concurrent(Open.run, .{ io, &gate });
    const outcome = task.cancel(io);
    try opener.await(io);
    try expect.failure(error.Canceled, outcome);
    try expect.failure(error.FileNotFound, tmp.dir.access(io, "left.lock", .{}));
}

test "a cancel at any step of the timestamp probe leaves no file of its" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const Probe = struct {
        dir: Io.Dir,
        pub fn setUp(_: *@This(), _: *shakedown.FaultIo) !void {}
        pub fn run(p: *@This(), run_io: Io) !void {
            _ = try probeTimestampResolution(run_io, p.dir);
        }
        pub fn check(p: *@This(), check_io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            try testing_io.cancelKept(check_io, result, injected);
            var it = p.dir.iterate();
            try std.testing.expect(try it.next(std.testing.io) == null);
        }
        pub fn tearDown(_: *@This()) void {}
    };
    var probe: Probe = .{ .dir = tmp.dir };
    try testing_io.everyCancel(std.testing.allocator, std.testing.io, &probe);
}

test "a temporary file and the directory made for one are their owner's alone, as git's are" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena.allocator());
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    try environ.put("TMPDIR", base);
    for ([_]bool{ false, true }) |directory| {
        var temp = try TempFile.create(arena.allocator(), io, &environ, .{ .prefix = "t-", .suffix = "f", .directory = directory }, "secret");
        defer temp.remove(io);
        // The umask may take more away, never give.
        try expect.equal(@as(u32, 0), (try Io.Dir.cwd().statFile(io, temp.path, .{})).permissions.toMode() & 0o077);
        if (temp.dir) |made| try expect.equal(@as(u32, 0), (try Io.Dir.cwd().statFile(io, made, .{})).permissions.toMode() & 0o077);
        try expect.equal(directory, temp.dir != null);
        try std.testing.expectEqualStrings("secret", try Io.Dir.cwd().readFileAlloc(io, temp.path, arena.allocator(), .limited(16)));
    }
}

test "a cancel at any step of making and removing a temporary file leaves nothing of it, and is not dropped" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    try environ.put("TMPDIR", base);
    const Remove = struct {
        environ: *const std.process.Environ.Map,
        dir: Io.Dir,
        pub fn setUp(_: *@This(), _: *shakedown.FaultIo) !void {}
        pub fn run(r: *@This(), run_io: Io) !void {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var temp = try TempFile.create(arena.allocator(), run_io, r.environ, .{ .prefix = "t-", .directory = true, .suffix = "f" }, "x");
            temp.remove(run_io);
        }
        pub fn check(r: *@This(), check_io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            try testing_io.cancelKept(check_io, result, injected);
            var it = r.dir.iterate();
            try std.testing.expect(try it.next(std.testing.io) == null);
        }
        pub fn tearDown(_: *@This()) void {}
    };
    var remove: Remove = .{ .environ = &environ, .dir = tmp.dir };
    try testing_io.everyCancel(gpa, io, &remove);
}

const shakedown = @import("shakedown");
const testing_io = @import("../testing/io.zig");
