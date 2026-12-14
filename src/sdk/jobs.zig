//! Queued jobs (`publr.job.define`) run by the worker (`publr queue-run`): the due ones
//! claimed, each run as its plugin alone (the caller `ctx.as_plugin()` makes), then removed,
//! or moved later when it fails, until its last attempt keeps it as failed and tells the
//! job's `on_failure`.
const std = @import("std");
const public_operation = @import("../publr/operation.zig");
const host_of = @import("plugin/context.zig").host_of;
const sdk = @import("../sdk.zig");
const job_queue = @import("../store/job_queue.zig");
const job_answers = @import("../store/job_answers.zig");
const job_answer = @import("../model/job_answer.zig");
const results = @import("job_results.zig");
const cron = @import("../publr/model/cron.zig");
const deps = @import("../lib/deps.zig");
const job_define = @import("../publr/plugin/job_define.zig");
const webhook_define = @import("../publr/plugin/webhook_define.zig");
const hook_runs = @import("hook_runs.zig");
const plugin_context = @import("plugin/context.zig");
const store_settings = @import("../store/settings.zig");
const zone = @import("../lib/zone.zig");
const language = @import("../operations/user/language.zig");
const JobWrite = @import("job_write.zig").JobWrite;
const background_work = @import("background_work.zig");
const plugin_memory = @import("plugin_memory.zig");

const Ctx = sdk.Ctx;
const HostApi = plugin_context.HostApi;
const QueueCtx = @import("plugin/queue.zig").QueueCtx;
const Json = @import("../publr/operation.zig").Json;

/// How long a run holds its job: longer than any job should take, short enough that one
/// lost to a crash runs again soon.
pub const claim_ms: i64 = 5 * 60 * 1000;

/// The administrator's schedule and pause for a repeating job, kept under `schedule_key`.
pub const Schedule = struct {
    /// Cron over the job's own `.schedule`; empty keeps the job's.
    schedule: []const u8 = "",
    paused: bool = false,
};

/// Where a repeating job's `Schedule` is kept among the site's settings.
pub fn schedule_key(
    arena: std.mem.Allocator,
    plugin: []const u8,
    name: []const u8,
) error{OutOfMemory}![]const u8 {
    std.debug.assert(plugin.len > 0 and name.len > 0);
    std.debug.assert(plugin.len + name.len < 1024);

    return std.fmt.allocPrint(arena, "job_schedule:{s}.{s}", .{ plugin, name });
}

/// The setting that names the site's time zone (`Europe/Warsaw`); UTC without it.
pub const zone_key = "time_zone";

/// The rule of the site's time zone.
pub fn zone_rule(ctx: *Ctx) job_queue.Error![]const u8 {
    std.debug.assert(ctx.now_ms >= 0);
    std.debug.assert(zone_key.len > 0);

    const name = try store_settings.get(ctx.db, ctx.arena, zone_key) orelse return "UTC0";

    return zone.rule_of(name) orelse "UTC0";
}

/// The first moment after `now_ms` a job on `schedule` runs, read on the clock of the zone
/// with `rule`; null when none comes.
pub fn next_in_zone(schedule: job_define.Cron, now_ms: i64, rule: []const u8) ?i64 {
    std.debug.assert(now_ms >= 0);
    std.debug.assert(rule.len > 0);

    var local = schedule.next_after(now_ms + zone.offset_ms(rule, now_ms)) orelse return null;
    var utc = zone.utc_of(rule, local);

    // A clock turned back can put the next moment before now: the one after it, then.
    while (utc <= now_ms) {
        local = schedule.next_after(local) orelse return null;
        utc = zone.utc_of(rule, local);
    }

    std.debug.assert(utc > now_ms);

    return utc;
}

