//! A run of background work from start to end: three items, the third failed.
//!
//! Example:
//!   in: {}
//!   out: { "run": 7 }
const publr = @import("publr");
const std = @import("std");

pub const In = struct {};

pub const Out = struct {
    /// The run's id
    run: i64,
};

fn run(ctx: *publr.Ctx, in: In) publr.Error!Out {
    _ = in;
    std.debug.assert(ctx.now().ms >= 0);

    const work = ctx.work();
    const id = try work.start(.{
        .label = "Counting to three",
        .cause = "The sampler was asked",
        .total = 3,
    });

    try work.step(id, 2, 0);
    try work.fail(id, "three", "The sampler stops at two");
    try work.step(id, 3, 0);
    try work.finish(id, .done);

    return .{
        .run = id,
    };
}

pub const operation = publr.operation.define(In, Out, .{
    .name = "work",
    .kind = .write,
    .run = run,
});
