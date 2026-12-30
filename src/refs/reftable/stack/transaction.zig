const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const hash = @import("../../../hash/hash.zig");
const Oid = hash.Oid;
const Kind = hash.Kind;
const fs = @import("../../../fs/fs.zig");
const input = @import("../../input.zig");
const reftable = @import("../table.zig");
const reflog = @import("../../reflog.zig");
const crud = @import("../../../object/crud.zig");
const refs = @import("../../value.zig");
const cache = @import("cache.zig");
pub const Options = @import("policy.zig").Options;
pub const Error = @import("policy.zig").Error;
const ref_names = @import("../../../names.zig").ref;
const order = @import("../../../text.zig").order;
const sorting = @import("../../../sorting.zig");
const Stack = cache.Stack;
const Cache = cache.Cache;
const mergedRefs = cache.internal.mergedRefs;
const allLogs = cache.internal.allLogs;
const lessThanRef = cache.internal.lessThanRef;
const logOrder = cache.internal.logOrder;
const foundTableName = cache.internal.foundTableName;
const tableName = cache.internal.tableName;
const Stacks = cache.internal.Stacks;
const loadIn = cache.internal.loadIn;
const isLinked = cache.internal.isLinked;
const View = struct {
    guard: ?Cache.Guard,
    owned: ?Stacks,
    stacks: *const Stacks,

    fn acquire(gpa: Allocator, io: Io, store: anytype, owned: *?Stacks) Error!View {
        if (store.state.cache) |c| {
            var guard = try c.held.acquire(io);
            errdefer guard.deinit(io);
            const st = try cache.internal.refresh(c, &guard, io, store);
            return .{ .guard = guard, .owned = null, .stacks = st };
        }
        owned.* = try cache.internal.open(gpa, io, store);
        return .{ .guard = null, .owned = null, .stacks = &owned.*.? };
    }

    fn release(v: *View, io: Io, owned: *?Stacks) void {
        if (v.guard) |*guard| guard.deinit(io);
        if (owned.*) |*st| cache.internal.deinit(st);
        owned.* = null;
    }
};
/// `Store.read` over reftable. The returned target of a symbolic ref is
/// the caller's.
pub fn read(gpa: Allocator, io: Io, store: anytype, name: []const u8) refs.ReadError!?refs.Ref {
    var owned: ?Stacks = null;
    var view = try View.acquire(gpa, io, store, &owned);
    defer view.release(io, &owned);
    return readIn(gpa, view.stacks, name);
}

fn readIn(gpa: Allocator, stacks: *const Stacks, name: []const u8) refs.ReadError!?refs.Ref {
    return refFrom(gpa, cache.internal.forName(stacks, name), name);
}

/// `name`'s value in one stack, or `null`.
fn refFrom(gpa: Allocator, stack: *const Stack, name: []const u8) refs.ReadError!?refs.Ref {
    const record = (try stack.lookup(gpa, name, .{ .out = gpa })) orelse return null;
    return switch (record.value) {
        .deletion => null,
        .direct => |oid| .{ .direct = oid },
        .peeled => |p| .{ .direct = p.value },
        .symbolic => |target| .{ .symbolic = target },
    };
}

/// A ref another worktree keeps for itself, reached as
/// `main-worktree/<name>` or `worktrees/<id>/<name>`: the main worktree's
/// in the shared stack, a linked worktree's in its own, which is read for
/// this call. The returned target of a symbolic ref is the caller's.
pub fn readOtherWorktree(gpa: Allocator, io: Io, store: anytype, where: ref_names.WorktreeRef) refs.ReadError!?refs.Ref {
    switch (where.owner) {
        .main => {
            var owned: ?Stacks = null;
            var view = try View.acquire(gpa, io, store, &owned);
            defer view.release(io, &owned);
            return refFrom(gpa, &view.stacks.main, where.bare);
        },
        .other => {
            var stack = (try loadWorktree(gpa, io, store, where.id)) orelse return null;
            defer stack.deinit();
            return refFrom(gpa, &stack, where.bare);
        },
        // unreachable: the store reads the names of its own worktree, and the shared ones, itself
        .current, .shared => unreachable,
    }
}

/// The stack of the linked worktree `id`, read now, or `null` when there
/// is no such worktree. An id that is no one component of a ref's name,
/// which `worktrees/<id>` would take out of `worktrees/`, is refused.
fn loadWorktree(gpa: Allocator, io: Io, store: anytype, id: []const u8) refs.ReadError!?Stack {
    const component = ref_names.checked(id, .ref) catch return error.InvalidRefName;
    if (std.mem.findScalar(u8, component.bytes, '/') != null) return error.InvalidRefName;
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = std.mem.print(&path_buffer, "worktrees/{s}", .{component.bytes}) catch return null;
    var admin = store.commonDir().openDir(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.NameTooLong => return null,
        else => |e| return e,
    };
    defer admin.close(io);
    const stack = try loadIn(gpa, io, admin, store.objectFormat());
    return stack;
}

/// The log records of `name`, newest first, wherever its worktree keeps
/// them: this worktree's stack, the shared one, or another worktree's.
fn logRecords(gpa: Allocator, arena: Allocator, io: Io, store: anytype, name: []const u8) refs.ReadError![]reftable.LogRecord {
    const where = ref_names.parseWorktreeRef(name);
    if (where.owner == .other) {
        if (where.bare.len == 0) return &.{};
        var stack = (try loadWorktree(gpa, io, store, where.id)) orelse return &.{};
        defer stack.deinit();
        return stack.logsFor(gpa, where.bare, .{ .arena = arena });
    }
    var owned: ?Stacks = null;
    var view = try View.acquire(gpa, io, store, &owned);
    defer view.release(io, &owned);
    if (where.owner == .main) return view.stacks.main.logsFor(gpa, where.bare, .{ .arena = arena });
    return cache.internal.forName(view.stacks, name).logsFor(gpa, name, .{ .arena = arena });
}

/// Follow symbolic refs through the stacks until an object name, with the
/// transaction's own new values taking precedence. `null` for a name that
/// is not there, which is an unborn branch's shape, and for a chain that
/// goes round, as `Store.resolveUnbroken` has it: a transaction may give
/// each ref of it another value.
fn resolveIn(gpa: Allocator, stacks: *const Stacks, name: []const u8, pending: anytype) refs.ReadError!?Oid {
    // The target the stacks gave last, which `current` may be; one of the
    // transaction's own values is the transaction's.
    var owned: ?[]const u8 = null;
    defer if (owned) |text| gpa.free(text);
    var current: []const u8 = name;
    var depth: u8 = 0;
    while (depth <= refs.max_symbolic_depth) : (depth += 1) {
        var value: ?refs.Ref = null;
        var overridden = false;
        const Maybe = if (@TypeOf(pending) == @TypeOf(null)) ?*const struct { edits: struct { items: []const refs.Edit }, by_name: std.StringHashMapUnmanaged(usize) } else if (@typeInfo(@TypeOf(pending)) == .optional) @TypeOf(pending) else ?@TypeOf(pending);
        const maybe: Maybe = pending;
        if (maybe) |tx| if (tx.by_name.get(current)) |at| if (!tx.edits.items[at].rejected) {
            overridden = true;
            value = tx.edits.items[at].new;
        };
        if (!overridden) value = try readIn(gpa, stacks, current);
        const found = value orelse return null;
        switch (found) {
            .direct => |oid| return oid,
            .symbolic => |target| {
                if (!overridden) {
                    if (owned) |text| gpa.free(text);
                    owned = target;
                }
                current = target;
            },
        }
    }
    return null;
}

