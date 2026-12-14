//! A queued run's write: a job or an `on` hook run is one transaction, as an operation is.
//! What it changes and the events it emits (`ctx.emit`) commit together when it ends well,
//! and roll back together when it fails. An outside call never waits inside a write: before
//! one (`http.fetch`, each wait for a stream's next piece, a download, a mail sent), what the
//! run wrote so far commits, and the next write begins with the first thing the run reads or
//! writes after it, so the site's other writes never wait on another server. An operation the
//! run calls that calls out itself (an email provider's) is no exception, as long as it wrote
//! nothing before: what it has written is its own, kept or undone whole, and is not ended here.
//! A run that failed for the last time has its writes undone, and its `on_failure` writes kept.
//! A conflict ends a run for good, as it would be one however often it ran; but not one met
//! after a call while which the site was written to, which is what reading afresh settles.
const std = @import("std");
const db = @import("../lib/db.zig");
const context = @import("context.zig");
const Error = @import("operation.zig").Error;

const Ctx = context.Ctx;

/// How long the write after an outside call waits for another process's lock: the call is
/// made, so giving up sooner would only have it made again by the run's next try.
const begin_wait_ms: u32 = 60_000;

pub const JobWrite = struct {
    transaction: db.Transaction,
    /// Where the run's events go: the SDK's own hand, as an operation's.
    notify: context.Notify,
    parent: ?context.OperationId,
    notify_before: ?context.Notify,
    refusal_before: ?Error,
    /// The run failed and its writes were undone; what follows (`on_failure`) is kept.
    failed: bool = false,
    /// No run comes after this one if it fails.
    last: bool = false,

    /// Starts the run's write; `ctx.job_write` points at it until `close`.
    pub fn open(ctx: *Ctx, notify: context.Notify) Error!JobWrite {
        std.debug.assert(ctx.db.transaction_depth == 0);
        std.debug.assert(ctx.job_write == null);

        const write: JobWrite = .{
            .transaction = try ctx.db.transaction(),
            .notify = notify,
            .parent = ctx.parent,
            .notify_before = ctx.notify,
            .refusal_before = ctx.event_refusal,
        };

        ctx.parent = ctx.allocate_operation_id();
        ctx.notify = notify;
        ctx.event_refusal = null;
        ctx.db.late_refused = false;
        ctx.db.changed_while_off = false;

        return write;
    }

    /// Whether the run, ending in `Conflict`, is tried again as after any other failure: it
    /// called out, others wrote meanwhile, and so what it read before may be what conflicts.
    pub fn conflict_again(write: *const JobWrite, ctx: *Ctx) bool {
        std.debug.assert(!write.transaction.finished);
        std.debug.assert(ctx.db.transaction_depth > 0);

        if (write.last) {
            return false;
        }

        // Dropped error: without the lock nobody knows, so it is tried again.
        ctx.db.begin_put_off() catch return true;

        return ctx.db.changed_while_off;
    }

    /// Before an outside call: what the run wrote so far commits, and a new write is open
    /// that locks nothing until the run reads or writes again. Inside an operation that has
    /// written, nothing commits: that write is not the run's to end.
    pub fn step(write: *JobWrite, ctx: *Ctx) Error!void {
        std.debug.assert(!write.transaction.finished);
        std.debug.assert(ctx.db.transaction_depth >= write.transaction.depth);

        if (refused_in(ctx)) |refused| {
            return refused;
        }

        const locked = !try ctx.db.put_off(begin_wait_ms);

        if (locked) {
            std.log.debug("job {s}: calls out inside an operation that wrote", .{ctx.job});
        }
    }

    /// The run failed: its writes are undone, and a new write starts for what follows.
    pub fn undo(write: *JobWrite, ctx: *Ctx) Error!void {
        std.debug.assert(!write.transaction.finished);
        std.debug.assert(ctx.db.transaction_depth == write.transaction.depth);

        write.transaction.rollback();
        // What follows is heard once, so it waits for the lock as a write after a call does.
        write.transaction = ctx.db.transaction_late(begin_wait_ms);
        try ctx.db.begin_put_off();
        write.failed = true;
        ctx.event_refusal = null;
        ctx.db.late_refused = false;
    }

    /// Why what the run wrote may not be kept, though it goes on: an event was refused, or the
    /// lock was when its write began, and something it did then is missing.
    fn refused_in(ctx: *const Ctx) ?Error {
        std.debug.assert(ctx.db.transaction_depth > 0);

        return ctx.event_refusal orelse if (ctx.db.late_refused) error.Busy else null;
    }

    /// Ends the run's write: kept when it `ran` (or failed and was undone already, keeping
    /// what followed), else rolled back. Answers the refusal of an event it emitted, which
    /// undoes the run as a failure would.
    pub fn close(write: *JobWrite, ctx: *Ctx, ran: bool) ?Error {
        std.debug.assert(ctx.db.transaction_depth == write.transaction.depth);
        std.debug.assert(write.transaction.depth == 1);

        const refused = refused_in(ctx);

        defer {
            ctx.db.late_refused = false;
            ctx.db.changed_while_off = false;
            ctx.parent = write.parent;
            ctx.notify = write.notify_before;
            ctx.event_refusal = write.refusal_before;
        }

        if ((ran or write.failed) and refused == null) {
            write.transaction.commit() catch |err| {
                write.transaction.rollback();

                return err;
            };

            return null;
        }

        write.transaction.rollback();

        return refused;
    }
};

