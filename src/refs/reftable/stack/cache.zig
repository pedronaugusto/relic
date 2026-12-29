//! A repository's refs as a stack of reftables: `reftable/tables.list`
//! names the tables oldest first, and a ref's value is the one the newest
//! table that mentions it gives -- a tombstone there meaning it is gone.
//!
//! A transaction adds one table. It takes `tables.list.lock` the way git
//! takes it, reads the stack under the lock, checks every expected value,
//! writes the new table beside the others under a name that says which
//! update indexes it covers, and replaces `tables.list` with one more line.
//! Readers never lock: they read `tables.list` and then the tables it
//! names, and a table a concurrent compaction has already removed sends
//! them back to read the list again, which by then names its replacement.
//!
//! After each addition the stack is compacted by git's geometric rule:
//! walking back from the newest table, any run where an older table is not
//! at least twice the size of what follows it is merged into one, so the
//! stack stays logarithmic in the number of transactions. A compaction that
//! reaches the oldest table drops the tombstones, since nothing older is
//! left for them to hide. The sizes the rule compares are this writer's;
//! a log block deflated here is not byte for byte zlib's, so on a stack
//! with logs the point at which a compaction happens can differ from git's
//! by a table, while what every ref and log says does not.
//!
//! `FETCH_HEAD` and `MERGE_HEAD` stay files in a reftable repository, as git
//! keeps them: a transaction writes them under their own `.lock` beside
//! the stack, and no log. Every other pseudoref -- `ORIG_HEAD`,
//! `CHERRY_PICK_HEAD`, `REVERT_HEAD`, `AUTO_MERGE` -- is a ref in the stack,
//! which is where git since 2.45 keeps them.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const builtin = @import("builtin");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../../../hash/hash.zig");
const object = @import("../../../object/object.zig");
const fs = @import("../../../fs/fs.zig");
const disk_names = @import("../../../fs.zig").disk_names;
const input = @import("../../input.zig");
const reftable = @import("../table.zig");
const reflog = @import("../../reflog.zig");
const ref_names = @import("../../../names.zig").ref;
const sorting = @import("../../../sorting.zig");

const Kind = hash.Kind;

/// How the stack writes and compacts. The defaults are git's, and
/// `Repository` fills them in from `reftable.*` in the configuration.
pub const Options = @import("policy.zig").Options;

/// Errors from reading a stack.
pub const Error = @import("policy.zig").Error;

/// How long a reader pauses before it goes back to `tables.list`, a table it
/// names having gone, which only a compaction finishing in between can cause:
/// `first`, then twice as long each time up to `longest`, for `most` in all,
/// git's bound (`reftable_stack_reload_maybe_reuse`).
const reload = struct {
    const Pause = aegis.units.Duration(.millisecond, u32);
    const first: Pause = .literal("1ms");
    const longest: Pause = .literal("100ms");
    const most: Pause = .literal("3s");
};