/// `Store.list` over reftable.
pub fn list(gpa: Allocator, io: Io, store: anytype, prefix: []const u8) refs.ReadError!refs.Listing {
    var owned: ?Stacks = null;
    var view = try View.acquire(gpa, io, store, &owned);
    defer view.release(io, &owned);
    const stacks = view.stacks;

    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var entries: std.ArrayList(refs.Named) = .empty;
    var broken: std.ArrayList(refs.Broken) = .empty;

    const sources = [_]?*const Stack{ &stacks.main, if (stacks.worktree) |*w| w else null };
    for (sources, 0..) |maybe, which| {
        const stack = maybe orelse continue;
        const records = try stack.refsWithPrefix(gpa, prefix, .{ .arena = arena, .include_deletions = false });
        for (records) |record| {
            // In a linked worktree the shared stack's per-worktree refs are
            // the main worktree's, and the worktree's own stack holds only
            // per-worktree refs.
            if (stacks.worktree != null and ref_names.isCurrentWorktree(record.name) != (which == 1)) continue;
            // A name no ref may have is listed apart, as git's reftable
            // backend marks it broken.
            if (!ref_names.checkFormat(record.name, .{ .allow_onelevel = true })) {
                try broken.append(arena, .{ .name = record.name, .why = if (ref_names.isSafe(record.name)) .bad_name else .unsafe_name });
                continue;
            }
            try entries.append(arena, .{
                .name = record.name,
                .target = switch (record.value) {
                    .direct => |oid| .{ .direct = oid },
                    .peeled => |p| .{ .direct = p.value },
                    .symbolic => |t| .{ .symbolic = try arena.dupe(u8, t) },
                    .deletion => unreachable,
                },
                .peeled = if (record.value == .peeled) record.value.peeled.target else null,
                .loose = false,
            });
        }
    }
    try sorting.stable(refs.Named, gpa, entries.items, {}, lessThanNamed);
    try sorting.stable(refs.Broken, gpa, broken.items, {}, lessThanBroken);
    return .{ .gpa = gpa, .arena = arena_instance.state, .entries = entries.items, .broken = broken.items };
}

fn lessThanNamed(_: void, a: refs.Named, b: refs.Named) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

fn lessThanBroken(_: void, a: refs.Broken, b: refs.Broken) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

/// Errors from `readLog`.
pub const ReadLogError = refs.ReadError || reflog.ReadError;

/// `Store.logNames` over reftable: each name a log record of the stacks
/// holds, the marker of an empty log included, as git's reflog iterator
/// yields them; in a linked worktree its own stack's for its own refs and
/// the shared stack's for the rest. Sorted, in `arena`.
pub fn logNames(gpa: Allocator, arena: Allocator, io: Io, store: anytype, every_worktree: bool) ReadLogError![]const []const u8 {
    var owned: ?Stacks = null;
    var view = try View.acquire(gpa, io, store, &owned);
    defer view.release(io, &owned);
    const stacks = view.stacks;
    var out: std.ArrayList([]const u8) = .empty;
    const sources = [_]?*const Stack{ &stacks.main, if (stacks.worktree) |*w| w else null };
    for (sources, 0..) |maybe, which| {
        const stack = maybe orelse continue;
        for (try allLogs(gpa, arena, stack.tables, true)) |record| {
            if (stacks.worktree != null and ref_names.isCurrentWorktree(record.name) != (which == 1)) continue;
            if (out.items.len != 0 and std.mem.eql(u8, out.items[out.items.len - 1], record.name)) continue;
            try out.append(arena, record.name);
        }
    }
    if (every_worktree) {
        // The main worktree's own logs, seen from a linked one, and each
        // other linked worktree's from its own stack.
        if (stacks.worktree != null) try ownLogNames(gpa, arena, &stacks.main, "main-worktree/", &out);
        for (try store.otherWorktrees(arena, io)) |id| {
            var stack = (try loadWorktree(gpa, io, store, id)) orelse continue;
            defer stack.deinit();
            try ownLogNames(gpa, arena, &stack, try arena.print("worktrees/{s}/", .{id}), &out);
        }
    }
    order.bytes([]const u8, out.items);
    return out.items;
}

/// The names of the per-worktree logs `stack` holds, each once, with
/// `prefix`.
fn ownLogNames(gpa: Allocator, arena: Allocator, stack: *const Stack, prefix: []const u8, out: *std.ArrayList([]const u8)) ReadLogError!void {
    var last: []const u8 = "";
    for (try allLogs(gpa, arena, stack.tables, true)) |record| {
        if (!ref_names.isCurrentWorktree(record.name) or std.mem.eql(u8, last, record.name)) continue;
        last = record.name;
        try out.append(arena, try std.mem.concat(arena, u8, &.{ prefix, record.name }));
    }
}

/// `Store.readLog` over reftable: the entries oldest first, as the files
/// backend's log is. An entry whose old and new names are both zero is the
/// marker git writes to say a log exists, and is not an entry.
pub fn readLog(gpa: Allocator, io: Io, store: anytype, name: []const u8) ReadLogError!reflog.Log {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const records = try logRecords(gpa, arena_instance.allocator(), io, store, name);

    var total: usize = 0;
    var count: usize = 0;
    for (records) |r| {
        const u = r.value.update;
        if (u.old.isZero() and u.new.isZero()) continue;
        total += u.name.len + u.email.len + u.message.len;
        count += 1;
    }
    const bytes = try gpa.alloc(u8, total);
    errdefer gpa.free(bytes);
    const entries = try gpa.alloc(reflog.Entry, count);
    errdefer gpa.free(entries);

    var at: usize = 0;
    var n: usize = 0;
    var i = records.len;
    while (i > 0) {
        i -= 1;
        const u = records[i].value.update;
        if (u.old.isZero() and u.new.isZero()) continue;
        const name_text = put(bytes, &at, u.name);
        const email_text = put(bytes, &at, u.email);
        var message = put(bytes, &at, u.message);
        if (message.len > 0 and message[message.len - 1] == '\n') message = message[0 .. message.len - 1];
        entries[n] = .{
            .old = u.old,
            .new = u.new,
            .who = .{
                .name = name_text,
                .email = email_text,
                .when_secs = std.math.cast(i64, u.time) orelse std.math.maxInt(i64),
                .offset_minutes = minutesFromZone(u.tz_offset),
            },
            .message = message,
        };
        n += 1;
    }
    return .{ .gpa = gpa, .bytes = bytes, .entries = entries };
}

fn put(bytes: []u8, at: *usize, text: []const u8) []const u8 {
    @memcpy(bytes[at.*..][0..text.len], text);
    const out = bytes[at.*..][0..text.len];
    at.* += text.len;
    return out;
}

/// Whether a log for `name` exists: any entry at all, the existence marker
/// included.
pub fn logExists(gpa: Allocator, io: Io, store: anytype, name: []const u8) refs.ReadError!bool {
    const where = ref_names.parseWorktreeRef(name);
    if (where.owner == .other) {
        if (where.bare.len == 0) return false;
        var stack = (try loadWorktree(gpa, io, store, where.id)) orelse return false;
        defer stack.deinit();
        return stack.hasLog(gpa, where.bare);
    }
    var owned: ?Stacks = null;
    var view = try View.acquire(gpa, io, store, &owned);
    defer view.release(io, &owned);
    if (where.owner == .main) return view.stacks.main.hasLog(gpa, where.bare);
    return cache.internal.forName(view.stacks, name).hasLog(gpa, name);
}

/// git's zone number -- `+0130` read as 130 -- as minutes east of UTC.
pub fn minutesFromZone(zone: i16) i16 {
    const magnitude: u32 = @abs(zone);
    const east = aegis.int.cast(i16, magnitude / 100 * 60 + magnitude % 100) catch return 0;
    return if (zone < 0) -east else east;
}

/// Minutes east of UTC as git's zone number.
pub fn zoneFromMinutes(minutes: i16) i16 {
    const magnitude: u32 = @abs(minutes);
    const zone = aegis.int.cast(i16, magnitude / 60 * 100 + magnitude % 60) catch return 0;
    return if (minutes < 0) -zone else zone;
}

//=========================================================================
// Transactions
//=========================================================================

/// What a prepared transaction holds: the lock on each stack it writes, and
/// the stacks as they were read under it.
pub const Pending = struct {
    main: Locked,
    worktree: ?Locked = null,
    /// Both stacks, read under the locks, for lookups.
    stacks: Stacks,

    /// One stack's lock: its directory, `tables.list.lock`, and what is
    /// written through it.
    pub const Locked = struct {
        dir: fs.OwnedDir,
        lock: fs.LockFile,
        buffer: []u8,
        written: bool = false,
        shared: fs.Shared = .umask,
        sync: fs.Sync = .none,

        /// This lock, taken from `l` into a new holder.
        fn take(l: *Locked) Locked {
            return .{ .dir = l.dir.move(), .lock = l.lock, .buffer = l.buffer, .written = l.written, .shared = l.shared, .sync = l.sync };
        }
    };

    fn release(p: *Pending, gpa: Allocator, io: Io) void {
        for ([_]?*Locked{ &p.main, if (p.worktree) |*w| w else null }) |maybe| {
            const l = maybe orelse continue;
            if (!l.written) l.lock.deinit(io);
            gpa.free(l.buffer);
            l.dir.deinit(io);
        }
        cache.internal.deinit(&p.stacks);
    }
};