pub fn Jobs(comptime SDK: type, comptime registry: sdk.Registry) type {
    comptime std.debug.assert(registry.jobs.len == registry.job_owners.len);

    return struct {
        /// The due jobs run, up to `max`; answers how many ran, failed or not.
        pub fn drain(ctx: *Ctx, max: u32) job_queue.Error!u32 {
            std.debug.assert(ctx.db.transaction_depth == 0);
            std.debug.assert(max > 0 and max <= job_queue.take_max);

            const claimed = try job_queue.claim(ctx.db, ctx.arena, ctx.now_ms, claim_ms, max);
            const site = language.site_speaks(ctx) catch |err| blk: {
                std.log.warn("jobs: the site's language not read: {t}", .{err});
                break :blk "";
            };

            for (claimed) |job| {
                _ = ctx.allocate_operation_id();
                ctx.job_answer = "";

                // The run is the author of what it changes (`job:<plugin>.<name>`).
                ctx.job = std.fmt.allocPrint(ctx.arena, "{s}.{s}", .{ job.plugin, job.name }) catch
                    return error.OutOfMemory;
                defer ctx.job = "";

                // Its stubbed outside answers, its own alone: the next run has its own or none.
                ctx.fetched = job.fetched;
                defer ctx.fetched = "";

                // Its `ctx.t` speaks the language it was queued with, else the site's.
                const before = ctx.language;

                ctx.language = .{
                    .locale = if (job.language.len > 0) job.language else site,
                };
                defer ctx.language = before;

                // What the run logs is kept as its own, whatever it calls inside.
                var lines: sdk.trail.Lines = .{
                    .root = 0,
                    .arena = ctx.arena,
                };

                std.debug.assert(ctx.lines == null);
                ctx.lines = &lines;
                defer ctx.lines = null;

                // A job with `.work` reports to its run, which the job reads as its current.
                const run = try work_begun(ctx, job);

                ctx.work_run = run;
                defer ctx.work_run = 0;

                // An `on` hook's run (`on:<event>`) logs as its event's.
                const hook = hook_runs.target_of(job.name);
                const problem = try run_written(ctx, job, hook != null);

                try settle(ctx, job, problem);
                work_settled(ctx, job, run, problem);
                try settle_delivery(ctx, job, problem);

                if (hook) |target| {
                    try SDK.events.keep_lines(ctx, target.event, &lines);
                } else if (registry.log) |log| {
                    if (lines.items.items.len > 0) {
                        const call = try std.fmt.allocPrint(ctx.arena, "job:{s}", .{ctx.job});

                        SDK.raise_failed(ctx, log.lines(ctx, call, lines.kept()));
                    }
                }
            }

            return @intCast(claimed.len);
        }

        /// Each repeating job with nothing waiting and not paused, queued at its next moment:
        /// after it ran, failed for good, or on a fresh database. Answers how many were
        /// queued.
        pub fn repeat(ctx: *Ctx) job_queue.Error!u32 {
            std.debug.assert(ctx.db.transaction_depth == 0);
            std.debug.assert(ctx.now_ms >= 0);

            const rule = try zone_rule(ctx);
            var queued: u32 = 0;

            for (try repeating(ctx)) |job| {
                if (job.paused or try job_queue.waiting_for(ctx.db, job.plugin, job.name)) {
                    continue;
                }

                try queue_next(ctx, job, rule);
                queued += 1;
            }

            return queued;
        }

        /// The repeating jobs' waiting runs queued again for their times now: after the
        /// administrator changed one (`plugin`, `name`), or the site's time zone (all).
        pub fn reschedule(ctx: *Ctx, plugin: ?[]const u8, name: []const u8) job_queue.Error!void {
            std.debug.assert(ctx.now_ms >= 0);
            std.debug.assert(plugin == null or name.len > 0);

            const rule = try zone_rule(ctx);

            for (try repeating(ctx)) |job| {
                if (plugin) |only| {
                    if (!std.mem.eql(u8, only, job.plugin) or !std.mem.eql(u8, name, job.name)) {
                        continue;
                    }
                }

                try job_queue.forget_waiting(ctx.db, job.plugin, job.name, ctx.now_ms);

                if (!job.paused) {
                    try queue_next(ctx, job, rule);
                }
            }
        }

        /// A repeating job as declared, with the administrator's schedule and pause over it.
        pub const Repeating = struct {
            plugin: []const u8,
            name: []const u8,
            /// Its cron, as the administrator set it or else as declared.
            schedule: []const u8,
            /// As the job declared it.
            declared: []const u8,
            /// Its `run` returns a result.
            answers: bool = false,
            paused: bool = false,
        };

        /// Every repeating job, compiled in and installed, as the administrator set it.
        pub fn repeating(ctx: *Ctx) job_queue.Error![]const Repeating {
            std.debug.assert(ctx.now_ms >= 0);
            std.debug.assert(registry.jobs.len == registry.job_owners.len);

            var list: std.ArrayList(Repeating) = .empty;

            inline for (registry.jobs, registry.job_owners) |Job, owner| {
                const declared = comptime job_define.schedule_of_job(Job);

                if (declared.len > 0) {
                    try list.append(ctx.arena, try chosen(ctx, .{
                        .plugin = owner,
                        .name = Job.verb,
                        .schedule = declared,
                        .declared = declared,
                        .answers = job_define.OutOf(Job) != void,
                    }));
                }
            }

            if (ctx.sandboxed_plugins) |sandboxed| {
                for (sandboxed.manifests()) |manifest| {
                    for (manifest.jobs) |declared| {
                        if (declared.schedule.len == 0) {
                            continue;
                        }

                        try list.append(ctx.arena, try chosen(ctx, .{
                            .plugin = manifest.name,
                            .name = declared.name,
                            .schedule = declared.schedule,
                            .declared = declared.schedule,
                            .answers = declared.answers,
                        }));
                    }
                }
            }

            return list.items;
        }

        fn chosen(ctx: *Ctx, declared: Repeating) job_queue.Error!Repeating {
            std.debug.assert(declared.plugin.len > 0 and declared.name.len > 0);
            std.debug.assert(declared.schedule.len > 0);

            const key = try schedule_key(ctx.arena, declared.plugin, declared.name);
            const text = try store_settings.get(ctx.db, ctx.arena, key) orelse return declared;
            // JSON at the edge: the schedule an administrator set, stored as a settings value.
            const set = std.json.parseFromSliceLeaky(Schedule, ctx.arena, text, .{
                .ignore_unknown_fields = true,
            }) catch return declared;
            var made = declared;

            // `job.schedule` keeps only a schedule that reads.
            if (set.schedule.len > 0 and valid_schedule(set.schedule)) {
                made.schedule = set.schedule;
            }

            made.paused = set.paused;

            return made;
        }

        fn valid_schedule(text: []const u8) bool {
            std.debug.assert(text.len > 0);

            _ = cron.parse(text) catch return false;

            return true;
        }

        fn queue_next(ctx: *Ctx, job: Repeating, rule: []const u8) job_queue.Error!void {
            std.debug.assert(!job.paused);
            std.debug.assert(ctx.now_ms >= 0);

            // Dropped error: an installed plugin's manifest is read, not built; a schedule
            // that does not read never runs, and the Queue page shows it as never.
            const schedule = cron.parse(job.schedule) catch return;
            const due_at_ms = next_in_zone(schedule, ctx.now_ms, rule) orelse return;
            var ticket_buffer: [job_answer.ticket_len]u8 = undefined;
            const input = results.scheduled_input;
            const ticket = if (job.answers)
                try results.begin(ctx, &ticket_buffer, job.plugin, job.name, input)
            else
                "";

            try job_queue.push(ctx.db, .{
                .plugin = job.plugin,
                .name = job.name,
                .input = results.scheduled_input,
                .due_at_ms = due_at_ms,
                .now_ms = ctx.now_ms,
                .ticket = ticket,
            });
        }

        /// What a job declares that queuing it reads.
        pub const Declared = struct {
            /// Its cron; empty for one code queues.
            schedule: []const u8,
            /// Its `run` returns a result.
            answers: bool,
            /// Its `.work` label; empty for none.
            work: []const u8,
        };

        /// `plugin`'s job `name`, compiled in or installed; null when it has none so named.
        pub fn declared_job(ctx: *Ctx, plugin: []const u8, name: []const u8) ?Declared {
            std.debug.assert(plugin.len > 0);
            std.debug.assert(name.len > 0);

            inline for (registry.jobs, registry.job_owners) |Job, owner| {
                if (std.mem.eql(u8, plugin, owner) and std.mem.eql(u8, name, Job.verb)) {
                    return .{
                        .schedule = comptime job_define.schedule_of_job(Job),
                        .answers = comptime job_define.OutOf(Job) != void,
                        .work = comptime job_define.work_of_job(Job),
                    };
                }
            }

            const sandboxed = ctx.sandboxed_plugins orelse return null;
            const job = sandboxed.job_of(plugin, name) orelse return null;

            return .{
                .schedule = job.schedule,
                .answers = job.answers,
                .work = job.work,
            };
        }

        /// The label a claimed job's runs are reported under (its `.work`); empty for none.
        fn work_label(ctx: *Ctx, job: job_queue.Claimed) []const u8 {
            std.debug.assert(job.plugin.len > 0);

            inline for (registry.jobs, registry.job_owners) |Job, owner| {
                const same = std.mem.eql(u8, job.plugin, owner) and
                    std.mem.eql(u8, job.name, Job.verb);

                if (same) {
                    return comptime job_define.work_of_job(Job);
                }
            }

            const sandboxed = ctx.sandboxed_plugins orelse return "";
            const declared = sandboxed.job_of(job.plugin, job.name) orelse return "";

            return declared.work;
        }

        /// The run a job with `.work` reports to: the one started when it was queued, else
        /// one started now (a job on a `.schedule`), shown to the administrators. 0 for a
        /// job without `.work`, and for one whose run could not start, which still runs.
        fn work_begun(ctx: *Ctx, job: job_queue.Claimed) job_queue.Error!i64 {
            std.debug.assert(job.id > 0);
            std.debug.assert(job.work >= 0);

            if (job.work > 0) {
                return job.work;
            }

            const label = work_label(ctx, job);

            if (label.len == 0) {
                return 0;
            }

            // The run is the job's plugin's.
            const running = ctx.plugin;

            ctx.plugin = job.plugin;
            defer ctx.plugin = running;

            const id = background_work.start(ctx, .{
                .label = label,
            }) catch |err| {
                std.log.warn("job {s}.{s}: its run not started: {t}", .{
                    job.plugin,
                    job.name,
                    err,
                });

                return 0;
            };

            try job_queue.set_work(ctx.db, job.id, id);

            return id;
        }

        /// A job's run told how the job went: done when it ran, failed with the reason when
        /// it failed for good; one tried again later goes on. A run the job ended itself
        /// stays as it ended it.
        fn work_settled(ctx: *Ctx, job: job_queue.Claimed, run: i64, problem: []const u8) void {
            std.debug.assert(run >= 0);
            std.debug.assert(job.attempts >= 0);

            if (run == 0) {
                return;
            }

            const attempts: u32 = @intCast(job.attempts);
            const ends = problem.len == 0 or ends_after(attempts, problem) or past_time(ctx, job);

            if (!ends) {
                return;
            }

            const running = ctx.plugin;

            ctx.plugin = job.plugin;
            defer ctx.plugin = running;

            if (problem.len > 0) {
                background_work.fail_item(ctx, run, job.name, problem) catch |err| {
                    work_unsettled(job, err);

                    return;
                };
            }

            background_work.finish(ctx, run, if (problem.len == 0) .done else .failed) catch |err| {
                work_unsettled(job, err);
            };
        }

        fn work_unsettled(job: job_queue.Claimed, err: sdk.Error) void {
            std.debug.assert(job.id > 0);

            // A run the job ended itself, or one gone: nothing more to say.
            if (err == error.Conflict or err == error.NotFound) {
                return;
            }

            std.log.warn("job {s}.{s}: its run not ended: {t}", .{ job.plugin, job.name, err });
        }

        /// The job's own words for why it failed; empty when it ran.
        /// A job's run in a write of its own, as an operation is: what it changes and the
        /// events it emits kept together when it ends well, undone together when it fails.
        fn run_written(ctx: *Ctx, job: job_queue.Claimed, hook: bool) job_queue.Error![]const u8 {
            std.debug.assert(ctx.db.transaction_depth == 0);
            std.debug.assert(job.id > 0);

            // An `on` hook hears what committed: each call it makes is a write of its own.
            if (hook) {
                return SDK.events.run_hook(ctx, job.plugin, job.name, job.input);
            }

            var write = JobWrite.open(ctx, &SDK.emit_event) catch |err| return @errorName(err);

            write.last = job.attempts + 1 >= job_define.attempts_max;
            ctx.job_write = &write;
            defer ctx.job_write = null;

            const ran = run_one(ctx, job);
            const refused = write.close(ctx, ran.len == 0);

            std.debug.assert(ctx.db.transaction_depth == 0);

            if (ctx.sandboxed_plugins) |sandboxed| {
                sandboxed.written(ctx);
            }

            if (ran.len == 0) {
                if (refused) |err| {
                    return @errorName(err);
                }
            }

            return ran;
        }

        /// An installed plugin's webhook run that failed: its delivery says so, outside the
        /// run's write, which was undone.
        fn settle_delivery(
            ctx: *Ctx,
            job: job_queue.Claimed,
            problem: []const u8,
        ) job_queue.Error!void {
            std.debug.assert(job.id > 0);
            std.debug.assert(ctx.db.transaction_depth == 0);

            if (problem.len == 0 or !std.mem.startsWith(u8, job.name, "webhook_")) {
                return;
            }

            // JSON at the edge: the job's input as `job_queue` stores it.
            const queued = std.json.parseFromSliceLeaky(
                webhook_define.Queued,
                ctx.arena,
                job.input,
                .{
                    .ignore_unknown_fields = true,
                },
            ) catch return;
            const ends = ends_after(@intCast(job.attempts), problem);
            const result = if (ends) "failed" else "waiting";

            webhook_define.settled(ctx, queued.delivery, result, problem) catch |err| {
                std.log.warn("webhook delivery {d} not settled: {t}", .{ queued.delivery, err });
            };
        }

        fn run_one(ctx: *Ctx, job: job_queue.Claimed) []const u8 {
            std.debug.assert(job.id > 0);
            std.debug.assert(job.plugin.len > 0);

            if (std.mem.eql(u8, job.plugin, job_queue.core)) {
                const run = registry.core_job orelse return gone;

                return run(ctx, job.name, job.input);
            }

            inline for (registry.jobs, registry.job_owners) |Job, owner| {
                const same = std.mem.eql(u8, job.plugin, owner) and
                    std.mem.eql(u8, job.name, Job.verb);

                if (same) {
                    return run_as(ctx, Job, owner, job);
                }
            }

            const sandboxed = ctx.sandboxed_plugins orelse return gone;

            if (sandboxed.job_of(job.plugin, job.name) == null) {
                return gone;
            }

            // An installed plugin's job past its time is not run again.
            if (past_time(ctx, job)) {
                return timed_out_problem;
            }

            return run_installed(ctx, sandboxed, job);
        }

        const gone = "no such job: its plugin is gone or no longer has it";
        const timed_out_problem = "Timed out";

        /// Whether `job` is past its time (a run a page waits on): cancelled, not run again.
        fn past_time(ctx: *const Ctx, job: job_queue.Claimed) bool {
            std.debug.assert(job.id > 0);
            std.debug.assert(job.timeout_at >= 0);

            return job.timeout_at > 0 and ctx.now_ms >= job.timeout_at;
        }
        const conflicted_prefix = "Conflicted: ";

        /// A run that ended in `Conflict`: kept as failed, said so.
        fn conflicted(ctx: *Ctx, problem: []const u8) []const u8 {
            std.debug.assert(problem.len > 0);
            std.debug.assert(ctx.now_ms >= 0);

            return std.fmt.allocPrint(ctx.arena, conflicted_prefix ++ "{s}", .{problem}) catch
                conflicted_prefix;
        }

        /// Whether the run's failure is a conflict that ends it: not one met after a call
        /// while which others wrote, which is tried again like any other failure until the
        /// tries are used up (`JobWrite.conflict_again`).
        fn ends_in_conflict(ctx: *Ctx, err: anyerror) bool {
            std.debug.assert(ctx.job.len > 0);

            if (err != error.Conflict) {
                return false;
            }

            const write = ctx.job_write orelse return true;

            return !write.conflict_again(ctx);
        }

        /// An installed plugin's job, run in its sandbox as the plugin.
        fn run_installed(
            ctx: *Ctx,
            sandboxed: *const sdk.sandboxed_plugins.SandboxedPlugins,
            job: job_queue.Claimed,
        ) []const u8 {
            std.debug.assert(job.id > 0);
            std.debug.assert(job.input.len > 0);

            const last = job.attempts + 1 >= job_define.attempts_max;
            const delivery = webhook_delivery(ctx, job) catch |err| return @errorName(err);
            // JSON at the edge: the job's input as `job_queue` stores it, for any other job.
            const stored: sdk.sandboxed_plugins.Passed = .{
                .json = job.input,
            };
            const input = if (delivery) |kept| kept.input else stored;

            ctx.failure = null;

            const passed = sandboxed.job(ctx, job.plugin, job.name, input, last) catch |err| {
                const said = if (ctx.failure) |failure| failure.message else "";
                const problem = if (said.len > 0) said else @errorName(err);

                return if (ends_in_conflict(ctx, err)) conflicted(ctx, problem) else problem;
            };

            // What a job returns, as JSON: its result.
            if (job.ticket.len > 0) {
                const declared = sandboxed.job_of(job.plugin, job.name) orelse return gone;

                if (declared.answers) {
                    ctx.job_answer = sandboxed.json_of(ctx.arena, passed, .answer) catch |err| {
                        return @errorName(err);
                    };
                }
            }

            if (delivery) |kept| {
                webhook_define.settled(ctx, kept.id, "ran", "") catch |err| return @errorName(err);
            }

            return "";
        }

        const Delivery = struct {
            id: i64,
            input: sdk.sandboxed_plugins.Passed,
        };

        /// An installed plugin's webhook run (`webhook_<name>`): its delivery handed over
        /// whole, as its sandbox has no store to read it from. Null for any other job.
        fn webhook_delivery(ctx: *Ctx, job: job_queue.Claimed) !?Delivery {
            std.debug.assert(job.name.len > 0);
            std.debug.assert(job.input.len > 0);

            if (!std.mem.startsWith(u8, job.name, "webhook_")) {
                return null;
            }

            // JSON at the edge: the job's input as `job_queue` stores it.
            const queued = try std.json.parseFromSliceLeaky(
                webhook_define.Queued,
                ctx.arena,
                job.input,
                .{
                    .ignore_unknown_fields = true,
                },
            );
            const deliveries = @import("../store/webhook_deliveries.zig");
            const kept = try deliveries.get(ctx.db, ctx.arena, queued.delivery) orelse {
                return error.NotFound;
            };

            const holding = @import("../server/sandboxed_plugins/held.zig");
            const delivered: webhook_define.Queued = .{
                .delivery = queued.delivery,
                .body = kept.body,
                .headers = kept.headers,
            };

            return .{
                .id = queued.delivery,
                .input = try holding.passed_of(webhook_define.Queued, ctx.arena, &delivered),
            };
        }

        fn run_as(
            ctx: *Ctx,
            comptime Job: type,
            comptime owner: []const u8,
            job: job_queue.Claimed,
        ) []const u8 {
            comptime std.debug.assert(job_define.is_job(Job));
            std.debug.assert(job.input.len > 0);

            if (comptime Job.Input == void) {
                return run_input(ctx, Job, owner, job.attempts, {}, past_time(ctx, job));
            }

            // JSON at the edge: the job's input as `job_queue` stores it.
            const input = std.json.parseFromSliceLeaky(Job.Input, ctx.arena, job.input, .{
                .ignore_unknown_fields = true,
                .allocate = .alloc_always,
            }) catch return "its input no longer reads as the job's";

            return run_input(ctx, Job, owner, job.attempts, input, past_time(ctx, job));
        }

        fn run_input(
            ctx: *Ctx,
            comptime Job: type,
            comptime owner: []const u8,
            attempts: i64,
            input: Job.Input,
            timed_out: bool,
        ) []const u8 {
            comptime std.debug.assert(owner.len > 0);
            std.debug.assert(ctx.now_ms >= 0);

            const running = ctx.plugin;

            ctx.plugin = owner;
            defer ctx.plugin = running;

            const was_code = ctx.plugin_code;
            const was_caller = ctx.caller;

            // The plugin's code runs as the plugin alone, held to its grants.
            ctx.plugin_code = true;
            ctx.caller = SDK.entered_by(ctx, owner) catch |err| return @errorName(err);
            defer ctx.plugin_code = was_code;
            defer ctx.caller = was_caller;

            var wrapped: HostApi = .{
                .inner = ctx,
            };
            var queued: QueueCtx = .{
                .base = wrapped.ctx(),
            };

            ctx.failure = null;

            // The run works in memory of its own; its words for a failure are kept.
            var work: plugin_memory.Work = undefined;

            work.begin(ctx);

            // Past its time: not run again, its failure heard as the last attempt's.
            const ran: (public_operation.Error!job_define.OutOf(Job)) = if (timed_out)
                error.Unavailable
            else if (comptime Job.Input == void)
                Job.run(&queued)
            else
                Job.run(&queued, input);

            work.leave();
            defer work.end();

            const answer = ran catch |err| {
                const said = if (ctx.failure) |failure| failure.message else "";
                const words = if (timed_out)
                    timed_out_problem
                else if (said.len > 0)
                    said
                else
                    @errorName(err);
                // Empty means it ran: a failure whose words do not fit is still a failure.
                const problem = if (work.own())
                    ctx.arena.dupe(u8, words) catch "OutOfMemory"
                else
                    words;
                const last = timed_out or attempts + 1 >= job_define.attempts_max;
                const conflict = ends_in_conflict(ctx, err);
                const heard = conflict or last;

                // What the run wrote is undone; what `.on_conflict` or `.on_failure` writes
                // is kept.
                if (heard and ctx.job_write != null) {
                    ctx.job_write.?.undo(ctx) catch |undone| return @errorName(undone);
                }

                if (conflict) {
                    if (comptime @TypeOf(Job.on_conflict) != @TypeOf(null)) {
                        if (comptime Job.Input == void) {
                            Job.on_conflict(&queued);
                        } else {
                            Job.on_conflict(&queued, input);
                        }
                    }

                    return conflicted(ctx, problem);
                }

                if (last and comptime @TypeOf(Job.on_failure) != @TypeOf(null)) {
                    if (comptime Job.Input == void) {
                        Job.on_failure(&queued, err);
                    } else {
                        Job.on_failure(&queued, input, err);
                    }
                }

                return problem;
            };

            // What it answers is copied out of the run's memory before that goes.
            if (comptime job_define.OutOf(Job) != void) {
                // JSON at the edge: the job's answer, stored for whoever waits on its ticket.
                ctx.job_answer = std.json.Stringify.valueAlloc(ctx.arena, answer, .{}) catch
                    return "its answer did not fit in memory";
            }

            return "";
        }

        fn settle(ctx: *Ctx, job: job_queue.Claimed, problem: []const u8) job_queue.Error!void {
            std.debug.assert(job.id > 0);
            std.debug.assert(job.attempts >= 0);

            if (problem.len == 0) {
                try deliver(ctx, job, "");

                return job_queue.done(ctx.db, job.id);
            }

            const attempts: u32 = @intCast(job.attempts);
            const ends = ends_after(attempts, problem) or past_time(ctx, job);

            try note_failure(ctx, job.plugin, job.name, attempts + 1, ends, problem);

            // A failure that ends it is its result; one someone waits on (it has a time)
            // keeps nothing in the queue.
            if (ends) {
                try deliver(ctx, job, problem);

                if (job.timeout_at > 0 and job.ticket.len > 0) {
                    return job_queue.done(ctx.db, job.id);
                }

                return job_queue.fail(ctx.db, job.id, problem);
            }

            const backoff = if (job.timeout_at > 0)
                job_answer.backoff_ms(attempts)
            else
                job_define.backoff_ms(attempts);
            const later = ctx.now_ms + backoff;
            // Never past its time: the run then is the one that times out.
            const due_at_ms = if (job.timeout_at > 0) @min(later, job.timeout_at) else later;

            return job_queue.retry(ctx.db, job.id, due_at_ms, problem);
        }

        /// What a job returned (`ctx.job_answer`), or why it failed, kept as its result under
        /// its ticket; an island waiting for it hears the change.
        fn deliver(ctx: *Ctx, job: job_queue.Claimed, problem: []const u8) job_queue.Error!void {
            std.debug.assert(job.id > 0);
            std.debug.assert(ctx.db.transaction_depth == 0);

            if (job.ticket.len == 0) {
                return;
            }

            if (problem.len > 0) {
                try job_answers.failed(ctx.db, job.ticket, problem);
            } else {
                const given = if (ctx.job_answer.len > 0) ctx.job_answer else "null";

                try job_answers.answered(ctx.db, job.ticket, given);
            }

            const key = try std.mem.concat(ctx.arena, u8, &.{ job_answer.key_prefix, job.ticket });
            var index: deps.Index = .{
                .db = ctx.db,
                .options = .{
                    .quiet_ms = deps.quiet_ms,
                },
            };

            // The island asks again within seconds anyway; a missed mark only delays it.
            index.invalidate(&.{key}, ctx.now_ms) catch |err| {
                std.log.warn("job {s}.{s}: answer not marked: {t}", .{ job.plugin, job.name, err });
            };
        }

        /// Whether a run that failed after `attempts` earlier ones is not run again: a
        /// conflict, or the last attempt.
        fn ends_after(attempts: u32, problem: []const u8) bool {
            std.debug.assert(problem.len > 0);
            std.debug.assert(attempts < job_define.attempts_max);

            return std.mem.startsWith(u8, problem, conflicted_prefix) or
                attempts + 1 >= job_define.attempts_max;
        }

        /// The failure on the plugin's Log, beside what the run logged: try `tries` of the
        /// most, or failed for good.
        fn note_failure(
            ctx: *Ctx,
            plugin: []const u8,
            name: []const u8,
            tries: u32,
            ends: bool,
            problem: []const u8,
        ) error{OutOfMemory}!void {
            std.debug.assert(tries > 0 and tries <= job_define.attempts_max);
            std.debug.assert(problem.len > 0);

            std.log.warn("job {s}.{s}: {s}", .{ plugin, name, problem });

            const lines = ctx.lines orelse return;
            const hook = hook_runs.target_of(name);
            const what = if (hook) |target|
                try std.fmt.allocPrint(ctx.arena, "The hook on {s}", .{target.event})
            else
                try std.fmt.allocPrint(ctx.arena, "The job {s}", .{name});
            const plural: []const u8 = if (tries == 1) "try" else "tries";
            const text = if (ends)
                try std.fmt.allocPrint(ctx.arena, "{s} failed for good after {d} {s}: {s}", .{
                    what,
                    tries,
                    plural,
                    problem,
                })
            else
                try std.fmt.allocPrint(ctx.arena, "{s} failed (try {d} of {d}): {s}", .{
                    what,
                    tries,
                    job_define.attempts_max,
                    problem,
                });

            lines.add(.{
                .plugin = plugin,
                .level = .err,
                .text = text,
            });
        }
    };
}

