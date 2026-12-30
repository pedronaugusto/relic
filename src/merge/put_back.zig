//! Takes back what a merge did to the working tree when it is stopped before
//! its index is written, as `git merge` does.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const aegis = @import("aegis");

const fs = @import("../fs/fs.zig");
const convert = @import("../checkout/convert.zig");
const worktree = @import("../checkout/checkout.zig");
const Odb = @import("../odb/odb.zig").Odb;
const Repository = @import("../repo/repo.zig").Repository;
const Grants = @import("../repo/grants.zig").Grants;

/// The files a stopped merge could not put back, those among them that it
/// wrote again under a `.gitattributes` it could not.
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
    /// `left`. This is for a merge whose index is not on the disk yet: the
    /// one there, with the attributes it has, is the one from before the
    /// merge, and says how each file is written. Once the merge's index is
    /// there its files belong with it, and `keep` comes first.
    ///
    /// A cancel waits until it is done, and is the caller's next one. The
    /// merge's own error is the one its caller reports, so this has none.
    pub fn putBack(t: *Touched, io: Io, repo: *Repository, grants: Grants, left: ?*NotPutBack) void {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        // With no rules to write by every path stays listed, for `left`.
        t.putEach(io, repo, grants) catch |err| std.log.scoped(.relic).warn("nothing a stopped merge changed could be put back: {t}", .{err});
        const out = left orelse return;
        // The list goes over whole: there may be no memory to copy it.
        for (out.paths.items) |path| out.gpa.free(path);
        out.paths.deinit(out.gpa);
        out.* = .{ .gpa = t.gpa, .paths = t.paths };
        t.paths = .empty;
        t.was.clearRetainingCapacity();
    }

    const Failed = worktree.Error || Repository.Error || Repository.LoadWorktreeError || error{Lost};

    /// Put back every file noted, by one reading of the rules, and leave
    /// listed those that cannot be.
    fn putEach(t: *Touched, io: Io, repo: *Repository, grants: Grants) Failed!void {
        if (t.paths.items.len == 0) return;
        const wt = repo.workDirectory() orelse return error.Lost;
        const db = repo.objectDatabase();
        var index = try repo.openIndex(io);
        defer index.deinit();
        var state = try repo.loadWorktree(io, .{ .filters = grants.filters });
        defer state.deinit(io);
        const rules = state.rules().over(&index, db);
        var conv: convert.Session = .open(t.gpa, io, .{
            .wt = .of(wt),
            .kind = db.objectFormat(),
            .core = rules.core,
            .filters = rules.filters,
            .programs = grants.programs,
        });
        defer conv.deinit(io);

        // All that goes does so before anything returns: a directory the
        // merge made gives way to a file, and where its `.gitattributes` were,
        // the index's say how each file is written, in whatever order. What
        // did not go is found standing below, but a `.gitattributes` that did
        // not still rules what is written: those come first in the list.
        var ruling: usize = 0;
        for (0..t.paths.items.len) |i| {
            const went = if (takeAway(io, wt, rules, t.paths.items[i], t.was.items[i])) |_| true else |_| !(stands(io, wt, t.paths.items[i]) catch true);
            if (went or !isAttributes(t.paths.items[i])) continue;
            std.mem.swap([]u8, &t.paths.items[i], &t.paths.items[ruling]);
            std.mem.swap(Was, &t.was.items[i], &t.was.items[ruling]);
            ruling += 1;
        }
        const back: Back = .{ .gpa = t.gpa, .wt = .of(wt), .db = db, .conv = &conv, .rules = rules };
        var kept: usize = 0;
        for (t.paths.items, t.was.items, 0..) |path, was, i| {
            // The merge's error is the one reported; the path stays listed, for `left`.
            // What was written by the merge's own rules may not be what was
            // there; the files with those rules stay listed, at the front.
            const there = if (back.bring(io, path, was)) |brought|
                i >= ruling and (brought == .as_it_was or !ruledByAny(t.paths.items[0..ruling], path))
            else |_|
                false;
            if (there) {
                t.gpa.free(path);
                continue;
            }
            t.paths.items[kept] = path;
            t.was.items[kept] = was;
            kept += 1;
        }
        t.paths.shrinkRetainingCapacity(kept);
        t.was.shrinkRetainingCapacity(kept);
    }

    fn isAttributes(path: []const u8) bool {
        return std.mem.eql(u8, Io.Dir.path.basenamePosix(path), ".gitattributes");
    }

    /// Whether one of `attributes`, paths of `.gitattributes` files, says how
    /// the file at `path` is written: one of its directory, or of one above.
    fn ruledByAny(attributes: []const []u8, path: []const u8) bool {
        for (attributes) |rules| {
            const dir = Io.Dir.path.dirnamePosix(rules) orelse return true;
            if (path.len > dir.len and path[dir.len] == '/' and std.mem.startsWith(u8, path, dir)) return true;
        }
        return false;
    }

    /// Take away what the merge put at `path` where nothing was, and a
    /// `.gitattributes` it wrote over another.
    fn takeAway(io: Io, wt: Io.Dir, rules: worktree.Rules, path: []const u8, was: Was) Failed!void {
        switch (was) {
            .nothing => try worktree.removeEntry(io, wt, path, rules.protect),
            .no_submodule => try removeSubmodule(io, wt, rules, path),
            .entry => if (isAttributes(path)) try worktree.removeEntry(io, wt, path, rules.protect),
            .entry_if_gone, .ignored, .ignored_under => {},
        }
    }

    /// What brings a file back.
    const Back = struct {
        gpa: Allocator,
        wt: aegis.own.Unowned(Io.Dir),
        db: *Odb,
        conv: *convert.Session,
        rules: worktree.Rules,

        const Brought = enum { as_it_was, written };

        /// See that `path` holds what was there, written again where it is
        /// in the index.
        fn bring(b: *const Back, io: Io, path: []const u8, was: Was) Failed!Brought {
            const wt = b.wt.get();
            const blob = switch (was) {
                .nothing, .no_submodule => return if (try stands(io, wt, path)) error.Lost else .as_it_was,
                .entry => |blob| blob,
                .entry_if_gone => |blob| if (try stands(io, wt, path)) return .as_it_was else blob,
                .ignored => return if (try stands(io, wt, path)) .as_it_was else error.Lost,
                .ignored_under => |stat| {
                    const found = if (try worktree.realLeadingPath(io, wt, path)) try fs.statAt(io, wt, path) else null;
                    return if (found != null and std.meta.eql(found.?.stat, stat)) .as_it_was else error.Lost;
                },
            };
            if (blob.mode != .gitlink and try worktree.realLeadingPath(io, wt, path)) {
                const found = try fs.statAt(io, wt, path);
                if (found != null and found.?.kind == .directory) try worktree.removeEmptyTree(io, wt, path);
            }
            _ = try worktree.writeEntry(b.gpa, io, wt, .{ .db = b.db, .conv = b.conv, .path = path, .mode = blob.mode, .oid = blob.oid, .rules = b.rules });
            return .written;
        }
    };

    /// Take the directory made for a submodule away, and those above it that
    /// it leaves empty. One with anything in it stays.
    fn removeSubmodule(io: Io, wt: Io.Dir, rules: worktree.Rules, path: []const u8) Failed!void {
        try worktree.removeGitlink(io, wt, path, rules);
        if (try stands(io, wt, path)) return;
        var above = Io.Dir.path.dirnamePosix(path);
        while (above) |dir| : (above = Io.Dir.path.dirnamePosix(dir)) {
            if (!try worktree.realLeadingPath(io, wt, dir) or !try fs.removeIfEmpty(io, wt, dir)) return;
        }
    }

    fn stands(io: Io, wt: Io.Dir, path: []const u8) Failed!bool {
        return try worktree.realLeadingPath(io, wt, path) and try fs.statAt(io, wt, path) != null;
    }
};