/// Right before an outside call in queued work, everything it needs already read: what the
/// run wrote so far commits.
pub fn before_outside_call(ctx: *Ctx) Error!void {
    std.debug.assert(ctx.now_ms >= 0);

    const write = ctx.job_write orelse {
        // An operation a hook's run calls, its write its own: nothing written in it yet,
        // there is nothing to keep, and no reason to lock.
        if (ctx.db.transaction_depth > 0 and !ctx.db.has_written()) {
            const queued = ctx.job.len > 0;

            _ = try ctx.db.put_off(if (queued) begin_wait_ms else db.busy_timeout_ms);
        }

        return;
    };

    std.debug.assert(ctx.job.len > 0);

    try write.step(ctx);
}

const testing = std.testing;

/// A site's database in a file, as two processes have it: the run's connection, in a context
/// of a job, and another's.
const Shared = struct {
    const sdk = @import("../sdk.zig");
    const settings = @import("../store/settings.zig");
    const Runs = sdk.SDK(.{
        .operations = &.{},
    });

    harness: sdk.testing.Harness,
    scratch: testing.TmpDir,
    run: db.Db,
    other: db.Db,
    ctx: Ctx,
    write: JobWrite,

    fn init(shared: *Shared) !void {
        std.debug.assert(begin_wait_ms > 0);

        try shared.harness.init();
        shared.scratch = testing.tmpDir(.{});
        shared.ctx = shared.harness.ctx(.system);

        const arena = shared.ctx.arena;
        const folder = try shared.scratch.dir.realPathFileAlloc(testing.io, ".", arena);
        const path = try std.fs.path.joinZ(arena, &.{ folder, "publr.db" });
        const runtime = &shared.harness.fixture.runtime;

        shared.run = try db.open(runtime, path);
        try db.schema.apply(&shared.run);
        // Told at once when the run has the lock, not after five seconds.
        shared.other = try db.Db.open(runtime, path, .{});

        shared.ctx.db = &shared.run;
        shared.ctx.job = "probe.call";
        shared.write = try .open(&shared.ctx, &Runs.emit_event);
        shared.ctx.job_write = &shared.write;
    }

    fn deinit(shared: *Shared) void {
        std.debug.assert(shared.run.transaction_depth == 0);

        shared.run.close();
        shared.other.close();
        shared.scratch.cleanup();
        shared.harness.deinit();
    }

    fn set(shared: *Shared, connection: *db.Db, key: []const u8) !void {
        std.debug.assert(key.len > 0);

        try settings.set(connection, key, "written", shared.ctx.now_ms);
    }

    fn kept(shared: *Shared, connection: *db.Db, key: []const u8) !bool {
        std.debug.assert(key.len > 0);

        return try settings.get(connection, shared.ctx.arena, key) != null;
    }
};