fn lockStack(gpa: Allocator, io: Io, parent: Io.Dir, options: Options) refs.TransactionError!Pending.Locked {
    fs.makeDirs(io, parent, "reftable", options.shared) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => |e| return e,
    };
    var dir = try parent.openDir(io, "reftable", .{});
    errdefer dir.close(io);
    const buffer = try gpa.alloc(u8, 4096);
    errdefer gpa.free(buffer);
    const sync = options.fsync.sync(.reference);
    const lock = try fs.LockFile.open(gpa, io, dir, .{ .sub_path = "tables.list", .buffer = buffer }, .{ .on_contention = options.lock, .shared = options.shared, .sync = sync, .sync_directory = namesDurable(sync), .write_pid = options.pid_file, .follow_links = false });
    return .{ .dir = fs.OwnedDir.init(dir), .lock = lock, .buffer = buffer, .shared = options.shared, .sync = sync };
}

/// `Transaction.prepare` over reftable: take `tables.list.lock` on every
/// stack the edits touch, read the stacks under it, and check every
/// expected value and every name against the refs already there.
pub fn prepare(io: Io, tx: anytype) refs.TransactionError!void {
    const store = tx.store;
    const gpa = tx.gpa;
    var needs_worktree = false;
    for (tx.edits.items) |edit| {
        if (isLinked(store) and ref_names.isCurrentWorktree(edit.name)) needs_worktree = true;
    }

    var options = store.reftableOptions();
    options.lock = tx.waits.within(options.lock, (Options{}).lock);
    var main = try lockStack(gpa, io, store.commonDir(), options);
    errdefer {
        main.lock.deinit(io);
        gpa.free(main.buffer);
        main.dir.deinit(io);
    }
    var worktree: ?Pending.Locked = if (needs_worktree) try lockStack(gpa, io, store.gitDir(), options) else null;
    errdefer if (worktree) |*w| {
        w.lock.deinit(io);
        gpa.free(w.buffer);
        w.dir.deinit(io);
    };
    var stacks = try cache.internal.open(gpa, io, store);
    errdefer cache.internal.deinit(&stacks);

    // The edits creating a ref, whose names are checked once every
    // expected value is: git's `refnames_to_check`.
    var to_check: std.ArrayList(usize) = .empty;
    defer to_check.deinit(gpa);
    for (tx.edits.items, 0..) |*edit, i| {
        // A ref only logged through is neither read nor checked.
        if (edit.via != null) continue;
        const current = try readIn(gpa, &stacks, edit.name);
        edit.unchanged = refs.isUnchanged(current, edit.new);
        var current_oid: ?Oid = null;
        if (current) |value| switch (value) {
            .direct => |oid| current_oid = oid,
            .symbolic => |target| {
                gpa.free(target);
                current_oid = try resolveIn(gpa, &stacks, edit.name, null);
            },
        };
        edit.old = current_oid;
        if (!try refs.checkExpected(tx, i, current != null, current_oid)) continue;
        if (edit.new != null and current == null) try to_check.append(gpa, i);
    }
    try checkNames(tx, &stacks, to_check.items);

    const pending = try gpa.create(Pending);
    pending.* = .{ .main = main.take(), .worktree = if (worktree) |*w| w.take() else null, .stacks = stacks };
    tx.reftable = pending;
}

/// A name and a directory of names cannot both exist: `refs/heads/a` and
/// `refs/heads/a/b`. git checks each ref an edit creates, in the edits'
/// order, against the refs already there -- leaving out, here, the ones
/// the transaction deletes -- and against the other edits not refused,
/// refusing the edit as `refs_verify_refnames_available` does.
fn checkNames(tx: anytype, stacks: *const Stacks, to_check: []const usize) refs.TransactionError!void {
    const gpa = tx.gpa;
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    // The directories found to be no ref, in this worktree's stack and in
    // the shared one: git's `dirnames` in the same check. Nothing here makes
    // one a ref, since an edit once refused stays refused.
    var clear: [2]std.StringHashMapUnmanaged(void) = @splat(.empty);
    next: for (to_check) |i| {
        const name = tx.edits.items[i].name;
        const stack = cache.internal.forName(stacks, name);
        // A ref where a directory of this one would be.
        var end: usize = 0;
        while (std.mem.findScalarPos(u8, name, end + 1, '/')) |slash| : (end = slash) {
            const parent = name[0..slash];
            const seen = &clear[@intFromBool(stack == &stacks.main)];
            if (seen.contains(parent)) continue;
            if (!deletedHere(tx, parent)) if (try stack.lookup(gpa, parent, .{ .out = arena })) |record| if (record.value != .deletion) {
                try refs.reject(tx, i, .name_conflict, "'{s}' exists; cannot create '{s}'", .{ parent, name });
                continue :next;
            };
            if (refs.otherEdit(tx, i, parent, false)) |other| {
                try refs.reject(tx, i, .name_conflict, "cannot process '{s}' and '{s}' at the same time", .{ name, other });
                continue :next;
            }
            // Its bytes are the edit's own, which outlive the check.
            try seen.put(arena, parent, {});
        }
        // Refs where this one's directory would be.
        const below = try arena.print("{s}/", .{name});
        for (try stack.refsWithPrefix(gpa, below, .{ .arena = arena, .include_deletions = false })) |record| {
            if (deletedHere(tx, record.name)) continue;
            try refs.reject(tx, i, .name_conflict, "'{s}' exists; cannot create '{s}'", .{ record.name, name });
            continue :next;
        }
        if (refs.otherEdit(tx, i, name, true)) |other| try refs.reject(tx, i, .name_conflict, "cannot process '{s}' and '{s}' at the same time", .{ name, other });
    }
}

fn deletedHere(tx: anytype, name: []const u8) bool {
    const edit = tx.edits.items[tx.by_name.get(name) orelse return false];
    return edit.via == null and edit.new == null and !edit.rejected;
}

/// `Transaction.commit` over reftable: one table per stack the edits touch,
/// installed by rewriting `tables.list` under the lock `prepare` took, then
/// the stack compacted if the geometric rule asks for it. After
/// `PublishedNotDurable` every table is in its list, as after no error.
pub fn commit(io: Io, tx: anytype, log: ?refs.LogMessage) refs.TransactionError!void {
    const pending = tx.reftable.?;
    const store = tx.store;
    var installed = try addTable(io, tx, pending, &pending.main, &pending.stacks.main, false, log);
    if (pending.worktree) |*w| {
        // The shared stack's refs have moved: a cancel waits until this
        // worktree's have too.
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        if (try addTable(io, tx, pending, w, &pending.stacks.worktree.?, true, log) == .unsynced) installed = .unsynced;
    }

    const compact_worktree = pending.worktree != null;
    releasePending(io, tx);
    // Compaction takes the list's lock again, as configured, and a bounded
    // transaction leaves it to the next one.
    if (tx.waits != .bounded) {
        compactAfter(tx.gpa, io, store.commonDir(), store);
        if (compact_worktree) compactAfter(tx.gpa, io, store.gitDir(), store);
    }
    return installed.result();
}

/// `Store.appendLog` over reftable: one entry, written as a table of its
/// own under the stack's lock, which is how git writes a log that moves no
/// ref. The message is kept as a transaction's is.
pub fn appendLog(
    gpa: Allocator,
    io: Io,
    store: anytype,
    inputs: refs.AppendInputs,
    log: refs.LogMessage,
) refs.TransactionError!void {
    const name = inputs.name;
    const parent = if (isLinked(store) and ref_names.isCurrentWorktree(name)) store.gitDir() else store.commonDir();
    var locked = try lockStack(gpa, io, parent, store.reftableOptions());
    defer releaseLocked(gpa, io, &locked);
    var stack = try Stack.load(gpa, io, locked.dir.borrow().*, store.objectFormat());
    defer stack.deinit();
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const update_index = try stack.nextUpdateIndex();
    const record = try recordOf(arena_instance.allocator(), store, name, update_index, .{ .old = inputs.old, .new = inputs.new, .who = log.who, .message = log.message });
    const bytes = try reftable.write(gpa, store.objectFormat(), .{ .updates = .one(update_index), .refs = &.{}, .logs = &.{record} }, store.reftableOptions().write);
    defer gpa.free(bytes);
    const installed = try install(gpa, io, &locked, &stack, bytes, update_index, update_index);
    compactAfter(gpa, io, parent, store);
    return installed.result();
}

