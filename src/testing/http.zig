//! Test-only: how the suite's own web servers answer. A test server accepts
//! its connections itself and gives each to uplink's server (`serve`), which
//! reads the requests and frames the answers; what a request gets, the test
//! says through an `Exchange`. Besides an answer, that can be what no server
//! means to do and a client has to take: to hang up with nothing said
//! (`hangUp`), or to stop halfway through a body (`cut`).

const std = @import("std");
const uplink = @import("uplink");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Header = std.http.Header;

/// One request on a connection, and the answer it gets.
pub const Exchange = struct {
    io: Io,
    request: *uplink.server.Request,
    response: *uplink.server.Response,
    stream: Io.net.Stream,
    /// How many requests the connection carried before this one.
    earlier: u32,
    /// Whether the answer is lost: `respond` hangs up instead.
    lost: bool = false,

    /// An answer's head.
    pub const Options = struct {
        status: std.http.Status = .ok,
        /// Off, the answer says it closes the connection, and does.
        keep_alive: bool = true,
        /// A length among them is left out: it is counted from the body.
        headers: []const Header = &.{},
    };

    /// Whether the request's method is `method`.
    pub fn is(x: *const Exchange, method: uplink.Method) bool {
        return x.request.method.eql(method);
    }

    /// The request's whole body, as it was sent: its coding left on.
    pub fn body(x: *Exchange, arena: Allocator) ![]u8 {
        return x.request.collect(arena, x.io, .limited(1 << 30));
    }

    /// Answer with `text`.
    pub fn respond(x: *Exchange, text: []const u8, options: Options) !void {
        if (x.lost) return x.hangUp();
        try x.head(options);
        try x.response.send(x.io, text);
    }

    /// The body of an answer that is written as it is made, in chunks.
    pub fn streaming(x: *Exchange, options: Options) !*Io.Writer {
        try x.head(options);
        return x.response.writer(x.io);
    }

    fn head(x: *Exchange, options: Options) !void {
        x.response.status = options.status;
        if (!options.keep_alive) x.response.closeAfter();
        for (options.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "content-length")) continue;
            try x.response.header(h.name, h.value);
        }
    }

    /// Announce the whole of `text`, send the first half, and close.
    pub fn cut(x: *Exchange, text: []const u8) !void {
        x.response.closeAfter();
        try x.response.setLength(text.len);
        const out = try x.response.writer(x.io);
        try out.writeAll(text[0 .. text.len / 2]);
        try x.response.flush(x.io);
        return error.CutShort;
    }

    /// Close the connection with nothing said. The error is the handler's to
    /// end with: what the server would say of it finds the stream closed.
    pub fn hangUp(x: *Exchange) error{HungUp} {
        // A stream its client closed already is as good as hung up.
        x.stream.shutdown(x.io, .both) catch {};
        return error.HungUp;
    }
};

/// Serve `stream`, which is closed after, until either end closes it: each
/// request is answered by `to.answer(exchange)`, and one that fails ends the
/// connection, with a 500 where nothing was said yet.
pub fn serve(gpa: Allocator, io: Io, stream: Io.net.Stream, to: anytype) void {
    var connection: Connection(@TypeOf(to)) = .{ .to = to, .stream = stream };
    var server: uplink.Server = .init(gpa, &connection.handler, .{
        .limits = .{ .max_head = .literal("64KiB"), .max_fields = 100 },
        // The tests time their clients, and a loaded machine is no reason
        // to hang up on one.
        .timeouts = .{ .head = null, .idle = null, .activity = null },
        // What came is what the test is shown.
        .decompress = false,
        // A request is carried out whoever waits for it: the log is read after.
        .cancel_gone = false,
    });
    defer server.deinit(io);
    server.serveConnection(io, stream);
}

fn Connection(comptime To: type) type {
    return struct {
        to: To,
        stream: Io.net.Stream,
        handler: uplink.server.Handler = .{ .handleFn = handle },
        requests: u32 = 0,

        fn handle(h: *uplink.server.Handler, io: Io, request: *uplink.server.Request, response: *uplink.server.Response) anyerror!void {
            const c: *@This() = @alignCast(@fieldParentPtr("handler", h));
            var exchange: Exchange = .{ .io = io, .request = request, .response = response, .stream = c.stream, .earlier = c.requests };
            c.requests += 1;
            return c.to.answer(&exchange);
        }
    };
}
