//! Git basic and extended regular expressions. Boolean revision-message
//! searches and leftmost-longest grep searches share the parser and matcher.
//! Each adapter selects its newline policy; GNU character classes, word
//! boundaries and backreferences have the same meaning in both. A pattern
//! nests so deep and compiles to so much at most, and a backreference search,
//! which keeps what it has left to try on the heap, has bounded work; each
//! fails explicitly at its limit.

const ErrorNamespace = @This();

const std = @import("std");
const expect = @import("../testing/expect.zig");
const shakedown_mod = @import("shakedown");
const Allocator = std.mem.Allocator;

/// Errors from compiling or searching.
pub const Error = error{
    /// A pattern POSIX does not allow: an unclosed group or bracket, a
    /// quantifier with nothing before it, a bad interval.
    InvalidPattern,
    /// A pattern that nests deeper or compiles to more than the limits, or
    /// a search that took more work than the budget allows.
    PatternTooComplex,
} || Allocator.Error;

/// Boolean commit-message adapter over the same git ERE core as `Regex`.
/// Git compiles revision message searches without REG_NEWLINE.
pub const Pattern = struct {
    pub const Error = ErrorNamespace.Error;

    regex: Regex,

    pub fn compile(gpa: Allocator, text: []const u8) ErrorNamespace.Error!Pattern {
        return .{ .regex = try Regex.compile(gpa, text, .{ .newline = false }) };
    }

    pub fn deinit(p: *Pattern) void {
        p.regex.deinit();
        p.* = undefined;
    }

    pub fn search(p: *const Pattern, gpa: Allocator, text: []const u8) ErrorNamespace.Error!bool {
        return (try p.regex.findMode(gpa, text, false, true)) != null;
    }
};

fn inClass(name: []const u8, c: u8) ?bool {
    const map = .{
        .{ "alpha", std.ascii.isAlphabetic },   .{ "digit", std.ascii.isDigit },
        .{ "alnum", std.ascii.isAlphanumeric }, .{ "upper", std.ascii.isUpper },
        .{ "lower", std.ascii.isLower },        .{ "space", std.ascii.isWhitespace },
        .{ "xdigit", std.ascii.isHex },         .{ "print", std.ascii.isPrint },
        .{ "cntrl", std.ascii.isControl },
    };
    inline for (map) |entry| {
        if (std.mem.eql(u8, name, entry[0])) return entry[1](c);
    }
    if (std.mem.eql(u8, name, "punct")) return std.ascii.isPrint(c) and !std.ascii.isAlphanumeric(c) and c != ' ';
    if (std.mem.eql(u8, name, "blank")) return c == ' ' or c == '\t';
    if (std.mem.eql(u8, name, "graph")) return std.ascii.isPrint(c) and c != ' ';
    return null;
}

const testing = std.testing;

