//! Walking history.
//!
//! Push the commits to start from, hide the ones whose ancestors are not
//! wanted, and take commits out one at a time. Nothing here needs a
//! commit-graph; where the database has one that may be believed, commits
//! are read from it and the answers do not change, which is what an
//! accelerator must mean.
//!
//! Neither a hidden commit nor an ancestry question walks the whole of
//! history. A walk with hidden commits takes the pushed and the hidden
//! together, newest first, as git's `limit_list` does, and stops once
//! nothing left can still be wanted; `isAncestor` paints down from both
//! commits as git's `paint_down_to_common` does, and with a commit-graph's
//! generation numbers stops below the ancestor's generation. A shallow
//! repository's boundary commits have no parents here, and its commit-graph,
//! which knows parents the repository lacks, is not read.

const ErrorNamespace = @This();
const Self = @This();

// The modules relic's API puts under this one, as `relic.rev_walk.<name>`.

const std = @import("std");
const expect = @import("shakedown").expect;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const odb_mod = @import("../odb/odb.zig");
const pathspec = @import("../patterns.zig").pathspec;
const simplify = @import("simplify.zig");
const commit_mod = @import("commit.zig");

const Oid = hash.Oid;

/// Errors from a walk.
pub const Error = error{
    /// A commit named an object that is not a commit.
    NotACommit,
    /// The walk went deeper than `max_commits`, which a caller sets to
    /// bound a history it does not trust.
    WalkTooLong,
    /// A tree a path limit is checked in nests deeper than
    /// `core.maxTreeDepth`.
    TreeTooDeep,
} || Allocator.Error || odb_mod.Error || object.ParseError || object.TreeParseError || pathspec.MatchError;

/// Where a walk, or a question about ancestry, takes its commits from.
pub const GraphUse = commit_mod.GraphUse;

/// The order commits come out in.
pub const Sort = enum {
    /// Newest committer date first, as `git rev-list` gives them: a
    /// queue by date, ties taken in the order the walk met them.
    date,
    /// `git rev-list --topo-order`: no parent before all of its children,
    /// and a line of history kept together, the tips in the order the date
    /// walk met them.
    topological,
    /// `git rev-list --date-order`: no parent before all of its children,
    /// and of the commits ready to come out the newest by committer date,
    /// ties in the order they became ready.
    date_order,
};

/// How much of the history `Walk.paths` leaves.
pub const History = enum {
    /// git's default: a merge the same as one of its parents that matter
    /// goes on along that parent alone, which is enough to say how the paths
    /// came to be what they are.
    simplified,
    /// `--full-history`: every parent of a merge is walked, so that a change
    /// a merge left behind comes too.
    full,
    /// `--simplify-merges`: the full history, less each merge parent that
    /// adds nothing: one that another parent reaches, or that comes down to a
    /// root the paths are not in. The commits come as `Walk.rewrite_parents`
    /// gives them, in topological order where `Walk.sort` is `date`, and every
    /// one is loaded before the first comes.
    simplified_merges,
};

/// One commit, with what the walk needed from it.
pub const Commit = struct {
    oid: Oid,
    /// Borrowed from the walk.
    parents: []const Oid,
    /// Committer time in seconds, which is what the date order uses.
    time: i64,
    /// The root tree.
    tree: Oid,
    /// With `Walk.paths`: the commit changes nothing the paths name
    /// against the parents that matter, git's `TREESAME`. `git rev-list --
    /// <paths>` leaves such a commit out; it stays here, marked, unless
    /// `Walk.rewrite_parents` leaves it out too.
    treesame: bool = false,
    /// Reached from the left of `<a>...<b>`, git's `<` under
    /// `--left-right`: from a commit `Walk.pushLeft` gave. Any other is on
    /// the right.
    left: bool = false,
};

