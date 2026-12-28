//! A record's or a file's Access page: its own rows with their statuses and moves, a way to
//! give someone access, and back to its type's default. Every change is an `access.*` call.
const std = @import("std");
const admin = @import("../admin.zig");
const registry = @import("../../server/registry.zig");
const record_operations = @import("../../operations/record.zig");
const access_operations = @import("../../operations/access.zig");
const role_operations = @import("../../operations/role.zig");
const user_operations = @import("../../operations/user.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const Session = admin.Session;
const views = admin.views;
const Item = views.RecordAccess.RolesItem;

const back = "/admin/content";
const people_max: u32 = 200;
const Listed = @import("../../publr/operations/access.zig").Status;

pub fn register(router: anytype) void {
    std.debug.assert(router.routes_len + 5 < router.routes.len);

    router.get("/admin/content/:id/access", &show);
    router.post("/admin/content/:id/access", &give);
    router.post("/admin/content/:id/access/move", &move);
    router.post("/admin/content/:id/access/remove", &remove);
    router.post("/admin/content/:id/access/reset", &reset);
}

pub fn show(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const id = try admin.param(&session, "id", back) orelse return;
    const full = registry.SDK.dispatch(&session.ctx, record_operations.Get, .{
        .id = id,
    }) catch |err| return admin.fail(&session, err, back);
    const listed = registry.SDK.dispatch(&session.ctx, access_operations.List, .{
        .record = id,
    }) catch |err| return admin.fail(&session, err, back);
    const known = registry.SDK.dispatch(&session.ctx, access_operations.Statuses, .{}) catch |err| {
        return admin.fail(&session, err, back);
    };
    const arena = session.arena;
    const roles = try roles_of(&session);
    const people = try people_of(&session);
    const record_title = if (full.record.title.len > 0) full.record.title else full.record.id;
    var rows: std.ArrayList(views.RecordAccess.RowsItem) = .empty;

    for (listed.access) |row| {
        try rows.append(arena, .{
            .id = row.id,
            .who = try who_label(&session, row.who, roles, people),
            .status = label_of(known.statuses, row.status),
            .live = row.live,
            .moves = try moves_of(arena, known, row.status),
        });
    }

    try admin.screen(&session, .ok, views.RecordAccess, .{
        .title = try session.translated("Access to {record}", .{
            .values = &.{.{
                .name = "record",
                .value = record_title,
            }},
        }),
        .record_title = record_title,
        .record_href = try href(arena, id, ""),
        .action = try href(arena, id, "/access"),
        .same_as_type = listed.same_as_type,
        .type_default = try default_label(&session, listed.type_default, roles, people),
        .rows = rows.items,
        .roles = roles,
        .people = try as_people(arena, people),
        .statuses = try statuses_of(arena, known),
        .previews = try previews_of(&session, full.record, listed, roles, people),
    }, .{});
}

pub fn give(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const form = &post.form;
    const id = try admin.param(session, "id", back) orelse return;
    const location = try href(session.arena, id, "/access");
    const kind = form.text("kind") orelse "";
    const who = if (std.mem.eql(u8, kind, "role"))
        try std.mem.concat(session.arena, u8, &.{ "role:", form.text("role") orelse "" })
    else if (std.mem.eql(u8, kind, "person"))
        try std.mem.concat(session.arena, u8, &.{ "person:", form.text("person") orelse "" })
    else
        kind;

    _ = registry.SDK.dispatch(&session.ctx, access_operations.Give, .{
        .record = id,
        .who = who,
        .status = form.text("status") orelse "active",
    }) catch |err| return admin.fail(session, err, location);

    try response.redirect(.see_other, location);
}

pub fn move(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const id = try admin.param(session, "id", back) orelse return;
    const location = try href(session.arena, id, "/access");

    _ = registry.SDK.dispatch(&session.ctx, access_operations.Transition, .{
        .id = post.form.text("row") orelse "",
        .to = post.form.text("to") orelse "",
    }) catch |err| return admin.fail(session, err, location);

    try response.redirect(.see_other, location);
}

pub fn remove(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const id = try admin.param(session, "id", back) orelse return;
    const location = try href(session.arena, id, "/access");

    _ = registry.SDK.dispatch(&session.ctx, access_operations.Remove, .{
        .id = post.form.text("row") orelse "",
    }) catch |err| return admin.fail(session, err, location);

    try response.redirect(.see_other, location);
}

pub fn reset(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .post);
    std.debug.assert(ctx.user_data != null);

    var post = try admin.accept(request, response, ctx, back) orelse return;
    const session = &post.session;
    const id = try admin.param(session, "id", back) orelse return;
    const location = try href(session.arena, id, "/access");

    _ = registry.SDK.dispatch(&session.ctx, access_operations.Reset, .{
        .record = id,
    }) catch |err| return admin.fail(session, err, location);

    try response.redirect(.see_other, location);
}

