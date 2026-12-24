//! How much of one blob another is made of, scored exactly as git's rename
//! detection scores it.
//!
//! A merge that follows renames pairs a deleted path with an added one when
//! the added one is at least half made of the deleted one, and "half" is
//! git's measure, not any reasonable one: both blobs are cut into spans that
//! end at a newline or after sixty-four bytes, each span is hashed into one
//! of 107927 buckets with git's own rolling hash -- so two different spans
//! that land in one bucket count as the same, as they do in git -- and the
//! score is the material the two share over the larger size, out of 60000.
//! A carriage return before a newline is left out of a text blob's spans --
//! text as a diff has it, where the path's driver may say -- and a pair whose sizes differ too much for the minimum is scored zero
//! without being read. Only regular files are scored; git pairs anything
//! else only when it is identical.

const ErrorNamespace = @This();
const std = @import("std");
const shakedown = @import("shakedown");
const expect = shakedown.expect;
const Allocator = std.mem.Allocator;

const attributes = @import("../patterns.zig").attributes;

/// A perfect score: the whole of the larger blob is shared.
pub const max_score: u32 = 60000;
/// The score git pairs a rename at unless told otherwise: half.
pub const default_minimum: u32 = 30000;

/// git's `HASHBASE`: the number of buckets a span hashes into.
const hash_base: u32 = 107927;

/// The score of `dst` as made from `src`, from 0 to `max_score`, as git's
/// `estimate_similarity` gives it. A pair whose sizes alone rule out
/// `minimum` scores 0. Each blob is text or not by its bytes.
pub fn score(gpa: Allocator, src: []const u8, dst: []const u8, minimum: u32) Allocator.Error!u32 {
    if (sizesRuleOut(src.len, dst.len, minimum)) return 0;
    var src_spans = try spans(gpa, src);
    defer src_spans.deinit(gpa);
    var dst_spans = try spans(gpa, dst);
    defer dst_spans.deinit(gpa);
    return scoreSpans(&src_spans, &dst_spans, minimum);
}

/// Whether blobs of these sizes cannot reach `minimum`, or the destination
/// is empty: the pair scores 0 without either being read.
pub fn sizesRuleOut(src_len: u64, dst_len: u64, minimum: u32) bool {
    const max_size: u64 = @max(src_len, dst_len);
    const base_size: u64 = @min(src_len, dst_len);
    const delta_size = max_size - base_size;
    // A size is what an object's header says, which may be any number.
    if (@as(u128, max_size) * (max_score - minimum) < @as(u128, delta_size) * max_score) return true;
    return dst_len == 0;
}

/// One bucket of a blob's spans, and how many bytes of span landed in it.
pub const Span = struct {
    bucket: u32,
    bytes: u64,
};

/// A blob cut into spans and counted, once: what git keeps on a file as
/// its `cnt_data`, so that a blob scored against a hundred others is cut
/// up once and not a hundred times. Sorted by bucket, so two are compared
/// in one pass over both.
pub const Spans = struct {
    pub const Error = ErrorNamespace.Error;

    /// The blob's size.
    size: usize,
    entries: []Span,

    pub fn deinit(s: *Spans, gpa: Allocator) void {
        gpa.free(s.entries);
        s.* = undefined;
    }
};

/// The score `score` gives, from the two blobs' spans.
pub fn scoreSpans(src: *const Spans, dst: *const Spans, minimum: u32) u32 {
    if (sizesRuleOut(src.size, dst.size, minimum)) return 0;
    const max_size: u64 = @max(src.size, dst.size);
    var copied: u64 = 0;
    var i: usize = 0;
    var j: usize = 0;
    while (i < src.entries.len and j < dst.entries.len) {
        const a = src.entries[i];
        const b = dst.entries[j];
        if (a.bucket < b.bucket) {
            i += 1;
        } else if (a.bucket > b.bucket) {
            j += 1;
        } else {
            copied += @min(a.bytes, b.bytes);
            i += 1;
            j += 1;
        }
    }
    return @intCast(copied * max_score / max_size);
}

