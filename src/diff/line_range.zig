//! The lines of a file `-L` names, as `git blame` and `git log` read it
//! (`line-range.c`): `<start>,<end>`, `:<function>`, and what stands for
//! either end, a number, `/<expression>/`, `+<count>` or `-<count>`.

const ErrorNamespace = @This();

const std = @import("std");
const expect = @import("shakedown").expect;
const Allocator = std.mem.Allocator;

const ere = @import("../text.zig").ere;
const driver_mod = @import("driver.zig");

/// Errors from reading a range.
pub const Error = error{
    /// The text is none of git's forms.
    MalformedLineRange,
    /// A line number that is zero or less, or a count of zero.
    LineRangeInvalid,
    /// No line from where the search begins matches the expression, or none
    /// that does starts a function.
    LineRangeNoMatch,
} || ere.Error;

/// Lines of a file, counted from one as git and editors count them.
pub const LineRange = struct {
    pub const Error = ErrorNamespace.Error;

    first: u32,
    /// The last line, in the range; `null` for the file's last.
    last: ?u32 = null,
};

/// Lines counted from zero, `end` the first after them.
pub const Span = struct {
    start: u32,
    end: u32,

    fn lessThan(_: void, a: Span, b: Span) bool {
        return a.start < b.start;
    }
};

/// How many lines `text` has, the last with a line ending or without.
pub fn countLines(text: []const u8) error{InputTooLarge}!u32 {
    if (text.len > std.math.maxInt(u32)) return error.InputTooLarge;
    const newlines = std.mem.count(u8, text, "\n");
    const unterminated = text.len != 0 and text[text.len - 1] != '\n';
    return @intCast(newlines + @intFromBool(unterminated));
}

/// `ranges` of a file of `line_count` lines in the file's order, those that
/// overlap or touch made one; the whole file where there is none.
pub fn spans(arena: Allocator, ranges: []const LineRange, line_count: u32) (Allocator.Error || error{ LineRangeInvalid, LineRangePastEnd })![]const Span {
    if (ranges.len == 0) return arena.dupe(Span, &.{.{ .start = 0, .end = line_count }});
    const given = try arena.alloc(Span, ranges.len);
    for (ranges, given) |range, *span| {
        const last = range.last orelse @max(range.first, line_count);
        if (range.first == 0 or last < range.first) return error.LineRangeInvalid;
        // From the first line to the last is a file with no line in it too.
        const everything = range.first == 1 and range.last == null;
        if (range.first > line_count and !everything) return error.LineRangePastEnd;
        span.* = .{ .start = range.first - 1, .end = @min(last, line_count) };
    }
    // Unique: spans that begin alike become one, whichever is first.
    std.mem.sortUnstable(Span, given, {}, Span.lessThan);
    var kept: usize = 0;
    for (given[1..]) |span| {
        if (span.start <= given[kept].end) {
            given[kept].end = @max(given[kept].end, span.end);
        } else {
            kept += 1;
            given[kept] = span;
        }
    }
    return given[0 .. kept + 1];
}

/// What a range is read by.
pub const Options = struct {
    /// The last line of the range given before this one: a search begins on
    /// the line after it, or at the first line where the text begins with
    /// `^`. Zero for the first range, and `maxInt` for a range before that
    /// ends with the file.
    after: u32 = 0,
    /// What starts a function in the file, for `:<function>`:
    /// `driver.Rule.init` for the driver `driver.Drivers.ofPath` finds.
    /// `null` is git's default, a line that begins with a letter, `_` or
    /// `$`.
    functions: ?*const driver_mod.Rule = null,
};

/// The range `spec`, what follows `-L`, names in `text`, the file it is to
/// be read of. A range past the end of the file is returned as it is. As in
/// git an end before the start is the start, and `,+<count>` with no start
/// is one line short.
pub fn parse(gpa: Allocator, text: []const u8, spec: []const u8, options: Options) Error!LineRange {
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(gpa);
    var pieces = std.mem.splitScalar(u8, text, '\n');
    while (pieces.next()) |line| {
        // What follows the last newline is a line only if there is any.
        if (line.len != 0 or pieces.peek() != null) try lines.append(gpa, line);
    }
    const file: File = .{ .gpa = gpa, .lines = lines.items };
    const from: usize = @min(options.after, lines.items.len);
    if (std.mem.cutPrefix(u8, spec, "^:")) |name| return file.function(name, 0, options.functions);
    if (std.mem.cutPrefix(u8, spec, ":")) |name| return file.function(name, from, options.functions);

    const start = try file.location(spec, .{ .start = from });
    var end: Location = .{ .rest = start.rest };
    if (std.mem.cutPrefix(u8, start.rest, ",")) |rest| end = try file.location(rest, .{ .end = start.line });
    if (end.rest.len != 0) return error.MalformedLineRange;
    var range: LineRange = .{ .first = @max(start.line, 1), .last = if (end.line == 0) null else end.line };
    if (range.last) |last| if (last < range.first) {
        range = .{ .first = last, .last = range.first };
    };
    return range;
}

