//! One piece of a plugin's data, browsed: its records, terms, internal records or the
//! accounts holding its role, 50 a page, read only. A record opens in the Content editor, a
//! term in its own, an account on its user page; internal records have no editor.
const std = @import("std");
const admin = @import("../../admin.zig");
const registry = @import("../../../server/registry.zig");
const plugin_operations = @import("../../../operations/plugin.zig");
const record_operations = @import("../../../operations/record.zig");
const term_operations = @import("../../../operations/term.zig");
const user_operations = @import("../../../operations/user.zig");
const internal_operations = @import("../../../operations/internal.zig");
const status_operations = @import("../../../operations/status.zig");
const activity_page = @import("../activity.zig");
const pager = @import("../pager.zig");
const head = @import("head.zig");

const Request = admin.Request;
const Response = admin.Response;
const Context = admin.Context;
const Error = admin.Error;
const Session = admin.Session;
const Page = admin.views.PluginManageDataBrowse;
const Row = Page.RowsItem;
const Piece = plugin_operations.Piece;

const back = head.back;
const page_size: u32 = 50;

pub const routes_count: u32 = 1;

pub fn register(router: anytype) void {
    std.debug.assert(router.routes_len > 0);

    router.get(back ++ "/:name/data/:piece", &show);
}

/// Where a piece's entries are listed: empty for a field group (it holds no entries of its
/// own) and for a piece in the trash.
pub fn href_of(session: *const Session, plugin: []const u8, piece: Piece) Error![]const u8 {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(piece.key.len > 0);

    if (piece.kind == .fields or piece.trash.len > 0) {
        return "";
    }

    const rest = try std.fmt.allocPrint(session.arena, "/data/{s}", .{piece.key});

    return head.href(session, plugin, rest);
}

/// A page of what one piece holds, as rows.
const Listed = struct {
    rows: []const Row,
    total: u32,
};

fn show(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);

    var session = try admin.require(request, response, ctx) orelse return;
    const name = try admin.param(&session, "name", back) orelse return;
    const key = try admin.param(&session, "piece", back) orelse return;
    const detail = try head.detail_of(&session, name) orelse return;
    const read = registry.SDK.dispatch(&session.ctx, plugin_operations.Data, .{
        .name = detail.name,
    }) catch |err| return admin.fail(&session, err, back);
    const piece = browsable(read.pieces, key) orelse {
        return admin.fail(&session, error.NotFound, back);
    };
    const page = pager.page_of(&session, page_size);
    const listed = rows_of(&session, detail.name, piece, page) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return admin.fail(&session, err, back),
    };
    const own = try href_of(&session, detail.name, piece);
    const shown: u32 = @intCast(listed.rows.len);
    const total = @max(listed.total, page.offset() + shown);
    const Size = Page.SizesItem;
    const links = try pager.bar(Size, Page.Page_optionsItem, &session, own, page, shown, total);

    try admin.screen(&session, .ok, Page, .{
        .head = try head.of(Page.Head, &session, detail, .none),
        .kept = try head.kept_of([]Page.KeptItem, &session, detail.name),
        .label = piece.label,
        .detail = try head.detail_of_piece(&session, piece),
        .data_href = try head.href(&session, detail.name, "/data"),
        .rows = listed.rows,
        .range = links.range,
        .page = links.page,
        .pages = links.pages,
        .page_href = links.page_href,
        .page_options = links.page_options,
        .sizes = links.sizes,
    }, .{});
}

/// The piece the address names, when it has entries to list.
fn browsable(pieces: []const Piece, key: []const u8) ?Piece {
    std.debug.assert(key.len > 0);
    std.debug.assert(pieces.len <= @import("../../../operations/plugin/data.zig").pieces_max);

    for (pieces) |piece| {
        if (std.mem.eql(u8, piece.key, key)) {
            return if (piece.kind == .fields or piece.trash.len > 0) null else piece;
        }
    }

    return null;
}

fn rows_of(session: *Session, plugin: []const u8, piece: Piece, page: pager.Page) anyerror!Listed {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(piece.kind != .fields);

    const colon = std.mem.indexOfScalar(u8, piece.key, ':') orelse return error.NotFound;
    const handle = piece.key[colon + 1 ..];

    return switch (piece.kind) {
        .type => records(session, handle, page),
        .taxonomy => terms(session, handle, page, piece.count),
        .internal => internal(session, plugin, handle, page, piece.count),
        .role => holders(session, handle, page),
        .fields => error.NotFound,
    };
}

