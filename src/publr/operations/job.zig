//! Core's queued work: the jobs waiting, running and done, what one answered, running one
//! again, scheduling and the site's time zone repeating jobs read. Plugins queue their own
//! jobs, take them back and read their results here (`ctx.queue`, `ctx.dequeue`,
//! `ctx.result`).
const operation = @import("../operation.zig");

pub const namespace: operation.Namespace = .{
    .name = "job",
    .label = "Queued work",
    .area = .system,
    .summary = "The work plugins queued, waiting or failed",
    .details =
    \\A plugin queues a job with `ctx.queue`, or declares one on a cron `.schedule`; the server's
    \\worker runs each once it is due, as its plugin, and removes it when it is done. A job
    \\that fails runs again later, up to eight times; after the last it stays here, failed,
    \\with why. An `on` hook that fails runs the same way, as its plugin's `on:<event>`.
    \\A job whose `run` returns a value leaves a result, read by job and input.
    \\Repeating jobs run at times read on the site's clock (`project.set_time_zone`); the
    \\administrator may change a job's schedule or pause it (`job.schedule`).
    \\Core's own outside work (a download, a model's answer) is queued as `publr`'s: what
    \\someone waits on answers at once with an id, and `job answer` reads what landed.
    ,
};

pub const List = struct {
    pub const name = "job.list";
    pub const description = "The jobs waiting to run and the ones that failed for good";
    pub const details =
        \\Administrators only. Waiting jobs come first, soonest due first, then the failed
        \\ones, a page of 200 at a time: `next` continues it. Changes nothing.
    ;
    pub const kind: operation.Kind = .read;
    pub const In = struct {
        after: []const u8 = "",
    };
    pub const Out = struct {
        jobs: []const Listed,
        /// Where the next page of jobs starts; empty after the last.
        next: []const u8 = "",
        /// The jobs that run again and again, as the administrator set them.
        repeating: []const Repeating = &.{},
        /// The site's time zone, which repeating jobs' times are read in.
        time_zone: []const u8 = "UTC",
    };
    pub const Listed = struct {
        id: i64,
        plugin: []const u8,
        name: []const u8,
        input: operation.Json,
        due_at: i64,
        attempts: i64,
        state: []const u8,
        problem: []const u8,
    };
    pub const Repeating = struct {
        plugin: []const u8,
        name: []const u8,
        /// Its cron, as the administrator set it or else as the job declared it.
        schedule: []const u8,
        /// As the job declared it.
        declared: []const u8,
        /// When it runs next (ms); 0 while paused or when its schedule never comes.
        next_at: i64 = 0,
        paused: bool,
    };
    pub const example: In = .{};
    pub const example_out: Out = .{
        .jobs = &.{.{
            .id = 7,
            .plugin = "hello",
            .name = "show",
            .input = .example_of("{\"greeting\":\"0a1b2c3d4e5f60718293a4b5\"}"),
            .due_at = 1792405860000,
            .attempts = 0,
            .state = "waiting",
            .problem = "",
        }},
    };
    pub const field_docs: operation.Docs(In) = .{
        .after = "The page after this one: the `next` the last page answered",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .jobs = "Each job: its id, its plugin and name, its input, when it is due " ++
            "(ms), how many runs failed, `waiting` or `failed`, and the last problem",
        .next = "The next page's `after`; empty after the last",
        .repeating = "Each repeating job: its plugin and name, its cron schedule (and the " ++
            "one it declared), when it runs next, and whether it is paused",
        .time_zone = "The site's time zone, `UTC` unless one was chosen",
    };
};

pub const Answer = struct {
    pub const name = "job.answer";
    pub const description = "What queued work someone waits on answered, once it lands";
    pub const details =
        \\An operation that needs another server (a download, a model's answer) answers at
        \\once with an id and queues the work; this reads it: `waiting` until it lands, then
        \\`done` with the answer, or `failed` with why. Only whoever asked reads it; kept a
        \\day.
    ;
    pub const kind: operation.Kind = .read;
    pub const open = true;
    pub const example_signed_in = true;
    pub const In = struct {
        id: []const u8,
    };
    pub const Out = struct {
        state: []const u8,
        answer: ?operation.Json = null,
        problem: []const u8 = "",
    };
    pub const example: In = .{
        .id = "6a1f0c2e9b3d4a5f60718293",
    };
    pub const example_out: Out = .{
        .state = "done",
        .answer = .example_of("{\"ok\":true,\"reply\":\"OK\"}"),
    };
    pub const field_docs: operation.Docs(In) = .{
        .id = "What the operation answered when it queued the work",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .state = "`waiting`, `done` or `failed`",
        .answer = "The answer, once done, as the operation describes it",
        .problem = "Why it failed",
    };
};

pub const RunAgain = struct {
    pub const name = "job.run_again";
    pub const description = "Run a failed job again";
    pub const details =
        \\Administrators only. The job waits to run at once, its tries counted afresh, as it
        \\was first queued. Refused when no failed job has that id.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        job: i64,
    };
    pub const Out = struct {};
    pub const example: In = .{
        .job = 7,
    };
    pub const example_out: Out = .{};
    pub const field_docs: operation.Docs(In) = .{
        .job = "The failed job's id, from `job.list`",
    };
};

