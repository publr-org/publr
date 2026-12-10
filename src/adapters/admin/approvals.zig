//! Approvals: what an agent asked plugins to be granted that only its person may grant. The
//! person approves all of it or none, as themselves (`operations/approval.zig`), sees every
//! one an agent asked for in Settings, and takes back what one granted.
const std = @import("std");
const page_tabs = @import("page_tabs.zig");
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
pub const routes_count: u32 = 5;
const page_size: u32 = 50;

pub fn register(router: anytype) void {
    std.debug.assert(router.routes_len > 0);

    router.get(back, &list);
    router.get(back ++ "/:id", &review);
    router.post(back ++ "/:id/approve", &approve);
    router.post(back ++ "/:id/refuse", &refuse);
    router.post(back ++ "/:id/take-back", &take_back);
}

/// `GET /admin/approvals`: every approval an agent asked of the signed-in person, newest
/// first, a page at a time.
pub fn list(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const page = admin.pager.page_of(&session, page_size);
    const offset = page.offset();
    const listed = registry.SDK.dispatch(&session.ctx, approval.List, .{
        .all = true,
        .offset = offset,
        .limit = page.size,
    }) catch |err| {
        return admin.fail(&session, err, "/admin");
    };
    const arena = session.arena;
    const rows = try arena.alloc(views.Approvals.ApprovalsItem, listed.approvals.len);

    for (listed.approvals, rows) |summary, *row| {
        const decided = summary.decided_at > 0;

        row.* = .{
            .href = try std.fmt.allocPrint(arena, "{s}/{s}", .{ back, summary.id }),
            .agent = try asker_of(&session, summary),
            .asks = try session.translated_count(
                "{count} permission",
                "{count} permissions",
                summary.items,
            ),
            .state = summary.state,
            .decided_by = if (decided) try decider_of(&session, summary.decided_by) else "",
            .decided_at = if (decided) try when_of(&session, summary.decided_at) else "",
            .created = try when_of(&session, summary.created_at),
        };
    }

    const pages = try admin.pager.bar(
        views.Approvals.SizesItem,
        views.Approvals.Page_optionsItem,
        &session,
        back,
        page,
        @intCast(rows.len),
        listed.total,
    );

    try admin.screen(&session, .ok, views.Approvals, .{
        .tabs = try page_tabs.of(views.Approvals.TabsItem, &page_tabs.build, &session, back),
        .approvals = rows,
        .range = pages.range,
        .page = pages.page,
        .pages = pages.pages,
        .page_href = pages.page_href,
        .page_options = pages.page_options,
        .sizes = pages.sizes,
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

    const decided = try decided_of(&session, got.approval);

    try admin.screen(&session, .ok, views.Approval, .{
        .heading = try session.translated(
            "{agent} asks you to approve these plugin permissions.",
            .{
                .values = try placeholders(&session, &.{.{
                    .name = "agent",
                    .value = try asker_of(&session, got.approval),
                }}),
            },
        ),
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

/// The agent that asked: its device's name, or "Your agent" when it has none.
fn asker_of(session: *admin.Session, summary: approval.Summary) Error![]const u8 {
    std.debug.assert(session.signed_in());

    if (summary.device.len > 0) {
        return summary.device;
    }

    return session.translated("Your agent", .{});
}

/// Who decided, for the list's column: "You" for the signed-in person, else their name.
fn decider_of(session: *admin.Session, user_id: []const u8) Error![]const u8 {
    std.debug.assert(session.signed_in());

    if (session.ctx.caller.user_id()) |own| {
        if (user_id.len > 0 and std.mem.eql(u8, own, user_id)) {
            return session.translated("You", .{});
        }
    }

    return person_of(session, user_id);
}

/// A stored moment in the viewer's time; blank when it is out of range. Running out of
/// memory is returned.
fn when_of(session: *admin.Session, ms: i64) Error![]const u8 {
    std.debug.assert(session.signed_in());

    // Dropped error: a stored time out of range shows blank, and the row still lists.
    return time.datetime_text(session.arena, session.local_ms(ms)) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => "",
    };
}

/// A message's placeholders, kept in the request's arena.
fn placeholders(
    session: *admin.Session,
    values: []const admin.Placeholder,
) Error![]const admin.Placeholder {
    std.debug.assert(values.len > 0);

    return session.arena.dupe(admin.Placeholder, values);
}

/// "Approved by Ada, 2026-12-06 14:02" once someone decided; empty while it waits.
fn decided_of(session: *admin.Session, summary: approval.Summary) Error![]const u8 {
    std.debug.assert(session.signed_in());
    std.debug.assert(summary.state.len > 0);

    if (summary.decided_at == 0) {
        return "";
    }

    const values = try placeholders(session, &.{ .{
        .name = "person",
        .value = try person_of(session, summary.decided_by),
    }, .{
        .name = "when",
        .value = try when_of(session, summary.decided_at),
    } });

    if (std.mem.eql(u8, summary.state, "approved")) {
        return session.translated("Approved by {person}, {when}", .{
            .values = values,
        });
    }

    if (std.mem.eql(u8, summary.state, "taken_back")) {
        return session.translated("Taken back by {person}, {when}", .{
            .values = values,
        });
    }

    return session.translated("Refused by {person}, {when}", .{
        .values = values,
    });
}

/// A person's name as the admin shows it: "you" for the signed-in one.
pub fn person_of(session: *admin.Session, user_id: []const u8) Error![]const u8 {
    std.debug.assert(session.signed_in());

    if (user_id.len == 0) {
        return session.translated("someone", .{});
    }

    if (session.ctx.caller.user_id()) |own| {
        if (std.mem.eql(u8, own, user_id)) {
            return session.translated("you", .{});
        }
    }

    const store = @import("../../store.zig");
    const found = store.users.find_by_id(session.ctx.db, session.arena, user_id) catch null;
    const account = found orelse return session.translated("someone", .{});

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
