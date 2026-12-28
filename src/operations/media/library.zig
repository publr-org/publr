//! What the media operations share: the type and taxonomies the library stands on, made
//! when a database opens; a file as the operations answer with it; reading and writing a
//! file's record.

const std = @import("std");
const sdk = @import("../../sdk.zig");
const public = @import("../../publr/operations/media/library.zig");
const model = @import("../../model.zig");
const store = @import("../../store.zig");
const registry = @import("../../server/registry.zig");
const files_module = @import("../../lib/files.zig");
const plugin_types = @import("../../sdk/plugin/types.zig");
const taxonomy = @import("../taxonomy.zig");
const content_types = @import("../content_type.zig");
const record = @import("../record.zig");
const Changes = @import("edit.zig").Changes;

const Ctx = sdk.Ctx;
const Error = sdk.Error;
const media = model.media;

pub const Item = public.Item;

pub const example_item = public.example_item;

/// The bytes of a whole file are held outside the request's arena, which is a few MiB.
pub const file_allocator = std.heap.page_allocator;

/// The `media` type and the two taxonomies that file its records, made or brought up to
/// date as the system whenever a database opens.
pub fn bootstrap(ctx: *Ctx) Error!void {
    std.debug.assert(ctx.caller == .system);
    std.debug.assert(ctx.db.transaction_depth == 0);

    try ensure_taxonomy(ctx, media.folders_handle, media.folders_definition);
    try ensure_taxonomy(ctx, media.tags_handle, media.tags_definition);

    try plugin_types.apply(ctx, &.{.{
        .owner = model.content_type.core_owner,
        .def = media.type_def,
    }});
}

/// The library's taxonomy of this handle, made from its definition when it is missing.
fn ensure_taxonomy(ctx: *Ctx, handle: []const u8, definition: model.content_type.Def) Error!void {
    std.debug.assert(handle.len > 0);
    std.debug.assert(std.mem.eql(u8, definition.handle, handle));

    const found = store.taxonomies.get_by_handle(ctx.db, ctx.arena, handle) catch {
        return error.Unavailable;
    };

    if (found == null) {
        _ = try registry.SDK.dispatch(ctx, taxonomy.Create, .{
            .definition = definition,
        });
    }
}

/// The media type of this handle as the caller reaches it: `NotFound` when there is none or
/// the grant does not reach it, `Invalid` when its records are not files.
pub fn media_type_for(
    ctx: *Ctx,
    granted: *const sdk.Grant,
    handle: []const u8,
) Error!store.content_types.Row {
    std.debug.assert(granted.allows());
    std.debug.assert(ctx.now_ms >= 0);

    const row = try media_type(ctx, handle);

    if (!content_types.visible(granted, row.def)) {
        return error.NotFound;
    }

    return row;
}

/// The media type of this handle: `NotFound` when there is none, `Invalid` when its records
/// are not files.
pub fn media_type(ctx: *Ctx, handle: []const u8) Error!store.content_types.Row {
    std.debug.assert(ctx.now_ms >= 0);

    if (handle.len == 0 or handle.len > model.content_type.handle_len_max) {
        return error.Invalid;
    }

    const row = try content_types.find_raw(ctx, handle) orelse return error.NotFound;

    if (row.def.kind != .media) {
        return error.Invalid;
    }

    std.debug.assert(row.def.handle.len > 0);

    return row;
}

/// The media type a file's record is of.
pub fn type_of_record(ctx: *Ctx, record_id: []const u8) Error!model.content_type.Def {
    std.debug.assert(record_id.len > 0);
    std.debug.assert(ctx.now_ms >= 0);

    const type_id = try store.media.type_id_of(ctx.db, ctx.arena, record_id) orelse {
        return error.NotFound;
    };
    const row = try content_types.find_raw(ctx, type_id) orelse return error.NotFound;

    return row.def;
}

/// Whether a media type takes a file of this family: any the library takes when it names
/// none.
pub fn takes(def: model.content_type.Def, family: []const u8) bool {
    std.debug.assert(def.kind == .media);
    std.debug.assert(family.len > 0);

    // A sealed file goes only where only its holder's device opens it, and only it does.
    const on_device = def.vault != null and def.vault.?.encrypted == .end_to_end;

    if (on_device or std.mem.eql(u8, family, media.sealed_family)) {
        return on_device and std.mem.eql(u8, family, media.sealed_family);
    }

    if (def.families.len == 0) {
        return true;
    }

    for (def.families) |taken| {
        if (std.mem.eql(u8, taken, family)) {
            return true;
        }
    }

    return false;
}

/// A file of a Private media type stays private; the library's files are each their own.
pub fn may_be_public(ctx: *Ctx, record_id: []const u8) Error!void {
    std.debug.assert(record_id.len > 0);
    std.debug.assert(ctx.now_ms >= 0);

    const handle = try store.media.type_of(ctx.db, ctx.arena, record_id) orelse {
        return error.NotFound;
    };

    if (media.is_library(handle)) {
        return;
    }

    if (!(try media_type(ctx, handle)).def.public) {
        return ctx.fail(private_type);
    }
}

