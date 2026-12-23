//! What the caller of a repository's operation lets it run.

const filter = @import("../checkout/filter.zig");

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