/// One stack, read: the list, and every table it names open.
///
/// A table is its footer and an open file; its blocks are read with
/// positional reads as a lookup reaches them, through the table's index
/// where it has one, so a lookup costs a few blocks and not the stack.
pub const Stack = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    /// What the files were opened through and are closed through, which
    /// outlives the stack.
    io: Io,
    arena: std.heap.ArenaAllocator,
    kind: Kind,
    /// Oldest first, as `tables.list` has them.
    names: []const []const u8,
    tables: []reftable.Table,
    files: []Io.File,
    /// `tables.list` as it was read.
    list: []const u8,
    /// What a stat of the very list read said, or that there was none.
    seen: Validity = .{ .present = false },
    /// The list read, held open while the stack is: until then the system
    /// gives its inode to no other file, so a list put in its place is never
    /// taken for it. None on Windows, where a file held open can keep others
    /// from replacing it, and a file's number counts its reuses.
    list_file: ?fs.OwnedFile = null,

    fn empty(gpa: Allocator, io: Io, kind: Kind) Stack {
        return .{
            .gpa = gpa,
            .io = io,
            .arena = .init(gpa),
            .kind = kind,
            .names = &.{},
            .tables = &.{},
            .files = &.{},
            .list = "",
        };
    }

    /// Read the stack in `dir`, the `reftable` directory. A directory with
    /// no `tables.list` is an empty stack.
    pub fn load(gpa: Allocator, io: Io, dir: Io.Dir, kind: Kind) ErrorNamespace.Error!Stack {
        return loadReusing(gpa, io, dir, kind, null);
    }

    /// Read the stack again, keeping open every table the new list still
    /// names -- a table never changes once written -- and closing the rest.
    /// This is git's reload: after a transaction one table is new, and after
    /// a compaction a few are replaced by one.
    fn loadReusing(gpa: Allocator, io: Io, dir: Io.Dir, kind: Kind, old: ?*Stack) ErrorNamespace.Error!Stack {
        // The list the last try read, which names a table that was gone.
        var stale: ?[]u8 = null;
        defer if (stale) |text| gpa.free(text);
        var pause = reload.first;
        var waited: reload.Pause = .fromRaw(0);
        while (true) {
            return tryLoad(gpa, io, dir, kind, old, &stale) catch |err| switch (err) {
                error.FileNotFound => {
                    if (waited.compare(reload.most) != .lt) return error.ReftableMissing;
                    try io.sleep(pause.toIoDuration(), .awake);
                    waited = waited.saturatingAdd(pause);
                    pause = pause.saturatingAdd(pause);
                    if (pause.compare(reload.longest) == .gt) pause = reload.longest;
                    continue;
                },
                else => |e| return e,
            };
        }
    }

    /// One try of `loadReusing`: `FileNotFound` for a table that is gone
    /// from a list `stale` is not, which is then kept there, and
    /// `ReftableMissing` where the list is `stale` again: no compaction has
    /// taken the table.
    fn tryLoad(gpa: Allocator, io: Io, dir: Io.Dir, kind: Kind, old: ?*Stack, stale: *?[]u8) (ErrorNamespace.Error || error{FileNotFound})!Stack {
        var stack: Stack = .empty(gpa, io, kind);
        errdefer {
            if (stack.list_file) |*file| file.deinit(io);
            stack.arena.deinit();
        }
        const arena = stack.arena.allocator();
        if (!try stack.readList(dir)) {
            if (old) |o| o.closeUnclaimed(&.{});
            return stack;
        }
        const text = stack.list;

        // git's `parse_names`: every name ends with a newline, the last
        // one too, and a list that does not is a format error.
        if (text.len > 0 and text[text.len - 1] != '\n') return error.MalformedTablesList;
        var names: std.ArrayList([]const u8) = .empty;
        // A table named twice is a list no writer leaves: its records would
        // count twice, and a compaction of one would take the other's file.
        var named: std.StringHashMapUnmanaged(void) = .empty;
        defer named.deinit(gpa);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const name = (try checkTableName(line)).bytes;
            if ((try named.getOrPut(gpa, name)).found_existing) return error.MalformedTablesList;
            try names.append(arena, name);
        }
        const tables = try arena.alloc(reftable.Table, names.items.len);
        const files = try arena.alloc(Io.File, names.items.len);
        // Which tables this load opened itself, and so closes on failure.
        const opened = try arena.alloc(bool, names.items.len);
        @memset(opened, false);
        errdefer for (files, opened) |f, mine| {
            if (mine) f.close(io);
        };
        for (names.items, tables, files, opened) |name, *table, *file, *mine| {
            if (old) |o| {
                if (o.indexOf(name)) |at| {
                    table.* = o.tables[at];
                    file.* = o.files[at];
                    continue;
                }
            }
            file.* = dir.openFile(io, name, .{}) catch |err| switch (err) {
                error.FileNotFound => {
                    if (stale.*) |before| if (std.mem.eql(u8, before, text)) return error.ReftableMissing;
                    const read = try gpa.dupe(u8, text);
                    if (stale.*) |before| gpa.free(before);
                    stale.* = read;
                    return error.FileNotFound;
                },
                else => |e| return e,
            };
            mine.* = true;
            table.* = try reftable.Table.open(io, file.*, kind);
        }
        stack.names = try names.toOwnedSlice(arena);
        stack.tables = tables;
        stack.files = files;
        if (old) |o| o.closeUnclaimed(stack.names);
        return stack;
    }

    /// `tables.list` in `dir`, read into the stack with the stat of the file
    /// it was read from, and that file held; whether there is one.
    fn readList(s: *Stack, dir: Io.Dir) ErrorNamespace.Error!bool {
        const file = dir.openFile(s.io, "tables.list", .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.IsDir => return false,
            else => |e| return e,
        };
        var held = false;
        defer if (!held) file.close(s.io);
        const st = try file.stat(s.io);
        s.list = input.opened(s.io, file, st.size, s.arena.allocator(), .tables_list) catch |err| switch (err) {
            error.IsDir => return false,
            else => |e| return e,
        };
        s.seen = .from(st);
        if (builtin.target.os.tag != .windows) {
            s.list_file = .init(file);
            held = true;
        }
        return true;
    }

    fn indexOf(s: *const Stack, name: []const u8) ?usize {
        for (s.names, 0..) |n, i| {
            if (std.mem.eql(u8, n, name)) return i;
        }
        return null;
    }

    /// Close the list, and the tables `keep` does not name, whose files a
    /// reload has not taken over.
    fn closeUnclaimed(s: *Stack, keep: []const []const u8) void {
        if (s.list_file) |*file| file.deinit(s.io);
        s.list_file = null;
        for (s.names, s.files) |name, file| {
            var kept = false;
            for (keep) |k| {
                if (std.mem.eql(u8, k, name)) kept = true;
            }
            if (!kept) file.close(s.io);
        }
        s.files = &.{};
    }

    /// Release the stack and close its tables.
    pub fn deinit(s: *Stack) void {
        if (s.list_file) |*file| file.deinit(s.io);
        for (s.files) |f| f.close(s.io);
        s.arena.deinit();
        s.* = undefined;
    }

    /// The highest update index any table covers, or zero for an empty
    /// stack. The next addition takes the one after it.
    pub fn maxUpdateIndex(s: *const Stack) u64 {
        var max: u64 = 0;
        for (s.tables) |t| max = @max(max, t.updates.max);
        return max;
    }

    /// The update index after the stack's newest, which the next table
    /// written on it takes.
    pub fn nextUpdateIndex(s: *const Stack) error{UpdateIndexOutOfRange}!u64 {
        const next = aegis.int.Checked(u64).init(s.maxUpdateIndex()).add(1) catch return error.UpdateIndexOutOfRange;
        return next.raw();
    }

    /// The newest record for `name`, tombstone included, or `null` when no
    /// table mentions it. The name is `name`; a symbolic target is copied
    /// with `out`.
    pub const LookupOptions = struct { out: Allocator };
    pub fn lookup(s: *const Stack, gpa: Allocator, name: []const u8, options: LookupOptions) ErrorNamespace.Error!?reftable.RefRecord {
        const out = options.out;
        var i = s.tables.len;
        while (i > 0) {
            i -= 1;
            var it = try s.tables[i].seek(gpa, .ref, name);
            defer it.deinit();
            const found = (try it.nextRef()) orelse continue;
            if (!std.mem.eql(u8, found.name, name)) continue;
            var record = found;
            record.name = name;
            if (found.value == .symbolic) record.value = .{ .symbolic = try out.dupe(u8, found.value.symbolic) };
            return record;
        }
        return null;
    }

    pub const RefsOptions = struct { arena: Allocator, include_deletions: bool = false };

    /// Every live ref beginning with `prefix`, newest record for each name,
    /// sorted by name. The records and their names live in `arena`.
    pub fn refsWithPrefix(s: *const Stack, gpa: Allocator, prefix: []const u8, options: RefsOptions) ErrorNamespace.Error![]reftable.RefRecord {
        const arena = options.arena;
        const include_deletions = options.include_deletions;
        return mergedRefs(gpa, arena, s.tables, prefix, include_deletions);
    }

    /// The log entries for `name`, newest first, the newest record for each
    /// update index winning and tombstones taken out. The strings live in
    /// `arena`.
    pub const LogsOptions = struct { arena: Allocator };
    pub fn logsFor(s: *const Stack, gpa: Allocator, name: []const u8, options: LogsOptions) ErrorNamespace.Error![]reftable.LogRecord {
        const arena = options.arena;
        const start = try reftable.logKey(gpa, name, std.math.maxInt(u64));
        defer gpa.free(start);
        var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer seen.deinit(gpa);
        var out: std.ArrayList(reftable.LogRecord) = .empty;
        var i = s.tables.len;
        while (i > 0) {
            i -= 1;
            var it = try s.tables[i].seek(gpa, .log, start);
            defer it.deinit();
            while (try it.nextLog()) |record| {
                if (!std.mem.eql(u8, record.name, name)) break;
                const gop = try seen.getOrPut(gpa, record.update_index);
                if (gop.found_existing) continue;
                if (record.value == .deletion) continue;
                try out.append(arena, try copyLog(arena, record));
            }
        }
        try sorting.stable(reftable.LogRecord, gpa, out.items, {}, newerFirst);
        return out.items;
    }

    /// Whether `logsFor` would find an entry for `name`, asked of the newest
    /// tables first and answered by the first entry no tombstone takes out.
    pub fn hasLog(s: *const Stack, gpa: Allocator, name: []const u8) ErrorNamespace.Error!bool {
        const start = try reftable.logKey(gpa, name, std.math.maxInt(u64));
        defer gpa.free(start);
        var gone: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer gone.deinit(gpa);
        var i = s.tables.len;
        while (i > 0) {
            i -= 1;
            var it = try s.tables[i].seek(gpa, .log, start);
            defer it.deinit();
            while (try it.nextLog()) |record| {
                if (!std.mem.eql(u8, record.name, name)) break;
                if (record.value == .deletion) {
                    try gone.put(gpa, record.update_index, {});
                } else if (!gone.contains(record.update_index)) return true;
            }
        }
        return false;
    }
};