fn records(session: *Session, handle: []const u8, page: pager.Page) anyerror!Listed {
    std.debug.assert(handle.len > 0);
    std.debug.assert(session.signed_in());

    const listed = try registry.SDK.dispatch(&session.ctx, record_operations.List, .{
        .type = handle,
        .limit = page.size,
        .offset = page.offset(),
        .count = true,
    });
    const known = try status_operations.known(&session.ctx);
    const rows = try session.arena.alloc(Row, listed.records.len);

    for (listed.records, rows) |item, *row| {
        row.* = .{
            .title = item.title,
            .href = try std.fmt.allocPrint(session.arena, "/admin/content/{s}", .{item.id}),
            .status = try status_label(session, known, item.status),
            .changed = try changed_of(session, item.updated_at),
        };
    }

    return .{
        .rows = rows,
        .total = listed.total orelse @intCast(rows.len),
    };
}

fn terms(session: *Session, handle: []const u8, page: pager.Page, count: u32) anyerror!Listed {
    std.debug.assert(handle.len > 0);
    std.debug.assert(session.signed_in());

    const listed = try registry.SDK.dispatch(&session.ctx, term_operations.List, .{
        .taxonomy = handle,
        .limit = page.size,
        .offset = page.offset(),
    });
    const known = try status_operations.known(&session.ctx);
    const rows = try session.arena.alloc(Row, listed.terms.len);

    for (listed.terms, rows) |item, *row| {
        row.* = .{
            .title = item.title,
            .href = try std.fmt.allocPrint(session.arena, "/admin/terms/{s}", .{item.id}),
            .status = try status_label(session, known, item.status),
            .changed = try changed_of(session, item.updated_at),
        };
    }

    return .{
        .rows = rows,
        .total = count,
    };
}

fn internal(
    session: *Session,
    plugin: []const u8,
    kind: []const u8,
    page: pager.Page,
    count: u32,
) anyerror!Listed {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(kind.len > 0);

    const listed = try registry.SDK.dispatch(&session.ctx, internal_operations.Find, .{
        .plugin = plugin,
        .kind = kind,
        .limit = page.size,
        .offset = page.offset(),
    });
    const rows = try session.arena.alloc(Row, listed.records.len);

    for (listed.records, rows) |item, *row| {
        row.* = .{
            .title = try title_of_document(session.arena, item.document.text, item.id),
            .href = "",
            .status = "",
            .changed = try changed_of(session, item.updated_at),
        };
    }

    return .{
        .rows = rows,
        .total = count,
    };
}

/// The accounts holding the role, staff or not; an account has no time it last changed.
fn holders(session: *Session, role: []const u8, page: pager.Page) anyerror!Listed {
    std.debug.assert(role.len > 0);
    std.debug.assert(session.signed_in());

    const listed = try registry.SDK.dispatch(&session.ctx, user_operations.List, .{
        .role = role,
        .limit = page.size,
        .offset = page.offset(),
    });
    const rows = try session.arena.alloc(Row, listed.users.len);
    const active = try session.translated("Active", .{});
    const invited = try session.translated("Invited", .{});

    for (listed.users, rows) |user, *row| {
        const name = if (user.display_name.len > 0) user.display_name else user.email;

        row.* = .{
            .title = name,
            .href = try std.fmt.allocPrint(session.arena, "/admin/settings/users/{s}", .{
                user.id,
            }),
            .status = if (user.active) active else invited,
            .changed = "",
        };
    }

    return .{
        .rows = rows,
        .total = listed.total,
    };
}

/// A status as the person reads it: its declared label in their language, else its id.
fn status_label(session: *Session, known: anytype, id: []const u8) Error![]const u8 {
    std.debug.assert(id.len > 0);
    std.debug.assert(known.len > 0);

    const found = status_operations.find_in(known, id) orelse return id;

    return session.declared_named(found.id, found.label);
}

/// When it last changed, in the person's time zone: `YYYY-MM-DD HH:MM:SS`.
fn changed_of(session: *const Session, at_ms: i64) Error![]const u8 {
    std.debug.assert(session.signed_in());

    if (at_ms <= 0) {
        return "";
    }

    const when = try activity_page.when_of(session.arena, session.local_ms(at_ms));

    return std.fmt.allocPrint(session.arena, "{s} {s}", .{ when.date, when.time });
}

/// An internal record's own name: its document's `title`, else its `name`, else its id.
fn title_of_document(arena: std.mem.Allocator, text: []const u8, id: []const u8) Error![]const u8 {
    std.debug.assert(id.len > 0);

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| {
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Dropped error: a document that does not read is named by its id.
            else => return id,
        }
    };
    const object = switch (parsed) {
        .object => |object| object,
        else => return id,
    };

    for ([_][]const u8{ "title", "name" }) |field| {
        const value = object.get(field) orelse continue;

        if (value == .string and value.string.len > 0) {
            return value.string;
        }
    }

    return id;
}
