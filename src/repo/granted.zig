//! The grants of an operation that calls others: the drivers a repository's
//! configuration names are loaded once for all of them.

const Io = @import("std").Io;

const filter = @import("../checkout/filter.zig");
const Filters = @import("grants.zig").Filters;
const Grants = @import("grants.zig").Grants;
const Repository = @import("repo.zig").Repository;

/// What an operation was granted, held for the operations it calls. It must
/// not move while what `grants` returns is in use.
pub const Granted = struct {
    given: Grants,
    /// The drivers of `.configured`.
    loaded: ?filter.Drivers,

    /// `given`, its drivers loaded where it says `.configured`. The
    /// caller's until `deinit`.
    pub fn init(io: Io, repo: *Repository, given: Grants) Repository.LoadFiltersError!Granted {
        return .{
            .given = given,
            .loaded = if (given.filters == .configured) try repo.loadFilters(io, .{}) else null,
        };
    }

    pub fn deinit(g: *Granted, io: Io) void {
        if (g.loaded) |*drivers| drivers.deinit(io);
        g.* = undefined;
    }

    /// What each operation called is granted: what was given, the loaded
    /// drivers lent.
    pub fn grants(g: *const Granted) Grants {
        var each = g.given;
        if (g.loaded) |*drivers| each.filters = .{ .drivers = drivers };
        return each;
    }
};

/// The drivers a working tree's rules were loaded with, for an operation
/// called while they last.
pub fn lent(selected: filter.Selected) Filters {
    return switch (selected) {
        .drivers => |drivers| .{ .drivers = drivers },
        .without => .none,
    };
}