/// A history walk: `git rev-list`'s own, from the commits pushed, less
/// everything the hidden ones reach.
///
/// The walk is git's `revision.c`: a queue by committer date, ties taken
/// first in first out; with hidden commits the queue carries them too,
/// marking what they reach as it goes, and stops once nothing it still
/// holds can be wanted -- five commits past the point where every commit
/// left is hidden, as git's `limit_list` stops, which is also what makes a
/// commit with a skewed date come out where git's comes out. The
/// topological order is git's `sort_in_topological_order` in graph order
/// over what that walk found.
pub const Walk = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    db: *odb_mod.Odb,
    sort: Sort = .date,
    /// Whether to hand the commits back oldest first once the order is
    /// decided.
    reverse: bool = false,
    /// A bound on how many commits will be loaded, so a hostile or
    /// enormous history cannot be walked without the caller asking for it.
    max_commits: usize = 1 << 22,
    /// Whether parents, times and trees may come from the database's
    /// commit-graph (`Odb.commitGraph`). A commit the graph does not hold is
    /// read from its object, so the order and the commits do not depend on
    /// it; as in git, one the graph holds is walked though its object is
    /// missing.
    graph: GraphUse = .database,
    /// `--first-parent`: from a commit that is wanted, only its first parent
    /// is followed. What the hidden commits reach is still marked through
    /// every parent, as git marks it.
    first_parent: bool = false,
    /// `--exclude-first-parent-only`: what a hidden commit reaches is
    /// marked through first parents alone, so a merge's other parents and
    /// what they bring stay wanted. As git 2.56 walks it, a hidden commit
    /// whose first parent was already seen goes no further.
    exclude_first_parent_only: bool = false,
    /// `-- <paths>`: history simplified to the paths as git simplifies it
    /// by default. A commit the same as a parent wherever the paths reach
    /// is marked `treesame`, and a merge the same as one of the parents
    /// that matter -- one not reached from a hidden commit, or one given
    /// hidden -- has that parent alone, so the others are not walked.
    /// `history` asks for more.
    paths: ?*const pathspec.Pathspec = null,
    /// How much of the history `paths` leaves. An `ancestry_path` walks the
    /// full one whatever this says, as git's option does.
    history: History = .simplified,
    /// `--parents`, `--graph`: with `paths`, the commits that `treesame`
    /// marks do not come, and `Commit.parents` are the nearest ones that do,
    /// so that those shown are joined to each other. A merge joining two
    /// lines that matter comes though the paths are the same in it. In date
    /// order each parent's line is read on to the commit shown before the
    /// next commit is taken, so one with a skewed date may come before a
    /// child, as in git. A merge the paths are the same in that came before
    /// its child leads that child no further, as git lets go of the parents
    /// of what it has shown; with `reverse` it does.
    rewrite_parents: bool = false,
    /// `--ancestry-path=<commit>`, each commit given: only these, the
    /// commits that reach one of them and the commits one of them reaches,
    /// each through the commits walked, are kept. `--ancestry-path` alone
    /// is the commits given hidden. Empty keeps every commit.
    ancestry_path: []const Oid = &.{},
    /// `--since`, `--after`, `--max-age`: a commit whose committer date is
    /// before this, in seconds since the epoch, is not shown and the walk
    /// goes no further along it. A walk that hides commits, or orders
    /// them topologically, takes it as hidden, so what it reaches is
    /// hidden too, as git's `limit_list` does; one in date order stops
    /// there, as git's unlimited walk does.
    max_age: ?i64 = null,
    /// `--until`, `--before`, `--min-age`: a commit whose committer date is
    /// after this is not shown; the walk goes on through it.
    min_age: ?i64 = null,
    /// `--since-as-filter`: a commit whose committer date is before this
    /// is not shown; the walk goes on through it.
    max_age_as_filter: ?i64 = null,
    /// `--min-parents=<n>`: a commit with fewer parents is not shown; the
    /// walk goes on through it. `--merges` is 2. The parents counted are
    /// the ones the walk goes on to, so with `paths` a merge that is the
    /// same as one parent has that one alone, as in git.
    min_parents: usize = 0,
    /// `--max-parents=<n>`: a commit with more parents is not shown; the
    /// walk goes on through it. `--no-merges` is 1, the root commits alone 0.
    max_parents: ?usize = null,

    /// The commits given, in the order given: git's pending list.
    pending: std.ArrayList(Pending) = .empty,
    nodes: std.AutoHashMapUnmanaged(OidKey, *Node) = .empty,
    /// The commits found, in order: every one once `prepare` returns, or
    /// where the date order alone decides, those `next` has asked for.
    ordered: std.ArrayList(Commit) = .empty,
    position: usize = 0,
    prepared: bool = false,
    /// What `prepare` opened to read the commits through.
    reader: ?commit_mod.Reader = null,
    /// Whether every commit was found before the first one came: git's
    /// `limited`.
    limited: bool = false,
    /// What is met and not taken yet, newest first.
    queue: Queue = .empty,
    /// What reading a parent's line on met, which goes to `queue` together.
    ahead: Queue = .empty,
    /// How many parents of the commit being shown have been read on.
    read_on: usize = 0,
    seq: u64 = 0,
    /// The commit taken from the queue whose parents are not all met: a
    /// step that failed goes on from it.
    taken: ?*Node = null,

    const Pending = struct { oid: Oid, hidden: bool, left: bool = false };

    const Node = struct {
        oid: Oid,
        parents: []const Oid = &.{},
        time: i64 = 0,
        /// The root tree, once parsed.
        tree: ?Oid = null,
        parsed: bool = false,
        seen: bool = false,
        added: bool = false,
        uninteresting: bool = false,
        /// Given hidden: git's `BOTTOM`.
        bottom: bool = false,
        /// git's `SYMMETRIC_LEFT`.
        left: bool = false,
        treesame: bool = false,
        /// It has come, its parents rewritten.
        shown: bool = false,
        /// One of `ancestry_path`, or reached from one through commits
        /// walked: git's `ANCESTRY_PATH`.
        ancestry: bool = false,
        /// For a merge in the full history, whether the paths are the same as
        /// in each parent: git's `treesame_state`. Empty for any other.
        same: []bool = &.{},
        /// What `simplifyMerges` found this commit comes down to, itself
        /// where it stays.
        simplified: ?*Node = null,
        /// How many wanted commits were simplified up to it, which is more
        /// for a commit than for its parents; 0 for a hidden one.
        rank: usize = 0,
        /// The commit-graph's corrected date, the greatest there is without
        /// one, as git holds it.
        generation: u64 = std.math.maxInt(u64),
    };

    const Queued = struct { node: *Node, seq: u64 };
    const Queue = std.PriorityQueue(Queued, void, byDate);

    fn byDate(_: void, a: Queued, b: Queued) std.math.Order {
        if (a.node.time != b.node.time) return std.math.order(b.node.time, a.node.time);
        return std.math.order(a.seq, b.seq);
    }

    /// A walk over `db`.
    pub fn init(gpa: Allocator, db: *odb_mod.Odb) Walk {
        return .{ .gpa = gpa, .db = db };
    }

    /// Release everything.
    pub fn deinit(walk: *Walk) void {
        walk.clearNodes();
        walk.nodes.deinit(walk.gpa);
        walk.queue.deinit(walk.gpa);
        walk.ahead.deinit(walk.gpa);
        walk.ordered.deinit(walk.gpa);
        walk.pending.deinit(walk.gpa);
        if (walk.reader) |*reader| reader.deinit();
        walk.* = undefined;
    }

    fn clearNodes(walk: *Walk) void {
        var it = walk.nodes.valueIterator();
        while (it.next()) |n| {
            walk.gpa.free(n.*.parents);
            walk.gpa.free(n.*.same);
            walk.gpa.destroy(n.*);
        }
        walk.nodes.clearRetainingCapacity();
    }

    /// Start from this commit.
    pub fn push(walk: *Walk, oid: Oid) Allocator.Error!void {
        walk.prepared = false;
        try walk.pending.append(walk.gpa, .{ .oid = oid, .hidden = false });
    }

    /// Start from this commit, as the left side: `<a>` in `<a>...<b>`,
    /// whose merge bases the caller hides, as `rev_parse.range` does.
    pub fn pushLeft(walk: *Walk, oid: Oid) Allocator.Error!void {
        walk.prepared = false;
        try walk.pending.append(walk.gpa, .{ .oid = oid, .hidden = false, .left = true });
    }

    /// Leave this commit and everything it reaches out of the walk.
    pub fn hide(walk: *Walk, oid: Oid) Allocator.Error!void {
        walk.prepared = false;
        try walk.pending.append(walk.gpa, .{ .oid = oid, .hidden = true });
    }

    /// The commits of `range`, in its order, as `push` and `hide` would add
    /// them. Copied: the range may go before the walk.
    pub fn add(walk: *Walk, range: Range) Allocator.Error!void {
        try walk.pending.ensureUnusedCapacity(walk.gpa, range.starts.len);
        walk.prepared = false;
        for (range.starts) |start| walk.pending.appendAssumeCapacity(.{ .oid = start.oid, .hidden = start.hidden, .left = start.left });
    }

    fn nodeOf(walk: *Walk, oid: Oid) ErrorNamespace.Error!*Node {
        const slot = try walk.nodes.getOrPut(walk.gpa, OidKey.of(oid));
        if (!slot.found_existing) {
            errdefer _ = walk.nodes.remove(OidKey.of(oid));
            if (walk.nodes.count() > walk.max_commits) return error.WalkTooLong;
            const created = try walk.gpa.create(Node);
            created.* = .{ .oid = oid };
            slot.value_ptr.* = created;
        }
        return slot.value_ptr.*;
    }

    /// `repo_parse_commit`: the parents and the date.
    fn parse(walk: *Walk, io: Io, n: *Node) ErrorNamespace.Error!void {
        if (n.parsed) return;
        const read = try walk.reader.?.read(walk.gpa, io, n.oid);
        n.parents = read.parents;
        n.time = read.time;
        n.tree = read.tree;
        n.generation = read.generation orelse std.math.maxInt(u64);
        n.parsed = true;
    }

    /// `mark_parents_uninteresting`: through what has been read already.
    fn markParentsUninteresting(walk: *Walk, n: *Node) ErrorNamespace.Error!void {
        var stack: std.ArrayList(*Node) = .empty;
        defer stack.deinit(walk.gpa);
        for (walk.followedWhenHidden(n.parents)) |parent| try stack.append(walk.gpa, try walk.nodeOf(parent));
        while (stack.pop()) |c| {
            if (c.uninteresting) continue;
            c.uninteresting = true;
            for (walk.followedWhenHidden(c.parents)) |parent| try stack.append(walk.gpa, try walk.nodeOf(parent));
        }
    }

    /// The parents a hidden commit's mark goes on to: the first alone under
    /// `exclude_first_parent_only`.
    fn followedWhenHidden(walk: *const Walk, parents: []const Oid) []const Oid {
        return if (walk.exclude_first_parent_only and parents.len > 1) parents[0..1] else parents;
    }

    /// Put a commit in a date queue, unless it was in one before.
    fn enqueue(walk: *Walk, n: *Node, queue: *Queue) Allocator.Error!void {
        if (n.seen) return;
        try queue.push(walk.gpa, .{ .node = n, .seq = walk.seq });
        n.seen = true;
        walk.seq += 1;
    }

    /// `process_parents`, into a date queue.
    fn processParents(walk: *Walk, io: Io, n: *Node, queue: *Queue) ErrorNamespace.Error!void {
        if (n.added) return;
        n.added = true;
        errdefer n.added = false;
        if (!n.uninteresting) try walk.simplifyCommit(io, n);
        for (n.parents) |parent_oid| {
            const p = try walk.nodeOf(parent_oid);
            if (n.uninteresting) p.uninteresting = true;
            // git passes its flag to the parents of a commit it keeps.
            if (n.ancestry and !n.uninteresting) p.ancestry = true;
            if (n.left and !n.uninteresting) p.left = true;
            walk.parse(io, p) catch |err| switch (err) {
                // git's `process_parents` passes over a parent that is not
                // here below a hidden commit: nothing there is wanted.
                error.ObjectNotFound => {
                    if (!n.uninteresting) return err;
                    if (walk.exclude_first_parent_only) break;
                    continue;
                },
                else => |e| return e,
            };
            if (n.uninteresting and p.parents.len != 0) try walk.markParentsUninteresting(p);
            try walk.enqueue(p, queue);
            if (walk.first_parent and !n.uninteresting) break;
            if (walk.exclude_first_parent_only and n.uninteresting) break;
        }
    }

    /// Whether every parent of a merge is walked.
    fn walksEveryParent(walk: *const Walk) bool {
        return walk.history != .simplified or walk.ancestry_path.len != 0;
    }

    /// Whether the commits shown are joined to each other.
    fn joinsShown(walk: *const Walk) bool {
        return walk.paths != null and (walk.rewrite_parents or walk.history == .simplified_merges);
    }

    /// The order the commits come in.
    fn sorting(walk: *const Walk) Sort {
        return if (walk.sort == .date and walk.history == .simplified_merges) .topological else walk.sort;
    }

    fn sameAsEmpty(walk: *Walk, io: Io, n: *const Node) ErrorNamespace.Error!bool {
        return simplify.sameWithin(walk.gpa, io, walk.db, null, n.tree, .{ .paths = walk.paths.?, .max_depth = walk.db.maxTreeDepth() });
    }

    /// `try_to_simplify_commit`, for `paths`.
    fn simplifyCommit(walk: *Walk, io: Io, n: *Node) ErrorNamespace.Error!void {
        const paths = walk.paths orelse return;
        if (n.parents.len == 0) {
            n.treesame = try walk.sameAsEmpty(io, n);
            return;
        }
        const full = walk.walksEveryParent();
        if (full and n.parents.len > 1 and !walk.first_parent) {
            const same = try walk.gpa.alloc(bool, n.parents.len);
            @memset(same, false);
            walk.gpa.free(n.same);
            n.same = same;
        }
        var relevant_parents: usize = 0;
        var relevant_change = false;
        var irrelevant_change = false;
        for (n.parents, 0..) |parent_oid, i| {
            const p = try walk.nodeOf(parent_oid);
            // `relevant_commit`: not reached from a hidden commit, or
            // given hidden.
            const relevant = !p.uninteresting or p.bottom;
            if (relevant) relevant_parents += 1;
            // With `--first-parent` a merge is compared with its first
            // parent alone.
            if (i == 1 and walk.first_parent) break;
            try walk.parse(io, p);
            if (try simplify.sameWithin(walk.gpa, io, walk.db, p.tree, n.tree, .{ .paths = paths, .max_depth = walk.db.maxTreeDepth() })) {
                if (n.same.len != 0) n.same[i] = true;
                if (full or !relevant) continue;
                const only = try walk.gpa.alloc(Oid, 1);
                only[0] = parent_oid;
                walk.gpa.free(n.parents);
                n.parents = only;
                n.treesame = true;
                return;
            }
            if (relevant) relevant_change = true else irrelevant_change = true;
        }
        if (if (relevant_parents != 0) !relevant_change else !irrelevant_change) n.treesame = true;
    }

    /// git's `update_treesame`: whether a merge is the same, asked again once
    /// its parents, or which of them matter, have changed.
    fn updateTreesame(walk: *const Walk, n: *Node) void {
        if (n.parents.len < 2) return;
        var relevant_parents: usize = 0;
        var relevant_change = false;
        var irrelevant_change = false;
        for (n.parents, n.same) |parent, same| {
            if (walk.isRelevant(parent)) {
                relevant_parents += 1;
                if (!same) relevant_change = true;
            } else if (!same) irrelevant_change = true;
        }
        n.treesame = if (relevant_parents != 0) !relevant_change else !irrelevant_change;
    }

    /// Whether `min_age` or `max_age_as_filter` leaves the commit out: git's
    /// `get_commit_action` on dates.
    fn outOfDates(walk: *const Walk, n: *const Node) bool {
        if (walk.min_age) |age| if (n.time > age) return true;
        if (walk.max_age_as_filter) |age| if (n.time < age) return true;
        return false;
    }

    /// Whether `min_parents` or `max_parents` leaves the commit out: git's
    /// `get_commit_action` on parents, asked of a commit about to be shown,
    /// once its parents are simplified and the order is settled.
    fn outOfParents(walk: *const Walk, n: *const Node) bool {
        if (n.parents.len < walk.min_parents) return true;
        return if (walk.max_parents) |most| n.parents.len > most else false;
    }

    /// git's `everybody_uninteresting` and its `interesting_cache`: whether
    /// a wanted commit is queued, the one found last asked first, so the
    /// queue is gone through only when that one is taken or hidden.
    const Interesting = struct {
        found: ?*const Node = null,

        fn queued(s: *Interesting, items: []const Queued) bool {
            if (s.found) |n| if (!n.uninteresting) return true;
            s.found = for (items) |q| {
                if (!q.node.uninteresting) break q.node;
            } else null;
            return s.found != null;
        }

        /// `n` is in the queue no more.
        fn taken(s: *Interesting, n: *const Node) void {
            if (s.found == n) s.found = null;
        }
    };

    /// Start the walk: load and order the commits, or where the date order
    /// alone decides, with nothing hidden and no `reverse`, only the ones
    /// given, as `next` then loads the rest one at a time. `next` does this
    /// itself the first time.
    pub fn prepare(walk: *Walk, io: Io) Self.Error!void {
        if (walk.prepared) return;
        walk.ordered.clearRetainingCapacity();
        walk.position = 0;
        walk.clearNodes();
        walk.queue.clearRetainingCapacity();
        walk.ahead.clearRetainingCapacity();
        walk.read_on = 0;
        walk.limited = false;
        walk.seq = 0;
        walk.taken = null;
        if (walk.reader) |*reader| reader.deinit();
        walk.reader = null;
        walk.reader = try commit_mod.Reader.open(io, walk.db, walk.graph);

        for (walk.ancestry_path) |oid| (try walk.nodeOf(oid)).ancestry = true;
        for (walk.pending.items) |given| {
            const n = try walk.nodeOf(given.oid);
            try walk.parse(io, n);
            if (given.left) n.left = true;
            if (given.hidden) {
                n.uninteresting = true;
                n.bottom = true;
                try walk.markParentsUninteresting(n);
                walk.limited = true;
            }
            try walk.enqueue(n, &walk.queue);
        }

        if (walk.ancestry_path.len != 0) walk.limited = true;
        // A topological order is git's limited walk where no commit-graph
        // gives generation numbers, the one walk both have.
        if (walk.sorting() != .date) walk.limited = true;
        if (walk.limited) {
            try walk.limit(io);
        } else if (walk.reverse) {
            while (try walk.advance(io)) {}
        }
        if (walk.reverse) std.mem.reverse(Commit, walk.ordered.items);
        walk.prepared = true;
    }

    /// git's `limit_list`, and what is ordered over what it found: every
    /// commit into `ordered`.
    fn limit(walk: *Walk, io: Io) Self.Error!void {
        var list: std.ArrayList(*Node) = .empty;
        defer list.deinit(walk.gpa);
        const slop_start = 5;
        var slop: u32 = slop_start;
        var date: i64 = std.math.maxInt(i64);
        var interesting: Interesting = .{};
        while (walk.queue.pop()) |q| {
            try io.checkCancel();
            const n = q.node;
            interesting.taken(n);
            if (walk.max_age) |age| if (n.time < age) {
                n.uninteresting = true;
            };
            try walk.processParents(io, n, &walk.queue);
            if (n.uninteresting) {
                try walk.markParentsUninteresting(n);
                // `still_interesting`.
                const top = walk.queue.peek() orelse break;
                if (date <= top.node.time or interesting.queued(walk.queue.items)) {
                    slop = slop_start;
                } else {
                    slop -= 1;
                    if (slop == 0) break;
                }
                continue;
            }
            if (walk.outOfDates(n)) continue;
            date = n.time;
            try list.append(walk.gpa, n);
        }
        walk.queue.clearRetainingCapacity();

        if (walk.ancestry_path.len != 0) try walk.limitToAncestry(io, list.items);
        // A parent hidden since its merge was compared matters no more.
        if (walk.paths != null and walk.walksEveryParent() and !walk.first_parent) {
            for (list.items) |n| if (!n.uninteresting and !n.treesame) walk.updateTreesame(n);
        }
        if (walk.sorting() != .date) try walk.sortTopologically(io, &list);
        if (walk.paths != null and walk.history == .simplified_merges) try walk.simplifyMerges(io, list.items);
        try walk.ordered.ensureTotalCapacity(walk.gpa, list.items.len);
        for (list.items) |n| {
            if (n.uninteresting or (n.simplified != null and n.simplified != n) or walk.outOfParents(n)) continue;
            if (walk.joinsShown()) {
                if (n.treesame and !walk.joinsLines(n)) continue;
                try walk.rewriteParents(io, n);
            }
            walk.ordered.appendAssumeCapacity(commitOf(n));
        }
    }

    /// git's `simplify_merges`: what each commit of `list`, children before
    /// their parents, comes down to (`Node.simplified`), its parents replaced
    /// by what they come down to, less those that add nothing.
    fn simplifyMerges(walk: *Walk, io: Io, list: []const *Node) ErrorNamespace.Error!void {
        var ranked: usize = 0;
        // A commit after its parents, those not in `list` too.
        var pending: std.ArrayList(*Node) = .empty;
        defer pending.deinit(walk.gpa);
        var i = list.len;
        while (i > 0) {
            i -= 1;
            try pending.append(walk.gpa, list[i]);
            while (pending.last()) |n| {
                try io.checkCancel();
                const waits = pending.items.len;
                if (n.simplified == null) for (walk.followed(n)) |parent| {
                    const p = try walk.nodeOf(parent);
                    if (p.simplified == null) try pending.append(walk.gpa, p);
                };
                if (pending.items.len != waits) continue;
                if (n.simplified == null) {
                    n.simplified = try walk.simplifiesTo(io, n);
                    if (!n.uninteresting) {
                        ranked += 1;
                        n.rank = ranked;
                    }
                }
                _ = pending.pop();
            }
        }
    }

    /// The parents `simplifyMerges` replaces: none of a hidden commit's, and
    /// the first alone under `first_parent`.
    fn followed(walk: *const Walk, n: *const Node) []const Oid {
        if (n.uninteresting) return &.{};
        return if (walk.first_parent and n.parents.len > 1) n.parents[0..1] else n.parents;
    }

    /// git's `simplify_one`, once every parent followed is simplified.
    fn simplifiesTo(walk: *Walk, io: Io, n: *Node) ErrorNamespace.Error!*Node {
        const of = walk.followed(n);
        if (of.len == 0) return n;
        const parents = try walk.gpa.dupe(Oid, n.parents);
        for (parents[0..of.len]) |*parent| parent.* = (try walk.nodeOf(parent.*)).simplified.?.oid;
        walk.gpa.free(n.parents);
        n.parents = parents;
        if (!walk.first_parent) {
            try walk.dropRepeated(n);
            if (n.parents.len > 1) try walk.dropRedundant(io, n);
        }
        if (n.parents.len == 0 or !n.treesame) return n;
        const only = walk.oneRelevantParent(n) orelse return n;
        return (try walk.nodeOf(only)).simplified orelse n;
    }

    /// git's `remove_duplicate_parents`.
    fn dropRepeated(walk: *Walk, n: *Node) Allocator.Error!void {
        if (n.parents.len < 2) return;
        const dropped = try walk.gpa.alloc(bool, n.parents.len);
        defer walk.gpa.free(dropped);
        for (n.parents, dropped, 0..) |parent, *drop, i| drop.* = for (n.parents[0..i]) |before| {
            if (before.eql(parent)) break true;
        } else false;
        // It is as much the same as it was, but where one parent is left.
        if (try walk.dropParents(n, dropped) and n.parents.len == 1) n.treesame = n.same[0];
        walk.forgetSame(n);
    }

    /// The merge's parents that another reaches, and those that are roots the
    /// paths are not in, taken away: git's `mark_redundant_parents`,
    /// `mark_treesame_root_parents` and `leave_one_treesame_to_parent`.
    fn dropRedundant(walk: *Walk, io: Io, n: *Node) ErrorNamespace.Error!void {
        const nodes = try walk.gpa.alloc(*Node, n.parents.len);
        defer walk.gpa.free(nodes);
        for (nodes, n.parents) |*p, parent| p.* = try walk.nodeOf(parent);
        const dropped = try walk.reachedByAnother(io, nodes);
        defer walk.gpa.free(dropped);
        for (nodes, dropped) |p, *drop| {
            if (p.parents.len == 0 and p.treesame) drop.* = true;
        }
        // Of those it is the same as one stays, the first: that it took that
        // side is what there is to see.
        const first_same: ?usize = for (n.same, dropped) |same, drop| {
            if (same and !drop) break null;
        } else for (n.same, 0..) |same, i| {
            if (same) break i;
        } else null;
        if (first_same) |i| dropped[i] = false;
        if (!try walk.dropParents(n, dropped)) return;
        switch (n.parents.len) {
            0 => n.treesame = try walk.sameAsEmpty(io, n),
            1 => n.treesame = n.same[0],
            else => if (!n.treesame) walk.updateTreesame(n),
        }
        walk.forgetSame(n);
    }

    /// Take the parents `dropped` marks from `n`, and what `same` says of
    /// them; whether there was one.
    fn dropParents(walk: *Walk, n: *Node, dropped: []const bool) Allocator.Error!bool {
        const kept = dropped.len - std.mem.countScalar(bool, dropped, true);
        if (kept == dropped.len) return false;
        const parents = try walk.gpa.alloc(Oid, kept);
        errdefer walk.gpa.free(parents);
        const same = try walk.gpa.alloc(bool, kept);
        var at: usize = 0;
        for (n.parents, n.same, dropped) |parent, is_same, drop| {
            if (drop) continue;
            parents[at] = parent;
            same[at] = is_same;
            at += 1;
        }
        walk.gpa.free(n.parents);
        walk.gpa.free(n.same);
        n.parents = parents;
        n.same = same;
        return true;
    }

    /// A commit that is no merge any more has `treesame` alone.
    fn forgetSame(walk: *Walk, n: *Node) void {
        if (n.parents.len > 1) return;
        walk.gpa.free(n.same);
        n.same = &.{};
    }

    /// Which of `commits`, each there once, another of them reaches, along the
    /// parents they have now: git's `reduce_heads`.
    fn reachedByAnother(walk: *Walk, io: Io, commits: []const *Node) ErrorNamespace.Error![]bool {
        const reached = try walk.gpa.alloc(bool, commits.len);
        errdefer walk.gpa.free(reached);
        @memset(reached, false);
        // Of wanted commits none is reached from one that ranks below them
        // all. A hidden one ranks 0, and with it there is no such floor.
        var floor = commits[0].rank;
        for (commits[1..]) |c| floor = @min(floor, c.rank);
        for (commits, 0..) |one, i| {
            if (reached[i]) continue;
            var paint: Paint = .{ .walk = walk, .floor = floor };
            defer paint.deinit();
            try paint.mark(one, Paint.of_one);
            for (commits, reached, 0..) |other, gone, j| {
                if (j != i and !gone) try paint.mark(other, Paint.of_others);
            }
            try paint.run(io);
            if (paint.marks.get(one).? & Paint.of_others != 0) reached[i] = true;
            for (commits, reached, 0..) |other, *gone, j| {
                if (j != i and (paint.marks.get(other) orelse 0) & Paint.of_one != 0) gone.* = true;
            }
        }
        return reached;
    }

    /// git's `paint_down_to_common`: what one commit reaches and what others
    /// do, followed until all that is left is reached by both. Wanted commits
    /// are taken by rank, hidden ones as git takes them.
    const Paint = struct {
        const of_one: u2 = 1;
        const of_others: u2 = 2;

        walk: *Walk,
        /// Commits that rank below this are not gone into.
        floor: usize,
        marks: std.AutoHashMapUnmanaged(*Node, u2) = .empty,
        queue: std.PriorityQueue(Queued, void, childrenFirst) = .empty,
        /// How many of the queue are not reached by both.
        open: usize = 0,
        /// What is in the queue, once each.
        waiting: std.AutoHashMapUnmanaged(*Node, void) = .empty,
        seq: u64 = 0,

        fn childrenFirst(_: void, a: Queued, b: Queued) std.math.Order {
            if (a.node.rank != b.node.rank) return std.math.order(b.node.rank, a.node.rank);
            if (a.node.generation != b.node.generation) return std.math.order(b.node.generation, a.node.generation);
            return byDate({}, a, b);
        }

        fn deinit(p: *Paint) void {
            p.marks.deinit(p.walk.gpa);
            p.queue.deinit(p.walk.gpa);
            p.waiting.deinit(p.walk.gpa);
        }

        fn mark(p: *Paint, n: *Node, by: u2) Allocator.Error!void {
            if (n.rank < p.floor) return;
            const gpa = p.walk.gpa;
            const held = try p.marks.getOrPutValue(gpa, n, 0);
            const had = held.value_ptr.*;
            const both = had | by;
            if (both == had) return;
            held.value_ptr.* = both;
            if ((try p.waiting.getOrPut(gpa, n)).found_existing) {
                // It was open, and is reached by both now.
                p.open -= 1;
                return;
            }
            errdefer _ = p.waiting.remove(n);
            try p.queue.push(gpa, .{ .node = n, .seq = p.seq });
            p.seq += 1;
            if (both != of_one | of_others) p.open += 1;
        }

        fn run(p: *Paint, io: Io) ErrorNamespace.Error!void {
            while (p.open != 0) {
                try io.checkCancel();
                const n = p.queue.pop().?.node;
                _ = p.waiting.remove(n);
                const marks = p.marks.get(n).?;
                if (marks != of_one | of_others) p.open -= 1;
                try p.walk.parse(io, n);
                for (n.parents) |parent| {
                    const above = try p.walk.nodeOf(parent);
                    try p.walk.parse(io, above);
                    try p.mark(above, marks);
                }
            }
        }
    };

    /// git's `relevant_commit`: not reached from a hidden commit, or given
    /// hidden.
    fn isRelevant(walk: *const Walk, oid: Oid) bool {
        const n = walk.nodes.get(OidKey.of(oid)) orelse return false;
        return !n.uninteresting or n.bottom;
    }

    /// Whether two parents of a commit matter: git keeps such a merge where it
    /// shows ancestry.
    fn joinsLines(walk: *const Walk, n: *const Node) bool {
        var relevant: usize = 0;
        for (n.parents) |parent| relevant += @intFromBool(walk.isRelevant(parent));
        return relevant >= 2;
    }

    /// git's `rewrite_parents`: in place of each parent the nearest commit
    /// shown, once. In a walk that is not limited each parent's line is read
    /// on until then, and what that met is queued after it, newest first.
    fn rewriteParents(walk: *Walk, io: Io, n: *Node) ErrorNamespace.Error!void {
        var kept: std.ArrayList(Oid) = .empty;
        errdefer kept.deinit(walk.gpa);
        for (n.parents, 1..) |parent, place| {
            const nearest = try walk.nearestShown(io, parent);
            // After an error the lines read on before it are queued already.
            if (place > walk.read_on) {
                try walk.queue.ensureUnusedCapacity(walk.gpa, walk.ahead.count());
                while (walk.ahead.pop()) |met| {
                    // Its room is reserved: none is lost on the way.
                    try walk.queue.push(walk.gpa, .{ .node = met.node, .seq = walk.seq });
                    walk.seq += 1;
                }
                walk.read_on = place;
            }
            const shown = nearest orelse continue;
            for (kept.items) |oid| {
                if (oid.eql(shown)) break;
            } else try kept.append(walk.gpa, shown);
        }
        const parents = try kept.toOwnedSlice(walk.gpa);
        walk.gpa.free(n.parents);
        n.parents = parents;
        n.shown = true;
        walk.read_on = 0;
    }

    /// git's `rewrite_one`: `null` where the paths are the same back to a
    /// commit without parents, or back to one that has come: git has let go
    /// of its parents by then, but for a list it turns round.
    fn nearestShown(walk: *Walk, io: Io, from: Oid) ErrorNamespace.Error!?Oid {
        var at = from;
        while (walk.nodes.get(OidKey.of(at))) |n| {
            try io.checkCancel();
            if (!walk.limited) try walk.processParents(io, n, &walk.ahead);
            if (n.uninteresting or !n.treesame) return at;
            if (n.parents.len == 0 or (n.shown and !walk.reverse)) return null;
            at = walk.oneRelevantParent(n) orelse return at;
        }
        return at;
    }

    /// git's `one_relevant_parent`: the parent a commit that is the same
    /// stands for, `null` where more than one matters or none of several
    /// does. `n` has a parent.
    fn oneRelevantParent(walk: *const Walk, n: *const Node) ?Oid {
        if (walk.first_parent or n.parents.len == 1) return n.parents[0];
        var found: ?Oid = null;
        for (n.parents) |parent| if (walk.isRelevant(parent)) {
            if (found != null) return null;
            found = parent;
        };
        return found;
    }

    /// The next commit of the queue into `ordered`, as git's unlimited walk
    /// takes it; whether there was one. After an error the walk goes on
    /// from where it was.
    fn advance(walk: *Walk, io: Io) Self.Error!bool {
        while (true) {
            try io.checkCancel();
            const n = walk.taken orelse if (walk.queue.pop()) |q| q.node else return false;
            walk.taken = n;
            const past = if (walk.max_age) |age| n.time < age else false;
            if (!past) try walk.processParents(io, n, &walk.queue);
            const between = walk.joinsShown() and n.treesame and !walk.joinsLines(n);
            const shown = !past and !between and !walk.outOfDates(n) and !walk.outOfParents(n);
            if (shown) {
                try walk.ordered.ensureUnusedCapacity(walk.gpa, 1);
                if (walk.joinsShown()) try walk.rewriteParents(io, n);
                walk.ordered.appendAssumeCapacity(commitOf(n));
            }
            walk.taken = null;
            if (shown) return true;
        }
    }

    fn commitOf(n: *const Node) Commit {
        return .{ .oid = n.oid, .parents = n.parents, .time = n.time, .tree = n.tree.?, .treesame = n.treesame, .left = n.left };
    }

    /// git's `limit_to_ancestry`: the commits in `list` that reach one of
    /// `ancestry_path`, or that one reaches, stay; the rest become
    /// uninteresting. The walk has marked what they reach; what reaches
    /// them is marked here, the list gone through from the oldest, as it
    /// is newest first, until nothing more is marked.
    fn limitToAncestry(walk: *Walk, io: Io, list: []const *Node) (Allocator.Error || Io.Cancelable)!void {
        var marked: std.AutoHashMapUnmanaged(*Node, void) = .empty;
        defer marked.deinit(walk.gpa);
        for (walk.ancestry_path) |oid| {
            if (walk.nodes.get(OidKey.of(oid))) |n| try marked.put(walk.gpa, n, {});
        }
        var progress = true;
        while (progress) {
            progress = false;
            var i = list.len;
            while (i > 0) {
                try io.checkCancel();
                i -= 1;
                const n = list[i];
                if (n.uninteresting or marked.contains(n)) continue;
                for (n.parents) |parent| {
                    const p = walk.nodes.get(OidKey.of(parent)) orelse continue;
                    if (!marked.contains(p)) continue;
                    try marked.put(walk.gpa, n, {});
                    progress = true;
                    break;
                }
            }
        }
        for (list) |n| {
            if (!marked.contains(n) and !n.ancestry) n.uninteresting = true;
        }
    }

    /// `sort_in_topological_order`: a parent is ready once its last child
    /// is out. In graph order the ready commits are a stack, the tips on it
    /// in the order the walk found them; in date order they are a queue by
    /// committer date, ties first in first out.
    fn sortTopologically(walk: *Walk, io: Io, list: *std.ArrayList(*Node)) ErrorNamespace.Error!void {
        var indegree: std.AutoHashMapUnmanaged(*Node, u32) = .empty;
        defer indegree.deinit(walk.gpa);
        for (list.items) |n| try indegree.put(walk.gpa, n, 1);
        for (list.items) |n| {
            for (n.parents) |parent| {
                const p = walk.nodes.get(OidKey.of(parent)) orelse continue;
                if (indegree.getPtr(p)) |d| {
                    if (d.* != 0) d.* += 1;
                }
            }
        }
        var stack: std.ArrayList(*Node) = .empty;
        defer stack.deinit(walk.gpa);
        var queue: std.PriorityQueue(Queued, void, byDate) = .empty;
        defer queue.deinit(walk.gpa);
        var seq: u64 = 0;
        const by_date = walk.sorting() == .date_order;
        for (list.items) |n| {
            if (indegree.get(n).? != 1) continue;
            if (by_date) {
                try queue.push(walk.gpa, .{ .node = n, .seq = seq });
                seq += 1;
            } else try stack.append(walk.gpa, n);
        }
        std.mem.reverse(*Node, stack.items);
        var out: std.ArrayList(*Node) = .empty;
        errdefer out.deinit(walk.gpa);
        try out.ensureTotalCapacity(walk.gpa, list.items.len);
        while (if (by_date) (if (queue.pop()) |q| q.node else null) else stack.pop()) |n| {
            try io.checkCancel();
            for (n.parents) |parent| {
                const p = walk.nodes.get(OidKey.of(parent)) orelse continue;
                const d = indegree.getPtr(p) orelse continue;
                if (d.* == 0) continue;
                d.* -= 1;
                if (d.* != 1) continue;
                if (by_date) {
                    try queue.push(walk.gpa, .{ .node = p, .seq = seq });
                    seq += 1;
                } else try stack.append(walk.gpa, p);
            }
            indegree.getPtr(n).?.* = 0;
            out.appendAssumeCapacity(n);
        }
        list.deinit(walk.gpa);
        list.* = out;
    }

    /// The next commit, or `null` at the end.
    pub fn next(walk: *Walk, io: Io) Self.Error!?Commit {
        try walk.prepare(io);
        if (walk.position >= walk.ordered.items.len and !try walk.advance(io)) return null;
        try io.checkCancel();
        const commit = walk.ordered.items[walk.position];
        walk.position += 1;
        return commit;
    }

    /// How many commits the walk covers. Prepares it, and loads every one.
    pub fn count(walk: *Walk, io: Io) Self.Error!usize {
        try walk.prepare(io);
        while (try walk.advance(io)) {}
        return walk.ordered.items.len;
    }

    /// Start again from the first commit without reloading anything.
    pub fn reset(walk: *Walk) void {
        walk.position = 0;
    }

    /// Whether the prepared walk marked `oid` as reached from a hidden
    /// commit: git's `UNINTERESTING` flag, as the walk left it. A commit the
    /// walk never met is not marked.
    pub fn isHidden(walk: *const Walk, oid: Oid) bool {
        const n = walk.nodes.get(OidKey.of(oid)) orelse return false;
        return n.uninteresting;
    }
};

