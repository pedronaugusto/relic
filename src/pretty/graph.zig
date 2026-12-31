//! `git log --graph`: the lines that join commits, drawn at the left of a log.
//!
//! It is git 2.56's `graph.c`, to the byte. A column stands for a commit still
//! to come, the parent of one already drawn. A commit is drawn over several
//! lines: some to make room for it, its own, and some that lead its parents to
//! their columns; `mapping` says of each character which column the line under
//! it is on the way to. The text of an entry is written beside those lines, and
//! what is left of either goes on alone.
//!
//! The commits are given beforehand, in topological order, because how one is
//! drawn depends on which of its parents come at all and on the two commits
//! after it.

const ErrorNamespace = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const expect = @import("shakedown").expect;

const hash = @import("../hash/hash.zig");
const color = @import("../config/color.zig");
const config_mod = @import("../config/config.zig");

const Oid = hash.Oid;
const Color = color.Color;

/// Errors from a graph: its memory, the writer it is drawn to and the
/// configuration it is drawn by.
pub const Error = Allocator.Error || Io.Writer.Error || config_mod.ValueError;

/// What a commit is drawn as.
pub const Mark = enum {
    commit,
    /// `--left-right`: reached from the left of `<a>...<b>`, or the right.
    left,
    right,
    /// `--cherry-mark`: the other side has the same patch.
    same,
    /// `--boundary`: left out of the log, and there because a child is not.
    boundary,

    fn char(m: Mark) u8 {
        return switch (m) {
            .commit => '*',
            .left => '<',
            .right => '>',
            .same => '=',
            .boundary => 'o',
        };
    }
};

/// A commit to draw.
pub const Commit = struct {
    oid: Oid,
    /// Its parents. One that is not to be drawn itself ends the line there, so
    /// for a log of some paths these are the parents that
    /// `rev_walk.Walk.rewrite_parents` gives.
    parents: []const Oid,
    mark: Mark = .commit,
};

/// How a graph is drawn.
pub const Options = struct {
    /// The colours the columns take in turn; none draws without colour.
    /// `configuredColors` has git's.
    colors: []const Color = &.{},
    /// `--graph-indent`, `log.graphIndent`: a commit without parents is set in
    /// where one of another line of history would come right under it.
    indent: bool = true,
    /// `--graph-lane-limit`: the most columns drawn, `~` standing for the rest.
    lane_limit: ?u32 = null,
    /// `--first-parent`.
    first_parent: bool = false,
    /// `-n`: how many of the commits are drawn. The lines to the others are, as
    /// far as the last one drawn.
    count: usize = std.math.maxInt(usize),
};

/// git's `column_colors_ansi`, which it uses where `log.graphColors` is not
/// set.
pub const default_colors = [_]Color{
    color.red,      color.green,      color.yellow,      color.blue,      color.magenta,      color.cyan,
    color.bold_red, color.bold_green, color.bold_yellow, color.bold_blue, color.bold_magenta, color.bold_cyan,
};

/// `log.graphColors`, separated by commas; `default_colors` where it is not
/// set. As in git a colour that does not parse is passed over. The list is
/// `arena`'s.
pub fn configuredColors(arena: Allocator, config: *const config_mod.Config) Allocator.Error![]const Color {
    const text = config.get("log.graphcolors") orelse return arena.dupe(Color, &default_colors);
    var out: std.ArrayList(Color) = .empty;
    var words = std.mem.splitScalar(u8, text, ',');
    while (words.next()) |word| {
        // What follows a last comma is nothing, not the empty colour.
        if (word.len == 0 and words.peek() == null) break;
        if (colorNamed(word)) |named| try out.append(arena, named);
    }
    return out.items;
}

fn colorNamed(word: []const u8) ?Color {
    return color.parse(word) catch null;
}

/// `log.graphIndent`.
pub fn configuredIndent(config: *const config_mod.Config) config_mod.ValueError!bool {
    return config.getBool("log.graphindent", true);
}

/// The line that comes next: git's `enum graph_state`.
const State = enum { padding, skip, pre_commit, pre_root, commit, post_merge, collapsing };

const Column = struct {
    commit: Oid,
    /// The place in `Options.colors`, `null` without any.
    color: ?usize,
    /// It is a parent of a merge other than the first, so a line leads to it
    /// already.
    merge_parent: bool = false,
};

