//! `publr.job.define(In, .{ .name, .run })`: work a plugin's code queues with
//! `ctx.queue(Job, in, .{})`, run later by the server's worker, as the plugin, never in the
//! caller's request. A run that fails is tried again later; after the last attempt
//! `on_failure` hears the `publr.Error` it ended with (`ctx.failure()` names a declared
//! refusal), and the job is kept as failed. A job with `.schedule` (cron) is queued by the
//! clock instead. A `run` that returns a value leaves a result, read by job and input with
//! `ctx.result(Job, in)`.
const std = @import("std");
const cron = @import("../model/cron.zig");
const words = @import("words.zig");

/// The runs a job gets before it is kept as failed.
pub const attempts_max: u32 = 8;
/// The wait after a first failure, doubling with each one after it.
pub const backoff_ms_min: i64 = 60 * 1000;
/// The longest wait between two runs.
pub const backoff_ms_max: i64 = 24 * 60 * 60 * 1000;
/// How long a run someone waits on (a template's `call`) has from queued to finished.
pub const waited_timeout_ms: u32 = 30_000;

pub const Cron = cron.Cron;

/// When a queued run may start: `.{}` as soon as the worker gets to it, `.{ .at = time }`
/// never before `at` and about a minute after it at most.
pub const When = struct {
    at: ?words.Time = null,
};

/// A job's result for one input, as whoever started its run reads it (`ctx.result`).
pub fn Result(comptime Out: type) type {
    return union(enum) {
        /// No run of the job for this input was queued, or it was taken back.
        none,
        /// A run is queued or running.
        waiting,
        /// What the last run that ended returned.
        done: Out,
        /// Why the last run that ended failed for good.
        failed: []const u8,
    };
}

/// A job code queues with `ctx.queue(Job, in, .{})`: `publr.job.define(In, .{ .name, .run,
/// .schedule, .work, .on_failure, .on_conflict })`.
pub fn define(comptime In: type, comptime options: anytype) type {
    const Options = @TypeOf(options);

    comptime {
        if (!@hasField(Options, "name") or !@hasField(Options, "run")) {
            @compileError("a job takes `.name` and `.run`");
        }

        if (options.name.len == 0 or std.mem.indexOfScalar(u8, options.name, '.') != null) {
            @compileError("a job's `.name` is one word under its plugin: " ++ options.name);
        }

        for (std.meta.fieldNames(Options)) |field| {
            const known = std.mem.eql(u8, field, "name") or std.mem.eql(u8, field, "run") or
                std.mem.eql(u8, field, "on_failure") or std.mem.eql(u8, field, "on_conflict") or
                std.mem.eql(u8, field, "schedule") or std.mem.eql(u8, field, "work");

            if (!known) {
                @compileError("a job takes `.name`, `.run`, `.schedule`, `.work`, " ++
                    "`.on_failure` and `.on_conflict`, not `." ++ field ++ "`");
            }
        }

        if (@hasField(Options, "schedule") and In != void) {
            @compileError("job `" ++ options.name ++ "` runs on a `.schedule`: nothing " ++
                "queues it with an input, so it takes none: `publr.job.define(void, .{ ... })`");
        }
    }

    const schedule: []const u8 = if (@hasField(Options, "schedule"))
        schedule_of(options.name, options.schedule)
    else
        "";
    const work: []const u8 = if (@hasField(Options, "work")) work_of(options.work) else "";

    return struct {
        pub const is_job = true;
        /// What `run` takes.
        pub const Input = In;
        pub const verb: []const u8 = options.name;
        pub const run = options.run;
        pub const on_failure = if (@hasField(Options, "on_failure")) options.on_failure else null;
        /// Heard when a run ends in `Conflict` (what it changes was changed meanwhile): the
        /// job is not run again, and keeps the record and the person's values. One met after
        /// a call while which the site was written to is tried again first, and heard at the
        /// last try.
        pub const on_conflict = if (@hasField(Options, "on_conflict"))
            options.on_conflict
        else
            null;
        /// When the clock queues it, as cron (`0 3 * * *`); empty for a job code queues.
        pub const schedule_text: []const u8 = schedule;
        /// What `run` returns: its result, read with `ctx.result`; void for a job that only
        /// works.
        pub const Out = result_of(@TypeOf(options.run));
        /// Each run reported as background work under this label (`.work = "Syncing
        /// stock"`); empty for a job that is not.
        pub const work_label: []const u8 = work;
    };
}