/// git's `hash_chars`: cut `bytes` into spans and count each span's length
/// against its bucket, text or not by the bytes. The result is the caller's.
pub fn spans(gpa: Allocator, bytes: []const u8) Allocator.Error!Spans {
    return spansAs(gpa, bytes, attributes.isBinaryForDiff(bytes));
}

/// `spans` of a blob that is binary or text as its path's diff driver says.
pub fn spansAs(gpa: Allocator, bytes: []const u8, binary: bool) Allocator.Error!Spans {
    var list: std.ArrayList(Span) = .empty;
    defer list.deinit(gpa);
    var n: u64 = 0;
    var accum1: u32 = 0;
    var accum2: u32 = 0;
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        const c: u32 = bytes[i];
        const old_1 = accum1;
        // A carriage return before a newline is not counted in text.
        if (!binary and c == '\r' and i + 1 < bytes.len and bytes[i + 1] == '\n') continue;
        accum1 = (accum1 << 7) ^ (accum2 >> 25);
        accum2 = (accum2 << 7) ^ (old_1 >> 25);
        accum1 +%= c;
        n += 1;
        if (n < 64 and c != '\n') continue;
        // Half of them at least are gone after it.
        if (list.items.len == 2 * hash_base) sumBuckets(&list);
        try list.append(gpa, .{ .bucket = bucketOf(accum1, accum2), .bytes = n });
        n = 0;
        accum1 = 0;
        accum2 = 0;
    }
    if (n > 0) try list.append(gpa, .{ .bucket = bucketOf(accum1, accum2), .bytes = n });
    sumBuckets(&list);
    return .{ .size = bytes.len, .entries = try list.toOwnedSlice(gpa) };
}

/// Make `list` one entry per bucket, in bucket order: `hash_base` of them
/// at most, however many spans a blob of short lines has.
fn sumBuckets(list: *std.ArrayList(Span)) void {
    // Spans of one bucket are summed next, in any order.
    std.mem.sortUnstable(Span, list.items, {}, lessBucket);
    var kept: usize = 0;
    for (list.items) |span| {
        if (kept != 0 and list.items[kept - 1].bucket == span.bucket) {
            list.items[kept - 1].bytes += span.bytes;
        } else {
            list.items[kept] = span;
            kept += 1;
        }
    }
    list.shrinkRetainingCapacity(kept);
}

fn bucketOf(accum1: u32, accum2: u32) u32 {
    return (accum1 +% accum2 *% 0x61) % hash_base;
}

fn lessBucket(_: void, a: Span, b: Span) bool {
    return a.bucket < b.bucket;
}

//=========================================================================
// Tests
//=========================================================================

const testgit = @import("../testing/git.zig");

