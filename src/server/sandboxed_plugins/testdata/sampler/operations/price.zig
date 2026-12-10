//! An item's price from the `quote` job, queued by code: asked for, it is queued again (any
//! waiting run taken back first); either way it answers the result so far.
//!
//! Example:
//!   in: { "item": "tea", "ask": true }
//!   out: { "state": "waiting", "cents": 0, "why": "" }
const publr = @import("publr");
const std = @import("std");

const Quote = @import("../jobs/quote.zig");

pub const In = struct {
    /// What to price
    item: []const u8,
    /// Queue a run of `quote` for it
    ask: bool = false,
};

pub const Out = struct {
    /// `none`, `waiting`, `done` or `failed`
    state: []const u8,
    /// Its price, in cents, once done
    cents: u32 = 0,
    /// Why it failed
    why: []const u8 = "",
};

fn run(ctx: *publr.Ctx, in: In) publr.Error!Out {
    std.debug.assert(in.item.len <= 4096);
    std.debug.assert(ctx.now().ms >= 0);

    const quoted: Quote.In = .{
        .item = in.item,
    };

    if (in.ask) {
        try ctx.dequeue(Quote.job, quoted);
        try ctx.queue(Quote.job, quoted, .{});
    }

    return switch (try ctx.result(Quote.job, quoted)) {
        .none => .{
            .state = "none",
        },
        .waiting => .{
            .state = "waiting",
        },
        .done => |out| .{
            .state = "done",
            .cents = out.cents,
        },
        .failed => |why| .{
            .state = "failed",
            .why = why,
        },
    };
}

pub const operation = publr.operation.define(In, Out, .{
    .name = "price",
    .kind = .write,
    .run = run,
});
