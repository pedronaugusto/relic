//! What relic's source tree must keep, read as text: no code of relic is
//! compiled. A program of its own, built in seconds, so that `bay dev lint`
//! runs it on every commit (`check-source`, in ci/preflight.json's
//! `extra_checks`) and a change too small for the whole suite is still held
//! to it. The tests run it too, on every host.

const std = @import("std");
const expect = @import("shakedown").expect;

/// The checkout's `src`, to be walked and closed by the caller. The build
/// hands the checkout to the run (`--preflight-env=RELIC_CHECKOUT=.`), as it
/// does to the suite's.
fn openSrc(io: std.Io) !std.Io.Dir {
    const checkout = try std.testing.environ.getAlloc(std.testing.allocator, "RELIC_CHECKOUT");
    defer std.testing.allocator.free(checkout);
    var root = try std.Io.Dir.cwd().openDir(io, checkout, .{});
    defer root.close(io);
    return root.openDir(io, "src", .{ .iterate = true });
}

test "every test stands at its file's top level, where the suite compiled in parts takes it by its file's name" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var src = try openSrc(io);
    defer src.close(io);
    var walker = try src.walk(a);
    defer walker.deinit();
    var inside: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        const source = try entry.dir.readFileAllocOptions(io, entry.basename, a, .limited(16 * 1024 * 1024), .of(u8), 0);
        defer a.free(source);
        var tree = try std.zig.Ast.parse(a, source, .{});
        defer tree.deinit(a);
        var tests: usize = 0;
        for (0..tree.nodes.len) |node| tests += @intFromBool(tree.nodeTag(@fromBackingInt(@intCast(node))) == .test_decl);
        for (tree.rootDecls()) |node| tests -= @intFromBool(tree.nodeTag(node) == .test_decl);
        if (tests != 0) std.debug.print("src/{s}: {d} tests inside a container, which no part of the suite would hold (build.zig, testParts)\n", .{ entry.path, tests });
        inside += tests;
    }
    try expect.equal(0, inside);
}

test "relic's code that starts tasks, groups or threads is named in concurrent_tests.zig, whose filters take no other file's tests" {
    try expectRootNames("concurrent_tests.zig", &.{ "io.concurrent(", "io.async(", "Io.Group", ".concurrent(io", ".async(io", "std.Thread.spawn", "Thread.Pool" }, "starts tasks, groups or threads");
}

test "relic's code whose results the instruction set can change is named in arch_tests.zig, whose filters take no other file's tests" {
    try expectRootNames("arch_tests.zig", &.{ "readInt(", "writeInt(", "readVarInt(", "writeVarInt(", "readPackedInt(", "writePackedInt(", "@byteSwap(", "nativeToBig(", "nativeToLittle(", "bigToNative(", "littleToNative(", "@Vector(", "aegis.Atomic", "std.atomic", "@atomic", "@cmpxchg" }, "reads or writes by byte order, runs vectors or keeps atomics");
}

/// That every file of relic's own code under src/ with one of `markers` is named in `root_name`, a
/// root of named files (build.zig, `rootFilters`), and that no other file's tests answer a named
/// file's filter.
fn expectRootNames(root_name: []const u8, markers: []const []const u8, what: []const u8) !void {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const held = arena.allocator();
    var src = try openSrc(io);
    defer src.close(io);
    const named = try src.readFileAlloc(io, root_name, held, .limited(1024 * 1024));
    // Each file of src/ as its tests are named (`transport.fetch`), and whether it has any.
    const File = struct { path: []const u8, dotted: []const u8, tests: bool };
    var files: std.ArrayList(File) = .empty;
    var walker = try src.walk(a);
    defer walker.deinit();
    var missing: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        const source = try entry.dir.readFileAlloc(io, entry.basename, held, .limited(16 * 1024 * 1024));
        const path = try held.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, path, '\\', '/');
        const dotted = try held.dupe(u8, path[0 .. path.len - ".zig".len]);
        std.mem.replaceScalar(u8, dotted, '/', '.');
        try files.append(held, .{ .path = path, .dotted = dotted, .tests = std.mem.startsWith(u8, source, "test ") or std.mem.find(u8, source, "\ntest ") != null });
        // relic's own code: not a root, a suite or the test support.
        if (std.mem.endsWith(u8, path, "tests.zig") or std.mem.endsWith(u8, path, "_test.zig") or std.mem.startsWith(u8, path, "testing/")) continue;
        const marked = for (markers) |marker| {
            if (std.mem.find(u8, source, marker) != null) break true;
        } else false;
        if (!marked) continue;
        if (std.mem.find(u8, named, try importOf(held, path)) != null) continue;
        std.debug.print("src/{s} {s}: src/{s} has no {s}\n", .{ path, what, root_name, try importOf(held, path) });
        missing += 1;
    }
    // A named file's filter, `<name>.test.` (build.zig, `rootFilters`), takes the tests
    // of every file whose name ends in its.
    var taken: usize = 0;
    for (files.items) |file| {
        if (std.mem.find(u8, named, try importOf(held, file.path)) == null) continue;
        for (files.items) |other| if (other.tests and other.dotted.len > file.dotted.len and std.mem.endsWith(u8, other.dotted, file.dotted)) {
            std.debug.print("src/{s}: its tests answer the filter of src/{s}, which src/{s} names\n", .{ other.path, file.path, root_name });
            taken += 1;
        };
    }
    try expect.equal(0, missing);
    try expect.equal(0, taken);
}

/// How a root of named files names `path`, a file under src/.
fn importOf(a: std.mem.Allocator, path: []const u8) ![]const u8 {
    return a.print("_ = @import(\"{s}\")", .{path});
}
