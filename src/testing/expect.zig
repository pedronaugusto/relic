//! relic's assertions over values: std.testing's expectEqual, expectError and
//! expectEqualSlices, comparing as std compares, their failures printed by
//! printers that are not generic. std prints a failure with `{any}`, a
//! printer for every type it meets, and across relic's suite that printing
//! was 5% of a test binary's compile. Here a value becomes a `Shown` (a
//! number, a name, bytes, an address, or its type's name) and one printer
//! prints that; a struct is printed field by field, each field a `Shown`.
//! `expect` and `expectEqualStrings` stay std's: they print nothing generic.
const std = @import("std");
const Writer = std.Io.Writer;

/// `expected` and `actual` are equal, as std.testing.expectEqual compares
/// them: a struct field by field, a union by its tag and then its payload,
/// a slice by its pointer and length, an array element by element.
pub inline fn equal(expected: anytype, actual: anytype) !void {
    const T = @TypeOf(expected, actual);
    return equalAs(T, expected, actual);
}

fn equalAs(comptime T: type, expected: T, actual: T) !void {
    switch (@typeInfo(T)) {
        .noreturn, .@"opaque", .spirv, .frame, .@"anyframe" => @compileError("value of type " ++ @typeName(T) ++ " encountered"),
        .undefined, .null, .void => return,
        .type => if (actual != expected) return failText("expected type " ++ @typeName(expected) ++ ", found type " ++ @typeName(actual)),
        .bool, .int, .float, .comptime_float, .comptime_int, .enum_literal, .@"enum", .@"fn", .error_set => {
            if (actual != expected) return failEqual("", show(expected), show(actual));
        },
        .pointer => |pointer| switch (pointer.size) {
            .one, .many, .c => if (actual != expected) return failEqual("", show(expected), show(actual)),
            .slice => {
                if (actual.ptr != expected.ptr) return failEqual("slice pointer ", address(T, expected.ptr), address(T, actual.ptr));
                if (actual.len != expected.len) return failEqual("slice length ", .{ .unsigned = expected.len }, .{ .unsigned = actual.len });
            },
        },
        .array => |array| try equalSlices(array.child, &expected, &actual),
        .vector => |vector| {
            const expected_array: [vector.len]vector.child = expected;
            const actual_array: [vector.len]vector.child = actual;
            try equalSlices(vector.child, &expected_array, &actual_array);
        },
        .@"struct" => |info| inline for (info.field_names) |name| {
            try equal(@field(expected, name), @field(actual, name));
        },
        .@"union" => |info| if (info.backing_integer) |Int| {
            try equal(@as(Int, @bitCast(expected)), @as(Int, @bitCast(actual)));
        } else switch (info.layout) {
            .@"packed" => {
                const Int = @Int(.unsigned, @bitSizeOf(T));
                try equal(@as(Int, @bitCast(expected)), @as(Int, @bitCast(actual)));
            },
            .@"extern" => {
                const first_size = @bitSizeOf(info.field_types[0]);
                inline for (info.field_types) |Field| {
                    if (@bitSizeOf(Field) != first_size)
                        @compileError("extern unions with fields of different sizes are not compared: " ++ @typeName(T));
                }
                const FieldInt = @Int(.unsigned, first_size);
                try equal(
                    @as(FieldInt, @bitCast(@field(expected, info.field_names[0]))),
                    @as(FieldInt, @bitCast(@field(actual, info.field_names[0]))),
                );
            },
            .auto => {
                const Tag = info.tag_type orelse @compileError("an untagged union is not compared: " ++ @typeName(T));
                try equal(@as(Tag, expected), @as(Tag, actual));
                switch (expected) {
                    inline else => |expected_payload, tag| try equal(expected_payload, @field(actual, @tagName(tag))),
                }
            },
        },
        .optional => if (expected) |expected_payload| {
            if (actual) |actual_payload| {
                try equal(expected_payload, actual_payload);
            } else return failEqual("", show(expected_payload), .null);
        } else if (actual) |actual_payload| {
            return failEqual("", .null, show(actual_payload));
        },
        .error_union => if (expected) |expected_payload| {
            if (actual) |actual_payload| {
                try equal(expected_payload, actual_payload);
            } else |actual_error| return failEqual("", show(expected_payload), .{ .error_name = @errorName(actual_error) });
        } else |expected_error| {
            if (actual) |actual_payload| {
                return failEqual("", .{ .error_name = @errorName(expected_error) }, show(actual_payload));
            } else |actual_error| try equal(expected_error, actual_error);
        },
    }
}

