//! The index's names as `core.ignoreCase` compares them, ASCII letters
//! folded: git's name hash (`name-hash.c`), which holds each entry's path at
//! any stage and each directory above one.
//!
//! A walk over a working tree asks the index by the name the disk has, and
//! asks here where the index has nothing by that very name: on a filesystem
//! that folds case it is the same file.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Index = @import("index.zig").Index;
const sparse = @import("../patterns.zig").sparse;

const context: sparse.Cone.DirContext = .{ .fold = true };

/// What the index has at a path, each by the index's own spelling.
pub const Name = struct {
    /// An entry at any stage, a sparse directory aside.
    entry: ?[]const u8 = null,
    /// Whether `entry` is a submodule.
    gitlink: bool = false,
    /// A directory entries lie under, or a sparse one.
    directory: ?[]const u8 = null,
};

/// The names of one index, read at the first question asked of them: where
/// each name is found as it is spelled they cost nothing. The names are the
/// index's own, which keeps its entries as they are while this is asked.
pub const FoldedNames = struct {
    gpa: Allocator,
    index: *const Index,
    /// `core.ignoreCase`. Without it nothing is found here.
    fold: bool,
    /// Entries passed over by their paths, as though they had left the index
    /// already.
    leaving: ?*const std.StringHashMapUnmanaged(void) = null,
    map: ?std.HashMapUnmanaged([]const u8, Name, sparse.Cone.DirContext, std.hash_map.default_max_load_percentage) = null,

    /// The names of `index`, which stays the caller's.
    pub fn init(gpa: Allocator, index: *const Index, fold: bool) FoldedNames {
        return .{ .gpa = gpa, .index = index, .fold = fold };
    }

    /// Release the table.
    pub fn deinit(names: *FoldedNames) void {
        if (names.map) |*map| map.deinit(names.gpa);
        names.* = undefined;
    }

    /// Whether `name`, one of a working tree's own, is its `.git`: in any
    /// case under `core.ignoreCase`, as git's `treat_path` and
    /// `read_directory` compare it (`fspathcmp`). A walk passes it over.
    pub fn isDotGit(names: *const FoldedNames, name: []const u8) bool {
        return if (names.fold) std.ascii.eqlIgnoreCase(name, ".git") else std.mem.eql(u8, name, ".git");
    }

    /// What the index has at `path`, whatever its case there. Of names that
    /// differ in case alone the first in the index's order is given.
    pub fn find(names: *FoldedNames, path: []const u8) Allocator.Error!Name {
        if (!names.fold) return .{};
        if (names.map == null) try names.read();
        return names.map.?.getContext(path, context) orelse .{};
    }

    fn read(names: *FoldedNames) Allocator.Error!void {
        names.map = .empty;
        errdefer {
            names.map.?.deinit(names.gpa);
            names.map = null;
        }
        for (names.index.items()) |entry| {
            if (names.leaving) |leaving| if (leaving.contains(entry.path)) continue;
            if (!entry.isSparseDirectory()) {
                const name = try names.at(entry.path);
                if (name.entry == null) name.entry = entry.path;
                if (entry.mode == .gitlink) name.gitlink = true;
            }
            try names.putAbove(entry.path);
        }
    }

    /// Put each directory above `path` that is not there yet.
    fn putAbove(names: *FoldedNames, path: []const u8) Allocator.Error!void {
        var end = path.len;
        while (std.mem.findScalarLast(u8, path[0..end], '/')) |slash| {
            end = slash;
            const above = try names.at(path[0..end]);
            // Those above it are there since it is.
            if (above.directory != null) break;
            above.directory = path[0..end];
        }
    }

    fn at(names: *FoldedNames, path: []const u8) Allocator.Error!*Name {
        const slot = try names.map.?.getOrPutContext(names.gpa, path, context);
        if (!slot.found_existing) slot.value_ptr.* = .{};
        return slot.value_ptr;
    }

    /// `path`, in `arena`, with each directory above it that the index has
    /// spelled as it is there: git's `adjust_dirname_case`, by which a new
    /// file joins the directory its neighbours are in.
    pub fn spelled(names: *FoldedNames, arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
        const own = try arena.dupe(u8, path);
        if (!names.fold) return own;
        var from: usize = 0;
        while (std.mem.findScalarPos(u8, own, from, '/')) |slash| : (from = slash + 1) {
            const there = (try names.find(own[0..slash])).directory orelse continue;
            @memcpy(own[from..slash], there[from..slash]);
        }
        return own;
    }

    /// The name `path` joins the index under, as `spelled` gives it, its
    /// directories then found by those that join after it. `arena` outlives
    /// this.
    pub fn joining(names: *FoldedNames, arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
        const name = try names.spelled(arena, path);
        if (names.map != null) try names.putAbove(name);
        return name;
    }
};

test "a name is found whatever its case, and a directory is spelled as the index has it" {
    const gpa = std.testing.allocator;
    var index: Index = .initEmpty(gpa, .sha1);
    defer index.deinit();
    const oid: @import("../hash/hash.zig").Oid = .zero(.sha1);
    try index.add(.{ .path = "Foo.txt", .oid = oid, .mode = .file });
    try index.add(.{ .path = "Src/Deep/a.c", .oid = oid, .mode = .file });
    try index.add(.{ .path = "Sub", .oid = oid, .mode = .gitlink });

    var names: FoldedNames = .init(gpa, &index, true);
    defer names.deinit();
    try std.testing.expectEqualStrings("Foo.txt", (try names.find("foo.TXT")).entry.?);
    try std.testing.expect((try names.find("foo.txt")).directory == null);
    try std.testing.expectEqualStrings("Src/Deep", (try names.find("src/deep")).directory.?);
    try std.testing.expect((try names.find("sub")).gitlink);
    try std.testing.expect((try names.find("other")).entry == null);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try std.testing.expectEqualStrings("Src/Deep/New/B.c", try names.spelled(arena.allocator(), "src/deep/New/B.c"));

    // The repository's own directory too.
    const cased: FoldedNames = .init(gpa, &index, false);
    for ([_][]const u8{ ".git", ".GIT", ".Git" }) |name| {
        try std.testing.expect(names.isDotGit(name));
        try std.testing.expect(cased.isDotGit(name) == std.mem.eql(u8, name, ".git"));
    }
    try std.testing.expect(!names.isDotGit(".gitx"));

    // An entry that leaves names nothing, and one that joins does.
    var leaving: std.StringHashMapUnmanaged(void) = .empty;
    try leaving.put(arena.allocator(), "Src/Deep/a.c", {});
    var left: FoldedNames = .{ .gpa = gpa, .index = &index, .fold = true, .leaving = &leaving };
    defer left.deinit();
    try std.testing.expectEqualStrings("src/b.c", try left.joining(arena.allocator(), "src/b.c"));
    try std.testing.expectEqualStrings("src/c.c", try left.joining(arena.allocator(), "SRC/c.c"));

    var exact: FoldedNames = .init(gpa, &index, false);
    defer exact.deinit();
    try std.testing.expect((try exact.find("foo.txt")).entry == null);
    try std.testing.expectEqualStrings("src/new", try exact.spelled(arena.allocator(), "src/new"));
}
