const publr = @import("publr");
const std = @import("std");

pub const In = struct {
    /// What to price
    item: []const u8,
};

pub const Out = struct {
    /// The item priced
    item: []const u8,
    /// Its price, in cents
    cents: u32,
};

/// Prices an item for a page waiting for it; "none" has no price and fails.
fn run(ctx: *publr.QueueCtx, in: In) publr.Error!Out {
    std.debug.assert(in.item.len <= 4096);
    std.debug.assert(ctx.now().ms >= 0);

    if (std.mem.eql(u8, in.item, "none")) {
        return error.NotFound;
    }

    return .{
        .item = in.item,
        .cents = @intCast(in.item.len * 100),
    };
}

/// Prices an item for whoever waits: a template's `call` in a dynamic island.
pub const job = publr.job.define(In, .{
    .name = "quote",
    .ephemeral = true,
    .timeout_ms = 10_000,
    .run = run,
});
