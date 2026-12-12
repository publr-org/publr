//! Installed plugins in the admin, under Settings: one list of every plugin added, running or
//! not; the review before enabling one or applying its update; and a plugin's own page,
//! where each permission and each of its flags is switched on or off and a version rolled
//! back. A built-in plugin has the same page, read only.
const std = @import("std");
const page_tabs = @import("page_tabs.zig");
const plugin_define = @import("../../sdk/plugin/bound.zig");
const admin = @import("../admin.zig");
const registry = @import("../../server/registry.zig");
const plugin_operations = @import("../../operations/plugin.zig");
const settings_nav = @import("settings_nav.zig");
const rows = @import("plugins/rows.zig");
const secret_operations = @import("../../operations/secret.zig");
const trash_operations = @import("../../operations/trash.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const Session = admin.Session;
const views = admin.views;

const webhooks_tab = @import("plugins/webhooks.zig");

pub const back = "/admin/settings/plugins";
const page_size: u32 = 50;

pub fn register(router: anytype) void {
    std.debug.assert(router.routes_len > 0);

    router.get(back, &list);
    router.get(back ++ "/built-in", &built_in);
    @import("plugins/translations.zig").register(router);
    router.get(back ++ "/:name", &@import("plugins/overview.zig").show);
    @import("plugins/manage.zig").register(router);
    router.get(back ++ "/:name/log", &@import("plugins/log.zig").show);
    router.get(back ++ "/:name/webhooks", &webhooks_tab.show);
    router.post(back ++ "/:name/webhooks/:id/run", &webhooks_tab.run_again);
    webhooks_tab.register(router);
    router.get(back ++ "/:name/enable", &review_enable);
    router.post(back ++ "/:name/enable", &enable);
    router.post(back ++ "/:name/disable", &disable);
    router.get(back ++ "/:name/update", &review_update);
    router.post(back ++ "/:name/update", &update);
    router.post(back ++ "/:name/cancel-update", &cancel_update);
    router.post(back ++ "/:name/rollback", &rollback);
    router.post(back ++ "/:name/grants", &switch_grants);
    @import("plugins/scripts.zig").register(router);
    router.post(back ++ "/:name/remove", &uninstall);
    router.post(back ++ "/:name/restore-data", &restore_data);
    router.post(back ++ "/:name/purge", &purge);
    router.post(back ++ "/:name/reinstall", &reinstall);
}

pub fn list(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const page = admin.pager.page_of(&session, page_size);
    const offset = page.offset();
    const built_ins: u32 = registry.listed_native.len;
    // The installed ones come after the built-in ones in the list: the page starts there.
    const listed = registry.SDK.dispatch(&session.ctx, plugin_operations.List, .{
        .offset = built_ins + offset,
        .limit = page.size,
    }) catch |err| {
        return admin.fail(&session, err, "/admin/settings");
    };
    const arena = session.arena;
    var shown: std.ArrayList(views.Plugins.PluginsItem) = .empty;

    for (listed.plugins) |summary| {
        if (summary.mode != .sandboxed) {
            continue;
        }

        const row = try shown.addOne(arena);
        const base = try std.fmt.allocPrint(arena, "{s}/{s}", .{ back, summary.name });

        row.* = .{
            .href = base,
            .name = summary.name,
            .version = summary.version,
            .summary = try session.declared_by(summary.name, summary.summary),
            .enabled = summary.enabled,
            .problem = summary.problem,
            .pending = if (summary.pending == 0) "" else try std.fmt.allocPrint(arena, "{d}", .{
                summary.pending,
            }),
            .update = summary.update orelse "",
            .enable_href = try std.fmt.allocPrint(arena, "{s}/enable", .{base}),
            .update_href = try std.fmt.allocPrint(arena, "{s}/update", .{base}),
            .disable_action = try std.fmt.allocPrint(arena, "{s}/disable", .{base}),
        };
    }

    const pages = try admin.pager.bar(
        views.Plugins.SizesItem,
        views.Plugins.Page_optionsItem,
        &session,
        back,
        page,
        @intCast(shown.items.len),
        listed.total -| built_ins,
    );

    try admin.screen(&session, .ok, views.Plugins, .{
        .tabs = try page_tabs.of(
            views.Plugins.TabsItem,
            &page_tabs.plugins,
            &session,
            "/admin/settings/plugins",
        ),
        .tab = "installed",
        .translated = &.{},
        .languages = &.{},
        .built_in = &.{},
        .off = &.{},
        .uninstalled = if (offset == 0) try uninstalled_of(&session) else &.{},
        .plugins = shown.items,
        .range = pages.range,
        .page = pages.page,
        .pages = pages.pages,
        .page_href = pages.page_href,
        .page_options = pages.page_options,
        .sizes = pages.sizes,
    }, .{});
}

/// The Built-in tab: the plugins compiled into this binary. Nothing to decide about them:
/// a build puts them there, granted what they ask for, and only a new build changes them.
pub fn built_in(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;

    if (!registry.SDK.may(&session.ctx, plugin_operations.List)) {
        return admin.fail(&session, error.Denied, "/admin/settings");
    }

    const all = registry.listed_native;
    var shown: [all.len]views.Plugins.Built_inItem = undefined;

    inline for (all, 0..) |Plugin, index| {
        shown[index] = .{
            .name = Plugin.manifest.name,
            .version = Plugin.manifest.version,
            .summary = Plugin.manifest.summary,
            .brings = comptime brings_of(Plugin),
            .href = back ++ "/" ++ Plugin.manifest.name,
        };
    }

    const off = plugin_operations.contracts.native_off(&session.ctx) catch |err| {
        return admin.fail(&session, err, "/admin/settings");
    };
    const off_items = try session.arena.alloc(views.Plugins.OffItem, off.len);

    for (off, off_items) |remote, *item| {
        item.* = .{
            .code = remote.name,
            .text = remote.why,
        };
    }

    try admin.screen(&session, .ok, views.Plugins, .{
        .tabs = try page_tabs.of(
            views.Plugins.TabsItem,
            &page_tabs.plugins,
            &session,
            "/admin/settings/plugins/built-in",
        ),
        .tab = "built_in",
        .translated = &.{},
        .languages = &.{},
        .built_in = &shown,
        .off = off_items,
        .uninstalled = &.{},
        .plugins = &.{},
        .range = "",
        .page = 1,
        .pages = 1,
        .page_href = "",
        .page_options = &.{},
        .sizes = &.{},
    }, .{});
}

/// What a native plugin brings, counted: `2 operations, 1 content type, 1 role`.
fn brings_of(comptime Plugin: type) []const u8 {
    comptime {
        const contract = @import("../../sdk/plugin.zig");
        const options = std.meta.fieldNames(@TypeOf(Plugin.options)).len;

        // Each of its options' names against the option and seam names, a byte at a time.
        @setEvalBranchQuota(1000 + options * 64 * 64);

        const Count = struct {
            count: u32,
            one: []const u8,
            many: []const u8,
        };
        const counts = [_]Count{
            .{
                .count = plugin_define.get(Plugin, "operations").len,
                .one = "operation",
                .many = "operations",
            },
            .{
                .count = plugin_define.get(Plugin, "content_types").len,
                .one = "content type",
                .many = "content types",
            },
            .{
                .count = plugin_define.get(Plugin, "middleware").len,
                .one = "hook",
                .many = "hooks",
            },
            .{
                .count = contract.roles_of(Plugin).len,
                .one = "role",
                .many = "roles",
            },
        };

        std.debug.assert(Plugin.manifest.name.len > 0);
        var text: []const u8 = "";

        for (counts) |item| {
            if (item.count == 0) {
                continue;
            }

            const separator = if (text.len == 0) "" else ", ";
            const noun = if (item.count == 1) item.one else item.many;

            text = text ++ separator ++ std.fmt.comptimePrint("{d} {s}", .{ item.count, noun });
        }

        return if (text.len == 0) "Nothing of its own" else text;
    }
}

/// Lines of words as a callout's items, each without a code.
pub fn lines_of(
    comptime Item: type,
    arena: std.mem.Allocator,
    lines: []const []const u8,
) Error![]Item {
    const items = try arena.alloc(Item, lines.len);

    std.debug.assert(lines.len <= 64);

    for (lines, items) |line, *item| {
        item.* = .{
            .code = "",
            .text = line,
        };
    }

    return items;
}

pub fn off_of(
    comptime Item: type,
    arena: std.mem.Allocator,
    off: []const plugin_operations.contracts.Off,
) Error![]Item {
    const items = try arena.alloc(Item, off.len);

    std.debug.assert(off.len <= 64);

    for (off, items) |remote, *item| {
        item.* = .{
            .code = remote.name,
            .text = remote.why,
        };
    }

    return items;
}

/// Each piece as the admin lists it: what it is and how much it holds, or that it is in the
/// trash.
fn rows_of(
    comptime Row: type,
    session: *Session,
    pieces: []const plugin_operations.Piece,
) Error![]Row {
    std.debug.assert(session.signed_in());
    std.debug.assert(pieces.len <= 1024);

    const rows_made = try session.arena.alloc(Row, pieces.len);

    for (pieces, rows_made) |piece, *row| {
        const detail = try @import("plugins/head.zig").detail_of_piece(session, piece);

        row.* = .{
            .key = piece.key,
            .label = piece.label,
            .detail = detail,
            .trash = piece.trash,
        };
    }

    return rows_made;
}

/// The uninstalled plugins whose data is still here, for the list's last section.
fn uninstalled_of(session: *Session) Error![]views.Plugins.UninstalledItem {
    std.debug.assert(session.signed_in());

    const read = registry.SDK.dispatch(&session.ctx, plugin_operations.LeftBehind, .{}) catch
        return &.{};
    const items = try session.arena.alloc(views.Plugins.UninstalledItem, read.plugins.len);

    for (read.plugins, items) |left, *item| {
        const base = try std.fmt.allocPrint(session.arena, "{s}/{s}", .{ back, left.name });

        item.* = .{
            .name = left.name,
            .pieces = try rows_of(views.Plugins.PiecesItem, session, left.pieces),
            .purge_action = try std.fmt.allocPrint(session.arena, "{s}/purge", .{base}),
            .reinstall_action = if (left.trash.len > 0)
                try std.fmt.allocPrint(session.arena, "{s}/reinstall", .{base})
            else
                "",
            .trash = left.trash,
        };
    }

    return items;
}

/// Erasing asks for the plugin's name typed: a different one stops everything, in words.
fn confirmed(session: *Session, form: anytype, name: []const u8, base: []const u8) Error!bool {
    std.debug.assert(name.len > 0);

    if (std.mem.eql(u8, std.mem.trim(u8, form.text("confirm") orelse "", " "), name)) {
        return true;
    }

    try admin.message(
        session,
        try session.translated("Nothing was erased", .{}),
        try session.translated(
            "Erasing for good asks for the plugin's name, typed as it is: {name}.",
            .{
                .values = &.{.{
                    .name = "name",
                    .value = name,
                }},
            },
        ),
        &.{},
        base,
        .{},
    );

    return false;
}

/// `POST /:name/remove`: uninstall, each piece of its data kept, moved to the trash or
/// erased for good, as the form's `fate:<key>` says (kept unless it says otherwise).
pub fn uninstall(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const name = try admin.param(session, "name", back) orelse return;
    const base = try std.fmt.allocPrint(session.arena, "{s}/{s}", .{ back, name });
    const read = registry.SDK.dispatch(&session.ctx, plugin_operations.Data, .{
        .name = name,
    }) catch |err| return admin.fail(session, err, base);
    var to_trash: std.ArrayList([]const u8) = .empty;
    var to_erase: std.ArrayList([]const u8) = .empty;

    for (read.pieces) |piece| {
        if (piece.trash.len > 0) {
            continue;
        }

        const field = try std.fmt.allocPrint(session.arena, "fate:{s}", .{piece.key});
        const fate = std.meta.stringToEnum(
            plugin_operations.Fate,
            post.form.text(field) orelse "keep",
        ) orelse .keep;

        switch (fate) {
            .keep => {},
            .trash => try to_trash.append(session.arena, piece.key),
            .erase => try to_erase.append(session.arena, piece.key),
        }
    }

    if (to_erase.items.len > 0 and !try confirmed(session, &post.form, name, base)) {
        return;
    }

    _ = registry.SDK.dispatch(&session.ctx, plugin_operations.Remove, .{
        .name = name,
        .trash = to_trash.items,
    }) catch |err| return admin.fail(session, err, base);

    // Uninstalled first: a refused uninstall never erases anything.
    if (to_erase.items.len > 0) {
        _ = registry.SDK.dispatch(&session.ctx, plugin_operations.EraseData, .{
            .name = name,
            .pieces = to_erase.items,
        }) catch |err| return admin.fail(session, err, back);
    }

    try session.response.redirect(.see_other, back);
}

/// `POST /:name/purge`: the ticked pieces of an uninstalled plugin's data, erased for good.
pub fn purge(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const name = try admin.param(session, "name", back) orelse return;
    const pieces = try @import("type_fields/settings.zig").values_of(
        session.arena,
        &post.form,
        "piece",
    );

    if (pieces.len == 0) {
        return session.response.redirect(.see_other, back);
    }

    if (!try confirmed(session, &post.form, name, back)) {
        return;
    }

    _ = registry.SDK.dispatch(&session.ctx, plugin_operations.EraseData, .{
        .name = name,
        .pieces = pieces,
    }) catch |err| return admin.fail(session, err, back);

    try session.response.redirect(.see_other, back);
}

/// `POST /:name/restore-data`: pieces of the plugin's data back from the trash.
pub fn restore_data(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const name = try admin.param(session, "name", back) orelse return;
    const pieces = try @import("type_fields/settings.zig").values_of(
        session.arena,
        &post.form,
        "piece",
    );

    _ = registry.SDK.dispatch(&session.ctx, plugin_operations.RestoreData, .{
        .name = name,
        .pieces = pieces,
    }) catch |err| return admin.fail(session, err, back);

    try redirect_under(session, name, "/data");
}

/// `POST /:name/reinstall`: an uninstalled plugin back from the trash, as it was; its data
/// in the trash is then offered back on its page.
pub fn reinstall(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const name = try admin.param(session, "name", back) orelse return;
    const id = post.form.text("trash") orelse "";

    _ = registry.SDK.dispatch(&session.ctx, trash_operations.Restore, .{
        .id = id,
    }) catch |err| return admin.fail(session, err, back);

    try redirect_to(session, name);
}

/// The enabling screen: what the plugin asks for, before it runs.
pub fn review_enable(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const name = try admin.param(&session, "name", back) orelse return;
    const detail = try get(&session, name) orelse return;
    const arena = session.arena;
    const base = try std.fmt.allocPrint(arena, "{s}/{s}", .{ back, detail.name });

    if (detail.enabled) {
        return session.response.redirect(.see_other, base);
    }

    try render_review(&session, .{
        .title = try session.translated(
            "Enable {plugin} {version}",
            .{
                .values = &.{
                    .{
                        .name = "plugin",
                        .value = detail.name,
                    },
                    .{
                        .name = "version",
                        .value = detail.version,
                    },
                },
            },
        ),
        .summary = detail.summary,
        .action = try std.fmt.allocPrint(arena, "{s}/enable", .{base}),
        .allow_label = try session.translated("Allow & Enable", .{}),
        .cancel_href = back,
        .discard_action = "",
        .requests_title = try session.translated("This plugin wants to", .{}),
        .requests = try rows.requests(
            views.PluginReview.RequestsItem,
            &session,
            detail.requests,
            .review,
        ),
        .granted = &.{},
        .scripts = try review_scripts(&session, detail.name),
        .secrets = try rows.secrets([]views.PluginReview.SecretsItem, &session, detail.secrets),
        .note_text = try session.translated(
            "What you leave switched on is granted when it starts; what you switch off is " ++
                "not. You can change any of it on its page at any time.",
            .{},
        ),
        .stops_title = try session.translated("Can't be enabled", .{}),
        .stops = try lines_of(views.PluginReview.StopsItem, arena, detail.blocked),
        .switches_off = &.{},
        .unseals = &.{},
    });
}

/// The update screen: the newer version's requests, new ones above what it holds already.
pub fn review_update(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const name = try admin.param(&session, "name", back) orelse return;
    const detail = try get(&session, name) orelse return;
    const arena = session.arena;
    const base = try std.fmt.allocPrint(arena, "{s}/{s}", .{ back, detail.name });
    const next = detail.update orelse return session.response.redirect(.see_other, base);
    const split = try rows.split_update(&session, next.requests, detail.requests);

    try render_review(&session, .{
        .title = try session.translated(
            "Update {plugin} from {version} to {next}",
            .{
                .values = &.{
                    .{
                        .name = "plugin",
                        .value = detail.name,
                    },
                    .{
                        .name = "version",
                        .value = detail.version,
                    },
                    .{
                        .name = "next",
                        .value = next.version,
                    },
                },
            },
        ),
        .summary = detail.summary,
        .action = try std.fmt.allocPrint(arena, "{s}/update", .{base}),
        .allow_label = try session.translated("Allow & Update", .{}),
        .cancel_href = base,
        .discard_action = try std.fmt.allocPrint(arena, "{s}/cancel-update", .{base}),
        .requests_title = try session.translated("This version also wants to", .{}),
        .requests = split.fresh,
        .granted = split.held,
        .scripts = try scripts_of(arena, next.scripts),
        .secrets = &.{},
        .note_text = try update_note(&session),
        .stops_title = try session.translated(
            "Can't update yet: these plugins need the version running now",
            .{},
        ),
        .stops = try lines_of(views.PluginReview.StopsItem, arena, next.stops),
        .switches_off = try lines_of(
            views.PluginReview.Switches_offItem,
            arena,
            next.switches_off,
        ),
        .unseals = try lines_of(views.PluginReview.UnsealsItem, arena, next.unseals),
    });
}

fn update_note(session: *const Session) Error![]const u8 {
    std.debug.assert(session.signed_in());

    const grants = try session.translated(
        "Allowing grants everything the new version asks for.",
        .{},
    );
    const kept = try session.translated(
        "The version it replaces is kept: you can roll back to it from the plugin's page.",
        .{},
    );

    return std.fmt.allocPrint(session.arena, "{s} {s}", .{ grants, kept });
}

const Review = struct {
    title: []const u8,
    summary: []const u8,
    action: []const u8,
    allow_label: []const u8,
    cancel_href: []const u8,
    discard_action: []const u8,
    requests_title: []const u8,
    requests: []const views.PluginReview.RequestsItem,
    granted: []const views.PluginReview.GrantedItem,
    scripts: []const views.PluginReview.ScriptsItem,
    secrets: []const views.PluginReview.SecretsItem,
    note_text: []const u8,
    stops_title: []const u8,
    stops: []const views.PluginReview.StopsItem,
    switches_off: []const views.PluginReview.Switches_offItem,
    unseals: []const views.PluginReview.UnsealsItem,
};

fn render_review(session: *Session, review: Review) Error!void {
    std.debug.assert(review.title.len > 0);
    std.debug.assert(review.action.len > 0);

    try admin.screen(session, .ok, views.PluginReview, .{
        .title = review.title,
        .summary = review.summary,
        .action = review.action,
        .allow_label = review.allow_label,
        .cancel_href = review.cancel_href,
        .discard_action = review.discard_action,
        .requests_title = review.requests_title,
        .requests = review.requests,
        .granted = review.granted,
        .scripts = review.scripts,
        .secrets = review.secrets,
        .note_text = review.note_text,
        .stops_title = review.stops_title,
        .stops = review.stops,
        .switches_off = review.switches_off,
        .unseals = review.unseals,
    }, .{});
}

/// Enables it with what the review left switched on: each key on or off, each flag.
pub fn enable(request: *Request, response: *Response, ctx: *Context) Error!void {
    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const name = try admin.param(session, "name", back) orelse return;
    const detail = try get(session, name) orelse return;
    const chosen = try rows.choices_of(session.arena, &post.form, detail.requests, true);

    std.debug.assert(request.method() == .post);

    _ = registry.SDK.dispatch(&session.ctx, plugin_operations.Enable, .{
        .names = &.{name},
        .grants = chosen,
    }) catch |err| return admin.fail(session, err, back);

    if (!try set_secrets(session, &post.form, detail.secrets)) {
        return;
    }

    if (!try approve_scripts(session, &post.form, name)) {
        return;
    }

    try redirect_to(session, name);
}

/// Applies the newer version, then approves the scripts its review left switched on.
fn update(request: *Request, response: *Response, ctx: *Context) Error!void {
    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const name = try admin.param(session, "name", back) orelse return;

    std.debug.assert(request.method() == .post);

    _ = registry.SDK.dispatch(&session.ctx, plugin_operations.Update, .{
        .name = name,
    }) catch |err| return admin.fail(session, err, back);

    if (!try approve_scripts(session, &post.form, name)) {
        return;
    }

    try redirect_to(session, name);
}

/// Saves the switches of the plugin's page: each request that changed, one at a time.
pub fn switch_grants(request: *Request, response: *Response, ctx: *Context) Error!void {
    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const name = try admin.param(session, "name", back) orelse return;
    const detail = try get(session, name) orelse return;
    const chosen = try rows.choices_of(session.arena, &post.form, detail.requests, false);

    std.debug.assert(request.method() == .post);

    for (chosen) |choice| {
        _ = registry.SDK.dispatch(&session.ctx, plugin_operations.SetGrant, .{
            .name = name,
            .key = choice.key,
            .on = choice.on,
            .drafts = choice.drafts,
            .private = choice.private,
            .internal = choice.internal,
            .publish = choice.publish,
            .domains = choice.domains,
        }) catch |err| return admin.fail(session, err, back);
    }

    // Shown on another page (a model provider's), the switches go back there.
    if (post.form.text("back_to")) |page| {
        if (std.mem.startsWith(u8, page, "/admin/settings/ai/keys/") and
            std.mem.indexOf(u8, page, "//") == null)
        {
            return session.response.redirect(.see_other, page);
        }
    }

    try redirect_under(session, name, "/permissions");
}

/// Keeps what the form typed for the plugin's secrets (`secret.set`, which never answers a
/// value); an empty field leaves its secret as it is. False when one was refused: the
/// failure page answered, and the caller must not answer again.
pub fn set_secrets(
    session: *Session,
    form: *const admin.Form,
    secrets: []const rows.Secret,
) Error!bool {
    std.debug.assert(session.signed_in());
    std.debug.assert(secrets.len <= 32);

    for (try rows.secrets_posted(session.arena, form, secrets)) |typed| {
        _ = registry.SDK.dispatch(&session.ctx, secret_operations.Set, .{
            .name = typed.name,
            .value = typed.value,
        }) catch |err| {
            try admin.fail(session, err, back);

            return false;
        };
    }

    return true;
}

/// A change to one plugin by its name alone: it lands back on the plugin's page, or on
/// the list when the form says so (`next=list`) or the plugin is gone.
fn Change(comptime Operation: type) type {
    return struct {
        pub fn handle(request: *Request, response: *Response, ctx: *Context) Error!void {
            var post = try admin.accept(request, response, ctx, back) orelse return;
            const session = &post.session;
            const name = try admin.param(session, "name", back) orelse return;

            std.debug.assert(request.method() == .post);

            _ = registry.SDK.dispatch(&session.ctx, Operation, .{
                .name = name,
            }) catch |err| return admin.fail(session, err, back);

            const to_list = std.mem.eql(u8, post.form.text("next") orelse "", "list");

            if (to_list) {
                return session.response.redirect(.see_other, back);
            }

            try redirect_to(session, name);
        }
    };
}

/// Disable from the plugin's page: the one plugin, refused in words while others need it.
fn disable(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const name = try admin.param(session, "name", back) orelse return;

    _ = registry.SDK.dispatch(&session.ctx, plugin_operations.Disable, .{
        .names = &.{name},
    }) catch |err| return admin.fail(session, err, back);

    if (std.mem.eql(u8, post.form.text("next") orelse "", "list")) {
        return session.response.redirect(.see_other, back);
    }

    try redirect_to(session, name);
}
const cancel_update = Change(plugin_operations.CancelUpdate).handle;
const rollback = Change(plugin_operations.Rollback).handle;

/// A plugin's permissions as its page shows them, for another page to show too (a model
/// provider's, under Settings › AI › BYOK): each request as `Row`, switches unless it is
/// compiled in, and where the switches post. Null after the page that says why.
pub fn Permissions(comptime Row: type) type {
    return struct {
        requests: []const Row,
        built_in: bool,
        action: []const u8,
    };
}

pub fn permissions_of(
    comptime Row: type,
    session: *Session,
    name: []const u8,
) Error!?Permissions(Row) {
    std.debug.assert(name.len > 0);
    std.debug.assert(session.signed_in());

    const detail = try get(session, name) orelse return null;
    const compiled_in = detail.mode == .native;
    const listed = try rows.requests(
        Row,
        session,
        detail.requests,
        if (compiled_in) .read_only else .switches,
    );

    return .{
        .requests = try @import("plugins/manage.zig").with_approvals(
            Row,
            session,
            detail.name,
            listed,
        ),
        .built_in = compiled_in,
        .action = try std.fmt.allocPrint(session.arena, "{s}/{s}/grants", .{ back, name }),
    };
}

/// The plugin called `name`, or null after the page that says why.
fn get(session: *Session, name: []const u8) Error!?plugin_operations.Detail {
    std.debug.assert(name.len > 0);

    const in: plugin_operations.Get.In = .{
        .name = name,
    };

    return registry.SDK.dispatch(&session.ctx, plugin_operations.Get, in) catch |err| {
        try admin.fail(session, err, back);

        return null;
    };
}

fn redirect_to(session: *Session, name: []const u8) Error!void {
    std.debug.assert(name.len > 0);

    const location = try std.fmt.allocPrint(session.arena, "{s}/{s}", .{ back, name });

    try session.response.redirect(.see_other, location);
}

test {
    _ = @import("plugin_answers.zig");
}

/// Back to one of the plugin's own pages: `/admin/settings/plugins/<name><rest>`.
pub fn redirect_under(session: *Session, name: []const u8, rest: []const u8) Error!void {
    std.debug.assert(name.len > 0);
    std.debug.assert(rest.len > 0 and rest[0] == '/');

    const location = try std.fmt.allocPrint(session.arena, "{s}/{s}{s}", .{ back, name, rest });

    try session.response.redirect(.see_other, location);
}

const ReviewScript = views.PluginReview.ScriptsItem;

/// Enabling: its scripts not approved as they are now, for the review to switch.
fn review_scripts(session: *Session, name: []const u8) Error![]const ReviewScript {
    std.debug.assert(name.len > 0);

    const site_script = @import("../../operations/site_script.zig");
    const listed = registry.SDK.dispatch(&session.ctx, site_script.List, .{
        .plugin = name,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    var shown: std.ArrayList(ReviewScript) = .empty;

    for (listed.scripts) |script| {
        if (!script.approved) {
            try shown.append(session.arena, .{
                .name = script.name,
                .reason = script.reason,
                .src = script.src,
                .file_bytes = @as(f64, @floatFromInt(script.file_bytes)),
            });
        }
    }

    return shown.items;
}

/// Updating: the newer version's scripts not approved as they are in it.
fn scripts_of(
    arena: std.mem.Allocator,
    scripts: []const plugin_operations.Detail.Script,
) Error![]const ReviewScript {
    std.debug.assert(scripts.len <= 8);

    const shown = try arena.alloc(ReviewScript, scripts.len);

    for (scripts, shown) |script, *one| {
        one.* = .{
            .name = script.name,
            .reason = script.reason,
            .src = script.src,
            .file_bytes = @as(f64, @floatFromInt(script.file_bytes)),
        };
    }

    return shown;
}

/// Approves the scripts the review left switched on (`script`, one per name), as they are
/// in the version now running. False when one was refused: the failure page answered.
fn approve_scripts(session: *Session, form: *const admin.Form, name: []const u8) Error!bool {
    std.debug.assert(name.len > 0);

    const site_script = @import("../../operations/site_script.zig");
    const chosen = try @import("type_fields/settings.zig").values_of(session.arena, form, "script");

    for (chosen) |script| {
        _ = registry.SDK.dispatch(&session.ctx, site_script.Approve, .{
            .plugin = name,
            .script = script,
        }) catch |err| {
            try admin.fail(session, err, back);

            return false;
        };
    }

    return true;
}
