//! What a page needs for records sealed in their sender's browser: which fields such a record
//! has (the browser seals them), and the records one key holds (the browser opens them).
const std = @import("std");
const sdk = @import("../../sdk.zig");
const store = @import("../../store.zig");
const content_types = @import("../content_type.zig");
const sealing = @import("../document/sealing.zig");

const Ctx = sdk.Ctx;
const Error = sdk.Error;

/// A field the sender's browser seals, or the title it keeps in clear.
pub const Field = struct {
    name: []const u8,
    label: []const u8,
    kind: []const u8,
};

/// A record type sealed end to end, as the browser needs it.
pub const Described = struct {
    type: []const u8,
    title_field: []const u8,
    fields: []const Field,
};

/// The type of `handle` described; null when it is no record type sealed end to end.
pub fn described(ctx: *Ctx, handle: []const u8) Error!?Described {
    std.debug.assert(ctx.now_ms >= 0);

    if (handle.len == 0) {
        return null;
    }

    const row = try content_types.find_raw(ctx, handle) orelse return null;

    if (!sealing.end_to_end(row.def)) {
        return null;
    }

    return try described_of(ctx, row.def);
}

/// The title and the fields the sender seals; a reference stays in clear and is the plugin's
/// to set, so the browser never sees it.
fn described_of(ctx: *Ctx, def: store.definitions.Def) Error!Described {
    std.debug.assert(sealing.end_to_end(def));

    var fields: std.ArrayList(Field) = .empty;

    for (def.fields) |field| {
        const titled = std.mem.eql(u8, field.name, def.title_field);

        if (!titled and sealing.in_clear(ctx, def, field)) {
            continue;
        }

        try fields.append(ctx.arena, .{
            .name = field.name,
            .label = field.label,
            .kind = field.kind,
        });
    }

    std.debug.assert(fields.items.len <= def.fields.len);

    return .{
        .type = def.handle,
        .title_field = def.title_field,
        .fields = fields.items,
    };
}

/// A record a key holds, sealed as it came.
pub const Held = struct {
    id: []const u8,
    title: []const u8,
    created_at: i64,
    sealed: []const u8,
    described: Described,
};

/// The records sealed with the key whose holder is `holder` (32 hex digits), of every type
/// sealed end to end.
pub fn held_by(ctx: *Ctx, holder: []const u8) Error![]const Held {
    std.debug.assert(holder.len == 32);

    var listed: std.ArrayList(Held) = .empty;

    for (try store.content_types.list(ctx.db, ctx.arena)) |row| {
        if (!sealing.end_to_end(row.def)) {
            continue;
        }

        const kind = try described_of(ctx, row.def);

        for (try store.sealed_records.held_by(ctx.db, ctx.arena, row.id, holder)) |found| {
            const record = try store.records.get(ctx.db, ctx.arena, found.record) orelse continue;

            try listed.append(ctx.arena, .{
                .id = record.id,
                .title = record.title,
                .created_at = record.created_at,
                .sealed = found.sealed,
                .described = kind,
            });
        }
    }

    return listed.items;
}
