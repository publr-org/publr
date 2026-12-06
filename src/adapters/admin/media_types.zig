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

const views = admin.views;
const Error = admin.Error;
const print = std.fmt.allocPrint;

pub const routes_count: u32 = 1;

pub fn register(router: anytype) void {
    std.debug.assert(router.routes_len > 0);

    router.get("/admin/media/types/:handle", &show);
}

/// Each plugin media type for the Media page's sidebar.
pub fn sidebar_of(session: *admin.Session) Error![]const views.Media.File_typesItem {
    std.debug.assert(session.signed_in());
    std.debug.assert(model.media.type_handle.len > 0);

    const db = session.ctx.db;
    const rows = store.media.own_types(db, session.arena, model.media.type_handle) catch {
        return &.{};
    };
    const items = try session.arena.alloc(views.Media.File_typesItem, rows.len);

    for (rows, items) |row, *item| {
        item.* = .{
            .label = try session.declared(row.name),
            .href = try print(session.arena, "/admin/media/types/{s}", .{row.handle}),
            .count = @floatFromInt(row.count),
        };
    }

    return items;
}

fn show(request: *admin.Request, response: *admin.Response, ctx: *admin.Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const handle = request.param("handle") orelse "";
    const kind = library.media_type(&session.ctx, handle) catch |err| {
        return admin.fail(&session, err, "/admin/media");
    };

    if (std.mem.eql(u8, handle, model.media.type_handle)) {
        return response.redirect(.see_other, "/admin/media");
    }

    const def = kind.def;
    const arena = session.arena;
    const rows = store.media.of_type(session.ctx.db, arena, kind.id) catch |err| {
        return admin.fail(&session, err, "/admin/media");
    };
    const files = try arena.alloc(views.MediaTypeFiles.FilesItem, rows.len);
    const end_to_end = def.vault != null and def.vault.?.encrypted == .end_to_end;

    for (rows, files) |row, *file| {
        file.* = .{
            .name = if (end_to_end) try session.declared("Sealed file") else row.filename,
            .size = try size_of(arena, row.size),
            .sent = time.datetime_text(arena, session.local_ms(row.created_at)) catch "",
            .sender = try sender_of(&session, row.sender),
            .open_href = if (end_to_end) "" else try open_of(&session, row.storage_key),
            .record_href = try print(arena, "/admin/content/{s}", .{row.record}),
        };
    }

    const sealing = if (def.vault) |into| switch (into.encrypted) {
        .at_rest => "Encrypted at rest",
        .end_to_end => "End to end",
    } else "";
    const note = if (def.vault) |into| switch (into.encrypted) {
        .at_rest => "Sealed on the server's disk and in its backups; staff open each file here.",
        .end_to_end => "Sealed in each sender's browser before it was sent. Only their key " ++
            "opens a file; nobody at this site can, staff included.",
    } else "";

    try admin.screen(&session, .ok, views.MediaTypeFiles, .{
        .title = try session.declared(def.name),
        .description = try session.declared(def.description),
        .sealing = if (sealing.len > 0) try session.declared(sealing) else "",
        .sealing_note = if (note.len > 0) try session.declared(note) else "",
        .files = files,
    }, .{});
}

/// Where staff open a file; empty when its address cannot be made.
fn open_of(session: *admin.Session, key: []const u8) Error![]const u8 {
    std.debug.assert(session.signed_in());
    std.debug.assert(key.len > 0);

    return media_base.url(&session.ctx, key) catch "";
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