/// Where a walk starts and what it leaves out, in one order: a walk takes
/// commits of the same date in the order they were given.
/// `relic.repo.rev_parse.range` reads one from `git rev-list`'s arguments.
pub const Range = struct {
    pub const Error = ErrorNamespace.Error;

    /// A commit to walk from, or one `hidden` with all it reaches; `left`
    /// for the first of `<a>...<b>`.
    pub const Start = struct { oid: Oid, hidden: bool, left: bool = false };

    gpa: Allocator,
    /// The commits, in git's order.
    starts: []const Start,

    pub fn deinit(r: *Range) void {
        r.gpa.free(r.starts);
        r.* = undefined;
    }
};

/// A hashable object name, for the maps the walk keeps.
const OidKey = struct {
    kind: hash.Kind,
    bytes: [hash.max_raw_len]u8,

    fn of(oid: Oid) OidKey {
        return .{ .kind = oid.kind, .bytes = oid.bytes };
    }
};

/// A commit's parents as a walk sees them: none for a commit at a shallow
/// repository's boundary, whose parents are not in it.
pub const parentsOf = commit_mod.parentsOf;

pub const Pair = struct { a: Oid, b: Oid };
pub const Many = struct { one: Oid, others: []const Oid };
pub const Ancestry = struct { ancestor: Oid, descendant: Oid };

