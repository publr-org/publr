const std = @import("std");
const tags = @import("tags.zig");
const sdk = @import("../../sdk.zig");
const public = @import("../../publr/operations/media/serve.zig");
const store = @import("../../store.zig");
const registry = @import("../../server/registry.zig");
const model = @import("../../model.zig");
const term = @import("../term.zig");
const library = @import("library.zig");
const edit = @import("edit.zig");
const access_read = @import("../access/read.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;

pub const File = struct {
    pub const shape = public.File;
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

        if (in.key.len == 0 or in.key.len > 256) {
            return error.Invalid;
        }

        const row = try store.media.by_key(ctx.db, ctx.arena, in.key) orelse return error.NotFound;

        if (row.pending or row.hash.len == 0) {
            return error.NotFound;
        }

        const on_device = try sealed_on_device(ctx, row);

        if (!try open_to(ctx, row, in.holder, on_device)) {
            return error.NotFound;
        }

        const focal = try store.media.focal(ctx.db, ctx.arena, row.record);
        const anyone = try access_read.file_open_to_anyone(ctx, row.record);

        return .{
            .id = row.record,
            .filename = row.filename,
            .mime_type = row.mime_type,
            .size = @intCast(row.size),
            .private = !anyone,
            .hash = row.hash,
            .focal_x = @intCast(std.math.clamp(focal.across orelse 50, 0, 100)),
            .focal_y = @intCast(std.math.clamp(focal.down orelse 50, 0, 100)),
            .vault = row.vault,
            .on_device = on_device,
        };
    }
};

/// Whether only the holder's device opens the file: its type's vault opens there.
pub fn sealed_on_device(ctx: *Ctx, row: store.media.Row) Error!bool {
    std.debug.assert(row.record.len > 0);
    std.debug.assert(row.storage_key.len > 0);

    if (row.vault.len == 0) {
        return false;
    }

    const def = try library.type_of_record(ctx, row.record);
    const into = def.vault orelse return false;

    return into.encrypted == .end_to_end;
}

/// Whether the caller may download the file `id`: staff whose roles read the library do,
/// whatever access says, unless its type is kept to roles they do not hold; anyone else when
/// access opens the file to them.
pub fn open_to(ctx: *Ctx, row: store.media.Row, holder: []const u8, on_device: bool) Error!bool {
    std.debug.assert(row.record.len > 0);
    std.debug.assert(ctx.now_ms >= 0);

    const id = row.record;

    // Whoever has the key of a file sealed on its sender's device fetches it (sealed).
    if (on_device and holder.len > 0 and std.mem.eql(u8, holder, row.holder)) {
        return true;
    }

    const reader = access_read.reader_of(ctx.caller) orelse return true;

    if (row.sender.len > 0 and std.mem.eql(u8, reader.user_id, row.sender)) {
        return true;
    }

    if (reader.user_id.len > 0) {
        const staff = registry.SDK.authorize_request(ctx, .{
            .operation_name = "media.list",
            .kind = .read,
        }) catch |err| switch (err) {
            error.Denied => null,
            else => return err,
        };

        if (staff) |granted| {
            const all = granted.allows() and granted.reader == null and
                !library.public_only(&granted);

            if (all and library.reaches(&granted, try library.type_of_record(ctx, id))) {
                return true;
            }
        }
    }

    return access_read.file_opens(ctx, reader, id);
}

pub const example_folder_id = public.example_folder_id;

pub const FolderDelete = struct {
    pub const shape = public.FolderDelete;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.db.transaction_depth >= 1);

        if (in.folder.len == 0 or in.folder.len > 64) {
            return error.Invalid;
        }

        const folders = try tags.taxonomy_id(ctx, model.media.folders_handle);
        const folder = try store.terms.node(ctx.db, ctx.arena, folders, in.folder) orelse {
            return error.NotFound;
        };
        const parent = folder.parent_id orelse "";
        const moved = try move_up(ctx, folder.id, parent);

        _ = try registry.SDK.dispatch(ctx, term.Purge, .{
            .id = folder.id,
        });

        return .{
            .moved = moved,
        };
    }
};

