const publr = @import("publr");
const std = @import("std");

const Notes = @import("../records/notes.zig");

pub const In = struct {
    /// The note, by id
    note: []const u8,
};

fn run(ctx: *publr.QueueCtx, in: In) publr.Error!void {
    std.debug.assert(in.note.len > 0);
    std.debug.assert(ctx.now().ms >= 0);

    // Read as it is now: one gone or in the trash reminds of nothing.
    const note = Notes.record.get(ctx, in.note, .{}) catch |err| {
        return if (err == error.NotFound) {} else err;
    };

    ctx.log(.info, "job remind: {s} is due", .{note.value.note});
}

/// Half an hour before a note's reminder time: queued again on every write to the note.
pub const job = publr.job.define(In, .{
    .name = "remind",
    .run = run,
});

/// A note written or moved, by anyone and through any call: its waiting reminder taken back
/// and, when it has a time and is out of the trash, queued half an hour before it.
fn queued(ctx: *publr.Ctx, id: []const u8) publr.Error!void {
    std.debug.assert(id.len > 0);

    try ctx.dequeue(job, .{
        .note = id,
    });

    // In the trash, or gone for good: nothing to remind of.
    const note = Notes.record.get(ctx, id, .{}) catch |err| {
        return if (err == error.NotFound) {} else err;
    };
    const at = note.value.remind_at orelse return;

    try ctx.queue(job, .{
        .note = id,
    }, .{
        .at = at.add_minutes(-30),
    });
}

/// Queues the note's reminder for its time
pub fn created(
    ctx: *publr.Ctx,
    _: *publr.operations.record.Create.In,
    out: *const publr.operations.record.Create.Out,
) publr.Error!void {
    return queued(ctx, out.id);
}

/// Moves the note's reminder to its new time
pub fn saved(
    ctx: *publr.Ctx,
    in: *publr.operations.record.Save.In,
    _: *const publr.operations.record.Save.Out,
) publr.Error!void {
    return queued(ctx, in.id);
}

/// Takes the reminder back when the note goes to the trash, queues it again when it comes back
pub fn transitioned(ctx: *publr.Ctx, moved: publr.record.Transitioned) publr.Error!void {
    return queued(ctx, moved.record);
}