test "a pattern matches where POSIX extended expressions match" {
    const Case = struct { pattern: []const u8, text: []const u8, match: bool };
    for ([_]Case{
        .{ .pattern = "fix", .text = "a fix for it", .match = true },
        .{ .pattern = "^fix", .text = "a fix", .match = false },
        .{ .pattern = "^a f", .text = "a fix", .match = true },
        .{ .pattern = "it$", .text = "for it", .match = true },
        .{ .pattern = "f.x", .text = "fox", .match = true },
        .{ .pattern = "colou?r", .text = "color", .match = true },
        .{ .pattern = "ab+c", .text = "ac", .match = false },
        .{ .pattern = "ab*c", .text = "ac", .match = true },
        .{ .pattern = "(ab)+c", .text = "xababc", .match = true },
        .{ .pattern = "a{2,3}b", .text = "aab", .match = true },
        .{ .pattern = "^a{3}$", .text = "aa", .match = false },
        .{ .pattern = "(cat|dog)s", .text = "hot dogs", .match = true },
        .{ .pattern = "[0-9]+\\.[0-9]", .text = "v1.2", .match = true },
        .{ .pattern = "[^a-z]", .text = "abc", .match = false },
        .{ .pattern = "[[:digit:]]", .text = "r2", .match = true },
        .{ .pattern = "(a*)*b", .text = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaac", .match = false },
        .{ .pattern = "one.two", .text = "one\ntwo", .match = true },
    }) |case| {
        var p = try Pattern.compile(testing.allocator, case.pattern);
        defer p.deinit();
        expect.equal(case.match, try p.search(testing.allocator, case.text)) catch |err| {
            std.debug.print("{s} on {s}\n", .{ case.pattern, case.text });
            return err;
        };
    }
    for ([_][]const u8{ "(ab", "[abc", "a{3,2}", "\\" }) |bad| {
        try expect.failure(error.InvalidPattern, Pattern.compile(testing.allocator, bad));
    }
}

test "fuzz: any pattern compiles or is refused, and any search ends" {
    for (pattern_examples) |bytes| try checkPattern(bytes);
    try shakedown_mod.check(testing.allocator, {}, struct {
        fn one(_: void, case: *shakedown_mod.Case) anyerror!void {
            var buf: [64]u8 = undefined;
            const all = buf[0..shakedown_mod.gen.intRange(case.source, usize, 0, buf.len)];
            case.source.bytes(all);
            try checkPattern(all);
        }
    }.one, .{});
}

/// Inputs the property starts from: the pattern is the first half of each,
/// the subject the rest.
const pattern_examples = [_][]const u8{ "(ab)+c|d*xababc", "[[:alpha:]]{2,}x9" };

/// The first half of `all` compiles or is refused, and a search of the rest
/// ends.
fn checkPattern(all: []const u8) anyerror!void {
    const cut = all.len / 2;
    var p = Pattern.compile(testing.allocator, all[0..cut]) catch |err| switch (err) {
        error.InvalidPattern, error.PatternTooComplex => return,
        else => return err,
    };
    defer p.deinit();
    _ = p.search(testing.allocator, all[cut..]) catch |err| switch (err) {
        error.PatternTooComplex => return,
        else => return err,
    };
}

//=========================================================================
// Regex: basic and extended, with where the match is
//=========================================================================

/// Which grammar a `Regex` is written in.
pub const Syntax = enum {
    /// POSIX basic expressions with GNU's `\+`, `\?` and `\|`: `regcomp`
    /// without `REG_EXTENDED`, what `git grep` uses by default.
    basic,
    /// POSIX extended expressions: `REG_EXTENDED`, `git grep -E`.
    extended,
};

/// How a `Regex` is compiled.
pub const Flags = struct {
    syntax: Syntax = .extended,
    /// `REG_ICASE`, for ASCII letters.
    icase: bool = false,
    /// REG_NEWLINE: dot and negated brackets exclude LF; anchors see lines.
    newline: bool = true,
};

/// Where a match is: `text[start..end]`.
pub const Match = struct { start: usize, end: usize };

const Inst = union(enum) {
    byte: u8,
    set: *const [256]bool,
    any,
    split: struct { x: u32, y: u32 },
    jmp: u32,
    bol,
    eol,
    word_boundary,
    not_word_boundary,
    word_start,
    word_end,
    match,
};

/// The most instructions a pattern may compile to, so a nest of intervals
/// cannot blow up.
const max_program = 1 << 16;

/// The most nodes a compilation may visit, for one whose repeated groups are
/// empty and so add no instruction.
const max_visits = 1 << 20;

/// How deep a pattern may nest, so reading and compiling one takes a bounded
/// stack.
const max_nesting = 256;

/// A compiled pattern, matched one line at a time as `regexec` with
/// `REG_NEWLINE` matches: the leftmost match, and of those the longest.
/// GNU's `\w`, `\W`, `\s`, `\S`, `\b`, `\B`, `\<` and `\>` are understood.
/// A pattern with a back-reference, `\1` to `\9`, is matched as glibc
/// matches it: of every way through the pattern whose references repeat
/// what their groups took, the one ending furthest; a search past a budget
/// of work is refused as `error.PatternTooComplex`.
pub const Regex = struct {
    pub const Error = ErrorNamespace.Error;

    arena: std.heap.ArenaAllocator,
    program: []const Inst,
    /// The pattern itself, for one with a back-reference, which the
    /// program cannot match; `null` for the rest.
    tree: ?*const RNode = null,
    /// The pattern itself, whatever it holds: what `findGroups` matches.
    pattern: *const RNode,
    icase: bool = false,
    newline: bool = true,
    first_bytes: [4]u64 = @splat(std.math.maxInt(u64)),
    nullable: bool = true,

    pub const CompileError = ErrorNamespace.Error;
    pub const FindError = Allocator.Error || error{PatternTooComplex};

    /// Compile `text` under `flags`.
    pub fn compile(gpa: Allocator, text: []const u8, flags: Flags) CompileError!Regex {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var p: RParser = .{ .a = a, .text = text, .flags = flags };
        const tree = try p.parseAlt(0);
        if (p.at != text.len) return error.InvalidPattern;
        const first = firstOf(tree, 0);
        const first_bytes: [4]u64 = if (flags.icase) @splat(std.math.maxInt(u64)) else first.bytes;
        if (p.backrefs) {
            const program = try a.dupe(Inst, &.{.match});
            return .{ .arena = arena, .program = program, .tree = tree, .pattern = tree, .icase = flags.icase, .newline = flags.newline, .first_bytes = first_bytes, .nullable = first.empty };
        }
        var c: Compiler = .{ .a = a, .icase = flags.icase };
        try c.prog.ensureTotalCapacity(a, @min(text.len + 1, max_program));
        try c.emit(tree);
        try c.push(.match);
        return .{ .arena = arena, .program = c.prog.items, .pattern = tree, .icase = flags.icase, .newline = flags.newline, .first_bytes = first_bytes, .nullable = first.empty };
    }

    pub fn deinit(r: *Regex) void {
        r.arena.deinit();
        r.* = undefined;
    }

    /// The leftmost-longest match in `line`, or `null`. `not_bol` is
    /// `REG_NOTBOL`: the start of `line` is not the start of a line, as
    /// when a search resumes after an earlier match.
    pub fn find(r: *const Regex, gpa: Allocator, line: []const u8, not_bol: bool) FindError!?Match {
        return r.findMode(gpa, line, not_bol, false);
    }

    fn findMode(r: *const Regex, gpa: Allocator, line: []const u8, not_bol: bool, boolean: bool) FindError!?Match {
        if (r.tree != null) {
            var room: Backtrack.Room = .{ .gpa = gpa };
            defer room.deinit();
            return Backtrack.find(r, &room, line, not_bol);
        }
        if (r.program.len <= Vm.Scratch.capacity) {
            var scratch: Vm.Scratch = undefined;
            var vm = scratch.vm(gpa, r.program.len);
            vm.boolean = boolean;
            return r.findWith(&vm, line, not_bol);
        }
        var vm: Vm = try .init(gpa, r.program.len);
        vm.boolean = boolean;
        defer vm.deinit(gpa);
        return r.findWith(&vm, line, not_bol);
    }

    /// The groups `regexec` reports: the leftmost-longest match in `line`,
    /// or `null`, and in `groups` what each of the first fifteen groups took
    /// on the way that made it, `null` for one that took no part. The match
    /// is `find`'s, and only the ways through it are looked at.
    pub fn findGroups(r: *const Regex, gpa: Allocator, line: []const u8, groups: *[max_groups]?Match) FindError!?Match {
        const whole = (try r.find(gpa, line, false)) orelse return null;
        var room: Backtrack.Room = .{ .gpa = gpa };
        defer room.deinit();
        groups.* = try Backtrack.groupsOf(r, &room, line, whole);
        groups[0] = whole;
        return whole;
    }

    /// How many groups `findGroups` reports, the whole match at 0 among
    /// them: git's sixteen `regmatch_t`.
    pub const max_groups = 16;

    /// `find` with scratch space the caller keeps between calls.
    pub fn findWith(r: *const Regex, vm: *Vm, line: []const u8, not_bol: bool) FindError!?Match {
        if (r.tree != null) return Backtrack.find(r, &vm.room, line, not_bol);
        vm.newline = r.newline;
        vm.first_bytes = r.first_bytes;
        vm.nullable = r.nullable;
        return vm.run(r.program, line, not_bol);
    }
};

/// Whether a match may start at `at`: a pattern that is not `nullable`
/// starts with one of `first`'s bytes.
fn mayStart(first: *const [4]u64, nullable: bool, line: []const u8, at: usize) bool {
    if (nullable) return true;
    if (at >= line.len) return false;
    const c = line[at];
    return first[c >> 6] & (@as(u64, 1) << @as(u6, @truncate(c))) != 0;
}

/// Every way through a pattern, one start at a time: glibc's answer for one
/// with back-references, the leftmost start and of its ways the furthest
/// end, and for any pattern what its groups took. What is left to match and
/// the ways left to try are kept in `Room`, on the heap, so a long match
/// takes no more stack than a short one.
const Backtrack = struct {
    line: []const u8,
    not_bol: bool,
    icase: bool,
    newline: bool,
    room: *Room,
    /// What the groups last took on the way being tried, and on the way
    /// that ended furthest.
    caps: Groups = @splat(null),
    best: Groups = @splat(null),
    end: ?usize = null,
    /// The work left to the whole search.
    budget: usize,

    const Groups = [Regex.max_groups]?Match;

    /// The work a whole search may take, so a pattern cannot run away: this
    /// much, and so much for each byte of the line.
    const base_budget = 1 << 20;
    const byte_budget = 1 << 6;

    /// What a search keeps, reused from start to start and line to line.
    const Room = struct {
        gpa: Allocator,
        conts: std.ArrayList(Cont) = .empty,
        untried: std.ArrayList(Untried) = .empty,

        fn deinit(room: *Room) void {
            room.conts.deinit(room.gpa);
            room.untried.deinit(room.gpa);
            room.* = undefined;
        }
    };

    /// What is left to match after the node in hand, and in `next` the place
    /// in `Room.conts` of what is left after that.
    const Cont = struct {
        item: Item,
        next: ?usize,

        const Item = union(enum) {
            seq: []const *const RNode,
            close: struct { index: u32, start: usize },
            /// A pass of a repetition: how many there are with it, and where
            /// it began.
            pass: struct { of: *const RNode.Repeat, count: usize, start: usize },
        };
    };

    /// A place on a way: where in the line, what is left to match there, and
    /// how many of `Room.conts` were in use.
    const Place = struct { at: usize, k: ?usize, conts: usize };

    /// What to go back to when the way being tried ends.
    const Untried = union(enum) {
        /// The branches of an alternation not taken yet, one at least.
        branches: struct { rest: []const *const RNode, from: Place },
        /// What follows a repetition, without another pass.
        after: Place,
        /// What follows a repetition of one byte, with one pass fewer each
        /// time, down to where `least` passes end.
        fewer: struct { least: usize, from: Place },
        /// Not a way: what a group had taken before the way took it again.
        group: struct { index: u32, was: ?Match },
    };

    /// The next move of a way: match `node`, or with none go on to `k`.
    const Move = struct { node: ?*const RNode = null, at: usize, k: ?usize };

    fn init(r: *const Regex, room: *Room, line: []const u8, not_bol: bool) Backtrack {
        return .{ .line = line, .not_bol = not_bol, .icase = r.icase, .newline = r.newline, .room = room, .budget = base_budget +| line.len *| byte_budget };
    }

    fn find(r: *const Regex, room: *Room, line: []const u8, not_bol: bool) Regex.FindError!?Match {
        var b: Backtrack = .init(r, room, line, not_bol);
        for (0..line.len + 1) |start| {
            if (!mayStart(&r.first_bytes, r.nullable, line, start)) continue;
            // no way ends past the line's end
            try b.run(r.pattern, start, line.len);
            if (b.end) |end| return .{ .start = start, .end = end };
        }
        return null;
    }

    /// What the groups took on the first way that makes the match `whole`.
    fn groupsOf(r: *const Regex, room: *Room, line: []const u8, whole: Match) Regex.FindError!Groups {
        var b: Backtrack = .init(r, room, line, false);
        try b.run(r.pattern, whole.start, whole.end);
        return b.best;
    }

    /// Try the ways from `start` in order, until one ends at `furthest`.
    fn run(b: *Backtrack, tree: *const RNode, start: usize, furthest: usize) Regex.FindError!void {
        b.end = null;
        b.caps = @splat(null);
        b.room.conts.clearRetainingCapacity();
        b.room.untried.clearRetainingCapacity();
        var way: ?Move = .{ .node = tree, .at = start, .k = null };
        while (way) |move| {
            try b.spend(1);
            const next = if (move.node) |n| try b.step(n, move.at, move.k) else try b.goOn(move.at, move.k);
            if (b.end == furthest) return;
            way = next orelse b.goBack();
        }
    }

    fn spend(b: *Backtrack, work: usize) error{PatternTooComplex}!void {
        if (work > b.budget) return error.PatternTooComplex;
        b.budget -= work;
    }

    /// Match `n` at `at`, then `k`; `null` where the way ends.
    fn step(b: *Backtrack, n: *const RNode, at: usize, k: ?usize) Regex.FindError!?Move {
        switch (n.*) {
            .empty => return .{ .at = at, .k = k },
            .byte, .set, .any => return if (b.takes(n, at)) .{ .at = at + 1, .k = k } else null,
            .bol, .eol, .word_boundary, .not_word_boundary, .word_start, .word_end => return if (b.holds(n, at)) .{ .at = at, .k = k } else null,
            .concat => |items| return try b.sequence(items, at, k),
            .alt => |branches| {
                try b.leave(.{ .branches = .{ .rest = branches[1..], .from = b.place(at, k) } });
                return .{ .node = branches[0], .at = at, .k = k };
            },
            .group => |g| return .{ .node = g.node, .at = at, .k = try b.then(.{ .close = .{ .index = g.index, .start = at } }, k) },
            .backref => |i| {
                // a group that took nothing on this way matches nothing
                const cap = b.caps[i] orelse return null;
                const text = b.line[cap.start..cap.end];
                if (b.line.len - at < text.len) return null;
                try b.spend(text.len);
                const here = b.line[at..][0..text.len];
                const same = if (b.icase) std.ascii.eqlIgnoreCase(here, text) else std.mem.eql(u8, here, text);
                return if (same) .{ .at = at + text.len, .k = k } else null;
            },
            .repeat => |*r| switch (r.node.*) {
                .byte, .set, .any => return try b.repeatByte(r, at, k),
                else => return try b.repeat(r, 0, at, k),
            },
        }
    }

    /// Whether the byte at `at` is one `n`, which matches one byte, takes.
    fn takes(b: *const Backtrack, n: *const RNode, at: usize) bool {
        if (at >= b.line.len) return false;
        const c = b.line[at];
        return switch (n.*) {
            .byte => |want| c == want,
            .set => |s| s[c],
            .any => !b.newline or c != '\n',
            else => false,
        };
    }

    /// Whether `n`, which matches a place and no byte, holds at `at`.
    fn holds(b: *const Backtrack, n: *const RNode, at: usize) bool {
        const line = b.line;
        const pw = at > 0 and Vm.isWord(line[at - 1]);
        const nw = at < line.len and Vm.isWord(line[at]);
        return switch (n.*) {
            .bol => (at == 0 and !b.not_bol) or (b.newline and at > 0 and line[at - 1] == '\n'),
            .eol => at == line.len or (b.newline and line[at] == '\n'),
            .word_boundary => pw != nw,
            .not_word_boundary => pw == nw,
            .word_start => !pw and nw,
            .word_end => pw and !nw,
            else => false,
        };
    }

    /// Match `items`, one at least, one after the other.
    fn sequence(b: *Backtrack, items: []const *const RNode, at: usize, k: ?usize) Allocator.Error!?Move {
        const rest = if (items.len == 1) k else try b.then(.{ .seq = items[1..] }, k);
        return .{ .node = items[0], .at = at, .k = rest };
    }

    /// After `count` passes of `r`: another first, then none.
    fn repeat(b: *Backtrack, r: *const RNode.Repeat, count: usize, at: usize, k: ?usize) Allocator.Error!?Move {
        if (r.max) |max| if (count >= max) return .{ .at = at, .k = k };
        if (count >= r.min) try b.leave(.{ .after = b.place(at, k) });
        return .{ .node = r.node, .at = at, .k = try b.then(.{ .pass = .{ .of = r, .count = count + 1, .start = at } }, k) };
    }

    /// `repeat` for a node of one byte: every pass at once, to be given back
    /// one at a time.
    fn repeatByte(b: *Backtrack, r: *const RNode.Repeat, at: usize, k: ?usize) Regex.FindError!?Move {
        const left = b.line.len - at;
        const most: usize = if (r.max) |max| @min(left, max) else left;
        var passes: usize = 0;
        while (passes < most and b.takes(r.node, at + passes)) passes += 1;
        try b.spend(passes);
        if (passes < r.min) return null;
        if (passes > r.min) try b.leave(.{ .fewer = .{ .least = at + r.min, .from = b.place(at + passes, k) } });
        return .{ .at = at + passes, .k = k };
    }

    /// Go on to what `k` holds, or with nothing left take the way's end.
    fn goOn(b: *Backtrack, at: usize, k: ?usize) Allocator.Error!?Move {
        const index = k orelse {
            if (b.end == null or at > b.end.?) {
                b.end = at;
                b.best = b.caps;
            }
            return null;
        };
        const c = b.room.conts.items[index];
        switch (c.item) {
            .seq => |items| return try b.sequence(items, at, c.next),
            .close => |g| {
                if (g.index < b.caps.len) {
                    try b.leave(.{ .group = .{ .index = g.index, .was = b.caps[g.index] } });
                    b.caps[g.index] = .{ .start = g.start, .end = at };
                }
                return .{ .at = at, .k = c.next };
            },
            .pass => |p| {
                // a pass that took nothing may set its groups, but another
                // after it would take nothing again
                if (at == p.start and p.count >= p.of.min) return .{ .at = at, .k = c.next };
                return try b.repeat(p.of, p.count, at, c.next);
            },
        }
    }

    /// The next way not tried, the last one left first; `null` when every
    /// way was.
    fn goBack(b: *Backtrack) ?Move {
        const untried = &b.room.untried;
        while (untried.items.len != 0) {
            const last = &untried.items[untried.items.len - 1];
            var move: Move = undefined;
            var from: Place = undefined;
            var done = true;
            switch (last.*) {
                .group => |g| {
                    b.caps[g.index] = g.was;
                    untried.items.len -= 1;
                    continue;
                },
                .after => |kept| {
                    from = kept;
                    move = .{ .at = from.at, .k = from.k };
                },
                .fewer => |*f| {
                    f.from.at -= 1;
                    from = f.from;
                    move = .{ .at = from.at, .k = from.k };
                    done = from.at == f.least;
                },
                .branches => |*br| {
                    from = br.from;
                    move = .{ .node = br.rest[0], .at = from.at, .k = from.k };
                    br.rest = br.rest[1..];
                    done = br.rest.len == 0;
                },
            }
            if (done) untried.items.len -= 1;
            // what the ways after this place added is no longer referred to
            b.room.conts.items.len = from.conts;
            return move;
        }
        return null;
    }

    fn place(b: *const Backtrack, at: usize, k: ?usize) Place {
        return .{ .at = at, .k = k, .conts = b.room.conts.items.len };
    }

    fn leave(b: *Backtrack, way: Untried) Allocator.Error!void {
        try b.room.untried.append(b.room.gpa, way);
    }

    fn then(b: *Backtrack, item: Cont.Item, k: ?usize) Allocator.Error!usize {
        try b.room.conts.append(b.room.gpa, .{ .item = item, .next = k });
        return b.room.conts.items.len - 1;
    }
};

/// Scratch space for matching, sized for one program and reused from line
/// to line.
pub const Vm = struct {
    pub const Error = ErrorNamespace.Error;

    boolean: bool = false,
    first_bytes: [4]u64 = @splat(std.math.maxInt(u64)),
    nullable: bool = true,
    newline: bool = true,
    cur: Threads,
    next: Threads,
    stack: []u32,
    /// What a pattern with a back-reference keeps while it is searched for.
    room: Backtrack.Room,

    const Threads = struct {
        pcs: []u32,
        starts: []usize,
        len: usize = 0,
        /// `mark[pc]` is the generation `pc` was last added in.
        mark: []u64,
    };

    const Scratch = struct {
        const capacity = 128;
        cur_pcs: [capacity]u32,
        cur_starts: [capacity]usize,
        cur_marks: [capacity]u64,
        next_pcs: [capacity]u32,
        next_starts: [capacity]usize,
        next_marks: [capacity]u64,
        stack: [capacity * 2 + 2]u32,

        fn vm(s: *Scratch, gpa: Allocator, n: usize) Vm {
            return .{
                .cur = .{ .pcs = s.cur_pcs[0..n], .starts = s.cur_starts[0..n], .mark = s.cur_marks[0..n] },
                .next = .{ .pcs = s.next_pcs[0..n], .starts = s.next_starts[0..n], .mark = s.next_marks[0..n] },
                .stack = s.stack[0 .. n * 2 + 2],
                .room = .{ .gpa = gpa },
            };
        }
    };

    pub fn init(gpa: Allocator, n: usize) Allocator.Error!Vm {
        var vm: Vm = .{ .cur = undefined, .next = undefined, .stack = undefined, .room = .{ .gpa = gpa } };
        vm.cur.pcs = try gpa.alloc(u32, n);
        errdefer gpa.free(vm.cur.pcs);
        vm.cur.starts = try gpa.alloc(usize, n);
        errdefer gpa.free(vm.cur.starts);
        vm.cur.mark = try gpa.alloc(u64, n);
        errdefer gpa.free(vm.cur.mark);
        vm.next.pcs = try gpa.alloc(u32, n);
        errdefer gpa.free(vm.next.pcs);
        vm.next.starts = try gpa.alloc(usize, n);
        errdefer gpa.free(vm.next.starts);
        vm.next.mark = try gpa.alloc(u64, n);
        errdefer gpa.free(vm.next.mark);
        vm.cur.len = 0;
        vm.next.len = 0;
        vm.stack = try gpa.alloc(u32, n * 2 + 2);
        return vm;
    }

    pub fn deinit(vm: *Vm, gpa: Allocator) void {
        inline for (.{ &vm.cur, &vm.next }) |t| {
            gpa.free(t.pcs);
            gpa.free(t.starts);
            gpa.free(t.mark);
        }
        gpa.free(vm.stack);
        vm.room.deinit();
        vm.* = undefined;
    }

    fn isWord(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_';
    }

    /// Add `pc` and everything it reaches without reading, for a thread
    /// that started at `start`, the earliest start winning a state.
    fn add(vm: *Vm, t: *Threads, gen: u64, prog: []const Inst, pc0: u32, start: usize, line: []const u8, at: usize, not_bol: bool) void {
        var sp: usize = 0;
        vm.stack[sp] = pc0;
        sp += 1;
        while (sp > 0) {
            sp -= 1;
            const pc = vm.stack[sp];
            if (t.mark[pc] == gen) continue;
            t.mark[pc] = gen;
            const prev: ?u8 = if (at > 0) line[at - 1] else null;
            const nextc: ?u8 = if (at < line.len) line[at] else null;
            const pw = if (prev) |c| isWord(c) else false;
            const nw = if (nextc) |c| isWord(c) else false;
            switch (prog[pc]) {
                .jmp => |x| {
                    vm.stack[sp] = x;
                    sp += 1;
                },
                .split => |s| {
                    // y pushed first so x is taken first
                    vm.stack[sp] = s.y;
                    vm.stack[sp + 1] = s.x;
                    sp += 2;
                },
                .bol => if ((at == 0 and !not_bol) or (vm.newline and at > 0 and line[at - 1] == '\n')) {
                    vm.stack[sp] = pc + 1;
                    sp += 1;
                },
                .eol => if (at == line.len or (vm.newline and line[at] == '\n')) {
                    vm.stack[sp] = pc + 1;
                    sp += 1;
                },
                .word_boundary => if (pw != nw) {
                    vm.stack[sp] = pc + 1;
                    sp += 1;
                },
                .not_word_boundary => if (pw == nw) {
                    vm.stack[sp] = pc + 1;
                    sp += 1;
                },
                .word_start => if (!pw and nw) {
                    vm.stack[sp] = pc + 1;
                    sp += 1;
                },
                .word_end => if (pw and !nw) {
                    vm.stack[sp] = pc + 1;
                    sp += 1;
                },
                else => {
                    t.pcs[t.len] = pc;
                    t.starts[t.len] = start;
                    t.len += 1;
                },
            }
        }
    }

    fn run(vm: *Vm, prog: []const Inst, line: []const u8, not_bol: bool) ?Match {
        var best: ?Match = null;
        var gen: u64 = 0;
        vm.cur.len = 0;
        @memset(vm.cur.mark, std.math.maxInt(u64));
        @memset(vm.next.mark, std.math.maxInt(u64));
        var at: usize = 0;
        while (true) : (at += 1) {
            // a new thread from here, unless a match already started earlier
            if (best == null and mayStart(&vm.first_bytes, vm.nullable, line, at)) vm.add(&vm.cur, gen, prog, 0, at, line, at, not_bol);
            if (vm.cur.len == 0 and (best != null or at >= line.len)) break;
            gen += 1;
            vm.next.len = 0;
            var i: usize = 0;
            while (i < vm.cur.len) : (i += 1) {
                const pc = vm.cur.pcs[i];
                const start = vm.cur.starts[i];
                if (best) |b| if (start > b.start) continue;
                switch (prog[pc]) {
                    .match => {
                        if (vm.boolean) return .{ .start = start, .end = at };
                        if (best == null or start < best.?.start or (start == best.?.start and at > best.?.end)) best = .{ .start = start, .end = at };
                    },
                    .byte => |c| if (at < line.len and line[at] == c) vm.add(&vm.next, gen, prog, pc + 1, start, line, at + 1, not_bol),
                    .set => |s| if (at < line.len and s[line[at]]) vm.add(&vm.next, gen, prog, pc + 1, start, line, at + 1, not_bol),
                    .any => if (at < line.len and (!vm.newline or line[at] != '\n')) vm.add(&vm.next, gen, prog, pc + 1, start, line, at + 1, not_bol),
                    else => {},
                }
            }
            std.mem.swap(Threads, &vm.cur, &vm.next);
            if (at >= line.len) {
                // the threads that read past the end are gone; what is
                // left can only be a match at the very end
                gen += 1;
                var j: usize = 0;
                while (j < vm.cur.len) : (j += 1) {
                    if (prog[vm.cur.pcs[j]] == .match) {
                        const start = vm.cur.starts[j];
                        if (best == null or start < best.?.start or (start == best.?.start and line.len > best.?.end)) best = .{ .start = start, .end = line.len };
                    }
                }
                break;
            }
        }
        return best;
    }
};

const RNode = union(enum) {
    empty,
    byte: u8,
    set: *const [256]bool,
    any,
    bol,
    eol,
    word_boundary,
    not_word_boundary,
    word_start,
    word_end,
    concat: []const *const RNode,
    alt: []const *const RNode,
    repeat: Repeat,
    /// A group, numbered from one in the order it opens.
    group: struct { node: *const RNode, index: u32 },
    /// `\1` to `\9`: what that group took.
    backref: u32,

    const Repeat = struct { node: *const RNode, min: u32, max: ?u32 };
};

const First = struct {
    bytes: [4]u64 = @splat(0),
    empty: bool = false,

    /// What rules no start out.
    const any: First = .{ .bytes = @splat(std.math.maxInt(u64)), .empty = true };
};

// An impossible first byte cannot start a thread. This is only a pruning
// hint over the same program, never another expression matcher. Nodes below
// `max_nesting` are not looked into.
fn firstOf(n: *const RNode, depth: u32) First {
    if (depth >= max_nesting) return .any;
    switch (n.*) {
        .byte => |c| {
            var f: First = .{};
            f.bytes[c >> 6] |= @as(u64, 1) << @intCast(c & 63);
            return f;
        },
        .set => |set| {
            var f: First = .{};
            for (set, 0..) |allowed, c| if (allowed) {
                f.bytes[c >> 6] |= @as(u64, 1) << @intCast(c & 63);
            };
            return f;
        },
        .any => return .{ .bytes = @splat(std.math.maxInt(u64)) },
        .backref => return .any,
        .group => |g| return firstOf(g.node, depth + 1),
        .repeat => |r| {
            if (r.max == 0) return .{ .empty = true };
            var f = firstOf(r.node, depth + 1);
            if (r.min == 0) f.empty = true;
            return f;
        },
        .concat, .alt => |children| {
            var f: First = .{ .empty = n.* == .concat };
            for (children) |child| {
                const one = firstOf(child, depth + 1);
                for (&f.bytes, one.bytes) |*word, bits| word.* |= bits;
                if (n.* == .concat) {
                    if (!one.empty) {
                        f.empty = false;
                        break;
                    }
                } else f.empty = f.empty or one.empty;
            }
            return f;
        },
        else => return .{ .empty = true },
    }
}

const RParser = struct {
    a: Allocator,
    text: []const u8,
    flags: Flags,
    at: usize = 0,
    /// Groups opened so far, and which of one to nine have closed.
    groups: u32 = 0,
    closed: u16 = 0,
    backrefs: bool = false,
    // Allocate nodes in stable blocks instead of growing the arena for each
    // individual node. Pointers remain valid through compilation and matching.
    nodes: []RNode = &.{},

    fn node(p: *RParser, n: RNode) Allocator.Error!*const RNode {
        if (p.nodes.len == 0) p.nodes = try p.a.alloc(RNode, 16);
        const out = &p.nodes[0];
        p.nodes = p.nodes[1..];
        out.* = n;
        return out;
    }

    /// The number of a group opened inside `depth` others.
    fn openGroup(p: *RParser, depth: u32) error{PatternTooComplex}!u32 {
        if (depth + 1 >= max_nesting) return error.PatternTooComplex;
        p.groups += 1;
        return p.groups;
    }

    fn closeGroup(p: *RParser, inner: *const RNode, index: u32) Allocator.Error!*const RNode {
        if (index <= 9) p.closed |= @as(u16, 1) << @intCast(index); // index is at most nine
        return p.node(.{ .group = .{ .node = inner, .index = index } });
    }

    fn isBasic(p: *const RParser) bool {
        return p.flags.syntax == .basic;
    }

    fn peek(p: *const RParser, off: usize) ?u8 {
        return if (p.at + off < p.text.len) p.text[p.at + off] else null;
    }

    /// At an alternation bar: `|`, or `\|` in a basic expression.
    fn atBar(p: *const RParser) bool {
        if (p.isBasic()) return p.peek(0) == '\\' and p.peek(1) == '|';
        return p.peek(0) == '|';
    }

    fn atClose(p: *const RParser, depth: u32) bool {
        if (depth == 0) return false;
        if (p.isBasic()) return p.peek(0) == '\\' and p.peek(1) == ')';
        return p.peek(0) == ')';
    }

    fn parseAlt(p: *RParser, depth: u32) Regex.CompileError!*const RNode {
        const first = try p.parseConcat(depth);
        if (!p.atBar()) return first;
        var branches: std.ArrayList(*const RNode) = .empty;
        try branches.append(p.a, first);
        while (p.atBar()) {
            p.at += if (p.isBasic()) 2 else 1;
            try branches.append(p.a, try p.parseConcat(depth));
        }
        return p.node(.{ .alt = branches.items });
    }

    fn parseConcat(p: *RParser, depth: u32) Regex.CompileError!*const RNode {
        var items: std.ArrayList(*const RNode) = .empty;
        const branch_start = p.at;
        while (p.at < p.text.len) {
            if (p.atBar() or p.atClose(depth)) break;
            var atom = try p.parseAtom(depth, p.at == branch_start);
            // glibc's `parse_expression` returns after an anchor: what follows
            // starts an expression of its own, so a repetition there is a
            // basic expression's byte and an extended expression's error.
            if (!isAnchor(atom)) {
                while (try p.repetition()) |rep| {
                    // `?` after what may be absent already changes nothing,
                    // and each one kept would double the ways to try.
                    const kept = rep.min == 0 and rep.max == 1 and atom.* == .repeat and atom.repeat.min == 0;
                    if (!kept) atom = try p.node(.{ .repeat = .{ .node = atom, .min = rep.min, .max = rep.max } });
                    // a basic expression takes no `*` or `\{` right after a repetition
                    if (p.isBasic() and (p.peek(0) == '*' or (p.peek(0) == '\\' and p.peek(1) == '{'))) return error.InvalidPattern;
                }
            }
            try items.append(p.a, atom);
        }
        if (items.items.len == 0) return p.node(.empty);
        if (items.items.len == 1) return items.items[0];
        return p.node(.{ .concat = items.items });
    }

    fn isAnchor(n: *const RNode) bool {
        return switch (n.*) {
            .bol, .eol, .word_boundary, .not_word_boundary, .word_start, .word_end => true,
            else => false,
        };
    }

    const Repetition = struct { min: u32, max: ?u32 };

    /// The repetition operator at `p.at`, consumed, or `null` for none.
    fn repetition(p: *RParser) Error!?Repetition {
        if (p.at >= p.text.len) return null;
        const c = p.text[p.at];
        if (c == '*') {
            p.at += 1;
            return .{ .min = 0, .max = null };
        }
        if (!p.isBasic() and (c == '+' or c == '?')) {
            p.at += 1;
            return if (c == '+') .{ .min = 1, .max = null } else .{ .min = 0, .max = 1 };
        }
        if (p.isBasic() and c == '\\' and (p.peek(1) == '+' or p.peek(1) == '?')) {
            p.at += 2;
            return if (p.text[p.at - 1] == '+') .{ .min = 1, .max = null } else .{ .min = 0, .max = 1 };
        }
        if ((!p.isBasic() and c == '{') or (p.isBasic() and c == '\\' and p.peek(1) == '{')) {
            p.at += if (p.isBasic()) 2 else 1;
            return try p.parseInterval();
        }
        return null;
    }

    /// glibc's `RE_DUP_MAX`: the largest count an interval may give.
    const max_count = 0x7fff;

    /// What ended a number in an interval: its closing brace, a comma, or
    /// the end of the pattern.
    const IntervalStop = enum { close, comma, end };

    /// `fetch_number`: the decimal number up to the next comma or closing
    /// brace, `none` for no digits, `invalid` for anything else in the way
    /// or a count past `max_count`.
    fn fetchNumber(p: *RParser) struct { value: union(enum) { none, invalid, count: u32 }, stop: IntervalStop } {
        var value: ?u32 = null;
        var invalid = false;
        while (true) {
            if (p.at >= p.text.len) return .{ .value = .invalid, .stop = .end };
            const c = p.text[p.at];
            if (c == '\\' and p.at + 1 < p.text.len) {
                const e = p.text[p.at + 1];
                p.at += 2;
                if (p.isBasic() and e == '}') return .{ .value = if (invalid) .invalid else if (value) |v| .{ .count = v } else .none, .stop = .close };
                // an escaped comma still ends the number, as glibc compares the byte alone
                if (e == ',') return .{ .value = if (invalid) .invalid else if (value) |v| .{ .count = v } else .none, .stop = .comma };
                invalid = true;
                continue;
            }
            p.at += 1;
            if (!p.isBasic() and c == '}') return .{ .value = if (invalid) .invalid else if (value) |v| .{ .count = v } else .none, .stop = .close };
            if (c == ',') return .{ .value = if (invalid) .invalid else if (value) |v| .{ .count = v } else .none, .stop = .comma };
            if (invalid or !std.ascii.isDigit(c)) {
                invalid = true;
                continue;
            }
            const next = (value orelse 0) * 10 + (c - '0');
            if (next > max_count) invalid = true else value = next;
        }
    }

    /// `parse_dup_op` for an interval, after its opening brace: `{n}`,
    /// `{n,}`, `{,m}`, `{n,m}` and `{,}`; anything else is an error, as
    /// POSIX syntax has no `RE_INVALID_INTERVAL_ORD`.
    fn parseInterval(p: *RParser) Error!Repetition {
        const first = p.fetchNumber();
        const min: u32 = switch (first.value) {
            .count => |n| n,
            // `{,m}` is `{0,m}`; `{}` is no interval
            .none => if (first.stop == .comma) 0 else return error.InvalidPattern,
            .invalid => return error.InvalidPattern,
        };
        switch (first.stop) {
            .close => return .{ .min = min, .max = min },
            .end => return error.InvalidPattern,
            .comma => {},
        }
        const second = p.fetchNumber();
        if (second.stop != .close) return error.InvalidPattern;
        const max: ?u32 = switch (second.value) {
            .count => |n| n,
            .none => null,
            .invalid => return error.InvalidPattern,
        };
        if (max) |m| if (m < min) return error.InvalidPattern;
        return .{ .min = min, .max = max };
    }

    fn literal(p: *RParser, c: u8) Allocator.Error!*const RNode {
        if (p.flags.icase and std.ascii.isAlphabetic(c)) {
            const set = try p.a.create([256]bool);
            set.* = @splat(false);
            set[std.ascii.toLower(c)] = true;
            set[std.ascii.toUpper(c)] = true;
            return p.node(.{ .set = set });
        }
        return p.node(.{ .byte = c });
    }

    fn classOf(p: *RParser, comptime f: fn (u8) bool, negate: bool) Allocator.Error!*const RNode {
        const set = try p.a.create([256]bool);
        for (set, 0..) |*b, i| b.* = f(@intCast(i)) != negate;
        return p.node(.{ .set = set });
    }

    fn wordChar(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_';
    }

    fn spaceChar(c: u8) bool {
        return std.ascii.isWhitespace(c);
    }

    fn parseAtom(p: *RParser, depth: u32, branch_start: bool) Regex.CompileError!*const RNode {
        const c = p.text[p.at];
        const basic = p.isBasic();
        switch (c) {
            '.' => {
                p.at += 1;
                return p.node(.any);
            },
            '[' => return p.node(.{ .set = try p.bracket() }),
            '^' => {
                p.at += 1;
                // a basic expression's `^` anchors only where a branch starts
                if (basic and !branch_start) return p.literal('^');
                return p.node(.bol);
            },
            '$' => {
                p.at += 1;
                if (basic) {
                    const at_end = p.at == p.text.len or
                        (p.peek(0) == '\\' and (p.peek(1) == ')' or p.peek(1) == '|'));
                    if (!at_end) return p.literal('$');
                }
                return p.node(.eol);
            },
            // A repetition operator where an expression starts: a basic
            // expression's `*` is itself, an extended expression's an error.
            '*' => {
                if (basic) {
                    p.at += 1;
                    return p.literal('*');
                }
                return error.InvalidPattern;
            },
            '(' => if (!basic) {
                p.at += 1;
                const index = try p.openGroup(depth);
                const inner = try p.parseAlt(depth + 1);
                if (p.peek(0) != ')') return error.InvalidPattern;
                p.at += 1;
                return p.closeGroup(inner, index);
            } else {
                p.at += 1;
                return p.literal('(');
            },
            ')' => {
                if (!basic) {
                    if (depth == 0) {
                        p.at += 1;
                        return p.literal(')');
                    }
                    return error.InvalidPattern;
                }
                p.at += 1;
                return p.literal(')');
            },
            '+', '?' => if (!basic) {
                return error.InvalidPattern;
            } else {
                p.at += 1;
                return p.literal(c);
            },
            '{' => {
                if (!basic) return error.InvalidPattern;
                p.at += 1;
                return p.literal('{');
            },
            '\\' => {
                if (p.at + 1 >= p.text.len) return error.InvalidPattern;
                const e = p.text[p.at + 1];
                p.at += 2;
                switch (e) {
                    '(' => if (basic) {
                        const index = try p.openGroup(depth);
                        const inner = try p.parseAlt(depth + 1);
                        if (!(p.peek(0) == '\\' and p.peek(1) == ')')) return error.InvalidPattern;
                        p.at += 2;
                        return p.closeGroup(inner, index);
                    },
                    ')' => if (basic) return error.InvalidPattern,
                    '{' => if (basic) return error.InvalidPattern,
                    '1'...'9' => {
                        // only a group already closed may be referred to
                        const index = e - '0';
                        if (p.closed & (@as(u16, 1) << @intCast(index)) == 0) return error.InvalidPattern; // index is one to nine
                        p.backrefs = true;
                        return p.node(.{ .backref = index });
                    },
                    'w' => return p.classOf(wordChar, false),
                    'W' => return p.classOf(wordChar, true),
                    's' => return p.classOf(spaceChar, false),
                    'S' => return p.classOf(spaceChar, true),
                    'b' => return p.node(.word_boundary),
                    'B' => return p.node(.not_word_boundary),
                    '<' => return p.node(.word_start),
                    '>' => return p.node(.word_end),
                    '`' => return p.node(.bol),
                    '\'' => return p.node(.eol),
                    else => {},
                }
                return p.literal(e);
            },
            else => {
                p.at += 1;
                return p.literal(c);
            },
        }
    }

    /// One element of a bracket expression, as glibc's
    /// `parse_bracket_element` reads it.
    const BracketElement = union(enum) {
        byte: u8,
        /// `[.x.]`, a collating symbol: one byte, or a name no locale here has.
        collating: []const u8,
        /// `[=x=]`, an equivalence class.
        equivalence: []const u8,
        /// `[:name:]`, a character class.
        class: []const u8,

        /// The byte a range may start or end at, or why none.
        fn rangeByte(e: BracketElement) Error!u8 {
            return switch (e) {
                .byte => |b| b,
                .collating => |name| if (name.len == 1) name[0] else error.InvalidPattern,
                .equivalence, .class => error.InvalidPattern,
            };
        }
    };

    /// glibc's `BRACKET_NAME_BUF_SIZE`: a class, symbol or equivalence name
    /// this long or longer is an unmatched bracket.
    const max_bracket_name = 32;

    /// `peek_token_bracket` and `parse_bracket_element`: the element at
    /// `p.at`, which must be inside the bracket. A `-` that does not end
    /// the bracket is a range indicator, and only where `accept_hyphen`
    /// (the first element, or a range's end) may it be a byte.
    fn bracketElement(p: *RParser, accept_hyphen: bool) Error!BracketElement {
        const c = p.text[p.at];
        if (c == '[' and p.at + 1 < p.text.len) {
            const kind = p.text[p.at + 1];
            if (kind == '.' or kind == '=' or kind == ':') {
                // `parse_bracket_symbol`: the name runs to `kind` followed by `]`
                p.at += 2;
                const name_start = p.at;
                while (true) {
                    if (p.at >= p.text.len) return error.InvalidPattern;
                    if (p.at - name_start >= max_bracket_name) return error.InvalidPattern;
                    const ch = p.text[p.at];
                    p.at += 1;
                    if (p.at >= p.text.len) return error.InvalidPattern;
                    if (ch == kind and p.text[p.at] == ']') break;
                }
                const name = p.text[name_start .. p.at - 1];
                p.at += 1;
                return switch (kind) {
                    '.' => .{ .collating = name },
                    '=' => .{ .equivalence = name },
                    else => .{ .class = name },
                };
            }
        }
        p.at += 1;
        if (c == '-' and !accept_hyphen) {
            // a `-` anywhere but before the closing bracket is no element
            if (p.at >= p.text.len or p.text[p.at] != ']') return error.InvalidPattern;
        }
        return .{ .byte = c };
    }

    /// `parse_bracket_exp` without a locale: bytes, ranges by byte value,
    /// the POSIX classes, and symbols and equivalence classes of one byte.
    fn bracket(p: *RParser) Error!*const [256]bool {
        const set = try p.a.create([256]bool);
        set.* = @splat(false);
        p.at += 1;
        var negate = false;
        if (p.at < p.text.len and p.text[p.at] == '^') {
            negate = true;
            p.at += 1;
        }
        if (p.at >= p.text.len) return error.InvalidPattern;
        var first = true;
        while (true) {
            if (p.at >= p.text.len) return error.InvalidPattern;
            // the first `]` is a byte of the bracket
            if (p.text[p.at] == ']' and !first) {
                p.at += 1;
                break;
            }
            const start = try p.bracketElement(first);
            first = false;
            if (p.at >= p.text.len) return error.InvalidPattern;
            const ranged = switch (start) {
                .class, .equivalence => false,
                // a `-` before the closing bracket is a byte of its own
                else => p.text[p.at] == '-' and p.at + 1 < p.text.len and p.text[p.at + 1] != ']',
            };
            if (ranged) {
                p.at += 1;
                const end = try p.bracketElement(true);
                const lo = try start.rangeByte();
                const hi = try end.rangeByte();
                if (hi < lo) return error.InvalidPattern;
                for (lo..@as(usize, hi) + 1) |b| set[b] = true;
                continue;
            }
            switch (start) {
                .byte => |b| set[b] = true,
                // without a locale's collation, a name of one byte is that byte
                .collating, .equivalence => |name| {
                    if (name.len != 1) return error.InvalidPattern;
                    set[name[0]] = true;
                },
                .class => |name| for (0..256) |b| {
                    if (inClass(name, @intCast(b)) orelse return error.InvalidPattern) set[b] = true;
                },
            }
        }
        if (p.flags.icase) {
            for (0..256) |b| {
                if (set[b] and std.ascii.isAlphabetic(@intCast(b))) {
                    set[std.ascii.toLower(@intCast(b))] = true;
                    set[std.ascii.toUpper(@intCast(b))] = true;
                }
            }
        }
        if (negate) {
            for (set) |*b| b.* = !b.*;
            // with REG_NEWLINE a negated bracket never takes a newline
            if (p.flags.newline) set['\n'] = false;
        }
        return set;
    }
};

const Compiler = struct {
    a: Allocator,
    icase: bool,
    prog: std.ArrayList(Inst) = .empty,
    depth: u32 = 0,
    visits: u32 = 0,

    fn push(c: *Compiler, i: Inst) Error!void {
        if (c.prog.items.len >= max_program) return error.PatternTooComplex;
        try c.prog.append(c.a, i);
    }

    fn pc(c: *const Compiler) u32 {
        return @intCast(c.prog.items.len);
    }

    fn emit(c: *Compiler, n: *const RNode) Error!void {
        if (c.depth >= max_nesting or c.visits >= max_visits) return error.PatternTooComplex;
        c.visits += 1;
        c.depth += 1;
        defer c.depth -= 1;
        switch (n.*) {
            .empty => {},
            .byte => |b| try c.push(.{ .byte = b }),
            .set => |s| try c.push(.{ .set = s }),
            .any => try c.push(.any),
            .bol => try c.push(.bol),
            .eol => try c.push(.eol),
            .word_boundary => try c.push(.word_boundary),
            .not_word_boundary => try c.push(.not_word_boundary),
            .word_start => try c.push(.word_start),
            .word_end => try c.push(.word_end),
            .concat => |items| for (items) |item| try c.emit(item),
            .group => |g| try c.emit(g.node),
            // a pattern with one is matched by `Backtrack`, never compiled
            .backref => unreachable,
            .alt => |branches| {
                // split L1, next; L1: branch; jmp end; ...
                var jumps: u32 = std.math.maxInt(u32);
                for (branches, 0..) |branch, i| {
                    if (i + 1 < branches.len) {
                        const split_at = c.pc();
                        try c.push(.{ .split = .{ .x = split_at + 1, .y = 0 } });
                        try c.emit(branch);
                        const jump = c.pc();
                        try c.push(.{ .jmp = jumps });
                        jumps = jump;
                        c.prog.items[split_at].split.y = c.pc();
                    } else try c.emit(branch);
                }
                const end = c.pc();
                // The unfinished instructions themselves hold the patch list.
                // No second allocation is needed for branch destinations.
                while (jumps != std.math.maxInt(u32)) {
                    const next = c.prog.items[jumps].jmp;
                    c.prog.items[jumps] = .{ .jmp = end };
                    jumps = next;
                }
            },
            .repeat => |r| {
                // A required unbounded repetition loops back to its last
                // required body instead of compiling that body twice.
                if (r.max == null and r.min > 0) {
                    var i: u32 = 1;
                    while (i < r.min) : (i += 1) try c.emit(r.node);
                    const loop = c.pc();
                    try c.emit(r.node);
                    try c.push(.{ .split = .{ .x = loop, .y = c.pc() + 1 } });
                    return;
                }
                var i: u32 = 0;
                while (i < r.min) : (i += 1) try c.emit(r.node);
                if (r.max) |mx| {
                    var holes: u32 = std.math.maxInt(u32);
                    var k = r.min;
                    while (k < mx) : (k += 1) {
                        const hole = c.pc();
                        try c.push(.{ .split = .{ .x = hole + 1, .y = holes } });
                        holes = hole;
                        try c.emit(r.node);
                    }
                    const end = c.pc();
                    while (holes != std.math.maxInt(u32)) {
                        const next = c.prog.items[holes].split.y;
                        c.prog.items[holes].split.y = end;
                        holes = next;
                    }
                } else {
                    const loop = c.pc();
                    try c.push(.{ .split = .{ .x = loop + 1, .y = 0 } });
                    try c.emit(r.node);
                    try c.push(.{ .jmp = loop });
                    c.prog.items[loop].split.y = c.pc();
                }
            },
        }
    }
};

test "a regex finds the leftmost, longest match, in basic and extended syntax" {
    const Case = struct { pattern: []const u8, syntax: Syntax = .extended, icase: bool = false, text: []const u8, want: ?Match };
    for ([_]Case{
        .{ .pattern = "b+", .text = "abbbc", .want = .{ .start = 1, .end = 4 } },
        .{ .pattern = "a|ab|abc", .text = "xabcd", .want = .{ .start = 1, .end = 4 } },
        .{ .pattern = "x*", .text = "abc", .want = .{ .start = 0, .end = 0 } },
        .{ .pattern = "c$", .text = "abc", .want = .{ .start = 2, .end = 3 } },
        .{ .pattern = "\\(ab\\)*c", .syntax = .basic, .text = "zababc", .want = .{ .start = 1, .end = 6 } },
        .{ .pattern = "a+b", .syntax = .basic, .text = "aa+b", .want = .{ .start = 1, .end = 4 } },
        .{ .pattern = "a\\+b", .syntax = .basic, .text = "aaab", .want = .{ .start = 0, .end = 4 } },
        .{ .pattern = "a\\|b", .syntax = .basic, .text = "xb", .want = .{ .start = 1, .end = 2 } },
        .{ .pattern = "*a", .syntax = .basic, .text = "x*a", .want = .{ .start = 1, .end = 3 } },
        .{ .pattern = "a^b", .syntax = .basic, .text = "a^b", .want = .{ .start = 0, .end = 3 } },
        .{ .pattern = "HELLO", .icase = true, .text = "say hello", .want = .{ .start = 4, .end = 9 } },
        .{ .pattern = "\\<is\\>", .text = "this is", .want = .{ .start = 5, .end = 7 } },
        .{ .pattern = "[^a]", .text = "aab", .want = .{ .start = 2, .end = 3 } },
        .{ .pattern = "a{2}", .text = "aaa", .want = .{ .start = 0, .end = 2 } },
        .{ .pattern = "q", .text = "abc", .want = null },
    }) |case| {
        var r = try Regex.compile(testing.allocator, case.pattern, .{ .syntax = case.syntax, .icase = case.icase });
        defer r.deinit();
        const got = try r.find(testing.allocator, case.text, false);
        expect.equal(case.want, got) catch |err| {
            std.debug.print("{s} on {s}\n", .{ case.pattern, case.text });
            return err;
        };
    }
}

test "a back-reference takes the way glibc takes: the furthest end any assignment of the groups reaches" {
    // each answer is glibc's regexec, the matcher git uses on Linux and
    // builds in for Windows
    const Case = struct { pattern: []const u8, syntax: Syntax = .basic, icase: bool = false, text: []const u8, want: ?Match };
    for ([_]Case{
        .{ .pattern = "\\(ab\\)\\1", .text = "xabab", .want = .{ .start = 1, .end = 5 } },
        .{ .pattern = "(z)\\1", .syntax = .extended, .text = "xyzzy", .want = .{ .start = 2, .end = 4 } },
        .{ .pattern = "\\(ab\\)\\1", .icase = true, .text = "AbAB", .want = .{ .start = 0, .end = 4 } },
        .{ .pattern = "(a|ab)(c|bcd)?\\1", .syntax = .extended, .text = "abcda", .want = .{ .start = 0, .end = 5 } },
        .{ .pattern = "(a|ab)(c|bcd)?\\1", .syntax = .extended, .text = "abab", .want = .{ .start = 0, .end = 4 } },
        .{ .pattern = "\\(a\\)*\\1", .text = "a", .want = null },
        .{ .pattern = "\\(a\\)*\\1", .text = "aa", .want = .{ .start = 0, .end = 2 } },
        .{ .pattern = "\\(a\\)\\|\\1b", .text = "b", .want = null },
        .{ .pattern = "x\\(a*\\)*y\\1", .text = "xaay", .want = .{ .start = 0, .end = 4 } },
        .{ .pattern = "x\\(a*\\)*y\\1", .text = "xy", .want = .{ .start = 0, .end = 2 } },
    }) |case| {
        var r = try Regex.compile(testing.allocator, case.pattern, .{ .syntax = case.syntax, .icase = case.icase });
        defer r.deinit();
        const got = try r.find(testing.allocator, case.text, false);
        expect.equal(case.want, got) catch |err| {
            std.debug.print("{s} on {s}\n", .{ case.pattern, case.text });
            return err;
        };
    }
    try expect.failure(error.InvalidPattern, Regex.compile(testing.allocator, "\\1(a)", .{}));
    try expect.failure(error.InvalidPattern, Regex.compile(testing.allocator, "\\(a\\1\\)", .{ .syntax = .basic }));
}

test "fuzz: any regex compiles or is refused, and any match is within the line" {
    for (regex_examples) |bytes| try checkRegex(bytes);
    try shakedown_mod.check(testing.allocator, {}, struct {
        fn one(_: void, case: *shakedown_mod.Case) anyerror!void {
            var buf: [64]u8 = undefined;
            const all = buf[0..shakedown_mod.gen.intRange(case.source, usize, 0, buf.len)];
            case.source.bytes(all);
            try checkRegex(all);
        }
    }.one, .{});
}

/// Inputs the property starts from: the expression is the first half of
/// each, the line the rest.
const regex_examples = [_][]const u8{ "\\(a\\|b\\)*c", "[[:alpha:]]{2,}x9" };

/// The first half of `all` compiles or is refused in both syntaxes, and a
/// match in the rest lies within it.
fn checkRegex(all: []const u8) anyerror!void {
    const cut = all.len / 2;
    for ([_]Syntax{ .basic, .extended }) |syntax| {
        var r = Regex.compile(testing.allocator, all[0..cut], .{ .syntax = syntax }) catch |err| switch (err) {
            error.InvalidPattern, error.PatternTooComplex => continue,
            else => return err,
        };
        defer r.deinit();
        const found = r.find(testing.allocator, all[cut..], false) catch |err| switch (err) {
            error.PatternTooComplex => continue,
            else => return err,
        };
        if (found) |m| {
            try testing.expect(m.start <= m.end and m.end <= all.len - cut);
        }
    }
}

test "boolean ERE uses git extensions and captures" {
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "\\w+", "word", true },
        .{ "\\bcat\\b", "a cat!", true },
        .{ "(ab)\\1", "abab", true },
        .{ "(ab)\\1", "ab1", false },
        .{ "a{256}", &(@as([256]u8, @splat('a'))), true },
    }) |case| {
        var p = try Pattern.compile(testing.allocator, case[0]);
        defer p.deinit();
        try expect.equal(case[2], try p.search(testing.allocator, case[1]));
    }
}

