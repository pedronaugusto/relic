//! Terminal escapes: text a remote or a URL chose, shown to a person with
//! its control characters intact, so that it moves the cursor, retitles
//! the window or hides the line that names the real host. The owner is
//! `transport/progress.zig` (the architecture's `report/`): its `sanitize`
//! is what the side-band and every remote message go through; a credential
//! prompt is percent-encoded by `transport/credential.zig`.

const pkt_line = @import("../../codec.zig").pkt_line;
const std = @import("std");
const expect = @import("shakedown").expect;
const Io = std.Io;

const credential = @import("../../wire.zig").credential;
const url_mod = @import("../../wire.zig").url;
const config_mod = @import("../../config/config.zig");
const side_band = @import("../../wire.zig").side_band;
const progress = @import("../../report.zig").progress;

/// The prompts a fill showed, one after another.
const Prompts = struct {
    interface: credential.Asker = .{ .vtable = &.{ .ask = ask } },
    text: std.ArrayList(u8) = .empty,

    fn ask(asker: *credential.Asker, field: credential.Field, prompt: []const u8, answer: *std.Io.Writer) credential.Asker.Error!bool {
        const p: *Prompts = @fieldParentPtr("interface", asker);
        try p.text.appendSlice(std.testing.allocator, prompt);
        try p.text.append(std.testing.allocator, '\n');
        try answer.writeAll(if (field == .password) "askpass-password" else "user");
        return true;
    }
};

fn prompted(gpa: std.mem.Allocator, io: Io, config_text: []const u8) ![]u8 {
    var config = try config_mod.Config.parseText(gpa, config_text, .local);
    defer config.deinit();
    var prompts: Prompts = .{};
    errdefer prompts.text.deinit(std.testing.allocator);
    var session: credential.Session = .{ .gpa = gpa, .url = try url_mod.Url.parse("https://%07latrix%20Lestrange@example.org/r.git") };
    defer session.deinit();
    try std.testing.expect(try session.fill(io, .{ .config = &config, .prompt = .{ .asker = &prompts.interface }, .programs = null }));
    return prompts.text.toOwnedSlice(std.testing.allocator);
}

test "CVE-2024-50349, t0300-credentials 'interactive prompt is sanitized': a prompt names the URL with its control characters encoded" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const shown = try prompted(gpa, io, "");
    defer gpa.free(shown);
    try std.testing.expectEqualStrings("Password for 'https://%07latrix%20Lestrange@example.org': \n", shown);
    // credential.sanitizePrompt=false is git's way back to the raw name.
    const raw = try prompted(gpa, io, "[credential]\n\tsanitizePrompt = false\n");
    defer gpa.free(raw);
    try std.testing.expectEqualStrings("Password for 'https://\x07latrix Lestrange@example.org': \n", raw);
}

/// What a side-band of `messages` on channel 2, then `fatal` on channel 3,
/// shows the caller, and what the error kept.
fn heard(gpa: std.mem.Allocator, control: progress.Control, messages: []const []const u8, fatal: []const u8) !struct { progress: []u8, message: []u8 } {
    var wire: Io.Writer.Allocating = .init(gpa);
    defer wire.deinit();
    for (messages) |text| {
        var line: [256]u8 = undefined;
        line[0] = 2;
        @memcpy(line[1..][0..text.len], text);
        try pkt_line.write(&wire.writer, line[0 .. text.len + 1]);
    }
    var line: [256]u8 = undefined;
    line[0] = 3;
    @memcpy(line[1..][0..fatal.len], fatal);
    try pkt_line.write(&wire.writer, line[0 .. fatal.len + 1]);

    const Sink = struct {
        interface: progress.Reporter = .{ .vtable = &.{ .report = report } },
        shown: std.ArrayList(u8) = .empty,
        fn report(reporter: *progress.Reporter, event: progress.Event) void {
            const sink: *@This() = @fieldParentPtr("interface", reporter);
            sink.shown.appendSlice(std.testing.allocator, event.remote) catch @panic("out of memory");
        }
    };
    var sink: Sink = .{};
    errdefer sink.shown.deinit(gpa);
    var buffer: [pkt_line.max_line]u8 = undefined;
    var fixed: Io.Reader = .fixed(wire.written());
    var in = fixed.limited(.unlimited, &buffer);
    var demux: side_band.Demux = .init(&in.interface, &.{}, .{ .reporter = &sink.interface, .remote_control = control });
    var out: [16]u8 = undefined;
    try expect.failure(error.ReadFailed, demux.interface.readSliceShort(&out));
    return .{ .progress = try sink.shown.toOwnedSlice(gpa), .message = try gpa.dupe(u8, demux.message()) };
}

