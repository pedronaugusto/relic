//! The LFS objects a clone's checkout finds missing, fetched from the
//! remote's LFS server: what git-lfs's smudge does during `git clone`.
//!
//! The server is opened only when the checkout first asks, so a clone with
//! no LFS content, or one whose filters are not git-lfs's, never looks for
//! an LFS endpoint. What it finds and how it fetches are `lfsapi.Server` and
//! `lfstransfer.Fetcher`'s, the same as a fetch's.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const core = @import("relic_core");
const repo_mod = core.repo;
const lfs = @import("lfs.zig");
const lfsapi = @import("api.zig");
const clone_mod = core.transport.clone;
const filter = @import("filter.zig");
const lfstransfer = @import("transfer.zig");

const ErrorNamespace = @This();

/// A fetcher for one clone's checkout.
pub const Fetcher = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    repo: *repo_mod.Repository,
    /// The remote the clone came from.
    remote: []const u8,
    options: lfsapi.Options,
    server: ?*lfsapi.Server = null,
    inner: ?lfstransfer.Fetcher = null,
    /// Why the server could not be opened, when it could not.
    open_error: ?lfsapi.Server.OpenError = null,
    held: clone_mod.Filters.Held = .{ .vtable = &.{ .release = releaseFetcher } },
    interface: lfs.Fetcher = .{ .vtable = &.{ .fetch = fetchFn } },

    /// The `lfs.Fetcher` a checkout is handed.
    pub fn fetcher(f: *Fetcher) *lfs.Fetcher {
        return &f.interface;
    }

    /// The last fetch's outcome, when there was one.
    pub fn last(f: *const Fetcher) ?*const lfstransfer.Outcome {
        const inner = &(f.inner orelse return null);
        return if (inner.last) |*o| o else null;
    }

    /// Close the server, when it was opened.
    pub fn deinit(f: *Fetcher, io: Io) void {
        if (f.inner) |*i| i.deinit();
        if (f.server) |s| s.deinit(io);
        f.* = undefined;
    }

    fn fetchFn(seam: *lfs.Fetcher, io: Io, store: *const lfs.Store, settings: *const lfs.Settings, wanted: []const lfs.Wanted) lfs.FetchError!void {
        const f: *Fetcher = @alignCast(@fieldParentPtr("interface", seam)); // this function is installed only on a Fetcher's interface
        if (f.server == null) {
            f.server = lfsapi.Server.open(f.gpa, io, f.repo, f.remote, f.options) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                else => {
                    f.open_error = err;
                    return error.LfsFetchFailed;
                },
            };
            f.inner = .{ .server = f.server.? };
        }
        return f.inner.?.fetcher().fetch(io, store, settings, wanted);
    }
};

/// Clone with native LFS filtering and lazy batched downloads, in place of
/// `.configured` filters. A caller's own loader, or `.none`, is obeyed.
pub const Error = clone_mod.Error;
pub fn clone(gpa: Allocator, io: Io, url: []const u8, dir: Io.Dir, options: clone_mod.Options) Error!repo_mod.Repository {
    var with = options;
    if (with.filters == .configured) with.filters = .{ .loader = &loader };
    return clone_mod.clone(gpa, io, url, dir, with);
}
const loader: clone_mod.FilterLoader = .{ .vtable = &.{ .load = loadFilters } };
fn loadFilters(_: *const clone_mod.FilterLoader, gpa: Allocator, io: Io, repository: *repo_mod.Repository, options: clone_mod.FilterOptions) repo_mod.Repository.LoadFiltersError!clone_mod.Filters {
    const fetch = try gpa.create(Fetcher);
    errdefer gpa.destroy(fetch);
    fetch.* = .{
        .gpa = gpa,
        .repo = repository,
        .remote = options.remote,
        .options = .{ .means = options.means, .prompt = options.prompt, .auth_failure = options.auth_failure },
    };
    const configured = repository.configuration().get("filter.lfs.process") != null or repository.configuration().get("filter.lfs.smudge") != null;
    return .{
        .drivers = try filter.load(gpa, io, repository, .{ .fetch = if (configured) fetch.fetcher() else null, .skip_smudge = options.skip_smudge }),
        .held = &fetch.held,
    };
}
fn releaseFetcher(held: *clone_mod.Filters.Held, io: Io) void {
    const fetch: *Fetcher = @alignCast(@fieldParentPtr("held", held)); // this function is installed only on a Fetcher's held
    const gpa = fetch.gpa;
    fetch.deinit(io);
    gpa.destroy(fetch);
}