test "a failing job runs again later, then is kept as failed and its on_failure hears the error" {
    // What it refuses or fails is said on the log, as expected here.
    std.testing.log_level = .err;

    const Probe = struct {
        const In = struct {
            word: []const u8,
        };

        fn run(ctx: *QueueCtx, in: In) public_operation.Error!void {
            std.debug.assert(in.word.len > 0);

            return host_of(ctx.base).inner.fail(.{
                .name = "Busy",
                .status = 409,
                .message = "the other side is busy",
            });
        }

        fn gave_up(ctx: *QueueCtx, in: In, err: sdk.Error) void {
            std.debug.assert(in.word.len > 0);

            host_of(ctx.base).inner.dependency_failure = err == error.Failed and
                std.mem.eql(u8, ctx.failure(), "Busy");
        }
    };
    const Failing = job_define.define(Probe.In, .{
        .name = "probe",
        .run = Probe.run,
        .on_failure = Probe.gave_up,
    });
    const Runner = sdk.SDK(.{
        .operations = &.{},
        .jobs = &.{Failing},
        .job_owners = &.{"probe"},
    }).jobs;

    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var ctx = harness.ctx(.system);

    try job_queue.push(ctx.db, .{
        .plugin = "probe",
        .name = "probe",
        .input = "{\"word\":\"hi\"}",
        .due_at_ms = ctx.now_ms,
        .now_ms = ctx.now_ms,
    });

    for (0..job_define.attempts_max) |attempt| {
        try std.testing.expectEqual(1, try Runner.drain(&ctx, 8));
        try std.testing.expectEqual(0, try Runner.drain(&ctx, 8));
        try std.testing.expectEqual(attempt + 1 == job_define.attempts_max, ctx.dependency_failure);

        ctx.now_ms += job_define.backoff_ms_max;
    }

    try std.testing.expectEqual(null, try job_queue.next_due(ctx.db));
    try std.testing.expectEqual(0, try Runner.drain(&ctx, 8));
}

