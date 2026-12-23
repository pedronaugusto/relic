//! A path as an operand names it, from the top of the working tree: what
//! `pathspec.zig` matches with and `worktree.move` takes its operands as.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// All errors reported by this namespace.
pub const Error = Allocator.Error || error{
    /// An absolute path, or one whose `..` leaves the working tree.
    PathspecOutsideRepository,
};

/// The path with `.` and empty components gone and `..` taken back, a
/// trailing `/` kept: git's `normalize_path_copy`, so `.` names the whole
/// tree and `./src/` names `src/`. An absolute path is outside the
/// repository, as git's `prefix_path` refuses it.
pub fn normalize(a: Allocator, path: []const u8) Error![]u8 {
    if (std.Io.Dir.path.isAbsolute(path)) return error.PathspecOutsideRepository;
    var out: std.ArrayList(u8) = .empty;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (out.items.len == 0) return error.PathspecOutsideRepository;
            const cut = std.mem.findScalarLast(u8, out.items[0 .. out.items.len - 1], '/');
            out.shrinkRetainingCapacity(if (cut) |c| c + 1 else 0);
            continue;
        }
        try out.appendSlice(a, part);
        try out.append(a, '/');
    }
    // the slash after the last component stays only if the path had one
    const had_slash = (path.len > 0 and path[path.len - 1] == '/') or
        std.mem.endsWith(u8, path, "/.") or std.mem.endsWith(u8, path, "/..");
    if (out.items.len > 0 and !had_slash) out.shrinkRetainingCapacity(out.items.len - 1);
    return out.toOwnedSlice(a);
}
