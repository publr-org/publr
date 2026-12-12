//! A plugin's overview: whether it runs and what it says about itself, then a summary of each
//! part of it, read only, each with Manage to the page where it changes: its permissions by
//! risk, its secrets, its connections, what it adds to its pages' head and body, its data.
const std = @import("std");
const admin = @import("../../admin.zig");
const registry = @import("../../../server/registry.zig");
const plugin_operations = @import("../../../operations/plugin.zig");
const plugins = @import("../plugins.zig");
const head = @import("head.zig");
const rows = @import("rows.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const Session = admin.Session;
const Page = admin.views.Plugin;

pub fn show(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const name = try admin.param(&session, "name", head.back) orelse return;
    const detail = try head.detail_of(&session, name) orelse return;
    const arena = session.arena;
    const scripts = try @import("scripts.zig").rows(Page.ScriptsItem, &session, detail.name) orelse
        return;
    // Secrets set beside their feature (a webhook's key) are not listed apart.
    const own = try head.own_secrets(&session, detail);
    const missing_own = try rows.missing(&session, own);

    try admin.screen(&session, .ok, Page, .{
        .head = try head.of(Page.Head, &session, detail, .overview),
        .kept = try head.kept_of([]Page.KeptItem, &session, detail.name),
        .about = try about_of(&session, detail.name),
        .update = if (detail.update) |next| next.version else "",
        .problem = detail.problem,
        .blocked = try plugins.lines_of(Page.BlockedItem, arena, detail.blocked),
        .off = try plugins.off_of(Page.OffItem, arena, detail.off),
        .warnings = try plugins.lines_of(
            Page.WarningsItem,
            arena,
            detail.warnings[0..@min(detail.warnings.len, 64)],
        ),
        .missing = try rows.missing(&session, detail.secrets),
        .missing_href = try head.href(
            &session,
            name,
            if (missing_own.len > 0) "/secrets" else "/webhooks",
        ),
        .permissions = try groups_of(arena, detail.requests),
        .permissions_href = try head.href(&session, name, "/permissions"),
        .secrets = try rows.secrets([]Page.SecretsItem, &session, own),
        .secrets_href = try head.href(&session, name, "/secrets"),
        .connections = try connections_of(&session, detail),
        .connections_href = try head.href(&session, name, "/connections"),
        .scripts = scripts,
        .scripts_href = try head.href(&session, name, "/scripts"),
        .pieces = try pieces_of(&session, name),
        .data_href = try head.href(&session, name, "/data"),
        .answers = try @import("../plugin_answers.zig").of(&session, detail.name),
    }, .{});
}

/// Its requests grouped by risk, the riskiest first; a tier it asks nothing of is left out.
fn groups_of(
    arena: std.mem.Allocator,
    requests: []const plugin_operations.Request,
) Error![]Page.PermissionsItem {
    std.debug.assert(requests.len <= 256);

    const Item = @typeInfo(@FieldType(Page.PermissionsItem, "items")).pointer.child;
    var groups: std.ArrayList(Page.PermissionsItem) = .empty;

    for (rows.tiers) |tier| {
        var items: std.ArrayList(Item) = .empty;

        for (requests) |request| {
            if (request.tier != tier) {
                continue;
            }

            try items.append(arena, .{
                .sentence = request.sentence,
                .key = request.key,
                .state = @tagName(request.state),
            });
        }

        if (items.items.len > 0) {
            try groups.append(arena, .{
                .tier = @tagName(tier),
                .items = items.items,
            });
        }
    }

    return groups.items;
}

fn connections_of(
    session: *Session,
    detail: plugin_operations.Detail,
) Error![]Page.ConnectionsItem {
    std.debug.assert(detail.name.len > 0);

    const Full = admin.views.PluginManageConnections.ConnectionsItem;
    const full = try @import("../connect.zig").rows(Full, session, detail.name, detail.secrets);
    const shown = try session.arena.alloc(Page.ConnectionsItem, full.len);

    for (full, shown) |one, *row| {
        row.* = .{
            .label = one.label,
            .status = one.status,
        };
    }

    return shown;
}

/// Each piece of its data in a line; a piece that cannot be read leaves the list empty.
fn pieces_of(session: *Session, name: []const u8) Error![]Page.PiecesItem {
    std.debug.assert(name.len > 0);

    const read = registry.SDK.dispatch(&session.ctx, plugin_operations.Data, .{
        .name = name,
    }) catch return &.{};
    const shown = try session.arena.alloc(Page.PiecesItem, read.pieces.len);

    for (read.pieces, shown) |piece, *row| {
        row.* = .{
            .label = piece.label,
            .detail = try head.detail_of_piece(session, piece),
            .trash = piece.trash.len > 0,
        };
    }

    return shown;
}

/// What a plugin says about itself, through the admin's sanitizer; null when it says nothing
/// or it does not read cleanly.
fn about_of(session: *const Session, name: []const u8) Error!?admin.render.Node {
    std.debug.assert(name.len > 0);

    inline for (registry.native_plugins.all) |Plugin| {
        if (std.mem.eql(u8, Plugin.manifest.name, name)) {
            return cleaned_of(session, Plugin.settings_text);
        }
    }

    const sandboxed = session.ctx.sandboxed_plugins orelse return null;

    for (sandboxed.manifests()) |manifest| {
        if (std.mem.eql(u8, manifest.name, name)) {
            return cleaned_of(session, manifest.about);
        }
    }

    return null;
}

fn cleaned_of(session: *const Session, about: []const u8) Error!?admin.render.Node {
    std.debug.assert(about.len <= 64 << 10);
    std.debug.assert(session.signed_in());

    if (about.len == 0) {
        return null;
    }

    const sanitize = @import("../../../lib/sanitize.zig");
    const cleaned = sanitize.sanitize(session.arena, about, .admin) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };

    return admin.render.raw(cleaned);
}