/// One end of a range: its line, zero where the text has none, and the text
/// after it.
const Location = struct { line: u32 = 0, rest: []const u8 };

/// Which end is read: the start, with how many lines a search passes over,
/// or the end, with the start's line.
const End = union(enum) { start: usize, end: u32 };

const File = struct {
    gpa: Allocator,
    lines: []const []const u8,

    /// git's `parse_loc`.
    fn location(file: File, spec: []const u8, which: End) Error!Location {
        if (spec.len == 0) return .{ .rest = spec };
        const sign: ?u8 = if (spec[0] == '+' or spec[0] == '-') spec[0] else null;
        const digits = if (sign == null) spec else spec[1..];
        if (number(digits)) |count| {
            const rest = digits[count.len..];
            switch (which) {
                .start => if (count.value == 0 or sign == '-') return error.LineRangeInvalid,
                .end => |start| if (sign) |s| {
                    if (count.value == 0) return error.LineRangeInvalid;
                    // git counts from the line after the start, and from the
                    // first line where there is no start.
                    return .{ .rest = rest, .line = if (s == '+') (start +| count.value) - 1 else @max((start +| 1) -| count.value, 1) };
                } else if (count.value == 0) return error.LineRangeInvalid,
            }
            return .{ .rest = rest, .line = count.value };
        }
        if (sign != null) return .{ .rest = spec };
        var from: usize = switch (which) {
            .start => |after| after,
            .end => |start| start,
        };
        var pattern = spec;
        if (which == .start) if (std.mem.cutPrefix(u8, spec, "^")) |rest| {
            from = 0;
            pattern = rest;
        };
        if (pattern.len == 0 or pattern[0] != '/') return .{ .rest = pattern };
        const close = unescaped(pattern[1..], '/') orelse return .{ .rest = pattern };
        const line = try file.search(pattern[1..][0..close], from, null);
        return .{ .line = line, .rest = pattern[1..][close + 1 ..] };
    }

    /// git's `parse_range_funcname`: from the line that starts the function
    /// to the one before the next function starts.
    fn function(file: File, spec: []const u8, from: usize, functions: ?*const driver_mod.Rule) Error!LineRange {
        // Nothing may follow the name, and a `:` ends it.
        if (spec.len == 0 or unescaped(spec, ':') != null) return error.MalformedLineRange;
        var default: driver_mod.Rule = .{ .arena = .init(file.gpa), .regs = &.{} };
        defer default.deinit();
        const rule = functions orelse &default;
        const first = try file.search(spec, from, rule);
        var vm: ere.Vm = try .init(file.gpa, rule.programLen());
        defer vm.deinit(file.gpa);
        var last = first;
        while (last < file.lines.len and !try rule.matches(&vm, file.lines[last])) last += 1;
        return .{ .first = first, .last = last };
    }

    /// The first line after `from` lines that `pattern`, a basic
    /// expression, matches and that starts a function where `functions` is
    /// asked, counted from one.
    fn search(file: File, pattern: []const u8, from: usize, functions: ?*const driver_mod.Rule) Error!u32 {
        var re: ere.Regex = try .compile(file.gpa, pattern, .{ .syntax = .basic });
        defer re.deinit();
        const room = if (functions) |rule| rule.programLen() else 1;
        var vm: ere.Vm = try .init(file.gpa, @max(re.program.len, room));
        defer vm.deinit(file.gpa);
        for (file.lines[@min(from, file.lines.len)..], from..) |line, i| {
            if (try re.findWith(&vm, line, false) == null) continue;
            if (functions) |rule| if (!try rule.matches(&vm, line)) continue;
            return std.math.cast(u32, i + 1) orelse error.LineRangeNoMatch;
        }
        return error.LineRangeNoMatch;
    }
};

const Number = struct { value: u32, len: usize };

/// The decimal digits `text` begins with; more than a `u32` holds is its
/// greatest.
fn number(text: []const u8) ?Number {
    const len = std.mem.findNone(u8, text, "0123456789") orelse text.len;
    if (len == 0) return null;
    var value: u32 = 0;
    for (text[0..len]) |digit| value = value *| 10 +| (digit - '0');
    return .{ .value = value, .len = len };
}

/// Where `text` has `wanted` with no backslash before it.
fn unescaped(text: []const u8, wanted: u8) ?usize {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\') i += 1 else if (text[i] == wanted) return i;
    }
    return null;
}

