//! A whole cycle on a repository in a temporary directory: create it, stage
//! the working tree, write a tree and a commit, move a branch with a reflog
//! entry, read the commit back, and diff two trees.
//!
//! `zig build examples` builds AND runs this; `zig build docs -- usage` extracts
//! the region between the usage markers into README.md, so the snippet a
//! reader copies is code CI executes.

const std = @import("std");
const relic = @import("relic");

pub fn main(init: std.process.Init) !void {
    try run(init.gpa, init.io, .cwd());
}

fn run(gpa: std.mem.Allocator, io: std.Io, cwd: std.Io.Dir) !void {
    const prefix = "relic-example-";
    var scratch_name: [prefix.len + 32]u8 = undefined;
    @memcpy(scratch_name[0..prefix.len], prefix);
    while (true) {
        var random: [16]u8 = undefined;
        io.random(&random);
        const suffix = std.fmt.bytesToHex(random, .lower);
        @memcpy(scratch_name[prefix.len..], &suffix);
        cwd.createDir(io, &scratch_name, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        break;
    }
    // The scratch directory goes whether the example passed or not; the
    // example's own failure is reported first, then one to remove it.
    const done = cycle(gpa, io, cwd, &scratch_name);
    const removed = cwd.deleteTree(io, &scratch_name);
    try done;
    try removed;
}

fn cycle(gpa: std.mem.Allocator, io: std.Io, cwd: std.Io.Dir, scratch_name: []const u8) !void {
    var dir = try cwd.openDir(io, scratch_name, .{ .iterate = true });
    defer dir.close(io);

    // The caller supplies the time and the identity: this package reads no
    // clock and no environment, so a run is reproducible.
    const who: relic.object.Signature = .{
        .name = "Ada Lovelace",
        .email = "ada@example.com",
        .when_secs = 1_700_000_000,
        .offset_minutes = 0,
    };

    // --- README:usage ---

    // Create a repository. `HEAD`, `config`, `objects/` and `refs/` land on
    // the disk and git reads what is written.
    var repo = try relic.repo.Repository.create(gpa, io, dir, .{
        .default_branch = "main",
        .object_format = .sha1,
    });
    defer repo.deinit(io);

    try dir.writeFile(io, .{ .sub_path = "README.md", .data = "# a project\n" });
    try dir.createDirPath(io, "src");
    try dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = "pub fn main() void {}\n" });
    try dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "*.log\n" });
    try dir.writeFile(io, .{ .sub_path = "build.log", .data = "not staged\n" });

    // The ignore rules, the attributes and the settings come from the
    // repository, because `core.autocrlf` and a `text=auto` line decide the
    // bytes a blob holds and therefore its name. No filter runs here: `.none`
    // says so. A repository whose attributes name one is given `.configured`,
    // and `programs` to run it.
    var state = try repo.loadWorktree(io, .{ .filters = .none });
    defer state.deinit(io);
    const rules = state.rules();

    // Stage the working tree. An entry whose recorded stat still matches is
    // neither opened nor hashed, so a second call over an unchanged tree
    // costs a walk and nothing else.
    var locked = try repo.lockIndex(io);
    defer locked.deinit(io);
    const staged = try relic.worktree.engine.addAll(gpa, io, dir, .{ .index = &locked.index, .db = repo.objectDatabase() }, .{ .rules = rules, .programs = null });
    std.debug.assert(staged.added == 3);

    // Write the tree, through the cache tree, and the index that describes
    // it. `index.lock` was held from the read on; a lock another writer
    // holds is `error.LockHeld` and is never broken.
    const tree = try relic.worktree.engine.writeTree(gpa, io, &locked.index, repo.objectDatabase());
    try locked.commit(io);

    // A commit object, with no ref moved: moving one is a transaction.
    const commit = try repo.writeCommit(io, .{
        .tree = tree,
        .author = who,
        .committer = who,
        .message = "first commit\n",
    }, .{});

    // Move the branch under its lock, then append the reflog. A runner of
    // `repo.hookRunner` would be told of the move; `null` runs no hook.
    var tx = repo.beginRefs(null);
    defer tx.deinit(io);
    try tx.update("refs/heads/main", .{ .direct = commit }, .must_not_exist);
    try tx.commit(io, .{ .who = who, .message = "commit (initial): first commit" });

    // Read it back through the front door.
    const head = (try repo.head(io)).?;
    defer gpa.free(head.name);
    std.debug.assert(std.mem.eql(u8, head.name, "refs/heads/main"));
    std.debug.assert(head.oid.eql(commit));

    // Change a file, stage it, and write a second tree.
    try dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = "pub fn main() void {\n    work();\n}\n" });
    _ = try relic.worktree.engine.addAll(gpa, io, dir, .{ .index = &locked.index, .db = repo.objectDatabase() }, .{ .rules = rules, .programs = null });
    const second = try relic.worktree.engine.writeTree(gpa, io, &locked.index, repo.objectDatabase());

    // What changed, as values rather than as text.
    var changes = try relic.diff.tree(gpa, io, repo.objectDatabase(), .{ .old = tree, .new = second }, .{});
    defer changes.deinit();
    std.debug.assert(changes.items.len == 1);
    std.debug.assert(changes.items[0].status == .modified);
    std.debug.assert(std.mem.eql(u8, changes.items[0].path(), "src/main.zig"));

    // And as the patch git prints, when text is what you want.
    var patch: std.Io.Writer.Allocating = .init(gpa);
    defer patch.deinit();
    try relic.diff.unified(gpa, io, &patch.writer, .{ .db = repo.objectDatabase(), .changes = changes.items[0..1] }, .{});
    std.debug.assert(std.mem.startsWith(u8, patch.written(), "diff --git a/src/main.zig b/src/main.zig\n"));

    // Put the first tree back, in place of what is staged: files the tree
    // lacks go, changed ones are rewritten, and untracked and ignored files are
    // left alone. `.{ .switch_from = head_tree }` keeps what is staged, as a
    // switch to another branch does. With no ignore rules, an ignored file in
    // the way is refused like any other.
    var careful = rules;
    careful.ignore = null;
    const restored = try relic.worktree.engine.checkout(gpa, io, dir, .{ .index = &locked.index, .db = repo.objectDatabase(), .tree = tree, .mode = .replace_staged }, .{ .rules = careful, .programs = null });
    std.debug.assert(restored.written == 1);

    // A blob of any length is read as it is stored, as `git cat-file`
    // reads one: `stream` inflates it as it is read, where `read` holds an
    // object whole and refuses one past `max_object_bytes`.
    const blob = try repo.objectDatabase().stream(io, changes.items[0].new.?.oid);
    defer blob.close(io);
    var copy: std.Io.Writer.Allocating = .init(gpa);
    defer copy.deinit();
    _ = try blob.reader().streamRemaining(&copy.writer);
    std.debug.assert(std.mem.eql(u8, copy.written(), "pub fn main() void {\n    work();\n}\n"));

    // --- README:usage ---

    var buf: [64]u8 = undefined;
    std.debug.assert(std.mem.eql(u8, try dir.readFile(io, "src/main.zig", &buf), "pub fn main() void {}\n"));
    std.debug.assert(std.mem.eql(u8, try dir.readFile(io, "build.log", &buf), "not staged\n"));

    // Under `.git`, where no capture looks.
    const private_dir = try dir.createDirPathOpen(io, ".git/snapshots", .{ .open_options = .{ .iterate = true } });
    defer private_dir.close(io);
    const destination_dir = try dir.createDirPathOpen(io, ".git/restored", .{ .open_options = .{ .iterate = true } });
    defer destination_dir.close(io);
    try recording(gpa, io, &repo, private_dir, destination_dir);
    std.debug.assert(std.mem.eql(u8, try destination_dir.readFile(io, "src/main.zig", &buf), "pub fn main() void {}\n"));
}

