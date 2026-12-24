//! relic's own LFS in the operations that write a file as they come to it
//! and take none late: a merge, a pick and a reset. git-lfs's smudge
//! downloads what each of them writes, and so does the fetcher here, once
//! and before the first file.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

const expect = @import("shakedown").expect;
const core = @import("relic_core");
const repo_mod = core.repo;
const merging = core.commit.merging;
const sequencer = core.commit.sequencer;
const reset = core.commit.reset;
const Oid = core.hash.Oid;
const filter_mod = @import("filter.zig");
const lfs = @import("lfs.zig");
const testgit = @import("../testing/git.zig");

const who: core.object.Signature = .{ .name = "Fixture", .email = "fixture@example.com", .when_secs = 1_700_000_000, .offset_minutes = 0 };

const names = [_][]const u8{ "a.bin", "b.bin", "dir/c.bin" };

fn contentOf(name: []const u8, buffer: []u8) []const u8 {
    return std.mem.print(buffer, "the content of {s}\n", .{name}) catch unreachable;
}

/// A server of the objects of `names`, that says how it was asked.
const Shop = struct {
    wt: Io.Dir,
    fails: bool = false,
    calls: usize = 0,
    asked: usize = 0,
    /// A file was written before the shop was asked.
    late: bool = false,
    interface: lfs.Fetcher = .{ .vtable = &.{ .fetch = fetch } },

    fn fetch(fetcher: *lfs.Fetcher, io: Io, store: *const lfs.Store, _: *const lfs.Settings, wanted: []const lfs.Wanted) lfs.FetchError!void {
        const s: *Shop = @fieldParentPtr("interface", fetcher);
        s.calls += 1;
        s.asked += wanted.len;
        for (names) |name| {
            if (s.wt.access(io, name, .{})) |_| s.late = true else |_| {}
        }
        if (s.fails) return error.LfsFetchFailed;
        for (wanted) |w| {
            var buffer: [64]u8 = undefined;
            var source: Io.Reader = .fixed(contentOf(w.path, &buffer));
            _ = store.install(io, &source, &w.pointer) catch return error.LfsFetchFailed;
        }
    }
};

/// `main`, with the attributes, and `side`, a commit on, with a pointer at
/// each of `names`. The store has none of their objects.
fn pointersOnSide(gpa: Allocator, io: Io) !testgit.Repo {
    var git = try testgit.Repo.init(gpa, io, &.{});
    errdefer git.deinit();
    try git.writeFile(io, ".gitattributes", "*.bin filter=lfs -text\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "base" });
    try git.exec(io, &.{ "checkout", "-q", "-b", "side" });
    try git.dir.createDirPath(io, "dir");
    for (names) |name| {
        var content: [64]u8 = undefined;
        var source: Io.Reader = .fixed(contentOf(name, &content));
        const pointer = try lfs.hashOnly(&source);
        var encoded: [lfs.Pointer.max_encoded_len]u8 = undefined;
        try git.writeFile(io, name, try pointer.encodeBuf(&encoded));
    }
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "side" });
    try git.exec(io, &.{ "checkout", "-q", "main" });
    return git;
}

const Operation = enum {
    fast_forward,
    merge,
    pick,
    reset_merge,
    reset_hard,

    fn run(o: Operation, gpa: Allocator, io: Io, repo: *repo_mod.Repository, side: Oid, grants: repo_mod.Grants) !void {
        switch (o) {
            .fast_forward, .merge => {
                const target = try merging.resolve(gpa, io, repo, "side");
                var merged = try merging.start(gpa, io, repo, target, .{ .who = who, .fast_forward = if (o == .merge) .never else .only, .grants = grants });
                merged.deinit();
            },
            .pick => {
                var picked = try sequencer.pick(gpa, io, repo, &.{side}, .{ .who = who, .grants = grants });
                picked.deinit();
            },
            .reset_merge, .reset_hard => {
                var locked = try repo.lockIndex(io);
                defer locked.deinit(io);
                try reset.toTree(gpa, io, repo, .{
                    .index = &locked.index,
                    .tree = try repo.commitTree(io, side),
                    .mode = if (o == .reset_merge) .merge else .hard,
                    .grants = grants,
                });
            },
        }
    }
};

test "a merge, a pick and a reset fetch the LFS objects they write, all at once and before the first file" {
    const gpa = testing.allocator;
    const io = testing.io;
    var base = try pointersOnSide(gpa, io);
    defer base.deinit();
    const side_text = try base.line(io, &.{ "rev-parse", "side" });
    defer gpa.free(side_text);
    const side = try Oid.parse(.sha1, side_text);
    for (std.enums.values(Operation)) |operation| for ([_]bool{ false, true }) |fails| {
        errdefer std.debug.print("{t}{s}\n", .{ operation, if (fails) ", the fetch failing" else "" });
        var git = try testgit.Repo.copyOf(gpa, io, &base);
        defer git.deinit();
        var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        var shop: Shop = .{ .wt = git.dir, .fails = fails };
        var drivers = try filter_mod.load(gpa, io, &repo, .{ .fetch = &shop.interface });
        defer drivers.deinit(io);
        const done = operation.run(gpa, io, &repo, side, .{ .programs = null, .hooks = null, .filters = .{ .drivers = &drivers } });
        if (fails) try expect.failure(error.NativeFilterFetchFailed, done) else try done;
        try expect.equal(@as(usize, 1), shop.calls);
        try expect.equal(names.len, shop.asked);
        try testing.expect(!shop.late);
        if (fails) {
            // Nothing was touched.
            const status = try git.run(io, &.{ "status", "--porcelain" });
            defer gpa.free(status);
            try testing.expectEqualStrings("", status);
        } else for (names) |name| {
            const have = try git.readFile(io, name);
            defer gpa.free(have);
            var content: [64]u8 = undefined;
            try testing.expectEqualStrings(contentOf(name, &content), have);
        }
    };
}