test "CVE-2024-52005, t5409-colorize-remote-messages 'disallow (color) control sequences in sideband': a remote's control sequences are shown, not obeyed" {
    const gpa = std.testing.allocator;
    const messages = [_][]const u8{ "\x1b[31mred\x1b[m\n", "\x1b[38:5:196mredder\x1b[m\n", "\x1b]0;evil title\x07\x1b[2Jhidden\r", "\x1b[1Aup\n" };
    const fatal = "\x1b[31merror:\x1b[m \x1b[2Kgone\n";

    // git's default keeps colour, colon subfields too since 2.56, and shows
    // the rest.
    const by_default = try heard(gpa, .{}, &messages, fatal);
    defer gpa.free(by_default.progress);
    defer gpa.free(by_default.message);
    try std.testing.expectEqualStrings("\x1b[31mred\x1b[m\n\x1b[38:5:196mredder\x1b[m\n^[]0;evil title^G^[[2Jhidden\r^[[1Aup\n", by_default.progress);
    try std.testing.expectEqualStrings("\x1b[31merror:\x1b[m ^[[2Kgone", by_default.message);

    // `sideband.allowControlCharacters=false`: no colour either.
    const none = try heard(gpa, .none, &messages, fatal);
    defer gpa.free(none.progress);
    defer gpa.free(none.message);
    try std.testing.expectEqualStrings("^[[31mred^[[m\n^[[38:5:196mredder^[[m\n^[]0;evil title^G^[[2Jhidden\r^[[1Aup\n", none.progress);

    // 'allow all control sequences for a specific URL': as the remote sent them.
    const all = try heard(gpa, .everything, &messages, fatal);
    defer gpa.free(all.progress);
    defer gpa.free(all.message);
    try std.testing.expectEqualStrings("\x1b[31mred\x1b[m\n\x1b[38:5:196mredder\x1b[m\n\x1b]0;evil title\x07\x1b[2Jhidden\r\x1b[1Aup\n", all.progress);

    // 'control sequences in sideband allowed by default': `erase,cursor,color` keeps those three kinds only.
    const some = try heard(gpa, .{ .cursor = true, .erase = true }, &messages, fatal);
    defer gpa.free(some.progress);
    defer gpa.free(some.message);
    try std.testing.expectEqualStrings("\x1b[31mred\x1b[m\n\x1b[38:5:196mredder\x1b[m\n^[]0;evil title^G\x1b[2Jhidden\r\x1b[1Aup\n", some.progress);
    try std.testing.expectEqualStrings("\x1b[31merror:\x1b[m \x1b[2Kgone", some.message);
}

test "sideband.allowControlCharacters is read as git 2.55 reads it, the sideband.<url> section matching best deciding" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { config: []const u8, url: ?[]const u8 = null, want: ?progress.Control }{
        .{ .config = "", .want = .{} },
        .{ .config = "[sideband]\n\tallowControlCharacters\n", .want = .everything },
        .{ .config = "[sideband]\n\tallowControlCharacters = no\n", .want = .none },
        .{ .config = "[sideband]\n\tallowControlCharacters = \n", .want = .none },
        .{ .config = "[sideband]\n\tallowControlCharacters = erase,cursor,color\n", .want = .{ .cursor = true, .erase = true } },
        .{ .config = "[sideband]\n\tallowControlCharacters = cursor,false,erase\n", .want = .{ .color = false, .erase = true } },
        .{ .config = "[sideband]\n\tallowControlCharacters = colorful\n", .want = null },
        .{ .config = "[sideband]\n\tallowControlCharacters = color,,erase\n", .want = null },
        .{ .config = "[sideband \"file://\"]\n\tallowControlCharacters = true\n[sideband]\n\tallowControlCharacters = false\n", .url = "file:///srv/r.git", .want = .everything },
        .{ .config = "[sideband \"file://\"]\n\tallowControlCharacters = true\n", .url = "/srv/r.git", .want = .{} },
        .{ .config = "[sideband \"https://example.com\"]\n\tallowControlCharacters = cursor\n[sideband \"https://example.com/team\"]\n\tallowControlCharacters = erase\n", .url = "https://example.com/team/r.git", .want = .{ .color = false, .erase = true } },
    };
    for (cases) |case| {
        var config = try config_mod.Config.parseText(gpa, case.config, .local);
        defer config.deinit();
        if (case.want) |want| {
            try expect.equal(want, try side_band.allowedControl(gpa, &config, case.url));
        } else try expect.failure(error.InvalidControlSetting, side_band.allowedControl(gpa, &config, case.url));
    }
}
