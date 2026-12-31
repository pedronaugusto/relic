//! The working file's lines, each with the commit it comes from: `git blame
//! <path>` with no commit named. The file is read as git would store it and
//! handed to `diff.blame` as a version after `HEAD`.

const ErrorNamespace = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const index_mod = @import("../index/index.zig");
const fs = @import("../fs/fs.zig");
const checkout = @import("../checkout/checkout.zig");
const convert = @import("../checkout/convert.zig");
const filter = @import("../checkout/filter.zig");
const input = @import("../checkout/input.zig");
const diff_blame = @import("../diff/blame.zig");
const Grants = @import("../repo/grants.zig").Grants;
const Repository = @import("../repo/repo.zig").Repository;

const Oid = hash.Oid;

/// Errors from blaming a working file.
pub const Error = checkout.Error || Repository.Error || Repository.LoadWorktreeError || index_mod.ReadError || diff_blame.Error || error{
    /// The repository has no working tree.
    BareRepository,
    /// `HEAD` names a branch with no commit yet: there is no history.
    UnbornBranch,
    /// `MERGE_HEAD` holds a line that is not an object name.
    MalformedRef,
};

/// How a working file is blamed.
pub const Options = struct {
    /// What the file may be read through.
    grants: Grants,
    /// How the blame is taken. `lines` counts the file's lines as it is
    /// stored, which are the ones on disk. With no `drivers.attrs` the
    /// repository's own drivers are taken.
    blame: diff_blame.Options = .{},
    /// Told of a filter that was passed over and why one failed.
    filter_report: ?*filter.Report = null,
};

/// Blame the file at `path`, from the top of the working tree, as it stands
/// there. Its parents are `HEAD` and, while a merge is in progress, the
/// commits merged. A file the index does not have is read too, and is all
/// `Hunk.commit = null`, where git refuses it.
pub fn file(gpa: Allocator, io: Io, repo: *Repository, path: []const u8, options: Options) Error!diff_blame.Blame {
    const wt = repo.workDirectory() orelse return error.BareRepository;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = (try repo.head(io)) orelse return error.UnbornBranch;
    defer repo.allocator().free(head.name);
    var state = try repo.loadWorktree(io, .{ .filters = options.grants.filters });
    defer state.deinit(io);
    var index = try repo.openIndex(io);
    defer index.deinit();
    const db = repo.objectDatabase();
    const rules = state.rules().over(&index, db);

    var blame = options.blame;
    if (blame.drivers.attrs == null) {
        const from = rules.from(wt);
        blame.drivers = .{ .attrs = &state.attributes, .work_dir = from.wt, .behind = from.behind, .config = repo.configuration() };
    }
    const bytes = try stored(gpa, arena, io, repo, .{ .path = path, .index = &index, .rules = rules }, options);
    return diff_blame.file(gpa, io, db, .{
        .commit = head.oid,
        .path = path,
        .buffer = .{ .bytes = bytes, .merging = try merging(arena, io, repo), .index = &index },
    }, blame);
}

const Reading = struct { path: []const u8, index: *const index_mod.Index, rules: checkout.Rules };

/// The file's bytes as git would store them, or a symbolic link's target.
fn stored(gpa: Allocator, arena: Allocator, io: Io, repo: *Repository, from: Reading, options: Options) Error![]const u8 {
    const wt = repo.workDirectory() orelse return error.BareRepository;
    const db = repo.objectDatabase();
    const rules = from.rules;
    const path = (try checkout.readable(from.path, rules.protect)).bytes;
    const found = (try fs.statAt(io, wt, path)) orelse return error.PathNotFound;
    switch (found.kind) {
        .sym_link => {
            const buffer = try arena.create([input.max_link_len]u8);
            return try input.link(io, wt, path, buffer);
        },
        .file => {},
        else => return error.PathNotFound,
    }
    const tracked = if (from.index.find(path)) |entry| entry.mode else null;
    // Without `core.symlinks` a link is a file holding its target.
    const attrs = if (rules.modeOnDisk(found, tracked) == .symlink) null else rules.attrs;
    const a = attrs orelse return try fs.readFileSized(arena, io, wt, path, .{ .size = found.size, .max_bytes = 1 << 31 });
    var conv: convert.Session = .open(gpa, io, .{
        .wt = .of(wt),
        .kind = db.objectFormat(),
        .core = rules.core,
        .filters = rules.filters,
        .programs = options.grants.programs,
        .report = options.filter_report,
        .index = from.index,
        .db = db,
    });
    defer conv.deinit(io);
    try a.enter(io, rules.from(wt), path);
    const applied = try a.lookup(arena, path, .file);
    return (try conv.toGitFile(arena, .{ .path = path, .size = found.size, .applied = applied }, .{ .storing = .hash_only })).bytes;
}

/// The commits of `MERGE_HEAD`, none where no merge is in progress.
fn merging(arena: Allocator, io: Io, repo: *Repository) Error![]const Oid {
    const text = (try repo.refStore().special().readAll(arena, io, .merge_head)) orelse return &.{};
    var out: std.ArrayList(Oid) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 and lines.peek() == null) break;
        try out.append(arena, Oid.parse(repo.objectFormat(), line) catch return error.MalformedRef);
    }
    return out.items;
}
