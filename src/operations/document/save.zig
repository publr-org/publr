//! Saving a document: the fields given, merged over the copy they change. Without a status,
//! a live document's edit parks as its pending copy; with one, it goes straight into the
//! live document (and the pending copy, so publishing that later keeps it), then on to that
//! status.

const std = @import("std");
const sealing = @import("sealing.zig");
const sdk = @import("../../sdk.zig");
const registry = @import("../../server/registry.zig");
const model = @import("../../model.zig");
const store = @import("../../store.zig");
const provider_values = @import("provider_values.zig");
const visibility = @import("visibility.zig");
const Json = @import("../../publr/operation.zig").Json;

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;
const Record = store.documents.Record;
const Def = store.definitions.Def;
const Value = std.json.Value;

pub const Saved = @import("../../publr/model/record.zig").Saved;

pub fn Of(comptime Domain: type) type {
    return struct {
        const documents = Domain.documents;
        const values = Domain.values;
        const definitions = Domain.definition;
        const document = Domain.document;
        const lifecycle = Domain.lifecycle;
        const load = Domain.access.load;
        const title_of = model.document.title_of;

        /// Saves the given fields over the record's copy: a document already a tree (an
        /// operation's value), never written as text to be parsed again.
        pub fn save_tree(
            ctx: *Ctx,
            granted: *const Grant,
            id: []const u8,
            given: Value,
            expected: ?i64,
            status: ?[]const u8,
        ) Error!Saved {
            std.debug.assert(ctx.db.transaction_depth >= 1);

            if (id.len > 64 << 10 or given != .object) {
                return error.Invalid;
            }

            const row = try load(ctx, id, granted) orelse return error.NotFound;
            const type_row = try definitions.find(ctx, row.type_id) orelse return error.NotFound;

            if (status) |to| {
                return save_live(ctx, granted, row, type_row.def, given, expected, to);
            }

            const live = model.flow.is_live(type_row.def.flow, row.status);
            const park = row.changed or live;
            const base = if (row.changed) values.pending else values.live;
            // Written to the pending copy, or to a record that is not live: a draft.
            const drafting = type_row.def.kind == .record;
            var parsed = try merged(ctx, row, type_row.def, base, given, drafting);
            const slug = try checked(ctx, row, type_row.def, &parsed, live, drafting);
            const actor = ctx.author();
            const slot = if (park) values.pending else values.live;

            if (!park) {
                try document.snapshot_live(ctx, row, type_row.def);
            }

            try write(ctx, row, type_row.def, slot, parsed);

            // An edit taken back leaves nothing to publish: the pending copy that now reads
            // as the live one goes, and the record is not changed any more.
            const parked_held_back = row.pending_held_back != null;
            const unchanged = park and live and !parked_held_back and try same_as_live(ctx, row.id);
            const kept = park and !unchanged;

            if (unchanged) {
                try values.clear(ctx.db, row.id, values.pending);
            }

            const version = try documents.save(ctx.db, row.id, actor, expected, ctx.now_ms, kept);
            const outcome = if (!park)
                "saved"
            else if (!unchanged)
                "changes_saved"
            else if (row.changed)
                "changes_discarded"
            else
                "unchanged";

            return .{
                .version = version,
                .slug = slug,
                .changed = kept,
                .outcome = outcome,
            };
        }

        /// Whether the pending copy holds exactly what the live one does, field by field.
        pub fn same_as_live(ctx: *Ctx, id: []const u8) Error!bool {
            std.debug.assert(id.len > 0);

            const live = try values.read(ctx.db, ctx.arena, id, values.live);
            const pending = try values.read(ctx.db, ctx.arena, id, values.pending);

            if (live.len != pending.len) {
                return false;
            }

            for (live, pending) |one, other| {
                if (!std.mem.eql(u8, one.field, other.field) or one.ordinal != other.ordinal) {
                    return false;
                }

                if (!std.meta.eql(std.meta.activeTag(one.value), std.meta.activeTag(other.value))) {
                    return false;
                }

                const equal = switch (one.value) {
                    .integer => |number| number == other.value.integer,
                    .real => |number| number == other.value.real,
                    .text => |text| std.mem.eql(u8, text, other.value.text),
                    // Rows read back hold text only.
                    .value => unreachable,
                };

                if (!equal) {
                    return false;
                }
            }

            return true;
        }

        /// The fields straight into the live document, and into the pending copy when there
        /// is one; then the move to `to`, unless the record is there already.
        fn save_live(
            ctx: *Ctx,
            granted: *const Grant,
            row: Record,
            def: Def,
            given: Value,
            expected: ?i64,
            to: []const u8,
        ) Error!Saved {
            std.debug.assert(ctx.db.transaction_depth >= 1);
            std.debug.assert(given == .object);

            if (to.len == 0 or to.len > model.status.id_len_max) {
                return error.Invalid;
            }

            try lifecycle.check_move(ctx, row, def, to);

            const live = model.flow.is_live(def.flow, row.status);
            const drafting = @import("document.zig").drafts(def, to);
            var parsed = try merged(ctx, row, def, values.live, given, drafting);
            const slug = try checked(ctx, row, def, &parsed, live, drafting);
            const actor = ctx.author();
            const changed = row.changed;
            var version = try documents.save(ctx.db, row.id, actor, expected, ctx.now_ms, changed);

            try document.snapshot_live(ctx, row, def);
            try write(ctx, row, def, values.live, parsed);

            if (row.changed) {
                const pending = try merged(ctx, row, def, values.pending, given, true);

                try write(ctx, row, def, values.pending, pending);
            }

            if (!std.mem.eql(u8, row.status, to)) {
                version = (try lifecycle.settle(ctx, row, to, granted)).version;
            }

            return .{
                .version = version,
                .slug = slug,
                .changed = row.changed,
                .outcome = "saved",
            };
        }

        fn write(ctx: *Ctx, row: Record, def: Def, slot: []const u8, parsed: Value) Error!void {
            std.debug.assert(slot.len > 0);
            std.debug.assert(parsed == .object);

            try sealing.write(values, ctx, def, row.id, slot, row.type_id, def.fields, parsed);
        }

        /// The copy in `slot`, with the given fields over it, parsed and validated as a whole
        /// document: a field left out keeps its value, a group's own fields too. A draft may
        /// leave required ones out.
        fn merged(
            ctx: *Ctx,
            row: Record,
            def: Def,
            slot: []const u8,
            given: Value,
            drafting: bool,
        ) Error!Value {
            std.debug.assert(row.id.len > 0);
            std.debug.assert(given == .object);

            var base = try document.document_of(ctx, row.id, slot, def);

            if (base != .object) {
                return error.Invalid;
            }

            // A field the caller may not read is not theirs to write either; one they leave
            // out keeps what it holds.
            for (def.fields) |field| {
                const shown_to_some = model.field.hidden(field.visibility);
                const hidden = shown_to_some and
                    !visibility.sees_record(ctx, field.visibility, row.id);

                if (hidden and given.object.get(field.name) != null) {
                    return error.Denied;
                }
            }

            var fields = given.object.iterator();

            while (fields.next()) |field| {
                // A read-only field keeps what it holds whatever anyone but its plugin sends.
                if (!visibility.writes_named(ctx, def.owner, def.fields, field.key_ptr.*)) {
                    continue;
                }

                const key = field.key_ptr.*;
                const held = base.object.get(key);
                const laid = try model.partial.over(
                    ctx.arena,
                    def.fields,
                    key,
                    held,
                    field.value_ptr.*,
                );

                try base.object.put(ctx.arena, key, laid);
            }

            // The merge checked as the tree it is: never written as text to be parsed again.
            const stored = try @import("sealing.zig").stored_def(ctx, def);

            return document.checked_document(ctx, stored, base, false, drafting);
        }

        /// What every write checks before it lands: the title, a unique slug, taken values,
        /// targets that are not live, and the domain's own rules. The slug, if any.
        fn checked(
            ctx: *Ctx,
            row: Record,
            def: Def,
            parsed: *Value,
            live: bool,
            drafting: bool,
        ) Error!?[]const u8 {
            std.debug.assert(row.id.len > 0);
            std.debug.assert(parsed.* == .object);

            const title = try @import("document.zig").titled(ctx, def, parsed.*, drafting);
            const type_id = row.type_id;
            const slug = try document.unique_slug(ctx, type_id, def, parsed, title, row.id, live);

            try document.refuse_taken_values(ctx, row.type_id, def, parsed.*, row.id);
            try document.refuse_held_files(ctx, def, parsed.*, row.id);
            try document.refuse_unpublished_targets(ctx, def, parsed.*);

            if (model.field.contains_kind(def.fields, "provider")) {
                const before = try document.document_of(ctx, row.id, values.live, def);

                try provider_values.refuse_unknown(ctx, def, parsed.*, before);
            }

            try Domain.config.check_document(ctx, def, parsed.*);

            return slug;
        }
    };
}

