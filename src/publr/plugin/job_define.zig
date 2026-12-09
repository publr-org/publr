//! `publr.job.define(In, .{ .name, .run, .on_failure })`: work a plugin's code queues with
//! `ctx.enqueue(Job, in)`, run later by the server's worker, as the plugin, never in the
//! caller's request. A run that fails is tried again later; after the last attempt
//! `on_failure` hears the `publr.Error` it ended with (`ctx.failure()` names a declared
//! refusal), and the job is kept as failed. A job with `.due` is queued by a record
//! instead: when its datetime field's moment comes.
const std = @import("std");
const words = @import("words.zig");

/// The runs a job gets before it is kept as failed.
pub const attempts_max: u32 = 8;
/// The wait after a first failure, doubling with each one after it.
pub const backoff_ms_min: i64 = 60 * 1000;
/// The longest wait between two runs.
pub const backoff_ms_max: i64 = 24 * 60 * 60 * 1000;

/// How often a repeating job runs.
pub const Every = union(enum) {
    day,
    hour,
    minutes: u32,
};

/// When in the day (`.every = .day`) or the hour (`.every = .hour`, `minute` only) it runs,
/// in the site's time zone.
pub const At = struct {
    hour: u8 = 0,
    minute: u8 = 0,
};

pub const Due = @import("../model/sandboxed_plugin.zig").Due;

/// What a `.due` job is queued with: the record it runs for.
pub const DueInput = struct {
    record: []const u8,
};

const minute_ms: i64 = 60 * 1000;
const hour_ms: i64 = 60 * minute_ms;
const day_ms: i64 = 24 * hour_ms;
/// How long an `.ephemeral` job has from queued to finished unless it says.
pub const ephemeral_timeout_ms_default: u32 = 30_000;
const year_ms: i64 = 365 * day_ms;

/// A job code queues with `ctx.enqueue(Job, in)`: `publr.job.define(In, .{ .name, .run,
/// .on_failure, .on_conflict })`.
pub fn define(comptime In: type, comptime options: anytype) type {
    comptime {
        if (@hasField(@TypeOf(options), "every") or @hasField(@TypeOf(options), "at")) {
            @compileError("a repeating job is `publr.job.define_recurring(.{ .name, .run, " ++
                ".every, .at })`");
        }
    }

    return Defined(In, options);
}

/// A job that runs on its own, again and again: `publr.job.define_recurring(.{ .name, .run,
/// .every = .day, .at = .{ .hour = 3 } })`; its `run` takes no input.
pub fn define_recurring(comptime options: anytype) type {
    comptime {
        if (!@hasField(@TypeOf(options), "every")) {
            @compileError("a recurring job says how often: `.every = .day`, `.hour` or " ++
                "`.{ .minutes = 15 }`");
        }

        if (@hasField(@TypeOf(options), "due")) {
            @compileError("a job runs either again and again (`.every`) or when a record's " ++
                "field says (`.due`), not both");
        }
    }

    return Defined(void, options);
}

