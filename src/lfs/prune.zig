//! Making room in the store: `git lfs prune`, in two steps. `plan` says
//! which objects may go and deletes nothing; `delete` takes the plan, looks
//! at everything again and deletes what still may go.
//!
//! An object may go when nothing here needs it and the remote has it. What
//! needs one: `HEAD`, the index, the stashes, every ref, every reflog entry
//! and what a merge or a rebase in progress has set aside, of every
//! worktree, and the versions replaced in the last days git-lfs's settings
//! count (`lfs.fetchrecentcommitsdays` with `lfs.pruneoffsetdays`). Of a
//! commit it is the files of its own tree; older versions are what a prune
//! is for.
//!
//! The tip of every ref is kept, however old. git-lfs keeps those of recent
//! refs alone (`lfs.fetchrecentrefsdays`), and nothing for a reflog, so less
//! goes here than `git lfs prune` deletes: delete the refs that are done
//! with, or their reflogs, for more.
//!
//! What is absent needs nothing: a worktree without an index, a repository
//! with no stash. What is there and cannot be read makes both steps an
//! error, never a longer list of objects to delete.
//!
//! No lock is shared with git-lfs or git. A program that finds an object in
//! the store and names it in an index in the moment between the last look
//! and the deletion loses the store's copy; the remote has it.
//!
//! A repository that borrows this one's objects, by `objects/info/alternates`
//! or `git clone --shared`, may read its LFS objects too, and is not known
//! here, as git's own `gc` does not know it.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const core = @import("relic_core");
const fs = core.fs.engine;
const hash = core.hash;
const index_mod = core.index;
const odb_mod = core.odb;
const refs_mod = core.refs;
const repo_mod = core.repo;
const lfs = @import("lfs.zig");
const lfsapi = @import("api.zig");
const lfspointers = @import("pointers.zig");
const lfstransfer = @import("transfer.zig");

const Oid = hash.Oid;
const Repository = repo_mod.Repository;

/// Errors from both steps.
pub const Error = error{
    /// The store lies outside the repository (`lfs.storage`, or a link), and
    /// `Options.outside_storage` does not say that it may be pruned.
    LfsStorageOutside,
} || lfspointers.Error || lfstransfer.PresentError || index_mod.ReadError || refs_mod.Store.ReadLogError || fs.StatError ||
    Io.Dir.OpenError || Io.Dir.Iterator.Error || Io.Dir.RealPathFileError;

/// What could not be read, where a step ends in an error for it.
pub const Unread = struct {
    buffer: [512]u8 = undefined,
    len: usize = 0,

    /// The ref, `the log of` a ref or the index, a worktree's after its
    /// directory under the repository's own; empty where it was none of
    /// them.
    pub fn name(u: *const Unread) []const u8 {
        return u.buffer[0..u.len];
    }

    fn set(u: *Unread, admin: []const u8, text: []const u8) void {
        u.len = 0;
        for ([_][]const u8{ admin, text }) |part| {
            const n = @min(part.len, u.buffer.len - u.len);
            @memcpy(u.buffer[u.len..][0..n], part[0..n]);
            u.len += n;
        }
    }
};

/// How a plan is made. The plan keeps these, and `delete` goes by them.
pub const Options = struct {
    /// How it is known that an object here is not the only copy.
    pushed: Pushed = .ask_remote,
    /// What is done with a store outside the repository. What other
    /// repositories need of it cannot be read from here.
    outside_storage: enum {
        /// `error.LfsStorageOutside`.
        refuse,
        /// The caller vouches that no other repository keeps objects there.
        prune,
    } = .refuse,
    /// Look through the whole history for a path each object that may go was
    /// at (`Object.path`), for a person to read. It decides nothing.
    paths: bool = true,
    /// Told what could not be read. Borrowed, by the plan too.
    unread: ?*Unread = null,

    pub const Pushed = enum {
        /// The remote is asked, as `git lfs prune --verify-remote` asks it.
        /// Its word is what this goes by: relic does not download an object
        /// to compare it. An object the server refuses, leaves out or has at
        /// another size is kept, and a request that fails is an error.
        ask_remote,
        /// An object is on the remote when a commit its remote-tracking
        /// branches here reach points at it. The remote is not asked: an
        /// object it has lost since is lost for good.
        trust_remote_tracking_refs,
    };
};