/// The newest record for each ref beginning with `prefix` across `tables`,
/// oldest first, sorted by name; tombstones kept only when asked for.
fn mergedRefs(gpa: Allocator, arena: Allocator, tables: []const reftable.Table, prefix: []const u8, include_deletions: bool) Error![]reftable.RefRecord {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);
    var out: std.ArrayList(reftable.RefRecord) = .empty;
    var i = tables.len;
    while (i > 0) {
        i -= 1;
        var it = try tables[i].seek(gpa, .ref, prefix);
        defer it.deinit();
        while (try it.nextRef()) |record| {
            if (!std.mem.startsWith(u8, record.name, prefix)) break;
            if (seen.contains(record.name)) continue;
            const name = try arena.dupe(u8, record.name);
            try seen.put(gpa, name, {});
            if (record.value == .deletion and !include_deletions) continue;
            var copy = record;
            copy.name = name;
            if (record.value == .symbolic) copy.value = .{ .symbolic = try arena.dupe(u8, record.value.symbolic) };
            try out.append(arena, copy);
        }
    }
    // Unique: `seen` kept each name once.
    std.mem.sortUnstable(reftable.RefRecord, out.items, {}, lessThanRef);
    return out.items;
}

/// Every log record of every ref across `tables`, newest record for each
/// key, sorted by key; tombstones kept unless `drop_deletions`. For
/// compaction.
fn allLogs(gpa: Allocator, arena: Allocator, tables: []const reftable.Table, drop_deletions: bool) Error![]reftable.LogRecord {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);
    var out: std.ArrayList(reftable.LogRecord) = .empty;
    var i = tables.len;
    while (i > 0) {
        i -= 1;
        var it = try tables[i].iterate(gpa, .log);
        defer it.deinit();
        while (try it.nextLog()) |record| {
            const key = try reftable.logKey(arena, record.name, record.update_index);
            const gop = try seen.getOrPut(gpa, key);
            if (gop.found_existing) continue;
            if (record.value == .deletion and drop_deletions) continue;
            try out.append(arena, try copyLog(arena, record));
        }
    }
    try sorting.stable(reftable.LogRecord, gpa, out.items, {}, logOrder);
    return out.items;
}

