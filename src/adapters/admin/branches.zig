//! Settings › Branches: every copy of the site with its base, made, renamed, started and
//! deleted from the page (its forms call the `branch` operations); switching to a copy
//! opens the address here that signs you in there. And the top bar's switcher between them,
//! and the live copy's way of signing someone in to one of its copies (`vouch`).
const std = @import("std");
const admin = @import("../admin.zig");
const registry = @import("../../server/registry.zig");
const branch = @import("../../operations/branch.zig");
const merge = @import("../../operations/merge.zig");
const public = @import("../../publr/operations/branch.zig");
const rows = @import("branches/rows.zig");
const actions = @import("../../server/branches/actions.zig");
const state = @import("../../server/branches/state.zig");
const process = @import("../../server/branches/process.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const Session = admin.Session;
const views = admin.views;
const Page = views.SettingsBranches;
const Entry = public.Entry;

pub const back = "/admin/settings/branches";

/// The page, switching to a copy, and the live copy signing someone in to one.
pub const routes_count: u32 = 3;

pub fn register(router: anytype) void {
    const before = router.routes_len;

    router.get(back, &list);
    router.get("/admin/branches/switch/:name", &switch_to);
    router.get(process.vouch_path, &vouch);

    std.debug.assert(router.routes_len == before + routes_count);
}

/// Every copy as a tree, with what a new one could be made from.
fn list(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const listed = registry.SDK.dispatch(&session.ctx, branch.List, .{}) catch |err| {
        return admin.fail(&session, err, "/admin/settings");
    };
    const arena = session.arena;
    const entries = listed.copies;
    const environment_bases = try rows.bases_of(Page.Environment_basesItem, arena, entries, false);
    const branch_bases = try rows.bases_of(Page.Branch_basesItem, arena, entries, true);
    const room = try with_room(&session, environment_bases, branch_bases);
    const kinds = branch.kinds_of(&session.ctx) catch branch.Kinds{};

    try admin.screen(&session, .ok, Page, .{
        .failed = admin.query_param(&session, "failed") orelse "",
        .copies = try with_actions(&session, try rows.rows_of(arena, entries), entries),
        .environments = kinds.environment,
        .environment_bases = environment_bases,
        .branch_bases = branch_bases,
        .room_needed = room.needed,
        .room_free = room.free,
    }, .{});
}

/// Each base marked with what a copy of it lacks on the drive, an environment's in
/// `environment_bases`, a branch's in `branch_bases`; and, when none fits, what the
/// smallest lacks (empty when one fits).
fn with_room(
    session: *Session,
    environment_bases: []Page.Environment_basesItem,
    branch_bases: []Page.Branch_basesItem,
) Error!actions.space.Values {
    std.debug.assert(branch_bases.len >= environment_bases.len);

    const none: actions.space.Values = .{
        .needed = "",
        .free = "",
    };
    const keeper = state.of_ctx(&session.ctx) orelse return none;
    const arena = session.arena;
    var smallest: ?actions.space.Short = null;
    var fits = false;

    for (branch_bases) |*base| {
        const shorts = actions.short_for(keeper, arena, base.name) catch return none;

        for (environment_bases) |*other| {
            if (std.mem.eql(u8, other.name, base.name)) {
                try mark(arena, other, shorts.environment, &smallest, &fits);
            }
        }

        try mark(arena, base, shorts.branch, &smallest, &fits);
    }

    if (fits or smallest == null) {
        return none;
    }

    return smallest.?.values(arena);
}

fn mark(
    arena: std.mem.Allocator,
    base: anytype,
    short: ?actions.space.Short,
    smallest: *?actions.space.Short,
    fits: *bool,
) Error!void {
    std.debug.assert(base.name.len > 0);

    const lacking = short orelse {
        fits.* = true;
        return;
    };
    const said = try lacking.values(arena);

    base.needed = said.needed;
    base.free = said.free;

    if (smallest.* == null or lacking.needed < smallest.*.?.needed) {
        smallest.* = lacking;
    }
}

/// Each row with what is offered on it: a branch's review and its merge, then what plugins
/// building on branches add.
fn with_actions(
    session: *const Session,
    shown: []const Page.CopiesItem,
    entries: []const Entry,
) Error![]const Page.CopiesItem {
    std.debug.assert(shown.len <= entries.len);

    const arena = session.arena;
    const filled = try arena.dupe(Page.CopiesItem, shown);

    for (filled) |*row| {
        const entry = rows.find(entries, row.name) orelse continue;
        const kind = @tagName(entry.kind);
        const links = try admin.row_actions(&session.ctx, public.slot, kind, row.name);
        var offered: std.ArrayList(Page.ActionsItem) = .empty;

        if (entry.kind == .branch) {
            try merge_actions(session, &offered, row.name);
        }

        for (links) |link| {
            try offered.append(arena, .{
                .label = link.label,
                .href = link.href,
            });
        }

        row.actions = offered.items;
    }

    return filled;
}

/// A branch's own: its session review, and its merge into its base, for whoever may.
fn merge_actions(
    session: *const Session,
    offered: *std.ArrayList(Page.ActionsItem),
    name: []const u8,
) Error!void {
    std.debug.assert(name.len > 0);

    const arena = session.arena;

    if (registry.SDK.may(&session.ctx, merge.Review)) {
        try offered.append(arena, .{
            .label = try session.translated("Session review", .{}),
            .href = try std.fmt.allocPrint(arena, branch.review_path, .{name}),
        });
    }

    if (registry.SDK.may(&session.ctx, merge.Accept)) {
        try offered.append(arena, .{
            .label = try session.translated("Merge into its base", .{}),
            .href = try std.fmt.allocPrint(arena, "/admin/merge/{s}", .{name}),
        });
    }
}

/// `/admin/branches/switch/<name>?path=`: the one-time address that signs you in there,
/// followed at once, opening `path` there (its admin when none is named).
fn switch_to(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);

    var session = try admin.require(request, response, ctx) orelse return;
    const name = try admin.param(&session, "name", back) orelse return;
    const answer = registry.SDK.dispatch(&session.ctx, branch.Switch, .{
        .name = name,
        .path = admin.query_param(&session, "path") orelse "/admin",
    }) catch |err| return admin.fail(&session, err, back);

    try response.redirect(.see_other, answer.url);
}

