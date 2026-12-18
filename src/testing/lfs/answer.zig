//! A transfer session's answer written somewhere other than its own
//! output: the LFS transfer helper's scripted `list-lock` pages read the
//! server's answer back, then write it again with the script's cursor.
//! The helper's program compiles this file, so its test asserts with
//! std's: relic's src/testing/expect.zig is in relic's own module.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// `session.answer(gpa, req)` written to `w`. The session writes to its
/// own `out` again afterwards, whatever the answer did: `w` is the
/// caller's and the session outlives it, so an answer that fails must not
/// leave the session writing to it.
pub fn answerTo(session: anytype, w: *Io.Writer, gpa: Allocator, req: anytype) !bool {
    const real_out = session.out;
    session.out = w;
    defer session.out = real_out;
    return session.answer(gpa, req);
}

test "an answer that fails leaves the session writing where it wrote before" {
    const Session = struct {
        out: *Io.Writer,

        fn answer(s: *@This(), _: Allocator, fail: bool) !bool {
            try s.out.writeAll("answer\n");
            if (fail) return error.Refused;
            return true;
        }
    };
    var real_buffer: [64]u8 = undefined;
    var real: Io.Writer = .fixed(&real_buffer);
    var session: Session = .{ .out = &real };
    {
        var captured_buffer: [64]u8 = undefined;
        var captured: Io.Writer = .fixed(&captured_buffer);
        try std.testing.expectError(error.Refused, answerTo(&session, &captured, std.testing.allocator, true));
        try std.testing.expectEqualStrings("answer\n", captured.buffered());
        try std.testing.expect(try answerTo(&session, &captured, std.testing.allocator, false));
        try std.testing.expectEqualStrings("answer\nanswer\n", captured.buffered());
    }
    // The captured writer's frame is gone: the session writes to its own.
    try std.testing.expect(session.out == &real);
    try session.out.writeAll("after\n");
    try std.testing.expectEqualStrings("after\n", real.buffered());
}