fn copyLog(arena: Allocator, record: reftable.LogRecord) Allocator.Error!reftable.LogRecord {
    var copy = record;
    copy.name = try arena.dupe(u8, record.name);
    switch (record.value) {
        .deletion => {},
        .update => |u| {
            copy.value.update.name = try arena.dupe(u8, u.name);
            copy.value.update.email = try arena.dupe(u8, u.email);
            copy.value.update.message = try arena.dupe(u8, u.message);
        },
    }
    return copy;
}

fn lessThanRef(_: void, a: reftable.RefRecord, b: reftable.RefRecord) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

fn newerFirst(_: void, a: reftable.LogRecord, b: reftable.LogRecord) bool {
    return a.update_index > b.update_index;
}

/// A log's key order: by name, then newest first.
fn logOrder(_: void, a: reftable.LogRecord, b: reftable.LogRecord) bool {
    const by_name = std.mem.order(u8, a.name, b.name);
    if (by_name != .eq) return by_name == .lt;
    return a.update_index > b.update_index;
}

/// A table's name as `tables.list` or the directory gives it, before
/// `checkTableName` has let it through.
const UntrustedName = aegis.input.Untrusted([]const u8);

/// A name with a table's shape (`isTableName`): a file in the reftable
/// directory and nothing past it. `checkTableName` makes one of a name
/// read, `foundTableName` one of a file found in the directory, and
/// `tableName` one it forms, which has git's shape.
pub const TableName = struct { bytes: []const u8 };

