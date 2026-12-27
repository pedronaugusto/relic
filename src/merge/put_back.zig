//! Takes back what a merge did to the working tree when it is stopped before
//! its index is written, as `git merge` does.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const fs = @import("../fs/fs.zig");
const index_mod = @import("../index/index.zig");
const worktree = @import("../checkout/checkout.zig");
const repo_mod = @import("../repo/repo.zig");
const Repository = repo_mod.Repository;
const Grants = @import("../repo/grants.zig").Grants;

/// The files a stopped merge could not put back.
pub const NotPutBack = struct {
    pub const Error = error{};

    gpa: Allocator,
    /// Each path, in no order. A directory's stands for all that was in it.
    paths: std.ArrayList([]u8) = .empty,

    /// An empty list, allocating from `gpa`.
    pub fn init(gpa: Allocator) NotPutBack {
        return .{ .gpa = gpa };
    }

    /// Release the list.
    pub fn deinit(n: *NotPutBack) void {
        for (n.paths.items) |path| n.gpa.free(path);
        n.paths.deinit(n.gpa);
        n.* = undefined;
    }
};

/// The files a merge writes and removes, each noted before it is touched.
pub const Touched = struct {
    gpa: Allocator,
    paths: std.ArrayList([]u8) = .empty,
    /// What was at each of `paths`.
    was: std.ArrayList(Was) = .empty,

    /// What was at a path before the merge touched it.
    pub const Was = union(enum) {
        nothing,
        /// The same, where the merge makes a submodule's directory.
        no_submodule,
        /// The file of an index entry, unchanged.
        entry: worktree.PathWrite.Blob,
        /// The same, where the merge may yet leave the file alone: written
        /// again only when nothing is there.
        entry_if_gone: worktree.PathWrite.Blob,
        /// An ignored file or directory that gives way, which is nowhere else.
        ignored,
        /// An ignored file the merge writes over, which is nowhere else, by
        /// the stat it had: with that one it was not written over yet.
        ignored_under: fs.Stat,
    };

    /// An empty list, allocating from `gpa`.
    pub fn init(gpa: Allocator) Touched {
        return .{ .gpa = gpa };
    }

    /// Release the list.
    pub fn deinit(t: *Touched) void {
        t.keep();
        t.paths.deinit(t.gpa);
        t.was.deinit(t.gpa);
        t.* = undefined;
    }

    /// Note `path` as about to be touched.
    pub fn note(t: *Touched, path: []const u8, was: Was) Allocator.Error!void {
        try t.paths.ensureUnusedCapacity(t.gpa, 1);
        try t.was.ensureUnusedCapacity(t.gpa, 1);
        t.paths.appendAssumeCapacity(try t.gpa.dupe(u8, path));
        t.was.appendAssumeCapacity(was);
    }

    /// The merge stands: nothing noted so far is put back.
    pub fn keep(t: *Touched) void {
        for (t.paths.items) |path| t.gpa.free(path);
        t.paths.clearRetainingCapacity();
        t.was.clearRetainingCapacity();
    }

    /// Put back every file noted, the paths of those that cannot be into
    /// `left`. A cancel waits until it is done. The merge's own error is the
    /// one its caller reports, so this has none.
    pub fn putBack(t: *Touched, io: Io, repo: *Repository, index: *index_mod.Index, grants: Grants, left: ?*NotPutBack) void {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        // What is new goes before what was there returns, so that a
        // directory the merge made gives way to a file. The attributes
        // return first, which say how the others are written.
        for ([_]Turn{ .new, .attributes, .others }) |turn| {
            var i = t.paths.items.len;
            while (i > 0) {
                i -= 1;
                if (turn != Turn.of(t.paths.items[i], t.was.items[i])) continue;
                // glint-ignore: Z026 -- the merge's error is the one reported; the path stays listed, for `left`
                one(t.gpa, io, repo, index, grants, t.paths.items[i], t.was.items[i]) catch continue;
                t.gpa.free(t.paths.swapRemove(i));
                _ = t.was.swapRemove(i);
            }
        }
        const out = left orelse return;
        // The list goes over whole: there may be no memory to copy it.
        for (out.paths.items) |path| out.gpa.free(path);
        out.paths.deinit(out.gpa);
        out.* = .{ .gpa = t.gpa, .paths = t.paths };
        t.paths = .empty;
        t.was.clearRetainingCapacity();
    }

    const Turn = enum {
        new,
        attributes,
        others,

        fn of(path: []const u8, was: Was) Turn {
            if (was == .nothing or was == .no_submodule) return .new;
            return if (std.mem.eql(u8, std.Io.Dir.path.basenamePosix(path), ".gitattributes")) .attributes else .others;
        }
    };

    fn one(gpa: Allocator, io: Io, repo: *Repository, index: *index_mod.Index, grants: Grants, path: []const u8, was: Was) (worktree.Error || repo_mod.Error || error{Lost})!void {
        const wt = repo.workDirectory() orelse return error.Lost;
        const blob = switch (was) {
            .nothing => null,
            .no_submodule => return removeSubmodule(io, repo, grants, path),
            .entry => |blob| blob,
            .entry_if_gone => |blob| if (try stands(io, wt, path)) return else blob,
            .ignored => return if (try stands(io, wt, path)) {} else error.Lost,
            .ignored_under => |stat| {
                const found = if (try worktree.realLeadingPath(io, wt, path)) try fs.statAt(io, wt, path) else null;
                return if (found != null and std.meta.eql(found.?.stat, stat)) {} else error.Lost;
            },
        };
        var state = try repo.loadWorktree(io, .{ .filters = grants.filters });
        defer state.deinit(io);
        _ = try worktree.writePaths(gpa, io, wt, .{
            .index = index,
            .db = repo.objectDatabase(),
            .writes = &.{.{ .path = path, .blob = blob, .index = false }},
        }, .{ .rules = state.rules(), .programs = grants.programs });
    }

    /// Take the directory made for a submodule away, and those above it that
    /// it leaves empty. One with anything in it stays, and is lost.
    fn removeSubmodule(io: Io, repo: *Repository, grants: Grants, path: []const u8) (worktree.Error || repo_mod.Error || error{Lost})!void {
        const wt = repo.workDirectory().?;
        var state = try repo.loadWorktree(io, .{ .filters = grants.filters });
        defer state.deinit(io);
        try worktree.removeGitlink(io, wt, path, state.rules());
        if (try stands(io, wt, path)) return error.Lost;
        var above = Io.Dir.path.dirnamePosix(path);
        while (above) |dir| : (above = Io.Dir.path.dirnamePosix(dir)) {
            if (!try worktree.realLeadingPath(io, wt, dir) or !try fs.removeIfEmpty(io, wt, dir)) return;
        }
    }

    fn stands(io: Io, wt: Io.Dir, path: []const u8) worktree.Error!bool {
        return try worktree.realLeadingPath(io, wt, path) and try fs.statAt(io, wt, path) != null;
    }
};
