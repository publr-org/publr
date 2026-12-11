//! `call(name, input)` naming a plugin's job that returns a value (its result): the first
//! draw of a dynamic island queues it for this visitor and reads
//! `pending`; the island is watched for the answer and drawn again when it arrives, reading
//! `answered` or `failed`. The same app, visitor, job and input find the same run, kept a
//! short while: a reload reads it; a hard refresh (`Cache-Control: no-cache`) asks again.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const registry = @import("../../server/registry.zig");
const job_define = @import("../../publr/plugin/job_define.zig");
const job_answer = @import("../../model/job_answer.zig");
const store = @import("../../store.zig");
const json = @import("../../lib/json.zig");
const context_module = @import("context.zig");

const Context = context_module.Context;
const Entry = Context.Entry;

/// A plugin's job that returns a value, for whoever waits for it.
pub const Found = struct {
    plugin: []const u8,
    name: []const u8,
};

const only_dynamic_islands = "Only a dynamic island waits for a job's answer: " ++
    "put this call in a component drawn with `dynamic`";
const not_in_app = "This app does not use the plugin that answers it";
const too_many = "Too many calls: try again in a minute";
const timed_out = "Timed out";

/// The job returning a value that `name` (`<plugin>.<job>`) names, compiled in or installed,
/// one the clock queues left out; null when it names none, an operation perhaps.
pub fn find(ctx: *const Context, name: []const u8) ?Found {
    std.debug.assert(name.len > 0);

    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return null;
    const plugin = name[0..dot];
    const verb = name[dot + 1 ..];

    if (plugin.len == 0 or verb.len == 0) {
        return null;
    }

    const compiled = registry.native_plugins;

    inline for (compiled.merged_jobs, compiled.merged_job_owners) |Job, owner| {
        const returns = comptime job_define.OutOf(Job) != void and
            job_define.schedule_of_job(Job).len == 0;

        if (returns) {
            if (std.mem.eql(u8, plugin, owner) and std.mem.eql(u8, verb, Job.verb)) {
                return .{
                    .plugin = owner,
                    .name = Job.verb,
                };
            }
        }
    }

    const sandboxed = ctx.project.sandboxed_plugins orelse return null;
    const declared = sandboxed.job_of(plugin, verb) orelse return null;

    if (!declared.answers or declared.schedule.len > 0) {
        return null;
    }

    return .{
        .plugin = plugin,
        .name = declared.name,
    };
}

/// What the job answered this visitor for `given`, queued on the first draw: `pending`
/// until it comes, then `answered` (its answer as `data`) or `failed`.
pub fn wait(ctx: *const Context, found: Found, given: std.json.Value) !Entry {
    std.debug.assert(found.plugin.len > 0);
    std.debug.assert(given != .number_string);

    var entry = try ctx.reference(&.{});
    const watched = ctx.watched orelse return failed(entry, only_dynamic_islands);

    if (!uses(ctx, found.plugin)) {
        return failed(entry, not_in_app);
    }

    const full = try std.fmt.allocPrint(ctx.arena, "{s}.{s}", .{ found.plugin, found.name });
    // The ticket is named by the input's text.
    // JSON at the edge: the job's input as the queue stores it (`job_queue.input`).
    const input = try std.json.Stringify.valueAlloc(ctx.arena, given, .{});
    var buffer: [job_answer.ticket_len]u8 = undefined;
    const ticket = job_answer.ticket_of(
        &buffer,
        ctx.app.spec.name,
        ctx.visitor_id,
        full,
        input,
    );
    const connection = ctx.project.connection;
    const now_ms = sdk.context.wall_clock_ms(ctx.project.io);

    // A hard refresh asks again: what came before is let go.
    if (hard_refresh(ctx)) {
        try store.job_answers.forget(connection, ticket);
    }

    const kept = try store.job_answers.find(connection, ctx.arena, ticket);

    if (kept) |answer| {
        return read(ctx, watched, entry, ticket, answer, now_ms);
    }

    if (!allowed(ctx, full, now_ms)) {
        return failed(entry, too_many);
    }

    try ask(ctx, found, ticket, input, now_ms);
    follow(watched, ticket);
    entry.state = @tagName(job_answer.State.pending);

    return entry;
}