test "a job's run is one write: kept with its events when it ends well, undone when it fails" {
    // What it refuses or fails is said on the log, as expected here.
    std.testing.log_level = .err;

    const Probe = struct {
        const In = struct {
            key: []const u8,
            fail: bool = false,
        };

        fn run(ctx: *QueueCtx, in: In) public_operation.Error!void {
            const inner = host_of(ctx.base).inner;

            std.debug.assert(in.key.len > 0);
            std.debug.assert(inner.parent != null);

            store_settings.set(inner.db, in.key, "written", inner.now_ms) catch |err| {
                return sdk.operation.public_of(err);
            };
            const Written = struct {
                key: []const u8,
            };
            const written: Written = .{
                .key = in.key,
            };
            const raised = sdk.events_raised;
            const payload = raised.passed_of(Written, inner.arena, &written) catch |err| {
                return sdk.operation.public_of(err);
            };

            inner.emit_passed("probe.written", payload, in.key, false);

            if (in.fail) {
                return error.Conflict;
            }
        }
    };
    const Writing = job_define.define(Probe.In, .{
        .name = "probe",
        .run = Probe.run,
    });
    const Runner = sdk.SDK(.{
        .operations = &.{},
        .jobs = &.{Writing},
        .job_owners = &.{"probe"},
    }).jobs;

    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var ctx = harness.ctx(.system);
    const inputs = [_][]const u8{
        "{\"key\":\"probe.kept\"}",
        "{\"key\":\"probe.undone\",\"fail\":true}",
    };

    for (inputs) |input| {
        try job_queue.push(ctx.db, .{
            .plugin = "probe",
            .name = "probe",
            .input = input,
            .due_at_ms = ctx.now_ms,
            .now_ms = ctx.now_ms,
        });
    }

    try std.testing.expectEqual(2, try Runner.drain(&ctx, 8));
    try std.testing.expectEqual(0, ctx.db.transaction_depth);
    try std.testing.expect(try store_settings.get(ctx.db, ctx.arena, "probe.kept") != null);
    try std.testing.expect(try store_settings.get(ctx.db, ctx.arena, "probe.undone") == null);
    try std.testing.expect(ctx.parent == null and ctx.job_write == null);
}

