//! A plugin's own jobs queued, taken back and their results read: `ctx.queue`,
//! `ctx.dequeue` and `ctx.result`, the same calls compiled in and installed (`job.queue`,
//! `job.dequeue`, `job.result`). A job and its input name its runs and its result: to move a
//! waiting run, take it back and queue the new one.
//!
//!     try ctx.dequeue(Remind, .{ .cart = cart });
//!     try ctx.queue(Remind, .{ .cart = cart }, .{ .at = ctx.now().add_minutes(60) });
const std = @import("std");
const job_define = @import("plugin/job_define.zig");
const operations = @import("operations/job.zig");
const Ctx = @import("ctx.zig").Ctx;
const Error = @import("operation.zig").Error;
const Json = @import("operation.zig").Json;

pub const When = job_define.When;
pub const Result = job_define.Result;
pub const OutOf = job_define.OutOf;

/// `Job` queued for `in`, in this call's write: a rolled-back write queues nothing.
pub fn queue(ctx: *Ctx, comptime Job: type, in: Job.Input, when: job_define.When) Error!void {
    comptime std.debug.assert(job_define.is_job(Job));

    if (comptime job_define.schedule_of_job(Job).len > 0) {
        @compileError("job " ++ Job.verb ++ " runs on its `.schedule`: the clock queues it, " ++
            "never code");
    }

    _ = try ctx.call(operations.Queue, .{
        .job = Job.verb,
        .input = try input_of(ctx, Job, in),
        .at_ms = if (when.at) |at| at.ms else 0,
    });
}

/// Every waiting run of `Job` for `in` taken back; one running now finishes.
pub fn dequeue(ctx: *Ctx, comptime Job: type, in: Job.Input) Error!void {
    comptime std.debug.assert(job_define.is_job(Job));

    _ = try ctx.call(operations.Dequeue, .{
        .job = Job.verb,
        .input = try input_of(ctx, Job, in),
    });
}

/// What the plugin's runs of `Job` for `in` returned: `.none`, `.waiting`, `.done` with the
/// value, or `.failed` with why.
pub fn result(
    ctx: *Ctx,
    comptime Job: type,
    in: Job.Input,
) Error!job_define.Result(job_define.OutOf(Job)) {
    comptime std.debug.assert(job_define.is_job(Job));

    const Out = job_define.OutOf(Job);

    if (comptime Out == void) {
        @compileError("job " ++ Job.verb ++ " returns nothing, so it has no result: its " ++
            "`run` returns `publr.Error!Out` to leave one");
    }

    const kept = try ctx.call(operations.Result, .{
        .job = Job.verb,
        .input = try input_of(ctx, Job, in),
    });

    if (std.mem.eql(u8, kept.state, "waiting")) {
        return .waiting;
    }

    if (std.mem.eql(u8, kept.state, "failed")) {
        return .{
            .failed = kept.why,
        };
    }

    if (!std.mem.eql(u8, kept.state, "done")) {
        return .none;
    }

    const kept_result = kept.result orelse return error.Invalid;
    const value = kept_result.as(Out, ctx.arena()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A result kept by an older build of the job, which reads no more.
        else => return error.Invalid,
    };

    return .{
        .done = value,
    };
}

/// A job's input as the queue keeps it: its value, `{}` for none.
fn input_of(ctx: *Ctx, comptime Job: type, in: Job.Input) Error!Json {
    comptime std.debug.assert(job_define.is_job(Job));

    if (comptime Job.Input == void) {
        return .object;
    }

    return Json.of(ctx.arena(), in) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Invalid,
    };
}