/// Moved up in batches: a folder's own folders and files go to its parent, each move
/// taking one out of it, until none is left; how many moved.
fn move_up(ctx: *Ctx, folder: []const u8, parent: []const u8) Error!u32 {
    std.debug.assert(folder.len > 0);
    std.debug.assert(ctx.db.transaction_depth >= 1);

    const scratch = try ctx.scratch();
    var moved: u32 = 0;
    var progress: Progress = .{};

    while (true) {
        const begun = scratch.mark();
        defer scratch.rewind(begun);

        const children = try store.terms.child_ids(ctx.db, scratch.allocator(), folder, batch);

        try progress.past(children);

        for (children) |child| {
            _ = try registry.SDK.dispatch(ctx, term.Save, .{
                .id = child,
                .document = .example_of("{}"),
                .parent = parent,
            });
        }

        moved += @intCast(children.len);

        if (children.len < batch) {
            break;
        }
    }

    while (true) {
        const begun = scratch.mark();
        defer scratch.rewind(begun);

        const filed = try store.media.filed_in(ctx.db, scratch.allocator(), folder, batch);

        try progress.past(filed);

        for (filed) |record| {
            try library.save(ctx, record, edit.Changes{
                .folder = parent,
            });
        }

        moved += @intCast(filed.len);

        if (filed.len < batch) {
            return moved;
        }
    }
}

const batch: u32 = 50;

/// A batch that starts where the last one did moved nothing: stopped, never looped on.
const Progress = struct {
    first: [128]u8 = undefined,
    first_len: u32 = 0,

    fn past(progress: *Progress, ids: []const []const u8) Error!void {
        if (ids.len == 0) {
            return;
        }

        const first = ids[0];

        std.debug.assert(first.len <= progress.first.len);

        const last = progress.first[0..progress.first_len];

        if (progress.first_len > 0 and std.mem.eql(u8, last, first)) {
            return error.Failed;
        }

        @memcpy(progress.first[0..first.len], first);
        progress.first_len = @intCast(first.len);
    }
};

pub const operations = [_]type{ File, FolderDelete };

test "a private file reaches staff and those access opens it to; a file open to anyone is cached" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);

    try registry.SDK.bootstrap(&system);
    try system.db.exec(
        \\INSERT INTO records (id, type_id, status, changed, version, created_at, updated_at)
        \\SELECT 'f_private', id, 'published', 0, 1, 1, 1 FROM content_types WHERE handle = 'media';
        \\INSERT INTO records (id, type_id, status, changed, version, created_at, updated_at)
        \\SELECT 'f_open', id, 'published', 0, 1, 1, 1 FROM content_types WHERE handle = 'media';
        \\INSERT INTO media (record, filename, mime_type, size, storage_key, hash, private,
        \\    created_at)
        \\VALUES ('f_private', 'a.pdf', 'application/pdf', 3, 'k_private', 'h1', 1, 1),
        \\  ('f_open', 'b.pdf', 'application/pdf', 3, 'k_open', 'h2', 0, 1);
    );

    var visitor = harness.ctx(.anonymous);
    var ann = harness.ctx(.{
        .user = .{
            .id = "u_ann",
            .roles = &.{"member"},
        },
    });
    var editor = harness.ctx(.{
        .user = .{
            .id = "u_ed",
            .roles = &.{"editor"},
        },
    });
    const private_key: File.In = .{
        .key = "k_private",
    };

    try std.testing.expectError(error.NotFound, registry.SDK.dispatch(&visitor, File, private_key));
    try std.testing.expectError(error.NotFound, registry.SDK.dispatch(&ann, File, private_key));
    try std.testing.expect((try registry.SDK.dispatch(&editor, File, private_key)).private);

    _ = try store.access.put(system.db, system.arena, .{
        .id = "acc_ann",
        .target = "f_private",
        .who = "person:u_ann",
        .status = model.access.active,
        .created_at = 1,
        .updated_at = 1,
    });

    try std.testing.expect((try registry.SDK.dispatch(&ann, File, private_key)).private);
    try std.testing.expectError(error.NotFound, registry.SDK.dispatch(&visitor, File, private_key));

    const open = try registry.SDK.dispatch(&visitor, File, .{
        .key = "k_open",
    });

    try std.testing.expect(!open.private);
}
