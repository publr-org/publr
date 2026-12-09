//! A plugin's scripts on the site's pages (`site_script.*`): the Page head and body list,
//! each script's page (Setup: where it loads from, its settings, Enable or Disable;
//! Added to: every page it goes on), and the posts behind them.
const std = @import("std");
const admin = @import("../../admin.zig");
const registry = @import("../../../server/registry.zig");
const site_script = @import("../../../operations/site_script.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const Session = admin.Session;

const back = "/admin/settings/plugins";

/// The routes past the one `plugins.zig` counts (`POST /:name/scripts`).
pub const routes_count: u32 = 3;

pub fn register(router: anytype) void {
    std.debug.assert(router.routes_len > 0);

    router.post(back ++ "/:name/scripts", &decide);
    router.get(back ++ "/:name/scripts/:script", &setup);
    router.get(back ++ "/:name/scripts/:script/pages", &where_it_shows);
    router.post(back ++ "/:name/scripts/:script/settings", &save_settings);
}

/// Where Enable and Disable post for `plugin`.
pub fn action_of(session: *Session, plugin: []const u8) Error![]const u8 {
    std.debug.assert(plugin.len > 0);

    return std.fmt.allocPrint(session.arena, "{s}/{s}/scripts", .{ back, plugin });
}

/// The section's rows: every script `plugin` declares; null when they could not be read,
/// the failure page answered instead.
pub fn rows(comptime Item: type, session: *Session, plugin: []const u8) Error!?[]const Item {
    std.debug.assert(plugin.len > 0);

    const listed = registry.SDK.dispatch(&session.ctx, site_script.List, .{
        .plugin = plugin,
    }) catch |err| {
        try admin.fail(session, err, back);

        return null;
    };
    const items = try session.arena.alloc(Item, listed.scripts.len);

    for (listed.scripts, items) |script, *item| {
        item.* = std.mem.zeroInit(Item, .{
            .name = script.name,
            .reason = script.reason,
            .file_bytes = @as(f64, @floatFromInt(script.file_bytes)),
            .approved = script.approved,
        });

        if (@hasField(Item, "address")) item.address = script.address;
        if (@hasField(Item, "ready")) item.ready = script.ready;
        if (@hasField(Item, "href")) item.href = try page_href(session, plugin, script.name, "");
    }

    return items;
}

/// Enable (`approve=yes`) or Disable the script the form names, then back to its page, or to
/// the list when the list asked (`from=list`).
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

    if (std.mem.eql(u8, post.form.get("from") orelse "", "list")) {
        const list = try std.fmt.allocPrint(session.arena, "{s}/{s}/scripts", .{ back, name });

        return session.response.redirect(.see_other, list);
    }

    try session.response.redirect(.see_other, try page_href(session, name, script, ""));
}

/// A script's own page, and a tab of it (`/pages`).
fn page_href(
    session: *Session,
    plugin: []const u8,
    script: []const u8,
    rest: []const u8,
) Error![]const u8 {
    std.debug.assert(plugin.len > 0);

    if (!valid_name(script)) {
        return std.fmt.allocPrint(session.arena, "{s}/{s}/scripts", .{ back, plugin });
    }

    return std.fmt.allocPrint(session.arena, "{s}/{s}/scripts/{s}{s}", .{
        back,
        plugin,
        script,
        rest,
    });
}

fn valid_name(name: []const u8) bool {
    std.debug.assert(name.len <= 4096);

    if (name.len == 0 or name.len > 32) {
        return false;
    }

    for (name) |char| {
        if (!std.ascii.isLower(char) and !std.ascii.isDigit(char) and char != '_') {
            return false;
        }
    }

    return true;
}

fn setup(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);

    var session = try admin.require(request, response, ctx) orelse return;
    const saved = admin.query_param(&session, "saved") != null;
    const notice = if (saved) try session.translated("Saved.", .{}) else "";

    try @import("script_page.zig").screen(&session, .setup, notice, "");
}

fn where_it_shows(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);

    var session = try admin.require(request, response, ctx) orelse return;

    try @import("script_page.zig").screen(&session, .pages, "", "");
}

/// Keeps the settings the form typed (`setting:<name>`, empty clears), then back.
fn save_settings(request: *Request, response: *Response, ctx: *Context) Error!void {
    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const name = try admin.param(session, "name", back) orelse return;
    const script = try admin.param(session, "script", back) orelse return;
    const listed = registry.SDK.dispatch(&session.ctx, site_script.List, .{
        .plugin = name,
    }) catch |err| return admin.fail(session, err, back);
    var values: std.ArrayList(site_script.Value) = .empty;

    std.debug.assert(request.method() == .post);

    for (listed.scripts) |one| {
        if (!std.mem.eql(u8, one.name, script)) {
            continue;
        }

        for (one.settings) |setting| {
            const field = try std.fmt.allocPrint(session.arena, "setting:{s}", .{setting.name});

            try values.append(session.arena, .{
                .name = setting.name,
                .value = std.mem.trim(u8, post.form.text(field) orelse "", " \t\r\n"),
            });
        }
    }

    _ = registry.SDK.dispatch(&session.ctx, site_script.Set, .{
        .plugin = name,
        .script = script,
        .values = values.items,
    }) catch |err| {
        const said = if (session.ctx.problems.len > 0)
            session.ctx.problems[0].message
        else
            @errorName(err);

        return @import("script_page.zig").screen(session, .setup, "", said);
    };

    try session.response.redirect(.see_other, try page_href(session, name, script, "?saved=1"));
}
