//! What a project that depends on relic and calls neither `lfs` nor `net`
//! writes: `relic` alone, over the packages every project fetches. A remote is
//! a path, or one its programs reach.
const relic = @import("relic");

pub fn main() void {
    _ = &relic.transport.clone.clone;
    _ = &relic.transport.fetch.fetch;
    _ = &relic.transport.push.push;
    _ = &relic.transport.Session.open;
    const means: relic.transport.Means = .none;
    _ = means;
    // Which paths a command is about is made with the module that reads them.
    _ = &relic.repo.pathspec.parse;
}