/// Every merge base of `a` and `b`: the common ancestors none of whose
/// descendants is also a common ancestor, newest committer date first.
///
/// This is git's walk and git's order, which matters beyond speed: when there
/// is more than one base, the order is the order a merge folds them in. Both
/// commits' ancestries are painted down together, newest date first, until
/// only commits already known to be behind a common ancestor are left; the
/// common ones found are then checked against each other and any one another
/// can reach is dropped.
///
/// The result is the caller's. An empty result means the two commits share
/// no history, which is what an unrelated-histories merge looks like.
pub fn mergeBases(gpa: Allocator, io: Io, db: *odb_mod.Odb, inputs: Pair, options: BaseOptions) Self.Error![]Oid {
    const a = inputs.a;
    const b = inputs.b;

    return mergeBasesMany(gpa, io, db, .{ .one = a, .others = &.{b} }, options);
}

pub fn isAncestor(gpa: Allocator, io: Io, db: *odb_mod.Odb, inputs: Ancestry, options: BaseOptions) Self.Error!bool {
    const ancestor = inputs.ancestor;
    const descendant = inputs.descendant;

    if (ancestor.eql(descendant)) return true;
    var reader = try commit_mod.Reader.open(io, db, options.graph);
    defer reader.deinit();
    var painter: Painter = .{ .gpa = gpa, .io = io, .reader = &reader, .virtuals = options.virtuals };
    defer painter.deinit();
    var found: std.ArrayList(Oid) = .empty;
    defer found.deinit(gpa);
    var min_generation: u64 = 0;
    if (painter.byGeneration()) {
        // A commit newer than the one it might be an ancestor of is not one.
        const generation = (try painter.load(ancestor)).generation;
        if (generation > (try painter.load(descendant)).generation) return false;
        min_generation = generation;
    }
    try painter.paintFrom(ancestor, &.{descendant}, &found, min_generation);
    return painter.flagsOf(ancestor).parent2;
}

