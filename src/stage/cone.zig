//! What a sparse checkout keeps in the working tree, as `mv` and `rm` ask
//! it before they touch an entry: by the patterns, whatever the entry's
//! `skip-worktree` mark says.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const repo_mod = @import("../repo/repo.zig");
const sparse = @import("../patterns.zig").sparse;
const config_mod = @import("../config/config.zig");
const Repository = repo_mod.Repository;

/// The sparse-checkout patterns, asked as git's `path_in_sparse_checkout`
/// asks them: everything is in when there are none.
pub const Cone = struct {
    patterns: ?sparse.Patterns,
    /// `core.sparseCheckout` with `core.sparseCheckoutCone`.
    cone_mode: bool,

    pub const LoadError = repo_mod.Error || config_mod.ValueError || sparse.Error;

    /// What the repository's settings and `info/sparse-checkout` say now.
    pub fn load(gpa: Allocator, io: Io, repo: *Repository) LoadError!Cone {
        _ = try repo.refreshConfig(io, .{});
        const config = repo.configuration();
        if (!try config.getBool("core.sparsecheckout", false)) return .{ .patterns = null, .cone_mode = false };
        const cone_mode = try config.getBool("core.sparsecheckoutcone", false);
        return .{
            .patterns = try sparse.Patterns.load(gpa, io, repo.gitDirectory(), .{ .case_fold = repo.settings().ignore_case, .cone = cone_mode }),
            .cone_mode = cone_mode,
        };
    }

    pub fn deinit(c: *Cone) void {
        if (c.patterns) |*p| p.deinit();
        c.* = undefined;
    }

    /// Whether `path` is in. `cone_only` is git's
    /// `path_in_cone_mode_sparse_checkout`: patterns that are not a cone
    /// leave everything in.
    pub fn includes(c: *const Cone, path: []const u8, cone_only: bool) bool {
        const p = if (c.patterns) |*p| p else return true;
        if (path.len == 0 or (cone_only and p.cone == null)) return true;
        // A path ending in a slash is asked about as git asks it: as a
        // file in that directory.
        if (path[path.len - 1] == '/') {
            var buf: [4096]u8 = undefined;
            if (path.len + 1 > buf.len) return true;
            @memcpy(buf[0..path.len], path);
            buf[path.len] = '-';
            return p.includes(buf[0 .. path.len + 1], .file);
        }
        return p.includes(path, .file);
    }
};