fn parseTableName(_: void, raw: []const u8) error{MalformedTablesList}!TableName {
    if (!isTableName(raw)) return error.MalformedTablesList;
    return .{ .bytes = raw };
}

/// `raw` as a table's name, or `MalformedTablesList`.
fn checkTableName(raw: []const u8) error{MalformedTablesList}!TableName {
    return UntrustedName.init(raw).parse({}, parseTableName);
}

/// A file the reftable directory holds as a table's name, or `null` for
/// one with another name, which is no table (`tables.list`, a lock).
fn foundTableName(raw: []const u8) ?TableName {
    if (!isTableName(raw)) return null;
    return .{ .bytes = raw };
}

/// Whether `name` has the shape of a table's name:
/// `0x<12 hex>-0x<12 hex>-<8 hex>.ref`, which is what git writes, or
/// anything else ending `.ref` without a slash, which it also reads, and
/// one a file on this system can have.
fn isTableName(name: []const u8) bool {
    if (!std.mem.endsWith(u8, name, ".ref") or disk_names.tooLong(name)) return false;
    if (std.mem.findAny(u8, name, "/\\") != null) return false;
    if (std.mem.eql(u8, name, ".ref") or name[0] == '.') return false;
    return true;
}

/// A table's file name, as git forms it.
fn tableName(io: Io, buf: *[64]u8, min: u64, max: u64) TableName {
    var random: [4]u8 = undefined;
    io.random(&random);
    const printed = std.mem.print(buf, "0x{x:0>12}-0x{x:0>12}-{x:0>8}.ref", .{
        min,
        max,
        std.mem.readInt(u32, &random, .little),
    }) catch |err| switch (err) {
        error.NoSpaceLeft => aegis.assert.never("two u64 of at most sixteen hex digits, a u32 of eight and fourteen bytes fit 64"),
    };
    // Hex digits, dashes and `.ref`: no slash, and no leading dot.
    return .{ .bytes = printed };
}

