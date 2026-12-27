//! A program that holds relic and runs a repository's hooks, for the suite:
//! what hooks say through it goes to its own standard error, which a test
//! hands it as a log that has lines already.
//!
//! It takes the event's name, and runs in the repository.
//!
//! `zig build test` builds this and hands the tests its path when they run
//! (`testing/helpers.zig`).

const std = @import("std");
const Repository = @import("relic").repo.Repository;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.NoEvent;
    var repo = try Repository.open(init.gpa, io, std.Io.Dir.cwd(), .{});
    defer repo.deinit(io);
    var runner = try repo.hookRunner(io, .{ .environ = init.environ_map }, .{ .output = .inherit });
    defer runner.deinit();
    const ran = try runner.run(io, args[1], .{});
    if (!ran.succeeded()) return error.HookFailed;
}
