//! Background work: each run of work done away from a request (pages rebuilt after a
//! change, an import), how far it got and what failed. The admin's top bar shows the runs
//! in progress; Settings › Background work keeps them all.
const operation = @import("../operation.zig");

pub const namespace: operation.Namespace = .{
    .name = "work",
    .label = "Background work",
    .area = .system,
    .summary = "Work done away from a request: its progress and what failed",
    .details =
    \\A run of background work says what it does and what started it, how many items it
    \\has and how many are done, and the items that failed with why. The admin's
    \\notifications list the latest runs that went on for two seconds or more; one that
    \\ended since a person last opened them counts as unread for that person.
    \\Administrators only.
    ,
};

pub const Run = struct {
    id: i64,
    /// What it does: `Rebuilding pages`.
    label: []const u8,
    /// What started it: `Template edited: content/post.publr`.
    cause: []const u8,
    /// The plugin that runs it; empty for core.
    owner: []const u8,
    /// `running`, `done` or `failed`.
    state: []const u8,
    done: i64,
    /// 0 while not known.
    total: i64,
    failed: i64,
    started_at: i64,
    /// 0 while running.
    finished_at: i64,
    /// How long it has run, or ran.
    elapsed_ms: i64,
};

pub const Failure = struct {
    /// What failed: a page's address, a row.
    item: []const u8,
    reason: []const u8,
};

const example_run: Run = .{
    .id = 7,
    .label = "Rebuilding pages",
    .cause = "Template edited: content/post.publr",
    .owner = "",
    .state = "running",
    .done = 120,
    .total = 4300,
    .failed = 0,
    .started_at = 1_790_000_000_000,
    .finished_at = 0,
    .elapsed_ms = 42_000,
};

pub const Start = struct {
    pub const name = "work.start";
    pub const description = "Start a run of background work";
    pub const details =
        \\Says what the run does and what started it, and how many items it has when that is
        \\known. Answers its id, which `work.step`, `work.fail` and `work.finish` name.
        \\Administrators only.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        label: []const u8,
        cause: []const u8 = "",
        total: u32 = 0,
    };
    pub const Out = struct {
        id: i64,
    };
    pub const example: In = .{
        .label = "Importing products",
        .cause = "products.csv uploaded",
        .total = 250,
    };
    pub const example_out: Out = .{
        .id = 7,
    };
    pub const field_docs: operation.Docs(In) = .{
        .label = "What it does, up to 120 characters: `Importing products`",
        .cause = "What started it, up to 200 characters",
        .total = "How many items it has; 0 when not known yet",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .id = "The run's id",
    };
};

pub const Step = struct {
    pub const name = "work.step";
    pub const description = "Say how far a run of background work got";
    pub const details =
        \\`done` items of `total` so far; a `total` of 0 keeps the one it had. Fails Conflict
        \\for a run that already ended. Administrators only.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        id: i64,
        done: u32,
        total: u32 = 0,
    };
    pub const Out = struct {};
    pub const example: In = .{
        .id = 7,
        .done = 120,
    };
    pub const example_out: Out = .{};
    pub const field_docs: operation.Docs(In) = .{
        .id = "The run's id",
        .done = "How many items are done",
        .total = "How many it has, when that changed; 0 keeps it",
    };
    pub const output_docs: operation.Docs(Out) = .{};
};

pub const Fail = struct {
    pub const name = "work.fail";
    pub const description = "Say an item of a run of background work failed";
    pub const details =
        \\The run goes on and ends as failed. Up to 200 failures are kept with their reason;
        \\more are counted. Administrators only.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        id: i64,
        item: []const u8,
        reason: []const u8 = "",
    };
    pub const Out = struct {};
    pub const example: In = .{
        .id = 7,
        .item = "/posts/hello",
        .reason = "The template read a field the type does not have",
    };
    pub const example_out: Out = .{};
    pub const field_docs: operation.Docs(In) = .{
        .id = "The run's id",
        .item = "What failed: a page's address, a row",
        .reason = "Why",
    };
    pub const output_docs: operation.Docs(Out) = .{};
};

pub const Finish = struct {
    pub const name = "work.finish";
    pub const description = "End a run of background work";
    pub const details =
        \\Ends it as done, or as failed with `stopped`; a run whose items failed ends as failed
        \\either way. Administrators only.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        id: i64,
        stopped: bool = false,
    };
    pub const Out = struct {};
    pub const example: In = .{
        .id = 7,
    };
    pub const example_out: Out = .{};
    pub const field_docs: operation.Docs(In) = .{
        .id = "The run's id",
        .stopped = "It stopped short of its items",
    };
    pub const output_docs: operation.Docs(Out) = .{};
};

pub const Now = struct {
    pub const name = "work.now";
    pub const description = "The runs of background work the admin's notifications list";
    pub const details =
        \\The latest runs that went on for two seconds or more, those still going first, and
        \\how many of those that ended since the caller last read them (`work.read`).
        \\Changes nothing. Administrators only.
    ;
    pub const kind: operation.Kind = .read;
    pub const In = struct {};
    pub const Out = struct {
        runs: []const Run,
        /// Runs that ended since the caller last read them.
        unread: u32,
    };
    pub const example: In = .{};
    pub const example_out: Out = .{
        .runs = &.{example_run},
        .unread = 1,
    };
    pub const field_docs: operation.Docs(In) = .{};
    pub const output_docs: operation.Docs(Out) = .{
        .runs = "Each run: what it does and what started it, its state, done of total, " ++
            "how many failed, when it started and ended, how long it ran",
        .unread = "How many ended since the caller last read them",
    };
};

pub const Read = struct {
    pub const name = "work.read";
    pub const description = "Mark the background work notifications read";
    pub const details =
        \\For the caller alone: runs that ended until now no longer count as unread.
        \\Administrators only.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {};
    pub const Out = struct {};
    pub const example: In = .{};
    pub const example_out: Out = .{};
    pub const field_docs: operation.Docs(In) = .{};
    pub const output_docs: operation.Docs(Out) = .{};
};

pub const List = struct {
    pub const name = "work.list";
    pub const description = "Every run of background work, newest first";
    pub const details =
        \\A page of runs at a time, `before` the last one's id. The newest 1,000 are kept.
        \\Changes nothing. Administrators only.
    ;
    pub const kind: operation.Kind = .read;
    pub const In = struct {
        before: i64 = 0,
        limit: u32 = 50,
    };
    pub const Out = struct {
        runs: []const Run,
        /// The id to ask `before` for the next page; 0 on the last.
        next: i64,
    };
    pub const example: In = .{};
    pub const example_out: Out = .{
        .runs = &.{example_run},
        .next = 0,
    };
    pub const field_docs: operation.Docs(In) = .{
        .before = "The last run's id of the page before; 0 for the newest",
        .limit = "How many at most; 50 when omitted, up to 100",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .runs = "The runs, newest first",
        .next = "Where the next page starts; 0 on the last",
    };
};

pub const Get = struct {
    pub const name = "work.get";
    pub const description = "One run of background work, with its failed items";
    pub const details =
        \\Fails NotFound for a run not kept. Changes nothing. Administrators only.
    ;
    pub const kind: operation.Kind = .read;
    pub const In = struct {
        id: i64,
    };
    pub const Out = struct {
        run: Run,
        failures: []const Failure,
    };
    pub const example: In = .{
        .id = 7,
    };
    pub const example_out: Out = .{
        .run = example_run,
        .failures = &.{},
    };
    pub const field_docs: operation.Docs(In) = .{
        .id = "The run's id",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .run = "The run",
        .failures = "Its failed items with why, up to 200",
    };
};
