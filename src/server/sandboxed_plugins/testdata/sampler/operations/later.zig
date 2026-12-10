//! Queues a note to be written later, by a job, and says so under the admin's bell.
//!
//! Example:
//!   in: { "note": "Remember" }
//!   out: { "queued": true }
const publr = @import("publr");
const std = @import("std");

const WriteNote = @import("../jobs/write_note.zig");

pub const In = struct {
    /// What the note says
    note: []const u8,
};

pub const Out = struct {
    /// Whether the job was queued
    queued: bool,
};

fn run(ctx: *publr.Ctx, in: In) publr.Error!Out {
    std.debug.assert(in.note.len <= 4096);
    std.debug.assert(ctx.now().ms >= 0);

    try ctx.queue(WriteNote.job, .{
        .note = in.note,
    }, .{});
    try ctx.notify(.{
        .title = "A note is on its way",
        .text = in.note[0..@min(in.note.len, 500)],
    });

    return .{
        .queued = true,
    };
}

pub const operation = publr.operation.define(In, Out, .{
    .name = "later",
    .kind = .write,
    .run = run,
});