//=========================================================================
// The ref store's side
//=========================================================================

/// The stacks a store has read, kept from one call to the next.
///
/// A daemon that holds a repository for days and reads its refs all the
/// time should not read `tables.list` and open every table for each read.
/// This keeps them, and on each read looks at `tables.list`'s stat: the same
/// file, size and time as the list it read, and holds open, means nothing
/// changed; otherwise the list is read again, keeping the tables it still
/// names open. That is how git's stack decides to reload. The
/// cache is behind a lock, since a daemon reads from many tasks; a
/// transaction reads its own stacks under its lock and does not touch it.
pub const Cache = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    held: aegis.BlockingGuarded(Held) = .init(.{}),

    /// What the lock guards.
    pub const Held = struct {
        stacks: ?Stacks = null,
        reloads: u64 = 0,
    };

    pub const Guard = aegis.BlockingGuarded(Held).Guard;

    /// An empty cache; nothing is read until the first lookup.
    pub fn init(gpa: Allocator) Cache {
        return .{ .gpa = gpa };
    }

    /// Close every table and release the cache.
    pub fn deinit(c: *Cache) void {
        if (c.held.teardown().stacks) |*st| st.deinit();
        c.* = undefined;
    }

    /// How many times a read found the stack changed and reloaded it, for
    /// a caller or a test that wants to see the cache working.
    pub fn reloads(c: *Cache, io: Io) u64 {
        var guard = c.held.acquireUncancelable(io);
        defer guard.deinit(io);
        return guard.value().reloads;
    }

    /// Bring the stacks up to date with the disk, under the guard taken
    /// from this cache.
    fn refresh(c: *Cache, guard: *const Guard, io: Io, store: anytype) ErrorNamespace.Error!*const Stacks {
        const h = guard.value();
        const main_now = try Validity.of(io, store.commonDir());
        const worktree_now: ?Validity = if (isLinked(store)) try Validity.of(io, store.gitDir()) else null;
        if (h.stacks) |*st| {
            const main_same = st.main.seen.eql(main_now);
            const worktree_same = if (worktree_now) |now| st.worktree.?.seen.eql(now) else true;
            if (main_same and worktree_same) return st;
            // Reload only what moved.
            h.reloads += 1;
            if (!main_same) {
                const fresh = try reloadIn(c.gpa, io, store.commonDir(), store.objectFormat(), &st.main);
                st.main.arena.deinit();
                st.main = fresh;
            }
            if (!worktree_same) {
                const fresh = try reloadIn(c.gpa, io, store.gitDir(), store.objectFormat(), &st.worktree.?);
                st.worktree.?.arena.deinit();
                st.worktree = fresh;
            }
        } else {
            h.stacks = try Stacks.open(c.gpa, io, store);
        }
        return &h.stacks.?;
    }
};

/// A file's time as a stat gives it: the real clock, to the nanosecond.
const FileTime = aegis.units.Instant(.real, .nanosecond, i96);

/// What a stat of `tables.list` says: enough to tell that it was replaced.
/// A list is only ever replaced by a rename, so the file's identity changes
/// with every write while the one read is held open (`Stack.list_file`); its
/// size and time are checked as well, as git's are.
const Validity = struct {
    present: bool,
    inode: Io.File.INode = 0,
    size: u64 = 0,
    mtime: FileTime = .fromRaw(0),

    fn of(io: Io, parent: Io.Dir) Error!Validity {
        const st = parent.statFile(io, "reftable/tables.list", .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return .{ .present = false },
            error.Canceled => return error.Canceled,
            else => return error.ReftableMissing,
        };
        return .from(st);
    }

    fn from(st: Io.File.Stat) Validity {
        return .{ .present = true, .inode = st.inode, .size = st.size, .mtime = .fromTimestamp(st.mtime, .exact) };
    }

    fn eql(a: Validity, b: Validity) bool {
        return a.present == b.present and a.inode == b.inode and a.size == b.size and a.mtime.eql(b.mtime);
    }
};