/// Why an object is kept: where there are several reasons, the one found
/// first.
pub const Keeper = enum {
    /// A worktree's `HEAD`.
    head,
    /// A worktree's index, at any stage.
    index,
    /// A stash, with what it holds of the index and of untracked files.
    stash,
    /// `ORIG_HEAD`, `MERGE_HEAD` and the other root refs, and what a rebase
    /// in progress set aside.
    in_progress,
    /// A branch, a tag, a remote-tracking branch or any other ref.
    ref,
    /// A version replaced in the recent days of git-lfs's settings, before
    /// one of the above.
    recent,
    /// A reflog entry's commit, before or after it.
    reflog,
    /// The remote does not have it, or it is not known to.
    not_on_remote,
};

/// One object of the store.
pub const Object = struct {
    /// The SHA-256 of the content, in lower-case hexadecimal.
    oid: [64]u8,
    size: u64,
    /// A path an older version of a file with this content is at; `null`
    /// where nothing in the history here names the object, or
    /// `Options.paths` did not ask.
    path: ?[]const u8 = null,
};

/// How much one reason keeps.
pub const Tally = struct {
    objects: usize = 0,
    bytes: u64 = 0,
};

/// What a prune would delete.
pub const Plan = struct {
    pub const Error = ErrorNamespace.Error;

    arena: std.heap.ArenaAllocator,
    /// What it was made with, which `delete` goes by.
    options: Options,
    /// What may go, by name.
    objects: []const Object,
    /// Their sizes, added up.
    bytes: u64,
    /// What stays, by the reason it does.
    kept: std.EnumArray(Keeper, Tally),

    pub fn deinit(p: *Plan) void {
        p.arena.deinit();
        p.* = undefined;
    }
};

/// Why `delete` left an object of the plan where it is.
pub const Spared = struct {
    object: Object,
    why: union(enum) {
        /// Something needs it now, or the remote no longer has it.
        needed: Keeper,
        /// It has another size than it had.
        changed,
        /// The system would not delete it.
        undeletable: Io.Dir.DeleteFileError,
    },
};

/// What `delete` did.
pub const Outcome = struct {
    pub const Error = ErrorNamespace.Error;

    arena: std.heap.ArenaAllocator,
    deleted: []const Object,
    /// The sizes of `deleted`, added up.
    bytes: u64,
    spared: []const Spared,
    /// Gone before this came to them, as after an earlier run of the plan.
    gone: []const Object,
    /// Not come to: `stopped` says why.
    left: []const Object,
    /// What ended the deletion early, after it had begun; a cancel is given
    /// back to the task as well. A new plan starts from what is there.
    stopped: ?ErrorNamespace.Error = null,

    pub fn deinit(o: *Outcome) void {
        o.arena.deinit();
        o.* = undefined;
    }
};

/// How many objects go between two looks at what is needed.
const look_every = 64;

