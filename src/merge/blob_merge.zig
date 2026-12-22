//! The merge of one file's contents as git's `ll_merge` text driver makes
//! it: two sides that agree, or a side that left the file alone, are taken
//! whole; data git classifies as binary is refused; anything else is
//! parallax's three-way line merge, the bytes `git merge-file` writes.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const parallax = @import("parallax");
const attributes = @import("../patterns.zig").attributes;
const config_mod = @import("../config/config.zig");

/// A content merge refuses data git classifies as binary.
pub const BlobError = error{BinaryBlob} || Allocator.Error || Io.Cancelable;

/// Which conflict body to write, which is what `merge.conflictStyle` names.
pub const ConflictStyle = parallax.merge.Style;

/// The style a `merge.conflictStyle` or `--conflict` value names, or
/// `null` for one git does not know: git's `parse_conflict_style_name`,
/// exactly `merge`, `diff3` or `zdiff3`.
pub fn parseConflictStyle(text: []const u8) ?ConflictStyle {
    return std.meta.stringToEnum(ConflictStyle, text);
}

/// `merge.conflictStyle`, as every git command that merges file contents
/// reads it (`git_xmerge_config`): the last value, unset the plain style,
/// and a bare name or a style git does not know refused wherever it is,
/// as git dies on it.
pub fn configuredStyle(config: *const config_mod.Config) error{InvalidConflictStyle}!ConflictStyle {
    var style: ConflictStyle = .merge;
    var it = config.iterate(&.{"merge.conflictstyle"});
    while (it.next()) |entry| style = parseConflictStyle(entry.value orelse return error.InvalidConflictStyle) orelse return error.InvalidConflictStyle;
    return style;
}

/// What `ll_merge` merges a path's contents with.
pub const Driver = struct {
    kind: Kind = .text,
    /// How many characters each marker is.
    marker_size: u32 = 7,

    /// `text` the line merge, `binary` our side whole with a conflict,
    /// `union_` the line merge keeping both sides.
    pub const Kind = enum { text, binary, union_ };
};

/// What a merge driver is chosen from beside a path's attributes.
pub const Drivers = struct {
    /// The names `merge.<name>.driver` configures: programs, refused.
    configured: []const []const u8 = &.{},
    /// `merge.default`, the driver of a path whose `merge` attribute says
    /// nothing. Text when `null`.
    default: ?[]const u8 = null,

    /// What `config` says of them, the list `arena`'s.
    pub fn read(arena: Allocator, config: *const config_mod.Config) Allocator.Error!Drivers {
        var out: std.ArrayList([]const u8) = .empty;
        for (try config.subsections(arena, "merge")) |name| {
            const key = try arena.print("merge.{s}.driver", .{name});
            if (config.get(key) != null) try out.append(arena, name);
        }
        return .{ .configured = out.items, .default = config.get("merge.default") };
    }

    /// git's `find_ll_merge_driver`, and the `conflict-marker-size` beside
    /// it: a set `merge` is text, an unset one binary, a name the driver of
    /// that name, and nothing said the default. `null` is a path with no
    /// attributes to read.
    pub fn of(d: Drivers, applied: ?attributes.Attributes) error{UnsupportedMergeDriver}!Driver {
        const said = applied orelse return .{ .kind = try d.named(d.default) };
        var driver: Driver = .{ .marker_size = said.conflictMarkerSize() };
        driver.kind = if (said.get("merge")) |state| switch (state) {
            .unset => .binary,
            .set => .text,
            .unspecified => try d.named(d.default),
            .value => |name| try d.named(name),
        } else try d.named(d.default);
        return driver;
    }

    /// The driver `name` names: a configured one is a program, refused; a
    /// built-in one is itself; anything else, or none, is text.
    fn named(d: Drivers, asked: ?[]const u8) error{UnsupportedMergeDriver}!Driver.Kind {
        const name = asked orelse return .text;
        for (d.configured) |configured| {
            if (std.mem.eql(u8, configured, name)) return error.UnsupportedMergeDriver;
        }
        if (std.mem.eql(u8, name, "binary")) return .binary;
        if (std.mem.eql(u8, name, "union")) return .union_;
        return .text;
    }
};

/// What a conflict becomes: markers, or a side without them, as `-X ours`
/// and `-X theirs` ask, or both sides, as `merge=union` does.
pub const Resolve = parallax.merge.Resolve;

/// The words after the markers.
pub const Labels = parallax.merge.Labels;

/// How far a conflict is narrowed: git's merge machinery merges at
/// `.zealous`, `git merge-file` at `.zealous_alnum`.
pub const Level = parallax.merge.Level;

