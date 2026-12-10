//! Settings › Plugins › Translations: each plugin and the languages it speaks, and for each
//! language of the site some plugin lacks, the button that installs it for every plugin.
const std = @import("std");
const page_tabs = @import("../page_tabs.zig");
const admin = @import("../../admin.zig");
const registry = @import("../../../server/registry.zig");
const translations = @import("../../../operations/plugin/translations.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const views = admin.views;

pub const path = "/admin/settings/plugins/translation-plugins";
const install_path = path ++ "/install";
pub const routes_count: u32 = 2;

pub fn register(router: anytype) void {
    std.debug.assert(router.routes_len > 0);

    router.get(path, &show);
    router.post(install_path, &install);
}

fn show(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const read = registry.SDK.dispatch(&session.ctx, translations.Translations, .{}) catch |err| {
        return admin.fail(&session, err, "/admin/settings");
    };
    const arena = session.arena;
    const rows = try arena.alloc(views.Plugins.TranslatedItem, read.plugins.len);

    for (read.plugins, rows) |plugin, *row| {
        row.* = .{
            .name = plugin.name,
            .label = plugin.label,
            .languages = try labels_of(arena, read.languages, plugin.locales),
        };
    }

    var offered: std.ArrayList(views.Plugins.LanguagesItem) = .empty;

    for (read.languages) |language| {
        if (language.lacking.len == 0) {
            continue;
        }

        try offered.append(arena, .{
            .locale = language.locale,
            .label = language.label,
            .lacking = try std.mem.join(arena, ", ", language.lacking),
            .action = install_path,
        });
    }

    try admin.screen(&session, .ok, views.Plugins, .{
        .tabs = try page_tabs.of(
            views.Plugins.TabsItem,
            &page_tabs.plugins,
            &session,
            "/admin/settings/plugins/translation-plugins",
        ),
        .tab = "translations",
        .translated = rows,
        .languages = offered.items,
        .built_in = &.{},
        .off = &.{},
        .uninstalled = &.{},
        .plugins = &.{},
        .range = "",
        .page = 1,
        .pages = 1,
        .page_options = &.{},
        .page_href = "",
        .sizes = &.{},
    }, .{});
}

/// The locales as the site names its languages, joined: `Polski, pt-br`.
fn labels_of(
    arena: std.mem.Allocator,
    languages: []const translations.public.Language,
    locales: []const []const u8,
) Error![]const u8 {
    std.debug.assert(languages.len <= 1024);

    const labels = try arena.alloc([]const u8, locales.len);

    for (locales, labels) |locale, *label| {
        label.* = locale;

        for (languages) |language| {
            if (std.mem.eql(u8, language.locale, locale)) {
                label.* = language.label;
            }
        }
    }

    return std.mem.join(arena, ", ", labels);
}

/// `POST …/install`: the language's translations queued for every plugin; the tab again,
/// waiting on the work (`?installing=<id>`).
fn install(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, path) orelse return;
    const session = &post.session;
    const locale = post.form.text("locale") orelse "";
    const asked = registry.SDK.dispatch(&session.ctx, translations.InstallLanguage, .{
        .locale = locale,
    }) catch |err| return admin.fail(session, err, path);
    const next = try std.fmt.allocPrint(session.arena, "{s}?installing={s}", .{
        path,
        asked.asked,
    });

    return session.response.redirect(.see_other, next);
}
