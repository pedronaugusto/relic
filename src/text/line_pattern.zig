//! One pattern looked for in one line, as `git grep` and `git log --grep`
//! read it: a fixed string, a basic or an extended expression (`ere.zig`),
//! or one the caller's own matcher answers, git's `-P`.

const ErrorNamespace = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

const ere = @import("ere.zig");

/// Errors from compiling a pattern.
pub const Error = error{
    /// `-P` with no `Matcher`: Perl-compatible expressions, which git
    /// builds with PCRE and this does not have.
    UnsupportedPerlRegex,
    /// A pattern with a NUL in it, which git takes only under `-P`.
    NulInPattern,
} || ere.Error;

/// How patterns are read: `-G`, `-E`, `-F`, `-P`.
pub const Syntax = enum { basic, extended, fixed, perl };

/// Where a match is in a line: `line[start..end]`.
pub const Match = struct { start: usize, end: usize };

/// The matcher a caller brings for `-P`. `find` answers the leftmost
/// match of one pattern — `index` counts the patterns in the order they
/// are given — in `line`, which holds no newline; `not_bol` says the
/// start of `line` is not the start of a line, as when a search resumes
/// after a match. `-i` is the matcher's to apply, and so are the lines of a
/// pattern that holds newlines, each a pattern of its own to git. It is
/// called from several tasks at once. A node its owner embeds, found again from the
/// node by `@fieldParentPtr`.
pub const Matcher = struct {
    vtable: *const VTable,

    pub const VTable = struct {
        find: *const fn (matcher: *const Matcher, index: usize, line: []const u8, not_bol: bool) error{MatchFailed}!?Match,
    };

    pub fn find(m: *const Matcher, index: usize, line: []const u8, not_bol: bool) error{MatchFailed}!?Match {
        return m.vtable.find(m, index, line, not_bol);
    }
};

/// How one pattern is compiled.
pub const Options = struct {
    syntax: Syntax = .basic,
    ignore_case: bool = false,
    /// What answers for a pattern under `-P`.
    perl: ?*const Matcher = null,
    /// The pattern's place among those given, by which `perl` knows it.
    index: usize = 0,
};

/// Errors from looking for a pattern.
pub const FindError = error{
    /// The `Matcher` failed.
    PerlMatchFailed,
} || ere.Regex.FindError;

/// A compiled pattern.
pub const LinePattern = struct {
    pub const Error = ErrorNamespace.Error;

    kind: Kind,
    ignore_case: bool,

    const Kind = union(enum) {
        fixed: []const u8,
        regex: ere.Regex,
        perl: struct { matcher: *const Matcher, index: usize },
    };

    /// Compile `text`, which the pattern borrows: an expression with
    /// nothing special in it is looked for as the fixed string it is.
    pub fn compile(gpa: Allocator, text: []const u8, options: Options) ErrorNamespace.Error!LinePattern {
        if (options.syntax == .perl) {
            // everything under `-P` is the matcher's, fixed text included
            const matcher = options.perl orelse return error.UnsupportedPerlRegex;
            return .{ .kind = .{ .perl = .{ .matcher = matcher, .index = options.index } }, .ignore_case = options.ignore_case };
        }
        if (std.mem.findScalar(u8, text, 0) != null) return error.NulInPattern;
        if (options.syntax == .fixed or !hasSpecial(text)) return .{ .kind = .{ .fixed = text }, .ignore_case = options.ignore_case };
        const regex: ere.Regex = try .compile(gpa, text, .{
            .syntax = if (options.syntax == .extended) .extended else .basic,
            .icase = options.ignore_case,
        });
        return .{ .kind = .{ .regex = regex }, .ignore_case = options.ignore_case };
    }

    /// Release what an expression compiled to.
    pub fn deinit(p: *LinePattern) void {
        switch (p.kind) {
            .regex => |*regex| regex.deinit(),
            .fixed, .perl => {},
        }
        p.* = undefined;
    }

    /// The machine `find` runs an expression on, for a caller that keeps
    /// one between lines; `null` for a pattern that needs none.
    pub fn machine(p: *const LinePattern, gpa: Allocator) Allocator.Error!?ere.Vm {
        return switch (p.kind) {
            .regex => |*regex| try .init(gpa, regex.program.len),
            .fixed, .perl => null,
        };
    }

    /// The leftmost match in `line`, or `null`. `vm` is what `machine`
    /// gave. `not_bol` says the start of `line` is not the start of a line.
    pub fn find(p: *const LinePattern, vm: ?*ere.Vm, line: []const u8, not_bol: bool) FindError!?Match {
        switch (p.kind) {
            .fixed => |text| return findFixed(text, line, p.ignore_case),
            .regex => |*regex| {
                const m = try regex.findWith(vm.?, line, not_bol) orelse return null;
                return .{ .start = m.start, .end = m.end };
            },
            .perl => |perl| return perl.matcher.find(perl.index, line, not_bol) catch return error.PerlMatchFailed,
        }
    }
};

/// Whether git takes `text` for an expression: any byte it calls special.
fn hasSpecial(text: []const u8) bool {
    return std.mem.findAny(u8, text, "*?[\\$()+.^{|") != null;
}

fn findFixed(needle: []const u8, hay: []const u8, ignore_case: bool) ?Match {
    if (needle.len == 0) return .{ .start = 0, .end = 0 };
    const at = (if (ignore_case) std.ascii.findIgnoreCase(hay, needle) else std.mem.find(u8, hay, needle)) orelse return null;
    return .{ .start = at, .end = at + needle.len };
}

const testing = std.testing;

test "a pattern is read by its syntax" {
    const Case = struct { text: []const u8, syntax: Syntax, line: []const u8, ignore_case: bool = false, match: ?Match };
    for ([_]Case{
        .{ .text = "a.c", .syntax = .fixed, .line = "abc a.c", .match = .{ .start = 4, .end = 7 } },
        .{ .text = "a.c", .syntax = .basic, .line = "abc a.c", .match = .{ .start = 0, .end = 3 } },
        .{ .text = "a+", .syntax = .basic, .line = "aa a+", .match = .{ .start = 3, .end = 5 } },
        .{ .text = "a+", .syntax = .extended, .line = "aa a+", .match = .{ .start = 0, .end = 2 } },
        .{ .text = "FIX", .syntax = .basic, .line = "a fix", .match = null },
        .{ .text = "FIX", .syntax = .basic, .line = "a fix", .ignore_case = true, .match = .{ .start = 2, .end = 5 } },
        .{ .text = "", .syntax = .basic, .line = "", .match = .{ .start = 0, .end = 0 } },
    }) |case| {
        var pattern: LinePattern = try .compile(testing.allocator, case.text, .{ .syntax = case.syntax, .ignore_case = case.ignore_case });
        defer pattern.deinit();
        var vm = try pattern.machine(testing.allocator);
        defer if (vm) |*v| v.deinit(testing.allocator);
        try testing.expectEqual(case.match, try pattern.find(if (vm) |*v| v else null, case.line, false));
    }
    try testing.expectError(error.NulInPattern, LinePattern.compile(testing.allocator, "a\x00b", .{}));
    try testing.expectError(error.UnsupportedPerlRegex, LinePattern.compile(testing.allocator, "a", .{ .syntax = .perl }));
}
