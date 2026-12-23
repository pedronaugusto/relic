//! What the caller of a repository's operation lets it run.

const hooks = @import("../hooks.zig");
const filter = @import("../checkout/filter.zig");
const program = @import("../process.zig").program;

/// Which filter drivers an operation's files go through.
pub const Filters = union(enum) {
    /// No driver runs. A path under a required one is
    /// `error.UnsupportedAttribute`; any other is passed over and reported.
    none,
    /// The drivers this repository's configuration names, loaded for the
    /// call.
    configured,
    /// The caller's, borrowed for the call: `Repository.loadFilters`, or
    /// `relic_lfs.filter.load`.
    drivers: *const filter.Drivers,
};

/// What an operation on a repository may run. No field has a default: each
/// caller says all three.
pub const Grants = struct {
    /// The permission to start a program, a filter's among them. `null`
    /// starts none.
    programs: ?program.Programs,
    /// What runs the repository's hooks, borrowed for the call:
    /// `Repository.hookRunner` makes one. `null` runs none.
    hooks: ?*hooks.Runner,
    /// The drivers the files read and written go through.
    filters: Filters,

    /// Nothing runs.
    pub const none: Grants = .{ .programs = null, .hooks = null, .filters = .none };
};