/// What of `repo`'s store may go. Nothing is changed. `server` is the remote
/// that has to have what goes; git-lfs asks the one `lfs.pruneremotetocheck`
/// names, or `origin`.
pub fn plan(gpa: Allocator, io: Io, server: *lfsapi.Server, repo: *Repository, options: Options) Self.Error!Plan {
    if (options.unread) |unread| unread.len = 0;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    try checkPlace(io, server.store(), options);
    // Listed first: what comes into the store from here on is not in it.
    const stored = try list(a, io, server.store());

    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var needs: Needs = .init(gpa, scratch.allocator(), io, server, repo, options);
    try needs.look();

    var kept: std.EnumArray(Keeper, Tally) = .initFill(.{});
    var free: std.ArrayList(Object) = .empty;
    for (stored) |object| {
        const keeper = needs.by.get(&object.oid) orelse {
            try free.append(a, object);
            continue;
        };
        count(kept.getPtr(keeper), object);
    }
    const there = try onRemote(gpa, scratch.allocator(), io, server, repo, options, free.items);
    var bytes: u64 = 0;
    var len: usize = 0;
    for (free.items, there) |object, is| {
        if (!is) {
            count(kept.getPtr(.not_on_remote), object);
            continue;
        }
        free.items[len] = object;
        len += 1;
        bytes += object.size;
    }
    free.shrinkRetainingCapacity(len);
    if (options.paths and free.items.len != 0) try addPaths(gpa, a, &needs, free.items);
    return .{ .arena = arena, .options = options, .objects = free.items, .bytes = bytes, .kept = kept };
}

fn count(tally: *Tally, object: Object) void {
    tally.objects += 1;
    tally.bytes += object.size;
}

/// Delete what `chosen` names and still may go. What needs an object is read
/// again, and the remote asked again, before the first one goes; what needs
/// one is looked at again as they go, and each object just before it does.
/// Before the first deletion anything unread is an error; after it,
/// `Outcome.stopped`. The directories stay, for whoever writes there next.
pub fn delete(gpa: Allocator, io: Io, server: *lfsapi.Server, repo: *Repository, chosen: *const Plan) Self.Error!Outcome {
    const options = chosen.options;
    if (options.unread) |unread| unread.len = 0;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const store = server.store();
    try checkPlace(io, store, options);

    const objects = try a.dupe(Object, chosen.objects);
    for (objects) |*object| if (object.path) |path| {
        object.path = try a.dupe(u8, path);
    };
    // No deletion fails for want of memory to say that it was done.
    var deleted: std.ArrayList(Object) = try .initCapacity(a, objects.len);
    var spared: std.ArrayList(Spared) = try .initCapacity(a, objects.len);
    var gone: std.ArrayList(Object) = try .initCapacity(a, objects.len);

    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const there = try onRemote(gpa, scratch.allocator(), io, server, repo, options, objects);
    var needs: Needs = .init(gpa, scratch.allocator(), io, server, repo, options);

    var bytes: u64 = 0;
    var stopped: ?ErrorNamespace.Error = null;
    var done: usize = 0;
    while (done < objects.len) : (done += 1) {
        const object = objects[done];
        if (done % look_every == 0) needs.look() catch |err| {
            if (deleted.items.len == 0) return err;
            stopped = err;
            break;
        };
        if (needs.by.get(&object.oid)) |keeper| {
            spared.appendAssumeCapacity(.{ .object = object, .why = .{ .needed = keeper } });
            continue;
        }
        if (!there[done]) {
            spared.appendAssumeCapacity(.{ .object = object, .why = .{ .needed = .not_on_remote } });
            continue;
        }
        const went = remove(io, store, object) catch |err| {
            if (deleted.items.len == 0) return err;
            stopped = err;
            break;
        };
        switch (went) {
            .deleted => {
                deleted.appendAssumeCapacity(object);
                bytes += object.size;
            },
            .gone => gone.appendAssumeCapacity(object),
            .changed => spared.appendAssumeCapacity(.{ .object = object, .why = .changed }),
            .undeletable => |err| spared.appendAssumeCapacity(.{ .object = object, .why = .{ .undeletable = err } }),
        }
    }
    if (stopped) |err| if (err == error.Canceled) io.recancel();
    return .{
        .arena = arena,
        .deleted = deleted.items,
        .bytes = bytes,
        .spared = spared.items,
        .gone = gone.items,
        .left = objects[done..],
        .stopped = stopped,
    };
}

const Removed = union(enum) {
    deleted,
    gone,
    changed,
    undeletable: Io.Dir.DeleteFileError,
};

