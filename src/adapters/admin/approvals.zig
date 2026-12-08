//! Approvals: what an agent asked plugins to be granted that only its person may grant. The
//! person approves all of it or none, as themselves (`operations/approval.zig`), sees every
//! one an agent asked for in Settings, and takes back what one granted.
const std = @import("std");
const page_tabs = @import("page_tabs.zig");
const admin = @import("../admin.zig");
const registry = @import("../../server/registry.zig");
const approval = @import("../../operations/approval.zig");
const agent_session = @import("../../operations/agent_session.zig");
const time = @import("../../lib/time.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const views = admin.views;

pub const back = "/admin/approvals";
pub const routes_count: u32 = 6;
const page_size: u32 = 50;

pub fn register(router: anytype) void {
    std.debug.assert(router.routes_len > 0);

    router.get(back, &list);
    router.get(back ++ "/:id", &review);
    router.post(back ++ "/:id/approve", &approve);
    router.post(back ++ "/:id/refuse", &refuse);
    router.post(back ++ "/:id/take-back", &take_back);
    router.post(back ++ "/sessions/:id/mode", &set_mode);
}

/// `GET /admin/approvals`: every approval an agent asked of the signed-in person, newest
/// first, a page at a time.
pub fn list(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const offset = admin.pager.offset_of(&session);
    const listed = registry.SDK.dispatch(&session.ctx, approval.List, .{
        .all = true,
        .offset = offset,
        .limit = page_size,
    }) catch |err| {
        return admin.fail(&session, err, "/admin");
    };
    const arena = session.arena;
    const rows = try arena.alloc(views.Approvals.ApprovalsItem, listed.approvals.len);

    for (listed.approvals, rows) |summary, *row| {
        const asker = if (summary.device.len > 0) summary.device else "Your agent";

        row.* = .{
            .href = try std.fmt.allocPrint(arena, "{s}/{s}", .{ back, summary.id }),
            .label = try std.fmt.allocPrint(arena, "{s} asked {d} permission{s}", .{
                asker,
                summary.items,
                if (summary.items == 1) "" else "s",
            }),
            .state = summary.state,
            .decided = try decided_of(&session, summary),
            .created = time.datetime_text(arena, session.local_ms(summary.created_at)) catch "",
        };
    }

    const pages = try admin.pager.links(
        arena,
        back,
        offset,
        @intCast(rows.len),
        listed.total,
        page_size,
    );

    const sessions_listed = registry.SDK.dispatch(&session.ctx, agent_session.Sessions, .{
        .limit = page_size,
    }) catch |err| {
        return admin.fail(&session, err, "/admin");
    };
    const sessions = try sessions_of(&session, sessions_listed);

    try admin.screen(&session, .ok, views.Approvals, .{
        .tabs = try page_tabs.of(views.Approvals.TabsItem, &page_tabs.build, &session, back),
        .approvals = rows,
        .sessions = sessions.rows,
        .sessions_note = sessions.note,
        .range = pages.range,
        .previous_href = pages.previous_href,
        .next_href = pages.next_href,
    }, .{});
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
            .tier = item.tier,
        };
    }

    const asker = if (got.approval.device.len > 0) got.approval.device else "Your agent";
    const decided = try decided_of(&session, got.approval);

    try admin.screen(&session, .ok, views.Approval, .{
        .heading = try std.fmt.allocPrint(arena, "{s} asks you to approve these plugin " ++
            "permissions.", .{asker}),
        .choose_mode = got.choose_mode,
        .waiting = std.mem.eql(u8, got.approval.state, "waiting"),
        .decided = decided,
        .approved = std.mem.eql(u8, got.approval.state, "approved"),
        .approve_action = try std.fmt.allocPrint(arena, "{s}/{s}/approve", .{ back, id }),
        .refuse_action = try std.fmt.allocPrint(arena, "{s}/{s}/refuse", .{ back, id }),
        .take_back_action = try std.fmt.allocPrint(arena, "{s}/{s}/take-back", .{ back, id }),
        .items = items,
    }, .{});
}