/// The two commits `aheadBehind` compares.
pub const Compared = struct { tip: Oid, base: Oid };

/// How far two commits are apart.
pub const Distance = struct {
    /// How many commits `tip` reaches that `base` does not.
    ahead: usize,
    /// How many `base` reaches that `tip` does not.
    behind: usize,
};

/// `git rev-list --left-right --count <tip>...<base>`: how many commits
/// `inputs.tip` is ahead of `inputs.base`, and how many behind, as `git
/// status` tells a branch and its upstream.
///
/// Each side is counted past the merge bases. With the other commit hidden
/// instead, a walk stops before the mark reaches what both have, where the
/// other side's dates are old. Past the bases the walk still ends by the
/// commits' dates, as git's does, and can count one both have where a date
/// is later than those of the commits that lead to it; `for-each-ref`'s
/// `%(ahead-behind)` counts without them.
pub fn aheadBehind(gpa: Allocator, io: Io, db: *odb_mod.Odb, inputs: Compared) Self.Error!Distance {
    var apart: Distance = .{ .ahead = 0, .behind = 0 };
    if (inputs.tip.eql(inputs.base)) return apart;
    const bases = try mergeBases(gpa, io, db, .{ .a = inputs.tip, .b = inputs.base }, .{});
    defer gpa.free(bases);
    var walk: Walk = .init(gpa, db);
    defer walk.deinit();
    for (bases) |base| try walk.hide(base);
    try walk.pushLeft(inputs.tip);
    try walk.push(inputs.base);
    while (try walk.next(io)) |commit| {
        if (commit.left) apart.ahead += 1 else apart.behind += 1;
    }
    return apart;
}

/// What `reachableSubset` asks: which of `to` any of `from` reaches.
pub const Subset = struct {
    from: []const Oid,
    to: []const Oid,
    /// What a commit the walk comes to and the repository does not hold is.
    missing: Missing = .ends_line,

    pub const Missing = enum {
        /// The end of its line of history: what a push asks of a remote's
        /// refs, which may be past what is here.
        ends_line,
        /// `error.ObjectNotFound`: what is behind it is not known.
        refused,
    };
};

/// git's `get_reachable_subset`: for each of `inputs.to`, by position,
/// whether any of `inputs.from` reaches it, itself included. The ancestry
/// is walked once, newest first, until the last of `to` is met, and no
/// lower than the oldest generation among `to` when the graph gives
/// generations. The result is the caller's.
pub fn reachableSubset(gpa: Allocator, io: Io, db: *odb_mod.Odb, inputs: Subset, options: BaseOptions) Self.Error![]bool {
    const out = try gpa.alloc(bool, inputs.to.len);
    errdefer gpa.free(out);
    @memset(out, false);
    if (inputs.to.len == 0) return out;
    var reader = try commit_mod.Reader.open(io, db, options.graph);
    defer reader.deinit();
    var painter: Painter = .{ .gpa = gpa, .io = io, .reader = &reader, .virtuals = options.virtuals };
    defer painter.deinit();
    // Without generations every line is walked to its end.
    var min_generation: u64 = 0;
    if (painter.byGeneration()) {
        min_generation = Painter.infinity;
        for (inputs.to) |oid| min_generation = @min(min_generation, (try painter.load(oid)).generation);
    }
    var wanted: Oid.Map(std.ArrayList(usize)) = .empty;
    defer {
        var it = wanted.valueIterator();
        while (it.next()) |positions| positions.deinit(gpa);
        wanted.deinit(gpa);
    }
    for (inputs.to, 0..) |oid, i| {
        const gop = try wanted.getOrPut(gpa, oid);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(gpa, i);
    }
    var left = wanted.count();
    var seen: Oid.Set = .empty;
    defer seen.deinit(gpa);
    // The commits met whose parents are still to be walked to.
    var queue: std.PriorityQueue(Painter.Queued, void, Painter.byGenerationThenDate) = .empty;
    defer queue.deinit(gpa);
    var order: u64 = 0;
    var met: std.ArrayList(Oid) = .empty;
    defer met.deinit(gpa);
    try met.appendSlice(gpa, inputs.from);
    while (true) {
        while (met.pop()) |oid| {
            try io.checkCancel();
            if ((try seen.getOrPut(gpa, oid)).found_existing) continue;
            if (wanted.get(oid)) |positions| {
                for (positions.items) |i| out[i] = true;
                left -= 1;
                if (left == 0) return out;
            }
            if (inputs.missing == .ends_line and !try db.exists(io, oid)) continue;
            const item = painter.queued(oid, order) catch |err| switch (err) {
                error.NotACommit => continue,
                else => |e| return e,
            };
            if (item.generation < min_generation) continue;
            order += 1;
            try queue.push(gpa, item);
        }
        const next = queue.pop() orelse return out;
        try met.appendSlice(gpa, (try painter.load(next.oid)).parents);
    }
}

/// What else a merge-base computation may read from.
pub const BaseOptions = struct {
    /// Whether parents and dates may come from the database's commit-graph,
    /// for the commits it holds. The answer does not change.
    graph: GraphUse = .database,
    /// Commits that exist only for the length of the computation.
    virtuals: []const Virtual = &.{},
};

/// A commit that exists only for the length of a computation: a recursive
/// merge's merged base, whose parents are the two bases it merged and whose
/// date is git's zero.
pub const Virtual = struct {
    oid: Oid,
    parents: []const Oid,
};

/// git's `get_merge_bases_many`: the merge bases of `inputs.one` and the
/// commit an octopus merge of all of `inputs.others` would be -- every
/// common ancestor of `one` and any of `others` that no other one reaches --
/// newest first, commits read as `options` says. The result is the caller's.
pub fn mergeBasesMany(gpa: Allocator, io: Io, db: *odb_mod.Odb, inputs: Many, options: BaseOptions) Self.Error![]Oid {
    const a = inputs.one;
    const twos = inputs.others;

    for (twos) |b| if (a.eql(b)) {
        const out = try gpa.alloc(Oid, 1);
        out[0] = a;
        return out;
    };
    var reader = try commit_mod.Reader.open(io, db, options.graph);
    defer reader.deinit();
    var painter: Painter = .{ .gpa = gpa, .io = io, .reader = &reader, .virtuals = options.virtuals };
    defer painter.deinit();

    var found: std.ArrayList(Oid) = .empty;
    defer found.deinit(gpa);
    try painter.paint(a, twos, &found);

    var candidates: std.ArrayList(Oid) = .empty;
    errdefer candidates.deinit(gpa);
    for (found.items) |oid| {
        if (!painter.flagsOf(oid).stale) try candidates.append(gpa, oid);
    }
    if (candidates.items.len <= 1) return candidates.toOwnedSlice(gpa);

    // More than one: keep only those no other one reaches.
    const redundant = try painter.reachedByOthers(candidates.items);
    defer gpa.free(redundant);
    var kept: std.ArrayList(Oid) = .empty;
    errdefer kept.deinit(gpa);
    for (candidates.items, redundant) |oid, is_redundant| {
        if (!is_redundant) try painter.insertByDate(&kept, oid);
    }
    candidates.deinit(gpa);
    return kept.toOwnedSlice(gpa);
}

/// git's `merge-base --octopus --all`: what every one of `commits` has in
/// common, for a merge of them all at once -- the merge bases of the second
/// with the first, then of the third with each of those, and so on, without
/// any one another reaches, in git's order. The result is the caller's:
/// empty where they share no history, and where none is given.
pub fn mergeBasesOctopus(gpa: Allocator, io: Io, db: *odb_mod.Odb, commits: []const Oid, options: BaseOptions) Self.Error![]Oid {
    if (commits.len == 0) return gpa.alloc(Oid, 0);
    var common: std.ArrayList(Oid) = .empty;
    defer common.deinit(gpa);
    try common.append(gpa, commits[0]);
    for (commits[1..]) |commit| {
        var next: std.ArrayList(Oid) = .empty;
        errdefer next.deinit(gpa);
        for (common.items) |before| {
            const bases = try mergeBases(gpa, io, db, .{ .a = commit, .b = before }, options);
            defer gpa.free(bases);
            try next.appendSlice(gpa, bases);
        }
        common.deinit(gpa);
        common = next;
    }
    return independent(gpa, io, db, common.items, options);
}

/// git's `merge-base --independent`, its `reduce_heads`: the ones of
/// `commits` that no other of them reaches, each once, in the order given.
/// The result is the caller's.
pub fn independent(gpa: Allocator, io: Io, db: *odb_mod.Odb, commits: []const Oid, options: BaseOptions) Self.Error![]Oid {
    var each: Oid.Set = .empty;
    defer each.deinit(gpa);
    var kept: std.ArrayList(Oid) = .empty;
    errdefer kept.deinit(gpa);
    for (commits) |oid| {
        if (!(try each.getOrPut(gpa, oid)).found_existing) try kept.append(gpa, oid);
    }
    var reader = try commit_mod.Reader.open(io, db, options.graph);
    defer reader.deinit();
    var painter: Painter = .{ .gpa = gpa, .io = io, .reader = &reader, .virtuals = options.virtuals };
    defer painter.deinit();
    // One alone is read too: what is no commit is none of the answer.
    if (kept.items.len == 1) _ = try painter.load(kept.items[0]);
    const redundant = try painter.reachedByOthers(kept.items);
    defer gpa.free(redundant);
    var n: usize = 0;
    for (redundant, 0..) |is_redundant, i| {
        if (is_redundant) continue;
        kept.items[n] = kept.items[i];
        n += 1;
    }
    kept.shrinkRetainingCapacity(n);
    return kept.toOwnedSlice(gpa);
}