fn remove(io: Io, store: *const lfs.Store, object: Object) Error!Removed {
    var buf: [lfs.Store.max_path]u8 = undefined;
    const path = try store.objectPath(&buf, &object.oid);
    const found = (try fs.statAt(io, store.base.get(), path)) orelse return .gone;
    if (found.kind != .file or found.size != object.size) return .changed;
    fs.deleteFile(io, store.base.get(), path) catch |err| return switch (err) {
        error.FileNotFound => .gone,
        error.Canceled => |e| e,
        else => |e| .{ .undeletable = e },
    };
    return .deleted;
}

/// Refuse a store that is not under the repository's own directory, unless
/// the options say it is this repository's alone.
fn checkPlace(io: Io, store: *const lfs.Store, options: Options) Error!void {
    if (options.outside_storage == .prune) return;
    var own_buf: [lfs.Store.max_path]u8 = undefined;
    const own = try fs.realPathFile(io, store.base.get(), ".", &own_buf);
    var name_buf: [lfs.Store.max_path]u8 = undefined;
    const name = std.mem.print(&name_buf, "{s}/objects", .{store.root}) catch return error.NameTooLong;
    var buf: [lfs.Store.max_path]u8 = undefined;
    const path = fs.realPathFile(io, store.base.get(), name, &buf) catch |err| switch (err) {
        // No store, so nothing in it.
        error.FileNotFound, error.NotDir => return,
        else => |e| return e,
    };
    if (!std.mem.startsWith(u8, path, own) or path.len <= own.len or path[own.len] != '/') return error.LfsStorageOutside;
}

/// Every object of the store, by name. A file that is not one, or is not
/// where one of its name would be, is left out.
fn list(a: Allocator, io: Io, store: *const lfs.Store) Error![]const Object {
    var out: std.ArrayList(Object) = .empty;
    const root = store.base.get().openDir(io, try a.print("{s}/objects", .{store.root}), .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return out.items,
        else => |e| return e,
    };
    defer root.close(io);
    for (try fanOut(a, io, root)) |first| {
        const outer = try root.openDir(io, &first, .{ .iterate = true, .follow_symlinks = false });
        defer outer.close(io);
        for (try fanOut(a, io, outer)) |second| {
            const inner = try outer.openDir(io, &second, .{ .iterate = true, .follow_symlinks = false });
            defer inner.close(io);
            var it = inner.iterate();
            while (try it.next(io)) |entry| {
                if (entry.name.len != 64 or !isHex(entry.name)) continue;
                if (!std.mem.startsWith(u8, entry.name, &first) or !std.mem.startsWith(u8, entry.name[2..], &second)) continue;
                const oid = entry.name[0..64].*;
                const found = (try fs.statAt(io, inner, &oid)) orelse continue;
                if (found.kind == .file) try out.append(a, .{ .oid = oid, .size = found.size });
            }
        }
    }
    std.mem.sortUnstable(Object, out.items, {}, byName);
    return out.items;
}

fn byName(_: void, x: Object, y: Object) bool {
    return std.mem.lessThan(u8, &x.oid, &y.oid);
}

fn fanOut(a: Allocator, io: Io, dir: Io.Dir) Error![]const [2]u8 {
    var out: std.ArrayList([2]u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory or entry.name.len != 2 or !isHex(entry.name)) continue;
        try out.append(a, entry.name[0..2].*);
    }
    return out.items;
}

fn isHex(text: []const u8) bool {
    return std.mem.findNone(u8, text, "0123456789abcdef") == null;
}

