//! Approvals: what an agent asked plugins to be granted that only its person may grant. The
//! person approves all of it or none, as themselves (`operations/approval.zig`).
const std = @import("std");
const admin = @import("../admin.zig");
const registry = @import("../../server/registry.zig");
const approval = @import("../../operations/approval.zig");
const time = @import("../../lib/time.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const views = admin.views;

pub const back = "/admin/approvals";
pub const routes_count: u32 = 3;

pub fn register(router: anytype) void {
    std.debug.assert(router.routes_len > 0);

    router.get(back ++ "/:id", &review);
    router.post(back ++ "/:id/approve", &approve);
    router.post(back ++ "/:id/refuse", &refuse);
}

/// `GET /admin/approvals/:id`: one approval to decide.
pub fn review(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const id = try admin.param(&session, "id", "/admin") orelse return;
    const got = registry.SDK.dispatch(&session.ctx, approval.Get, .{
        .id = id,
    }) catch |err| {
        return admin.fail(&session, err, "/admin");
    };
    const arena = session.arena;
    const items = try arena.alloc(views.Approval.ItemsItem, got.items.len);

    for (got.items, items) |item, *row| {
        row.* = .{
            .plugin = item.plugin,
            .sentence = item.sentence,
            .key = item.key,
            .state = item.state,
            .message = item.message,
        };
    }

    const asker = if (got.approval.device.len > 0) got.approval.device else "Your agent";
    const decided = try decided_of(&session, got.approval);

    try admin.screen(&session, .ok, views.Approval, .{
        .heading = try std.fmt.allocPrint(arena, "{s} asks for what only you may grant.", .{
            asker,
        }),
        .waiting = std.mem.eql(u8, got.approval.state, "waiting"),
        .decided = decided,
        .approve_action = try std.fmt.allocPrint(arena, "{s}/{s}/approve", .{ back, id }),
        .refuse_action = try std.fmt.allocPrint(arena, "{s}/{s}/refuse", .{ back, id }),
        .items = items,
    }, .{});
}

/// "Approved 2026-12-06 14:02" once someone decided; empty while it waits.
fn decided_of(session: *admin.Session, summary: approval.Summary) Error![]const u8 {
    std.debug.assert(session.signed_in());
    std.debug.assert(summary.state.len > 0);

    if (summary.decided_at == 0) {
        return "";
    }

    const verb = if (std.mem.eql(u8, summary.state, "approved")) "Approved" else "Refused";
    const at = time.datetime_text(session.arena, session.local_ms(summary.decided_at)) catch "";

    return std.fmt.allocPrint(session.arena, "{s} {s}", .{ verb, at });
}

pub fn approve(request: *Request, response: *Response, ctx: *Context) Error!void {
    return decide(request, response, ctx, true);
}

pub fn refuse(request: *Request, response: *Response, ctx: *Context) Error!void {
    return decide(request, response, ctx, false);
}

fn decide(request: *Request, response: *Response, ctx: *Context, yes: bool) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, "/admin") orelse return;
    const session = &post.session;
    const id = try admin.param(session, "id", "/admin") orelse return;

    if (yes) {
        _ = registry.SDK.dispatch(&session.ctx, approval.Approve, .{
            .id = id,
        }) catch |err| return admin.fail(session, err, "/admin");
    } else {
        _ = registry.SDK.dispatch(&session.ctx, approval.Refuse, .{
            .id = id,
        }) catch |err| return admin.fail(session, err, "/admin");
    }

    try response.redirect(.see_other, try std.fmt.allocPrint(session.arena, "{s}/{s}", .{
        back,
        id,
    }));
}
