//! A record's scheduled changes, as operations reach them: the store's, with the values a
//! change publishes sealed as its type seals its records (`document/sealing.zig`) on the way
//! in and opened on the way out. A change kept for a type in a vault leaves no value in clear.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const store = @import("../../store.zig");
const sealing = @import("../document/sealing.zig");

const Ctx = sdk.Ctx;
const Error = sdk.Error;
const ObjectMap = std.json.ObjectMap;
const kept = store.scheduled_changes;

pub const Entry = kept.Entry;
pub const take_max = kept.take_max;
pub const record_max = kept.record_max;
pub const count = kept.count;
pub const rebase = kept.rebase;
pub const schedule_draft = kept.schedule_draft;
pub const retime = kept.retime;
pub const remove = kept.remove;
pub const remove_transition = kept.remove_transition;
pub const made = kept.made;
pub const failed = kept.failed;
pub const next_due = kept.next_due;

/// Keeps a scheduled change: `changes` the fields it publishes and their values, null for
/// a transition.
pub fn add(ctx: *Ctx, entry: Entry, changes: ?ObjectMap) Error!i64 {
    std.debug.assert(entry.record_id.len > 0);
    std.debug.assert(entry.changes.len == 0);

    var sealed = entry;

    if (changes) |fields| {
        sealed.changes = try sealed_of(ctx, entry.record_id, fields);
    }

    return kept.add(ctx.db, sealed);
}

pub fn set_changes(
    ctx: *Ctx,
    record_id: []const u8,
    id: i64,
    changes: ObjectMap,
    held_back: ?[]const u8,
) Error!bool {
    std.debug.assert(record_id.len > 0);

    const sealed = try sealed_of(ctx, record_id, changes);

    return kept.set_changes(ctx.db, record_id, id, sealed, held_back);
}

pub fn of_record(ctx: *Ctx, record_id: []const u8) Error![]const Entry {
    std.debug.assert(record_id.len > 0);

    return opened_all(ctx, try kept.of_record(ctx.db, ctx.arena, record_id));
}

pub fn get(ctx: *Ctx, record_id: []const u8, id: i64) Error!?Entry {
    std.debug.assert(record_id.len > 0);

    const found = try kept.get(ctx.db, ctx.arena, record_id, id) orelse return null;

    return try opened_one(ctx, found);
}

pub fn next_of(ctx: *Ctx, record_id: []const u8) Error!?Entry {
    std.debug.assert(record_id.len > 0);

    const found = try kept.next_of(ctx.db, ctx.arena, record_id) orelse return null;

    return try opened_one(ctx, found);
}

pub fn due(ctx: *Ctx, now_ms: i64, max: u32) Error![]const Entry {
    std.debug.assert(max > 0);

    return opened_all(ctx, try kept.due(ctx.db, ctx.arena, now_ms, max));
}

/// The change's values as kept, sealed as the record's type seals it; as they are for a
/// type in clear.
fn sealed_of(ctx: *Ctx, record_id: []const u8, changes: ObjectMap) Error![]const u8 {
    std.debug.assert(record_id.len > 0);

    const part: std.json.Value = .{
        .object = changes,
    };
    const row = try store.records.get(ctx.db, ctx.arena, record_id) orelse return kept_text(
        ctx,
        part,
    );
    const domain = @import("../record.zig").domain;
    const found = try domain.definition.find(ctx, row.type_id) orelse return kept_text(
        ctx,
        part,
    );
    const def = found.def;

    if (!sealing.seals_any(def)) {
        return kept_text(ctx, part);
    }

    // The record as it will be: what is live, with the change over it.
    var judged = try domain.document.document_of(ctx, record_id, store.values.live, def);

    if (judged == .object) {
        var each = changes.iterator();

        while (each.next()) |field| {
            judged.object.put(ctx.arena, field.key_ptr.*, field.value_ptr.*) catch
                return error.OutOfMemory;
        }
    }

    return sealing.sealed_part(ctx, def, record_id, part, judged);
}

fn kept_text(ctx: *Ctx, part: std.json.Value) Error![]const u8 {
    std.debug.assert(part == .object);

    // JSON at the edge: the change's values as the scheduled change stores them.
    return std.json.Stringify.valueAlloc(ctx.arena, part, .{}) catch error.OutOfMemory;
}

fn opened_one(ctx: *Ctx, entry: Entry) Error!Entry {
    std.debug.assert(entry.record_id.len > 0);

    if (entry.changes.len == 0) {
        return entry;
    }

    const row = try store.records.get(ctx.db, ctx.arena, entry.record_id) orelse return entry;
    const domain = @import("../record.zig").domain;
    const found = try domain.definition.find(ctx, row.type_id) orelse return entry;
    var opened = entry;

    opened.changes = try sealing.opened_text(ctx, found.def, entry.record_id, entry.changes);

    return opened;
}

fn opened_all(ctx: *Ctx, entries: []const Entry) Error![]const Entry {
    std.debug.assert(entries.len <= 1 << 16);

    const out = ctx.arena.alloc(Entry, entries.len) catch return error.OutOfMemory;

    for (entries, out) |entry, *one| {
        one.* = try opened_one(ctx, entry);
    }

    return out;
}