/// The column the commit before was in, which only tells the lines right of
/// it from the others.
const PreviousColumn = enum(usize) {
    first = 0,
    _,

    fn at(index: usize) PreviousColumn {
        return @fromBackingInt(index);
    }

    fn isLeftOf(previous: PreviousColumn, index: usize) bool {
        return @backingInt(previous) < index;
    }
};

/// What an entry ends with.
pub const Ending = enum {
    /// A newline between it and the next, as the `medium` format has.
    separated,
    /// A newline of its own, as `oneline` and `tformat:` have.
    terminated,
};

/// A graph being drawn. For each commit in turn: `next`, `entry` with its text,
/// and `below` with its diff.
pub const Graph = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    /// Borrowed.
    commits: []const Commit,
    options: Options,
    /// Where each commit is in `commits`.
    places: Oid.Map(usize),
    /// How many of `commits` have been taken.
    taken: usize = 0,

    state: State = .padding,
    prev_state: State = .padding,
    /// The columns before the commit, and those after it.
    columns: std.ArrayList(Column) = .empty,
    new_columns: std.ArrayList(Column) = .empty,
    /// Twice as many as there may be columns, of which `mapping_len` are in
    /// use. What is past them stays: git reads one there.
    mapping: []?usize = &.{},
    old_mapping: []?usize = &.{},
    mapping_len: usize = 0,
    /// The parents of the commit that are drawn.
    parents: std.ArrayList(Oid) = .empty,
    line_width: usize = 0,
    expansion_row: usize = 0,
    commit_index: usize = 0,
    prev_commit: PreviousColumn = .first,
    /// 0 where a merge's first parent has a column on its left, 1 where it has
    /// not, -1 until that is known.
    merge_layout: isize = 0,
    edges_added: isize = 0,
    prev_edges_added: isize = 0,
    /// The colour taken last.
    color_at: usize,
    /// Whether the commit had a column before it was taken.
    in_columns: bool = false,
    root: bool = false,
    root_depth: usize = 0,
    root_cascade: bool = false,
    /// Whether the commit's own line has been written, and set in.
    set_in: bool = false,

    /// Whether an entry has been written, and if the last one's text had no
    /// newline at its end.
    shown_one: bool = false,
    missing_newline: bool = false,

    /// `commits` in the order they are drawn, no parent before its child, as
    /// `rev_walk.Walk` gives them in either topological order; borrowed until
    /// `deinit`.
    pub fn init(gpa: Allocator, commits: []const Commit, options: Options) Allocator.Error!Graph {
        var places: Oid.Map(usize) = .empty;
        errdefer places.deinit(gpa);
        for (commits, 0..) |c, i| try places.put(gpa, c.oid, i);
        return .{ .gpa = gpa, .commits = commits, .options = options, .places = places, .color_at = options.colors.len -| 1 };
    }

    pub fn deinit(g: *Graph) void {
        g.places.deinit(g.gpa);
        g.columns.deinit(g.gpa);
        g.new_columns.deinit(g.gpa);
        g.parents.deinit(g.gpa);
        g.gpa.free(g.mapping);
        g.gpa.free(g.old_mapping);
        g.* = undefined;
    }

    /// Take the next commit, or return `null` after the last: git's
    /// `graph_update`. Where the one before was not written to its end, `...`
    /// stands for the lines left out.
    pub fn next(g: *Graph) Allocator.Error!?Commit {
        const end = @min(g.commits.len, g.options.count);
        if (g.taken >= end) return null;
        const commit = g.commits[g.taken];
        g.taken += 1;
        g.parents.clearRetainingCapacity();
        for (commit.parents, 0..) |parent, i| {
            if (i != 0 and g.options.first_parent) break;
            if (g.isDrawn(parent)) try g.parents.append(g.gpa, parent);
        }
        g.prev_commit = .at(g.commit_index);
        try g.updateColumns(commit.oid);

        const ahead = g.commits[g.taken..@min(end, g.taken + 2)];
        const next_has_column = ahead.len != 0 and g.newColumn(ahead[0].oid) != null;
        const next_is_root = ahead.len == 2 and g.mayBeRoot(ahead[0]);
        const joined = g.in_columns and g.columns.items[g.commit_index].merge_parent;
        g.root = g.mayBeRoot(commit) and !joined and ahead.len != 0 and (!next_has_column or g.root_depth > 0);
        if (g.root) {
            if (g.root_depth == 0 and next_is_root) g.root_cascade = true;
            if (!next_is_root and g.root_depth != 0 and g.root_depth % 4 == 0) g.root_cascade = false;
            g.root_depth += 1;
        } else {
            g.root_depth = 0;
            g.root_cascade = false;
        }
        g.set_in = false;
        g.expansion_row = 0;
        // No line of this state has been written, so it is not the one before.
        g.state = if (g.state != .padding)
            .skip
        else if (g.in_columns and g.root and !g.root_cascade and g.options.indent)
            .pre_root
        else if (g.needsPreCommit()) .pre_commit else .commit;
        return commit;
    }

    /// How many columns of text the commit's lines take on the left, spaces at
    /// their end included. A diffstat is that much narrower.
    pub fn width(g: *const Graph) usize {
        return g.line_width + if (g.set_in) 0 else g.indent();
    }

    /// Write the commit's entry beside its lines, `text` as `pretty.log` or
    /// `pretty.formatCommit` writes it with no newline before it or after.
    /// Written again for one commit, as `-m` writes a merge, it has a line of
    /// padding in the place of the commit's own.
    pub fn entry(g: *Graph, w: *Io.Writer, text: []const u8, ending: Ending) Io.Writer.Error!void {
        if (g.shown_one and ending == .separated) {
            if (!g.missing_newline) try g.padding(w);
            try w.writeByte('\n');
        }
        g.shown_one = true;
        g.missing_newline = !std.mem.endsWith(u8, text, "\n");
        try g.commitLine(w);
        try g.message(w, text);
        if (ending == .terminated) {
            if (!g.missing_newline) try g.padding(w);
            try w.writeByte('\n');
        }
    }

    /// Write `text`, a diff or what else stands under an entry, each of its
    /// lines beside the graph. git writes an empty line first where the format
    /// is not `oneline`, which is `text`'s to have.
    pub fn below(g: *Graph, w: *Io.Writer, text: []const u8) Io.Writer.Error!void {
        var rest = text;
        while (rest.len != 0) {
            const end = if (std.mem.findScalar(u8, rest, '\n')) |at| at + 1 else rest.len;
            try g.padding(w);
            try w.writeAll(rest[0..end]);
            rest = rest[end..];
        }
    }

    /// Whether every line of the commit has been written.
    pub fn isFinished(g: *const Graph) bool {
        return g.state == .padding;
    }

    /// Write the lines before the commit's own, and that one, with no newline
    /// after it: git's `graph_show_commit`.
    pub fn commitLine(g: *Graph, w: *Io.Writer) Io.Writer.Error!void {
        if (g.isFinished()) return g.padding(w);
        while (!g.isFinished()) {
            const own = g.state == .commit;
            try g.line(w);
            if (own) return;
            try w.writeByte('\n');
        }
    }

    /// Write `text` beside the commit's next lines, the first of it after what
    /// is there, then the lines left over: git's `graph_show_commit_msg`. It
    /// ends with a newline where `text` does.
    pub fn message(g: *Graph, w: *Io.Writer, text: []const u8) Io.Writer.Error!void {
        var rest = text;
        while (std.mem.findScalar(u8, rest, '\n')) |at| {
            try w.writeAll(rest[0 .. at + 1]);
            rest = rest[at + 1 ..];
            if (rest.len != 0) try g.line(w);
        }
        try w.writeAll(rest);
        if (g.isFinished()) return;
        const ended = std.mem.endsWith(u8, text, "\n");
        if (!ended) try w.writeByte('\n');
        while (true) {
            try g.line(w);
            if (g.isFinished()) break;
            try w.writeByte('\n');
        }
        if (ended) try w.writeByte('\n');
    }

    /// Write one line of the graph with no newline, the next there is, or once
    /// they are all written one that goes straight on: git's `graph_next_line`.
    pub fn line(g: *Graph, w: *Io.Writer) Io.Writer.Error!void {
        if (g.taken == 0) return;
        var out: Line = .{ .w = w, .colors = g.options.colors };
        switch (g.state) {
            .padding => try g.paddingLine(&out),
            .skip => {
                try out.text("...");
                g.become(if (g.needsPreCommit()) .pre_commit else .commit);
            },
            .pre_commit => try g.preCommitLine(&out),
            .pre_root => try g.preRootLine(&out),
            .commit => try g.ownLine(&out),
            .post_merge => try g.postMergeLine(&out),
            .collapsing => try g.collapsingLine(&out),
        }
        try out.fill(g.line_width);
    }

    /// Write one line that does not reach the commit yet where its own line is
    /// the next, else what `line` writes: git's `graph_padding_line`.
    pub fn padding(g: *Graph, w: *Io.Writer) Io.Writer.Error!void {
        if (g.taken == 0) return;
        if (g.state != .commit) return g.line(w);
        var out: Line = .{ .w = w, .colors = g.options.colors };
        for (g.columns.items, 0..) |column, i| {
            if (g.isCut(i)) {
                try out.text("~ ");
                break;
            }
            try out.column(column.color, '|');
            try out.spaces(if (column.commit.eql(g.current()) and g.parents.items.len > 2) (g.parents.items.len - 2) * 2 else 1);
        }
        try out.fill(g.line_width);
        g.prev_state = .padding;
    }

    fn current(g: *const Graph) Oid {
        return g.commits[g.taken - 1].oid;
    }

    /// Whether a commit is still to come: git's `graph_is_interesting`.
    fn isDrawn(g: *const Graph, oid: Oid) bool {
        return if (g.places.get(oid)) |at| at >= g.taken else false;
    }

    /// git's `graph_is_visual_root_candidate`.
    fn mayBeRoot(g: *const Graph, commit: Commit) bool {
        if (commit.mark == .boundary) return false;
        for (commit.parents) |parent| if (g.isDrawn(parent)) return false;
        return true;
    }

    /// How far a root is set in, four places at the most.
    fn indent(g: *const Graph) usize {
        if (!g.root or !g.options.indent) return 0;
        return ((g.root_depth - @intFromBool(g.root_cascade)) % 4) * 2;
    }

    fn become(g: *Graph, state: State) void {
        g.prev_state = g.state;
        g.state = state;
    }

    /// Whether the column is past the last one drawn.
    fn isCut(g: *const Graph, column: usize) bool {
        const limit = g.options.lane_limit orelse return false;
        return limit != 0 and column >= limit;
    }

    fn newColumn(g: *const Graph, oid: Oid) ?usize {
        return for (g.new_columns.items, 0..) |column, i| {
            if (column.commit.eql(oid)) break i;
        } else null;
    }

    fn colorOf(g: *const Graph, oid: Oid) ?usize {
        for (g.columns.items) |column| if (column.commit.eql(oid)) return column.color;
        return if (g.options.colors.len == 0) null else g.color_at;
    }

    /// git's `graph_update_columns`.
    fn updateColumns(g: *Graph, commit: Oid) Allocator.Error!void {
        std.mem.swap(std.ArrayList(Column), &g.columns, &g.new_columns);
        g.new_columns.clearRetainingCapacity();
        const most = g.columns.items.len + g.parents.items.len;
        try g.new_columns.ensureTotalCapacity(g.gpa, most);
        try g.ensureMapping(2 * most);
        g.mapping_len = 2 * most;
        @memset(g.mapping[0..g.mapping_len], null);
        g.line_width = 0;
        g.prev_edges_added = g.edges_added;
        g.edges_added = 0;

        g.in_columns = false;
        for (g.columns.items, 0..) |column, i| {
            if (column.commit.eql(commit)) {
                g.in_columns = true;
                g.insertParents(i);
                continue;
            }
            g.insert(column.commit, null);
            if (column.merge_parent) g.new_columns.items[g.newColumn(column.commit).?].merge_parent = true;
        }
        if (!g.in_columns) g.insertParents(g.columns.items.len);

        if (g.options.lane_limit) |limit| if (limit != 0) {
            g.line_width = @min(g.line_width, @as(usize, limit) * 2 + 2);
        };
        while (g.mapping_len > 1 and g.mapping[g.mapping_len - 1] == null) g.mapping_len -= 1;
    }

    fn ensureMapping(g: *Graph, len: usize) Allocator.Error!void {
        if (g.mapping.len >= len) return;
        const room = @max(60, len + len / 2);
        for ([_]*[]?usize{ &g.mapping, &g.old_mapping }) |slice| {
            const had = slice.len;
            slice.* = try g.gpa.realloc(slice.*, room);
            @memset(slice.*[had..], null);
        }
    }

    fn insertParents(g: *Graph, index: usize) void {
        g.commit_index = index;
        g.merge_layout = -1;
        for (g.parents.items) |parent| {
            if ((g.parents.items.len > 1 or !g.in_columns) and g.options.colors.len != 0) g.color_at = (g.color_at + 1) % g.options.colors.len;
            g.insert(parent, index);
        }
        if (g.parents.items.len == 0) g.line_width += 2;
    }

    /// Give a commit a column after this one, unless it has one: `from` is where
    /// the commit is that this is a parent of. git's
    /// `graph_insert_into_new_columns`.
    fn insert(g: *Graph, commit: Oid, from: ?usize) void {
        const first_layout = g.merge_layout;
        const at = g.newColumn(commit) orelse at: {
            g.new_columns.appendAssumeCapacity(.{ .commit = commit, .color = g.colorOf(commit) });
            break :at g.new_columns.items.len - 1;
        };
        const merge = g.parents.items.len > 1 and from != null;
        var place = g.line_width;
        if (merge and g.merge_layout == -1) {
            // The first parent of a merge: in a column on the left already, or
            // not.
            if (from.? > at) {
                const distance = from.? - at;
                g.merge_layout = 0;
                place = g.line_width - if (distance > 1) 2 * distance - 3 else 1;
            } else {
                g.merge_layout = 1;
                g.line_width += 2;
            }
            g.edges_added = @as(isize, @intCast(g.parents.items.len)) + g.merge_layout - 2;
        } else if (g.edges_added > 0 and g.mapping[g.line_width - 2] == at) {
            // The last line the merge added joins this one at once.
            place = g.line_width - 2;
            g.edges_added = -1;
        } else g.line_width += 2;
        g.mapping[place] = at;
        if (merge and first_layout >= 0) g.new_columns.items[at].merge_parent = true;
    }

    /// The parents of a merge of three or more that a dash leads to.
    fn dashedParents(g: *const Graph) usize {
        return @intCast(@max(0, @as(isize, @intCast(g.parents.items.len)) + g.merge_layout - 3));
    }

    fn needsPreCommit(g: *const Graph) bool {
        return g.parents.items.len >= 3 and g.commit_index + 1 < g.columns.items.len and g.expansion_row < g.dashedParents() * 2;
    }

    /// Whether every line is under the column it goes to.
    fn isSettled(g: *const Graph) bool {
        for (g.mapping[0..g.mapping_len], 0..) |target, i| if (target) |to| if (to != i / 2) return false;
        return true;
    }

    fn settle(g: *Graph) void {
        g.become(if (g.isSettled()) .padding else .collapsing);
    }

    fn paddingLine(g: *const Graph, out: *Line) Io.Writer.Error!void {
        for (g.new_columns.items, 0..) |column, i| {
            if (g.isCut(i)) return out.text("~ ");
            try out.column(column.color, '|');
            try out.spaces(1);
        }
    }

    /// A row that makes room for a merge of three or more.
    fn preCommitLine(g: *Graph, out: *Line) Io.Writer.Error!void {
        var seen = false;
        for (g.columns.items, 0..) |column, i| {
            if (column.commit.eql(g.current())) {
                seen = true;
                try out.column(column.color, '|');
                try out.spaces(g.expansion_row);
            } else if (seen and g.isCut(i)) {
                try out.text("~ ");
                break;
            } else {
                const moving = if (g.expansion_row == 0) g.prev_state == .post_merge and g.prev_commit.isLeftOf(i) else true;
                try out.column(column.color, if (seen and moving) '\\' else '|');
            }
            try out.spaces(1);
        }
        g.expansion_row += 1;
        if (!g.needsPreCommit()) g.become(.commit);
    }

    /// A row that leads to a root that is set in.
    fn preRootLine(g: *Graph, out: *Line) Io.Writer.Error!void {
        for (g.columns.items) |column| {
            if (column.commit.eql(g.current())) {
                try out.spaces(1);
                try out.column(column.color, '\\');
            } else try out.column(column.color, '|');
            try out.spaces(1);
        }
        g.become(.commit);
    }

    /// The commit's own row: git's `graph_output_commit_line`.
    fn ownLine(g: *Graph, out: *Line) Io.Writer.Error!void {
        var seen = false;
        for (0..g.columns.items.len + 1) |i| {
            const column: ?Column = if (i < g.columns.items.len) g.columns.items[i] else null;
            if (column == null and seen) break;
            if (column == null or column.?.commit.eql(g.current())) {
                seen = true;
                const by = g.indent();
                try out.spaces(by);
                g.line_width += by;
                g.set_in = true;
                try out.char(g.commits[g.taken - 1].mark.char());
                if (g.isCut(i)) {
                    try out.spaces(1);
                    break;
                }
                if (g.parents.items.len > 2) try g.dashes(out);
            } else if (g.isCut(i)) {
                try out.text("~ ");
                break;
            } else {
                const char: u8 = if (seen and g.edges_added > 1)
                    '\\'
                else if (seen and g.edges_added == 1)
                    // The line before may have been a merge's, going right.
                    (if (g.prev_state == .post_merge and g.prev_edges_added > 0 and g.prev_commit.isLeftOf(i)) '\\' else '|')
                else if (g.prev_state == .collapsing and g.old_mapping[2 * i + 1] == i and (g.mapping[2 * i] == null or g.mapping[2 * i].? < i))
                    '/'
                else
                    '|';
                try out.column(column.?.color, char);
            }
            try out.spaces(1);
        }
        // A merge whose lines are all past the last column drawn needs no row
        // of its own.
        if (g.parents.items.len > 1 and (!g.isCut(g.commit_index) or !g.isCut(g.newColumn(g.parents.items[0]).?))) {
            g.become(.post_merge);
        } else g.settle();
    }

    /// The dashes of a merge of three or more, each in the colour of the parent
    /// it leads to: git's `graph_draw_octopus_merge`.
    fn dashes(g: *const Graph, out: *Line) Io.Writer.Error!void {
        const count = g.dashedParents();
        for (0..count) |i| {
            const at = (g.commit_index + i + 2) * 2;
            const to = if (at < g.mapping_len) g.mapping[at] else null;
            const paint = if (to) |column| g.new_columns.items[column].color else null;
            try out.column(paint, '-');
            if (g.isCut(g.commit_index + 1 + i)) return out.text("~ ");
            try out.column(paint, if (i == count - 1) '.' else '-');
        }
    }

    /// The row under a merge: git's `graph_output_post_merge_line`.
    fn postMergeLine(g: *Graph, out: *Line) Io.Writer.Error!void {
        var seen = false;
        // The column of the first parent, once it is passed, whose line goes
        // under the ones on the way to it.
        var over: ?Column = null;
        for (0..g.columns.items.len + 1) |i| {
            const column: ?Column = if (i < g.columns.items.len) g.columns.items[i] else null;
            if (column == null and seen) break;
            if (column == null or column.?.commit.eql(g.current())) {
                seen = true;
                if (try g.mergeEdges(out, i)) break;
                if (g.edges_added == 0) try out.spaces(1);
            } else if (g.isCut(i)) {
                try out.text("~ ");
                break;
            } else if (seen) {
                try out.column(column.?.color, if (g.edges_added > 0) '\\' else '|');
                if (!g.isCut(i + 1)) try out.spaces(1);
            } else {
                try out.column(column.?.color, '|');
                if (g.merge_layout != 0 or i + 1 != g.commit_index) {
                    if (over) |parent| try out.column(parent.color, '_') else try out.spaces(1);
                }
            }
            if (column) |c| if (c.commit.eql(g.parents.items[0])) {
                over = c;
            };
        }
        g.settle();
    }

    /// A merge's lines to its parents, at column `at`; whether the row was cut
    /// there.
    fn mergeEdges(g: *const Graph, out: *Line, at: usize) Io.Writer.Error!bool {
        const chars = "/|\\";
        const count = g.parents.items.len;
        var kind: usize = @intCast(g.merge_layout);
        for (g.parents.items, 0..) |parent, j| {
            try out.column(g.new_columns.items[g.newColumn(parent).?].color, chars[kind]);
            if (g.isCut(j / 2 + at) and j / 2 + at <= g.columns.items.len) {
                if (j % 2 != 0) try out.spaces(1);
                try out.text("~ ");
                return true;
            }
            if (kind != 2) {
                kind += 1;
            } else if (j + 1 < count and g.isCut((j + 1) / 2 + at)) {
                try out.text("~ ");
                return true;
            } else if (g.edges_added > 0 or j + 1 < count) try out.spaces(1);
        }
        return false;
    }

    /// A row that brings lines nearer their columns: git's
    /// `graph_output_collapsing_line`.
    fn collapsingLine(g: *Graph, out: *Line) Io.Writer.Error!void {
        std.mem.swap([]?usize, &g.mapping, &g.old_mapping);
        @memset(g.mapping[0..g.mapping_len], null);
        // The one line of the row that may go more than a step, and where to.
        var edge: ?usize = null;
        var edge_target: ?usize = null;
        for (g.old_mapping[0..g.mapping_len], 0..) |maybe, i| {
            const target = maybe orelse continue;
            if (target * 2 == i) {
                g.mapping[i] = target;
                continue;
            }
            // Lines only ever go left.
            const left = g.mapping[i - 1];
            if (left == target) continue;
            // An empty place is taken; a line on its way elsewhere is crossed.
            const to = if (left == null) i - 1 else i - 2;
            g.mapping[to] = target;
            if (edge != null) continue;
            edge = to + 1;
            edge_target = target;
            var j = target * 2 + 3;
            while (j + 2 < i) : (j += 2) g.mapping[j] = target;
        }
        @memcpy(g.old_mapping[0..g.mapping_len], g.mapping[0..g.mapping_len]);
        if (g.mapping[g.mapping_len - 1] == null) g.mapping_len -= 1;

        var used = false;
        var cut = false;
        for (g.mapping[0..g.mapping_len], 0..) |*place, i| {
            if (!cut and g.isCut(i / 2)) {
                try out.text("~ ");
                cut = true;
            }
            const target = place.* orelse {
                if (!cut) try out.spaces(1);
                continue;
            };
            const char: u8 = if (target * 2 == i)
                '|'
            else if (target == edge_target and i + 1 != edge) across: {
                // Only the first piece goes on in the next row.
                if (i != target * 2 + 3) place.* = null;
                used = true;
                break :across '_';
            } else down: {
                if (used and i < edge.?) place.* = null;
                break :down '/';
            };
            if (!cut) try out.column(g.new_columns.items[target].color, char);
        }
        if (g.isSettled()) g.become(.padding);
    }
};

