//! One script a plugin adds to every page (`PluginScript`): its Setup tab (where it loads
//! from, its settings, Enable or Disable) and Added to (every page it goes on,
//! built yet or not, a page at a time).
const std = @import("std");
const admin = @import("../../admin.zig");
const registry = @import("../../../server/registry.zig");
const site_script = @import("../../../operations/site_script.zig");
const definitions = @import("../definitions.zig");

const Error = admin.Error;
const Session = admin.Session;
const Page = admin.views.PluginScript;

const back = "/admin/settings/plugins";
const page_size: u32 = 50;
/// How many calls one admin page makes at most looking for pages to show.
const calls_max: u32 = 20;

pub const Tab = enum { setup, pages };

/// The page of the script the path names, on `tab`.
pub fn screen(
    session: *Session,
    tab: Tab,
    notice: []const u8,
    problem: []const u8,
) Error!void {
    std.debug.assert(session.signed_in());
    std.debug.assert(notice.len == 0 or problem.len == 0);

    const name = try admin.param(session, "name", back) orelse return;
    const wanted = try admin.param(session, "script", back) orelse return;
    const listed = registry.SDK.dispatch(&session.ctx, site_script.List, .{
        .plugin = name,
    }) catch |err| return admin.fail(session, err, back);
    const script = for (listed.scripts) |one| {
        if (std.mem.eql(u8, one.name, wanted)) {
            break one;
        }
    } else return admin.fail(session, error.NotFound, back);
    const arena = session.arena;
    const own = try std.fmt.allocPrint(arena, "{s}/{s}", .{ back, name });
    const here = try std.fmt.allocPrint(arena, "{s}/scripts/{s}", .{ own, script.name });
    const shown = if (tab == .pages) try pages_of(session, name, script.name, here) else Shown{};

    try admin.screen(session, .ok, Page, .{
        .name = script.name,
        .reason = script.reason,
        .plugin = name,
        .plugins_href = back,
        .plugin_href = own,
        .list_href = try std.fmt.allocPrint(arena, "{s}/scripts", .{own}),
        .tab = @tagName(tab),
        .setup_href = here,
        .pages_href = try std.fmt.allocPrint(arena, "{s}/pages", .{here}),
        .address = script.address,
        .file_bytes = @as(f64, @floatFromInt(script.file_bytes)),
        .approved = script.approved,
        .ready = script.ready,
        .settings = try settings_of(arena, script.settings),
        .settings_action = try std.fmt.allocPrint(arena, "{s}/settings", .{here}),
        .decide_action = try std.fmt.allocPrint(arena, "{s}/scripts", .{own}),
        .pages = shown.pages,
        .next_href = shown.next_href,
        .notice = notice,
        .problem = problem,
    }, .{});
}

fn settings_of(
    arena: std.mem.Allocator,
    settings: []const @import("../../../publr/operations/site_script.zig").SettingShown,
) Error![]Page.SettingsItem {
    std.debug.assert(settings.len <= 8);

    const items = try arena.alloc(Page.SettingsItem, settings.len);

    for (settings, items) |setting, *item| {
        item.* = .{
            .name = setting.name,
            .label = setting.label,
            .help = setting.help,
            .required = setting.required,
            .value = setting.value,
        };
    }

    return items;
}

const Shown = struct {
    pages: []Page.PagesItem = &.{},
    next_href: []const u8 = "",
};

/// This page of the pages the script goes on, each with its address on the site. A call that
/// asked its share of the site and found none goes on to the next, up to `calls_max`.
fn pages_of(
    session: *Session,
    plugin: []const u8,
    script: []const u8,
    here: []const u8,
) Error!Shown {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(script.len > 0);

    const arena = session.arena;
    var after = admin.query_param(session, "after") orelse "";
    var calls: u32 = 0;
    const found = while (true) {
        const one = registry.SDK.dispatch(&session.ctx, site_script.Pages, .{
            .plugin = plugin,
            .script = script,
            .after = after,
            .limit = page_size,
        }) catch |err| {
            try admin.fail(session, err, back);

            return .{};
        };

        calls += 1;

        if (one.pages.len > 0 or one.next.len == 0 or calls == calls_max) {
            break one;
        }

        after = one.next;
    };
    const site = try definitions.host_url_of(session);
    const items = try arena.alloc(Page.PagesItem, found.pages.len);

    for (found.pages, items) |page, *item| {
        item.* = .{
            .app = page.app,
            .path = page.path,
            .url = try std.fmt.allocPrint(arena, "{s}{s}", .{ site, page.path }),
        };
    }

    return .{
        .pages = items,
        .next_href = if (found.next.len == 0)
            ""
        else
            try std.fmt.allocPrint(arena, "{s}/pages?after={s}", .{ here, found.next }),
    };
}