pub const Forget = struct {
    pub const name = "job.forget";
    pub const description = "Clear failed jobs from the list";
    pub const details =
        \\Administrators only. A job that failed for good stays listed until it is run again or
        \\cleared: this clears the one with `job`, or every failed run of the job called `name`.
        \\Waiting and running jobs are never touched.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        job: i64 = 0,
        name: []const u8 = "",
    };
    pub const Out = struct {
        forgotten: u32,
    };
    pub const example: In = .{
        .name = "media_import",
    };
    pub const example_out: Out = .{
        .forgotten = 167,
    };
    pub const field_docs: operation.Docs(In) = .{
        .job = "The failed job's id, from `job.list`; 0 for every failed run of `name`",
        .name = "The job's name (`media_import`); empty with `job` given",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .forgotten = "How many failed jobs were cleared",
    };
};

pub const Run = struct {
    pub const name = "job.run";
    pub const operator_only = true;
    pub const description = "Run a plugin's job now on a test site, its outside answers stubbed";
    pub const details =
        \\For the local operator only (`--as-admin`), on a test site only (as
        \\`project.set_clock`); refused elsewhere with `NotATestSite`. Queues one run of the
        \\job at once, a repeating one too. `fetched` is a file on this machine holding a JSON
        \\list of answers, `[{ "url", "status": 200, "body" }]`, up to 32; a `url` ending in
        \\`*` answers every address it starts. While the run goes, each `http.fetch` its
        \\plugin sends is answered from the list and never leaves the machine, so the plugin
        \\needs no `http.fetch` grant yet; an address with no answer fails `NotStubbed`. The
        \\answers are that run's alone: other runs and other plugins fetch as they would. The
        \\plugin's log marks each answer `stubbed`.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        job: []const u8,
        input: operation.Json = .object,
        fetched: []const u8,
    };
    pub const Out = struct {};
    pub const example: In = .{
        .job = "courier.deliver",
        .input = .example_of("{\"url\":\"https://api.example.com/orders\"}"),
        .fetched = "answers.json",
    };
    pub const example_out: Out = .{};
    pub const field_docs: operation.Docs(In) = .{
        .job = "`<plugin>.<job>`: the plugin's name and its job's",
        .input = "What its `run` takes; a repeating job takes none",
        .fetched = "The answers file's path on this machine",
    };
};

pub const Schedule = struct {
    pub const name = "job.schedule";
    pub const description = "Change a repeating job's schedule, or pause it";
    pub const details =
        \\Administrators only. The schedule is cron, `minute hour day month weekday`, read on
        \\the site's clock (`0 3 * * *` every day at 03:00); empty puts back the one the job
        \\declared. A paused job runs no more until it is resumed; its waiting run is taken
        \\back. Refused for a job that does not repeat, or a schedule that does not read.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        plugin: []const u8,
        name: []const u8,
        schedule: []const u8 = "",
        paused: bool = false,
    };
    pub const Out = struct {};
    pub const example: In = .{
        .plugin = "shop",
        .name = "tidy_carts",
        .schedule = "30 4 * * *",
    };
    pub const example_out: Out = .{};
    pub const field_docs: operation.Docs(In) = .{
        .plugin = "The job's plugin",
        .name = "The job's name, from `job.list`'s `repeating`",
        .schedule = "Cron on the site's clock; empty for the job's own",
        .paused = "Run no more until set false again",
    };
};

pub const SetTimeZone = struct {
    pub const name = "project.set_time_zone";
    pub const description = "Choose the site's time zone";
    pub const details =
        \\Administrators only. A zone's name (`Europe/Warsaw`), `UTC` by default: repeating
        \\jobs run at their times on its clock, summer time included, and their waiting runs
        \\move to match. An older name kept as a link (`US/Pacific`) is taken as its zone
        \\(`America/Los_Angeles`).
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        time_zone: []const u8,
    };
    pub const Out = struct {};
    pub const example: In = .{
        .time_zone = "Europe/Warsaw",
    };
    pub const example_out: Out = .{};
    pub const field_docs: operation.Docs(In) = .{
        .time_zone = "A zone's name from the time zone database, or `UTC`",
    };
};