/// A line as it is written, and how wide it is without its colours.
const Line = struct {
    w: *Io.Writer,
    colors: []const Color,
    len: usize = 0,

    fn char(l: *Line, c: u8) Io.Writer.Error!void {
        try l.w.writeByte(c);
        l.len += 1;
    }

    fn text(l: *Line, bytes: []const u8) Io.Writer.Error!void {
        try l.w.writeAll(bytes);
        l.len += bytes.len;
    }

    fn spaces(l: *Line, count: usize) Io.Writer.Error!void {
        try l.w.splatByteAll(' ', count);
        l.len += count;
    }

    fn column(l: *Line, paint: ?usize, c: u8) Io.Writer.Error!void {
        if (paint) |p| try l.w.writeAll(l.colors[p].bytes());
        try l.char(c);
        if (paint != null) try l.w.writeAll(color.reset);
    }

    /// Spaces up to `width`, so that what is beside the graph stands straight.
    fn fill(l: *Line, width: usize) Io.Writer.Error!void {
        if (l.len < width) try l.spaces(width - l.len);
    }
};

test "the colours are git's where none are set, and one that does not parse is passed over" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { []const u8, []const []const u8 }{
        .{ "[log]\n\tgraphColors = red, nosuch,bold blue,\n", &.{ "\x1b[31m", "\x1b[1;34m" } },
        .{ "[log]\n\tgraphColors = ,green\n", &.{ "", "\x1b[32m" } },
        .{ "[log]\n\tgraphColors =\n", &.{} },
    }) |case| {
        var config = try config_mod.Config.parseText(arena, case[0], .local);
        const got = try configuredColors(arena, &config);
        try expect.equal(case[1].len, got.len);
        for (case[1], got) |want, *c| try std.testing.expectEqualStrings(want, c.bytes());
    }
    var none = try config_mod.Config.parseText(arena, "", .local);
    try expect.equal(default_colors.len, (try configuredColors(arena, &none)).len);
    try expect.equal(true, try configuredIndent(&none));
}