/// The record's page read as anyone, as someone signed in without access, and as each who
/// its rows and its type's default name: what each would see. None when no page shows it.
fn previews_of(
    session: *Session,
    record: record_operations.Record,
    listed: access_operations.List.Out,
    roles: []const Item,
    people: []const Item,
) Error![]const views.RecordAccess.PreviewsItem {
    std.debug.assert(record.id.len > 0);

    const pages = try admin.record_page.pages_of(
        session.project,
        session.arena,
        record.app,
        record.type,
    );

    if (pages.len == 0) {
        return &.{};
    }

    var whos: std.ArrayList([]const u8) = .empty;

    try whos.appendSlice(session.arena, &.{ "anyone", "signed_in" });

    for (listed.type_default) |who| {
        try add_once(session.arena, &whos, who);
    }

    for (listed.access) |row| {
        try add_once(session.arena, &whos, row.who);
    }

    var items: std.ArrayList(views.RecordAccess.PreviewsItem) = .empty;

    for (whos.items) |who| {
        const label = if (std.mem.eql(u8, who, "signed_in"))
            try session.translated("Signed in without access", .{})
        else
            try who_label(session, who, roles, people);

        try items.append(session.arena, .{
            .label = label,
            .href = std.fmt.allocPrint(session.arena, "/admin/preview/{s}?view_as={s}", .{
                record.id,
                who,
            }) catch return error.OutOfMemory,
        });
    }

    return items.items;
}

fn add_once(
    arena: std.mem.Allocator,
    list: *std.ArrayList([]const u8),
    who: []const u8,
) Error!void {
    std.debug.assert(who.len > 0);

    // A field or a rule opens per record: no one to view the page as.
    if (std.mem.startsWith(u8, who, "field:") or std.mem.startsWith(u8, who, "rule:")) {
        return;
    }

    for (list.items) |kept| {
        if (std.mem.eql(u8, kept, who)) {
            return;
        }
    }

    list.append(arena, who) catch return error.OutOfMemory;
}

fn as_people(
    arena: std.mem.Allocator,
    items: []const Item,
) Error![]const views.RecordAccess.PeopleItem {
    std.debug.assert(items.len <= people_max);

    const people = arena.alloc(views.RecordAccess.PeopleItem, items.len) catch {
        return error.OutOfMemory;
    };

    for (items, people) |item, *person| {
        person.* = .{
            .value = item.value,
            .label = item.label,
        };
    }

    return people;
}

fn href(arena: std.mem.Allocator, id: []const u8, tail: []const u8) Error![]const u8 {
    std.debug.assert(id.len > 0);
    std.debug.assert(back.len > 0);

    return std.fmt.allocPrint(arena, back ++ "/{s}{s}", .{ id, tail }) catch error.OutOfMemory;
}

