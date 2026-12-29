//! What the repositories this one borrows objects from have at their refs,
//! as git's `odb_for_each_alternate_ref` reads it: for each alternate that
//! is a repository -- `<repository>/objects`, with `refs` beside it -- the
//! objects `core.alternateRefsCommand` prints when this repository sets
//! it, run through the shell with the alternate's path, and otherwise the
//! objects the alternate's refs name, only those under
//! `core.alternateRefsPrefixes` when that is set. A server shows them to a
//! pushing client as `.have`, and a fetch starts its negotiation from them,
//! so what an alternate holds is not sent again.

const std = @import("std");
const expect = @import("shakedown").expect;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const config_mod = @import("../config/config.zig");
const fs = @import("../fs/fs.zig");
const disk_names = @import("../fs.zig").disk_names;
const hash = @import("../hash/hash.zig");
const program = @import("../process.zig").program;
const repo_mod = @import("../repo/repo.zig");
const warning = @import("../report.zig").warning;
const local = @import("local.zig");

const Oid = hash.Oid;

/// Errors from reading the alternates' refs.
pub const Error = error{
    /// `core.alternateRefsCommand` is set and the caller gave no
    /// `program.Programs` to run it with.
    AlternateRefsCommandNotRun,
} || program.Error || local.Error || Allocator.Error || Io.Cancelable;

/// Every object the alternates' refs name, in the order git reads them;
/// the caller's, freed with `gpa`. A command whose output stops being
/// object names is read to there, with git's warning.
pub fn read(gpa: Allocator, io: Io, repo: *repo_mod.Repository, programs: ?program.Programs, warnings: ?*warning.Warnings) Error![]Oid {
    var out: std.ArrayList(Oid) = .empty;
    errdefer out.deinit(gpa);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const config = repo.configuration();
    const command = config.get("core.alternaterefscommand");
    const prefixes = config.get("core.alternaterefsprefixes");
    for (try repo.objectDatabase().borrowedDirectories(arena)) |objects| {
        if (!std.mem.endsWith(u8, objects, "/objects")) continue;
        const repo_path = objects[0 .. objects.len - "/objects".len];
        var top = disk_names.openDir(io, .cwd(), repo_path, .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        defer top.close(io);
        const refs = top.statFile(io, "refs", .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        if (refs.kind != .directory) continue;
        if (command) |line| {
            const allowed = programs orelse return error.AlternateRefsCommandNotRun;
            try fromCommand(gpa, io, allowed, line, repo_path, repo.objectFormat(), &out, warnings);
        } else try fromRefs(gpa, io, repo_path, .{ .prefixes = prefixes, .config = config }, &out);
    }
    return out.toOwnedSlice(gpa);
}

const RefsOf = struct {
    /// `core.alternateRefsPrefixes`.
    prefixes: ?[]const u8,
    /// The borrowing repository's configuration.
    config: *const config_mod.Config,
};

/// git's `for-each-ref --format=%(objectname) [-- <prefixes>]` in the
/// alternate, started with its git directory named: hidden refs are listed
/// too, and one that cannot list its refs offers none, as they only save
/// sending what is there.
fn fromRefs(gpa: Allocator, io: Io, repo_path: []const u8, how: RefsOf, out: *std.ArrayList(Oid)) Error!void {
    var options = local.personsOptions(how.config);
    options.explicit = true;
    var other = local.Remote.open(gpa, io, repo_path, options) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => return,
    };
    defer other.deinit(io);
    var refs = other.listAllRefs(gpa, io, &.{"refs/"}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => return,
    };
    defer refs.deinit();
    for (refs.refs) |ref| {
        if (how.prefixes) |list| if (!underAny(ref.name, list)) continue;
        try out.append(gpa, ref.oid);
    }
}

/// Whether `name` is one of `list`'s whitespace-separated patterns, or
/// under one, as `for-each-ref` matches a pattern with no wildcard.
fn underAny(name: []const u8, list: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, list, " \t\n");
    while (it.next()) |p| {
        if (!std.mem.startsWith(u8, name, p)) continue;
        if (name.len == p.len or p[p.len - 1] == '/' or name[p.len] == '/') return true;
    }
    return false;
}

/// `<command> <repo_path>` through the shell, with the variables that
/// point git at a repository cleared, each line of its output an object's
/// name.
fn fromCommand(gpa: Allocator, io: Io, programs: program.Programs, line: []const u8, repo_path: []const u8, kind: hash.Kind, out: *std.ArrayList(Oid), warnings: ?*warning.Warnings) Error!void {
    var outcome = try program.run(gpa, io, programs, .{
        .argv = &.{ line, repo_path },
        .shell = true,
        .unset = &program.repository_variables,
        .stderr = .inherit,
    }, .{});
    defer outcome.deinit(gpa);
    var lines = std.mem.splitScalar(u8, outcome.stdout, '\n');
    while (lines.next()) |text| {
        if (text.len == 0 and lines.peek() == null) break;
        const oid = Oid.parse(kind, text) catch {
            if (warnings) |sink| try sink.add(.{ .alternate_refs_line = text });
            return;
        };
        try out.append(gpa, oid);
    }
}

test "a pattern takes a ref at it or under it, as for-each-ref's does" {
    try std.testing.expect(underAny("refs/heads/main", "refs/heads"));
    try std.testing.expect(underAny("refs/heads/main", "refs/tags refs/heads/"));
    try std.testing.expect(underAny("refs/heads/main", "refs/heads/main"));
    try std.testing.expect(!underAny("refs/heads/main", "refs/heads/ma"));
    try std.testing.expect(!underAny("refs/tags/v1", "refs/heads"));
}

const shakedown = @import("shakedown");
const testgit = @import("../testing/git.zig");

test "a cancel that lands in finding an alternate's refs is returned, not taken for no repository there" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var lender = try testgit.Repo.init(gpa, io, &.{});
    defer lender.deinit();
    try lender.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "lent" });
    var borrower = try testgit.Repo.init(gpa, io, &.{});
    defer borrower.deinit();
    // `/`-separated, as `read` names the lender on Windows too, so the
    // plan's paths are the ones it opens.
    const lender_git = try fs.realPathAlloc(gpa, io, lender.dir, ".git");
    defer gpa.free(lender_git);
    const lender_objects = try std.mem.concat(gpa, u8, &.{ lender_git, "/objects" });
    defer gpa.free(lender_objects);
    try borrower.writeFile(io, ".git/objects/info/alternates", lender_objects);
    var repo = try repo_mod.Repository.open(gpa, io, borrower.dir, .{});
    defer repo.deinit(io);
    const refs_path = try std.mem.concat(gpa, u8, &.{ lender_git, "/refs" });
    defer gpa.free(refs_path);
    // The lender opened to look for its refs, its `refs` looked at, and
    // the lender opened as a repository to list them.
    const at = [_]shakedown.IoPlan.At{
        .{ .nth = .{ .call = .dirOpenDir, .n = 1, .path = .{ .exact = lender_git } } },
        .{ .nth = .{ .call = .dirStatFile, .n = 1, .path = .{ .exact = refs_path } } },
        .{ .nth = .{ .call = .dirOpenDir, .n = 2, .path = .{ .exact = lender_git } } },
    };
    for (at) |where| {
        const plan = [_]shakedown.IoPlan.Entry{.{ .at = where, .fault = .cancel, .times = 1 }};
        const faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
        defer faults.deinit();
        if (read(gpa, faults.io(), &repo, null, null)) |tips| {
            gpa.free(tips);
            return error.TestUnexpectedResult;
        } else |err| try expect.equal(error.Canceled, err);
    }
}