fn Defined(comptime In: type, comptime options: anytype) type {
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
                std.mem.eql(u8, field, "on_failure") or std.mem.eql(u8, field, "every") or
                std.mem.eql(u8, field, "at") or std.mem.eql(u8, field, "on_conflict") or
                std.mem.eql(u8, field, "due") or std.mem.eql(u8, field, "ephemeral") or
                std.mem.eql(u8, field, "timeout_ms") or std.mem.eql(u8, field, "work");

            if (!known) {
                @compileError("a job takes `.name`, `.run`, `.on_failure`, `.on_conflict`, " ++
                    "`.every`, `.at`, `.due`, `.ephemeral`, `.timeout_ms` and `.work`, not `." ++
                    field ++ "`");
            }
        }
    }

    const due: ?Due = if (@hasField(Options, "due")) due_of(In, options.due) else null;
    const ephemeral = @hasField(Options, "ephemeral") and options.ephemeral;
    const work: []const u8 = if (@hasField(Options, "work")) work_of(options.work) else "";
    const Answer = answer_of(@TypeOf(options.run));
    const timeout: u32 = if (@hasField(Options, "timeout_ms"))
        options.timeout_ms
    else if (ephemeral)
        ephemeral_timeout_ms_default
    else
        0;

    comptime {
        if (Answer != void and !ephemeral) {
            @compileError("job `" ++ options.name ++ "` answers (its `run` returns a value): " ++
                "only an `.ephemeral = true` job has someone waiting for an answer");
        }

        if (ephemeral and (due != null or @hasField(Options, "every"))) {
            @compileError("job `" ++ options.name ++ "` is `.ephemeral`: it runs once when " ++
                "asked, never on a record's date or a schedule");
        }
    }

    return struct {
        pub const is_job = true;
        /// What `run` takes: the record as it is now for a `.due` job.
        pub const Input = if (due != null) In.Held else In;
        /// The record definition a `.due` job follows, else void.
        pub const Record = if (due != null) In else void;
        pub const due_on: ?Due = due;
        pub const verb: []const u8 = options.name;
        pub const run = options.run;
        pub const on_failure = if (@hasField(Options, "on_failure")) options.on_failure else null;
        /// Heard when a run ends in `Conflict` (what it changes was changed meanwhile): the
        /// job is not run again, and keeps the record and the person's values.
        pub const on_conflict = if (@hasField(Options, "on_conflict"))
            options.on_conflict
        else
            null;
        pub const every: ?Every = if (@hasField(Options, "every"))
            every_of(options.every)
        else
            null;
        pub const at: At = if (@hasField(Options, "at")) at_of(options.at) else .{};
        /// Run once for someone waiting (a template's `call` in a dynamic island): cancelled
        /// and cleared once `timeout_ms` passes, its answer kept only until delivered.
        pub const is_ephemeral: bool = ephemeral;
        /// How long from queued to finished, retries included, before it is cancelled; 0 for
        /// no limit.
        pub const timeout_ms: u32 = timeout;
        /// What `run` gives back to whoever waits for it; void for a job that only works.
        pub const Out = Answer;
        /// Each run reported as background work under this label (`.work = "Syncing
        /// stock"`); empty for a job that is not.
        pub const work_label: []const u8 = work;
    };
}

