//! A plugin's connections, as an administrator makes them: `/auth/<plugin>/<name>` sends the
//! browser to the provider with a state and a PKCE challenge kept in a cookie;
//! `/auth/<plugin>/<name>/back` checks them, hands the code to `connection.finish` (queued
//! swap) and lands on the connection's page; the plugin's page lists them with Connect and
//! Disconnect.
const std = @import("std");
const admin = @import("../admin.zig");
const registry = @import("../../server/registry.zig");
const connection_operations = @import("../../operations/connection.zig");
const round_trip = @import("../rest/round_trip.zig");
const views = admin.views;

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const Session = admin.Session;

pub const routes_count: u32 = 3;
const cookie_name = "publr_connect";
const plugins_path = "/admin/settings/plugins";

pub fn register(router: anytype) void {
    std.debug.assert(router.routes_len > 0);

    router.get("/auth/:plugin/:connection", &start);
    router.get("/auth/:plugin/:connection/back", &back);
    router.post(plugins_path ++ "/:plugin/connections/:connection/remove", &remove);
}

/// Connect: the provider's address, with the round trip's state kept in a cookie.
fn start(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const plugin = try admin.param(&session, "plugin", plugins_path) orelse return;
    const name = try admin.param(&session, "connection", plugins_path) orelse return;
    const arena = session.arena;
    const page = try page_of(arena, plugin);
    const found = try listed(&session, plugin, name) orelse {
        return admin.fail(&session, error.NotFound, page);
    };
    const begun = try round_trip.begin(arena, session.project.io, request, cookie_name, found.back);
    const out = registry.SDK.dispatch(&session.ctx, connection_operations.Start, .{
        .plugin = plugin,
        .name = name,
        .return_url = try round_trip.return_url(arena, request, found.return_path),
        .state = begun.state,
        .code_challenge = begun.challenge,
    }) catch |err| return admin.fail(&session, err, page);

    try response.set_header("Set-Cookie", begun.cookie);
    try response.set_header("Cache-Control", "no-store");
    try response.redirect(.see_other, out.url);
}

/// The provider sent the browser back: the state checked, the code kept for the swap.
fn back(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const plugin = try admin.param(&session, "plugin", plugins_path) orelse return;
    const name = try admin.param(&session, "connection", plugins_path) orelse return;
    const arena = session.arena;
    const page = try page_of(arena, plugin);
    const query = request.query();
    const state = admin.Form.query_param(arena, query, "state") orelse "";
    const code = admin.Form.query_param(arena, query, "code") orelse "";

    try response.set_header("Set-Cookie", try round_trip.cleared(arena, request, cookie_name));
    try response.set_header("Cache-Control", "no-store");

    const kept = round_trip.pending(request, arena, cookie_name) orelse {
        return admin.fail(&session, error.Invalid, page);
    };

    if (!std.mem.eql(u8, state, kept.state) or code.len == 0) {
        // Declined at the provider, or a return this browser did not start.
        return response.redirect(.see_other, kept.next);
    }

    const path = try std.fmt.allocPrint(arena, "/auth/{s}/{s}/back", .{ plugin, name });

    _ = registry.SDK.dispatch(&session.ctx, connection_operations.Finish, .{
        .plugin = plugin,
        .name = name,
        .code = code,
        .verifier = kept.verifier,
        .return_url = try round_trip.return_url(arena, request, path),
    }) catch |err| return admin.fail(&session, err, page);

    try response.redirect(.see_other, kept.next);
}

/// Disconnect: the connection's tokens forgotten.
fn remove(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, plugins_path) orelse return;
    const session = &post.session;
    const plugin = try admin.param(session, "plugin", plugins_path) orelse return;
    const name = try admin.param(session, "connection", plugins_path) orelse return;
    const page = try page_of(session.arena, plugin);

    _ = registry.SDK.dispatch(&session.ctx, connection_operations.Remove, .{
        .plugin = plugin,
        .name = name,
    }) catch |err| return admin.fail(session, err, page);

    try session.response.redirect(.see_other, page);
}

/// The plugin's Connections page, where a connection lands after Connect or Disconnect.
fn page_of(arena: std.mem.Allocator, plugin: []const u8) Error![]const u8 {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(plugins_path[0] == '/');

    return std.fmt.allocPrint(arena, "{s}/{s}/connections", .{ plugins_path, plugin });
}

/// A connection as the round trip needs it: where it lands after, and its return path.
const Listed = struct {
    back: []const u8,
    return_path: []const u8,
};

fn listed(session: *Session, plugin: []const u8, name: []const u8) Error!?Listed {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(name.len > 0);

    const out = registry.SDK.dispatch(&session.ctx, connection_operations.List, .{
        .plugin = plugin,
    }) catch return null;

    for (out.connections) |connection| {
        if (std.mem.eql(u8, connection.name, name)) {
            return .{
                .back = if (connection.back.len > 0)
                    connection.back
                else
                    try page_of(session.arena, plugin),
                .return_path = connection.return_path,
            };
        }
    }

    return null;
}

/// A plugin's Connections as a page's `Item`: each with its state, where Connect goes and
/// Disconnect posts, the whole return address to register, and the client id's label.
pub fn rows(
    comptime Item: type,
    session: *Session,
    plugin: []const u8,
    secrets: anytype,
) Error![]Item {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(secrets.len <= 32);

    const arena = session.arena;
    const out = registry.SDK.dispatch(&session.ctx, connection_operations.List, .{
        .plugin = plugin,
    }) catch return &.{};
    const shown = try arena.alloc(Item, out.connections.len);

    for (out.connections, shown) |connection, *row| {
        row.* = .{
            .name = connection.name,
            .label = connection.label,
            .status = connection.status,
            .message = connection.message,
            .start = connection.start,
            .remove = try std.fmt.allocPrint(arena, "{s}/{s}/connections/{s}/remove", .{
                plugins_path,
                plugin,
                connection.name,
            }),
            .return_url = try round_trip.return_url(arena, session.request, connection.return_path),
            .ready = connection.ready,
            .relay_host = connection.relay_host,
            .client_id_label = if (connection.client_id.len > 0)
                label_of(secrets, connection.client_id)
            else
                "",
        };
    }

    return shown;
}

fn label_of(secrets: anytype, name: []const u8) []const u8 {
    std.debug.assert(name.len > 0);
    std.debug.assert(secrets.len <= 32);

    for (secrets) |secret| {
        if (std.mem.eql(u8, secret.name, name)) {
            return secret.label;
        }
    }

    return name;
}