test "a repeating job is queued once, runs at its moment, and is queued again for the next" {
    const Tidy = struct {
        fn run(ctx: *QueueCtx) public_operation.Error!void {
            std.debug.assert(host_of(ctx.base).inner.now_ms >= 0);

            host_of(ctx.base).inner.dependency_failure = true;
        }
    };
    const Hourly = job_define.define(void, .{
        .name = "tidy",
        .run = Tidy.run,
        .schedule = "15 * * * *",
    });
    const Runner = sdk.SDK(.{
        .operations = &.{},
        .jobs = &.{Hourly},
        .job_owners = &.{"probe"},
    }).jobs;

    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var ctx = harness.ctx(.system);

    ctx.now_ms = 1_792_405_800_000;

    try std.testing.expectEqual(1, try Runner.repeat(&ctx));
    try std.testing.expectEqual(0, try Runner.repeat(&ctx));
    try std.testing.expectEqual(ctx.now_ms + 45 * 60 * 1000, (try job_queue.next_due(ctx.db)).?);
    try std.testing.expectEqual(0, try Runner.drain(&ctx, 8));

    ctx.now_ms += 45 * 60 * 1000;

    try std.testing.expectEqual(1, try Runner.drain(&ctx, 8));
    try std.testing.expect(ctx.dependency_failure);
    try std.testing.expectEqual(1, try Runner.repeat(&ctx));
    try std.testing.expectEqual(ctx.now_ms + 60 * 60 * 1000, (try job_queue.next_due(ctx.db)).?);
}