/// The stacks one read works on: the cache's, under its lock, or a set
/// read for this call when the store has no cache.
/// The per-worktree stack and the shared one, for a store. In the main
/// worktree they are one stack.
const Stacks = struct {
    main: Stack,
    worktree: ?Stack,

    fn open(gpa: Allocator, io: Io, store: anytype) Error!Stacks {
        var main = try loadIn(gpa, io, store.commonDir(), store.objectFormat());
        errdefer main.deinit();
        const worktree: ?Stack = if (isLinked(store)) try loadIn(gpa, io, store.gitDir(), store.objectFormat()) else null;
        return .{ .main = main, .worktree = worktree };
    }

    fn deinit(s: *Stacks) void {
        s.main.deinit();
        if (s.worktree) |*w| w.deinit();
        s.* = undefined;
    }

    fn forName(s: *const Stacks, name: []const u8) *const Stack {
        if (s.worktree) |*w| {
            if (ref_names.isCurrentWorktree(name)) return w;
        }
        return &s.main;
    }
};

fn loadIn(gpa: Allocator, io: Io, parent: Io.Dir, kind: Kind) Error!Stack {
    return reloadIn(gpa, io, parent, kind, null);
}

fn reloadIn(gpa: Allocator, io: Io, parent: Io.Dir, kind: Kind, old: ?*Stack) Error!Stack {
    var dir = parent.openDir(io, "reftable", .{}) catch |err| switch (err) {
        error.FileNotFound => {
            if (old) |o| o.closeUnclaimed(&.{});
            return .empty(gpa, io, kind);
        },
        else => |e| return e,
    };
    defer dir.close(io);
    return Stack.loadReusing(gpa, io, dir, kind, old);
}

fn isLinked(store: anytype) bool {
    return store.gitDir().handle != store.commonDir().handle;
}

pub const internal = struct {
    pub const hash = Self.hash;
    pub const object = Self.object;
    pub const fs = Self.fs;
    pub const reftable = Self.reftable;
    pub const reflog = Self.reflog;

    pub const mergedRefs = Self.mergedRefs;
    pub const allLogs = Self.allLogs;
    pub const copyLog = Self.copyLog;
    pub const lessThanRef = Self.lessThanRef;
    pub const newerFirst = Self.newerFirst;
    pub const logOrder = Self.logOrder;
    pub const checkTableName = Self.checkTableName;
    pub const foundTableName = Self.foundTableName;
    pub const tableName = Self.tableName;
    pub const Validity = Self.Validity;
    pub const Stacks = Self.Stacks;
    pub const loadIn = Self.loadIn;
    pub const reloadIn = Self.reloadIn;
    pub const isLinked = Self.isLinked;
    pub const refresh = Cache.refresh;
    pub const open = Self.Stacks.open;
    pub const deinit = Self.Stacks.deinit;
    pub const forName = Self.Stacks.forName;
    pub const empty = Stack.empty;
    pub const closeUnclaimed = Stack.closeUnclaimed;
};

test "a tables.list whose last name has no newline is refused, as git's parse_names refuses it, and so is one that names a table twice" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "tables.list", .data = "0x000000000001-0x000000000001-01234567.ref" });
    try expect.failure(error.MalformedTablesList, Stack.load(gpa, io, tmp.dir, .sha1));
    // A table is named once: the file is there, and is not opened twice.
    const name = "0x000000000001-0x000000000001-01234567.ref";
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tables.list", .data = name ++ "\n" ++ name ++ "\n" });
    try expect.failure(error.MalformedTablesList, Stack.load(gpa, io, tmp.dir, .sha1));
    // Empty is an empty stack.
    try tmp.dir.writeFile(io, .{ .sub_path = "tables.list", .data = "" });
    var empty = try Stack.load(gpa, io, tmp.dir, .sha1);
    defer empty.deinit();
}
