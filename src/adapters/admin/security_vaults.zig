//! Settings › Security › Vaults: every end-to-end vault, the record it belongs to and who
//! holds its key (`vault.list`). What is sealed in one is never here.
const std = @import("std");
const admin = @import("../admin.zig");
const registry = @import("../../server/registry.zig");
const vault_people = @import("../../operations/vault_people.zig");
const vault_roles = @import("../../operations/vault_roles.zig");
const page_tabs = @import("page_tabs.zig");
const time = @import("../../lib/time.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const views = admin.views;

pub const back = "/admin/settings/security/vaults";
pub const routes_count: u32 = 3;
/// The sealing script, served on the admin's own address: staff make their key here, hold
/// roles' keys and open what vaults their roles hold, in this browser.
pub const script_path = "/admin/vault.js";
const page_size: u32 = 50;

pub fn register(router: anytype) void {
    std.debug.assert(router.routes_len > 0);

    router.get(back, &list);
    router.get(script_path, &script);
    // A person forgets one of their browsers' keys from their own page in Users.
    router.post(
        "/admin/settings/users/:id/vault-keys/:key/forget",
        &@import("users.zig").forget_key,
    );
}

fn script(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    // Checked again on every page, as the site's copy is: never older than the keys it reads.
    try response.set_header("Cache-Control", "no-cache");
    try response.set_body(
        .ok,
        "text/javascript; charset=utf-8",
        @import("../apps/vault.zig").script,
    );
}

fn list(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const instance = admin.query_param(&session, "instance") orelse "";
    const page = admin.pager.page_of(&session, page_size);
    const offset = page.offset();
    const listed = registry.SDK.dispatch(&session.ctx, vault_people.List, .{
        .offset = offset,
        .limit = page.size,
        .instance = instance,
    }) catch |err| {
        return admin.fail(&session, err, "/admin/settings");
    };
    const arena = session.arena;
    const rows = try arena.alloc(views.SecurityVaults.VaultsItem, listed.vaults.len);

    for (listed.vaults, rows) |held, *row| {
        const holders = try arena.alloc(
            views.SecurityVaults.HoldersItem,
            held.holders.len + held.roles.len,
        );

        // A role holding it: everyone holding the role, through the role's key.
        for (held.roles, holders[held.holders.len..]) |role_name, *item| {
            const label = vault_roles.label_of(&session.ctx, role_name) catch role_name;

            item.* = .{
                .name = label,
                .since = try session.translated("everyone with this role", .{}),
            };
        }

        for (held.holders, holders[0..held.holders.len]) |holder, *item| {
            const when = admin.time_text(arena, session.local_ms(holder.added_at));
            const own = std.mem.eql(u8, holder.added_by, holder.name);

            item.* = .{
                .name = holder.name,
                .since = if (own)
                    try session.translated("since {when}", .{
                        .values = &.{.{
                            .name = "when",
                            .value = when,
                        }},
                    })
                else
                    try session.translated("let in by {who} on {when}", .{
                        .values = &.{ .{
                            .name = "who",
                            .value = holder.added_by,
                        }, .{
                            .name = "when",
                            .value = when,
                        } },
                    }),
            };
        }

        row.* = .{
            .vault = held.vault,
            .title = if (held.record_title.len > 0) held.record_title else held.instance,
            .href = if (held.record.len > 0)
                try std.fmt.allocPrint(arena, "/admin/content/{s}", .{held.record})
            else
                "",
            .holders = holders,
        };
    }

    const pages = try admin.pager.bar(
        views.SecurityVaults.SizesItem,
        views.SecurityVaults.Page_optionsItem,
        &session,
        back,
        page,
        @intCast(rows.len),
        listed.total,
    );

    try admin.screen(&session, .ok, views.SecurityVaults, .{
        .tabs = try page_tabs.of(
            views.SecurityVaults.TabsItem,
            &page_tabs.security,
            &session,
            back,
        ),
        .vaults = rows,
        .narrowed = instance.len > 0,
        .range = pages.range,
        .page = pages.page,
        .pages = pages.pages,
        .page_href = pages.page_href,
        .page_options = pages.page_options,
        .sizes = pages.sizes,
    }, .{});
}