test "scores are the ones git's rename detection prints" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    try testgit.requireGit(gpa, io);
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();

    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const random = prng.random();
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    var dst: std.ArrayList(u8) = .empty;
    defer dst.deinit(gpa);
    var paired: usize = 0;
    var apart: usize = 0;
    const words = [_][]const u8{ "alpha", "beta", "gamma", "delta\r", "", "a very long line that runs well past sixty-four bytes before it ever reaches its end" };
    for (0..40) |round| {
        src.clearRetainingCapacity();
        dst.clearRetainingCapacity();
        const lines = 1 + random.uintLessThan(usize, 40);
        for (0..lines) |_| {
            const word = words[random.uintLessThan(usize, words.len)];
            try src.appendSlice(gpa, word);
            if (random.uintLessThan(u8, 8) != 0) try src.append(gpa, '\n');
        }
        // The destination keeps some of the source's lines and adds its own.
        var lines_iter = std.mem.splitScalar(u8, src.items, '\n');
        while (lines_iter.next()) |line| {
            if (random.uintLessThan(u8, 4) == 0) continue;
            try dst.appendSlice(gpa, line);
            try dst.append(gpa, '\n');
            if (random.uintLessThan(u8, 5) == 0) try dst.appendSlice(gpa, "inserted\n");
        }
        if (round % 7 == 0) try dst.append(gpa, 0);

        try repo.writeFile(io, "src", src.items);
        try repo.exec(io, &.{ "add", "-A" });
        try repo.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "src" });
        try repo.dir.deleteFile(io, "src");
        try repo.writeFile(io, "dst", dst.items);
        try repo.exec(io, &.{ "add", "-A" });
        try repo.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "dst" });
        // `-M1%` pairs at almost any score, so the pairing shows the score.
        const status = try repo.run(io, &.{ "diff", "-M1%", "--name-status", "HEAD~", "HEAD" });
        defer gpa.free(status);
        const got = try score(gpa, src.items, dst.items, max_score / 100);
        var expected: []const u8 = "none";
        var buf: [16]u8 = undefined;
        if (std.mem.startsWith(u8, status, "R")) {
            expected = status[1..std.mem.findScalar(u8, status, '\t').?];
            paired += 1;
        } else apart += 1;
        const shown: []const u8 = if (got >= max_score / 100 and !std.mem.eql(u8, src.items, dst.items))
            try std.mem.print(&buf, "{d:0>3}", .{got * 100 / max_score})
        else if (std.mem.eql(u8, src.items, dst.items)) "100" else "none";
        std.testing.expectEqualStrings(expected, shown) catch |err| {
            std.debug.print("round {d}: git says {s}\n", .{ round, status });
            return err;
        };
        try repo.exec(io, &.{ "rm", "-q", "dst" });
        try repo.exec(io, &.{ "commit", "-q", "-m", "clear" });
    }
    // Both outcomes were seen, so the comparison covered both.
    try std.testing.expect(paired >= 10 and apart >= 1);
}

test "sizes too far apart score zero unread, and an empty destination scores zero" {
    const gpa = std.testing.allocator;
    try expect.equal(@as(u32, 0), try score(gpa, "a\n", "a\nb\nc\nd\n", default_minimum));
    try expect.equal(@as(u32, 0), try score(gpa, "", "", default_minimum));
    try expect.equal(max_score, try score(gpa, "same\n", "same\n", default_minimum));
    // Sizes come from headers, and are weighed whatever they say.
    const longest = std.math.maxInt(u64);
    try std.testing.expect(sizesRuleOut(longest, 1, default_minimum));
    try std.testing.expect(sizesRuleOut(longest, 0, 0));
    try std.testing.expect(!sizesRuleOut(longest, longest, default_minimum));
    // A carriage return before a newline is not material in text.
    try std.testing.expect(try score(gpa, "one\r\ntwo\r\n", "one\ntwo\n", 0) > default_minimum);
}

/// All errors reported by this namespace.
pub const Error = Allocator.Error;

test "a blob of nothing but short lines is counted in the room its buckets take, and the same however often it is summed" {
    const gpa = std.testing.allocator;
    const lines = try gpa.alloc(u8, 32 << 20);
    defer gpa.free(lines);
    @memset(lines, '\n');
    var counting: shakedown.alloc.Counting = .init(gpa);
    var one = try spans(counting.allocator(), lines);
    defer one.deinit(counting.allocator());
    try expect.equal(@as(usize, 1), one.entries.len);
    try expect.equal(@as(u64, lines.len), one.entries[0].bytes);
    try std.testing.expect(counting.peak_bytes < 16 << 20);

    // Many buckets: twice the text is twice each count, though only the
    // second passes the length at which the spans are summed.
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    for (0..2) |_| for (0..hash_base + 10) |n| try text.writer.print("{d}\n", .{n * 7919});
    const whole = text.written();
    var half = try spans(gpa, whole[0 .. whole.len / 2]);
    defer half.deinit(gpa);
    var both = try spans(gpa, whole);
    defer both.deinit(gpa);
    try expect.equal(half.entries.len, both.entries.len);
    for (half.entries, both.entries) |a, b| {
        try expect.equal(a.bucket, b.bucket);
        try expect.equal(2 * a.bytes, b.bytes);
    }
}
