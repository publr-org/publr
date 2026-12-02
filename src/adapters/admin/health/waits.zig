//! Settings › Site Health › Outside waits: pages the server drew while a plugin's call to
//! another server made them wait, each kept as it is or counting again.
const std = @import("std");
const admin = @import("../../admin.zig");
const registry = @import("../../../server/registry.zig");
const waits = @import("../../../operations/health/waits.zig");
const translations = @import("../../../operations/health/translations.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const Session = admin.Session;
const views = admin.views;
const tab = "/admin/health/waits";

const Row = views.HealthWaits.WaitsItem;

/// Site Health › Outside waits: every case seen in the last week, and the kept ones.
pub fn page(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const listed = registry.SDK.dispatch(&session.ctx, waits.Waits, .{}) catch |err| {
        return admin.fail(&session, err, "/admin/health");
    };
    const rows = try session.arena.alloc(Row, listed.waits.len);

    for (listed.waits, rows) |wait, *row| {
        row.* = try row_of(&session, wait);
    }

    const Listing = translations.Translations;
    const disagreeing = registry.SDK.dispatch(&session.ctx, Listing, .{}) catch |err| {
        return admin.fail(&session, err, "/admin/health");
    };
    const done = admin.query_param(&session, "done") orelse "";

    try admin.screen(&session, .ok, views.HealthWaits, .{
        .waits = rows,
        .open = @floatFromInt(listed.open),
        .translations_open = @floatFromInt(disagreeing.open),
        .notice = if (std.mem.eql(u8, done, "kept"))
            try session.translated("Kept as it is: it no longer counts.", .{})
        else if (std.mem.eql(u8, done, "counting"))
            try session.translated("It counts again.", .{})
        else
            "",
    }, .{});
}

fn row_of(session: *Session, wait: waits.Wait) Error!Row {
    std.debug.assert(wait.page.len > 0);

    return .{
        .app = wait.app,
        .page = wait.page,
        .plugin = wait.plugin,
        .operation = wait.operation,
        .times = @floatFromInt(wait.times),
        .longest = if (wait.longest_ms < 1000)
            try session.translated("{ms} ms", .{
                .values = &.{.{
                    .name = "ms",
                    .value = try std.fmt.allocPrint(session.arena, "{d}", .{wait.longest_ms}),
                }},
            })
        else
            try session.translated("{seconds} s", .{
                .values = &.{.{
                    .name = "seconds",
                    .value = try std.fmt.allocPrint(session.arena, "{d:.1}", .{
                        @as(f64, @floatFromInt(wait.longest_ms)) / 1000,
                    }),
                }},
            }),
        .last = try admin.ago_of(session, wait.last_at),
        .kept = wait.kept,
    };
}

/// A case kept as it is, or counting again (`kept=0`).
pub fn keep(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, tab) orelse return;
    const session = &post.session;
    const form = &post.form;
    const kept = !std.mem.eql(u8, form.text("kept") orelse "1", "0");

    _ = registry.SDK.dispatch(&session.ctx, waits.KeepWait, .{
        .app = form.text("app") orelse "",
        .page = form.text("page") orelse "",
        .plugin = form.text("plugin") orelse "",
        .operation = form.text("operation") orelse "",
        .kept = kept,
    }) catch |err| return admin.fail(session, err, tab);

    try response.redirect(.see_other, if (kept) tab ++ "?done=kept" else tab ++ "?done=counting");
}
