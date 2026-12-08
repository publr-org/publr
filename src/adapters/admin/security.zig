//! Settings › Security: its door, which opens the first tab the viewer may use, and its
//! Sign-in tab, who may enter this copy of the site.
const std = @import("std");
const admin = @import("../admin.zig");
const registry = @import("../../server/registry.zig");
const access_operations = @import("../../operations/access.zig");
const role_operations = @import("../../operations/role.zig");
const page_tabs = @import("page_tabs.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const views = admin.views;

pub const door = "/admin/settings/security";
pub const sign_in = door ++ "/sign-in";
pub const routes_count: u32 = 3;

pub fn register(router: anytype) void {
    std.debug.assert(router.routes_len > 0);

    const before = router.routes_len;

    router.get(door, &first_tab);
    router.get(sign_in, &sign_in_page);
    router.post(sign_in, &save);

    std.debug.assert(router.routes_len == before + routes_count);
}

/// `GET /admin/settings/security`: the first of its tabs the viewer may use.
fn first_tab(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    const session = try admin.require(request, response, ctx) orelse return;
    const found = page_tabs.first(&page_tabs.security, &session) orelse "/admin/settings";

    try response.redirect(.see_other, found);
}

/// `GET /admin/settings/security/sign-in`: who may enter this copy of the site.
fn sign_in_page(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const notice = if (admin.query_param(&session, "saved") != null)
        try session.translated("Saved.", .{})
    else
        "";

    try screen(&session, notice);
}

/// `POST /admin/settings/security/sign-in`: `site_access`, and the `site_roles` let in.
fn save(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, sign_in) orelse return;
    const session = &post.session;
    const mode = post.form.text("site_access") orelse "";
    const roles = @import("type_fields/settings.zig").values_of;

    _ = registry.SDK.dispatch(&session.ctx, access_operations.SetSite, .{
        .mode = mode,
        .roles = try roles(session.arena, &post.form, "site_roles"),
    }) catch |err| return admin.fail(session, err, sign_in);

    try response.redirect(.see_other, sign_in ++ "?saved=1");
}

const RoleItem = views.SecuritySignIn.Site_rolesItem;

fn screen(session: *admin.Session, notice: []const u8) Error!void {
    std.debug.assert(session.signed_in());
    std.debug.assert(notice.len < 1024);

    const site = registry.SDK.dispatch(&session.ctx, access_operations.Site, .{}) catch |err| {
        return admin.fail(session, err, "/admin/settings");
    };
    const found = registry.SDK.dispatch(&session.ctx, role_operations.List, .{}) catch |err| {
        return admin.fail(session, err, "/admin/settings");
    };
    const items = try session.arena.alloc(RoleItem, found.roles.len);

    for (found.roles, items) |role, *item| {
        var checked = false;

        for (site.roles) |name| {
            checked = checked or std.mem.eql(u8, name, role.name);
        }

        item.* = .{
            .value = role.name,
            .label = try session.declared_by(role.owner, role.label),
            .checked = checked,
        };
    }

    try admin.screen(session, .ok, views.SecuritySignIn, .{
        .tabs = try page_tabs.of(
            views.SecuritySignIn.TabsItem,
            &page_tabs.security,
            session,
            sign_in,
        ),
        .site_access = site.mode,
        .site_roles = items,
        .notice = notice,
    }, .{});
}