test "a job ending in a conflict is heard by on_conflict, kept, and its run is the author" {
    // What it refuses or fails is said on the log, as expected here.
    std.testing.log_level = .err;

    const Probe = struct {
        const In = struct {
            word: []const u8,
        };

        fn run(ctx: *QueueCtx, in: In) public_operation.Error!void {
            std.debug.assert(in.word.len > 0);

            // The run is the author of what it writes.
            if (!std.mem.eql(u8, host_of(ctx.base).inner.job, "probe.sync")) {
                return error.Invalid;
            }

            return error.Conflict;
        }

        fn kept(ctx: *QueueCtx, in: In) void {
            std.debug.assert(in.word.len > 0);

            host_of(ctx.base).inner.dependency_failure = true;
        }
    };
    const Syncing = job_define.define(Probe.In, .{
        .name = "sync",
        .run = Probe.run,
        .on_conflict = Probe.kept,
    });
    const Runner = sdk.SDK(.{
        .operations = &.{},
        .jobs = &.{Syncing},
        .job_owners = &.{"probe"},
    }).jobs;

    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var ctx = harness.ctx(.system);

    try job_queue.push(ctx.db, .{
        .plugin = "probe",
        .name = "sync",
        .input = "{\"word\":\"hi\"}",
        .due_at_ms = ctx.now_ms,
        .now_ms = ctx.now_ms,
    });

    try std.testing.expectEqual(1, try Runner.drain(&ctx, 8));
    try std.testing.expect(ctx.dependency_failure);
    try std.testing.expectEqualStrings("", ctx.job);
    try std.testing.expectEqual(null, try job_queue.next_due(ctx.db));

    const kept = try job_queue.list(ctx.db, ctx.arena, 8);

    try std.testing.expectEqual(1, kept.len);
    try std.testing.expectEqualStrings("failed", kept[0].state);
    try std.testing.expect(std.mem.startsWith(u8, kept[0].problem, "Conflicted: "));
}

