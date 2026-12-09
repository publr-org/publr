//! Background work (`publr/operations/work.zig`): runs reported and read. Core's own work
//! reports through `sdk/background_work.zig`; these are the same steps for a plugin's code
//! (`ctx.work()`) and for whoever drives a run from outside (the CLI, an agent), and the
//! reads Settings › Background work shows. The bell reads them through `notification.now`.
const std = @import("std");
const sdk = @import("../sdk.zig");
const store = @import("../store.zig");
const reporting = @import("../sdk/background_work.zig");
const public = @import("../publr/operations/work.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;

pub const namespace = public.namespace;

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

/// The same for one plugins reach beside administrators, for their own runs.
fn Reported(comptime Shape: type, comptime runner: anytype) type {
    comptime std.debug.assert(Shape.plugins_too);

    return struct {
        pub const shape = Shape;
        pub const name = Shape.name;
        pub const plugins_too = Shape.plugins_too;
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

pub const Start = Reported(public.Start, start);
pub const Step = Reported(public.Step, step);
pub const Fail = Reported(public.Fail, fail);
pub const Finish = Reported(public.Finish, finish);

pub const Current = struct {
    pub const shape = public.Current;
    pub const name = shape.name;
    pub const plugins_only = shape.plugins_only;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;
    pub const run = current;
};
pub const List = Operation(public.List, list);
pub const Get = Operation(public.Get, get);

pub const operations = [_]type{ Start, Step, Fail, Finish, Current, List, Get };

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

fn current(ctx: *Ctx, in: public.Current.In, granted: *const Grant) Error!public.Current.Out {
    std.debug.assert(granted.allows());
    std.debug.assert(ctx.work_run >= 0);
    _ = in;

    return .{
        .id = ctx.work_run,
    };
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
        .for_person = run.for_person,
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