/// `entry` of `name`'s log as a table records it, its message kept as a
/// transaction's is; what is not `entry`'s own is `arena`'s.
fn recordOf(arena: Allocator, store: anytype, name: []const u8, update_index: u64, entry: reflog.Entry) Allocator.Error!reftable.LogRecord {
    return .{ .name = name, .update_index = update_index, .value = .{ .update = .{
        .old = entry.old,
        .new = entry.new,
        .name = try crud.without(arena, entry.who.name),
        .email = try crud.without(arena, entry.who.email),
        .time = std.math.cast(u64, entry.who.when_secs) orelse 0,
        .tz_offset = zoneFromMinutes(entry.who.offset_minutes),
        .message = try logMessage(arena, try reflog.normalizeMessage(arena, entry.message), store.reftableOptions().write.block_size),
    } } };
}

/// `Store.writeInitialLogs` over reftable: `logs`, sorted, as one table of
/// each stack they belong to, the entries of a log at one update index
/// after another. A log with no entry has the marker alone.
pub fn writeInitialLogs(gpa: Allocator, io: Io, store: anytype, logs: anytype) refs.TransactionError!void {
    const linked = isLinked(store);
    var durable = true;
    for ([_]bool{ false, true }) |own| {
        if (own and !linked) continue;
        var arena_instance: std.heap.ArenaAllocator = .init(gpa);
        defer arena_instance.deinit();
        const arena = arena_instance.allocator();
        const parent = if (own) store.gitDir() else store.commonDir();
        var locked = try lockStack(gpa, io, parent, store.reftableOptions());
        defer releaseLocked(gpa, io, &locked);
        var stack = try Stack.load(gpa, io, locked.dir.borrow().*, store.objectFormat());
        defer stack.deinit();
        const first = try stack.nextUpdateIndex();
        var last = first;
        var records: std.ArrayList(reftable.LogRecord) = .empty;
        for (logs) |log| {
            if (linked and ref_names.isCurrentWorktree(log.name) != own) continue;
            if (try stack.hasLog(gpa, log.name)) return error.PathAlreadyExists;
            if (log.entries.len == 0) try records.append(arena, marker(store.objectFormat(), log.name, first));
            // Newest first, as a table holds them.
            var i = log.entries.len;
            while (i > 0) {
                i -= 1;
                const update_index = std.math.add(u64, first, i) catch return error.UpdateIndexOutOfRange;
                last = @max(last, update_index);
                try records.append(arena, try recordOf(arena, store, log.name, update_index, log.entries[i]));
            }
        }
        if (records.items.len == 0) continue;
        const bytes = try reftable.write(gpa, store.objectFormat(), .{ .updates = .{ .min = first, .max = last }, .refs = &.{}, .logs = records.items }, store.reftableOptions().write);
        defer gpa.free(bytes);
        const installed = try install(gpa, io, &locked, &stack, bytes, first, last);
        compactAfter(gpa, io, parent, store);
        if (installed == .unsynced) durable = false;
    }
    if (!durable) return error.PublishedNotDurable;
}

/// What `copyRef` moves: `old` to `new`, deleting `old` for a rename.
pub const CopyInputs = struct { old: []const u8, new: []const u8, delete_old: bool };

/// `Store.renameRef` and `Store.copyRef` over reftable, as git's
/// `write_copy_table`: one table under the stack's lock. The new ref takes
/// the old one's record, and its log the old log's entries, each at its
/// own update index. A rename writes the table over two update indexes:
/// at the first the old ref and its log go, and the new log gains the
/// old object's deletion under `log`'s line (`HEAD`'s too, when `HEAD`
/// names the old ref, as the files format's deletion writes it); at the
/// second the new ref is written and its log gains the creation. A copy
/// writes the creation alone. The caller has checked that the old ref
/// points at an object, that the two names differ and that nothing stands
/// in the new one's way.
pub fn copyRef(gpa: Allocator, io: Io, store: anytype, inputs: CopyInputs, log: refs.LogMessage) (refs.TransactionError || error{ NoSuchRef, SymbolicRef })!void {
    const who = log.who;
    const parent = store.commonDir();
    var locked = try lockStack(gpa, io, parent, store.reftableOptions());
    defer releaseLocked(gpa, io, &locked);
    var stack = try Stack.load(gpa, io, locked.dir.borrow().*, store.objectFormat());
    defer stack.deinit();
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const kind = store.objectFormat();

    // Read again under the lock: another process may have moved it.
    const old_ref = (try stack.lookup(gpa, inputs.old, .{ .out = arena })) orelse return error.NoSuchRef;
    const orig = switch (old_ref.value) {
        .deletion => return error.NoSuchRef,
        .symbolic => return error.SymbolicRef,
        .direct => |oid| oid,
        .peeled => |p| p.value,
    };
    const deletion_index = try stack.nextUpdateIndex();
    const creation_index = if (inputs.delete_old) deletion_index + 1 else deletion_index;

    var records: std.ArrayList(reftable.RefRecord) = .empty;
    try records.append(arena, .{ .name = inputs.new, .update_index = creation_index, .value = old_ref.value });
    if (inputs.delete_old) try records.append(arena, .{ .name = inputs.old, .update_index = deletion_index, .value = .deletion });

    const message = try logMessage(arena, try reflog.normalizeMessage(arena, log.message), store.reftableOptions().write.block_size);
    const entry: reftable.LogUpdate = .{
        .old = Oid.zero(kind),
        .new = orig,
        .name = try crud.without(arena, who.name),
        .email = try crud.without(arena, who.email),
        .time = std.math.cast(u64, who.when_secs) orelse 0,
        .tz_offset = zoneFromMinutes(who.offset_minutes),
        .message = message,
    };
    var logs: std.ArrayList(reftable.LogRecord) = .empty;
    if (inputs.delete_old) {
        var gone = entry;
        gone.old = orig;
        gone.new = Oid.zero(kind);
        try logs.append(arena, .{ .name = inputs.new, .update_index = deletion_index, .value = .{ .update = gone } });
        if (try stack.lookup(gpa, "HEAD", .{ .out = arena })) |head| switch (head.value) {
            .symbolic => |target| if (std.mem.eql(u8, target, inputs.old))
                try logs.append(arena, .{ .name = "HEAD", .update_index = deletion_index, .value = .{ .update = gone } }),
            else => {},
        };
    }
    try logs.append(arena, .{ .name = inputs.new, .update_index = creation_index, .value = .{ .update = entry } });
    for (try stack.logsFor(gpa, inputs.old, .{ .arena = arena })) |old_log| {
        var copied = old_log;
        copied.name = inputs.new;
        try logs.append(arena, copied);
        if (inputs.delete_old) try logs.append(arena, .{ .name = inputs.old, .update_index = old_log.update_index, .value = .deletion });
    }
    try sorting.stable(reftable.RefRecord, gpa, records.items, {}, lessThanRef);
    try sorting.stable(reftable.LogRecord, gpa, logs.items, {}, logOrder);

    const bytes = try reftable.write(gpa, kind, .{ .updates = .{ .min = deletion_index, .max = creation_index }, .refs = records.items, .logs = logs.items }, store.reftableOptions().write);
    defer gpa.free(bytes);
    const installed = try install(gpa, io, &locked, &stack, bytes, deletion_index, creation_index);
    compactAfter(gpa, io, parent, store);
    return installed.result();
}