test "queued work fetches through the plugin's grant: an anonymous caller is refused" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var ctx = harness.ctx(.anonymous);
    var wrapped: HostApi = .{
        .inner = &ctx,
    };
    var queued: QueueCtx = .{
        .base = wrapped.ctx(),
    };

    try std.testing.expectError(error.Denied, queued.fetch(.{
        .url = "https://api.example.com/quote",
    }));
}

test "queued work applies a mod and calls an operation by name, as a request's code does" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var ctx = harness.ctx(.system);
    var wrapped: HostApi = .{
        .inner = &ctx,
    };
    var queued: QueueCtx = .{
        .base = wrapped.ctx(),
    };

    const greeting: []const u8 = "Hello";

    try std.testing.expectEqualStrings("Hello", try queued.mod("probe.greeting", greeting));
    try std.testing.expectError(error.NotFound, queued.call_named(struct {}, "probe.nothing", .{}));
}

test "a repeating job runs on its schedule on the site's clock; changed or paused by an admin" {
    const Tidy = struct {
        fn run(ctx: *QueueCtx) public_operation.Error!void {
            std.debug.assert(host_of(ctx.base).inner.now_ms >= 0);
        }
    };
    const Nightly = job_define.define(void, .{
        .name = "tidy",
        .run = Tidy.run,
        .schedule = "0 3 * * *",
    });
    const Runner = sdk.SDK(.{
        .operations = &.{},
        .jobs = &.{Nightly},
        .job_owners = &.{"probe"},
    }).jobs;

    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var ctx = harness.ctx(.system);
    const hour_ms: i64 = 60 * 60 * 1000;

    // 2026-07-15 12:00 UTC; 03:00 in Warsaw (summer) is 01:00 UTC.
    ctx.now_ms = 1_784_116_800_000;
    try store_settings.set(ctx.db, zone_key, "Europe/Warsaw", ctx.now_ms);
    try std.testing.expectEqual(1, try Runner.repeat(&ctx));
    try std.testing.expectEqual(ctx.now_ms + 13 * hour_ms, (try job_queue.next_due(ctx.db)).?);

    // Moved to 05:30: its waiting run follows.
    const key = try schedule_key(ctx.arena, "probe", "tidy");

    try store_settings.set(ctx.db, key, "{\"schedule\":\"30 5 * * *\"}", ctx.now_ms);
    try Runner.reschedule(&ctx, "probe", "tidy");
    try std.testing.expectEqual(
        ctx.now_ms + 15 * hour_ms + 30 * 60 * 1000,
        (try job_queue.next_due(ctx.db)).?,
    );

    // Paused: nothing waits, and nothing is queued again.
    const paused = "{\"schedule\":\"30 5 * * *\",\"paused\":true}";

    try store_settings.set(ctx.db, key, paused, ctx.now_ms);
    try Runner.reschedule(&ctx, "probe", "tidy");
    try std.testing.expectEqual(null, try job_queue.next_due(ctx.db));
    try std.testing.expectEqual(0, try Runner.repeat(&ctx));
}

/// A payment checked late: what the buyer chose is read, the provider asked, the money taken
/// and the choice saved, by an operation the job calls, while the buyer may choose again.
const LateCheck = struct {
    const db = @import("../lib/db.zig");
    const before_outside_call = @import("job_write.zig").before_outside_call;
    const choice_key = "late.choice";
    const money_key = "late.money";

    /// What the provider's answer takes long enough for: the buyer's own connection.
    const World = struct {
        buyer: *db.Db,
        /// Whether the buyer chooses again during the next call.
        chooses: bool,
        /// Whether `check` answers a refusal of its own for the conflict.
        renames: bool = false,
        calls: u32 = 0,
        heard: u32 = 0,
    };

    const Check = struct {
        pub const name = "late.check";
        pub const description = "Test operation: asks the provider, then takes the money";
        pub const kind: sdk.operation.Kind = .write;
        pub const In = struct {};
        pub const Out = struct {
            taken: bool,
        };
        pub const example: In = .{};
        pub const example_out: Out = .{
            .taken = true,
        };

        pub fn run(ctx: *Ctx, _: In, granted: *const sdk.Grant) sdk.Error!Out {
            std.debug.assert(granted.allows());

            const world = world_of(ctx);
            const read = (try store_settings.get(ctx.db, ctx.arena, choice_key)).?;

            try before_outside_call(ctx);
            world.calls += 1;

            if (world.chooses) {
                world.chooses = false;
                try store_settings.set(world.buyer, choice_key, "another way", ctx.now_ms);
            }

            const money = try store_settings.get(ctx.db, ctx.arena, money_key) orelse "";
            const more = try std.fmt.allocPrint(ctx.arena, "{s}+100", .{money});

            try store_settings.set(ctx.db, money_key, more, ctx.now_ms);

            const now = (try store_settings.get(ctx.db, ctx.arena, choice_key)).?;

            if (!std.mem.eql(u8, read, now)) {
                return if (world.renames) ctx.fail(.{
                    .name = "ChosenAgain",
                    .status = 409,
                    .message = "The buyer chose another way",
                }) else error.Conflict;
            }

            try store_settings.set(ctx.db, choice_key, "paid", ctx.now_ms);

            return .{
                .taken = true,
            };
        }
    };

    const Asked = struct {};
    const Job = job_define.define(Asked, .{
        .name = "check_later",
        .run = check_later,
        .on_conflict = on_conflict,
    });
    const Runs = sdk.SDK(.{
        .operations = &.{Check},
        .jobs = &.{Job},
        .job_owners = &.{"late"},
    });

    harness: sdk.testing.Harness,
    scratch: std.testing.TmpDir,
    site: db.Db,
    buyer: db.Db,
    ctx: Ctx,
    world: World,

    fn world_of(ctx: *Ctx) *World {
        std.debug.assert(ctx.plugin_states != null);

        return @ptrCast(@alignCast(ctx.plugin_states.?));
    }

    fn check_later(ctx: *QueueCtx, _: Asked) public_operation.Error!void {
        const inner = host_of(ctx.base).inner;

        std.debug.assert(inner.job_write != null);

        // Who may call it is not what is tried here.
        const caller = inner.caller;

        inner.caller = .system;
        defer inner.caller = caller;

        _ = Runs.dispatch(inner, Check, .{}) catch |err| return sdk.operation.public_of(err);
    }

    fn on_conflict(ctx: *QueueCtx, _: Asked) void {
        const inner = host_of(ctx.base).inner;

        std.debug.assert(inner.job_write != null);
        world_of(inner).heard += 1;
    }

    fn init(late: *LateCheck, world: World) !void {
        std.debug.assert(world.calls == 0);

        try late.harness.init();
        late.scratch = std.testing.tmpDir(.{});
        late.ctx = late.harness.ctx(.system);

        const arena = late.ctx.arena;
        const folder = try late.scratch.dir.realPathFileAlloc(std.testing.io, ".", arena);
        const path = try std.fs.path.joinZ(arena, &.{ folder, "publr.db" });
        const runtime = &late.harness.fixture.runtime;

        late.site = try db.open(runtime, path);
        try db.schema.apply(&late.site);
        late.buyer = try db.Db.open(runtime, path, .{});
        late.world = world;
        late.world.buyer = &late.buyer;
        late.ctx.db = &late.site;
        late.ctx.plugin_states = &late.world;

        const now_ms = late.ctx.now_ms;

        try store_settings.set(&late.site, choice_key, "one way", now_ms);
        try job_queue.push(&late.site, .{
            .plugin = "late",
            .name = "check_later",
            .input = "{}",
            .due_at_ms = now_ms,
            .now_ms = now_ms,
        });
    }

    fn deinit(late: *LateCheck) void {
        std.debug.assert(late.site.transaction_depth == 0);

        late.site.close();
        late.buyer.close();
        late.scratch.cleanup();
        late.harness.deinit();
    }

    fn taken(late: *LateCheck) !?[]const u8 {
        std.debug.assert(late.site.transaction_depth == 0);

        return store_settings.get(&late.site, late.ctx.arena, money_key);
    }
};