test "while a run waits on another server its site is written to, and its own writes stay whole" {
    var shared: Shared = undefined;
    try shared.init();
    defer shared.deinit();

    const ctx = &shared.ctx;

    try shared.set(&shared.run, "before");
    try testing.expectError(error.Busy, shared.set(&shared.other, "person.early"));

    // The call is out: what the run wrote is there for all, and people save.
    try before_outside_call(ctx);
    try testing.expect(try shared.kept(&shared.other, "before"));
    try shared.set(&shared.other, "person");
    // A second one straight after, a token renewed before the request it is for.
    try before_outside_call(ctx);
    try shared.set(&shared.other, "person.again");

    // It answered: what the run reads now is as it is until it ends, nobody writing between.
    try testing.expect(try shared.kept(&shared.run, "person"));
    try testing.expectError(error.Busy, shared.set(&shared.other, "person.late"));
    try shared.set(&shared.run, "after");
    try testing.expect(!try shared.kept(&shared.other, "after"));

    // It failed for good: what it wrote since the call is undone, what follows is kept.
    try shared.write.undo(ctx);
    try shared.set(&shared.run, "on_failure");
    ctx.job_write = null;
    try testing.expectEqual(null, shared.write.close(ctx, false));
    try testing.expect(try shared.kept(&shared.other, "before"));
    try testing.expect(!try shared.kept(&shared.other, "after"));
    try testing.expect(try shared.kept(&shared.other, "on_failure"));
}

test "an operation a hook's run calls locks nothing while it waits, unless it wrote" {
    var shared: Shared = undefined;
    try shared.init();
    defer shared.deinit();

    const ctx = &shared.ctx;

    ctx.job_write = null;
    try testing.expectEqual(null, shared.write.close(ctx, true));

    var operation = try ctx.db.transaction();

    _ = try shared.kept(&shared.run, "settings");
    try before_outside_call(ctx);
    try shared.set(&shared.other, "person");
    try shared.set(&shared.run, "sent");
    try before_outside_call(ctx);
    try testing.expectError(error.Busy, shared.set(&shared.other, "person.late"));
    try testing.expect(!try shared.kept(&shared.other, "sent"));
    try operation.commit();
    try testing.expect(try shared.kept(&shared.other, "sent"));
}

test "a run that could not have the lock after its call is refused, whatever it made of it" {
    var shared: Shared = undefined;
    try shared.init();
    defer shared.deinit();

    const ctx = &shared.ctx;

    try before_outside_call(ctx);
    ctx.db.late_wait_ms = 0;

    var held = try shared.other.transaction();

    // As `events.queue` and others do: said on the log, and gone on from.
    try testing.expectError(error.Busy, shared.set(&shared.run, "missing"));
    held.rollback();
    try shared.set(&shared.run, "after");

    try testing.expectError(error.Busy, before_outside_call(ctx));
    ctx.job_write = null;
    try testing.expectEqual(error.Busy, shared.write.close(ctx, true).?);
    try testing.expect(!try shared.kept(&shared.other, "after"));
    try testing.expect(!ctx.db.late_refused);
}

test "a call inside an operation that wrote nothing yet locks nothing; its write is its own" {
    var shared: Shared = undefined;
    try shared.init();
    defer shared.deinit();

    const ctx = &shared.ctx;

    try shared.set(&shared.run, "before");

    // The operation a provider sends with: it reads its settings, then asks its server.
    var nested = try ctx.db.transaction();

    _ = try shared.kept(&shared.run, "settings");
    try before_outside_call(ctx);
    try shared.set(&shared.other, "person");
    try testing.expect(try shared.kept(&shared.other, "before"));

    // It fails after the answer: what it wrote is undone, what the run writes then is not.
    try shared.set(&shared.run, "nested");
    nested.rollback();
    try shared.set(&shared.run, "after");

    ctx.job_write = null;
    try testing.expectEqual(null, shared.write.close(ctx, true));
    try testing.expect(!try shared.kept(&shared.other, "nested"));
    try testing.expect(try shared.kept(&shared.other, "after"));
}

test "a call inside an operation that wrote commits nothing of it" {
    var shared: Shared = undefined;
    try shared.init();
    defer shared.deinit();

    const ctx = &shared.ctx;
    var nested = try ctx.db.transaction();

    try shared.set(&shared.run, "nested");
    try before_outside_call(ctx);
    try testing.expectEqual(@as(u32, 2), ctx.db.transaction_depth);
    try testing.expectError(error.Busy, shared.set(&shared.other, "person"));
    nested.rollback();

    ctx.job_write = null;
    try testing.expectEqual(null, shared.write.close(ctx, true));
    try testing.expect(!try shared.kept(&shared.other, "nested"));
}