/// Which of `objects` are known to be on the remote. In `a`.
fn onRemote(gpa: Allocator, a: Allocator, io: Io, server: *lfsapi.Server, repo: *Repository, options: Options, objects: []const Object) Error![]const bool {
    const out = try a.alloc(bool, objects.len);
    @memset(out, false);
    if (objects.len == 0) return out;
    switch (options.pushed) {
        .ask_remote => {
            const asked = try a.alloc(lfstransfer.Object, objects.len);
            for (objects, asked) |object, *o| o.* = .{ .oid = object.oid, .size = object.size };
            const answers = try lfstransfer.present(gpa, io, server, asked);
            defer gpa.free(answers);
            @memcpy(out, answers);
        },
        .trust_remote_tracking_refs => {
            var tips: std.ArrayList(Oid) = .empty;
            const prefix = try a.print("refs/remotes/{s}/", .{server.remote});
            var listed = try repo.refStore().list(gpa, io, prefix);
            defer listed.deinit();
            for (listed.entries) |entry| {
                const resolved = (try repo.refStore().resolve(a, io, entry.name)) orelse continue;
                try tips.append(a, resolved.oid);
            }
            if (tips.items.len == 0) return out;
            var pointers: lfspointers.Pointers = .{ .arena = a, .io = io, .repo = repo, .paths = null, .only_here = true };
            try pointers.addHistory(tips.items, &.{});
            for (objects, out) |object, *is| is.* = pointers.listed.contains(&object.oid);
        },
    }
    return out;
}

/// The path of an older version each of `objects` is, where the history here
/// has one.
fn addPaths(gpa: Allocator, a: Allocator, needs: *Needs, objects: []Object) Error!void {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var pointers: lfspointers.Pointers = .{ .arena = scratch.allocator(), .io = needs.io, .repo = needs.repo, .paths = null, .only_here = true };
    try pointers.addHistory(needs.tips.items, &.{});
    var names: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (pointers.found.items) |*object| try names.put(scratch.allocator(), &object.oid, object.name);
    for (objects) |*object| if (names.get(&object.oid)) |path| {
        object.path = try a.dupe(u8, path);
    };
}