test "a conflict met after a call the buyer wrote during is tried again, the money taken once" {
    // What it refuses or fails is said on the log, as expected here.
    std.testing.log_level = .err;

    // The operation answers the conflict, or a refusal of its own for it.
    for ([_]bool{ false, true }) |renames| {
        var late: LateCheck = undefined;
        try late.init(.{
            .buyer = undefined,
            .chooses = true,
            .renames = renames,
        });
        defer late.deinit();

        try std.testing.expectEqual(1, try LateCheck.Runs.jobs.drain(&late.ctx, 8));
        try std.testing.expectEqual(null, try late.taken());
        try std.testing.expectEqual(@as(u32, 0), late.world.heard);

        // Waiting for its second run, as after any failure: not before, and not for good.
        const due = (try job_queue.next_due(&late.site)).?;

        try std.testing.expectEqual(late.ctx.now_ms + job_define.backoff_ms_min, due);
        try std.testing.expectEqual(0, try LateCheck.Runs.jobs.drain(&late.ctx, 8));

        late.ctx.now_ms = due;
        try std.testing.expectEqual(1, try LateCheck.Runs.jobs.drain(&late.ctx, 8));
        try std.testing.expectEqualStrings("+100", (try late.taken()).?);
        try std.testing.expectEqual(@as(u32, 2), late.world.calls);
        try std.testing.expectEqual(@as(u32, 0), late.world.heard);
        try std.testing.expectEqual(null, try job_queue.next_due(&late.site));
        try std.testing.expectEqual(0, (try job_queue.list(&late.site, late.ctx.arena, 8)).len);
    }
}

test "a conflict met again at every try is heard once, at the last" {
    std.testing.log_level = .err;

    var late: LateCheck = undefined;
    try late.init(.{
        .buyer = undefined,
        .chooses = true,
    });
    defer late.deinit();

    for (1..job_define.attempts_max + 1) |tried| {
        try std.testing.expectEqual(1, try LateCheck.Runs.jobs.drain(&late.ctx, 8));
        try std.testing.expectEqual(@as(u32, @intCast(tried)), late.world.calls);

        const last = tried == job_define.attempts_max;

        try std.testing.expectEqual(@as(u32, @intFromBool(last)), late.world.heard);

        late.world.chooses = true;
        try store_settings.set(&late.site, LateCheck.choice_key, "one way", late.ctx.now_ms);
        late.ctx.now_ms += job_define.backoff_ms_max;
    }

    const kept = try job_queue.list(&late.site, late.ctx.arena, 8);

    try std.testing.expectEqualStrings("failed", kept[0].state);
    try std.testing.expect(std.mem.startsWith(u8, kept[0].problem, "Conflicted: "));
    try std.testing.expectEqual(null, try late.taken());
}

test "a conflict after a call nobody wrote during ends the job at once, the call made once" {
    std.testing.log_level = .err;

    const Twice = struct {
        fn run(ctx: *QueueCtx, _: LateCheck.Asked) public_operation.Error!void {
            const inner = host_of(ctx.base).inner;

            std.debug.assert(inner.job_write != null);

            LateCheck.before_outside_call(inner) catch |err| {
                return sdk.operation.public_of(err);
            };
            LateCheck.world_of(inner).calls += 1;

            return error.Conflict;
        }
    };
    const Again = job_define.define(LateCheck.Asked, .{
        .name = "check_later",
        .run = Twice.run,
        .on_conflict = LateCheck.on_conflict,
    });
    const Runner = sdk.SDK(.{
        .operations = &.{},
        .jobs = &.{Again},
        .job_owners = &.{"late"},
    }).jobs;
    var late: LateCheck = undefined;
    try late.init(.{
        .buyer = undefined,
        .chooses = false,
    });
    defer late.deinit();

    try std.testing.expectEqual(1, try Runner.drain(&late.ctx, 8));
    try std.testing.expectEqual(@as(u32, 1), late.world.calls);
    try std.testing.expectEqual(@as(u32, 1), late.world.heard);
    try std.testing.expectEqual(null, try job_queue.next_due(&late.site));
}
