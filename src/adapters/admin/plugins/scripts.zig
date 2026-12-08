//! A plugin's page, Adds to every page: the scripts it may put on the site's pages, each
//! approved or not, and the Remove and Add to pages behind each (`site_script.*`).
const std = @import("std");
const admin = @import("../../admin.zig");
const registry = @import("../../../server/registry.zig");
const site_script = @import("../../../operations/site_script.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const Session = admin.Session;
const Item = admin.views.Plugin.ScriptsItem;

const back = "/admin/settings/plugins";

pub fn register(router: anytype) void {
    std.debug.assert(router.routes_len > 0);

    router.post(back ++ "/:name/scripts", &decide);
}

/// Where Remove and Add to pages post for `plugin`.
pub fn action_of(session: *Session, plugin: []const u8) Error![]const u8 {
    std.debug.assert(plugin.len > 0);

    return std.fmt.allocPrint(session.arena, "{s}/{s}/scripts", .{ back, plugin });
}

/// The section's rows: every script `plugin` declares; null when they could not be read,
/// the failure page answered instead.
pub fn rows(session: *Session, plugin: []const u8) Error!?[]const Item {
    std.debug.assert(plugin.len > 0);

    const listed = registry.SDK.dispatch(&session.ctx, site_script.List, .{
        .plugin = plugin,
    }) catch |err| {
        try admin.fail(session, err, back);

        return null;
    };
    const items = try session.arena.alloc(Item, listed.scripts.len);

    for (listed.scripts, items) |script, *item| {
        item.* = .{
            .name = script.name,
            .reason = script.reason,
            .src = script.src,
            .file_bytes = @floatFromInt(script.file_bytes),
            .approved = script.approved,
        };
    }

    return items;
}

/// Add to pages (`approve=yes`) or Remove the script the form names, then back to the plugin.
pub fn decide(request: *Request, response: *Response, ctx: *Context) Error!void {
    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const name = try admin.param(session, "name", back) orelse return;
    const script = post.form.get("script") orelse "";
    const approving = std.mem.eql(u8, post.form.get("approve") orelse "", "yes");

    std.debug.assert(request.method() == .post);

    if (approving) {
        _ = registry.SDK.dispatch(&session.ctx, site_script.Approve, .{
            .plugin = name,
            .script = script,
        }) catch |err| return admin.fail(session, err, back);
    } else {
        _ = registry.SDK.dispatch(&session.ctx, site_script.Revoke, .{
            .plugin = name,
            .script = script,
        }) catch |err| return admin.fail(session, err, back);
    }

    const location = try std.fmt.allocPrint(session.arena, "{s}/{s}", .{ back, name });

    try session.response.redirect(.see_other, location);
}