pub const TimeZone = struct {
    pub const name = "project.time_zone";
    pub const open = true;
    pub const description = "The site's time zone: its name and its rule";
    pub const details =
        \\Anyone. What a plugin's `ctx.time_zone()` answers: the zone's name (`Europe/Warsaw`,
        \\`UTC` until one is chosen with `project.set_time_zone`) and its rule as a POSIX
        \\time zone string, summer time included, for reading moments on the site's clock.
    ;
    pub const kind: operation.Kind = .read;
    pub const In = struct {};
    pub const Out = struct {
        name: []const u8,
        rule: []const u8,
    };
    pub const example: In = .{};
    pub const example_out: Out = .{
        .name = "Europe/Warsaw",
        .rule = "CET-1CEST,M3.5.0,M10.5.0/3",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .name = "The zone's name",
        .rule = "Its rule: offsets and when summer time starts and ends",
    };
};

/// A plugin's job queued, by the plugin itself (`ctx.queue`).
pub const Queue = struct {
    pub const name = "job.queue";
    pub const plugins_only = true;
    pub const description = "Queue one of the calling plugin's jobs";
    pub const details =
        \\Plugins only, for their own jobs. Queued in the caller's write, so a rolled-back
        \\write queues nothing; the run waits until `at_ms` (now when 0) and runs as the
        \\plugin. A job on a `.schedule` is queued by the clock and refused here. A job that
        \\returns a value has its result waiting from now (`job.result`).
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        job: []const u8,
        input: operation.Json = .object,
        at_ms: i64 = 0,
    };
    pub const Out = struct {};
    pub const example: In = .{
        .job = "remind",
        .input = .example_of("{\"cart\":\"0a1b2c3d4e5f60718293a4b5\"}"),
        .at_ms = 1_792_405_860_000,
    };
    pub const example_out: Out = .{};
    pub const field_docs: operation.Docs(In) = .{
        .job = "The job's name under the calling plugin",
        .input = "What its `run` takes",
        .at_ms = "Not before this moment (ms); 0 for as soon as the worker gets to it",
    };
    pub const output_docs: operation.Docs(Out) = .{};
};

/// A plugin's waiting runs of a job taken back (`ctx.dequeue`).
pub const Dequeue = struct {
    pub const name = "job.dequeue";
    pub const plugins_only = true;
    pub const description = "Take back the calling plugin's waiting runs of a job for an input";
    pub const details =
        \\Plugins only, for their own jobs. Every waiting run of the job with this exact
        \\input goes, its run of background work ended as stopped and its result no longer
        \\waiting; one running now finishes. Nothing waiting is not an error.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        job: []const u8,
        input: operation.Json = .object,
    };
    pub const Out = struct {};
    pub const example: In = .{
        .job = "remind",
        .input = .example_of("{\"cart\":\"0a1b2c3d4e5f60718293a4b5\"}"),
    };
    pub const example_out: Out = .{};
    pub const field_docs: operation.Docs(In) = .{
        .job = "The job's name under the calling plugin",
        .input = "The input its runs were queued with",
    };
    pub const output_docs: operation.Docs(Out) = .{};
};

/// The result of a plugin's runs of a job for an input (`ctx.result`).
pub const Result = struct {
    pub const name = "job.result";
    pub const plugins_only = true;
    pub const description = "What the calling plugin's job returned for an input";
    pub const details =
        \\Plugins only, for their own jobs. `none` when no run for this input was queued (or
        \\it was taken back), `waiting` while one is queued or running, `done` with what the
        \\last run that ended returned, `failed` with why it failed for good. Kept until the
        \\same job and input runs again.
    ;
    pub const kind: operation.Kind = .read;
    pub const In = struct {
        job: []const u8,
        input: operation.Json = .object,
    };
    pub const Out = struct {
        /// `none`, `waiting`, `done` or `failed`.
        state: []const u8,
        result: ?operation.Json = null,
        why: []const u8 = "",
    };
    pub const example: In = .{
        .job = "export",
        .input = .example_of("{\"from\":\"2026-11-01\",\"to\":\"2026-11-30\"}"),
    };
    pub const example_out: Out = .{
        .state = "done",
        .result = .example_of("{\"rows\":412}"),
    };
    pub const field_docs: operation.Docs(In) = .{
        .job = "The job's name under the calling plugin",
        .input = "The input its runs were queued with",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .state = "`none`, `waiting`, `done` or `failed`",
        .result = "What the run returned, with `done`",
        .why = "Why it failed for good, with `failed`",
    };
};
