//! `/admin/media/types/:handle`: a plugin's own files of one media type (a job board's CVs),
//! which the library leaves out. Each file the site can open, staff open; a file sealed on
//! its sender's device shows only that it is there.
const std = @import("std");
const admin = @import("../admin.zig");
const store = @import("../../store.zig");
const time = @import("../../lib/time.zig");
const model = @import("../../model.zig");
const media_base = @import("../../sdk/media_base.zig");
const library = @import("../../operations/media/library.zig");
const registry = @import("../../server/registry.zig");
const media_operations = @import("../../operations/media.zig");
const media_fields = @import("fields/media.zig");

const views = admin.views;
const Error = admin.Error;
const print = std.fmt.allocPrint;

pub const routes_count: u32 = 2;

pub fn register(router: anytype) void {
    std.debug.assert(router.routes_len > 0);

    router.get("/admin/media/types/:handle", &show);
    router.get("/admin/media/types/:handle/:id", &file_page);
}

/// Where a file of a plugin's media type opens; null for the library's own files, which
/// open in the library.
pub fn file_href(session: *admin.Session, id: []const u8) Error!?[]const u8 {
    std.debug.assert(session.signed_in());
    std.debug.assert(id.len > 0);

    var reading = session.ctx;
    const def = library.type_of_record(&reading, id) catch return null;

    if (def.kind != .media or model.media.is_library(def.handle)) {
        return null;
    }

    return try print(session.arena, "/admin/media/types/{s}/{s}", .{ def.handle, id });
}

/// One file of a plugin's media type, shown as a file.
fn file_page(request: *admin.Request, response: *admin.Response, ctx: *admin.Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const handle = request.param("handle") orelse "";
    const id = request.param("id") orelse "";
    const back = try print(session.arena, "/admin/media/types/{s}", .{handle});
    const kind = library.media_type(&session.ctx, handle) catch |err| {
        return admin.fail(&session, err, "/admin/media");
    };
    const def = kind.def;
    const in_type = library.type_of_record(&session.ctx, id) catch |err| {
        return admin.fail(&session, err, back);
    };

    if (!std.mem.eql(u8, in_type.handle, def.handle)) {
        return admin.fail(&session, error.NotFound, back);
    }

    const got = registry.SDK.dispatch(&session.ctx, media_operations.Get, .{
        .id = id,
    }) catch |err| {
        return admin.fail(&session, err, back);
    };
    const file = try media_fields.file_of(session.arena, got.media);
    const row = store.media.get(session.ctx.db, session.arena, id) catch |err| {
        return admin.fail(&session, err, back);
    } orelse return admin.fail(&session, error.NotFound, back);
    const kept = if (def.vault) |into| switch (into.encrypted) {
        .at_rest => "Encrypted at rest: sealed on the server's disk and in its backups",
        .end_to_end => "End to end: sealed by the sender before it is sent; only they hold the key",
    } else "In clear";
    const facts: []const views.MediaTypeFile.Facts_listItem = &.{
        .{
            .label = try session.declared("Type"),
            .value = try session.declared(def.name),
        },
        .{
            .label = try session.declared("Kept"),
            .value = try session.declared(kept),
        },
        .{
            .label = try session.declared("Size"),
            .value = try size_of(session.arena, row.size),
        },
        .{
            .label = try session.declared("Sent"),
            .value = time.datetime_text(session.arena, session.local_ms(row.created_at)) catch "",
        },
        .{
            .label = try session.declared("Sender"),
            .value = try sender_of(&session, row.sender),
        },
    };

    const item = got.media;
    const files_page = @import("media/file.zig");
    const gallery = @import("media.zig");
    const listed = registry.SDK.dispatch(&session.ctx, media_operations.List, .{
        .type = def.handle,
        .limit = 1,
    }) catch |err| {
        return admin.fail(&session, err, back);
    };
    const View = views.MediaTypeFile;
    const opened_image = file.image and !file.sealed;

    try admin.screen(&session, .ok, views.MediaTypeFile, .{
        .id = id,
        .title = if (file.sealed) try session.declared("Sealed file") else row.filename,
        .line = if (file.sealed) file.facts else try print(session.arena, "{s} · {s}", .{
            row.filename,
            file.facts,
        }),
        .type = def.handle,
        .files_at = try print(session.arena, "/admin/media/types/{s}/", .{def.handle}),
        .url = file.url,
        .sealed = file.sealed,
        .preview = if (opened_image) try files_page.preview_of(session.arena, item) else file.url,
        .image = opened_image,
        .shown = if (file.sealed) .other else shown_as(View.Shown, files_page.shown_of(item)),
        .kind = file.kind,
        .facts_list = facts,
        .file_types = try sidebar_of(views.MediaTypeFile.File_typesItem, &session, def.handle),
        .all = @floatFromInt(listed.all),
        .time_zone = session.zone.name,
        .periods = try gallery.periods_of(View.PeriodsItem, session.arena, listed.periods),
        .years = try gallery.years_of(View.YearsItem, &session, .{}, listed.periods),
        .months = try gallery.months_of(View.MonthsItem, &session, .{}, listed.periods),
    }, .{});
}

