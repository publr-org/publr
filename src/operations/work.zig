//! Background work (`publr/operations/work.zig`): runs reported and read. Core's own work
//! reports through `sdk/background_work.zig`; these are the same steps for whoever drives
//! a run from outside (the CLI, an agent), and the reads the admin shows.
const std = @import("std");
const sdk = @import("../sdk.zig");
const store = @import("../store.zig");
const reporting = @import("../sdk/background_work.zig");
const public = @import("../publr/operations/work.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;

pub const namespace = public.namespace;

/// A run is a notification once it has gone on this long.
pub const shown_after_ms: i64 = 2000;
/// How many runs the notifications list, and how many recent runs they look through.
pub const shown_max: u32 = 10;
const looked_max: u32 = 40;

/// The operation `Shape` describes, run by `runner`.
fn Operation(comptime Shape: type, comptime runner: anytype) type {
    return struct {
        pub const shape = Shape;
        pub const name = Shape.name;
        pub const description = Shape.description;
        pub const details = Shape.details;
        pub const kind = Shape.kind;
        pub const In = Shape.In;
        pub const Out = Shape.Out;
        pub const example = Shape.example;
        pub const example_out = Shape.example_out;
        pub const field_docs = Shape.field_docs;
        pub const output_docs = Shape.output_docs;
        pub const run = runner;
    };
}

pub const Start = Operation(public.Start, start);
pub const Step = Operation(public.Step, step);
pub const Fail = Operation(public.Fail, fail);
pub const Finish = Operation(public.Finish, finish);
pub const Now = Operation(public.Now, now);
pub const List = Operation(public.List, list);
pub const Get = Operation(public.Get, get);
pub const Read = Operation(public.Read, read);

pub const operations = [_]type{ Start, Step, Fail, Finish, Now, Read, List, Get };

fn start(ctx: *Ctx, in: public.Start.In, granted: *const Grant) Error!public.Start.Out {
    std.debug.assert(granted.allows());
    std.debug.assert(ctx.now_ms >= 0);

    return .{
        .id = try reporting.start(ctx, .{
            .label = in.label,
            .cause = in.cause,
            .total = in.total,
        }),
    };
}

fn step(ctx: *Ctx, in: public.Step.In, granted: *const Grant) Error!public.Step.Out {
    std.debug.assert(granted.allows());

    if (in.id <= 0) {
        return error.Invalid;
    }

    try reporting.step(ctx, in.id, in.done, in.total);

    return .{};
}

fn fail(ctx: *Ctx, in: public.Fail.In, granted: *const Grant) Error!public.Fail.Out {
    std.debug.assert(granted.allows());

    if (in.id <= 0) {
        return error.Invalid;
    }

    try reporting.fail_item(ctx, in.id, in.item, in.reason);

    return .{};
}

fn finish(ctx: *Ctx, in: public.Finish.In, granted: *const Grant) Error!public.Finish.Out {
    std.debug.assert(granted.allows());

    if (in.id <= 0) {
        return error.Invalid;
    }

    try reporting.finish(ctx, in.id, if (in.stopped) .failed else .done);

    return .{};
}

fn now(ctx: *Ctx, in: public.Now.In, granted: *const Grant) Error!public.Now.Out {
    std.debug.assert(granted.allows());
    std.debug.assert(ctx.now_ms >= 0);
    _ = in;

    const found = store.background_work.list(ctx.db, ctx.arena, 0, looked_max) catch |err| {
        return failed(err);
    };
    const read_at = try read_at_of(ctx);
    var going: std.ArrayList(public.Run) = .empty;
    var ended: std.ArrayList(public.Run) = .empty;
    var unread: u32 = 0;

    for (found) |run| {
        const shown = shown_of(ctx, run);

        // A run quicker than two seconds is no news.
        if (shown.elapsed_ms < shown_after_ms) {
            continue;
        }

        if (run.finished_at == 0) {
            try going.append(ctx.arena, shown);

            continue;
        }

        if (run.finished_at > read_at) {
            unread += 1;
        }

        try ended.append(ctx.arena, shown);
    }

    try going.appendSlice(ctx.arena, ended.items);

    return .{
        .runs = going.items[0..@min(going.items.len, shown_max)],
        .unread = unread,
    };
}

fn read(ctx: *Ctx, in: public.Read.In, granted: *const Grant) Error!public.Read.Out {
    std.debug.assert(granted.allows());
    std.debug.assert(ctx.now_ms >= 0);
    _ = in;

    const key = try read_key(ctx) orelse return .{};
    const value = try std.fmt.allocPrint(ctx.arena, "{d}", .{ctx.now_ms});

    store.settings.set(ctx.db, key, value, ctx.now_ms) catch |err| return failed(err);
    reporting.changed(ctx);

    return .{};
}

/// Where the caller's last read is kept; null for a caller with no account (the CLI acting
/// as the operator), for whom every run stays read.
fn read_key(ctx: *const Ctx) Error!?[]const u8 {
    const user = ctx.caller.user_id() orelse return null;

    std.debug.assert(user.len > 0);

    return try std.fmt.allocPrint(ctx.arena, "work.read_at.{s}", .{user});
}

/// When the caller last read the notifications; now for a caller with no account.
fn read_at_of(ctx: *Ctx) Error!i64 {
    std.debug.assert(ctx.now_ms >= 0);

    const key = try read_key(ctx) orelse return ctx.now_ms;
    const kept = store.settings.get(ctx.db, ctx.arena, key) catch |err| return failed(err);
    const text = kept orelse return 0;

    // Dropped error: a value that is not a time reads as never read.
    return std.fmt.parseInt(i64, text, 10) catch 0;
}

fn list(ctx: *Ctx, in: public.List.In, granted: *const Grant) Error!public.List.Out {
    std.debug.assert(granted.allows());

    if (in.limit == 0 or in.limit > store.background_work.list_max or in.before < 0) {
        return error.Invalid;
    }

    const found = store.background_work.list(ctx.db, ctx.arena, in.before, in.limit) catch |err| {
        return failed(err);
    };
    const runs = try ctx.arena.alloc(public.Run, found.len);

    for (found, runs) |run, *shown| {
        shown.* = shown_of(ctx, run);
    }

    return .{
        .runs = runs,
        .next = if (found.len == in.limit) found[found.len - 1].id else 0,
    };
}

fn get(ctx: *Ctx, in: public.Get.In, granted: *const Grant) Error!public.Get.Out {
    std.debug.assert(granted.allows());

    if (in.id <= 0) {
        return error.Invalid;
    }

    const found = store.background_work.get(ctx.db, ctx.arena, in.id) catch |err| {
        return failed(err);
    };
    const run = found orelse return error.NotFound;
    const kept = store.background_work.failures(ctx.db, ctx.arena, in.id) catch |err| {
        return failed(err);
    };
    const failures = try ctx.arena.alloc(public.Failure, kept.len);

    for (kept, failures) |one, *shown| {
        shown.* = .{
            .item = one.item,
            .reason = one.reason,
        };
    }

    return .{
        .run = shown_of(ctx, run),
        .failures = failures,
    };
}

fn shown_of(ctx: *const Ctx, run: store.background_work.Run) public.Run {
    std.debug.assert(run.id > 0);
    std.debug.assert(run.started_at >= 0);

    const end = if (run.finished_at > 0) run.finished_at else ctx.now_ms;

    return .{
        .id = run.id,
        .label = run.label,
        .cause = run.cause,
        .owner = run.owner,
        .state = run.state,
        .done = run.done,
        .total = run.total,
        .failed = run.failed,
        .started_at = run.started_at,
        .finished_at = run.finished_at,
        .elapsed_ms = @max(end - run.started_at, 0),
    };
}

fn failed(err: store.background_work.Error) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Failed,
    };
}