/// `Store.expireLog` over reftable, as git's `reftable_be_reflog_expire`:
/// under the stack's lock, one table that tombstones each entry `keeper`
/// lets go and writes each kept one again, its old value rewritten when
/// asked; a log left with no entry keeps the marker that says it exists,
/// and the ref moves to the newest kept entry when asked. A cancel `keeper`
/// meets stops it before the table is written.
pub fn expireLog(
    gpa: Allocator,
    io: Io,
    store: anytype,
    keeper: anytype,
    options: refs.ExpireOptions,
) refs.TransactionError!void {
    const name = options.name;
    const parent = if (isLinked(store) and ref_names.isCurrentWorktree(name)) store.gitDir() else store.commonDir();
    var locked = try lockStack(gpa, io, parent, store.reftableOptions());
    defer releaseLocked(gpa, io, &locked);
    var stack = try Stack.load(gpa, io, locked.dir.borrow().*, store.objectFormat());
    defer stack.deinit();
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    // Newest first, as git's iterator hands them over.
    const records = try stack.logsFor(gpa, name, .{ .arena = arena });
    if (records.len == 0) return;

    var live: usize = 0;
    for (records) |r| {
        if (!isMarker(r)) live += 1;
    }
    const rewritten = try arena.dupe(reftable.LogRecord, records);
    var last_kept: ?usize = null;
    var newer = live;
    var i = rewritten.len;
    while (i > 0) {
        i -= 1;
        const dest = &rewritten[i];
        // The marker goes; it comes back below when no entry is left.
        if (isMarker(dest.*)) {
            dest.value = .deletion;
            continue;
        }
        newer -= 1;
        const entry = entryOf(dest.value.update);
        if (options.rewrite) if (last_kept) |at| {
            dest.value.update.old = rewritten[at].value.update.new;
        };
        if (try keeper.keep(entry, newer)) last_kept = i else dest.value = .deletion;
    }

    const update_index = try stack.nextUpdateIndex();
    var logs: std.ArrayList(reftable.LogRecord) = .empty;
    try logs.appendSlice(arena, rewritten);
    if (last_kept == null) try logs.append(arena, marker(store.objectFormat(), name, update_index));
    try sorting.stable(reftable.LogRecord, gpa, logs.items, {}, logOrder);

    var ref_records: [1]reftable.RefRecord = undefined;
    var ref_count: usize = 0;
    if (options.update_ref) if (last_kept) |at| {
        // A symbolic ref is left as it is, as git leaves it, and so is any
        // where the newest entry kept is of its deletion, which names no
        // object.
        const current = try stack.lookup(gpa, name, .{ .out = arena });
        const direct = if (current) |r| r.value == .direct or r.value == .peeled else false;
        if (direct and !rewritten[at].value.update.new.isZero()) {
            ref_records[0] = .{ .name = name, .update_index = update_index, .value = .{ .direct = rewritten[at].value.update.new } };
            ref_count = 1;
        }
    };

    const bytes = try reftable.write(gpa, store.objectFormat(), .{ .updates = .one(update_index), .refs = ref_records[0..ref_count], .logs = logs.items }, store.reftableOptions().write);
    defer gpa.free(bytes);
    const installed = try install(gpa, io, &locked, &stack, bytes, update_index, update_index);
    compactAfter(gpa, io, parent, store);
    return installed.result();
}

/// `Store.createLog` over reftable: the marker git writes to say a log
/// exists, in a table of its own, unless the log has an entry already.
pub fn createLog(gpa: Allocator, io: Io, store: anytype, name: []const u8) refs.TransactionError!void {
    const parent = if (isLinked(store) and ref_names.isCurrentWorktree(name)) store.gitDir() else store.commonDir();
    var locked = try lockStack(gpa, io, parent, store.reftableOptions());
    defer releaseLocked(gpa, io, &locked);
    var stack = try Stack.load(gpa, io, locked.dir.borrow().*, store.objectFormat());
    defer stack.deinit();
    if (try stack.hasLog(gpa, name)) return;
    const update_index = try stack.nextUpdateIndex();
    const logs = [_]reftable.LogRecord{marker(store.objectFormat(), name, update_index)};
    const bytes = try reftable.write(gpa, store.objectFormat(), .{ .updates = .one(update_index), .refs = &.{}, .logs = &logs }, store.reftableOptions().write);
    defer gpa.free(bytes);
    const installed = try install(gpa, io, &locked, &stack, bytes, update_index, update_index);
    compactAfter(gpa, io, parent, store);
    return installed.result();
}

/// `Store.deleteLog` over reftable, as git's `reftable_be_delete_reflog`:
/// a tombstone for every entry of the log, the marker among them, in one
/// table. A log with no entry adds none.
pub fn deleteLog(gpa: Allocator, io: Io, store: anytype, name: []const u8) refs.TransactionError!void {
    const parent = if (isLinked(store) and ref_names.isCurrentWorktree(name)) store.gitDir() else store.commonDir();
    var locked = try lockStack(gpa, io, parent, store.reftableOptions());
    defer releaseLocked(gpa, io, &locked);
    var stack = try Stack.load(gpa, io, locked.dir.borrow().*, store.objectFormat());
    defer stack.deinit();
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const records = try stack.logsFor(gpa, name, .{ .arena = arena });
    if (records.len == 0) return;
    const update_index = try stack.nextUpdateIndex();
    const logs = try arena.alloc(reftable.LogRecord, records.len);
    for (records, logs) |r, *out| out.* = .{ .name = name, .update_index = r.update_index, .value = .deletion };
    try sorting.stable(reftable.LogRecord, gpa, logs, {}, logOrder);
    const bytes = try reftable.write(gpa, store.objectFormat(), .{ .updates = .one(update_index), .refs = &.{}, .logs = logs }, store.reftableOptions().write);
    defer gpa.free(bytes);
    const installed = try install(gpa, io, &locked, &stack, bytes, update_index, update_index);
    compactAfter(gpa, io, parent, store);
    return installed.result();
}

/// The entry git writes to say a log exists with nothing in it: both
/// names null, and nothing else.
fn marker(kind: Kind, name: []const u8, update_index: u64) reftable.LogRecord {
    return .{ .name = name, .update_index = update_index, .value = .{ .update = .{
        .old = Oid.zero(kind),
        .new = Oid.zero(kind),
        .name = "",
        .email = "",
        .time = 0,
        .tz_offset = 0,
        .message = "",
    } } };
}

fn isMarker(record: reftable.LogRecord) bool {
    return switch (record.value) {
        .deletion => false,
        .update => |u| u.old.isZero() and u.new.isZero(),
    };
}

/// A table's log record as `Store.readLog` hands an entry out, borrowing
/// the record's text.
fn entryOf(u: reftable.LogUpdate) reflog.Entry {
    var message = u.message;
    if (message.len > 0 and message[message.len - 1] == '\n') message = message[0 .. message.len - 1];
    return .{
        .old = u.old,
        .new = u.new,
        .who = .{
            .name = u.name,
            .email = u.email,
            .when_secs = std.math.cast(i64, u.time) orelse std.math.maxInt(i64),
            .offset_minutes = minutesFromZone(u.tz_offset),
        },
        .message = message,
    };
}

fn releaseLocked(gpa: Allocator, io: Io, locked: *Pending.Locked) void {
    if (!locked.written) locked.lock.deinit(io);
    gpa.free(locked.buffer);
    locked.dir.deinit(io);
}

/// The compaction git's geometric rule asks for after a table is added:
/// housekeeping, since the table is in its place whatever comes of it. One
/// that stops, because another process compacts already or for any other
/// reason, is left to the next, and a cancel that stops it is put back for
/// the task's next cancelation point.
fn compactAfter(gpa: Allocator, io: Io, parent: Io.Dir, store: anytype) void {
    const options = store.reftableOptions();
    if (!options.auto_compact) return;
    compactIn(gpa, io, parent, .{ .kind = store.objectFormat(), .which = .auto }, options) catch |err| switch (err) {
        error.Canceled => io.recancel(),
        error.LockHeld => {},
        else => std.log.warn("the refs are written, and compacting their tables failed: {t}", .{err}),
    };
}

/// What became of a table its list now names.
const Installed = enum {
    /// It is as durable as `core.fsync` asks.
    durable,
    /// The directory could not be synced: a power cut may bring back the
    /// list without it.
    unsynced,

    fn result(installed: Installed) error{PublishedNotDurable}!void {
        if (installed == .unsynced) return error.PublishedNotDurable;
    }
};

