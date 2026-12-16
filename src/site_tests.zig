//! A site's own tests (`publr test`), as a module and, for work on the runner itself, as a
//! program of its own (`zig build site-tests`) that builds in seconds.

const std = @import("std");

pub const run = @import("site_tests/run.zig").run;
pub const Site = @import("site_tests/engine.zig").Site;
pub const compare = @import("site_tests/compare.zig");

pub fn main(init: std.process.Init) !u8 {
    var buffer: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    std.debug.assert(args.len > 0);

    return run(init, &out.interface, @ptrCast(args[1..]), "", null);
}

test {
    _ = @import("site_tests/run.zig");
    _ = @import("site_tests/engine.zig");
    _ = @import("site_tests/browser.zig");
    _ = @import("site_tests/connection.zig");
    _ = @import("site_tests/report.zig");
    _ = @import("site_tests/past.zig");
    _ = @import("site_tests/compare.zig");
}