/// git's `paint_down_to_common`, with the commits it has read kept for the
/// next paint.
const Painter = struct {
    gpa: Allocator,
    io: Io,
    reader: *const commit_mod.Reader,
    virtuals: []const Virtual = &.{},
    commits: std.AutoHashMapUnmanaged(OidKey, Loaded) = .empty,
    flags: std.AutoHashMapUnmanaged(OidKey, Flags) = .empty,
    /// How many entries in the queue are not stale, and how many of each
    /// commit's are: git scans its queue for one, which on a wide history
    /// is the whole cost of the walk.
    nonstale: usize = 0,
    queued_nonstale: std.AutoHashMapUnmanaged(OidKey, u32) = .empty,

    const Flags = packed struct { parent1: bool = false, parent2: bool = false, stale: bool = false, result: bool = false };
    const Loaded = struct { parents: []const Oid, time: i64, generation: u64 = infinity };
    const Queued = struct { oid: Oid, time: i64, generation: u64, order: u64 };
    /// git's `GENERATION_NUMBER_INFINITY`: a commit the graph does not hold.
    const infinity: u64 = std.math.maxInt(u64);

    /// Whether the queue goes by generation first, as git's does when the
    /// graph carries corrected commit dates.
    fn byGeneration(p: *const Painter) bool {
        return p.reader.hasGenerations();
    }

    fn deinit(p: *Painter) void {
        var it = p.commits.valueIterator();
        while (it.next()) |loaded| p.gpa.free(loaded.parents);
        p.commits.deinit(p.gpa);
        p.flags.deinit(p.gpa);
        p.queued_nonstale.deinit(p.gpa);
        p.* = undefined;
    }

    fn clear(p: *Painter) void {
        p.flags.clearRetainingCapacity();
        p.queued_nonstale.clearRetainingCapacity();
        p.nonstale = 0;
    }

    fn enqueue(p: *Painter, queue: anytype, item: Queued) Error!void {
        try queue.push(p.gpa, item);
        if (!p.flagsOf(item.oid).stale) {
            const slot = try p.queued_nonstale.getOrPut(p.gpa, OidKey.of(item.oid));
            if (!slot.found_existing) slot.value_ptr.* = 0;
            slot.value_ptr.* += 1;
            p.nonstale += 1;
        }
    }

    fn dequeued(p: *Painter, oid: Oid) void {
        if (p.flagsOf(oid).stale) return;
        const slot = p.queued_nonstale.getPtr(OidKey.of(oid)) orelse return;
        if (slot.* == 0) return;
        slot.* -= 1;
        p.nonstale -= 1;
    }

    fn flagsOf(p: *const Painter, oid: Oid) Flags {
        return p.flags.get(OidKey.of(oid)) orelse .{};
    }

    fn load(p: *Painter, oid: Oid) Error!Loaded {
        if (p.commits.get(OidKey.of(oid))) |loaded| return loaded;
        for (p.virtuals) |v| {
            if (!v.oid.eql(oid)) continue;
            const loaded: Loaded = .{ .parents = try p.gpa.dupe(Oid, v.parents), .time = 0 };
            errdefer p.gpa.free(loaded.parents);
            try p.commits.put(p.gpa, OidKey.of(oid), loaded);
            return loaded;
        }
        const followed = try p.reader.read(p.gpa, p.io, oid);
        const loaded: Loaded = .{ .parents = followed.parents, .time = followed.time, .generation = followed.generation orelse infinity };
        errdefer p.gpa.free(loaded.parents);
        try p.commits.put(p.gpa, OidKey.of(oid), loaded);
        return loaded;
    }

    /// git's `remove_redundant`: for each of `commits`, no two of them the
    /// same, whether another of them reaches it. The result is the caller's.
    fn reachedByOthers(p: *Painter, commits: []const Oid) Error![]bool {
        const redundant = try p.gpa.alloc(bool, commits.len);
        errdefer p.gpa.free(redundant);
        @memset(redundant, false);
        var others: std.ArrayList(Oid) = .empty;
        defer others.deinit(p.gpa);
        var positions: std.ArrayList(usize) = .empty;
        defer positions.deinit(p.gpa);
        var ignored: std.ArrayList(Oid) = .empty;
        defer ignored.deinit(p.gpa);
        for (commits, 0..) |one, i| {
            if (redundant[i]) continue;
            others.clearRetainingCapacity();
            positions.clearRetainingCapacity();
            ignored.clearRetainingCapacity();
            // Below the oldest of them none reaches another.
            var min_generation: u64 = if (p.byGeneration()) (try p.load(one)).generation else 0;
            for (commits, 0..) |other, j| {
                if (i == j or redundant[j]) continue;
                try others.append(p.gpa, other);
                try positions.append(p.gpa, j);
                if (p.byGeneration()) min_generation = @min(min_generation, (try p.load(other)).generation);
            }
            if (others.items.len == 0) break;
            p.clear();
            try p.paintFrom(one, others.items, &ignored, min_generation);
            if (p.flagsOf(one).parent2) redundant[i] = true;
            for (others.items, positions.items) |other, j| {
                if (p.flagsOf(other).parent1) redundant[j] = true;
            }
        }
        return redundant;
    }

    /// `commit_list_insert_by_date`: before the first one that is older, so
    /// a commit goes after those of the same date.
    fn insertByDate(p: *Painter, list: *std.ArrayList(Oid), oid: Oid) Error!void {
        const time = (try p.load(oid)).time;
        var at: usize = 0;
        while (at < list.items.len) : (at += 1) {
            if ((try p.load(list.items[at])).time < time) break;
        }
        try list.insert(p.gpa, at, oid);
    }

    /// `compare_commits_by_gen_then_commit_date`.
    fn byGenerationThenDate(_: void, x: Queued, y: Queued) std.math.Order {
        if (x.generation != y.generation) return std.math.order(y.generation, x.generation);
        if (x.time != y.time) return std.math.order(y.time, x.time);
        return std.math.order(x.order, y.order);
    }

    fn queued(p: *Painter, oid: Oid, order: u64) Error!Queued {
        const loaded = try p.load(oid);
        return .{ .oid = oid, .time = loaded.time, .generation = if (p.byGeneration()) loaded.generation else 0, .order = order };
    }

    /// Paint `one` and `twos` down, collecting every commit both reach first
    /// into `result` by date.
    fn paint(p: *Painter, one: Oid, twos: []const Oid, result: *std.ArrayList(Oid)) Error!void {
        return p.paintFrom(one, twos, result, 0);
    }

    /// `paint_down_to_common`, stopping below `min_generation`.
    fn paintFrom(p: *Painter, one: Oid, twos: []const Oid, result: *std.ArrayList(Oid), min_generation: u64) Error!void {
        var queue: std.PriorityQueue(Queued, void, byGenerationThenDate) = .empty;
        defer queue.deinit(p.gpa);
        var order: u64 = 0;

        try p.mark(one, .{ .parent1 = true });
        try p.enqueue(&queue, try p.queued(one, order));
        order += 1;
        for (twos) |two| {
            try p.mark(two, .{ .parent2 = true });
            try p.enqueue(&queue, try p.queued(two, order));
            order += 1;
        }

        while (p.nonstale != 0) {
            try p.io.checkCancel();
            const item = queue.pop().?;
            p.dequeued(item.oid);
            if (p.byGeneration() and item.generation < min_generation) break;
            var flags = p.flagsOf(item.oid);
            flags.result = false;
            if (flags.parent1 and flags.parent2 and !flags.stale) {
                var own = p.flagsOf(item.oid);
                if (!own.result) {
                    own.result = true;
                    try p.flags.put(p.gpa, OidKey.of(item.oid), own);
                    try p.insertByDate(result, item.oid);
                }
                flags.stale = true;
            }
            const loaded = try p.load(item.oid);
            for (loaded.parents) |parent| {
                const have = p.flagsOf(parent);
                if ((!flags.parent1 or have.parent1) and (!flags.parent2 or have.parent2) and
                    (!flags.stale or have.stale)) continue;
                try p.mark(parent, flags);
                try p.enqueue(&queue, try p.queued(parent, order));
                order += 1;
            }
        }
    }

    fn mark(p: *Painter, oid: Oid, add: Flags) Error!void {
        const gop = try p.flags.getOrPut(p.gpa, OidKey.of(oid));
        if (!gop.found_existing) gop.value_ptr.* = .{};
        if (add.stale and !gop.value_ptr.stale) {
            // Its queued entries stop counting.
            if (p.queued_nonstale.getPtr(OidKey.of(oid))) |n| {
                p.nonstale -= n.*;
                n.* = 0;
            }
        }
        gop.value_ptr.parent1 = gop.value_ptr.parent1 or add.parent1;
        gop.value_ptr.parent2 = gop.value_ptr.parent2 or add.parent2;
        gop.value_ptr.stale = gop.value_ptr.stale or add.stale;
    }
};

/// The first merge base of `a` and `b`, or `null` when they share no
/// history.
pub fn mergeBase(gpa: Allocator, io: Io, db: *odb_mod.Odb, a: Oid, b: Oid) Self.Error!?Oid {
    const bases = try mergeBases(gpa, io, db, .{ .a = a, .b = b }, .{});
    defer gpa.free(bases);
    if (bases.len == 0) return null;
    return bases[0];
}

test "ancestry reports a missing commit instead of a negative answer" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "objects/pack");
    const objects = try tmp.dir.openDir(io, "objects", .{ .iterate = true });
    defer objects.close(io);
    var db = try odb_mod.Odb.openAt(gpa, io, objects, .sha1, .{});
    defer db.deinit(io);

    const ancestor = try Oid.parse(.sha1, &@as([40]u8, @splat('1')));
    const missing = try Oid.parse(.sha1, &@as([40]u8, @splat('2')));
    try expect.failure(error.ObjectNotFound, isAncestor(gpa, io, &db, .{ .ancestor = ancestor, .descendant = missing }, .{}));
}

const testgit = @import("../testing/git.zig");
const decimal = @import("../text.zig").decimal;