/// Put a new table, of the update indexes `min` to `max`, beside the
/// others and name it last in `tables.list`, through the lock the caller
/// holds. A failure and a cancel leave the list as it was; from its rename
/// on the refs have moved, so a cancel waits for the task's next
/// cancelation point and a sync that fails is told apart, not returned.
fn install(gpa: Allocator, io: Io, locked: *Pending.Locked, stack: *const Stack, bytes: []const u8, min: u64, max: u64) refs.TransactionError!Installed {
    var name_buf: [64]u8 = undefined;
    const name = tableName(io, &name_buf, min, max).bytes;
    // A table no list names goes with the failure; one the list names stays,
    // whatever fails once the list is in place.
    errdefer if (!locked.lock.finished) fs.removeLeftover(io, locked.dir.borrow().*, name);
    try writeTable(gpa, io, locked.dir.borrow().*, name, bytes, locked.shared, locked.sync);
    // The lock's own writes, so a write that fails returns the file's
    // error, a cancel among them, not a bare WriteFailed.
    try locked.lock.writeAll(stack.list);
    if (stack.list.len != 0 and stack.list[stack.list.len - 1] != '\n') try locked.lock.writeByte('\n');
    try locked.lock.print("{s}\n", .{name});
    try locked.lock.settle(io);
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    const installed: Installed = if (locked.lock.commit(io)) |_| .durable else |err| if (locked.lock.finished) .unsynced else return err;
    locked.lock.deinit(io);
    locked.written = true;
    return installed;
}

/// Give up whatever `prepare` took.
pub fn releasePending(io: Io, tx: anytype) void {
    const pending = tx.reftable orelse return;
    pending.release(tx.gpa, io);
    tx.gpa.destroy(pending);
    tx.reftable = null;
}

fn addTable(
    io: Io,
    tx: anytype,
    pending: *Pending,
    locked: *Pending.Locked,
    stack: *const Stack,
    worktree_stack: bool,
    log: ?refs.LogMessage,
) refs.TransactionError!Installed {
    const store = tx.store;
    const gpa = tx.gpa;
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const update_index = try stack.nextUpdateIndex();

    var records: std.ArrayList(reftable.RefRecord) = .empty;
    var logs: std.ArrayList(reftable.LogRecord) = .empty;
    const text: ?[]const u8 = if (log) |message| blk: {
        const normal = try reflog.normalizeMessage(arena, message.message);
        break :blk try logMessage(arena, normal, store.reftableOptions().write.block_size);
    } else null;
    for (tx.edits.items) |edit| {
        if (refs.leftOut(tx.edits.items, edit)) continue;
        if (isLinked(store) and ref_names.isCurrentWorktree(edit.name) != worktree_stack) continue;
        // A ref an update went through, or `HEAD` when the branch it names
        // moved, keeps its value and gains the log line: git's
        // `REF_LOG_ONLY`.
        const source = if (edit.via) |at| tx.edits.items[at] else edit;
        // A ref that already holds its value is left out, its log too.
        if (edit.via == null and edit.unchanged) continue;
        if (edit.via == null) {
            const value: reftable.RefValue = if (edit.new) |new| switch (new) {
                .direct => |oid| if (tx.peeler) |p| (if (try p.peel(io, oid)) |target|
                    .{ .peeled = .{ .value = oid, .target = target } }
                else
                    .{ .direct = oid }) else .{ .direct = oid },
                .symbolic => |target| .{ .symbolic = target },
            } else .deletion;
            try records.append(arena, .{ .name = edit.name, .update_index = update_index, .value = value });
        }

        if (edit.via == null and edit.new == null) {
            // A deleted ref's log goes with it, as it does in git, whether
            // or not the transaction logs anything: one tombstone for each
            // entry it had.
            for (try stack.logsFor(gpa, edit.name, .{ .arena = arena })) |entry| {
                try logs.append(arena, .{ .name = edit.name, .update_index = entry.update_index, .value = .deletion });
            }
            continue;
        }
        const message = log orelse continue;
        if (!(reflog.settled(message.policy, edit.name) orelse try stack.hasLog(gpa, edit.name))) continue;
        const new_oid = if (source.new) |new| switch (new) {
            .direct => |oid| oid,
            // git writes no entry for a symbolic ref whose target does not
            // resolve yet.
            .symbolic => (try resolveIn(gpa, &pending.stacks, source.name, tx)) orelse continue,
        } else Oid.zero(store.objectFormat());
        try logs.append(arena, .{
            .name = edit.name,
            .update_index = update_index,
            .value = .{
                .update = .{
                    .old = source.old orelse Oid.zero(store.objectFormat()),
                    .new = new_oid,
                    // The fields git splits from its lenient ident line.
                    .name = try crud.without(arena, message.who.name),
                    .email = try crud.without(arena, message.who.email),
                    .time = std.math.cast(u64, message.who.when_secs) orelse 0,
                    .tz_offset = zoneFromMinutes(message.who.offset_minutes),
                    // An edit's own words, or the transaction's.
                    .message = if (source.message) |m|
                        try logMessage(arena, try reflog.normalizeMessage(arena, m), store.reftableOptions().write.block_size)
                    else
                        text.?,
                },
            },
        });
    }
    if (records.items.len == 0 and logs.items.len == 0) return .durable;
    try sorting.stable(reftable.RefRecord, gpa, records.items, {}, lessThanRef);
    try sorting.stable(reftable.LogRecord, gpa, logs.items, {}, logOrder);

    const bytes = try reftable.write(gpa, store.objectFormat(), .{ .updates = .one(update_index), .refs = records.items, .logs = logs.items }, store.reftableOptions().write);
    defer gpa.free(bytes);
    return install(gpa, io, locked, stack, bytes, update_index, update_index);
}

/// A reflog message as git's reftable writer keeps it: on one line, no
/// longer than half a block, ending with a newline.
fn logMessage(arena: Allocator, text: []const u8, block_size: u32) Allocator.Error![]const u8 {
    const limit = block_size / 2;
    const kept = text[0..@min(text.len, limit)];
    const out = try arena.alloc(u8, kept.len + 1);
    for (kept, 0..) |c, i| out[i] = if (c == '\n' or c == '\r') ' ' else c;
    var end = kept.len;
    while (end > 0 and out[end - 1] == ' ' and (kept[end - 1] == '\n' or kept[end - 1] == '\r')) end -= 1;
    out[end] = '\n';
    return out[0 .. end + 1];
}

/// Whether a table's name, and the list's, are made durable before the
/// next step: a list may name only tables that survive a crash, and old
/// tables are removed only once the list without them does. A synced file
/// is not enough: its rename is the directory's, which a crash may lose
/// while keeping a later rename beside it, and then `tables.list` names a
/// table that is not there and every read of the refs fails. git's
/// reftable syncs each table and the list and leaves the order of the two
/// renames to the file system; relic syncs the directory after each
/// whenever `core.fsync` syncs the references (`fs.LockFile`'s
/// `sync_directory`).
fn namesDurable(sync: fs.Sync) bool {
    return sync != .none;
}

/// Write a new table under its final name, through `<name>.lock`, so no
/// reader sees half of it.
fn writeTable(gpa: Allocator, io: Io, dir: Io.Dir, name: []const u8, bytes: []const u8, shared: fs.Shared, sync: fs.Sync) refs.TransactionError!void {
    var buffer: [16 * 1024]u8 = undefined;
    var table = try openTable(gpa, io, dir, .{ .sub_path = name, .buffer = &buffer }, .{ .shared = shared, .sync = sync });
    defer table.deinit(io);
    try table.writeAll(bytes);
    try table.commit(io);
}

/// `<name>.lock` for a new table's bytes, which nothing takes for a table
/// until its `commit` gives it the name.
fn openTable(gpa: Allocator, io: Io, dir: Io.Dir, inputs: fs.LockFile.Inputs, how: struct { shared: fs.Shared, sync: fs.Sync }) fs.LockFile.OpenError!fs.LockFile {
    return fs.LockFile.open(gpa, io, dir, inputs, .{ .shared = how.shared, .sync = how.sync, .sync_directory = namesDurable(how.sync), .follow_links = false });
}

//=========================================================================
// Compaction
//=========================================================================

