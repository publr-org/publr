//! One file of the media folder taken into the library, and what `media sync` reads around
//! it: the other media types' areas, the files the library knows, the files gone.

const std = @import("std");
const tags = @import("../tags.zig");
const sdk = @import("../../../sdk.zig");
const model = @import("../../../model.zig");
const store = @import("../../../store.zig");
const files_module = @import("../../../lib/files.zig");
const ids = @import("../../../lib/id.zig");
const term = @import("../../term.zig");
const library = @import("../library.zig");
const upload = @import("../upload.zig");
const Json = @import("../../../publr/operation.zig").Json;

const Ctx = sdk.Ctx;
const Error = sdk.Error;
const media = model.media;
const dropped = files_module.dropped;

const kept_page: u32 = 500;
const folder_name_len_max: u32 = 64;

/// The handles of the media types other than the library: each keeps its files under a
/// directory of its name, which no one puts files into by hand.
pub fn areas_of(ctx: *Ctx) Error![]const []const u8 {
    std.debug.assert(ctx.now_ms >= 0);

    const briefs = try store.content_types.list_briefs(ctx.db, ctx.arena);
    var areas: std.ArrayList([]const u8) = .empty;

    for (briefs) |brief| {
        if (brief.kind == .media and !media.is_library(brief.handle)) {
            try areas.append(ctx.arena, brief.handle);
        }
    }

    return areas.items;
}

pub fn in_area(areas: []const []const u8, path: []const u8) bool {
    std.debug.assert(path.len > 0);

    const slash = std.mem.indexOfScalar(u8, path, '/') orelse return false;

    for (areas) |area| {
        if (std.mem.eql(u8, area, path[0..slash])) {
            return true;
        }
    }

    return false;
}

pub fn known(ctx: *Ctx, path: []const u8) Error!bool {
    std.debug.assert(path.len > 0);

    if (path.len > 256) {
        return false;
    }

    return try store.media.by_key(ctx.db, ctx.arena, path) != null;
}

/// Why a file is left out before its bytes are read, if it is.
pub fn reason_of(found: dropped.Found) ?[]const u8 {
    std.debug.assert(found.path.len > 0);

    const slash = std.mem.lastIndexOfScalar(u8, found.path, '/');
    const filename = if (slash) |index| found.path[index + 1 ..] else found.path;

    if (media.kind_of(filename) == null) {
        return "not a type the library takes";
    }

    if (!media.valid_filename(filename)) {
        return "a name the library cannot keep";
    }

    if (found.size == 0) {
        return "empty";
    }

    if (found.size > files_module.bytes_max) {
        return "larger than " ++ files_module.bytes_max_text;
    }

    return null;
}

/// Adds the file, kept where it lies when its path can be a key; or why it was left out.
/// A check reads and checks it the same way, and stops there. Its bytes are read outside
/// the request's memory and given back before it answers.
pub fn take(
    ctx: *Ctx,
    disk: *files_module.Disk,
    path: []const u8,
    folders: *Folders,
    check: bool,
) Error!?[]const u8 {
    std.debug.assert(path.len > 0);
    std.debug.assert(ctx.db.transaction_depth >= 1);

    const limit = files_module.bytes_max;
    const bytes = dropped.read(disk, library.file_allocator, path, limit) catch |err| {
        switch (err) {
            error.NotFound => return "gone before it was read",
            error.TooLarge => return "larger than " ++ files_module.bytes_max_text,
            else => return library.fail(err),
        }
    };
    defer library.file_allocator.free(bytes);

    var directories: [media.folder_depth_max][]const u8 = undefined;
    const placed = media.placed_of(&directories, path);

    if (!media.matches(media.kind_of(placed.filename).?, bytes)) {
        return "its contents are not what its extension says";
    }

    const kept = upload.checked(ctx, placed.filename, bytes) catch |err| switch (err) {
        error.Invalid => return "an SVG that could not be cleaned",
        else => return err,
    };

    if (check) {
        return null;
    }

    try keep(ctx, disk, path, placed, kept, bytes, try folders.of(ctx, placed.folders));

    return null;
}

