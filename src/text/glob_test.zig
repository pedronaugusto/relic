//! git's wildmatch through sweep, at every length git takes a pattern.

const std = @import("std");
const expect = @import("../testing/expect.zig");
const glob = @import("glob.zig");
const repeat = @import("shakedown").corpus.repeat;

/// Both ways of asking: once, and compiled.
fn agree(pattern: []const u8, subject: []const u8, options: glob.Options) !bool {
    const gpa = std.testing.allocator;
    const once = try glob.matches(gpa, pattern, subject, options);
    var compiled: glob.Glob = try .compile(gpa, pattern, options);
    defer compiled.deinit();
    try expect.equal(once, compiled.matches(subject));
    return once;
}

test "git's flags: pathname, case folding with its quirks, and the basename rule" {
    try std.testing.expect(try agree("a/**/b", "a/x/y/b", .{}));
    try std.testing.expect(try agree("a/**/b", "a/b", .{}));
    try std.testing.expect(!try agree("*.c", "sub/foo.c", .{}));
    try std.testing.expect(try agree("*.c", "sub/foo.c", .{ .pathname = false }));
    try std.testing.expect(try agree("*.TXT", "readme.txt", .{ .case_fold = true }));
    // WM_CASEFOLD compares an escaped letter and a bracket member unfolded.
    try std.testing.expect(!try agree("\\A", "a", .{ .case_fold = true }));
    try std.testing.expect(!try agree("[A]", "a", .{ .case_fold = true }));
    try std.testing.expect(try agree("[A-Z]", "q", .{ .case_fold = true }));
    try std.testing.expect(try agree("*.o", "build/x/y.o", .{ .anywhere = true }));
    try std.testing.expect(!try agree("b/*.o", "a/b/y.o", .{ .anywhere = true }));
}

test "a malformed pattern matches nothing, as git's matcher answers" {
    try std.testing.expect(!try agree("a[bc", "a[bc", .{}));
    try std.testing.expect(!try agree("[[:spaces:]]", " ", .{}));
    try std.testing.expect(!try agree("a\\", "a\\", .{}));
    try std.testing.expect(!glob.Glob.never.matches(""));
}

test "a pattern too long to match at once is compiled, and answers as a short one" {
    // Each `**/*a/` was a frame of the old matcher's recursion, and it
    // refused a pattern this deep; git's own backtracking takes minutes
    // on it. The language is regular, and sweep answers in one pass.
    const unit = "**/*a/";
    const pattern = repeat(unit, 600) ++ "z";
    const subject = repeat("a/", 600) ++ "z";
    try std.testing.expect(pattern.len > 1024);
    try std.testing.expect(try agree(pattern, subject, .{}));
    try std.testing.expect(!try agree(pattern, subject[0 .. subject.len - 1] ++ "y", .{}));
    // More brackets than one call holds on the stack.
    const brackets = repeat("[ab]", 100);
    try std.testing.expect(try agree(brackets, repeat("a", 100), .{}));
    try std.testing.expect(!try agree(brackets, repeat("a", 99) ++ "c", .{}));
}

test "a pattern too long for a compiled one is a set of one, and still exact" {
    // A run of stars is one wildcard, so this is `*x/end` written long.
    const long = repeat("*", 9000) ++ "x/end";
    try std.testing.expect(long.len > 8192);
    try std.testing.expect(try agree(long, "abx/end", .{}));
    try std.testing.expect(!try agree(long, "abx/ends", .{}));
    try std.testing.expect(!try agree(long, "a/bx/end", .{}));
    try std.testing.expect(!try agree(long ++ "[", "abx/end[", .{}));
    const name = repeat("d", 9000);
    try std.testing.expect(try agree(name, name, .{}));
    try std.testing.expect(!try agree(name, name[1..], .{}));

    var compiled: glob.Glob = try .compile(std.testing.allocator, long, .{});
    defer compiled.deinit();
    try expect.equal(@as(?usize, 7), compiled.ancestor("abx/end/below/it"));
    try expect.equal(@as(?usize, null), compiled.ancestor("abx/en/d"));
}

test "the prefix a pattern matches, in one pass" {
    var dir: glob.Glob = try .compile(std.testing.allocator, "art/deep", .{});
    defer dir.deinit();
    try expect.equal(@as(?usize, 8), dir.ancestor("art/deep/x.png"));
    try expect.equal(@as(?usize, null), dir.ancestor("art/deeper/x.png"));
    var name: glob.Glob = try .compile(std.testing.allocator, "images", .{ .anywhere = true });
    defer name.deinit();
    try expect.equal(@as(?usize, 13), name.ancestor("assets/images/a.png"));
}

test "the shapes that made backtracking matchers slow answer at once" {
    const text = repeat("a", 400);
    try std.testing.expect(!try agree("*a*a*a*a*a*a*a*a*b", text, .{}));
    try std.testing.expect(!try agree("*a*a*a*a*a*a*a*a*b", text, .{ .pathname = false }));
    try std.testing.expect(try agree("*a*a*a*a*a*a*a*a*a", text, .{}));
    const pattern = repeat("**/x*/", 12) ++ "y";
    const subject = repeat("x/", 40);
    try std.testing.expect(!try agree(pattern, subject ++ "z", .{}));
    try std.testing.expect(try agree(pattern, subject ++ "y", .{}));
}

test "git's special bytes and the literal prefix" {
    for ("*?[\\") |byte| try std.testing.expect(glob.isSpecial(byte));
    for ("]{}!/a") |byte| try std.testing.expect(!glob.isSpecial(byte));
    try expect.equal(@as(usize, 4), glob.literalPrefix("src/*.c"));
    try expect.equal(@as(usize, 3), glob.literalPrefix("abc"));
    try expect.equal(@as(usize, 1), glob.literalPrefix("a\\*"));
}
