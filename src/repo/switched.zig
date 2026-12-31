//! `HEAD` moved as a checkout moves it, once the index and the working tree
//! are at the commit it goes to: git's `update_refs_for_switch`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const head_mod = @import("head.zig");
const hooks = @import("../hooks.zig");
const object = @import("../object/object.zig");
const refs_mod = @import("../refs/refs.zig");
const repo_mod = @import("repo.zig");
const under_way = @import("under_way.zig");

const Oid = hash.Oid;
const Repository = repo_mod.Repository;

/// Errors from the move.
pub const Error = head_mod.Error || refs_mod.TransactionError || under_way.Error || hooks.Error;

/// Where `HEAD` goes.
pub const To = struct {
    commit: Oid,
    /// The whole name of the branch it names from now on, which is at
    /// `commit`; `null` detaches it.
    branch: ?[]const u8,
    /// What its log calls the place.
    name: []const u8,
};

/// Whom the move is told to.
pub const Options = struct {
    who: object.Signature,
    hooks: ?*hooks.Runner,
};

/// What git calls the place `from` is: the branch without `refs/heads/`, the
/// commit's whole name, or "(invalid)" before the first commit.
pub fn describe(from: *const head_mod.Head, buf: *[hash.max_hex_len]u8) []const u8 {
    if (from.shortName()) |name| return name;
    return if (from.oid) |oid| oid.hex(buf) else "(invalid)";
}

/// Move `HEAD` from `from` to `to` with git's log line, end what was under way
/// there, and run `post-checkout`, whose end is returned: git makes it the
/// command's own. `null` with no hooks.
pub fn move(gpa: Allocator, io: Io, repo: *Repository, from: *const head_mod.Head, to: To, options: Options) Error!?hooks.Ran {
    var hex: [hash.max_hex_len]u8 = undefined;
    const message = try gpa.print("checkout: moving from {s} to {s}", .{ describe(from, &hex), to.name });
    defer gpa.free(message);
    const line: head_mod.Log = .{ .who = options.who, .message = message, .hooks = options.hooks };
    if (to.branch) |branch| {
        try head_mod.attach(io, repo, branch, from.oid, line);
    } else if (from.branch != null or from.oid == null or !from.oid.?.eql(to.commit)) {
        // A detached `HEAD` that stays where it is changes no ref, and git
        // logs no move.
        try head_mod.detach(io, repo, from.oid, to.commit, line);
    } else if (options.hooks) |runner| {
        // Its hook is told of it all the same.
        var tx = repo.beginRefs(runner);
        defer tx.deinit(io);
        try tx.change("HEAD", .{ .direct = to.commit }, .any, .{ .no_deref = true });
        try tx.commit(io, null);
    }
    try under_way.endAll(io, repo, .{ .who = options.who, .hooks = options.hooks });
    const runner = options.hooks orelse return null;
    return try runner.postCheckout(io, from.oid orelse Oid.zero(repo.objectFormat()), to.commit, .branch);
}
