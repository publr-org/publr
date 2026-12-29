//! A command whose answer is only not ready yet (`BeingMade`: a copy a thread makes) is run
//! again here in a moment, the request waiting without holding anyone else (`again_in`), so
//! whoever sent it gets the answer itself, never "ask again": Publr AI and the `publr`
//! command over `/api/cli`, agents over `/mcp`. After `tries_max` it answers as it is.

const std = @import("std");
const http = @import("../lib/http.zig");

const allocator = std.heap.page_allocator;

/// How long the request waits before the command runs again, and how many times at most.
pub const pause_ms: u32 = 250;
pub const tries_max: u32 = 120;

/// Whether the request waits to run its command again; the handler returns at once then.
pub fn waits(ctx: *http.Context, failure: []const u8) error{OutOfMemory}!bool {
    std.debug.assert(pause_ms > 0);
    std.debug.assert(failure.len <= 256);

    if (!std.mem.eql(u8, failure, "BeingMade")) {
        return false;
    }

    return again(ctx);
}

/// The request routed again in `pause_ms`, whatever it waits for (a copy's server starting),
/// at most `tries_max` times; false once it has been, or where it cannot wait.
pub fn again(ctx: *http.Context) error{OutOfMemory}!bool {
    std.debug.assert(pause_ms > 0);
    std.debug.assert(tries_max > 0);

    const tries = if (ctx.worked()) |work| (Pause.of(work) orelse return false).tries else 0;

    if (tries >= tries_max) {
        return false;
    }

    const pause = try allocator.create(Pause);

    pause.* = .{
        .tries = tries + 1,
    };

    // Dropped error: with every waiting place taken it answers as it is.
    const waiting = ctx.again_in(&pause.work, pause_ms) catch false;

    if (!waiting) {
        allocator.destroy(pause);
    }

    return waiting;
}

const Pause = struct {
    work: http.Work = .{
        .run = &run,
        .release = &release,
    },
    tries: u32,

    fn of(work: *http.Work) ?*Pause {
        if (work.release != &release) {
            return null;
        }

        return @fieldParentPtr("work", work);
    }

    /// Never called: nothing runs while the request pauses.
    fn run(work: *http.Work) void {
        std.debug.assert(work.release == &release);
        std.debug.assert(!work.done.load(.acquire));
    }

    fn release(work: *http.Work) void {
        const pause: *Pause = @fieldParentPtr("work", work);

        std.debug.assert(pause.tries > 0);
        std.debug.assert(pause.tries <= tries_max);

        allocator.destroy(pause);
    }
};