const records = @import("../record.zig");
const SDK = registry.SDK;

fn published_post(ctx: *Ctx, document_text: []const u8) Error![]const u8 {
    std.debug.assert(document_text.len > 0);
    std.debug.assert(ctx.now_ms >= 0);

    const created = try SDK.dispatch(ctx, records.Create, .{
        .type = "post",
        .document = try Json.from_text(ctx.arena, document_text),
    });

    _ = try SDK.dispatch(ctx, records.Publish, .{
        .id = created.id,
    });

    return created.id;
}

test "a save writes only the fields it is given" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    try SDK.bootstrap(&system);
    try records.fixture.post_type(&system);

    const created = try SDK.dispatch(&system, records.Create, .{
        .type = "post",
        .document = .example_of("{\"title\":\"One\",\"body\":\"first\",\"views\":5}"),
    });
    _ = try SDK.dispatch(&system, records.Save, .{
        .id = created.id,
        .document = .example_of("{\"title\":\"Two\"}"),
    });

    const got = try SDK.dispatch(&system, records.Get, .{
        .id = created.id,
        .purpose = .edit,
    });
    try std.testing.expectEqualStrings("Two", got.record.title);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            (try got.document.to_text(std.heap.page_allocator)),
            "\"first\"",
        ) != null,
    );
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            (try got.document.to_text(std.heap.page_allocator)),
            "\"views\":5",
        ) != null,
    );

    const not_an_object = SDK.dispatch(&system, records.Save, .{
        .id = created.id,
        .document = .example_of("[]"),
    });
    try std.testing.expectError(error.Invalid, not_an_object);
}

test "an edit taken back leaves the record unchanged" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    try SDK.bootstrap(&system);
    try records.fixture.post_type(&system);

    const id = try published_post(&system, "{\"title\":\"Test\",\"body\":\"first\",\"views\":1}");

    const edited = try SDK.dispatch(&system, records.Save, .{
        .id = id,
        .document = .example_of("{\"title\":\"Test111\"}"),
    });
    try std.testing.expect(edited.changed);

    const back = try SDK.dispatch(&system, records.Save, .{
        .id = id,
        .document = .example_of("{\"title\":\"Test\"}"),
    });
    try std.testing.expect(!back.changed);

    const got = try SDK.dispatch(&system, records.Get, .{
        .id = id,
        .purpose = .edit,
    });
    try std.testing.expect(!got.record.changed);
    try std.testing.expectEqualStrings("Test", got.record.title);

    const again = try SDK.dispatch(&system, records.Save, .{
        .id = id,
        .document = .example_of("{\"title\":\"Test\"}"),
    });
    try std.testing.expect(!again.changed);
}
