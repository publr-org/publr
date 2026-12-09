//! Reporting background work: a run started with what it is and what started it, its
//! progress, the items that failed, and its end. The admin's notifications follow the runs in
//! progress through the change log's key `background_work`, raised at most once a second
//! a run while it steps.
const std = @import("std");
const sdk = @import("../sdk.zig");
const store = @import("../store.zig");
const deps = @import("../lib/deps.zig");

pub const dependency_key = "background_work";
pub const State = store.background_work.State;

/// How often a run's steps tell the admin, at most.
const raise_every_ms: i64 = 1000;

pub const Started = struct {
    /// What it does, as people read it: `Rebuilding pages`.
    label: []const u8,
    /// What started it: `Template edited: content/post.publr`.
    cause: []const u8 = "",
    /// How many items it has; 0 when not known yet.
    total: u32 = 0,
};

/// A run begun; its id is what its steps and its end name.
pub fn start(ctx: *sdk.Ctx, run: Started) sdk.Error!i64 {
    std.debug.assert(ctx.now_ms >= 0);

    if (run.label.len == 0 or run.label.len > store.background_work.label_len_max) {
        return error.Invalid;
    }

    if (run.cause.len > store.background_work.cause_len_max) {
        return error.Invalid;
    }

    const id = store.background_work.start(ctx.db, .{
        .label = run.label,
        .cause = run.cause,
        .owner = owner_of(ctx),
        .for_person = ctx.caller.user_id() orelse "",
        .total = run.total,
        .now_ms = ctx.now_ms,
    }) catch |err| return failed(err);

    changed(ctx);

    return id;
}

/// `done` of `total` items so far (a `total` of 0 keeps the one it had).
pub fn step(ctx: *sdk.Ctx, id: i64, done: u32, total: u32) sdk.Error!void {
    std.debug.assert(id > 0);

    const run = try running(ctx, id);
    const known = if (total > 0) total else @as(u32, @intCast(@max(run.total, 0)));

    if (known > 0 and done > known) {
        return error.Invalid;
    }

    store.background_work.step(ctx.db, id, done, total, ctx.now_ms) catch |err| {
        return failed(err);
    };

    if (ctx.now_ms - run.updated_at >= raise_every_ms or (known > 0 and done == known)) {
        changed(ctx);
    }
}

/// One item failed, and why: the run goes on, and ends as failed.
pub fn fail_item(ctx: *sdk.Ctx, id: i64, item: []const u8, reason: []const u8) sdk.Error!void {
    std.debug.assert(id > 0);

    if (item.len == 0) {
        return error.Invalid;
    }

    _ = try running(ctx, id);
    store.background_work.fail_item(ctx.db, id, item, reason) catch |err| return failed(err);
    changed(ctx);
}

/// The run ended: `done`, or `failed` when it stopped short. One whose items failed ends
/// as failed either way.
pub fn finish(ctx: *sdk.Ctx, id: i64, state: State) sdk.Error!void {
    std.debug.assert(id > 0);
    std.debug.assert(state != .running);

    _ = try running(ctx, id);
    store.background_work.finish(ctx.db, id, state, ctx.now_ms) catch |err| return failed(err);
    changed(ctx);
}

/// Who runs what the caller starts: the plugin whose code calls, empty for core's own.
pub fn owner_of(ctx: *const sdk.Ctx) []const u8 {
    return switch (ctx.caller) {
        .plugin => |caller| caller.name,
        else => ctx.plugin,
    };
}

/// The run `id`, still running and the caller's; `NotFound` for none or another's,
/// `Conflict` for one that ended.
fn running(ctx: *sdk.Ctx, id: i64) sdk.Error!store.background_work.Run {
    std.debug.assert(id > 0);

    const found = store.background_work.get(ctx.db, ctx.arena, id) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Failed,
    };
    const run = found orelse return error.NotFound;

    // Only the plugin that started a run reports on it; core's own, only core.
    if (!std.mem.eql(u8, run.owner, owner_of(ctx))) {
        return error.NotFound;
    }

    if (!std.mem.eql(u8, run.state, "running")) {
        return error.Conflict;
    }

    return run;
}

fn failed(err: store.background_work.Error) sdk.Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Failed,
    };
}

/// Tells whoever follows `background_work` that a run changed.
pub fn changed(ctx: *sdk.Ctx) void {
    std.debug.assert(dependency_key.len > 0);

    var index: deps.Index = .{
        .db = ctx.db,
        .options = .{
            .quiet_ms = deps.quiet_ms,
        },
    };

    // Dropped error: the context says so (`dependency_failure`), and the write stands.
    index.invalidate(&.{dependency_key}, ctx.now_ms) catch {
        ctx.dependency_failure = true;
    };
}