/// Which tables a compaction merges.
pub const Compaction = enum {
    /// Whatever git's geometric rule says, which may be nothing.
    auto,
    /// Every table into one, which is what `git pack-refs` does.
    all,
};

pub const CompactInputs = struct { kind: Kind, which: Compaction };

/// Compact the stack in `parent`'s `reftable` directory.
///
/// As git's `stack_compact_range`: each table being merged is locked, by
/// `<table>.lock`, under the stack's lock; a table another process has
/// locked -- a git compacting it already -- ends the run there, and only
/// the newer tables past it are merged, as git's best-effort rule does.
/// The stack's lock is then let go for the merge, so a writer is not kept
/// waiting past its `reftable.lockTimeout` for it, and taken again to put
/// the merged table in the place of the ones it replaces, wherever the
/// stack has them by then. Only under it does the merged table get a table's
/// name: `clean`, another process's or git's, removes every table no list
/// names.
pub fn compactIn(gpa: Allocator, io: Io, parent: Io.Dir, inputs: CompactInputs, options: Options) refs.TransactionError!void {
    const kind = inputs.kind;
    const which = inputs.which;
    var dir = parent.openDir(io, "reftable", .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => |e| return e,
    };
    defer dir.close(io);
    var buffer: [4096]u8 = undefined;
    var list_lock: ?fs.LockFile = try fs.LockFile.open(gpa, io, dir, .{ .sub_path = "tables.list", .buffer = &buffer }, .{ .on_contention = options.lock, .shared = options.shared, .sync = options.fsync.sync(.reference), .sync_directory = namesDurable(options.fsync.sync(.reference)), .write_pid = options.pid_file, .follow_links = false });
    defer if (list_lock) |*lock| lock.deinit(io);
    var stack = try Stack.load(gpa, io, dir, kind);
    defer stack.deinit();
    if (stack.tables.len < 2) return;

    var first: usize = 0;
    var last: usize = stack.tables.len - 1;
    if (which == .auto) {
        const segment = (try suggestSegment(&stack, options.geometric_factor)) orelse return;
        first = segment.start;
        last = segment.end - 1;
    }

    var held: std.ArrayList([]u8) = .empty;
    defer {
        for (held.items) |lock_name| {
            // One that will not go is reported stale by the next writer, as git's is.
            fs.removeLeftover(io, dir, lock_name);
            gpa.free(lock_name);
        }
        held.deinit(gpa);
    }
    first += try lockTables(gpa, io, dir, stack.names[first .. last + 1], &held);
    // One table merged with nothing is the same table.
    if (last == first) return;
    // The tables are locked; the list need not be while they are merged.
    list_lock.?.deinit(io);
    list_lock = null;

    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const tables = stack.tables[first .. last + 1];
    const drop_deletions = first == 0;

    const merged_refs = try mergedRefs(gpa, arena, tables, "", !drop_deletions);
    const merged_logs = try allLogs(gpa, arena, tables, drop_deletions);

    var name_buf: [64]u8 = undefined;
    var table_buffer: [16 * 1024]u8 = undefined;
    var new_table: ?fs.LockFile = null;
    // A merged table no list names goes. Once the list names it, it stays
    // whatever fails: the list may be in place and its directory's sync not.
    defer if (new_table) |*table| {
        const in_place = if (list_lock) |*lock| lock.finished else false;
        if (table.finished and !in_place) fs.removeLeftover(io, dir, table.target);
        table.deinit(io);
    };
    if (merged_refs.len != 0 or merged_logs.len != 0) {
        const min = tables[0].updates.min;
        const max = tables[tables.len - 1].updates.max;
        const bytes = try reftable.write(gpa, kind, .{ .updates = .{ .min = min, .max = max }, .refs = merged_refs, .logs = merged_logs }, options.write);
        defer gpa.free(bytes);
        const name = tableName(io, &name_buf, min, max).bytes;
        new_table = try openTable(gpa, io, dir, .{ .sub_path = name, .buffer = &table_buffer }, .{ .shared = options.shared, .sync = options.fsync.sync(.reference) });
        try new_table.?.writeAll(bytes);
        try new_table.?.settle(io);
    }

    // The list again, as it is now: writers may have added tables, and the
    // merged ones are wherever it has them, in the order they were merged.
    list_lock = try fs.LockFile.open(gpa, io, dir, .{ .sub_path = "tables.list", .buffer = &buffer }, .{ .on_contention = options.lock, .shared = options.shared, .sync = options.fsync.sync(.reference), .sync_directory = namesDurable(options.fsync.sync(.reference)), .write_pid = options.pid_file, .follow_links = false });
    const listed = (try input.tablesList(io, dir, "tables.list", gpa)) orelse try gpa.alloc(u8, 0);
    defer gpa.free(listed);
    var current: std.ArrayList([]const u8) = .empty;
    defer current.deinit(gpa);
    var lines = std.mem.tokenizeScalar(u8, listed, '\n');
    while (lines.next()) |line| try current.append(gpa, line);
    const merged = stack.names[first .. last + 1];
    // The tables are locked, so another compaction cannot have taken them;
    // a list without them is one this does not understand, and is left be.
    const offset = findRun(current.items, merged) orelse return error.LockHeld;

    if (new_table) |*table| try table.commit(io);
    const w = &list_lock.?;
    for (current.items[0..offset]) |name| try w.print("{s}\n", .{name});
    if (new_table) |*table| try w.print("{s}\n", .{table.target});
    for (current.items[offset + merged.len ..]) |name| try w.print("{s}\n", .{name});
    // The last place a cancel ends the compaction: from the list's rename on
    // it waits for the task's next one, or the old tables would stay with no
    // list naming them. A sync that fails keeps them, since a crash may bring
    // the old list back.
    try list_lock.?.settle(io);
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    try list_lock.?.commit(io);

    // The old tables are out of the list; a reader that read the list
    // before the rename may still be opening one, and goes back to the list
    // when it finds it gone. A platform that will not remove a file another
    // process has open leaves it for the next compaction to find.
    cache.internal.closeUnclaimed(&stack, &.{});
    // The list no longer names these tables; one a platform will not remove is left for the next compaction.
    for (stack.names[first .. last + 1]) |name| fs.removeLeftoverOrLater(io, dir, name);
}

/// `Store.pack` over reftable, as git's `reftable_be_optimize`: the
/// stack of the worktree the store was opened in -- a linked worktree's
/// own, the main one's otherwise -- compacted whole, or as git's
/// geometric rule asks with `auto`, and then cleaned of the tables no
/// list names that are no newer than the stack, which a compaction that
/// could not remove them left behind.
pub fn pack(gpa: Allocator, io: Io, store: anytype, auto: bool) refs.TransactionError!void {
    const parent = if (isLinked(store)) store.gitDir() else store.commonDir();
    const options = store.reftableOptions();
    try compactIn(gpa, io, parent, .{ .kind = store.objectFormat(), .which = if (auto) .auto else .all }, options);
    try clean(gpa, io, parent, store.objectFormat(), options);
}