const sample = "int a(void)\n{\n  ONE;\n}\n\nint b(void)\n{\n  two;\n}\n";

test "every form of -L names the lines git takes it for" {
    const Case = struct { spec: []const u8, first: u32, last: ?u32, after: u32 = 0 };
    for ([_]Case{
        .{ .spec = "", .first = 1, .last = null },
        .{ .spec = ",", .first = 1, .last = null },
        .{ .spec = "3", .first = 3, .last = null },
        .{ .spec = "+3", .first = 3, .last = null },
        .{ .spec = ",3", .first = 1, .last = 3 },
        .{ .spec = "3,99", .first = 3, .last = 99 },
        .{ .spec = "20", .first = 20, .last = null },
        .{ .spec = "6,2", .first = 2, .last = 6 },
        .{ .spec = "3,+2", .first = 3, .last = 4 },
        .{ .spec = "3,+1", .first = 3, .last = 3 },
        .{ .spec = "6,-3", .first = 4, .last = 6 },
        .{ .spec = "2,-9", .first = 1, .last = 2 },
        // One short with no start, and the whole file for one.
        .{ .spec = ",+3", .first = 1, .last = 2 },
        .{ .spec = ",+1", .first = 1, .last = null },
        .{ .spec = "/two/", .first = 8, .last = null },
        .{ .spec = "/two/,+1", .first = 8, .last = 8 },
        .{ .spec = "/one\\|ONE/,/}/", .first = 3, .last = 4 },
        .{ .spec = "/^$/", .first = 5, .last = null },
        .{ .spec = "/int/,+1", .first = 6, .last = 6, .after = 1 },
        .{ .spec = "^/int/,+1", .first = 1, .last = 1, .after = 1 },
        .{ .spec = ":a", .first = 1, .last = 5 },
        .{ .spec = ":b", .first = 6, .last = 9 },
        .{ .spec = ":int", .first = 6, .last = 9, .after = 1 },
        .{ .spec = "^:int", .first = 1, .last = 5, .after = 1 },
        // More than a line number holds is the greatest one.
        .{ .spec = "1,99999999999", .first = 1, .last = std.math.maxInt(u32) },
    }) |case| {
        errdefer std.debug.print("-L '{s}'\n", .{case.spec});
        const range = try parse(std.testing.allocator, sample, case.spec, .{ .after = case.after });
        try expect.equal(case.first, range.first);
        try expect.equal(case.last, range.last);
    }
}

test "what git refuses as a range is refused by its reason" {
    const Case = struct { spec: []const u8, err: Error, after: u32 = 0 };
    for ([_]Case{
        .{ .spec = "0", .err = error.LineRangeInvalid },
        .{ .spec = "-3", .err = error.LineRangeInvalid },
        .{ .spec = "3,0", .err = error.LineRangeInvalid },
        .{ .spec = "3,+0", .err = error.LineRangeInvalid },
        .{ .spec = "3,x", .err = error.MalformedLineRange },
        .{ .spec = "3,4,5", .err = error.MalformedLineRange },
        .{ .spec = "3,+", .err = error.MalformedLineRange },
        .{ .spec = "/^$", .err = error.MalformedLineRange },
        .{ .spec = ":", .err = error.MalformedLineRange },
        .{ .spec = ":a:b", .err = error.MalformedLineRange },
        .{ .spec = "/nope/", .err = error.LineRangeNoMatch },
        .{ .spec = "3,/ONE/", .err = error.LineRangeNoMatch },
        // It is there, and starts no function.
        .{ .spec = ":two", .err = error.LineRangeNoMatch },
        .{ .spec = "/int/", .err = error.LineRangeNoMatch, .after = std.math.maxInt(u32) },
        .{ .spec = "/\\(/", .err = error.InvalidPattern },
    }) |case| {
        errdefer std.debug.print("-L '{s}'\n", .{case.spec});
        try expect.failure(case.err, parse(std.testing.allocator, sample, case.spec, .{ .after = case.after }));
    }
}

test "a function is found by the pattern of the file's driver" {
    const gpa = std.testing.allocator;
    const text = "class A:\n    x = 1\n    def one(self):\n        return 1\n\n    def two(self):\n        return 2\n";
    var python = try driver_mod.Rule.init(gpa, null, "python");
    defer python.deinit();
    const one = try parse(gpa, text, ":one", .{ .functions = &python });
    try expect.equal(3, one.first);
    try expect.equal(5, one.last);
    try expect.failure(error.LineRangeNoMatch, parse(gpa, text, ":one", .{}));
}

test "a range is read whole or not at all, whatever allocation fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn exercise(gpa: Allocator) !void {
            _ = try parse(gpa, sample, ":b", .{});
            _ = try parse(gpa, sample, "/two/,/}/", .{});
        }
    }.exercise, .{});
}