/// `/auth/branch/vouch?name=<copy>&return=<page>`: the live server, asked by one of its
/// copies to sign someone in there, switches them to it signed in as here, on the page they
/// asked for. Someone signed in nowhere signs in here first.
fn vouch(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);

    var session = try admin.require(request, response, ctx) orelse return;
    const name = admin.query_param(&session, "name") orelse "";
    const wanted = admin.query_param(&session, "return") orelse "/admin";
    const answer = registry.SDK.dispatch(&session.ctx, branch.Switch, .{
        .name = name,
        .path = if (branch.local_path(wanted)) wanted else "/admin",
    }) catch |err| return admin.fail(&session, err, "/admin");

    std.debug.assert(answer.url.len > 0);

    try response.set_header("Cache-Control", "no-store");
    try response.redirect(.see_other, answer.url);
}

/// Which copy of the site this is, for whoever may switch: joined to the end of the app
/// picker (`attached`), or on its own in the top bar where the site has no apps. Null for
/// everyone else and where the server manages no copies.
pub fn switcher_props(session: *const Session, attached: bool) ?views.CopySwitcher.Props {
    std.debug.assert(session.signed_in());

    if (!registry.SDK.may(&session.ctx, branch.Switch)) {
        return null;
    }

    var asking = session.ctx;
    const keeper = state.of_ctx(&asking) orelse return null;
    const live = branch.live_of(&asking) catch return null;
    const here = actions.current(keeper, session.arena, live) catch return null;
    const shown = branch.shown_one(&asking, here) catch return null;

    return .{
        .copy = label_of(session.arena, shown),
        .copy_kind = kind_of(shown),
        .attached = attached,
        .csrf = session.csrf_token(),
    };
}

/// What the switcher says: another name for this copy first (`master › Production`), else
/// its name.
fn label_of(arena: std.mem.Allocator, entry: Entry) []const u8 {
    std.debug.assert(entry.title.len > 0);

    if (entry.aliases.len == 0) {
        return entry.title;
    }

    return std.fmt.allocPrint(arena, "{s} › {s}", .{ entry.aliases[0], entry.title }) catch
        entry.title;
}

/// The switcher's colour: the live copy's, else the role's, else a branch's.
fn kind_of(entry: Entry) []const u8 {
    std.debug.assert(entry.name.len > 0);

    if (entry.live) {
        return "live";
    }

    return if (entry.kind == .branch) "branch" else @tagName(entry.role);
}

test {
    std.testing.refAllDecls(rows);
}