/// git's `reftable_stack_compaction_required`: whether `pack` would
/// compact anything: two tables or more, and with `auto` a segment the
/// geometric rule picks.
pub fn compactionRequired(gpa: Allocator, io: Io, store: anytype, auto: bool) refs.TransactionError!bool {
    const parent = if (isLinked(store)) store.gitDir() else store.commonDir();
    var dir = parent.openDir(io, "reftable", .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    defer dir.close(io);
    var stack = try Stack.load(gpa, io, dir, store.objectFormat());
    defer stack.deinit();
    if (stack.tables.len < 2) return false;
    if (!auto) return true;
    return (try suggestSegment(&stack, store.reftableOptions().geometric_factor)) != null;
}

/// git's `reftable_stack_clean`: under the stack's lock, remove each
/// table in the directory that the list does not name and whose newest
/// update is no newer than the stack's; a newer one is a writer's, about
/// to be added.
fn clean(gpa: Allocator, io: Io, parent: Io.Dir, kind: Kind, options: Options) refs.TransactionError!void {
    var locked = lockStack(gpa, io, parent, options) catch |err| switch (err) {
        error.FileNotFound => return,
        else => |e| return e,
    };
    defer releaseLocked(gpa, io, &locked);
    var stack = try Stack.load(gpa, io, locked.dir.borrow().*, kind);
    defer stack.deinit();
    const max = stack.maxUpdateIndex();
    var dir = try parent.openDir(io, "reftable", .{ .iterate = true });
    defer dir.close(io);
    var iterator: fs.Names = .init(dir, false);
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const table = (foundTableName(entry.name) orelse continue).bytes;
        const listed = for (stack.names) |name| {
            if (std.mem.eql(u8, name, table)) break true;
        } else false;
        if (listed) continue;
        // The header: magic, version, a three-byte block size, then the
        // oldest and the newest update index; a file too short for one is
        // no table.
        var header: [24]u8 = undefined;
        const file = dir.openFile(io, table, .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        defer file.close(io);
        const got = input.table(io, .of(file), &header, 0) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        if (got < header.len or !std.mem.eql(u8, header[0..4], "REFT")) continue;
        if (std.mem.readInt(u64, header[16..24], .big) > max) continue;
        fs.removeLeftoverOrLater(io, dir, table);
    }
}

/// Lock `names`, tables to be merged, from the newest back, each by
/// `<table>.lock` as git's `stack_compact_range` locks them, into `held`,
/// which the caller releases. A table another process has locked stops the
/// run there: the tables newer than it are merged when there are two of
/// them, and otherwise the compaction is `error.LockHeld`. Returns where in
/// `names` the locked run begins.
fn lockTables(gpa: Allocator, io: Io, dir: Io.Dir, names: []const []const u8, held: *std.ArrayList([]u8)) refs.TransactionError!usize {
    var i = names.len;
    while (i > 0) : (i -= 1) {
        const lock_name = try gpa.print("{s}.lock", .{names[i - 1]});
        if (dir.createFile(io, lock_name, .{ .exclusive = true })) |file| {
            file.close(io);
            held.append(gpa, lock_name) catch |err| {
                // The allocation's error is the one to report; a lock left behind is one git reports by name.
                fs.removeLeftover(io, dir, lock_name);
                gpa.free(lock_name);
                return err;
            };
        } else |err| {
            gpa.free(lock_name);
            switch (err) {
                error.PathAlreadyExists => {
                    if (held.items.len >= 2) return i;
                    return error.LockHeld;
                },
                else => |e| return e,
            }
        }
    }
    return 0;
}

/// Where `run` stands in `names`, whole and in order, or `null`.
fn findRun(names: []const []const u8, run: []const []const u8) ?usize {
    if (run.len > names.len) return null;
    for (0..names.len - run.len + 1) |offset| {
        const same = for (run, names[offset..][0..run.len]) |a, b| {
            if (!std.mem.eql(u8, a, b)) break false;
        } else true;
        if (same) return offset;
    }
    return null;
}

const Segment = struct { start: usize, end: usize };

/// The sizes git's rule compares: each table without its footer and
/// without all but one byte of its header.
fn suggestSegment(stack: *const Stack, factor: u8) Allocator.Error!?Segment {
    const version = reftable.versionFor(stack.kind);
    const overhead = reftable.headerSize(version) - 1;
    const sizes = try stack.gpa.alloc(u64, stack.tables.len);
    defer stack.gpa.free(sizes);
    for (stack.tables, sizes) |t, *size| size.* = @as(u64, t.size) -| overhead;
    return suggest(sizes, factor);
}

/// git's `suggest_compaction_segment`: the run of tables, oldest first, to
/// merge so that each is at least `factor` times the size of everything
/// newer, or `null` when they already are.
///
/// Walking back from the newest, the segment ends at the first table that
/// is larger than a `factor`th of the one before it; walking on, it starts
/// at the oldest table that is not `factor` times what has been gathered
/// since the end, which catches a violation further back as well.
fn suggest(sizes: []const u64, factor_in: u8) ?Segment {
    const n = sizes.len;
    if (n <= 1) return null;
    const factor: u64 = if (factor_in == 0) 2 else factor_in;
    var end: usize = 0;
    var bytes: u64 = 0;
    var i = n - 1;
    while (i > 0) : (i -= 1) {
        if (sizes[i - 1] < sizes[i] *| factor) {
            end = i + 1;
            bytes = sizes[i];
            break;
        }
    }
    if (end == 0) return null;
    var start: ?usize = null;
    while (i > 0) : (i -= 1) {
        const current = bytes;
        bytes +|= sizes[i - 1];
        if (sizes[i - 1] < current *| factor) start = i - 1;
    }
    const first = start orelse return null;
    return .{ .start = first, .end = end };
}

//=========================================================================
// A new repository
//=========================================================================

/// `Store.writeInitial` over reftable: `refs`, sorted, none of them in the
/// shared stack yet, written as one table under its lock, with no logs.
pub fn writeInitial(gpa: Allocator, io: Io, store: anytype, refs_in: anytype) refs.TransactionError!void {
    var locked = try lockStack(gpa, io, store.commonDir(), store.reftableOptions());
    defer {
        if (!locked.written) locked.lock.deinit(io);
        gpa.free(locked.buffer);
        locked.dir.deinit(io);
    }
    var stack = try Stack.load(gpa, io, locked.dir.borrow().*, store.objectFormat());
    defer stack.deinit();
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const update_index = try stack.nextUpdateIndex();
    const records = try arena.alloc(reftable.RefRecord, refs_in.len);
    // git's `refs_verify_refnames_available`: no name stands beside one
    // under it, of those written here or already in the stack.
    var written: std.StringHashMapUnmanaged(void) = .empty;
    try written.ensureTotalCapacity(arena, std.math.cast(u32, refs_in.len) orelse return error.OutOfMemory);
    for (refs_in) |ref| written.putAssumeCapacity(ref.name, {});
    var clear: std.StringHashMapUnmanaged(void) = .empty;
    for (refs_in, records) |ref, *record| {
        if (try stack.lookup(gpa, ref.name, .{ .out = arena })) |found| if (found.value != .deletion) return error.RefAlreadyExists;
        var end: usize = 0;
        while (std.mem.findScalarPos(u8, ref.name, end + 1, '/')) |slash| : (end = slash) {
            const parent = ref.name[0..slash];
            if ((try clear.getOrPut(arena, parent)).found_existing) continue;
            if (written.contains(parent)) return error.RefNameConflict;
            if (try stack.lookup(gpa, parent, .{ .out = arena })) |found| if (found.value != .deletion) return error.RefNameConflict;
        }
        const below = try arena.print("{s}/", .{ref.name});
        if ((try stack.refsWithPrefix(gpa, below, .{ .arena = arena, .include_deletions = false })).len != 0) return error.RefNameConflict;
        record.* = .{ .name = ref.name, .update_index = update_index, .value = if (ref.peeled) |target|
            .{ .peeled = .{ .value = ref.oid, .target = target } }
        else
            .{ .direct = ref.oid } };
    }
    if (records.len == 0) return;
    const bytes = try reftable.write(gpa, store.objectFormat(), .{ .updates = .one(update_index), .refs = records, .logs = &.{} }, store.reftableOptions().write);
    defer gpa.free(bytes);
    const installed = try install(gpa, io, &locked, &stack, bytes, update_index, update_index);
    compactAfter(gpa, io, store.commonDir(), store);
    return installed.result();
}

//=========================================================================
// Tests
//=========================================================================

test "the geometric rule merges what git's merges" {
    // git's own examples from its source.
    try std.testing.expect(suggest(&.{ 64, 32, 16, 8, 4, 2, 1 }, 2) == null);
    // The segment ends before the newest table, and gathering back from
    // there each older table is smaller than twice what came after it, so
    // it reaches the oldest.
    const tail = suggest(&.{ 64, 32, 16, 8, 4, 3, 1 }, 2).?;
    try expect.equal(@as(usize, 0), tail.start);
    try expect.equal(@as(usize, 6), tail.end);
    const deep = suggest(&.{ 128, 32, 16, 8, 4, 3, 1 }, 2).?;
    try expect.equal(@as(usize, 1), deep.start);
    try expect.equal(@as(usize, 6), deep.end);
    try std.testing.expect(suggest(&.{5}, 2) == null);
    const pair = suggest(&.{ 10, 10 }, 2).?;
    try expect.equal(@as(usize, 0), pair.start);
    try expect.equal(@as(usize, 2), pair.end);
}