fn keep(
    ctx: *Ctx,
    disk: *files_module.Disk,
    path: []const u8,
    placed: media.Placed,
    kept: []const u8,
    bytes: []const u8,
    folder: ?[]const u8,
) Error!void {
    std.debug.assert(kept.len > 0);
    std.debug.assert(path.len > 0);

    const cleaned = !std.mem.eql(u8, kept, bytes);
    const key = if (files_module.valid_key(path) and !cleaned) path else try key_of(ctx, placed);

    if (cleaned) {
        const stored: files_module.Files = .{
            .disk = disk,
        };

        stored.write(.files, key, kept) catch |err| return library.fail(err);
        dropped.remove(disk, path);
    } else {
        dropped.adopt(disk, path, key) catch |err| return library.fail(err);
    }

    _ = try upload.added(ctx, .{
        .filename = placed.filename,
        .key = key,
        .bytes = kept,
        .folder = folder,
        .unreviewed = true,
    });
}

fn key_of(ctx: *Ctx, placed: media.Placed) Error![]const u8 {
    std.debug.assert(placed.filename.len > 0);

    var random_hex: [ids.len]u8 = undefined;
    var buffer: [files_module.key_len_max]u8 = undefined;
    const random = ids.random(ctx.io, &random_hex)[0..media.random_len];

    const key = media.key_of(&buffer, media.type_handle, ctx.now_ms, placed.filename, random);

    return ctx.arena.dupe(u8, key);
}

/// The library's folders by name and parent, made on the way when a directory names one
/// that is not there yet.
pub const Folders = struct {
    /// Where what outlives one file is kept: the request's own memory, not a file's.
    kept: std.mem.Allocator,
    /// The folders taxonomy's id, read the first time a folder is looked for.
    taxonomy: []const u8 = "",

    fn of(folders: *Folders, ctx: *Ctx, names: []const []const u8) Error!?[]const u8 {
        std.debug.assert(names.len <= media.folder_depth_max);

        if (names.len == 0) {
            return null;
        }

        if (folders.taxonomy.len == 0) {
            const id = try tags.taxonomy_id(ctx, media.folders_handle);

            folders.taxonomy = try folders.kept.dupe(u8, id);
        }

        var parent: ?[]const u8 = null;

        for (names) |raw| {
            const wanted = std.mem.trim(u8, raw, " ");

            if (wanted.len == 0 or wanted.len > folder_name_len_max) {
                break;
            }

            const under: store.terms.Under = if (parent) |id| .{
                .parent = id,
            } else .root;
            const found = try store.terms.find_named(
                ctx.db,
                ctx.arena,
                folders.taxonomy,
                under,
                wanted,
            );

            parent = found orelse try made(ctx, wanted, parent);
        }

        return parent;
    }

    fn made(ctx: *Ctx, wanted: []const u8, parent: ?[]const u8) Error![]const u8 {
        std.debug.assert(wanted.len > 0 and wanted.len <= folder_name_len_max);

        const created = try term.published(ctx, .{
            .taxonomy = media.folders_handle,
            .document = try Json.document(ctx.arena, .{
                .name = wanted,
            }),
            .parent = parent,
        });

        std.debug.assert(created.id.len > 0);

        return created.id;
    }
};

/// How many of the library's files are gone from the folder, each marked so unless only
/// checking. Each page is read into the scratch and given back.
pub fn missing_of(ctx: *Ctx, disk: *files_module.Disk, check: bool) Error!u32 {
    std.debug.assert(kept_page > 0);
    std.debug.assert(ctx.db.transaction_depth >= 1);

    const scratch = try ctx.scratch();
    var missing: u32 = 0;
    var after_buffer: [256]u8 = undefined;
    var after: []const u8 = "";
    var pages: u32 = 0;

    // Bounded: every page moves past at least one record, and records are fewer than this.
    while (pages < 1 << 20) : (pages += 1) {
        const begun = scratch.mark();
        defer scratch.rewind(begun);

        const page = try store.media.kept_after(ctx.db, scratch.allocator(), after, kept_page);

        for (page) |kept| {
            const gone = !files_module.valid_key(kept.storage_key) or
                !dropped.exists(disk, kept.storage_key);

            missing += @intFromBool(gone);

            if (gone != kept.missing and !check) {
                try store.media.set_missing(ctx.db, kept.record, gone);
            }
        }

        if (page.len < kept_page) {
            break;
        }

        const last = page[page.len - 1].record;

        if (last.len > after_buffer.len) {
            return error.Invalid;
        }

        @memcpy(after_buffer[0..last.len], last);
        after = after_buffer[0..last.len];
    }

    return missing;
}
