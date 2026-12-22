//! What git's `ident.c` strips from a name and an email before it writes
//! an ident: `crud` at either end, and the line's delimiters inside. One
//! table, which `Signature.write` and the identity a commit is given both
//! read.

const std = @import("std");
const Io = std.Io;

/// git's `crud`: a control byte or a space, or one of `,:;<>"\'`.
pub fn crud(c: u8) bool {
    return c <= 32 or c == ',' or c == ':' or c == ';' or c == '<' or c == '>' or c == '"' or c == '\\' or c == '\'';
}

/// `text` as git's `strbuf_addstr_without_crud` takes it, a C string, so
/// up to its first NUL, with the crud at either end cut away.
pub fn trimmed(text: []const u8) []const u8 {
    const string = text[0 .. std.mem.findScalar(u8, text, 0) orelse text.len];
    var start: usize = 0;
    while (start < string.len and crud(string[start])) start += 1;
    var end = string.len;
    while (end > start and crud(string[end - 1])) end -= 1;
    return string[start..end];
}

/// The delimiters of an ident line, which git leaves out of a name or an
/// email wherever they are.
pub const delimiters = "\n<>";

/// `text`, `trimmed` already, written without its delimiters.
pub fn writeWithout(w: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    var rest = text;
    while (std.mem.findAny(u8, rest, delimiters)) |at| {
        try w.writeAll(rest[0..at]);
        rest = rest[at + 1 ..];
    }
    try w.writeAll(rest);
}

/// `text` as git's `strbuf_addstr_without_crud` writes it, in `a`: the
/// field a name or an email is in a written ident, and in a reftable log
/// record, which git splits from that ident.
pub fn without(a: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]u8 {
    var out: Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    writeWithout(&out.writer, trimmed(text)) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// `Name <email>` as git's `fmt_ident` writes a person, each field without
/// its crud.
pub fn writePerson(w: *Io.Writer, name: []const u8, email: []const u8) Io.Writer.Error!void {
    try writeWithout(w, trimmed(name));
    try w.writeAll(" <");
    try writeWithout(w, trimmed(email));
    try w.writeAll(">");
}

/// `writePerson`, in `a`.
pub fn person(a: std.mem.Allocator, name: []const u8, email: []const u8) std.mem.Allocator.Error![]u8 {
    var out: Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    writePerson(&out.writer, name, email) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

test "crud is cut from the ends, up to the first NUL, and the delimiters from inside" {
    try std.testing.expectEqualStrings("A, B", trimmed(" \t,A, B;'\"\\"));
    try std.testing.expectEqualStrings("", trimmed(" ,:; <>"));
    try std.testing.expectEqualStrings("a", trimmed("a\x00b"));
    try std.testing.expectEqualStrings("\xc3\xa9", trimmed(" \xc3\xa9 "));
    var buffer: [16]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try writeWithout(&w, "a<b>c\nd");
    try std.testing.expectEqualStrings("abcd", w.buffered());
    const field = try without(std.testing.allocator, " ,a<b>c\nd; ");
    defer std.testing.allocator.free(field);
    try std.testing.expectEqualStrings("abcd", field);
}