/// A kept answer as the island reads it now; a pending one past its time has failed.
fn read(
    ctx: *const Context,
    watched: *context_module.Watched,
    blank: Entry,
    ticket: []const u8,
    answer: store.job_answers.Answer,
    now_ms: i64,
) !Entry {
    std.debug.assert(ticket.len > 0);

    var entry = blank;
    const state = std.meta.stringToEnum(job_answer.State, answer.state) orelse .failed;

    switch (state) {
        .pending => {
            if (now_ms >= answer.timeout_at) {
                return failed(entry, timed_out);
            }

            follow(watched, ticket);
            entry.state = @tagName(job_answer.State.pending);

            return entry;
        },
        .failed => {
            return failed(entry, if (answer.@"error".len > 0) answer.@"error" else timed_out);
        },
        .answered => {
            // JSON at the edge: the job's answer as `job_answers` stores it.
            const document = json.parse(std.json.Value, ctx.arena, answer.answer, .{}) catch {
                return failed(entry, "Its answer no longer reads");
            };

            // An answer that is not an object reads as `{ value: <it> }`.
            entry.data = .{
                .arena = ctx.arena,
                .document = if (document == .object) document else try wrapped(ctx, document),
            };
            entry.state = @tagName(job_answer.State.answered);

            return entry;
        },
    }
}

fn wrapped(ctx: *const Context, value: std.json.Value) !std.json.Value {
    var object: std.json.ObjectMap = .empty;

    try object.put(ctx.arena, "value", value);

    return .{
        .object = object,
    };
}

/// The answer waited for, and its job queued, together: one run per ticket.
fn ask(
    ctx: *const Context,
    found: Found,
    ticket: []const u8,
    input: []const u8,
    now_ms: i64,
) !void {
    std.debug.assert(ticket.len == job_answer.ticket_len);
    std.debug.assert(input.len <= store.job_queue.input_bytes_max);

    const connection = ctx.project.connection;
    // Someone waits: the run has a short time, retries included.
    const timeout_at_ms = now_ms + job_define.waited_timeout_ms;
    var transaction = try connection.transaction();
    errdefer transaction.rollback();

    const new = try store.job_answers.ask(connection, .{
        .ticket = ticket,
        .plugin = found.plugin,
        .name = found.name,
        .now_ms = now_ms,
        .timeout_at_ms = timeout_at_ms,
    });

    if (new) {
        try store.job_queue.push(connection, .{
            .plugin = found.plugin,
            .name = found.name,
            .input = input,
            .due_at_ms = now_ms,
            .now_ms = now_ms,
            .timeout_at_ms = timeout_at_ms,
            .ticket = ticket,
        });
    }

    try transaction.commit();
}

/// The island is watched for the answer: drawn again the moment it arrives.
fn follow(watched: *context_module.Watched, ticket: []const u8) void {
    std.debug.assert(ticket.len == job_answer.ticket_len);

    var buffer: [job_answer.key_prefix.len + job_answer.ticket_len]u8 = undefined;
    const key = std.fmt.bufPrint(&buffer, "{s}{s}", .{ job_answer.key_prefix, ticket }) catch {
        unreachable;
    };

    watched.deps.record_key(key);
    watched.waiting = true;
}

/// Whether the app may start `plugin`'s jobs: every plugin when it lists none.
fn uses(ctx: *const Context, plugin: []const u8) bool {
    std.debug.assert(plugin.len > 0);

    const listed = ctx.app.spec.plugins orelse return true;

    for (listed) |name| {
        if (std.mem.eql(u8, name, plugin)) {
            return true;
        }
    }

    return false;
}

/// A new wait counts against the visitor's limit for the job.
fn allowed(ctx: *const Context, job: []const u8, now_ms: i64) bool {
    std.debug.assert(job.len > 0);

    const limits = ctx.project.limits orelse return true;
    const subject = if (ctx.visitor_id.len > 0) ctx.visitor_id else return true;

    return limits.take(subject, job, sdk.limits.general_per_minute, now_ms).allowed;
}

fn failed(blank: Entry, why: []const u8) Entry {
    std.debug.assert(why.len > 0);

    var entry = blank;

    entry.state = @tagName(job_answer.State.failed);
    entry.failure = why;

    return entry;
}

/// Whether the browser asked past every cache: a hard refresh sends `Cache-Control:
/// no-cache` on every request of that load, a page's own fetches and a normal reload never.
fn hard_refresh(ctx: *const Context) bool {
    const request = ctx.request orelse return false;
    const control = request.header("cache-control") orelse "";
    const pragma = request.header("pragma") orelse "";

    std.debug.assert(control.len <= 1 << 16);

    return std.mem.indexOf(u8, control, "no-cache") != null or
        std.mem.eql(u8, pragma, "no-cache");
}