/// Options for a blob merge.
pub const BlobOptions = struct {
    conflict_style: ConflictStyle = .merge,
    labels: Labels = .{},
    /// How many characters each marker is: git's `conflict-marker-size`
    /// attribute, which is an `int` there and as wide here.
    marker_size: u32 = 7,
    resolve: Resolve = .markers,
    /// The line diff the two sides are taken with. `git merge-file`
    /// uses Myers; the merge machinery behind `merge`, `cherry-pick`,
    /// `revert` and `rebase` uses histogram.
    algorithm: parallax.Algorithm = .myers,
    /// Prove the Myers diffs minimal, the ones patience and histogram fall
    /// back to included: git's `diff-algorithm=minimal`.
    minimal: bool = false,
    /// The whitespace differences the merge overlooks, as the strategy
    /// options `ignore-all-space`, `ignore-space-change`,
    /// `ignore-space-at-eol` and `ignore-cr-at-eol` ask. A region the two
    /// sides differ in only by such whitespace is no change: an unchanged
    /// region keeps our side's lines, and a side whose every change is
    /// whitespace leaves the file to the other side.
    whitespace: parallax.Whitespace = .{},
    level: Level = .zealous,
};

/// The owned bytes produced by a blob merge.
pub const BlobResult = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    bytes: []u8,
    status: Status,

    pub const Status = enum { clean, conflicted };

    pub fn isClean(result: *const BlobResult) bool {
        return result.status == .clean;
    }

    pub fn deinit(result: *BlobResult) void {
        result.gpa.free(result.bytes);
        result.* = undefined;
    }
};

/// The largest side git merges as text, `MAX_XDIFF_SIZE`: a larger one is
/// merged as binary data is.
pub const max_text_size: usize = 1023 * 1024 * 1024;
comptime {
    // A merge's three sides, each of at most this, are what parallax counts in a u32.
    std.debug.assert(3 * @as(u64, max_text_size) <= std.math.maxInt(u32));
}

/// Whether `ll_merge`'s text driver takes `bytes`: no larger than
/// `max_text_size`, and not binary by git's rule. Allocates nothing.
pub fn mergesAsText(bytes: []const u8) bool {
    return bytes.len <= max_text_size and !attributes.isBinaryForDiff(bytes);
}

/// The three texts a merge takes.
pub const Sides = struct { ancestor: []const u8, ours: []const u8, theirs: []const u8 };

/// Merge `ours` and `theirs` against `ancestor`, as git's `ll_merge` does
/// with its text driver. An unchanged side takes the other side byte for
/// byte, binary or not; otherwise a side that is binary, or larger than
/// `max_text_size`, is refused with `error.BinaryBlob`. The line merge
/// ends with `error.Canceled` once the task `io` runs is canceled.
pub fn blobs(gpa: Allocator, io: Io, sides: Sides, options: BlobOptions) Self.BlobError!BlobResult {
    const ancestor = sides.ancestor;
    const ours = sides.ours;
    const theirs = sides.theirs;
    if (std.mem.eql(u8, ours, theirs)) return ownedBlob(gpa, ours, .clean);
    if (std.mem.eql(u8, ours, ancestor)) return ownedBlob(gpa, theirs, .clean);
    if (std.mem.eql(u8, theirs, ancestor)) return ownedBlob(gpa, ours, .clean);
    for ([_][]const u8{ ancestor, ours, theirs }) |side| {
        if (!mergesAsText(side)) return error.BinaryBlob;
    }
    const merged = parallax.merge.mergeAlloc(gpa, ancestor, ours, theirs, .{
        .merge = .{
            .algorithm = options.algorithm,
            .minimal = options.minimal,
            .compare = .{ .whitespace = options.whitespace },
            .style = options.conflict_style,
            .level = options.level,
            .io = io,
        },
        .write = .{
            .labels = options.labels,
            .marker_size = options.marker_size,
            .resolve = options.resolve,
        },
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        // three sides of max_text_size at most hold fewer bytes and lines than a u32 counts, parallax's limit (checked at comptime below)
        error.InputTooLarge => unreachable,
    };
    return .{ .gpa = gpa, .bytes = merged.bytes, .status = if (merged.conflicts == 0) .clean else .conflicted };
}

fn ownedBlob(gpa: Allocator, bytes: []const u8, status: BlobResult.Status) Allocator.Error!BlobResult {
    return .{ .gpa = gpa, .bytes = try gpa.dupe(u8, bytes), .status = status };
}

/// All errors reported by this namespace.
pub const Error = BlobError || Self.BlobError || error{InvalidConflictStyle};
