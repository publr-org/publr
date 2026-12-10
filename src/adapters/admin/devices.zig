//! Devices in the admin: Settings › Security › Devices, with Revoke and how to connect a
//! tool, and the page a device's link opens, where its person approves or denies it.
const std = @import("std");
const admin = @import("../admin.zig");
const registry = @import("../../server/registry.zig");
const device_operations = @import("../../operations/device.zig");
const people = @import("../../operations/device/people.zig");
const page_tabs = @import("page_tabs.zig");
const role = @import("../../model/role.zig");
const build = @import("build.zig");
const agent_session = @import("../../operations/agent_session.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const views = admin.views;

pub const back = "/admin/settings/devices";
/// Where Devices sits in Settings: a tab of Security.
const security_path = "/admin/settings/security";
const page_size: u32 = 50;

pub fn list(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const everyone = session.ctx.caller.holds(role.admin);
    const page = admin.pager.page_of(&session, page_size);
    const offset = page.offset();
    const asked: people.List.In = .{
        .all = everyone,
        .offset = offset,
        .limit = page.size,
    };
    const listed = registry.SDK.dispatch(&session.ctx, people.List, asked) catch |err| {
        return admin.fail(&session, err, "/admin/settings");
    };
    const windows = registry.SDK.dispatch(&session.ctx, agent_session.Sessions, .{
        .limit = page_size,
    }) catch |err| {
        return admin.fail(&session, err, "/admin/settings");
    };
    const arena = session.arena;
    const rows = try arena.alloc(views.Devices.DevicesItem, listed.devices.len);

    for (listed.devices, rows) |device, *row| {
        row.* = .{
            .name = device.name,
            .scope = device.scope,
            .email = device.email,
            .approved = admin.time_text(arena, session.local_ms(device.created_at)),
            .used = admin.time_text(arena, session.local_ms(device.last_used_at)),
            .id = device.id,
            .access_action = try std.fmt.allocPrint(arena, "{s}/{s}/access", .{ back, device.id }),
            .revoke_action = try std.fmt.allocPrint(arena, "{s}/{s}/revoke", .{ back, device.id }),
            .windows = try windows_of(&session, device.id, windows.sessions),
        };
    }

    const mcp = try build.mcp_of(&session);
    const pages = try admin.pager.bar(
        views.Devices.SizesItem,
        views.Devices.Page_optionsItem,
        &session,
        back,
        page,
        @intCast(rows.len),
        listed.total,
    );

    try admin.screen(&session, .ok, views.Devices, .{
        .tabs = try page_tabs.of(views.Devices.TabsItem, &page_tabs.security, &session, back),
        .notice = try notice_of(&session),
        .mcp_address = mcp.address,
        .mcp_name = mcp.name,
        .mcp_site = mcp.site,
        .cursor_link = mcp.cursor_link,
        .reachable = build.reachable(&session),
        .proxied = build.proxied(&session),
        .copies = registry.copies_list != null,
        .everyone = everyone,
        .devices = rows,
        .range = pages.range,
        .page = pages.page,
        .pages = pages.pages,
        .page_href = pages.page_href,
        .page_options = pages.page_options,
        .sizes = pages.sizes,
    }, .{
        .settings_path = security_path,
    });
}

const Window = @typeInfo(@FieldType(views.Devices.DevicesItem, "windows")).pointer.child;

/// The device's windows among the viewer's agent sessions, newest first, each told apart by
/// when it started and what it asked.
fn windows_of(
    session: *admin.Session,
    device_id: []const u8,
    sessions: []const agent_session.Session,
) Error![]const Window {
    std.debug.assert(device_id.len > 0);
    std.debug.assert(sessions.len <= page_size);

    const arena = session.arena;
    var found: std.ArrayList(Window) = .empty;

    for (sessions) |each| {
        if (!std.mem.eql(u8, each.device_id, device_id)) {
            continue;
        }

        const asked = if (each.asked.len == 0) "" else try std.fmt.allocPrint(
            arena,
            "Asked about {s} · last {s}",
            .{ each.asked, admin.time_text(arena, session.local_ms(each.last_asked_at)) },
        );

        found.append(arena, .{
            .session = each.id,
            .started = try std.fmt.allocPrint(arena, "Started {s}", .{
                admin.time_text(arena, session.local_ms(each.started_at)),
            }),
            .asked = asked,
            .mode = each.mode,
        }) catch return error.OutOfMemory;
    }

    return found.items;
}

/// What the last decision on this page left to say, from `?said=`: the device approved
/// shows in the list once it collects its token, a few seconds later.
fn notice_of(session: *admin.Session) Error![]const u8 {
    std.debug.assert(session.signed_in());
    std.debug.assert(back.len > 0);

    const said = admin.query_param(session, "said") orelse return "";

    if (std.mem.eql(u8, said, "approved")) {
        return session.translated(
            "Device approved. Go back to it; it shows here once it connects.",
            .{},
        );
    }

    if (std.mem.eql(u8, said, "denied")) {
        return session.translated("Device turned away. It cannot act for you.", .{});
    }

    return "";
}

pub fn revoke(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const id = try admin.param(session, "id", back) orelse return;

    _ = registry.SDK.dispatch(&session.ctx, people.Revoke, .{
        .id = id,
    }) catch |err| {
        return admin.fail(session, err, back);
    };

    try response.redirect(.see_other, back);
}

/// Edit access: what the person chose, for the device's next call.
pub fn update(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const id = try admin.param(session, "id", back) orelse return;

    _ = registry.SDK.dispatch(&session.ctx, people.Update, .{
        .id = id,
        .scope = chosen_scope(&post.form),
    }) catch |err| {
        return admin.fail(session, err, back);
    };

    try response.redirect(.see_other, back);
}

/// The access form's choices as a scope: each counts only under the one before it, however
/// the boxes were left.
fn chosen_scope(form: anytype) []const u8 {
    const access = form.text("access") orelse "";

    std.debug.assert(access.len <= 1 << 20);

    const writes = std.mem.eql(u8, access, "write");
    const production = form.text("production") != null;
    const publishes = form.text("publish") != null;

    if (!writes) {
        return "read";
    }

    if (registry.copies_list != null and !production) {
        return "write";
    }

    if (publishes) {
        return "publish";
    }

    return if (registry.copies_list != null) "production" else "write";
}

/// Read and write to begin with, or what it asked for when that is less.
fn first_choice(asked: []const u8) []const u8 {
    std.debug.assert(asked.len > 0);

    return if (std.mem.eql(u8, asked, "read")) "read" else "write";
}

/// `/admin/settings/devices/approve?code=WXYZ-BCDF`: what the device asks for. Signed out,
/// the login brings the person back here.
pub fn approve_page(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const code = admin.query_param(&session, "code") orelse "";
    const waiting = registry.SDK.dispatch(&session.ctx, people.Request, .{
        .code = code,
    });
    const asked = waiting catch |err| switch (err) {
        error.NotFound => return gone(&session),
        else => return admin.fail(&session, err, back),
    };

    try admin.screen(&session, .ok, views.DeviceApprove, .{
        .name = asked.name,
        .code = code,
        .email = session.identity.email,
        .asked = asked.scope,
        .chosen = first_choice(asked.scope),
        .copies = registry.copies_list != null,
        .returns_to = asked.returns_to,
    }, .{
        .settings_path = security_path,
    });
}

/// The person's decision: Approve with the access they chose, or Deny.
pub fn decide(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const code = post.form.text("code") orelse "";
    const approving = std.mem.eql(u8, post.form.text("decision") orelse "", "approve");

    // Still waiting: approved, denied or lapsed already is said plainly.
    _ = registry.SDK.dispatch(&session.ctx, people.Request, .{
        .code = code,
    }) catch {
        return gone(session);
    };

    if (approving) {
        const scope = chosen_scope(&post.form);

        const approved = registry.SDK.dispatch(&session.ctx, people.Approve, .{
            .code = code,
            .scope = scope,
        }) catch |err| return admin.fail(session, err, back);

        if (approved.sent_back.len > 0) {
            return session.response.redirect(.see_other, approved.sent_back);
        }

        return session.response.redirect(.see_other, back ++ "?said=approved");
    }

    const denied = registry.SDK.dispatch(&session.ctx, people.Deny, .{
        .code = code,
    }) catch |err| {
        return admin.fail(session, err, back);
    };

    if (denied.sent_back.len > 0) {
        return session.response.redirect(.see_other, denied.sent_back);
    }

    try session.response.redirect(.see_other, back ++ "?said=denied");
}

const Problem = struct {
    path: []const u8,
    message: []const u8,
};

fn gone(session: *const admin.Session) Error!void {
    std.debug.assert(session.signed_in());
    std.debug.assert(device_operations.approve_path.len > 0);

    const passed = try session.translated(
        "It was approved or denied already, or ten minutes passed.",
        .{},
    );
    const again = try session.translated("Ask the device to sign in again for a new link.", .{});
    const text = try std.fmt.allocPrint(session.arena, "{s} {s}", .{ passed, again });
    const heading = try session.translated("This request is not waiting", .{});

    try admin.message(session, heading, text, &[_]Problem{}, back, .{});
}
