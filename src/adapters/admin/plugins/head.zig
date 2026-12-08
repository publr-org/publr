//! The head every page of one plugin shares (PluginActions, PluginMeta, PluginTabs): its
//! name and words, whether it runs, its version, the actions on it (uninstall, roll back,
//! review an update, enable or disable) and its tabs. Filled into each page's own `head`
//! type, field by field, so the title, status and tabs stand in the same place on the
//! overview, the log and every Manage page.
const std = @import("std");
const admin = @import("../../admin.zig");
const registry = @import("../../../server/registry.zig");
const plugin_operations = @import("../../../operations/plugin.zig");

const Error = admin.Error;
const Session = admin.Session;

pub const back = "/admin/settings/plugins";

/// What a page of the plugin is: the tab lit, or none for a Manage page.
pub const Tab = enum { overview, log, webhooks, ledger, none };

/// The plugin as `plugin.get` answers it; null when it could not be read, the failure page
/// answered instead.
pub fn detail_of(session: *Session, name: []const u8) Error!?plugin_operations.Detail {
    std.debug.assert(name.len > 0);

    const in: plugin_operations.Get.In = .{
        .name = name,
    };

    return registry.SDK.dispatch(&session.ctx, plugin_operations.Get, in) catch |err| {
        try admin.fail(session, err, back);

        return null;
    };
}

/// The plugin's own address and one under it: `/admin/settings/plugins/<name><rest>`.
pub fn href(session: *const Session, name: []const u8, rest: []const u8) Error![]const u8 {
    std.debug.assert(name.len > 0);

    return std.fmt.allocPrint(session.arena, "{s}/{s}{s}", .{ back, name, rest });
}

/// The head of a page of type `Head` (each page's generated `Head`), for `detail`, with
/// `tab` lit.
pub fn of(
    comptime Head: type,
    session: *Session,
    detail: plugin_operations.Detail,
    tab: Tab,
) Error!Head {
    std.debug.assert(detail.name.len > 0);
    std.debug.assert(session.signed_in());

    const name = detail.name;
    const compiled_in = detail.mode == .native;
    const ledger = @import("../ledger.zig");
    const webhooks = @import("webhooks.zig");

    return .{
        .name = name,
        .summary = detail.summary,
        .version = detail.version,
        .built_in = compiled_in,
        .enabled = detail.enabled,
        .plugins_href = if (compiled_in) back ++ "/built-in" else back,
        .tab = @tagName(tab),
        .overview_href = try href(session, name, ""),
        .log_href = try href(session, name, "/log"),
        .webhooks_href = if (webhooks.has_webhooks(session, name))
            try href(session, name, "/webhooks")
        else
            "",
        .ledger_href = try ledger.tab_href(session, name),
        .update = if (detail.update) |next| next.version else "",
        .update_href = try href(session, name, "/update"),
        .previous = detail.previous orelse "",
        .enable_href = try href(session, name, "/enable"),
        // Asking for nothing, it has nothing to review: Enable starts it straight away.
        .enable_direct = detail.requests.len == 0,
        .can_enable = detail.blocked.len == 0,
        .disable_action = try href(session, name, "/disable"),
        .rollback_action = try href(session, name, "/rollback"),
        .remove_action = try href(session, name, "/remove"),
    };
}

/// The head of a page left from a plugin no longer installed (its ledger): its name and that
/// tab alone, nothing to act on.
pub fn gone(comptime Head: type, name: []const u8, here: []const u8) Error!Head {
    std.debug.assert(name.len > 0);
    std.debug.assert(here.len > 0);

    return .{
        .name = name,
        .summary = "",
        .version = "",
        .built_in = true,
        .enabled = false,
        .plugins_href = back,
        .tab = @tagName(Tab.ledger),
        .overview_href = "",
        .log_href = "",
        .webhooks_href = "",
        .ledger_href = here,
        .update = "",
        .update_href = "",
        .previous = "",
        .enable_href = "",
        .enable_direct = false,
        .can_enable = false,
        .disable_action = "",
        .rollback_action = "",
        .remove_action = "",
    };
}

/// Its data where it is, for the uninstall dialog to decide each piece's fate: a page's
/// `kept`, beside its head.
pub fn kept_of(comptime Items: type, session: *Session, name: []const u8) Error!Items {
    std.debug.assert(name.len > 0);

    const Item = @typeInfo(Items).pointer.child;
    const read = registry.SDK.dispatch(&session.ctx, plugin_operations.Data, .{
        .name = name,
    }) catch return &.{};
    var kept: std.ArrayList(Item) = .empty;

    for (read.pieces) |piece| {
        if (piece.trash.len > 0) {
            continue;
        }

        try kept.append(session.arena, .{
            .key = piece.key,
            .label = piece.label,
            .detail = try detail_of_piece(session, piece),
        });
    }

    return kept.items;
}

/// What a piece is and how much it holds, or that it waits in the trash.
pub fn detail_of_piece(session: *Session, piece: plugin_operations.Piece) Error![]const u8 {
    std.debug.assert(piece.key.len > 0);

    if (piece.trash.len > 0) {
        return session.translated("In the trash", .{});
    }

    return switch (piece.kind) {
        .type => try session.translated_count(
            "Content type, {count} record",
            "Content type, {count} records",
            piece.count,
        ),
        .taxonomy => try session.translated_count(
            "Taxonomy, {count} term",
            "Taxonomy, {count} terms",
            piece.count,
        ),
        .internal => try session.translated_count(
            "Internal records, {count}",
            "Internal records, {count}",
            piece.count,
        ),
        .fields => try session.translated(
            "Custom field group: the fields, not what records hold in them",
            .{},
        ),
        .role => try session.translated_count(
            "Role, held by {count} account",
            "Role, held by {count} accounts",
            piece.count,
        ),
    };
}

/// The secrets the plugin declares that belong to no feature of their own: a webhook's key is
/// set beside the webhook (its Webhooks tab), so it is left out here.
pub fn own_secrets(
    session: *Session,
    detail: plugin_operations.Detail,
) Error![]const plugin_operations.Detail.Secret {
    std.debug.assert(detail.name.len > 0);
    std.debug.assert(detail.secrets.len <= 32);

    const webhook = @import("../../../operations/webhook.zig");
    const listed = registry.SDK.dispatch(&session.ctx, webhook.List, .{
        .plugin = detail.name,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return detail.secrets,
    };
    var own: std.ArrayList(plugin_operations.Detail.Secret) = .empty;

    for (detail.secrets) |secret| {
        var signs = false;

        for (listed.webhooks) |hook| {
            signs = signs or std.mem.eql(u8, hook.secret, secret.name);
        }

        if (!signs) {
            try own.append(session.arena, secret);
        }
    }

    return own.items;
}