test "regex allocation failures release compile and search state" {
    var no_resize = shakedown_mod.alloc.NoResize.init(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(no_resize.allocator(), struct {
        fn exercise(gpa: Allocator) !void {
            var p = try Pattern.compile(gpa, "(ab|a)+c");
            defer p.deinit();
            try std.testing.expect(try p.search(gpa, "ababac"));
            var backref = try Pattern.compile(gpa, "(ab)\\1");
            defer backref.deinit();
            try std.testing.expect(try backref.search(gpa, "abab"));
            var large = try Pattern.compile(gpa, "a{140}");
            defer large.deinit();
            try std.testing.expect(try large.search(gpa, &(@as([140]u8, @splat('a')))));
            var groups: [Regex.max_groups]?Match = undefined;
            try std.testing.expect((try p.regex.findGroups(gpa, "ababac", &groups)) != null);
        }
    }.exercise, .{});
}

test "regex adapters share newline policy and bounded backreferences" {
    const gpa = std.testing.allocator;
    var whole = try Pattern.compile(gpa, "one.two");
    defer whole.deinit();
    try std.testing.expect(try whole.search(gpa, "one\ntwo"));
    var lines = try Regex.compile(gpa, "one.two", .{});
    defer lines.deinit();
    try expect.equal(@as(?Match, null), try lines.find(gpa, "one\ntwo", false));
    var anchors = try Regex.compile(gpa, "^two$", .{});
    defer anchors.deinit();
    try std.testing.expect((try anchors.find(gpa, "one\ntwo", true)) != null);
    var backref = try Pattern.compile(gpa, "(a*)*\\1b");
    defer backref.deinit();
    const text: [1024]u8 = @splat('a');
    try expect.failure(error.PatternTooComplex, backref.search(gpa, &text));
}

test "ERE adapters refuse repetition operators with no operand" {
    for ([_][]const u8{ "*a", "+a", "?a", "a|*b", "(*a)" }) |pattern| {
        if (Pattern.compile(testing.allocator, pattern)) |compiled| {
            var p = compiled;
            defer p.deinit();
            try testing.expect(false);
        } else |err| try expect.equal(error.InvalidPattern, err);
        if (Regex.compile(testing.allocator, pattern, .{})) |compiled| {
            var r = compiled;
            defer r.deinit();
            try testing.expect(false);
        } else |err| try expect.equal(error.InvalidPattern, err);
    }
    var literal = try Regex.compile(testing.allocator, "*a", .{ .syntax = .basic });
    defer literal.deinit();
    try testing.expect((try literal.find(testing.allocator, "x*a", false)) != null);
}

test "ERE adapters reject reversed and oversized intervals" {
    for ([_][]const u8{ "a{3,2}", "a{32768}", "a{1,32768}", "a{4294967296}", "a{1,4294967296}" }) |pattern| {
        if (Pattern.compile(testing.allocator, pattern)) |compiled| {
            var p = compiled;
            defer p.deinit();
            try testing.expect(false);
        } else |err| try expect.equal(error.InvalidPattern, err);
        if (Regex.compile(testing.allocator, pattern, .{})) |compiled| {
            var r = compiled;
            defer r.deinit();
            try testing.expect(false);
        } else |err| try expect.equal(error.InvalidPattern, err);
    }
}

test "patterns compile or are refused as git's compat/regex reads them" {
    const Case = struct { []const u8, Syntax, bool };
    for ([_]Case{
        // a brace after an operand opens an interval, which must be whole
        .{ "a{word}", .extended, false },       .{ "a{2", .extended, false },           .{ "a{1,2,3}", .extended, false },
        .{ "a{}", .extended, false },           .{ "a{0x10}", .extended, false },       .{ "a{1_0}", .extended, false },
        .{ "a{", .extended, false },            .{ "a{,}", .extended, true },           .{ "a{,2}", .extended, true },
        .{ "a{32767}", .extended, true },       .{ "a{1\\,2}", .extended, true },       .{ "x{1}{2}", .extended, true },
        // a repetition where an expression starts, after an anchor too
        .{ "{1}a", .extended, false },          .{ "{x", .extended, false },            .{ "^*", .extended, false },
        .{ "$+", .extended, false },            .{ "\\b?", .extended, false },          .{ "a|{1}", .extended, false },
        .{ "^*", .basic, true },                .{ "\\>*", .basic, true },              .{ "\\{1\\}", .basic, false },
        // a basic expression takes no second `*` or interval after a repetition
        .{ "a**", .basic, false },              .{ "a*\\{2\\}", .basic, false },        .{ "a**", .extended, true },
        .{ "a\\{1", .basic, false },            .{ "a{word}", .basic, true },           .{ "a\\{1\\}\\+", .basic, true },
        // brackets: no range from or to a class, no `-` after a range but last
        .{ "[[:alpha:]-z]", .extended, false }, .{ "[a-[:alpha:]]", .extended, false }, .{ "[a-z-9]", .extended, false },
        .{ "[a-z-]", .extended, true },         .{ "[--z]", .extended, true },          .{ "[%--]", .extended, true },
        .{ "[[.a.]-z]", .extended, true },      .{ "[a-[.z.]]", .extended, true },      .{ "[[.ab.]]", .extended, false },
        .{ "[[.space.]]", .extended, false },   .{ "[[=a=]-z]", .extended, false },     .{ "[[:foo:]]", .extended, false },
        // what stays as git has it
        .{ "a)", .extended, true },             .{ ")", .extended, true },              .{ "()", .extended, true },
        .{ "\\1", .extended, false },           .{ "(a)\\1", .extended, true },         .{ "a||b", .extended, true },
    }) |case| {
        if (Regex.compile(testing.allocator, case[0], .{ .syntax = case[1] })) |compiled| {
            var r = compiled;
            r.deinit();
            if (!case[2]) std.debug.print("{s} ({t}) compiled\n", .{ case[0], case[1] });
            try testing.expect(case[2]);
        } else |err| {
            if (case[2]) std.debug.print("{s} ({t}) refused\n", .{ case[0], case[1] });
            try expect.equal(error.InvalidPattern, err);
            try testing.expect(!case[2]);
        }
    }
}

test "findGroups reports what each group took, null for one that took no part, as regexec does" {
    var r = try Regex.compile(testing.allocator, "^refs/virtual/([0-9]+)/(heads|tags)/(x)?", .{ .newline = false });
    defer r.deinit();
    var groups: [Regex.max_groups]?Match = undefined;
    const line = "refs/virtual/12/heads/main";
    const whole = (try r.findGroups(testing.allocator, line, &groups)).?;
    try testing.expectEqualStrings("refs/virtual/12/heads/", line[whole.start..whole.end]);
    try testing.expectEqualStrings("12", line[groups[1].?.start..groups[1].?.end]);
    try testing.expectEqualStrings("heads", line[groups[2].?.start..groups[2].?.end]);
    try expect.equal(@as(?Match, null), groups[3]);
    try expect.equal(@as(?Match, null), try r.findGroups(testing.allocator, "refs/heads/main", &groups));
}

test "a pattern that nests past the limit, or repeats nothing without end, is refused" {
    const gpa = testing.allocator;
    const open: [65_000]u8 = @splat('(');
    try expect.failure(error.PatternTooComplex, Regex.compile(gpa, &open, .{}));
    var basic: [65_000]u8 = undefined;
    for (&basic, 0..) |*c, i| c.* = if (i % 2 == 0) '\\' else '(';
    try expect.failure(error.PatternTooComplex, Regex.compile(gpa, &basic, .{ .syntax = .basic }));
    try expect.failure(error.PatternTooComplex, Regex.compile(gpa, "(){32767}{32767}{32767}", .{}));
    // as deep as a program may nest is read, and what is stacked on a
    // back-reference's group is
    const nested = @as([255]u8, @splat('(')) ++ "a".* ++ @as([255]u8, @splat(')'));
    var deep = try Regex.compile(gpa, &nested, .{});
    defer deep.deinit();
    try expect.equal(@as(?Match, .{ .start = 1, .end = 2 }), try deep.find(gpa, "xa", false));
    const optional = "(a)".* ++ @as([2000]u8, @splat('?')) ++ "\\1".*;
    var stacked = try Regex.compile(gpa, &optional, .{});
    defer stacked.deinit();
    try expect.equal(@as(?Match, .{ .start = 1, .end = 3 }), try stacked.find(gpa, "xaa", false));
}

test "groups and back-references are matched on a line of any length" {
    const gpa = testing.allocator;
    const long: [200_000]u8 = @splat('x');
    var groups: [Regex.max_groups]?Match = undefined;

    var line = try Regex.compile(gpa, "^((::[[:space:]]*)?[A-Za-z_].*)$", .{});
    defer line.deinit();
    const all: ?Match = .{ .start = 0, .end = long.len };
    try expect.equal(all, try line.findGroups(gpa, &long, &groups));
    try expect.equal(all, groups[1]);
    try expect.equal(@as(?Match, null), groups[2]);

    // a repeated group, which keeps its last pass
    var pairs = try Regex.compile(gpa, "^(xx|y)*$", .{});
    defer pairs.deinit();
    try expect.equal(all, try pairs.findGroups(gpa, &long, &groups));
    try expect.equal(@as(?Match, .{ .start = long.len - 2, .end = long.len }), groups[1]);

    var again = try Regex.compile(gpa, "\\(foo\\).*\\1", .{ .syntax = .basic });
    defer again.deinit();
    try expect.equal(@as(?Match, null), try again.find(gpa, &long, false));
    const between = "ab foo".* ++ @as([2000]u8, @splat('x')) ++ "foo c".*;
    try expect.equal(@as(?Match, .{ .start = 3, .end = between.len - 2 }), try again.find(gpa, &between, false));
    // one machine for line after line
    var vm: Vm = try .init(gpa, again.program.len);
    defer vm.deinit(gpa);
    try expect.equal(@as(?Match, .{ .start = 3, .end = between.len - 2 }), try again.findWith(&vm, &between, false));
    try expect.equal(@as(?Match, null), try again.findWith(&vm, &long, false));
    try expect.equal(@as(?Match, .{ .start = 0, .end = 6 }), try again.findWith(&vm, "foofoo", false));
}
