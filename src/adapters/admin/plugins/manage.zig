//! A plugin's Manage pages, each one part of it under the head every page of the plugin
//! shares: its permissions (switches, flags, domains), its secrets, its connections, what it
//! adds to its pages' head and body, and its data by piece.
const std = @import("std");
const admin = @import("../../admin.zig");
const registry = @import("../../../server/registry.zig");
const plugin_operations = @import("../../../operations/plugin.zig");
const plugins = @import("../plugins.zig");
const head = @import("head.zig");
const rows = @import("rows.zig");
const browse = @import("browse.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const Session = admin.Session;
const views = admin.views;

const back = head.back;

pub const routes_count: u32 = 6 + browse.routes_count;

pub fn register(router: anytype) void {
    std.debug.assert(router.routes_len > 0);

    router.get(back ++ "/:name/permissions", &permissions);
    router.get(back ++ "/:name/secrets", &secrets);
    router.post(back ++ "/:name/secrets", &save_secrets);
    router.get(back ++ "/:name/connections", &connections);
    router.get(back ++ "/:name/scripts", &scripts);
    router.get(back ++ "/:name/data", &data);
    browse.register(router);
}

/// The plugin a Manage page is about, read; null when the failure page answered instead.
fn opened(session: *Session) Error!?plugin_operations.Detail {
    std.debug.assert(session.signed_in());

    const name = try admin.param(session, "name", back) orelse return null;

    return head.detail_of(session, name);
}

fn permissions(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);

    var session = try admin.require(request, response, ctx) orelse return;
    const detail = try opened(&session) orelse return;
    const Page = views.PluginManagePermissions;
    const mode: rows.Mode = if (detail.mode == .native) .read_only else .switches;
    const listed = try rows.requests(Page.RequestsItem, &session, detail.requests, mode);

    try admin.screen(&session, .ok, Page, .{
        .head = try head.of(Page.Head, &session, detail, .none),
        .kept = try head.kept_of([]Page.KeptItem, &session, detail.name),
        .action = try head.href(&session, detail.name, "/grants"),
        .requests = try with_approvals(Page.RequestsItem, &session, detail.name, listed),
    }, .{});
}

fn secrets(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);

    var session = try admin.require(request, response, ctx) orelse return;
    const detail = try opened(&session) orelse return;
    const Page = views.PluginManageSecrets;

    try admin.screen(&session, .ok, Page, .{
        .head = try head.of(Page.Head, &session, detail, .none),
        .kept = try head.kept_of([]Page.KeptItem, &session, detail.name),
        .action = try head.href(&session, detail.name, "/secrets"),
        .secrets = try rows.secrets(
            []Page.SecretsItem,
            &session,
            try head.own_secrets(&session, detail),
        ),
    }, .{});
}

/// Keeps what the fields typed (an empty one leaves its secret as it is), then back.
fn save_secrets(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);

    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const name = try admin.param(session, "name", back) orelse return;
    const detail = try head.detail_of(session, name) orelse return;

    if (!try plugins.set_secrets(session, &post.form, detail.secrets)) {
        return;
    }

    // A webhook's key is set on the webhook's page, and lands back there.
    const next = post.form.text("next") orelse "";

    if (std.mem.startsWith(u8, next, "webhook:")) {
        const hook = next["webhook:".len..];

        if (@import("webhooks.zig").valid_name(hook)) {
            const rest = try std.fmt.allocPrint(session.arena, "/webhooks/{s}?saved=1", .{hook});

            return plugins.redirect_under(session, name, rest);
        }
    }

    try plugins.redirect_under(session, name, "/secrets");
}

fn connections(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);

    var session = try admin.require(request, response, ctx) orelse return;
    const detail = try opened(&session) orelse return;
    const Page = views.PluginManageConnections;
    const connect = @import("../connect.zig");

    try admin.screen(&session, .ok, Page, .{
        .head = try head.of(Page.Head, &session, detail, .none),
        .kept = try head.kept_of([]Page.KeptItem, &session, detail.name),
        .connections = try connect.rows(
            Page.ConnectionsItem,
            &session,
            detail.name,
            detail.secrets,
        ),
    }, .{});
}

fn scripts(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);

    var session = try admin.require(request, response, ctx) orelse return;
    const detail = try opened(&session) orelse return;
    const Page = views.PluginManageScripts;
    const scripts_rows = @import("scripts.zig");
    const listed = try scripts_rows.rows(Page.ScriptsItem, &session, detail.name) orelse return;

    try admin.screen(&session, .ok, Page, .{
        .head = try head.of(Page.Head, &session, detail, .none),
        .kept = try head.kept_of([]Page.KeptItem, &session, detail.name),
        .scripts = listed,
        .decide_action = try scripts_rows.action_of(&session, detail.name),
    }, .{});
}

fn data(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);

    var session = try admin.require(request, response, ctx) orelse return;
    const detail = try opened(&session) orelse return;
    const Page = views.PluginManageData;
    const read = registry.SDK.dispatch(&session.ctx, plugin_operations.Data, .{
        .name = detail.name,
    }) catch |err| return admin.fail(&session, err, back);
    const pieces = try session.arena.alloc(Page.PiecesItem, read.pieces.len);

    for (read.pieces, pieces) |piece, *row| {
        row.* = .{
            .key = piece.key,
            .label = piece.label,
            .detail = try head.detail_of_piece(&session, piece),
            .trash = piece.trash.len > 0,
            .browse_href = try browse.href_of(&session, detail.name, piece),
        };
    }

    try admin.screen(&session, .ok, Page, .{
        .head = try head.of(Page.Head, &session, detail, .none),
        .kept = try head.kept_of([]Page.KeptItem, &session, detail.name),
        .restore_action = try head.href(&session, detail.name, "/restore-data"),
        .pieces = pieces,
    }, .{});
}

/// Each granted request an agent's approval granted says so under its key: "Approved for
/// <device>'s session by <person>".
pub fn with_approvals(
    comptime Row: type,
    session: *Session,
    plugin: []const u8,
    given: []const Row,
) Error![]const Row {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(given.len <= 256);

    const arena = session.arena;
    const shown = try arena.dupe(Row, given);
    const store = @import("../../../store.zig");

    for (shown) |*row| {
        if (!std.mem.eql(u8, row.state, "granted")) {
            continue;
        }

        const found = store.approvals.granted_by(session.ctx.db, arena, plugin, row.key) catch null;
        const granted = found orelse continue;
        const asker = if (granted.device_name.len > 0)
            granted.device_name
        else
            try session.translated("an agent", .{});
        const who = try @import("../approvals.zig").person_of(session, granted.decided_by);
        const said = try session.translated("Approved for {agent}'s session by {person}", .{
            .values = try arena.dupe(admin.Placeholder, &.{ .{
                .name = "agent",
                .value = asker,
            }, .{
                .name = "person",
                .value = who,
            } }),
        });

        row.note = if (row.note.len == 0)
            said
        else
            try std.fmt.allocPrint(arena, "{s} · {s}", .{ row.note, said });
    }

    return shown;
}