/// `expected` and `actual` hold the same elements, compared by std.meta.eql.
/// A failure names the first index that differs; bytes are printed as a
/// string and in hex around it.
pub fn equalSlices(comptime T: type, expected: []const T, actual: []const T) !void {
    const shortest = @min(expected.len, actual.len);
    var index: usize = 0;
    while (index < shortest and std.meta.eql(actual[index], expected[index])) index += 1;
    if (index == shortest and expected.len == actual.len) return;
    if (T == u8) return failBytes(expected, actual, index);
    const w = lock() orelse return error.TestExpectedEqual;
    defer unlock();
    header(w, @typeName(T), expected.len, actual.len, index) catch {};
    if (index < shortest) {
        describeLine(w, "expected: ", expected[index]) catch {};
        describeLine(w, "found:    ", actual[index]) catch {};
    }
    return error.TestExpectedEqual;
}

/// `actual_error_union` is the error `expected_error`.
pub fn failure(expected_error: anyerror, actual_error_union: anytype) !void {
    if (actual_error_union) |actual_payload| {
        const w = lock() orelse return error.TestExpectedError;
        defer unlock();
        expectedError(w, @errorName(expected_error)) catch {};
        describeLine(w, "", actual_payload) catch {};
        return error.TestExpectedError;
    } else |actual_error| if (expected_error != actual_error) {
        failText2("expected error.", @errorName(expected_error), ", found error.", @errorName(actual_error));
        return error.TestUnexpectedError;
    }
}

/// A value as a failure prints it.
const Shown = union(enum) {
    signed: i128,
    unsigned: u128,
    float: f64,
    boolean: bool,
    /// An enum's or a tagged union's tag.
    tag: []const u8,
    /// A non-exhaustive enum's value that has no name.
    unnamed: i128,
    error_name: []const u8,
    /// A string, printed as Zig writes one.
    bytes: []const u8,
    address: struct { type_name: []const u8, at: usize },
    /// A slice of anything but bytes: its type and length.
    items: struct { type_name: []const u8, len: usize },
    null,
    /// Anything else, as its type's name.
    other: []const u8,
};

fn address(comptime T: type, pointer: anytype) Shown {
    return .{ .address = .{ .type_name = @typeName(T), .at = @intFromPtr(pointer) } };
}

fn show(value: anytype) Shown {
    const T = @TypeOf(value);
    return switch (@typeInfo(T)) {
        .bool => .{ .boolean = value },
        .comptime_int => if (value < 0) .{ .signed = value } else .{ .unsigned = value },
        .int => |int| if (int.bits > 128)
            .{ .other = @typeName(T) }
        else if (int.signedness == .signed) .{ .signed = value } else .{ .unsigned = value },
        .comptime_float => .{ .float = value },
        .float => .{ .float = @floatCast(value) },
        .enum_literal => .{ .tag = @tagName(value) },
        .@"enum" => |info| if (info.mode == .exhaustive)
            .{ .tag = @tagName(value) }
        else if (std.enums.tagName(T, value)) |name|
            .{ .tag = name }
        else if (@bitSizeOf(info.tag_type) < 128 or @typeInfo(info.tag_type).int.signedness == .signed)
            .{ .unnamed = @backingInt(value) }
        else
            .{ .other = @typeName(T) },
        .@"union" => |info| if (info.tag_type) |Tag| .{ .tag = @tagName(@as(Tag, value)) } else .{ .other = @typeName(T) },
        .error_set => .{ .error_name = @errorName(value) },
        .null => .null,
        .optional => if (value) |payload| show(payload) else .null,
        .pointer => |pointer| switch (pointer.size) {
            .slice => if (pointer.child == u8) .{ .bytes = value } else .{ .items = .{ .type_name = @typeName(T), .len = value.len } },
            .one => switch (@typeInfo(pointer.child)) {
                .array => |array| if (array.child == u8) .{ .bytes = value } else address(T, value),
                else => address(T, value),
            },
            .many, .c => address(T, value),
        },
        else => .{ .other = @typeName(T) },
    };
}