/// `Job`'s `.work` label; empty for a job not reported, a webhook's run's among them.
pub fn work_of_job(comptime Job: type) []const u8 {
    return if (@hasDecl(Job, "work_label")) Job.work_label else "";
}

/// `Job`'s `.schedule`; empty for a job code queues, a webhook's run's among them.
pub fn schedule_of_job(comptime Job: type) []const u8 {
    return if (@hasDecl(Job, "schedule_text")) Job.schedule_text else "";
}

/// The longest `.work` label: a run's.
pub const work_label_len_max: u32 = 120;

fn work_of(comptime given: []const u8) []const u8 {
    if (given.len == 0 or given.len > work_label_len_max) {
        @compileError("a job's `.work` says what it does in 1 to 120 characters: " ++
            "`.work = \"Syncing stock\"`");
    }

    return given;
}

fn schedule_of(comptime name: []const u8, comptime given: []const u8) []const u8 {
    // Dropped error: one that does not read fails the build, saying how it reads.
    _ = comptime cron.parse(given) catch @compileError("job `" ++ name ++ "`: `.schedule = \"" ++
        given ++ "\"` is not a schedule; it is cron, `minute hour day month weekday` on the " ++
        "site's clock: `\"0 3 * * *\"` every day at 03:00, `\"*/15 * * * *\"` every 15 " ++
        "minutes, `\"0 8 * * 1\"` Mondays at 08:00");

    return given;
}

/// What `Job` returns as its result; void for a job that only works, a webhook's run among
/// them.
pub fn OutOf(comptime Job: type) type {
    return if (@hasDecl(Job, "Out")) Job.Out else void;
}

/// The result `run` returns, from its return type: `publr.Error!Out`; void for `!void`.
fn result_of(comptime Run: type) type {
    const returned = @typeInfo(Run).@"fn".return_type orelse void;

    return switch (@typeInfo(returned)) {
        .error_union => |union_info| union_info.payload,
        else => returned,
    };
}

pub fn is_job(comptime Candidate: type) bool {
    return @typeInfo(Candidate) == .@"struct" and @hasDecl(Candidate, "is_job");
}

/// When a job that has failed `attempts` times runs again: a minute, doubling, up to a day.
pub fn backoff_ms(attempts: u32) i64 {
    std.debug.assert(attempts < attempts_max);
    std.debug.assert(backoff_ms_min < backoff_ms_max);

    const doubled = backoff_ms_min << @intCast(attempts);

    return @min(doubled, backoff_ms_max);
}

test "a job's waits double from a minute and stop at a day" {
    try std.testing.expectEqual(backoff_ms_min, backoff_ms(0));
    try std.testing.expectEqual(backoff_ms_min * 4, backoff_ms(2));
    try std.testing.expect(backoff_ms(attempts_max - 1) <= backoff_ms_max);

    const Hold = struct {
        hold: []const u8,
    };
    const Release = define(Hold, .{
        .name = "release_hold",
        .run = struct {
            fn run(_: *anyopaque, _: Hold) error{Failed}!void {}
        }.run,
    });
    const Nightly = define(void, .{
        .name = "nightly",
        .schedule = "0 3 * * *",
        .run = struct {
            fn run(_: *anyopaque) error{Failed}!u32 {
                return 1;
            }
        }.run,
    });

    try std.testing.expect(is_job(Release));
    try std.testing.expect(!is_job(Hold));
    try std.testing.expectEqualStrings("release_hold", Release.verb);
    try std.testing.expectEqualStrings("", Release.schedule_text);
    try std.testing.expect(Release.Out == void);
    try std.testing.expectEqualStrings("0 3 * * *", schedule_of_job(Nightly));
    try std.testing.expect(OutOf(Nightly) == u32);
}

/// A template's `call` names an operation or a job that answers alike (`<plugin>.<name>`): a
/// plugin never has both under one name.
pub fn names_apart(
    comptime plugin: []const u8,
    comptime operations: anytype,
    comptime jobs: []const type,
) void {
    comptime {
        for (jobs) |Job| {
            if (OutOf(Job) == void) {
                continue;
            }

            for (operations) |Operation| {
                if (std.mem.eql(u8, Operation.name, plugin ++ "." ++ Job.verb)) {
                    @compileError("plugin " ++ plugin ++ ": job `" ++ Job.verb ++ "` answers, " ++
                        "and so does operation `" ++ Operation.name ++ "`: a template's " ++
                        "`call` could not tell them apart; name one differently");
                }
            }
        }
    }
}