/// The working tree recorded twice with nothing changed between, and restored elsewhere.
fn recording(gpa: std.mem.Allocator, io: std.Io, repo: *relic.repo.Repository, private_dir: std.Io.Dir, destination_dir: std.Io.Dir) !void {
    // --- README:snapshots ---
    const snapshots = relic.worktree.snapshot;
    var store = try snapshots.Store.open(gpa, io, private_dir, .{
        .kind = repo.objectFormat(),
    });
    defer store.deinit(io);
    const first = (try store.capture(io, .{ .repository = repo }, .{ .programs = null })).snapshot;
    const second = (try store.capture(io, .{ .repository = repo }, .{ .programs = null })).snapshot;
    var changes = try store.diff(io, first, second, .{});
    defer changes.deinit();
    _ = try store.restore(io, first, destination_dir, .{
        .checkout = .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null },
    });
    // --- README:snapshots ---
    std.debug.assert(changes.items.len == 0);
}

test "overlapping usage examples own different scratch directories" {
    const Io = std.Io;
    const shakedown = @import("shakedown");
    // The first two scratch directories opened under `parent` are recorded,
    // and each opener waits there until both have: every example opens
    // one before anything else, so the two are one from each.
    const Opens = struct {
        parent: Io.Dir,
        lock: Io.Mutex = .init,
        opened: usize = 0,
        paths: [2][256]u8 = undefined,
        lengths: [2]usize = undefined,
        ready: Io.Event = .unset,
        proceed: Io.Event = .unset,
    };
    const Controlled = struct {
        const Layer = shakedown.Layer(Opens, .{ .dirOpenDir = open });

        fn open(userdata: ?*anyopaque, parent: Io.Dir, path: []const u8, options: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            const l = Layer.of(userdata);
            const dir = try l.base.vtable.dirOpenDir(l.base.userdata, parent, path, options);
            errdefer dir.close(l.base);
            if (parent.handle != l.state.parent.handle or !std.mem.startsWith(u8, path, "relic-example")) return dir;
            const held = held: {
                l.state.lock.lockUncancelable(l.base);
                defer l.state.lock.unlock(l.base);
                const i = l.state.opened;
                if (i == 2) break :held false;
                @memcpy(l.state.paths[i][0..path.len], path);
                l.state.lengths[i] = path.len;
                l.state.opened += 1;
                if (l.state.opened == 2) l.state.ready.set(l.base);
                break :held true;
            };
            if (held) l.state.proceed.wait(l.base) catch return error.Canceled;
            return dir;
        }

        fn example(io: Io, parent: Io.Dir) !void {
            try run(std.testing.allocator, io, parent);
        }
    };
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var controlled: Controlled.Layer = .init(io, .{ .parent = tmp.dir });
    const control = &controlled.state;
    const guarded = controlled.io();
    var first = try io.concurrent(Controlled.example, .{ guarded, tmp.dir });
    defer first.cancel(io) catch {};
    var second = try io.concurrent(Controlled.example, .{ guarded, tmp.dir });
    defer second.cancel(io) catch {};
    defer control.proceed.set(io);
    const example_watchdog: Io.Duration = .fromSeconds(5);
    try control.ready.waitTimeout(io, .{ .duration = .{ .raw = example_watchdog, .clock = .awake } });
    try std.testing.expect(!std.mem.eql(u8, control.paths[0][0..control.lengths[0]], control.paths[1][0..control.lengths[1]]));
    control.proceed.set(io);
    try first.await(io);
    try second.await(io);
    var entries = tmp.dir.iterate();
    try std.testing.expectEqual(@as(?Io.Dir.Entry, null), try entries.next(io));
}