/// `Job`'s `.work` label; empty for a job not reported, a webhook's run's among them.
pub fn work_of_job(comptime Job: type) []const u8 {
    return if (@hasDecl(Job, "work_label")) Job.work_label else "";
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

/// What `Job` answers whoever waits for it; void for a job that only works, a webhook's run
/// among them.
pub fn OutOf(comptime Job: type) type {
    return if (@hasDecl(Job, "Out")) Job.Out else void;
}

/// Whether `Job` is `.ephemeral`; a webhook's run never is.
pub fn ephemeral_of(comptime Job: type) bool {
    return @hasDecl(Job, "is_ephemeral") and Job.is_ephemeral;
}

/// `Job`'s `.timeout_ms`; 0 for none, a webhook's run's among them.
pub fn timeout_of(comptime Job: type) u32 {
    return if (@hasDecl(Job, "timeout_ms")) Job.timeout_ms else 0;
}

/// The answer `run` returns, from its return type: `publr.Error!Out`; void for `!void`.
fn answer_of(comptime Run: type) type {
    const returned = @typeInfo(Run).@"fn".return_type orelse void;

    return switch (@typeInfo(returned)) {
        .error_union => |union_info| union_info.payload,
        else => returned,
    };
}

fn every_of(comptime given: anytype) Every {
    const made: Every = if (@TypeOf(given) == Every)
        given
    else if (@typeInfo(@TypeOf(given)) == .enum_literal)
        @field(Every, @tagName(given))
    else
        .{
            .minutes = given.minutes,
        };

    if (made == .minutes and (made.minutes == 0 or made.minutes > 24 * 60)) {
        @compileError("`.every = .{ .minutes = n }` takes 1 to 1,440 minutes");
    }

    std.debug.assert(made != .minutes or made.minutes > 0);

    return made;
}

fn at_of(comptime given: anytype) At {
    var made: At = .{};

    inline for (comptime std.meta.fieldNames(@TypeOf(given))) |field_name| {
        @field(made, field_name) = @field(given, field_name);
    }

    if (made.hour >= 24 or made.minute >= 60) {
        @compileError("`.at` is an hour of 0 to 23 and a minute of 0 to 59");
    }

    std.debug.assert(made.hour < 24 and made.minute < 60);

    return made;
}

/// `.due = .{ .field = .starts_at, .before = .{ .days = 3 } }` on a job of a record, content
/// or internal (`publr.job.define(Events.record, ...)`), the field a `publr.Time`; with
/// `.yearly = true` it runs on every return of the date (`.field = .birthday`).
fn due_of(comptime Record: type, comptime given: anytype) Due {
    comptime {
        const Given = @TypeOf(given);

        if (!@hasDecl(Record, "publr_record_definition")) {
            @compileError("a job with `.due` takes the record it follows: " ++
                "`publr.job.define(Subscriptions.record, .{ .due = ... })`");
        }

        if (!@hasField(Given, "field")) {
            @compileError("`.due` names the record's datetime field: `.field = .starts_at`");
        }

        const field = @tagName(given.field);

        if (!@hasField(Record.Doc, field)) {
            @compileError("`.due`: " ++ Record.type_name ++ " has no field `" ++ field ++ "`");
        }

        const Field = @FieldType(Record.Doc, field);

        if (Field != words.Time and Field != ?words.Time) {
            @compileError("`.due` follows a datetime field (`publr.Time`); `" ++ field ++
                "` is not one");
        }

        var offset_ms: i64 = 0;
        var yearly = false;

        for (std.meta.fieldNames(Given)) |name| {
            if (std.mem.eql(u8, name, "before")) {
                offset_ms -= offset_of(given.before);
            } else if (std.mem.eql(u8, name, "after")) {
                offset_ms += offset_of(given.after);
            } else if (std.mem.eql(u8, name, "yearly")) {
                yearly = given.yearly;
            } else if (!std.mem.eql(u8, name, "field")) {
                @compileError("`.due` takes `.field`, `.before`, `.after` and `.yearly`, not `." ++
                    name ++ "`");
            }
        }

        if (yearly and (offset_ms <= -year_ms or offset_ms >= year_ms)) {
            @compileError("`.due`: a yearly moment's offset is under a year");
        }

        return .{
            .type = Record.type_name,
            .field = field,
            .offset_ms = offset_ms,
            .internal = Record.is_internal,
            .yearly = yearly,
        };
    }
}

/// An offset shaped like `.every`: `.day`, `.hour`, or `.{ .days = 3 }`, `.{ .hours = 2 }`,
/// `.{ .minutes = 30 }`, together if need be.
fn offset_of(comptime given: anytype) i64 {
    comptime {
        if (@typeInfo(@TypeOf(given)) == .enum_literal) {
            return switch (@field(Every, @tagName(given))) {
                .day => day_ms,
                .hour => hour_ms,
                .minutes => @compileError("an offset of minutes is `.{ .minutes = 30 }`"),
            };
        }

        var made: i64 = 0;

        for (std.meta.fieldNames(@TypeOf(given))) |unit| {
            const count: i64 = @field(given, unit);
            const each: i64 = if (std.mem.eql(u8, unit, "days"))
                day_ms
            else if (std.mem.eql(u8, unit, "hours"))
                hour_ms
            else if (std.mem.eql(u8, unit, "minutes"))
                minute_ms
            else
                @compileError("an offset is in `.days`, `.hours` or `.minutes`, not `." ++
                    unit ++ "`");

            if (count < 0) {
                @compileError("an offset counts forward: `.before` or `.after` says which way");
            }

            made += count * each;
        }

        return made;
    }
}

pub fn is_job(comptime Candidate: type) bool {
    return @typeInfo(Candidate) == .@"struct" and @hasDecl(Candidate, "is_job");
}

/// The first moment after `now_ms` a job repeating `every`, `at`, runs.
pub fn next_after(every: Every, at: At, now_ms: i64) i64 {
    std.debug.assert(now_ms >= 0);
    std.debug.assert(at.hour < 24 and at.minute < 60);

    const period: i64, const offset: i64 = switch (every) {
        .day => .{ day_ms, at.hour * hour_ms + at.minute * minute_ms },
        .hour => .{ hour_ms, at.minute * minute_ms },
        .minutes => |count| .{ @max(count, 1) * minute_ms, 0 },
    };
    const next = @divFloor(now_ms - offset, period) * period + period + offset;

    std.debug.assert(next > now_ms and next - now_ms <= period);

    return next;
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

    try std.testing.expect(is_job(Release));
    try std.testing.expect(Release.every == null);

    // 2026-10-19 10:30 UTC: the next 03:00 is tomorrow's, the next hour at :15 is 11:15.
    const now_ms: i64 = 1_792_405_800_000;

    try std.testing.expectEqual(now_ms + 16 * hour_ms + 30 * minute_ms, next_after(.day, .{
        .hour = 3,
    }, now_ms));
    try std.testing.expectEqual(now_ms + 45 * minute_ms, next_after(.hour, .{
        .minute = 15,
    }, now_ms));
    try std.testing.expectEqual(now_ms + 15 * minute_ms, next_after(.{
        .minutes = 15,
    }, .{}, now_ms));
    try std.testing.expect(!is_job(Hold));
    try std.testing.expectEqualStrings("release_hold", Release.verb);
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