/// "Approved by Ada, 2026-12-06 14:02" once someone decided; empty while it waits.
fn decided_of(session: *admin.Session, summary: approval.Summary) Error![]const u8 {
    std.debug.assert(session.signed_in());
    std.debug.assert(summary.state.len > 0);

    if (summary.decided_at == 0) {
        return "";
    }

    const verb = if (std.mem.eql(u8, summary.state, "approved"))
        "Approved"
    else if (std.mem.eql(u8, summary.state, "taken_back"))
        "Taken back"
    else
        "Refused";
    const at = time.datetime_text(session.arena, session.local_ms(summary.decided_at)) catch "";
    const who = try person_of(session, summary.decided_by);

    return std.fmt.allocPrint(session.arena, "{s} by {s}, {s}", .{ verb, who, at });
}

/// A person's name as the admin shows it: "you" for the signed-in one.
pub fn person_of(session: *admin.Session, user_id: []const u8) Error![]const u8 {
    std.debug.assert(session.signed_in());

    if (user_id.len == 0) {
        return "someone";
    }

    if (session.ctx.caller.user_id()) |own| {
        if (std.mem.eql(u8, own, user_id)) {
            return "you";
        }
    }

    const store = @import("../../store.zig");
    const found = store.users.find_by_id(session.ctx.db, session.arena, user_id) catch null;
    const account = found orelse return "someone";

    if (account.user.display_name.len > 0) {
        return account.user.display_name;
    }

    return account.user.email;
}

pub fn approve(request: *Request, response: *Response, ctx: *Context) Error!void {
    return decide(request, response, ctx, true);
}

pub fn refuse(request: *Request, response: *Response, ctx: *Context) Error!void {
    return decide(request, response, ctx, false);
}

/// `POST /admin/approvals/:id/take-back`: what it granted, revoked.
pub fn take_back(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const id = try admin.param(session, "id", back) orelse return;

    _ = registry.SDK.dispatch(&session.ctx, approval.TakeBack, .{
        .id = id,
    }) catch |err| return admin.fail(session, err, back);

    try response.redirect(.see_other, try std.fmt.allocPrint(session.arena, "{s}/{s}", .{
        back,
        id,
    }));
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
            // The session's mode, chosen beside it the first time a session asks.
            .mode = post.form.get("mode") orelse "",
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

const Sessions = struct {
    rows: []const views.Approvals.SessionsItem,
    note: []const u8,
};

/// The person's newest agent sessions, each with its mode and a form to change it.
fn sessions_of(session: *admin.Session, listed: agent_session.Sessions.Out) Error!Sessions {
    std.debug.assert(session.signed_in());
    std.debug.assert(listed.sessions.len <= page_size);

    const arena = session.arena;
    const rows = try arena.alloc(views.Approvals.SessionsItem, listed.sessions.len);

    for (listed.sessions, rows) |found, *row| {
        const chosen = if (found.chosen_at == 0) "" else try std.fmt.allocPrint(
            arena,
            "Chosen by {s}, {s}",
            .{
                try person_of(session, found.chosen_by),
                time.datetime_text(arena, session.local_ms(found.chosen_at)) catch "",
            },
        );

        row.* = .{
            .device = if (found.device.len > 0) found.device else "Your agent",
            .started = time.datetime_text(arena, session.local_ms(found.started_at)) catch "",
            .mode = found.mode,
            .chosen = chosen,
            .action = try std.fmt.allocPrint(arena, "{s}/sessions/{s}/mode", .{ back, found.id }),
        };
    }

    const note = if (listed.total > rows.len)
        try std.fmt.allocPrint(arena, "The {d} newest of {d}", .{ rows.len, listed.total })
    else
        "";

    return .{
        .rows = rows,
        .note = note,
    };
}

/// `POST /admin/approvals/sessions/:id/mode`: the session's mode, as the person chose it.
pub fn set_mode(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const id = try admin.param(session, "id", back) orelse return;
    const mode = post.form.get("mode") orelse "";

    // Saved while still Not chosen yet: nothing to change.
    if (mode.len == 0) {
        return response.redirect(.see_other, back);
    }

    _ = registry.SDK.dispatch(&session.ctx, agent_session.SetMode, .{
        .session = id,
        .mode = mode,
    }) catch |err| return admin.fail(session, err, back);

    try response.redirect(.see_other, back);
}