fn lock() ?*Writer {
    if (!std.testing.backend_can_print) return null;
    // Std's own printing takes the debug stderr, not the test's Io.
    return &std.debug.lockStderr(&.{}).file_writer.interface;
}

fn unlock() void {
    std.debug.unlockStderr();
}

fn failText(text: []const u8) error{TestExpectedEqual} {
    const w = lock() orelse return error.TestExpectedEqual;
    defer unlock();
    w.print("{s}\n", .{text}) catch {};
    return error.TestExpectedEqual;
}

fn failText2(a: []const u8, b: []const u8, c: []const u8, d: []const u8) void {
    const w = lock() orelse return;
    defer unlock();
    w.print("{s}{s}{s}{s}\n", .{ a, b, c, d }) catch {};
}

fn failEqual(what: []const u8, expected: Shown, actual: Shown) error{TestExpectedEqual} {
    const w = lock() orelse return error.TestExpectedEqual;
    defer unlock();
    printEqual(w, what, expected, actual) catch {};
    return error.TestExpectedEqual;
}

fn printEqual(w: *Writer, what: []const u8, expected: Shown, actual: Shown) Writer.Error!void {
    try w.print("expected {s}", .{what});
    try print(w, expected);
    try w.writeAll(", found ");
    try print(w, actual);
    try w.writeByte('\n');
}

fn expectedError(w: *Writer, name: []const u8) Writer.Error!void {
    try w.print("expected error.{s}, found ", .{name});
}

fn header(w: *Writer, type_name: []const u8, expected_len: usize, actual_len: usize, index: usize) Writer.Error!void {
    try w.print("slices of {s} differ at index {d}; lengths {d} expected, {d} found\n", .{ type_name, index, expected_len, actual_len });
}

/// Bytes around the first difference: up to 16 before it and 48 from it on,
/// as a string and in hex.
fn failBytes(expected: []const u8, actual: []const u8, index: usize) error{TestExpectedEqual} {
    const w = lock() orelse return error.TestExpectedEqual;
    defer unlock();
    printBytes(w, expected, actual, index) catch {};
    return error.TestExpectedEqual;
}

fn printBytes(w: *Writer, expected: []const u8, actual: []const u8, index: usize) Writer.Error!void {
    try header(w, "u8", expected.len, actual.len, index);
    const start = index -| 16;
    for ([_][]const u8{ "expected", "found   " }, [_][]const u8{ expected, actual }) |label, bytes| {
        const window = bytes[@min(start, bytes.len)..@min(index + 48, bytes.len)];
        try w.print("{s} [{d}..]: \"{f}\"\n{s} [{d}..]: {x}\n", .{ label, start, std.zig.fmtString(window), label, start, window });
    }
}

/// A value on a line of its own: a struct as its type and each field, any
/// other value as its `Shown`.
fn describeLine(w: *Writer, label: []const u8, value: anytype) Writer.Error!void {
    try w.writeAll(label);
    try describe(w, value);
    try w.writeByte('\n');
}

fn describe(w: *Writer, value: anytype) Writer.Error!void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            try w.writeAll(@typeName(T));
            try w.writeAll("{");
            inline for (info.field_names, info.field_types, 0..) |name, Field, i| {
                try field(w, i == 0, name, switch (@typeInfo(Field)) {
                    .array => |array| if (array.child == u8) .{ .bytes = &@field(value, name) } else show(@field(value, name)),
                    else => show(@field(value, name)),
                });
            }
            try w.writeAll(if (info.field_names.len == 0) "}" else " }");
        },
        .array => |array| if (array.child == u8) try print(w, .{ .bytes = &value }) else try print(w, show(value)),
        else => try print(w, show(value)),
    }
}

fn field(w: *Writer, first: bool, name: []const u8, shown: Shown) Writer.Error!void {
    try w.print("{s} .{s} = ", .{ if (first) "" else ",", name });
    try print(w, shown);
}