/// What the repository needs of the store. A second look costs little: a
/// tree or a blob read once is not read again.
const Needs = struct {
    gpa: Allocator,
    a: Allocator,
    io: Io,
    server: *lfsapi.Server,
    repo: *Repository,
    unread: ?*Unread,
    pointers: lfspointers.Pointers,
    /// Every object found needed, and the first reason found.
    by: std.StringHashMapUnmanaged(Keeper) = .empty,
    /// How many of `pointers.found` are in `by`.
    marked: usize = 0,
    /// What the refs, `HEAD`s, stashes and logs name, each once.
    tips: std.ArrayList(Oid) = .empty,
    seen: Oid.Set = .empty,
    /// The tips whose recent days were gone through.
    recent_done: usize = 0,

    fn init(gpa: Allocator, a: Allocator, io: Io, server: *lfsapi.Server, repo: *Repository, options: Options) Needs {
        return .{
            .gpa = gpa,
            .a = a,
            .io = io,
            .server = server,
            .repo = repo,
            .unread = options.unread,
            .pointers = .{ .arena = a, .io = io, .repo = repo, .paths = null },
        };
    }

    /// Read everything that names objects and add what it needs now to what
    /// was needed before.
    fn look(n: *Needs) Error!void {
        const io = n.io;
        const own = n.repo.refStore();
        try n.worktree(own, "");
        if (n.repo.isLinkedWorktree()) {
            var store = try own.sibling(n.repo.commonDirectory());
            defer store.deinit();
            try n.worktree(&store, "main-worktree/");
        }
        for (try own.otherWorktrees(n.a, io)) |id| {
            const admin = try n.a.print("worktrees/{s}/", .{id});
            const dir = n.repo.commonDirectory().openDir(io, admin[0 .. admin.len - 1], .{ .iterate = true }) catch |err| switch (err) {
                // Pruned since it was listed.
                error.FileNotFound => continue,
                else => |e| {
                    n.name(admin, "");
                    return e;
                },
            };
            defer dir.close(io);
            var store = try own.sibling(dir);
            defer store.deinit();
            try n.worktree(&store, admin);
        }
        const settings = &n.server.settings;
        const days = settings.getInt("lfs.fetchrecentcommitsdays", 0);
        if (days > 0) try n.pointers.addReplaced(n.gpa, n.tips.items[n.recent_done..], days +| @max(0, settings.getInt("lfs.pruneoffsetdays", 3)));
        try n.mark(.recent);
        try n.logs();
        n.recent_done = n.tips.items.len;
    }

    /// What one worktree needs, and the refs it sees. `admin` is what its
    /// own names begin with from here.
    fn worktree(n: *Needs, store: *refs_mod.Store, admin: []const u8) Error!void {
        const io = n.io;
        n.name(admin, "HEAD");
        if (try store.resolve(n.a, io, "HEAD")) |head| try n.tip(head.oid);
        try n.mark(.head);

        n.name(admin, "index");
        try n.index(store, admin);
        try n.mark(.index);

        n.name(admin, refs_mod.names.stash);
        {
            var log = try store.readLog(n.gpa, io, refs_mod.names.stash);
            defer log.deinit();
            for (log.entries) |entry| try n.stash(entry.new);
            if (try store.resolve(n.a, io, refs_mod.names.stash)) |top| try n.stash(top.oid);
        }
        try n.mark(.stash);

        try n.inProgress(store, admin);
        try n.mark(.in_progress);

        n.name(admin, "refs/");
        var listed = try store.list(n.gpa, io, "refs/");
        defer listed.deinit();
        if (listed.broken.len != 0) {
            n.name(admin, listed.broken[0].name);
            return switch (listed.broken[0].why) {
                .bad_content => error.MalformedRef,
                .bad_name, .unsafe_name => error.InvalidRefName,
            };
        }
        for (listed.entries) |entry| {
            n.name(admin, entry.name);
            switch (entry.target) {
                .direct => |oid| try n.tip(oid),
                // One that names no ref yet holds nothing.
                .symbolic => if (try store.resolve(n.a, io, entry.name)) |to| try n.tip(to.oid),
            }
        }
        try n.mark(.ref);
        n.named();
    }

    fn index(n: *Needs, store: *const refs_mod.Store, admin: []const u8) Error!void {
        var read = (if (admin.len == 0) n.repo.openIndex(n.io) else n.repo.openIndexAt(n.io, store.gitDir(), "index")) catch |err| switch (err) {
            error.FileNotFound => return,
            else => |e| return e,
        };
        defer read.deinit();
        for (read.entries.items) |entry| switch (entry.mode) {
            // `git add -N`: the blob is not written yet.
            .file, .exec => if (!entry.intent_to_add) try n.pointers.addBlob(entry.oid, entry.path),
            // A sparse index's directory.
            .tree => try n.pointers.addTree(entry.oid, null, 0),
            else => {},
        };
    }

    /// The root refs but `HEAD`, every line of `MERGE_HEAD`, and what a
    /// rebase set aside, as `git gc` keeps it. One whose object is gone
    /// holds nothing: `gc` does not keep an `ORIG_HEAD`.
    fn inProgress(n: *Needs, store: *refs_mod.Store, admin: []const u8) Error!void {
        const io = n.io;
        {
            var roots = try (refs_mod.RootRefs{ .store = store }).list(n.gpa, io);
            defer roots.deinit();
            if (roots.broken.len != 0) {
                n.name(admin, roots.broken[0].name);
                return error.MalformedRef;
            }
            for (roots.entries) |entry| {
                if (std.mem.eql(u8, entry.name, "HEAD")) continue;
                n.name(admin, entry.name);
                if (try store.resolve(n.a, io, entry.name)) |to| try n.setAside(entry.name, to.oid);
            }
        }
        for ([_][]const u8{ refs_mod.names.Special.merge_head.name(), "rebase-apply/autostash", "rebase-apply/orig-head", "rebase-merge/autostash", "rebase-merge/orig-head" }) |file| {
            n.name(admin, file);
            const text = (fs.readFileAlloc(n.gpa, io, store.gitDir(), file, refs_mod.SpecialRefs.max_bytes) catch |err| switch (err) {
                error.NotDir => continue,
                else => |e| return e,
            }) orelse continue;
            defer n.gpa.free(text);
            const format = n.repo.objectFormat();
            var lines = std.mem.tokenizeAny(u8, text, " \t\r\n");
            while (lines.next()) |word| {
                if (word.len != format.hexLen()) continue;
                const oid = Oid.parse(format, word) catch return error.MalformedRef;
                try n.setAside(file, oid);
            }
        }
    }

    /// What `file` names: an autostash is a stash.
    fn setAside(n: *Needs, file: []const u8, oid: Oid) Error!void {
        if (std.ascii.endsWithIgnoreCase(file, "autostash")) return n.stash(oid);
        try n.tipIfHere(oid);
    }

    /// Every entry of every worktree's logs whose object is still there.
    fn logs(n: *Needs) Error!void {
        const store = n.repo.refStore();
        n.name("", "the logs");
        for (try store.logNames(n.gpa, n.a, n.io, .{ .every_worktree = true })) |log_name| {
            n.name("the log of ", log_name);
            var log = try store.readLog(n.gpa, n.io, log_name);
            defer log.deinit();
            for (log.entries) |entry| for ([_]Oid{ entry.old, entry.new }) |oid| {
                if (!oid.isZero()) try n.tipIfHere(oid);
            };
        }
        n.named();
        try n.mark(.reflog);
    }

    /// A stash: its commit, and beside the commit it was made on, what it
    /// has of the index and of untracked files.
    fn stash(n: *Needs, oid: Oid) Error!void {
        const db = n.repo.objectDatabase();
        if (oid.isZero() or !try db.holds(n.io, oid)) return;
        try n.tip(oid);
        const read = try db.read(n.io, oid);
        defer db.allocator().free(read.bytes);
        if (read.type != .commit) return;
        var commit = try core.object.Commit.parse(n.gpa, n.repo.objectFormat(), read.bytes);
        defer commit.deinit();
        for (commit.parents, 0..) |parent, i| if (i != 0) try n.tip(parent);
    }

    fn tipIfHere(n: *Needs, oid: Oid) Error!void {
        if (n.seen.contains(oid)) return;
        if (try n.repo.objectDatabase().holds(n.io, oid)) try n.tip(oid);
    }

    /// What the object `oid` itself points at: of a commit, the files of
    /// its tree.
    fn tip(n: *Needs, oid: Oid) Error!void {
        if (n.seen.contains(oid)) return;
        const db = n.repo.objectDatabase();
        const at = (try db.peelTo(n.io, oid, .any)).?;
        switch ((try db.readHeader(n.io, at)).type) {
            .blob => try n.pointers.addBlob(at, ""),
            else => try n.pointers.addTree((try db.peelTo(n.io, at, .tree)).?, null, 0),
        }
        // Only now: a look that failed on the way looks again.
        try n.tips.append(n.a, oid);
        try n.seen.put(n.a, oid, {});
    }

    /// What was found since the last mark is there for `keeper`.
    fn mark(n: *Needs, keeper: Keeper) Error!void {
        for (n.pointers.found.items[n.marked..]) |object| {
            const gop = try n.by.getOrPut(n.a, &object.oid);
            if (gop.found_existing) continue;
            gop.key_ptr.* = try n.a.dupe(u8, &object.oid);
            gop.value_ptr.* = keeper;
        }
        n.marked = n.pointers.found.items.len;
    }

    fn name(n: *Needs, admin: []const u8, text: []const u8) void {
        if (n.unread) |unread| unread.set(admin, text);
    }

    /// Read through: what fails next is none of these.
    fn named(n: *Needs) void {
        if (n.unread) |unread| unread.len = 0;
    }
};