fn roles_of(session: *Session) Error![]const Item {
    std.debug.assert(session.ctx.now_ms > 0);

    const found = registry.SDK.dispatch(&session.ctx, role_operations.List, .{}) catch {
        return &.{};
    };
    var items: std.ArrayList(Item) = .empty;

    for (found.roles) |each| {
        try items.append(session.arena, .{
            .value = each.name,
            .label = try session.declared_by(each.owner, each.label),
        });
    }

    return items.items;
}

fn people_of(session: *Session) Error![]const Item {
    std.debug.assert(people_max > 0);

    const found = registry.SDK.dispatch(&session.ctx, user_operations.Options, .{
        .limit = people_max,
    }) catch return &.{};
    var items: std.ArrayList(Item) = .empty;

    for (found.users) |user| {
        try items.append(session.arena, .{
            .value = user.id,
            .label = user.label,
        });
    }

    return items.items;
}

/// A who as people read it: "Anyone", "Anyone signed in", a role's label, a person's name.
fn who_label(
    session: *Session,
    who: []const u8,
    roles: []const Item,
    people: []const Item,
) Error![]const u8 {
    std.debug.assert(who.len > 0);

    if (std.mem.eql(u8, who, "anyone")) {
        return session.translated("Anyone", .{});
    }

    if (std.mem.eql(u8, who, "signed_in")) {
        return session.translated("Anyone signed in", .{});
    }

    if (std.mem.startsWith(u8, who, "role:")) {
        return label_in(roles, who["role:".len..]);
    }

    if (std.mem.startsWith(u8, who, "person:")) {
        return label_in(people, who["person:".len..]);
    }

    if (std.mem.startsWith(u8, who, "field:")) {
        return session.translated("The person in {field}", .{
            .values = &.{.{
                .name = "field",
                .value = who["field:".len..],
            }},
        });
    }

    if (std.mem.startsWith(u8, who, "rule:")) {
        return session.translated("Those the rule {rule} opens to", .{
            .values = &.{.{
                .name = "rule",
                .value = who["rule:".len..],
            }},
        });
    }

    return who;
}

fn default_label(
    session: *Session,
    entries: []const []const u8,
    roles: []const Item,
    people: []const Item,
) Error![]const u8 {
    std.debug.assert(entries.len <= 128);

    if (entries.len == 0) {
        return session.translated("no one but staff", .{});
    }

    var labels: std.ArrayList([]const u8) = .empty;

    for (entries) |who| {
        try labels.append(session.arena, try who_label(session, who, roles, people));
    }

    return std.mem.join(session.arena, ", ", labels.items) catch error.OutOfMemory;
}

fn label_in(items: []const Item, value: []const u8) []const u8 {
    std.debug.assert(value.len > 0);

    for (items) |item| {
        if (std.mem.eql(u8, item.value, value)) {
            return item.label;
        }
    }

    return value;
}

fn label_of(statuses: []const Listed, id: []const u8) []const u8 {
    std.debug.assert(id.len > 0);

    for (statuses) |status| {
        if (std.mem.eql(u8, status.id, id)) {
            return status.label;
        }
    }

    return id;
}

fn statuses_of(
    arena: std.mem.Allocator,
    known: access_operations.Statuses.Out,
) Error![]const views.RecordAccess.StatusesItem {
    std.debug.assert(known.statuses.len > 0);

    var items: std.ArrayList(views.RecordAccess.StatusesItem) = .empty;

    for (known.statuses) |status| {
        try items.append(arena, .{
            .value = status.id,
            .label = status.label,
        });
    }

    return items.items;
}

fn moves_of(
    arena: std.mem.Allocator,
    known: access_operations.Statuses.Out,
    from: []const u8,
) Error![]const views.RecordAccess.MovesItem {
    std.debug.assert(from.len > 0);

    var items: std.ArrayList(views.RecordAccess.MovesItem) = .empty;

    for (known.transitions) |transition| {
        if (std.mem.eql(u8, transition.from, from)) {
            try items.append(arena, .{
                .to = transition.to,
                .label = transition.label,
            });
        }
    }

    return items.items;
}