test "first-parent walks and merge bases of many are git's" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var env = try testgit.datedEnv(gpa, 1_700_000_000);
    defer env.deinit();
    repo.environ = &env;
    const steps = [_][]const []const u8{
        &.{ "commit", "-q", "--allow-empty", "-m", "root" },
        &.{ "checkout", "-q", "-b", "side" },
        &.{ "commit", "-q", "--allow-empty", "-m", "s1" },
        &.{ "checkout", "-q", "-b", "third", "main" },
        &.{ "commit", "-q", "--allow-empty", "-m", "t1" },
        &.{ "checkout", "-q", "main" },
        &.{ "commit", "-q", "--allow-empty", "-m", "m1" },
        &.{ "merge", "-q", "--no-ff", "-m", "m2", "side" },
        &.{ "checkout", "-q", "side" },
        &.{ "commit", "-q", "--allow-empty", "-m", "s2" },
        &.{ "merge", "-q", "--no-ff", "-m", "s3", "third" },
        &.{ "checkout", "-q", "main" },
        &.{ "commit", "-q", "--allow-empty", "-m", "m3" },
        &.{ "merge", "-q", "--no-ff", "-m", "m4", "side" },
    };
    for (steps, 0..) |step, i| {
        try testgit.setDate(&env, 1_700_000_000 + @as(i64, @intCast(i)) * 60);
        try repo.exec(io, step);
    }
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try odb_mod.Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);
    const resolve = struct {
        fn f(i: Io, r: *testgit.Repo, name: []const u8) !Oid {
            const text = try r.line(i, &.{ "rev-parse", name });
            defer r.gpa.free(text);
            return Oid.parse(.sha1, text);
        }
    }.f;

    for ([_][]const []const u8{ &.{"main"}, &.{ "main", "^side~1" }, &.{ "main", "^third" }, &.{ "side", "^main~2" } }) |revs| {
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(gpa);
        try args.appendSlice(gpa, &.{ "rev-list", "--first-parent" });
        try args.appendSlice(gpa, revs);
        const expected = try repo.run(io, args.items);
        defer gpa.free(expected);
        var walk: Walk = .init(gpa, &db);
        defer walk.deinit();
        walk.first_parent = true;
        for (revs) |rev| {
            if (rev[0] == '^') try walk.hide(try resolve(io, &repo, rev[1..])) else try walk.push(try resolve(io, &repo, rev));
        }
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(gpa);
        while (try walk.next(io)) |c| try got.print(gpa, "{f}\n", .{c.oid});
        try std.testing.expectEqualStrings(expected, got.items);
    }

    for ([_][]const []const u8{ &.{ "main~1", "side", "third" }, &.{ "third", "main~2", "side~1" }, &.{ "side~1", "third", "main~3" } }) |revs| {
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(gpa);
        try args.appendSlice(gpa, &.{ "merge-base", "--all" });
        try args.appendSlice(gpa, revs);
        const expected = try repo.run(io, args.items);
        defer gpa.free(expected);
        var twos: [2]Oid = undefined;
        for (revs[1..], &twos) |rev, *o| o.* = try resolve(io, &repo, rev);
        const bases = try mergeBasesMany(gpa, io, &db, .{ .one = try resolve(io, &repo, revs[0]), .others = &twos }, .{});
        defer gpa.free(bases);
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(gpa);
        for (bases) |oid| try got.print(gpa, "{f}\n", .{oid});
        try std.testing.expectEqualStrings(expected, got.items);
    }
}

test "a hidden commit marks its first parents alone under --exclude-first-parent-only, and stops at one already seen as git 2.56 does" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    // h merges q into p; w is on q. With p wanted too, h's first parent is
    // seen when h is walked: git 2.56 goes no further, where 2.55 went on
    // to q and hid it.
    const stream =
        \\commit refs/heads/r
        \\mark :1
        \\committer C <c@example.com> 1700000000 +0000
        \\data 1
        \\r
        \\commit refs/heads/q
        \\mark :2
        \\committer C <c@example.com> 1700000060 +0000
        \\data 1
        \\q
        \\from :1
        \\commit refs/heads/p
        \\mark :3
        \\committer C <c@example.com> 1700000120 +0000
        \\data 1
        \\p
        \\from :1
        \\commit refs/heads/h
        \\mark :4
        \\committer C <c@example.com> 1700000180 +0000
        \\data 1
        \\h
        \\from :3
        \\merge :2
        \\commit refs/heads/w
        \\mark :5
        \\committer C <c@example.com> 1700000240 +0000
        \\data 1
        \\w
        \\from :2
        \\
    ;
    const imported = try repo.runInput(io, &.{ "fast-import", "--quiet" }, stream);
    gpa.free(imported);
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try odb_mod.Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);
    const queries = [_][]const []const u8{
        &.{ "--exclude-first-parent-only", "w", "p", "^h" },
        &.{ "--exclude-first-parent-only", "w", "^h" },
        &.{ "--exclude-first-parent-only", "--topo-order", "w", "p", "^h" },
        &.{ "w", "p", "^h" },
    };
    var branches = try Branches.read(gpa, io, &repo);
    defer branches.deinit(gpa);
    for (queries) |q| try expectWalkLikeRevList(gpa, io, &repo, &db, &branches, q);
}

test "merge bases are git's, in git's order, through a criss-cross" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var env = try testgit.datedEnv(gpa, 1_700_000_000);
    defer env.deinit();
    repo.environ = &env;

    // Two branches that merge each other, twice, so that the tips have two
    // merge bases; the dates are fixed so the order is too.
    const steps = [_][]const []const u8{
        &.{ "commit", "-q", "--allow-empty", "-m", "root" },
        &.{ "checkout", "-q", "-b", "side" },
        &.{ "commit", "-q", "--allow-empty", "-m", "s1" },
        &.{ "checkout", "-q", "main" },
        &.{ "commit", "-q", "--allow-empty", "-m", "m1" },
        &.{ "branch", "m1" },
        &.{ "merge", "-q", "--no-ff", "-m", "m2", "side" },
        &.{ "checkout", "-q", "side" },
        &.{ "merge", "-q", "--no-ff", "-m", "s2", "m1" },
        &.{ "commit", "-q", "--allow-empty", "-m", "s3" },
        &.{ "checkout", "-q", "main" },
        &.{ "commit", "-q", "--allow-empty", "-m", "m3" },
    };
    for (steps, 0..) |step, i| {
        try testgit.setDate(&env, 1_700_000_000 + @as(i64, @intCast(i)) * 60);
        try repo.exec(io, step);
    }
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try odb_mod.Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);

    for ([_][2][]const u8{ .{ "main", "side" }, .{ "side", "main" }, .{ "main", "m1" }, .{ "m1", "side" }, .{ "main", "main" } }) |pair| {
        const expected = try repo.run(io, &.{ "merge-base", "--all", pair[0], pair[1] });
        defer gpa.free(expected);
        const a_text = try repo.line(io, &.{ "rev-parse", pair[0] });
        defer gpa.free(a_text);
        const b_text = try repo.line(io, &.{ "rev-parse", pair[1] });
        defer gpa.free(b_text);
        const bases = try mergeBases(gpa, io, &db, .{ .a = try Oid.parse(.sha1, a_text), .b = try Oid.parse(.sha1, b_text) }, .{});
        defer gpa.free(bases);
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(gpa);
        for (bases) |oid| {
            var hex: [hash.max_hex_len]u8 = undefined;
            try got.appendSlice(gpa, oid.hex(&hex));
            try got.append(gpa, '\n');
        }
        try std.testing.expectEqualStrings(expected, got.items);
    }
}

/// A fast-import stream for a random history: `branches` lines of work,
/// merges between them, and committer dates that tie and run backwards.
fn randomHistory(gpa: Allocator, random: std.Random, commits: usize, branches: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const tips = try gpa.alloc(usize, branches);
    defer gpa.free(tips);
    @memset(tips, 0);
    var date: i64 = 1_700_000_000;
    for (1..commits + 1) |mark| {
        const b = random.uintLessThan(usize, branches);
        switch (random.uintLessThan(u8, 10)) {
            0 => {}, // the same second as the last commit
            1 => date -= @as(i64, random.uintLessThan(u32, 5000)), // a clock behind
            else => date += @as(i64, random.uintLessThan(u32, 600)),
        }
        try out.print(gpa, "commit refs/heads/b{d}\nmark :{d}\ncommitter C <c@example.com> {d} +0000\ndata 3\nc{d}\n", .{ b, mark, date, mark % 10 });
        if (tips[b] != 0) try out.print(gpa, "from :{d}\n", .{tips[b]});
        const other = random.uintLessThan(usize, branches);
        if (other != b and tips[other] != 0 and tips[b] != 0 and random.uintLessThan(u8, 4) == 0) {
            try out.print(gpa, "merge :{d}\n", .{tips[other]});
        }
        try out.appendSlice(gpa, "deleteall\n\n");
        tips[b] = mark;
    }
    return out.toOwnedSlice(gpa);
}

/// The branches of a test's repository by their short names, as git's
/// `for-each-ref` lists them: what `rev-parse <name>` resolves each to, where
/// no other ref has the name, from one process of git's.
const Branches = struct {
    names: std.array_hash_map.String(Oid) = .empty,
    listing: []u8,

    fn read(gpa: Allocator, io: Io, repo: *testgit.Repo) !Branches {
        var branches: Branches = .{ .listing = try repo.run(io, &.{ "for-each-ref", "--format=%(refname:lstrip=2) %(objectname)", "refs/heads/" }) };
        errdefer branches.deinit(gpa);
        var lines = std.mem.tokenizeScalar(u8, branches.listing, '\n');
        while (lines.next()) |line| {
            const space = std.mem.findScalar(u8, line, ' ') orelse return error.TestUnexpectedResult;
            try branches.names.put(gpa, line[0..space], try Oid.parse(.sha1, line[space + 1 ..]));
        }
        return branches;
    }

    fn deinit(b: *Branches, gpa: Allocator) void {
        b.names.deinit(gpa);
        gpa.free(b.listing);
    }
};

fn expectWalkLikeRevList(gpa: Allocator, io: Io, repo: *testgit.Repo, db: *odb_mod.Odb, branches: *const Branches, args: []const []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    // git's answer from the commits themselves, whatever graph is there.
    try argv.appendSlice(gpa, &.{ "-c", "core.commitGraph=false", "rev-list" });
    try argv.appendSlice(gpa, args);
    const expected = try repo.run(io, argv.items);
    defer gpa.free(expected);
    for (std.enums.values(GraphUse)) |graph| try expectWalkGives(gpa, io, db, branches, args, graph, expected);
}

/// The walk `args` ask for, its commits read as `graph` says, gives `expected`.
fn expectWalkGives(gpa: Allocator, io: Io, db: *odb_mod.Odb, branches: *const Branches, args: []const []const u8, graph: GraphUse, expected: []const u8) !void {
    var walk: Walk = .init(gpa, db);
    defer walk.deinit();
    walk.graph = graph;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--topo-order")) {
            walk.sort = .topological;
            continue;
        }
        if (std.mem.eql(u8, arg, "--date-order")) {
            walk.sort = .date_order;
            continue;
        }
        if (std.mem.eql(u8, arg, "--reverse")) {
            walk.reverse = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--first-parent")) {
            walk.first_parent = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--exclude-first-parent-only")) {
            walk.exclude_first_parent_only = true;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--max-age=")) {
            walk.max_age = decimal.digits(i64, arg["--max-age=".len..]).?;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--min-age=")) {
            walk.min_age = decimal.digits(i64, arg["--min-age=".len..]).?;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--since-as-filter=@")) {
            walk.max_age_as_filter = decimal.digits(i64, arg["--since-as-filter=@".len..]).?;
            continue;
        }
        const hidden = arg[0] == '^';
        const name = if (hidden) arg[1..] else arg;
        const oid = branches.names.get(name) orelse return error.TestUnexpectedResult;
        if (hidden) try walk.hide(oid) else try walk.push(oid);
    }
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    var hex: [hash.max_hex_len]u8 = undefined;
    while (try walk.next(io)) |commit| {
        try got.appendSlice(gpa, commit.oid.hex(&hex));
        try got.append(gpa, '\n');
    }
    std.testing.expectEqualStrings(expected, got.items) catch |err| {
        std.log.err("rev-list {any} differs, commits read from {t}", .{ args, graph });
        return err;
    };
}