fn print(w: *Writer, shown: Shown) Writer.Error!void {
    switch (shown) {
        .signed => |value| try w.print("{d}", .{value}),
        .unsigned => |value| try w.print("{d}", .{value}),
        .float => |value| try w.print("{d}", .{value}),
        .boolean => |value| try w.writeAll(if (value) "true" else "false"),
        .tag => |name| try w.print(".{s}", .{name}),
        .unnamed => |value| try w.print("@fromBackingInt({d})", .{value}),
        .error_name => |name| try w.print("error.{s}", .{name}),
        .bytes => |bytes| try w.print("\"{f}\"", .{std.zig.fmtString(bytes)}),
        .address => |pointer| try w.print("{s}@{x}", .{ pointer.type_name, pointer.at }),
        .items => |items| try w.print("{s} of length {d}", .{ items.type_name, items.len }),
        .null => try w.writeAll("null"),
        .other => |type_name| try w.print("a value of type {s}", .{type_name}),
    }
}

fn described(buffer: []u8, value: anytype) ![]const u8 {
    var w: Writer = .fixed(buffer);
    try describe(&w, value);
    return w.buffered();
}

test "a failure prints numbers, names, strings and a struct's fields" {
    var buffer: [2048]u8 = undefined;
    try std.testing.expectEqualStrings("-3", try described(&buffer, @as(i8, -3)));
    try std.testing.expectEqualStrings("340282366920938463463374607431768211455", try described(&buffer, @as(u128, std.math.maxInt(u128))));
    try std.testing.expectEqualStrings("1.5", try described(&buffer, @as(f32, 1.5)));
    try std.testing.expectEqualStrings("true", try described(&buffer, true));
    const Kind = enum(u8) { blob, tree, _ };
    try std.testing.expectEqualStrings(".tree", try described(&buffer, Kind.tree));
    try std.testing.expectEqualStrings("@fromBackingInt(9)", try described(&buffer, @as(Kind, @fromBackingInt(9))));
    try std.testing.expectEqualStrings("error.NotFound", try described(&buffer, @as(anyerror, error.NotFound)));
    try std.testing.expectEqualStrings("\"a\\nb\"", try described(&buffer, @as([]const u8, "a\nb")));
    try std.testing.expectEqualStrings("null", try described(&buffer, @as(?u8, null)));
    try std.testing.expectEqualStrings("[]const u32 of length 2", try described(&buffer, @as([]const u32, &.{ 1, 2 })));
    const Entry = struct { id: [2]u8, size: u64, kind: Kind, inner: struct { x: u8 } };
    try std.testing.expectEqualStrings(
        @typeName(Entry) ++ "{ .id = \"\\x01a\", .size = 7, .kind = .blob, .inner = a value of type " ++ @typeName(@FieldType(Entry, "inner")) ++ " }",
        try described(&buffer, Entry{ .id = .{ 1, 'a' }, .size = 7, .kind = .blob, .inner = .{ .x = 1 } }),
    );
}

test "a failure's lines: two values, and bytes around the first difference" {
    var buffer: [512]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try printEqual(&w, "slice length ", .{ .unsigned = 3 }, .{ .unsigned = 4 });
    try printEqual(&w, "", .{ .tag = "blob" }, .null);
    try printBytes(&w, "abc\x00", "abd", 2);
    try std.testing.expectEqualStrings(
        \\expected slice length 3, found 4
        \\expected .blob, found null
        \\slices of u8 differ at index 2; lengths 4 expected, 3 found
        \\expected [0..]: "abc\x00"
        \\expected [0..]: 61626300
        \\found    [0..]: "abd"
        \\found    [0..]: 616264
        \\
    , w.buffered());
}

test "a value equal to itself passes, as std compares it" {
    const Change = union(enum) { add: u32, drop: []const u8 };
    try equal(@as(?Change, .{ .add = 3 }), @as(?Change, .{ .add = 3 }));
    try equal(@as(anyerror!u8, 4), @as(anyerror!u8, 4));
    try equal([3]u8{ 1, 2, 3 }, [3]u8{ 1, 2, 3 });
    try equalSlices(u16, &.{ 1, 2 }, &.{ 1, 2 });
    try failure(error.NotFound, @as(anyerror!u8, error.NotFound));
}
