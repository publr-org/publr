//! Settings › Background work: every run of work done away from a request (`work.list`),
//! a page of them at a time, and each run's own page (`work.get`) with its failed items.
const std = @import("std");
const admin = @import("../admin.zig");
const registry = @import("../../server/registry.zig");
const work = @import("../../operations/work.zig");
const public = @import("../../publr/operations/work.zig");
const activity_page = @import("activity.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const Session = admin.Session;
const views = admin.views;

pub const back = "/admin/settings/background-work";
pub const routes_count: u32 = 2;

pub fn register(router: anytype) void {
    std.debug.assert(router.routes_len > 0);

    router.get(back, &list);
    router.get(back ++ "/:id", &show);
}

fn list(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);

    var session = try admin.require(request, response, ctx) orelse return;
    const before_text = admin.query_param(&session, "before") orelse "";
    var before: i64 = 0;

    if (before_text.len > 0) {
        // Dropped error: a `before` that is not a run's id lists the newest.
        before = std.fmt.parseInt(i64, before_text, 10) catch 0;
    }

    const listed = registry.SDK.dispatch(&session.ctx, work.List, .{
        .before = @max(before, 0),
    }) catch |err| return admin.fail(&session, err, "/admin/settings");
    const arena = session.arena;
    const rows = try arena.alloc(views.WorkRuns.RunsItem, listed.runs.len);

    for (listed.runs, rows) |run, *row| {
        const when = try activity_page.when_of(arena, session.local_ms(run.started_at));

        row.* = .{
            .label = run.label,
            .cause = run.cause,
            .state = run.state,
            .progress = try progress_of(arena, run),
            .failed = @floatFromInt(run.failed),
            .date = when.date,
            .time = when.time,
            .took = try took_of(arena, run.elapsed_ms),
            .href = try std.fmt.allocPrint(arena, "{s}/{d}", .{ back, run.id }),
        };
    }

    try admin.screen(&session, .ok, views.WorkRuns, .{
        .runs = rows,
        .next_href = if (listed.next > 0)
            try std.fmt.allocPrint(arena, "{s}?before={d}", .{ back, listed.next })
        else
            "",
    }, .{});
}

fn show(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);

    var session = try admin.require(request, response, ctx) orelse return;
    const id_text = try admin.param(&session, "id", back) orelse return;
    // Dropped error: an address that is not a run's id names no run.
    const id = std.fmt.parseInt(i64, id_text, 10) catch {
        return admin.fail(&session, error.NotFound, back);
    };
    const read = registry.SDK.dispatch(&session.ctx, work.Get, .{
        .id = id,
    }) catch |err| return admin.fail(&session, err, back);
    const run = read.run;
    const arena = session.arena;

    const failures = try arena.alloc(views.WorkRun.FailuresItem, read.failures.len);

    for (read.failures, failures) |one, *row| {
        row.* = .{
            .item = one.item,
            .reason = one.reason,
        };
    }

    const when = try activity_page.when_of(arena, session.local_ms(run.started_at));
    const share: i64 = if (run.total > 0)
        @divTrunc(@min(run.done, run.total) * 100, run.total)
    else if (std.mem.eql(u8, run.state, "running")) 0 else 100;

    try admin.screen(&session, .ok, views.WorkRun, .{
        .label = run.label,
        .cause = run.cause,
        .owner = run.owner,
        .state = run.state,
        .done = @floatFromInt(run.done),
        .total = @floatFromInt(run.total),
        .failed = @floatFromInt(run.failed),
        .progress = try progress_of(arena, run),
        .width = try std.fmt.allocPrint(arena, "{d}%", .{share}),
        .started = try std.fmt.allocPrint(arena, "{s} {s}", .{ when.date, when.time }),
        .took = try took_of(arena, run.elapsed_ms),
        .failures = failures,
        .list_href = back,
    }, .{});
}

/// `120 / 4300`, or how many are done when the total is not known.
fn progress_of(arena: std.mem.Allocator, run: public.Run) Error![]const u8 {
    std.debug.assert(run.done >= 0);

    if (run.total > 0) {
        return std.fmt.allocPrint(arena, "{d} / {d}", .{ run.done, run.total });
    }

    return std.fmt.allocPrint(arena, "{d}", .{run.done});
}

/// `42s`, `3m 5s`, `2h 10m`.
fn took_of(arena: std.mem.Allocator, elapsed_ms: i64) Error![]const u8 {
    std.debug.assert(elapsed_ms >= 0);

    const seconds = @divTrunc(elapsed_ms, 1000);

    if (seconds < 60) {
        return std.fmt.allocPrint(arena, "{d}s", .{seconds});
    }

    if (seconds < 3600) {
        return std.fmt.allocPrint(arena, "{d}m {d}s", .{
            @divTrunc(seconds, 60),
            @mod(seconds, 60),
        });
    }

    return std.fmt.allocPrint(arena, "{d}h {d}m", .{
        @divTrunc(seconds, 3600),
        @mod(@divTrunc(seconds, 60), 60),
    });
}