const private_type: sdk.operation.Failure = .{
    .name = "PrivateType",
    .status = 422,
    .message = "A file of a Private media type is private",
};

pub fn files_of(ctx: *const Ctx) Error!files_module.Files {
    std.debug.assert(ctx.now_ms >= 0);

    const found = ctx.files orelse return error.Unavailable;

    std.debug.assert(found.caches() or found == .deferred);

    return found;
}

/// A store failure as an operation's: a file the browser's worker has yet to hand over is
/// `Unavailable` (the request runs again with it), a bad key `Invalid`.
pub fn fail(err: files_module.Error) Error {
    std.debug.assert(@intFromError(err) != 0);

    return switch (err) {
        error.NotFound => error.NotFound,
        error.Needed, error.Storage => error.Unavailable,
        error.OutOfOrder => error.Conflict,
        error.TooLarge, error.InvalidKey => error.Invalid,
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// The file as the library lists it, served at `url` (`media_base.url`).
pub fn item_of(row: anytype, title: []const u8, url: []const u8) Item {
    std.debug.assert(row.size >= 0);
    std.debug.assert(std.mem.endsWith(u8, url, row.storage_key));

    const kind = media.kind_of(row.filename);

    return .{
        .id = row.record,
        .title = title,
        .filename = row.filename,
        .mime_type = row.mime_type,
        .family = if (kind) |known| known.family else "document",
        .size = @intCast(row.size),
        .width = if (row.width) |width| @intCast(width) else null,
        .height = if (row.height) |height| @intCast(height) else null,
        .key = row.storage_key,
        .url = url,
        .private = row.private,
        .created_at = row.created_at,
        .unreviewed = row.unreviewed,
        .missing = row.missing,
        .pending = row.pending and !row.missing,
    };
}

/// A file's record as the library reads it: what people wrote, and where it is filed.
pub const Written = struct {
    title: []const u8 = "",
    alt: []const u8 = "",
    caption: []const u8 = "",
    credit: []const u8 = "",
    focal_x: ?i64 = null,
    focal_y: ?i64 = null,
    media_folders: ?[]const u8 = null,
    media_tags: []const []const u8 = &.{},
};

pub fn written_of(ctx: *Ctx, id: []const u8) Error!Written {
    std.debug.assert(id.len > 0);
    std.debug.assert(ctx.now_ms >= 0);

    const got = try registry.SDK.dispatch(ctx, record.Get, .{
        .id = id,
    });
    const parsed = got.document.as(Written, ctx.arena) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
    };

    return parsed;
}

/// Writes the fields given and publishes them: the library's records are never drafts.
/// Someone changing a file has looked at it: it leaves the unreviewed ones.
pub fn save(ctx: *Ctx, id: []const u8, changes: Changes) Error!void {
    std.debug.assert(id.len > 0);
    std.debug.assert(ctx.db.transaction_depth >= 1);

    const saved = try registry.SDK.dispatch(ctx, record.Save, .{
        .id = id,
        .document = try changes.document(ctx.arena),
    });

    if (saved.changed) {
        _ = try registry.SDK.dispatch(ctx, record.Publish, .{
            .id = id,
        });
    }

    try store.media.reviewed(ctx.db, &.{id});
}

/// The file's row, or `NotFound`: one only the library writes, so a record of the type
/// without one is not a file.
/// Whether the grant keeps private files out of reach: a plugin's `media.read` without
/// `.private`.
pub fn public_only(granted: *const sdk.Grant) bool {
    std.debug.assert(granted.allows());

    return granted.record_filter.flags.public_types_only;
}

pub fn row_of(ctx: *Ctx, id: []const u8) Error!store.media.Row {
    std.debug.assert(ctx.now_ms >= 0);

    if (id.len == 0 or id.len > 64) {
        return error.Invalid;
    }

    const found = try store.media.get(ctx.db, ctx.arena, id) orelse return error.NotFound;

    std.debug.assert(found.size >= 0);

    return found;
}

/// The row of the file `id`, when the caller reaches its type (`reaches`).
pub fn row_for(ctx: *Ctx, granted: *const sdk.Grant, id: []const u8) Error!store.media.Row {
    std.debug.assert(granted.allows());

    const row = try row_of(ctx, id);

    if (!reaches(granted, try type_of_record(ctx, row.record))) {
        return error.NotFound;
    }

    return row;
}

/// Whether the caller holds one of the roles a Private type keeps its records to; an
/// administrator and Publr itself always do, and so does anyone for a type that names none.
pub fn reaches(granted: *const sdk.Grant, def: model.content_type.Def) bool {
    std.debug.assert(granted.allows());
    std.debug.assert(def.handle.len > 0);

    return def.public or granted.reaches_roles(def.roles);
}