/// Each plugin media type for the Media page's sidebar, with how many of its files the person
/// may see: a type kept to roles they do not hold is left out, as a menu of records leaves it.
pub fn sidebar_of(
    comptime Item: type,
    session: *admin.Session,
    shown: []const u8,
) Error![]const Item {
    std.debug.assert(session.signed_in());
    std.debug.assert(model.media.type_handle.len > 0);

    const db = session.ctx.db;
    const rows = store.media.own_types(db, session.arena, model.media.type_handle) catch {
        return &.{};
    };
    var items: std.ArrayList(Item) = .empty;

    for (rows) |row| {
        // Dropped error: a type whose files cannot be listed for this person is left out.
        const listed = registry.SDK.dispatch(&session.ctx, media_operations.List, .{
            .type = row.handle,
            .limit = 1,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };

        items.append(session.arena, .{
            .label = try session.declared(row.name),
            .href = try print(session.arena, "/admin/media/types/{s}", .{row.handle}),
            .count = @floatFromInt(listed.all),
            .current = std.mem.eql(u8, row.handle, shown),
        }) catch return error.OutOfMemory;
    }

    return items.items;
}

fn show(request: *admin.Request, response: *admin.Response, ctx: *admin.Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    const handle = request.param("handle") orelse "";

    if (std.mem.eql(u8, handle, model.media.type_handle)) {
        return response.redirect(.see_other, "/admin/media");
    }

    return @import("media.zig").gallery(request, response, ctx, handle);
}

/// How a file is shown, as one page's own enum says it to another's.
fn shown_as(comptime Shown: type, shown: anytype) Shown {
    std.debug.assert(@typeInfo(Shown) == .@"enum");
    std.debug.assert(@tagName(shown).len > 0);

    return std.meta.stringToEnum(Shown, @tagName(shown)).?;
}

fn sender_of(session: *admin.Session, id: []const u8) Error![]const u8 {
    std.debug.assert(session.signed_in());
    std.debug.assert(id.len <= 128);

    if (id.len == 0) {
        return session.declared("A visitor");
    }

    const found = store.users.find_by_id(session.ctx.db, session.arena, id) catch null;

    return if (found) |account| account.user.email else id;
}

fn size_of(arena: std.mem.Allocator, bytes: i64) Error![]const u8 {
    std.debug.assert(bytes >= 0);
    std.debug.assert(bytes < 1 << 50);

    if (bytes >= 1 << 20) {
        const tenths = @divTrunc(bytes * 10, 1 << 20);

        return print(arena, "{d}.{d} MB", .{ @divTrunc(tenths, 10), @mod(tenths, 10) });
    }

    return print(arena, "{d} KB", .{@max(1, @divTrunc(bytes + 1023, 1024))});
}