fn checkWalkLikeRevList(seed: u64) !void {
    if (seed >= walk_seeds) return error.SkipZigTest;
    try walkLikeRevList(std.testing.allocator, std.testing.io, seed);
}

test "a walk comes out in git rev-list's order: by date with its ties, hidden commits, topological, reversed: seed 0" {
    try checkWalkLikeRevList(0);
}

test "a walk comes out in git rev-list's order: by date with its ties, hidden commits, topological, reversed: seed 1" {
    try checkWalkLikeRevList(1);
}

test "a walk comes out in git rev-list's order: by date with its ties, hidden commits, topological, reversed: seed 2" {
    try checkWalkLikeRevList(2);
}

test "a walk comes out in git rev-list's order: by date with its ties, hidden commits, topological, reversed: seed 3" {
    try checkWalkLikeRevList(3);
}

test "a walk comes out in git rev-list's order: by date with its ties, hidden commits, topological, reversed: seed 4" {
    try checkWalkLikeRevList(4);
}

test "a walk comes out in git rev-list's order: by date with its ties, hidden commits, topological, reversed: seed 5" {
    try checkWalkLikeRevList(5);
}

test "a walk comes out in git rev-list's order: by date with its ties, hidden commits, topological, reversed: seed 6" {
    try checkWalkLikeRevList(6);
}

test "a walk comes out in git rev-list's order: by date with its ties, hidden commits, topological, reversed: seed 7" {
    try checkWalkLikeRevList(7);
}

const walk_seeds = testgit.corpusCases(8);

fn walkLikeRevList(gpa: Allocator, io: Io, seed: u64) !void {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var prng: std.Random.DefaultPrng = .init(seed);
    const stream = try randomHistory(gpa, prng.random(), 600, 2 + @as(usize, @intCast(seed % 5)));
    defer gpa.free(stream);
    const imported = try repo.runInput(io, &.{ "fast-import", "--quiet" }, stream);
    gpa.free(imported);

    // Every query below is asked of the objects and of a commit-graph with
    // corrected dates.
    try repo.exec(io, &.{ "commit-graph", "write", "--reachable" });

    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try odb_mod.Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);

    const queries = [_][]const []const u8{
        &.{"b0"},
        &.{ "b0", "b1" },
        &.{ "b1", "^b2" },
        &.{ "^b0", "b3", "b2" },
        &.{ "--topo-order", "b0", "b1", "b2", "b3" },
        &.{ "--topo-order", "b2", "^b1" },
        &.{ "--reverse", "b3", "^b0" },
        &.{ "--topo-order", "--reverse", "b1" },
        &.{ "--date-order", "b0", "b1", "b2", "b3" },
        &.{ "--date-order", "--reverse", "b3", "^b1" },
        &.{ "--exclude-first-parent-only", "b0", "^b1" },
        &.{ "--exclude-first-parent-only", "b1", "b2", "^b0", "^b3" },
        &.{ "--exclude-first-parent-only", "--topo-order", "b2", "b3", "^b0" },
        &.{ "--exclude-first-parent-only", "--first-parent", "b3", "^b2" },
        // Dates through the middle of the history, its clock going back
        // now and then.
        &.{ "--max-age=1700040000", "b0", "b1", "b2", "b3" },
        &.{ "--max-age=1700040000", "b1", "^b2" },
        &.{ "--max-age=1700040000", "--topo-order", "b0", "b1", "b2" },
        &.{ "--min-age=1700060000", "b0", "b1", "b2", "b3" },
        &.{ "--min-age=1700060000", "--max-age=1700020000", "b0", "b3", "^b1" },
        &.{ "--since-as-filter=@1700040000", "b0", "b1", "b2", "b3" },
        &.{ "--since-as-filter=@1700040000", "--min-age=1700070000", "--date-order", "b2", "b3" },
    };
    var branches = try Branches.read(gpa, io, &repo);
    defer branches.deinit(gpa);
    for (queries) |q| {
        // A branch this seed has no commit on is not a query.
        var known = true;
        for (q) |arg| {
            if (arg[0] == '-') continue;
            const name = if (arg[0] == '^') arg[1..] else arg;
            if (!branches.names.contains(name)) known = false;
        }
        if (known) try expectWalkLikeRevList(gpa, io, &repo, &db, &branches, q);
    }

    // Merge bases and ancestry, against git's.
    const names = [_][]const u8{ "b0", "b1", "b2", "b3", "b4", "b5" };
    for (names) |x| {
        for (names) |y| {
            repo.report_failures = false;
            defer repo.report_failures = true;
            // A history the seed made without either branch has no pair.
            const xo = branches.names.get(x) orelse continue;
            const yo = branches.names.get(y) orelse continue;
            const expected = try repo.answer(io, &.{ "merge-base", "--all", x, y }, "", &.{ 0, 1 });
            defer gpa.free(expected);
            // git's answer, the same whichever way this package reads the
            // history.
            const ancestor = if (repo.exec(io, &.{ "merge-base", "--is-ancestor", x, y })) |_| true else |_| false;
            for (std.enums.values(GraphUse)) |graph| {
                const bases = try mergeBases(gpa, io, &db, .{ .a = xo, .b = yo }, .{ .graph = graph });
                defer gpa.free(bases);
                var got: std.ArrayList(u8) = .empty;
                defer got.deinit(gpa);
                var hex: [hash.max_hex_len]u8 = undefined;
                for (bases) |b| {
                    try got.appendSlice(gpa, b.hex(&hex));
                    try got.append(gpa, '\n');
                }
                try std.testing.expectEqualStrings(expected, got.items);
                try expect.equal(ancestor, try isAncestor(gpa, io, &db, .{ .ancestor = xo, .descendant = yo }, .{ .graph = graph }));
            }
        }
    }
}

test "every walk and merge base answers the same with the graph and without it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var prng: std.Random.DefaultPrng = .init(32);
    // Few enough for each commit to be a file of its own.
    const stream = try randomHistory(gpa, prng.random(), 40, 4);
    defer gpa.free(stream);
    gpa.free(try repo.runInput(io, &.{ "fast-import", "--quiet" }, stream));
    try repo.exec(io, &.{ "commit-graph", "write", "--reachable" });
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try odb_mod.Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);
    var branches = try Branches.read(gpa, io, &repo);
    defer branches.deinit(gpa);
    const tips = branches.names.values();

    for (std.enums.values(Sort)) |sort| for ([_]bool{ false, true }) |first_parent| for (tips) |tip| for (tips) |hidden| {
        var with: Walk = .init(gpa, &db);
        defer with.deinit();
        var without: Walk = .init(gpa, &db);
        defer without.deinit();
        without.graph = .none;
        for ([_]*Walk{ &with, &without }) |walk| {
            walk.sort = sort;
            walk.first_parent = first_parent;
            try walk.push(tip);
            // A tip with itself is its whole history.
            if (!hidden.eql(tip)) try walk.hide(hidden);
        }
        while (try without.next(io)) |read| {
            const given = (try with.next(io)) orelse return error.TestUnexpectedResult;
            try std.testing.expect(given.oid.eql(read.oid));
            try std.testing.expect(given.tree.eql(read.tree));
            try expect.equal(read.time, given.time);
            try expect.equal(read.parents.len, given.parents.len);
            for (read.parents, given.parents) |a, b| try std.testing.expect(a.eql(b));
        }
        try std.testing.expect(try with.next(io) == null);
    };
    for (tips) |a| {
        for (tips) |b| {
            const read = try mergeBases(gpa, io, &db, .{ .a = a, .b = b }, .{ .graph = .none });
            defer gpa.free(read);
            const given = try mergeBases(gpa, io, &db, .{ .a = a, .b = b }, .{});
            defer gpa.free(given);
            try expect.equal(read.len, given.len);
            for (read, given) |x, y| try std.testing.expect(x.eql(y));
            const pair: Ancestry = .{ .ancestor = a, .descendant = b };
            try expect.equal(try isAncestor(gpa, io, &db, pair, .{ .graph = .none }), try isAncestor(gpa, io, &db, pair, .{}));
        }
        const read = try reachableSubset(gpa, io, &db, .{ .from = &.{a}, .to = tips }, .{ .graph = .none });
        defer gpa.free(read);
        const given = try reachableSubset(gpa, io, &db, .{ .from = &.{a}, .to = tips }, .{});
        defer gpa.free(given);
        try expect.equalSlices(bool, read, given);
    }

    // Which of the two was read shows once a commit's object is gone: git
    // walks on through the graph, and `none` asks for the object.
    const tip = branches.names.get("b0").?;
    const missing = try repo.line(io, &.{ "rev-parse", "b0~1" });
    defer gpa.free(missing);
    var path_buf: [64]u8 = undefined;
    try repo.dir.deleteFile(io, try std.mem.print(&path_buf, ".git/objects/{s}/{s}", .{ missing[0..2], missing[2..] }));
    const counted = try repo.line(io, &.{ "rev-list", "--count", "b0" });
    defer gpa.free(counted);
    for (std.enums.values(GraphUse)) |graph| {
        var walk: Walk = .init(gpa, &db);
        defer walk.deinit();
        walk.graph = graph;
        try walk.push(tip);
        const pair: Ancestry = .{ .ancestor = try Oid.parse(.sha1, missing), .descendant = tip };
        switch (graph) {
            .database => {
                try expect.equal(decimal.digits(usize, counted).?, try walk.count(io));
                try std.testing.expect(try isAncestor(gpa, io, &db, pair, .{ .graph = graph }));
            },
            .none => {
                try expect.failure(error.ObjectNotFound, walk.count(io));
                try expect.failure(error.ObjectNotFound, isAncestor(gpa, io, &db, pair, .{ .graph = graph }));
            },
        }
    }
}

test "a wanted commit found in the queue is asked again before the queue is, until it is taken or hidden" {
    var hidden: Walk.Node = .{ .oid = .zero(.sha1), .uninteresting = true };
    var wanted: Walk.Node = .{ .oid = .zero(.sha1) };
    const queue = [_]Walk.Queued{ .{ .node = &hidden, .seq = 0 }, .{ .node = &wanted, .seq = 1 } };
    var interesting: Walk.Interesting = .{};
    try std.testing.expect(interesting.queued(&queue));
    // Nothing is looked through to answer again.
    try std.testing.expect(interesting.queued(&.{}));
    interesting.taken(&hidden);
    try std.testing.expect(interesting.queued(&.{}));
    interesting.taken(&wanted);
    try std.testing.expect(!interesting.queued(queue[0..1]));
    try std.testing.expect(interesting.queued(&queue));
    wanted.uninteresting = true;
    try std.testing.expect(!interesting.queued(&queue));
}
