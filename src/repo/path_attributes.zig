//! What a repository says of a path's attributes to the `attr:` items of a
//! pathspec (`patterns.pathspec.Reader`), as git reads them where files go
//! into it: the working tree's `.gitattributes`, and the index's copy of one
//! that is not there.

const std = @import("std");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const attributes = @import("../patterns.zig").attributes;
const pathspec = @import("../patterns.zig").pathspec;
const fs = @import("../fs/fs.zig");
const gitlink = @import("../discover/gitlink.zig");
const index_mod = @import("../index/index.zig");
const rule_files = @import("../index/rule_files.zig");
const Odb = @import("../odb/odb.zig").Odb;

/// The index an answer may come from.
pub const Behind = union(enum) {
    /// None, as git has read none where it goes through commits.
    none,
    /// The caller's, which outlives the pathspec.
    lent: *const index_mod.Index,
    /// One read for the pathspec, and closed with it.
    read: index_mod.Index,

    fn index(b: *const Behind) ?*const index_mod.Index {
        return switch (b.*) {
            .none => null,
            .lent => |lent| lent,
            .read => |*own| own,
        };
    }

    fn deinit(b: *Behind) void {
        switch (b.*) {
            .none, .lent => {},
            .read => |*own| own.deinit(),
        }
    }
};

/// The reader of one pathspec. The directories it has read stay read, so a
/// `.gitattributes` changed since is not seen, as a git command reads each
/// once.
pub const PathAttributes = struct {
    /// Private: what this was made with.
    gpa: Allocator,
    /// Private: the working tree, the repository's; `null` in a bare one.
    wt: ?aegis.own.Unowned(Io.Dir),
    /// Private: the objects `behind` names.
    db: *Odb,
    /// Private: the index, which nobody changes while it is asked.
    behind: Behind,
    /// Private: what moves from path to path, for one task at a time.
    shared: aegis.BlockingGuarded(Shared),

    const Shared = struct {
        /// Those above the working tree's own, and the directories of it
        /// entered so far.
        attrs: attributes.Attrs,
        /// What one answer takes.
        scratch: std.heap.ArenaAllocator,
    };

    /// What `reader` reads through.
    pub const Source = struct {
        /// The working tree, `null` in a bare repository.
        wt: ?Io.Dir,
        db: *Odb,
        /// The attributes above the working tree's own, and `behind`: the
        /// reader's from here on, or given back where it is not made.
        attrs: attributes.Attrs,
        behind: Behind,
    };

    /// A reader over `source`, which the pathspec it is given to closes.
    pub fn reader(gpa: Allocator, source: Source) Allocator.Error!pathspec.Reader {
        var given = source;
        errdefer {
            given.attrs.deinit();
            given.behind.deinit();
        }
        const own = try gpa.create(PathAttributes);
        own.* = .{
            .gpa = gpa,
            .wt = if (given.wt) |dir| .of(dir) else null,
            .db = given.db,
            .behind = given.behind,
            .shared = .init(.{ .attrs = given.attrs, .scratch = .init(gpa) }),
        };
        return .{ .context = own, .vtable = &.{ .holds = holds, .deinit = deinit } };
    }

    fn deinit(context: *anyopaque) void {
        const own: *PathAttributes = @ptrCast(@alignCast(context)); // only `reader` installs `deinit`, over a PathAttributes
        const shared = own.shared.teardown();
        shared.attrs.leave();
        shared.attrs.deinit();
        shared.scratch.deinit();
        own.behind.deinit();
        const gpa = own.gpa;
        own.* = undefined;
        gpa.destroy(own);
    }

    fn holds(context: *anyopaque, io: Io, path: []const u8, wants: []const pathspec.Want) pathspec.MatchError!bool {
        const own: *PathAttributes = @ptrCast(@alignCast(context)); // only `reader` installs `holds`, over a PathAttributes
        var guard = try own.shared.acquire(io);
        defer guard.deinit(io);
        const shared = guard.value();
        _ = shared.scratch.reset(.retain_capacity);
        // git asks for a directory as `dir/`, by its own name's rules.
        const name = std.mem.trimEnd(u8, path, "/");
        const index = own.behind.index();
        if (own.wt) |wt| try shared.attrs.enter(io, .{
            .wt = wt,
            .behind = if (index) |i| rule_files.behind(i, own.db) else null,
        }, name);
        const applied = try shared.attrs.lookup(shared.scratch.allocator(), name, if (name.len == path.len) .file else .dir);
        if (!pathspec.Want.askMode(wants, applied)) return pathspec.Want.allHold(wants, applied, null);
        return pathspec.Want.allHold(wants, applied, try own.mode(io, path));
    }

    /// git's `builtin_object_mode_attr`: the mode of what the working tree
    /// has at `path`. A directory is a submodule where the index has it as
    /// one, or has nothing there and a commit is checked out in it.
    fn mode(own: *const PathAttributes, io: Io, path: []const u8) pathspec.MatchError![]const u8 {
        const wt = (own.wt orelse return error.PathspecFileMissing).get();
        const found = (try fs.statAt(io, wt, path)) orelse return error.PathspecFileMissing;
        return switch (found.kind) {
            .directory => if (try own.isSubmodule(io, wt, path)) "160000" else "040000",
            .sym_link => "120000",
            else => if (found.executable) "100755" else "100644",
        };
    }

    fn isSubmodule(own: *const PathAttributes, io: Io, wt: Io.Dir, path: []const u8) pathspec.MatchError!bool {
        if (own.behind.index()) |index| if (index.find(path)) |entry| return entry.mode == .gitlink;
        const commit = gitlink.head(own.gpa, io, wt, std.mem.trimEnd(u8, path, "/")) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled, error.SystemResources, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => |e| return e,
            // No commit can be told of it, and git takes it for a directory.
            else => return false,
        };
        return commit != null;
    }
};
