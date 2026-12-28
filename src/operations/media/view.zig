const std = @import("std");
const sdk = @import("../../sdk.zig");
const public = @import("../../publr/operations/media/view.zig");
const store = @import("../../store.zig");
const model = @import("../../model.zig");
const library = @import("library.zig");
const serve = @import("serve.zig");
const media_base = @import("../../sdk/media_base.zig");
const site_dimensions = @import("../dimensions.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;

pub const operations = [_]type{View};

pub const View = struct {
    pub const shape = public.View;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const open = shape.open;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.now_ms >= 0);

        if (in.id.len == 0 or in.id.len > 64) {
            return error.Invalid;
        }

        const row = try store.media.get(ctx.db, ctx.arena, in.id) orelse return error.NotFound;

        if (row.private and (ctx.caller == .anonymous or library.public_only(granted))) {
            return error.NotFound;
        }

        // A file of a type kept to roles, for someone without them: only when it opens to them.
        if (row.private and kept_from(ctx.caller, try library.type_of_record(ctx, row.record))) {
            const on_device = try serve.sealed_on_device(ctx, row);

            if (!try serve.open_to(ctx, row, "", on_device)) {
                return error.NotFound;
            }
        }

        // The row and two words of its record, nothing more: a page may show dozens of
        // files within its render's memory.
        const url = try media_base.url(ctx, row.storage_key);
        const dot = std.mem.lastIndexOfScalar(u8, row.filename, '.') orelse row.filename.len;
        const written = try words_of(ctx, row.record);

        return .{
            .id = row.record,
            .url = url,
            .key = row.storage_key,
            .alt = written.alt orelse written.main_alt orelse "",
            .title = written.title orelse written.main_title orelse row.filename[0..dot],
            .mime_type = row.mime_type,
            .width = row.width,
            .height = row.height,
        };
    }
};

/// Whether the type names roles and the person holds none of them. Asked of who calls: anyone
/// may view, so the grant says nothing of roles.
fn kept_from(caller: sdk.Caller, def: model.content_type.Def) bool {
    std.debug.assert(def.handle.len > 0);

    if (def.public or def.roles.len == 0 or caller.roles() == null) {
        return false;
    }

    for (def.roles) |name| {
        if (caller.holds(name)) {
            return false;
        }
    }

    return true;
}

/// The file's title and alt text as its record holds them, in the page's language
/// (`ctx.address_code`), the main one for what that language leaves unwritten.
fn words_of(ctx: *Ctx, record_id: []const u8) Error!store.media.Words {
    std.debug.assert(record_id.len > 0);
    std.debug.assert(ctx.now_ms >= 0);

    const code = ctx.address_code;
    const keyed = code.len > 0;
    const title_key = if (keyed) try site_dimensions.key_in(ctx, "title", code) else "title";
    const alt_key = if (keyed) try site_dimensions.key_in(ctx, "alt", code) else "alt";

    return store.media.words(ctx.db, ctx.arena, record_id, title_key, alt_key);
}

test "a page shows a public file to anyone, a private one only to signed-in people" {
    const registry = @import("../../server/registry.zig");
    const upload = @import("upload.zig");
    const files_module = @import("../../lib/files.zig");
    const encode = @import("../../lib/image/encode.zig");
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    const root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);

    var disk = try files_module.Disk.open(std.testing.io, root);
    defer disk.close();

    var system = harness.ctx(.system);
    system.files = .{
        .disk = &disk,
    };
    try registry.SDK.bootstrap(&system);

    const png = try encode.sample_png(std.testing.allocator, 8, 4);
    defer std.testing.allocator.free(png);

    try system.files.?.write(.incoming, "upload0002", png);

    const added = try registry.SDK.dispatch(&system, upload.Upload, .{
        .upload = "upload0002",
        .filename = "Pancakes.png",
    });
    var visitor = harness.ctx(.anonymous);
    const seen = try registry.SDK.dispatch(&visitor, View, .{
        .id = added.id,
    });

    try std.testing.expectEqualStrings(added.key, seen.key);
    try std.testing.expect(std.mem.startsWith(u8, seen.url, "/media/"));
    try std.testing.expectEqual(@as(?i64, 8), seen.width);
    try std.testing.expectEqualStrings("", seen.alt);

    // What is written about the file is what a page shows.
    _ = try registry.SDK.dispatch(&system, @import("edit.zig").Update, .{
        .id = added.id,
        .alt = "A stack of pancakes",
        .title = "Breakfast",
    });

    const described = try registry.SDK.dispatch(&visitor, View, .{
        .id = added.id,
    });

    try std.testing.expectEqualStrings("A stack of pancakes", described.alt);
    try std.testing.expectEqualStrings("Breakfast", described.title);

    try store.media.set_private(&harness.fixture.connection, added.id, true);
    try std.testing.expectError(error.NotFound, registry.SDK.dispatch(&visitor, View, .{
        .id = added.id,
    }));
    _ = try registry.SDK.dispatch(&system, View, .{
        .id = added.id,
    });
}
