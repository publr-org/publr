//! What a job returns, kept by job and input for whoever started its run: code's runs are
//! the plugin's (`ctx.result(Job, in)`), a template's `call` the visitor's
//! (`adapters/apps/job_calls.zig`). A plugin's result waits from when its run is queued and
//! stays until the same job and input runs again.
const std = @import("std");
const job_answers = @import("../store/job_answers.zig");
const job_answer = @import("../model/job_answer.zig");
const sdk = @import("../sdk.zig");
const Error = @import("../lib/db.zig").Error;
const job_queue = @import("../store/job_queue.zig");
const work_store = @import("../store/background_work.zig");
const background_work = @import("background_work.zig");

/// What a repeating job runs with: no input.
pub const scheduled_input = "{}";
/// The app a plugin's own results are kept under: no app is named so.
const plugin_app = ":plugin";

/// The ticket of `plugin`'s result of job `name` for `input`.
pub fn ticket_of(
    out: *[job_answer.ticket_len]u8,
    plugin: []const u8,
    name: []const u8,
    input: []const u8,
) []const u8 {
    std.debug.assert(plugin.len > 0 and name.len > 0);
    std.debug.assert(input.len > 0);

    return job_answer.ticket_of(out, plugin_app, plugin, name, input);
}

/// A run of `plugin`'s job queued: its result waits from now, any earlier one replaced.
pub fn begin(
    ctx: *sdk.Ctx,
    out: *[job_answer.ticket_len]u8,
    plugin: []const u8,
    name: []const u8,
    input: []const u8,
) Error![]const u8 {
    std.debug.assert(plugin.len > 0 and name.len > 0);
    std.debug.assert(ctx.now_ms >= 0);

    const ticket = ticket_of(out, plugin, name, input);

    try job_answers.begin(ctx.db, .{
        .ticket = ticket,
        .plugin = plugin,
        .name = name,
        .now_ms = ctx.now_ms,
        .timeout_at_ms = 0,
    });

    return ticket;
}

/// The waiting runs of `plugin`'s job for `input` taken back: their result no longer waits.
pub fn drop(ctx: *sdk.Ctx, plugin: []const u8, name: []const u8, input: []const u8) Error!void {
    std.debug.assert(plugin.len > 0 and name.len > 0);
    std.debug.assert(input.len > 0);

    var buffer: [job_answer.ticket_len]u8 = undefined;

    try job_answers.drop_pending(ctx.db, ticket_of(&buffer, plugin, name, input));
}

/// `plugin`'s result of job `name` for `input`, as kept; null when no run was queued.
pub fn read(
    ctx: *sdk.Ctx,
    plugin: []const u8,
    name: []const u8,
    input: []const u8,
) Error!?job_answers.Answer {
    std.debug.assert(plugin.len > 0 and name.len > 0);
    std.debug.assert(input.len > 0);

    var buffer: [job_answer.ticket_len]u8 = undefined;

    return job_answers.find(ctx.db, ctx.arena, ticket_of(&buffer, plugin, name, input));
}

/// `ctx.dequeue`: the waiting runs of `plugin`'s job `name` for `input` taken back, each one's
/// run of background work ended as stopped, its result no longer waiting.
pub fn take_back(
    ctx: *sdk.Ctx,
    plugin: []const u8,
    name: []const u8,
    input: []const u8,
) job_queue.Error!void {
    std.debug.assert(plugin.len > 0 and name.len > 0);
    std.debug.assert(input.len > 0);

    const works = try job_queue.take_back(ctx.db, ctx.arena, plugin, name, input, ctx.now_ms);

    for (works) |work| {
        try work_store.finish(ctx.db, work, .stopped, ctx.now_ms);
    }

    if (works.len > 0) {
        background_work.changed(ctx);
    }

    try drop(ctx, plugin, name, input);
}
