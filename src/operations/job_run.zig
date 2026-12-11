const std = @import("std");
const sdk = @import("../sdk.zig");
const store = @import("../store.zig");
const registry = @import("../server/registry.zig");
const fetched = @import("../model/fetched.zig");
const public = @import("../publr/operations/job.zig");
const job_results = @import("../sdk/job_results.zig");
const job_answer = @import("../model/job_answer.zig");
const background_work = @import("../sdk/background_work.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;

pub const Run = struct {
    pub const shape = public.Run;
    pub const name = shape.name;
    pub const operator_only = shape.operator_only;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.db.transaction_depth >= 1);

        if (ctx.caller != .system) {
            return error.Denied;
        }

        if (!ctx.test_clock) {
            return ctx.fail(not_a_test_site);
        }

        const named = try named_job(ctx, in.job);
        const answers = try answers_of(ctx, in.fetched);
        // JSON at the edge: the input as the job queue stores and matches it.
        const input = if (named.declared.schedule.len > 0)
            job_results.scheduled_input
        else
            try in.input.to_text(ctx.arena);

        if (input.len == 0 or input.len > store.job_queue.input_bytes_max) {
            return error.Invalid;
        }

        const work = if (named.declared.work.len > 0) try background_work.start(ctx, .{
            .label = named.declared.work,
        }) else 0;
        var ticket_buffer: [job_answer.ticket_len]u8 = undefined;
        const ticket = if (named.declared.answers)
            try job_results.begin(ctx, &ticket_buffer, named.plugin, named.name, input)
        else
            "";

        try store.job_queue.push(ctx.db, .{
            .plugin = named.plugin,
            .name = named.name,
            .input = input,
            .due_at_ms = ctx.now_ms,
            .now_ms = ctx.now_ms,
            .language = ctx.language_queued(),
            .ticket = ticket,
            .work = work,
            .fetched = answers,
        });

        return .{};
    }
};

const Named = struct {
    plugin: []const u8,
    name: []const u8,
    declared: registry.SDK.jobs.Declared,
};

/// `<plugin>.<job>` split and found; refused for a job only core starts (a webhook's run, an
/// `on` hook's) or one the plugin does not have.
fn named_job(ctx: *Ctx, job: []const u8) Error!Named {
    std.debug.assert(ctx.now_ms >= 0);
    std.debug.assert(job.len <= 4096);

    const dot = std.mem.indexOfScalar(u8, job, '.') orelse return error.Invalid;
    const plugin = job[0..dot];
    const name = job[dot + 1 ..];
    const core_only = std.mem.startsWith(u8, name, "webhook_") or
        std.mem.indexOfScalar(u8, name, ':') != null;

    if (plugin.len == 0 or name.len == 0 or core_only) {
        return error.NotFound;
    }

    return .{
        .plugin = plugin,
        .name = name,
        .declared = registry.SDK.jobs.declared_job(ctx, plugin, name) orelse return error.NotFound,
    };
}

/// The answers file read and checked, kept as given.
fn answers_of(ctx: *Ctx, path: []const u8) Error![]const u8 {
    std.debug.assert(fetched.bytes_max > 0);

    if (path.len == 0 or path.len > 4096) {
        return error.Invalid;
    }

    const limit: std.Io.Limit = .limited(fetched.bytes_max);
    const text = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, limit) catch |err| {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => ctx.fail(unreadable),
        };
    };

    _ = try fetched.parse(ctx.arena, text);

    return text;
}

const not_a_test_site: sdk.operation.Failure = .{
    .name = "NotATestSite",
    .status = 409,
    .message = "Only on a test site: this computer, plain http at localhost, not a copy",
};

const unreadable: sdk.operation.Failure = .{
    .name = "Unreadable",
    .status = 400,
    .message = "The --fetched file could not be read on this machine, or is over 4 MiB",
};
