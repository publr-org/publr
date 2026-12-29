const std = @import("std");
const sdk = @import("../sdk.zig");
const registry = @import("../server/registry.zig");
const model = @import("../model.zig");
const store = @import("../store.zig");
const types = @import("content_type.zig");
const taxonomies = @import("taxonomy.zig");
const document_domain = @import("document.zig");
const crud_module = @import("document/crud.zig");
pub const fixture = @import("record/fixture.zig");
const lifecycle = @import("record/lifecycle.zig");
const virtual = @import("record/virtual.zig");
const virtual_edit = @import("record/virtual/edit.zig");
const remote_view = @import("record/remote_view.zig");
const changes = @import("project/changes.zig");
const public = @import("../publr/operations/record.zig");
const Json = @import("../publr/operation.zig").Json;

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;
const records = store.records;

pub const namespace = public.namespace;

/// The record domain: the shared document machinery over the record tables. A component
/// has no records of its own; a settings type has exactly one.
pub const domain = document_domain.Domain(.{
    .namespace = "record",
    .definition_namespace = "content_type",
    .noun = "record",
    .documents = store.records,
    .values = store.values,
    .definitions = store.content_types,
    .check_create = check_kind,
    .check_def = check_content_type,
    .check_document = check_record_document,
    .expand_def = with_placed,
    .prepare_def = without_placed,
});

/// A content type as read: its own fields, then the implicit `terms` field of every
/// taxonomy it is filed under (`taxonomy/on_type.zig`). An internal taxonomy's never on
/// the site's side: a page, a preview, an app's call or a visitor.
fn with_placed(ctx: *Ctx, row: store.content_types.Row) Error!store.content_types.Row {
    std.debug.assert(row.id.len > 0);
    std.debug.assert(row.def.fields.len <= model.field.fields_max);

    const placed = try on_type.of(ctx, row.def, .{});
    const groups = try placed_groups.fields_of(ctx, row.def.handle);
    // Laid once at its full size: a field is large, and a list grown in an arena keeps every
    // outgrown copy.
    const most = @min(row.def.fields.len + placed.len + groups.len, model.field.fields_max);
    var fields = std.ArrayList(model.field.Def).initCapacity(ctx.arena, most) catch {
        return error.OutOfMemory;
    };

    try fields.appendSlice(ctx.arena, row.def.fields);

    for (placed) |each| {
        if (fields.items.len == model.field.fields_max) {
            break;
        }

        if (each.placed.internal and site_side(ctx)) {
            continue;
        }

        const implicit = try model.taxonomy.implicit_field(ctx.arena, each.row.def);

        if (has_field(fields.items, implicit.name)) {
            continue;
        }

        try fields.append(ctx.arena, implicit);
    }

    // Plugins' groups placed on the type's records, each under its own name.
    for (groups) |group| {
        if (fields.items.len == model.field.fields_max or has_field(fields.items, group.name)) {
            continue;
        }

        try fields.append(ctx.arena, group);
    }

    var expanded = row;

    expanded.def.fields = fields.items;

    return expanded;
}

const on_type = @import("taxonomy/on_type.zig");
const placed_groups = @import("custom_fields/on_type.zig");

/// Whether a read is made for the site: a page or a preview, an app's call, or a visitor.
pub fn site_side(ctx: *const Ctx) bool {
    std.debug.assert(!(ctx.delivery and ctx.preview));

    return ctx.delivery or ctx.preview or ctx.app.len > 0 or ctx.caller == .anonymous;
}

fn has_field(fields: []const model.field.Def, name: []const u8) bool {
    std.debug.assert(fields.len <= model.field.fields_max);

    for (fields) |candidate| {
        if (std.mem.eql(u8, candidate.name, name)) {
            return true;
        }
    }

    return false;
}

/// A content type as given: the implicit fields and plugins' placed groups, if the caller
/// sent them back, are dropped; they are the taxonomy's and the plugins', never stored on
/// the type.
fn without_placed(ctx: *Ctx, def: store.content_types.Def) Error!store.content_types.Def {
    std.debug.assert(ctx.now_ms >= 0);

    if (def.fields.len > model.field.fields_max) {
        return error.Invalid;
    }

    var fields: std.ArrayList(model.field.Def) = .empty;
    const placed = if (def.handle.len > 0) try placed_groups.fields_of(ctx, def.handle) else &.{};

    for (def.fields) |candidate| {
        const theirs = model.taxonomy.is_implicit(candidate) or
            placed_groups.is_placed(placed, candidate);

        if (!theirs) {
            try fields.append(ctx.arena, candidate);
        }
    }

    var own = def;

    own.fields = fields.items;

    return own;
}
pub const access = domain.access;
const settings_denied = @import("document/access.zig").settings_denied;
pub const document = domain.document;
const crud = domain.crud;

fn check_kind(ctx: *Ctx, row: store.content_types.Row) Error!void {
    std.debug.assert(row.id.len > 0);
    std.debug.assert(ctx.db.transaction_depth >= 1);

    switch (row.def.kind) {
        .record, .media => {},
        .component => return error.Invalid,
        .settings => {
            if (settings_denied(ctx)) {
                return error.Denied;
            }

            // One out of the trash at a time: a new one may come while one waits there.
            if (try records.count_kept_by_type(ctx.db, row.id) > 0) {
                return error.Conflict;
            }
        },
    }
}

/// What a content type may not be: hierarchical is for taxonomies, and every `terms`
/// field names a taxonomy that exists.
fn check_content_type(
    ctx: *Ctx,
    def: store.content_types.Def,
    problems: *model.field.Problems,
) Error!void {
    std.debug.assert(problems.len <= model.field.problems_max);
    std.debug.assert(def.fields.len <= model.field.fields_max);

    if (def.hierarchical) {
        problems.add("hierarchical", "only a taxonomy is hierarchical");
    }

    if (def.single or def.internal) {
        problems.add("single", "only a taxonomy takes one term or stays off the site");
    }

    for (def.taxonomies) |classified| {
        const found = try taxonomies.find(ctx, classified.taxonomy);

        if (found == null and !classified.removed and !classified.locked) {
            problems.add("taxonomies", "unknown taxonomy");
        }
    }

    var assigning = model.taxonomy.terms_fields(def.fields);

    while (assigning.next()) |assigned| {
        if (try taxonomies.find(ctx, assigned.options.taxonomy) == null) {
            problems.add(assigned.name, "unknown taxonomy");
        }
    }
}

/// Every term a document assigns exists and belongs to the field's taxonomy.
const read_only_sealed: sdk.operation.Failure = .{
    .name = "SealedEndToEnd",
    .status = 409,
    .message = "A record sealed end to end is read only: its sender's browser sealed it, " ++
        "and nobody here can open or change it.",
};

fn check_record_document(
    ctx: *Ctx,
    def: store.content_types.Def,
    parsed: std.json.Value,
) Error!void {
    std.debug.assert(parsed == .object);
    std.debug.assert(def.fields.len <= model.field.fields_max);

    const sealing = @import("document/sealing.zig");

    // Nobody here can read what its sender sealed, so nobody changes it either: only Publr
    // keeps it and its plugin may name it.
    if (sealing.end_to_end(def) and ctx.caller != .system and ctx.plugin.len == 0) {
        return ctx.fail(read_only_sealed);
    }

    var assigning = model.taxonomy.terms_fields(def.fields);

    while (assigning.next()) |assigned| {
        const chosen = parsed.object.get(assigned.name) orelse continue;

        switch (chosen) {
            .string => |id| try check_term(ctx, assigned.*, id),
            .array => |items| {
                if (items.items.len > store.record_terms.ids_max) {
                    return error.Invalid;
                }

                for (items.items) |item| {
                    if (item == .string) {
                        try check_term(ctx, assigned.*, item.string);
                    }
                }
            },
            else => {},
        }
    }
}

fn check_term(ctx: *Ctx, assigned: model.field.Def, id: []const u8) Error!void {
    std.debug.assert(assigned.options.taxonomy.len > 0);

    if (id.len > model.validate.id_len_max) {
        return error.Invalid;
    }

    const term = try store.terms.get(ctx.db, ctx.arena, id) orelse return error.Invalid;

    if (!std.mem.eql(u8, term.type, assigned.options.taxonomy)) {
        return error.Invalid;
    }
}

pub const Purpose = crud_module.Purpose;
pub const Order = records.Order;
pub const list_max = records.list_max;
pub const Problem = crud_module.Problem;
pub const Record = records.Record;
pub const Transition = lifecycle.Transition;
pub const TransitionAt = lifecycle.TransitionAt;
pub const Unschedule = lifecycle.Unschedule;
pub const RunScheduled = lifecycle.RunScheduled;
pub const Reschedule = lifecycle.Reschedule;
pub const SaveVersion = @import("record/versions.zig").SaveVersion;
pub const PublishVersion = @import("record/versions.zig").PublishVersion;
pub const SaveIntoScheduled = @import("record/versions.zig").SaveIntoScheduled;

/// The record as its scheduled version `entry` reads, as JSON text.
fn version_document(
    ctx: *Ctx,
    granted: *const Grant,
    record: Record,
    entry: i64,
) Error!std.json.Value {
    std.debug.assert(record.id.len > 0);
    std.debug.assert(entry > 0);

    const versions = @import("record/versions.zig");
    const row = try domain.access.load(ctx, record.id, granted) orelse return error.NotFound;
    const def = (try domain.definition.find(ctx, row.type_id) orelse return error.NotFound).def;
    const found = try versions.find(ctx, record.id, entry) orelse return error.NotFound;
    const one = found.entries[found.index];
    // A status change shows the record as it will be just before it.
    const shown = if (versions.is_change(one))
        try versions.shown(ctx, row, def, found.entries, entry)
    else
        try versions.projected(ctx, row, def, found.entries, one.base_id);

    return shown.document;
}

/// The keys at the top of a JSON object, each value stepped over unread.
fn top_keys(arena: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    std.debug.assert(text.len > 0);

    var scanner = std.json.Scanner.initCompleteInput(arena, text);
    defer scanner.deinit();
    var keys: std.ArrayList([]const u8) = .empty;

    if ((try scanner.next()) != .object_begin) {
        return &.{};
    }

    while (true) {
        switch (try scanner.nextAlloc(arena, .alloc_always)) {
            .allocated_string => |key| try keys.append(arena, key),
            .object_end => return keys.items,
            else => return error.SyntaxError,
        }

        try scanner.skipValue();
    }
}

/// What is scheduled for the record, soonest first: each entry, and the keys a scheduled
/// publish changes.
fn scheduled_of(ctx: *Ctx, id: []const u8) Error![]const crud_module.Scheduled {
    std.debug.assert(id.len > 0);
    std.debug.assert(ctx.now_ms >= 0);

    const entries = try @import("record/scheduled.zig").of_record(ctx, id);
    const out = try ctx.arena.alloc(crud_module.Scheduled, entries.len);

    for (entries, out) |entry, *one| {
        var keys: []const []const u8 = &.{};

        // Only the keys are wanted: read with a scan that steps over each value.
        if (entry.changes.len > 0) {
            keys = top_keys(ctx.arena, entry.changes) catch |err| {
                return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
            };
        }

        one.* = .{
            .entry = entry.id,
            .version = entry.changes.len > 0,
            .base = entry.base_id orelse 0,
            .transition = entry.transition,
            .at = entry.due_at,
            .by = entry.scheduled_by,
            .changes = keys,
            .held_back = entry.held_back,
            .state = entry.state,
            .problem = entry.problem,
        };
    }

    return out;
}
pub const Publish = lifecycle.Publish;
pub const DiscardChanges = lifecycle.DiscardChanges;
pub const Delete = lifecycle.Delete;
pub const Purge = lifecycle.Purge;
pub const TransitionMany = @import("record/many.zig").TransitionMany;
pub const CreateMany = @import("record/create_many.zig").CreateMany;
pub const DeclineRequest = @import("record/requests.zig").DeclineRequest;
pub const HoldBack = @import("record/hold_back.zig").HoldBack;

pub const example_id = public.example_id;
pub const example_changed_id = public.example_changed_id;
pub const example_draft_id = public.example_draft_id;
pub const example_scheduled_id = public.example_scheduled_id;
pub const example_document = public.example_document;
const example_record = public.example_record;

pub const Create = struct {
    pub const shape = public.Create;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(ctx.db.transaction_depth >= 1);

        if (in.type.len > 64 << 10) {
            return error.Invalid;
        }

        return crud.create(ctx, granted, in.type, in.document, null, in.app);
    }
};

pub const Get = struct {
    pub const shape = public.Get;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());

        if (in.id.len > 64 << 10) {
            return error.Invalid;
        }

        if (ctx.reads != null and in.id.len <= store.records.id_len) {
            var buffer: [changes.key_len_max]u8 = undefined;

            ctx.depends_on(changes.record_key(&buffer, in.id) catch return error.Invalid);
        }

        // The document stays one tree from its rows to the answer: each step works on it in
        // place, and it becomes the answer's value once, at the end.
        var found = try crud.get_tree(ctx, granted, in.id, in.purpose, in.slot);

        if (in.type) |handle| {
            if (!std.mem.eql(u8, found.record.type, handle)) {
                return error.NotFound;
            }
        }

        if (try domain.dimensions.wanted_of(ctx, in.dimensions)) |wanted| {
            try domain.dimensions.resolve_one(ctx, &found.record, &found.tree, wanted);
        }

        var scheduled: []const crud_module.Scheduled = &.{};

        // What a site or the API reads shows virtual fields worked out; the editor gets
        // what they keep, to save it back.
        if (in.purpose == .delivery) {
            try virtual.expand_one(ctx, found.record, &found.tree);
        } else {
            try virtual_edit.with_members(ctx, granted, found.record, &found.tree);

            scheduled = try scheduled_of(ctx, found.record.id);

            if (in.version > 0) {
                found.tree = try version_document(ctx, granted, found.record, in.version);
                found.slot = "version";
            }
        }

        try remote_view.view(ctx, granted, found.record.type, &found.tree);

        return .{
            .record = found.record,
            .slot = found.slot,
            .document = try sdk.operation.Json.from_tree(ctx.arena, found.tree),
            .restricted = found.restricted,
            .scheduled = scheduled,
        };
    }
};

pub const Save = struct {
    pub const shape = public.Save;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const find_words = shape.find_words;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(ctx.db.transaction_depth >= 1);

        if (in.id.len > 64 << 10) {
            return error.Invalid;
        }

        if (in.type) |handle| {
            const found = try crud.get(ctx, granted, in.id, .edit, null);

            if (!std.mem.eql(u8, found.record.type, handle)) {
                return error.NotFound;
            }
        }

        if (in.id.len == 0) {
            return error.NotFound;
        }

        // A virtual field's list is written into the records it names before the save keeps
        // its order.
        // The document as the value it came as, its tree read once and used by both steps.
        const sent = try in.document.tree(ctx.arena);
        // A plugin saving a record of its own gives a group as its struct, whole.
        const typed = in.type != null and ctx.plugin.len > 0;
        const given = if (typed) try with_whole_groups(ctx, granted, in.id, sent) else sent;

        try virtual_edit.apply(ctx, granted, in.id, given);

        return crud.save_tree(ctx, granted, in.id, given, in.expected_version, null);
    }
};

/// `given` for a save of the record `id`, each group in it meant whole: what the group holds
/// now and `given` leaves out is emptied. For whoever sends a group's every field: a struct,
/// an older version.
pub fn with_whole_groups(
    ctx: *Ctx,
    granted: *const Grant,
    id: []const u8,
    given: std.json.Value,
) Error!std.json.Value {
    std.debug.assert(id.len > 0);

    if (given != .object) {
        return given;
    }

    const row = try domain.access.load(ctx, id, granted) orelse return error.NotFound;
    const def = (try domain.definition.find(ctx, row.type_id) orelse return error.NotFound).def;

    if (!model.field.contains_kind(def.fields, "group")) {
        return given;
    }

    const slot = if (row.changed) store.values.pending else store.values.live;
    const held = try document.document_of(ctx, id, slot, def);

    return model.partial.with_whole_groups(ctx.arena, def.fields, held, given);
}

pub const List = struct {
    pub const shape = public.List;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());

        const shown = try list_values(ctx, in, granted, null);

        if (!in.documents) {
            return .{
                .records = shown.records,
                .total = shown.total,
            };
        }

        return .{
            .records = shown.records,
            .documents = try sdk.operation.Json.from_trees(ctx.arena, shown.documents),
            .restricted = try restricted_in(ctx, shown.records, &shown.told),
            .total = shown.total,
        };
    }

    /// Each shown record's withheld fields, in the records' order; none when no record has
    /// any.
    fn restricted_in(
        ctx: *Ctx,
        shown: []const Record,
        told: *const @import("document/listed.zig").Told,
    ) Error![]const []const []const u8 {
        std.debug.assert(shown.len <= 1024);

        var any = false;
        const names = ctx.arena.alloc([]const []const u8, shown.len) catch {
            return error.OutOfMemory;
        };

        for (shown, names) |record, *withheld| {
            withheld.* = told.get(record.id) orelse &.{};
            any = any or withheld.len > 0;
        }

        return if (any) names else &.{};
    }
};

/// The records a list shows and, asked for, their documents as values: what `run`
/// answers with before its documents are written as JSON text.
pub const ListValues = struct {
    records: []const Record,
    /// Each record's document, in the records' order; empty when none were asked for.
    documents: []const std.json.Value = &.{},
    told: @import("document/listed.zig").Told = .empty,
    total: ?u32 = null,
};

const Types = @import("document/listed.zig").Types;

/// The list `run` answers, its documents kept as values. With `only`, each document holds
/// just the fields it names (none when empty); null holds every one.
pub fn list_values(
    ctx: *Ctx,
    in: List.In,
    granted: *const Grant,
    only: ?[]const []const u8,
) Error!ListValues {
    if (in.types.len > 64 << 10) {
        return error.Invalid;
    }

    std.debug.assert(granted.allows());

    try list_depends(ctx, in);

    const wanted = try domain.dimensions.wanted_of(ctx, in.dimensions);
    const input = list_input(ctx, in, wanted);
    var found_types: Types = .{};
    const listed = try crud.list_typed(ctx, granted, input, &found_types);
    const total: ?u32 = if (in.count) try crud.count(ctx, granted, input) else null;
    const resolving = wanted != null and wanted.?.len > 0;

    if (!in.documents and !resolving) {
        return .{
            .records = listed,
            .total = total,
        };
    }

    var shown = try shown_of(ctx, granted, .{
        .in = in,
        .records = listed,
        .wanted = wanted,
        .types = &found_types,
        .only = only,
    });

    shown.total = total;

    return shown;
}

/// What a list's page of records turns into its documents with.
const Showing = struct {
    in: List.In,
    records: []const Record,
    wanted: ?[]const model.dimension.Pair = null,
    types: *Types,
    only: ?[]const []const u8,
    /// The children reads of a reader going through many pages, kept across them.
    reads: ?*virtual.Reads = null,
};

/// The documents of a list's records, as `run` shows them: the latest copy or the live
/// one, resolved at the dimensions wanted, virtual fields worked out, a remote view's
/// fields kept.
fn shown_of(ctx: *Ctx, granted: *const Grant, showing: Showing) Error!ListValues {
    const in = showing.in;
    const listed = showing.records;

    std.debug.assert(granted.allows());
    std.debug.assert(listed.len <= list_max);

    // Each document is a value from here on, written as JSON once, as the answer; each
    // listed type is found once and handed to every step.
    var told: @import("document/listed.zig").Told = .empty;
    const found = showing.types;
    const only = showing.only;
    const read = if (crud.reads_latest(ctx))
        try domain.listed.edit_values_of(ctx, granted, listed, &told, found, only)
    else
        try domain.listed.values_of(ctx, listed, &told, found, only);
    var records_shown: []const Record = listed;
    var documents = read;

    if (showing.wanted) |pairs| {
        const kept = try domain.dimensions.kept_in(ctx, listed, read, pairs);

        try domain.dimensions.resolve_values(ctx, kept.records, kept.documents, pairs, found);
        records_shown = kept.records;
        documents = kept.documents;
    }

    if (!in.documents) {
        return .{
            .records = records_shown,
        };
    }

    if (in.expand) {
        const clauses = try virtual.kept_clauses(ctx.arena, in.filters);

        try virtual.expand(ctx, records_shown, documents, .{
            .clauses = clauses,
            .types = found,
            .only = in.expand_fields,
            .reads = showing.reads,
        });
    }

    try remote_view.view_all(ctx, granted, records_shown, documents);

    return .{
        .records = records_shown,
        .documents = documents,
        .told = told,
    };
}

/// What a page built from a list reads: the records asked for by id, else every record of
/// its types.
fn list_depends(ctx: *Ctx, in: List.In) Error!void {
    std.debug.assert(in.types.len <= 64 << 10);

    // Asked by id, the answer is those records and nothing else: a write elsewhere in the
    // type changes nothing a page built from it, or a value worked out from it, read.
    if (in.ids.len > 0) {
        var buffer: [changes.key_len_max]u8 = undefined;

        for (in.ids) |id| {
            if (id.len == 0) {
                continue;
            }

            ctx.depends_on(changes.record_key(&buffer, id) catch return error.Invalid);
        }
    } else {
        try changes.listed(ctx, .records, in.type, in.types);
    }
}

fn list_input(
    ctx: *Ctx,
    in: List.In,
    wanted: ?[]const model.dimension.Pair,
) crud_module.ListInput {
    std.debug.assert(in.types.len <= 64 << 10);

    return .{
        .definition = in.type,
        .definitions = in.types,
        .filters = in.filters,
        .search = in.search,
        .slug = in.slug,
        .filter_field = in.filter_field,
        .filter_value = in.filter_value,
        .filter_values = in.filter_values,
        .ids = in.ids,
        .exclude_statuses = in.exclude_statuses,
        .order = in.order,
        .sort = in.sort,
        .limit = in.limit,
        .offset = in.offset,
        .address_code = if (wanted) |pairs|
            domain.dimensions.addressed_code(ctx, pairs)
        else
            "",
    };
}

/// A list read page after page by one reader (a query, a field's children) under one
/// grant (`SDK.admitted`): the store's question and the type, worked out once in the
/// reader's own memory, each page then only its records and their documents.
pub const ListRead = struct {
    in: List.In,
    /// Null when the caller sees none of the list.
    query: ?store.documents.Query,
    types: Types,
    /// Its pages' children reads, worked out once for them all.
    children: *virtual.Reads,
    /// Its list statement, kept from page to page until `release`.
    statement: *store.documents.Kept,

    /// Every statement the read and its children reads keep, finalized: once the reader is
    /// done with its pages.
    pub fn release(read: *const ListRead) void {
        std.debug.assert(read.children.held.items.len <= 64 << 10);

        read.statement.release();
        read.children.release();
    }
};

/// The read `in` asks for, worked out once in `ctx`'s arena, which must outlive its pages.
/// A list at dimensions or by slug is read through `list_values`, one call each.
pub fn list_read(ctx: *Ctx, in: List.In, granted: *const Grant) Error!ListRead {
    if (in.types.len > 64 << 10 or in.dimensions.pairs.len > 0 or in.slug != null) {
        return error.Invalid;
    }

    std.debug.assert(granted.allows());

    try list_depends(ctx, in);

    const children = try ctx.arena.create(virtual.Reads);

    children.* = .{
        .memory = ctx.arena,
    };

    const statement = try ctx.arena.create(store.documents.Kept);

    statement.* = .{
        .memory = ctx.arena,
    };

    var read: ListRead = .{
        .in = in,
        .query = null,
        .types = .{},
        .children = children,
        .statement = statement,
    };

    read.query = try crud.list_query(ctx, granted, list_input(ctx, in, null), &read.types);

    return read;
}

/// Kinds whose stored values order exactly as a query orders the values it reads: text by
/// code points (a decimal and a time are their text), numbers by value (a datetime is its
/// milliseconds), yes before no. A query may have the store sort by them.
const query_sorted_kinds = [_][]const u8{
    "string",  "slug", "email",   "url",    "select",  "color",
    "decimal", "time", "integer", "number", "boolean", "datetime",
};

/// Whether a query may have the store order `handle`'s records by its field `name`
/// (`ListRead.sort_as_query`): a single value of a kind in `query_sorted_kinds`, kept in
/// clear and readable by the caller. Its order is then the
/// query's own; any other field is ordered by the query itself.
pub fn sorts_as_query(ctx: *Ctx, handle: []const u8, name: []const u8) Error!bool {
    return try query_kind(ctx, handle, name) != null;
}

/// The kind of a field `sorts_as_query`; null for any other.
pub fn query_kind(ctx: *Ctx, handle: []const u8, name: []const u8) Error!?[]const u8 {
    return kind_among(ctx, handle, name, &query_sorted_kinds);
}

/// Whether a query may have the store find `handle`'s records by the ids its field `name`
/// points at: a reference, kept in clear and readable.
pub fn finds_by_reference(ctx: *Ctx, handle: []const u8, name: []const u8) Error!bool {
    return try kind_among(ctx, handle, name, &.{"reference"}) != null;
}

/// How a terms field holds its terms, for a query to find records by one: a list or one.
pub const Filed = enum { one, many };

/// Whether `handle`'s field `name` files its records under terms a query may find them by
/// (`$id in category`), kept in clear and readable; null for any other field.
pub fn files_terms(ctx: *Ctx, handle: []const u8, name: []const u8) Error!?Filed {
    std.debug.assert(handle.len > 0);
    std.debug.assert(name.len > 0);

    const found = try domain.definition.find(ctx, handle) orelse return null;

    if (found.def.vault != null) {
        return null;
    }

    var assigning = model.taxonomy.terms_fields(found.def.fields);

    while (assigning.next()) |field| {
        const readable = !model.field.hidden(field.visibility) or
            @import("document/visibility.zig").sees(ctx, field.visibility);

        if (!std.mem.eql(u8, field.name, name) or field.encrypted or !readable) {
            continue;
        }

        return if (field.many) .many else .one;
    }

    return null;
}

fn kind_among(
    ctx: *Ctx,
    handle: []const u8,
    name: []const u8,
    kinds: []const []const u8,
) Error!?[]const u8 {
    std.debug.assert(handle.len > 0);

    if (name.len == 0 or std.mem.indexOfScalar(u8, name, '.') != null) {
        return null;
    }

    const found = try domain.definition.find(ctx, handle) orelse return null;
    const def = found.def;

    if (def.vault != null) {
        return null;
    }

    for (def.fields) |field| {
        if (!std.mem.eql(u8, field.name, name)) {
            continue;
        }

        // One that varies (by language) keeps its main value under its own name, which is
        // the one a query reads.
        const single = !field.many and !field.encrypted and field.wrapped.len == 0;
        const readable = !model.field.hidden(field.visibility) or
            @import("document/visibility.zig").sees(ctx, field.visibility);

        if (!single or !readable) {
            return null;
        }

        for (kinds) |kind| {
            if (std.mem.eql(u8, field.kind, kind)) {
                return kind;
            }
        }

        return null;
    }

    return null;
}

/// Where a page of a `ListRead` starts: after a record's id, in id order, or at an
/// offset in the list's own order.
pub const ListPage = struct {
    after: ?[]const u8 = null,
    /// Of a list by a field's values (`filter_values`), the records holding one of these
    /// instead: the list read for some values at a time.
    among: ?[]const []const u8 = null,
    /// Only these of the list's records, found before (`store.records.ids_of`).
    ids: ?[]const []const u8 = null,
    offset: u32 = 0,
    limit: u32,
};

/// One page of a read worked out once (`list_read`), with its documents as `run` shows
/// them; `only` as for `list_values`. Its records come without their titles and slugs.
pub fn list_page(
    ctx: *Ctx,
    read: *const ListRead,
    granted: *const Grant,
    page: ListPage,
    only: ?[]const []const u8,
) Error!ListValues {
    std.debug.assert(granted.allows());
    std.debug.assert(page.limit > 0 and page.limit <= list_max);

    var query = read.query orelse return .{
        .records = &.{},
    };

    query.after_id = page.after;
    query.offset = if (page.after == null) page.offset else 0;
    query.limit = page.limit;

    if (page.ids) |ids| {
        query.ids = ids;
        // Each is asked the conditions itself: they were gone through to find it.
        query.way = .walk;
    }

    // A page's records go on as documents only: their titles and slugs are never read. A
    // page in a field's order (`sort`) is read with them, as any list in that order.
    query.named = page.after == null and query.sort != null;

    if (page.among) |among| {
        try narrow_among(ctx.arena, read, &query, among);
    }

    const listed = try crud.list_rows(ctx, granted, query, read.statement);

    if (!read.in.documents) {
        return .{
            .records = listed,
        };
    }

    // Types the page finds beyond the read's own are found in the page's memory: kept
    // for this page only.
    var page_types = read.types;

    return shown_of(ctx, granted, .{
        .in = read.in,
        .records = listed,
        .types = &page_types,
        .only = only,
        .reads = read.children,
    });
}

/// The read's question kept to records holding one of `among` in place of its own
/// `filter_values`: the filter those values make, always the first, given these instead.
fn narrow_among(
    arena: std.mem.Allocator,
    read: *const ListRead,
    query: *store.documents.Query,
    among: []const []const u8,
) Error!void {
    std.debug.assert(among.len > 0 and read.in.filter_values.len > 0);
    std.debug.assert(query.filters.len > 0);
    std.debug.assert(query.filters[0].operator == .any_of);

    const filters = arena.dupe(store.documents.Filter, query.filters) catch {
        return error.OutOfMemory;
    };

    filters[0].values_json = null;
    filters[0].values = among;
    query.filters = filters;
}

/// How many records a list holds, as the caller may read them: its conditions counted by
/// the store, none of them read.
pub fn list_count(ctx: *Ctx, in: List.In, granted: *const Grant) Error!u32 {
    if (in.types.len > 64 << 10 or in.dimensions.pairs.len > 0 or in.slug != null) {
        return error.Invalid;
    }

    std.debug.assert(granted.allows());

    try list_depends(ctx, in);

    return crud.count(ctx, granted, list_input(ctx, in, null));
}

pub const Referrers = struct {
    pub const shape = public.Referrers;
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

        if (in.id.len > 64 << 10) {
            return error.Invalid;
        }

        const page = try crud.referrers(ctx, granted, in.id, in.after);

        return .{
            .referrers = page.referrers,
            .next = page.next,
        };
    }
};

pub const Referrer = crud_module.Referrer;

pub const Validate = struct {
    pub const shape = public.Validate;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        if (in.type.len > 64 << 10) {
            return error.Invalid;
        }

        std.debug.assert(granted.allows());

        return crud.validate(ctx, granted, in.type, (try in.document.to_text(ctx.arena)));
    }
};

pub const Shown = @import("record/shown.zig").Shown(List);
pub const Markers = @import("record/markers.zig").Markers(domain);
pub const Helps = @import("record/help.zig").Helps(domain);
pub const Query = @import("record/query.zig").Query;

pub const Reach = @import("record/reach.zig").Reach;

test {
    _ = @import("record/reach.zig");
    _ = @import("record/help.zig");
    _ = @import("record/many.zig");
    _ = @import("record/flow_tests.zig");
    _ = @import("record/requests_tests.zig");
    _ = @import("record/grant_tests.zig");
    _ = @import("record/access_tests.zig");
    _ = @import("record/sealed_tests.zig");
    _ = @import("record/partial_tests.zig");
    _ = remote_view;
}

pub const operations = [_]type{
    Create,         Get,               Save,           Transition,     Publish,      List,
    Referrers,      Delete,            DiscardChanges, Purge,          Validate,     Shown,
    Query,          Reach,             TransitionMany, DeclineRequest, TransitionAt, Unschedule,
    Markers,        Helps,             HoldBack,       RunScheduled,   Reschedule,   SaveVersion,
    PublishVersion, SaveIntoScheduled, CreateMany,     TakeSealed,
};

pub const TakeSealed = @import("record/taken.zig").TakeSealed;

const SDK = registry.SDK;

fn seed_admin_type(harness: *sdk.testing.Harness) !void {
    var system = harness.ctx(.system);

    std.debug.assert(system.caller == .system);
    std.debug.assert(harness.buffer.len > 0);

    try SDK.bootstrap(&system);
    try fixture.post_type(&system);
}

test "create, get, save with expected_version, transition, list; slugs are unique per type" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();
    try seed_admin_type(&harness);

    var editor = harness.ctx(.{
        .user = .{
            .id = "u_ed",
            .roles = &.{"editor"},
        },
    });
    const first = try SDK.dispatch(
        &editor,
        Create,
        .{
            .type = "post",
            .document = .example_of(example_document),
        },
    );
    try std.testing.expectEqualStrings("draft", first.status);
    try std.testing.expectEqualStrings("hello-world", first.slug.?);

    const second = try SDK.dispatch(
        &editor,
        Create,
        .{
            .type = "post",
            .document = .example_of(example_document),
        },
    );
    try std.testing.expectEqualStrings("hello-world-2", second.slug.?);

    const got = try SDK.dispatch(&editor, Get, .{
        .id = first.id,
    });
    try std.testing.expectEqualStrings("Hello, world", got.record.title);
    try std.testing.expectEqualStrings("u_ed", got.record.created_by.?);
    try std.testing.expectEqual(@as(i64, 1), got.record.version);

    const saved = try SDK.dispatch(&editor, Save, .{
        .id = first.id,
        .document = .example_of("{\"title\":\"Hello again\",\"body\":\"x\"}"),
        .expected_version = 1,
    });
    try std.testing.expectEqual(@as(i64, 2), saved.version);
    try std.testing.expectEqualStrings("hello-world", saved.slug.?);

    const stale = SDK.dispatch(
        &editor,
        Save,
        .{
            .id = first.id,
            .document = .example_of(example_document),
            .expected_version = 1,
        },
    );
    try std.testing.expectError(error.Conflict, stale);

    // A draft saves with its required title left out; publishing it is refused with the
    // field it was about, as every caller is answered.
    _ = try SDK.dispatch(&editor, Save, .{
        .id = first.id,
        .document = .example_of("{\"title\":\"\",\"body\":\"no title\"}"),
    });

    const incomplete = SDK.dispatch(&editor, Transition, .{
        .id = first.id,
        .transition = "publish",
    });

    try std.testing.expectError(error.Invalid, incomplete);
    try std.testing.expectEqualStrings("title", editor.problems[0].field);
    _ = try SDK.dispatch(&editor, Save, .{
        .id = first.id,
        .document = .example_of("{\"title\":\"Hello again\",\"body\":\"x\"}"),
    });

    const published = try SDK.dispatch(&editor, Transition, .{
        .id = first.id,
        .transition = "publish",
    });
    try std.testing.expectEqualStrings("published", published.status);
    try std.testing.expectEqual(@as(i64, 5), published.version);
    const bad_move = SDK.dispatch(&editor, Transition, .{
        .id = first.id,
        .transition = "nope",
    });
    try std.testing.expectError(error.Invalid, bad_move);

    const drafts = try SDK.dispatch(&editor, List, .{
        .type = "post",
        .filters = &.{"status:is:draft"},
    });
    try std.testing.expectEqual(@as(usize, 1), drafts.records.len);
    const everything = try SDK.dispatch(&editor, List, .{
        .type = "post",
        .order = .title_asc,
    });
    try std.testing.expectEqual(@as(usize, 2), everything.records.len);
    try std.testing.expectEqualStrings("Hello again", everything.records[0].title);

    const by_slug = try SDK.dispatch(&editor, List, .{
        .type = "post",
        .slug = "hello-world-2",
    });
    try std.testing.expectEqual(@as(usize, 1), by_slug.records.len);
    try std.testing.expectEqualStrings(second.id, by_slug.records[0].id);
    const no_slug = try SDK.dispatch(&editor, List, .{
        .type = "post",
        .slug = "nope",
    });
    try std.testing.expectEqual(@as(usize, 0), no_slug.records.len);
    const both = SDK.dispatch(&editor, List, .{
        .type = "post",
        .slug = "x",
        .filter_field = "views",
    });
    try std.testing.expectError(error.Invalid, both);
}

test "a unique field refuses a value another record holds; a new record takes defaults" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    try SDK.bootstrap(&system);
    _ = try SDK.dispatch(&system, types.Create, .{
        .definition = try model.content_type.read(
            system.arena,
            \\{"handle":"product","name":"Product","public":true,"title_field":"title","fields":[
            \\{"name":"title","label":"Title","kind":"string","default":"Untitled"},
            \\{"name":"sku","label":"SKU","kind":"string","validation":{"unique":true}},
            \\{"name":"stock","label":"Stock","kind":"integer","default":"5"}]}
            ,
        ),
    });

    var editor = harness.ctx(.{
        .user = .{
            .id = "u_ed",
            .roles = &.{"editor"},
        },
    });
    const first = try SDK.dispatch(&editor, Create, .{
        .type = "product",
        .document = .example_of("{\"sku\":\"A-1\"}"),
    });
    const got = try SDK.dispatch(&editor, Get, .{
        .id = first.id,
    });
    try std.testing.expectEqualStrings("Untitled", got.record.title);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            (try got.document.to_text(std.heap.page_allocator)),
            "\"stock\":5",
        ) != null,
    );

    const taken = SDK.dispatch(&editor, Create, .{
        .type = "product",
        .document = .example_of("{\"title\":\"Other\",\"sku\":\"A-1\"}"),
    });
    try std.testing.expectError(error.Conflict, taken);

    const second = try SDK.dispatch(&editor, Create, .{
        .type = "product",
        .document = .example_of("{\"title\":\"Other\",\"sku\":\"A-2\"}"),
    });
    const kept = try SDK.dispatch(&editor, Save, .{
        .id = second.id,
        .document = .example_of("{\"title\":\"Other\",\"sku\":\"A-2\"}"),
    });
    try std.testing.expectEqual(@as(i64, 2), kept.version);
    const collides = SDK.dispatch(&editor, Save, .{
        .id = second.id,
        .document = .example_of("{\"title\":\"Other\",\"sku\":\"A-1\"}"),
    });
    try std.testing.expectError(error.Conflict, collides);
}

test "a grant for the caller's own records pages over those alone" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();
    try seed_admin_type(&harness);

    var ada = harness.ctx(.{
        .user = .{
            .id = "u_ada",
            .roles = &.{"editor"},
        },
    });
    var bob = harness.ctx(.{
        .user = .{
            .id = "u_bob",
            .roles = &.{"editor"},
        },
    });
    const own: sdk.Grant = .{
        .record_filter = .{
            .flags = .{
                .own_only = true,
            },
        },
    };

    ada.parent = ada.allocate_operation_id();
    bob.parent = bob.allocate_operation_id();

    const mine = try SDK.dispatch(&ada, Create, .{
        .type = "post",
        .document = .example_of(example_document),
    });
    // Bob's is the newest: a filter applied after the limit would leave Ada with nothing.
    _ = try SDK.dispatch(&bob, Create, .{
        .type = "post",
        .document = .example_of("{\"title\":\"Bob's\",\"body\":\"b\"}"),
    });

    const first = try List.run(&ada, .{
        .type = "post",
        .order = .created_desc,
        .limit = 1,
    }, &own);
    try std.testing.expectEqual(@as(usize, 1), first.records.len);
    try std.testing.expectEqualStrings(mine.id, first.records[0].id);

    const theirs = try List.run(&ada, .{
        .type = "post",
        .filters = &.{"created:by:u_bob"},
    }, &own);
    try std.testing.expectEqual(@as(usize, 0), theirs.records.len);
}

test "a slug field that refuses taken slugs: a given one conflicts, a derived one is numbered" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();
    try seed_admin_type(&harness);

    var admin = harness.ctx(.{
        .user = .{
            .id = "u_admin",
            .roles = &.{"admin"},
        },
    });
    var strict = model.content_type.test_post;
    strict.handle = "address";
    strict.name = "Address";
    strict.fields = &.{
        .{
            .validation = .{
                .required = true,
            },
            .name = "title",
            .label = "Title",
            .kind = "string",
        },
        .{
            .validation = .{
                .slug = .{
                    .refuse_taken = true,
                    .reserved = &.{"admin"},
                },
            },
            .name = "slug",
            .label = "Slug",
            .kind = "slug",
            .options = .{
                .source = "title",
            },
        },
    };
    const definition = try model.content_type.encode(harness.fixed.allocator(), strict);
    _ = try SDK.dispatch(&admin, types.Create, .{
        .definition = try model.content_type.read(admin.arena, definition),
    });

    const first = try SDK.dispatch(&admin, Create, .{
        .type = "address",
        .document = .example_of("{\"title\":\"Home\",\"slug\":\"home\"}"),
    });
    const typed = SDK.dispatch(&admin, Create, .{
        .type = "address",
        .document = .example_of("{\"title\":\"Other\",\"slug\":\"home\"}"),
    });
    const derived = try SDK.dispatch(&admin, Create, .{
        .type = "address",
        .document = .example_of("{\"title\":\"Home\"}"),
    });

    try std.testing.expectEqualStrings("home", first.slug.?);
    try std.testing.expectError(error.Conflict, typed);
    try std.testing.expectEqualStrings("home-2", derived.slug.?);

    const kept = try SDK.dispatch(&admin, Create, .{
        .type = "address",
        .document = .example_of("{\"title\":\"Admin\"}"),
    });
    const typed_kept = SDK.dispatch(&admin, Create, .{
        .type = "address",
        .document = .example_of("{\"title\":\"X\",\"slug\":\"admin\"}"),
    });

    try std.testing.expectEqualStrings("admin-2", kept.slug.?);
    try std.testing.expectError(error.Invalid, typed_kept);
}

test "anonymous callers see live records access opens to them; a private type's are closed" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();
    try seed_admin_type(&harness);

    var admin = harness.ctx(.{
        .user = .{
            .id = "u_admin",
            .roles = &.{"admin"},
        },
    });
    var anon = harness.ctx(.anonymous);
    var private = model.content_type.test_post;
    private.handle = "note";
    private.name = "Note";
    private.public = false;
    const private_definition = try model.content_type.encode(harness.fixed.allocator(), private);
    _ = try SDK.dispatch(&admin, types.Create, .{
        .definition = try model.content_type.read(admin.arena, private_definition),
    });

    const draft = try SDK.dispatch(
        &admin,
        Create,
        .{
            .type = "post",
            .document = .example_of(example_document),
        },
    );
    const live = try fixture.published(&admin, "post", "{\"title\":\"Live one\",\"body\":\"y\"}");
    const secret = try fixture.published(&admin, "note", "{\"title\":\"Secret\",\"body\":\"z\"}");

    try std.testing.expectError(error.NotFound, SDK.dispatch(&anon, Get, .{
        .id = draft.id,
    }));
    try std.testing.expectError(error.NotFound, SDK.dispatch(&anon, Get, .{
        .id = secret.id,
    }));
    try std.testing.expectEqualStrings(
        "Live one",
        (try SDK.dispatch(&anon, Get, .{
            .id = live.id,
        })).record.title,
    );

    const listed = try SDK.dispatch(&anon, List, .{
        .type = "post",
    });
    try std.testing.expectEqual(@as(usize, 1), listed.records.len);
    try std.testing.expectEqual(@as(usize, 0), (try SDK.dispatch(&anon, List, .{
        .type = "note",
    })).records.len);
    try std.testing.expectError(
        error.Denied,
        SDK.dispatch(&anon, Create, .{
            .type = "post",
            .document = .example_of(example_document),
        }),
    );

    try std.testing.expectError(error.Denied, SDK.dispatch(&anon, types.List, .{}));
    try std.testing.expectError(
        error.Denied,
        SDK.dispatch(&anon, types.Create, .{
            .definition = try model.content_type.read(anon.arena, private_definition),
        }),
    );

    var editor = harness.ctx(.{
        .user = .{
            .id = "u_ed",
            .roles = &.{"editor"},
        },
    });
    try std.testing.expectError(
        error.Denied,
        SDK.dispatch(&editor, types.Create, .{
            .definition = try model.content_type.read(editor.arena, private_definition),
        }),
    );

    const visible_types = (try SDK.dispatch(&editor, types.List, .{})).types;
    var seen_post = false;
    var seen_note = false;

    for (visible_types) |summary| {
        seen_post = seen_post or std.mem.eql(u8, summary.handle, "post");
        seen_note = seen_note or std.mem.eql(u8, summary.handle, "note");
    }

    try std.testing.expect(seen_post and seen_note);
}

test "list across types: every readable type, the ones named, exclusions, one-type filters" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();
    try seed_admin_type(&harness);

    var admin = harness.ctx(.{
        .user = .{
            .id = "u_admin",
            .roles = &.{"admin"},
        },
    });
    var editor = harness.ctx(.{
        .user = .{
            .id = "u_ed",
            .roles = &.{"editor"},
        },
    });
    var anon = harness.ctx(.anonymous);
    var private = model.content_type.test_post;
    private.handle = "note";
    private.name = "Note";
    private.public = false;
    const private_definition = try model.content_type.encode(harness.fixed.allocator(), private);
    _ = try SDK.dispatch(&admin, types.Create, .{
        .definition = try model.content_type.read(admin.arena, private_definition),
    });
    _ = try SDK.dispatch(&admin, Create, .{
        .type = "post",
        .document = .example_of(example_document),
    });
    _ = try fixture.published(&admin, "post", "{\"title\":\"Live one\",\"body\":\"y\"}");
    _ = try fixture.published(&admin, "note", "{\"title\":\"Secret\",\"body\":\"z\"}");
    _ = try SDK.dispatch(&editor, Create, .{
        .type = "note",
        .document = .example_of("{\"title\":\"Mine\",\"body\":\"m\",\"views\":7}"),
    });

    const everything = try SDK.dispatch(&editor, List, .{
        .order = .title_asc,
    });
    try std.testing.expectEqual(@as(usize, 4), everything.records.len);
    try std.testing.expectEqualStrings("Hello, world", everything.records[0].title);
    try std.testing.expectEqualStrings("note", everything.records[2].type);
    const public_live = try SDK.dispatch(&anon, List, .{});
    try std.testing.expectEqual(@as(usize, 1), public_live.records.len);
    try std.testing.expectEqualStrings("Live one", public_live.records[0].title);

    const named = try SDK.dispatch(&editor, List, .{
        .types = &.{ "post", "note" },
    });
    try std.testing.expectEqual(@as(usize, 4), named.records.len);
    try std.testing.expectEqual(@as(usize, 1), (try SDK.dispatch(&anon, List, .{
        .types = &.{ "post", "note" },
    })).records.len);
    try std.testing.expectError(
        error.Invalid,
        SDK.dispatch(&editor, List, .{
            .type = "post",
            .types = &.{"note"},
        }),
    );

    const not_drafts = try SDK.dispatch(&editor, List, .{
        .filters = &.{"status:not:draft"},
    });
    try std.testing.expectEqual(@as(usize, 2), not_drafts.records.len);
    const by_admin = try SDK.dispatch(&editor, List, .{
        .filters = &.{"created:by:u_admin"},
    });
    try std.testing.expectEqual(@as(usize, 3), by_admin.records.len);
    const saved_by_editor = try SDK.dispatch(&editor, List, .{
        .filters = &.{"updated:by:u_ed"},
    });
    try std.testing.expectEqual(@as(usize, 1), saved_by_editor.records.len);
    try std.testing.expectEqualStrings("Mine", saved_by_editor.records[0].title);
    const mine = try SDK.dispatch(&editor, List, .{
        .filters = &.{"created:by:me"},
    });
    try std.testing.expectEqual(@as(usize, 1), mine.records.len);
    const later = try SDK.dispatch(&editor, List, .{
        .filters = &.{"updated:after:2100-01-01"},
    });
    try std.testing.expectEqual(@as(usize, 0), later.records.len);
    const lately = try SDK.dispatch(&editor, List, .{
        .filters = &.{ "updated:within:24h", "changed:is:none" },
    });
    try std.testing.expectEqual(@as(usize, 4), lately.records.len);
    const mine_lately = try SDK.dispatch(&editor, List, .{
        .filters = &.{ "created:by:me", "created:within:24h" },
    });
    try std.testing.expectEqual(@as(usize, 1), mine_lately.records.len);
    const twice_since: List.In = .{
        .filters = &.{ "created:within:24h", "created:after:2020-01-01" },
    };
    try std.testing.expectError(error.Invalid, SDK.dispatch(&editor, List, twice_since));
    const unknown_filter: List.In = .{
        .filters = &.{"nope:is:x"},
    };
    try std.testing.expectError(error.Invalid, SDK.dispatch(&editor, List, unknown_filter));
    const wrong_operator: List.In = .{
        .filters = &.{"status:within:7d"},
    };
    try std.testing.expectError(error.Invalid, SDK.dispatch(&editor, List, wrong_operator));
    const nobody_me: List.In = .{
        .filters = &.{"created:by:me"},
    };
    try std.testing.expectError(error.Invalid, SDK.dispatch(&anon, List, nobody_me));

    try std.testing.expectError(
        error.Invalid,
        SDK.dispatch(&editor, List, .{
            .filter_field = "views",
            .filter_value = "7",
        }),
    );
    const sevens = try SDK.dispatch(&editor, List, .{
        .type = "note",
        .filter_field = "views",
        .filter_value = "7",
    });
    try std.testing.expectEqual(@as(usize, 1), sevens.records.len);
}

test "list by a type's own fields: clauses on fields, an order by one; one type only" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();
    try seed_admin_type(&harness);

    var admin = harness.ctx(.{
        .user = .{
            .id = "u_admin",
            .roles = &.{"admin"},
        },
    });
    var note = model.content_type.test_post;
    note.handle = "note";
    note.name = "Note";
    _ = try SDK.dispatch(&admin, types.Create, .{
        .definition = note,
    });
    const documents_given = [_][]const u8{
        "{\"title\":\"Alpha\",\"body\":\"<p>a</p>\",\"views\":10}",
        "{\"title\":\"Beta\",\"body\":\"<p>b</p>\",\"views\":30}",
        "{\"title\":\"Gamma\",\"body\":\"<p>c</p>\",\"views\":20}",
    };

    for (documents_given) |given| {
        _ = try SDK.dispatch(&admin, Create, .{
            .type = "post",
            .document = try Json.from_text(std.heap.page_allocator, given),
        });
    }

    const busy = try SDK.dispatch(&admin, List, .{
        .type = "post",
        .filters = &.{ "field.views:at_least:20", "status:is:draft" },
        .sort = "-views",
    });
    try std.testing.expectEqual(@as(usize, 2), busy.records.len);
    try std.testing.expectEqualStrings("Beta", busy.records[0].title);
    try std.testing.expectEqualStrings("Gamma", busy.records[1].title);

    const named = try SDK.dispatch(&admin, List, .{
        .type = "post",
        .filters = &.{"field.title:starts_with:al"},
    });
    try std.testing.expectEqual(@as(usize, 1), named.records.len);

    const by_views = try SDK.dispatch(&admin, List, .{
        .type = "post",
        .sort = "views",
    });
    try std.testing.expectEqualStrings("Alpha", by_views.records[0].title);

    const refused = [_]List.In{
        .{
            .filters = &.{"field.views:more:1"},
        },
        .{
            .type = "post",
            .filters = &.{"field.views:contains:1"},
        },
        .{
            .type = "post",
            .filters = &.{"field.nope:is:1"},
        },
        .{
            .type = "post",
            .sort = "body",
        },
        .{
            .sort = "views",
        },
    };

    for (refused) |in| {
        try std.testing.expectError(error.Invalid, SDK.dispatch(&admin, List, in));
    }
}

test "validate reports problems; filters and search go through the projection" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();
    try seed_admin_type(&harness);

    var editor = harness.ctx(.{
        .user = .{
            .id = "u_ed",
            .roles = &.{"editor"},
        },
    });
    const report = try SDK.dispatch(
        &editor,
        Validate,
        .{
            .type = "post",
            .document = .example_of("{\"body\":1,\"extra\":true}"),
        },
    );
    try std.testing.expect(!report.valid);
    try std.testing.expectEqual(@as(usize, 3), report.problems.len);

    _ = try SDK.dispatch(
        &editor,
        Create,
        .{
            .type = "post",
            .document = .example_of("{\"title\":\"Ten\",\"body\":\"about apples\",\"views\":10}"),
        },
    );
    _ = try SDK.dispatch(
        &editor,
        Create,
        .{
            .type = "post",
            .document = .example_of("{\"title\":\"Twenty\",\"body\":\"about pears\",\"views\":20}"),
        },
    );

    const tens = try SDK.dispatch(
        &editor,
        List,
        .{
            .type = "post",
            .filter_field = "views",
            .filter_value = "10",
        },
    );
    try std.testing.expectEqual(@as(usize, 1), tens.records.len);
    try std.testing.expectEqualStrings("Ten", tens.records[0].title);

    const pears = try SDK.dispatch(&editor, List, .{
        .type = "post",
        .search = "pears",
    });
    try std.testing.expectEqual(@as(usize, 1), pears.records.len);
    try std.testing.expectEqualStrings("Twenty", pears.records[0].title);

    const not_filterable = SDK.dispatch(
        &editor,
        List,
        .{
            .type = "post",
            .filter_field = "body",
            .filter_value = "x",
        },
    );
    try std.testing.expectError(error.Invalid, not_filterable);
}

test "slug comes from the slug field's source; type update re-indexes existing records" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var admin = harness.ctx(.{
        .user = .{
            .id = "u_admin",
            .roles = &.{"admin"},
        },
    });
    const definition =
        \\{"handle":"person","name":"Person","title_field":"name",
        \\ "fields":[{"name":"name","label":"Name","kind":"string","validation":{"required":true}},
        \\ {"name":"handle","label":"Handle","kind":"slug","options":{"source":"name"}},
        \\ {"name":"age","label":"Age","kind":"integer"}]}
    ;
    _ = try SDK.dispatch(&admin, types.Create, .{
        .definition = try model.content_type.read(admin.arena, definition),
    });

    const ada_document = "{\"name\":\"Ada L.\",\"age\":36}";
    const ada = try SDK.dispatch(&admin, Create, .{
        .type = "person",
        .document = try Json.from_text(std.heap.page_allocator, ada_document),
    });
    try std.testing.expectEqualStrings("ada-l", ada.slug.?);

    const explicit = try SDK.dispatch(&admin, Create, .{
        .type = "person",
        .document = .example_of("{\"name\":\"Grace\",\"handle\":\"amazing-grace\",\"age\":45}"),
    });
    try std.testing.expectEqualStrings("amazing-grace", explicit.slug.?);

    const by_age: List.In = .{
        .type = "person",
        .filter_field = "age",
        .filter_value = "36",
    };
    const thirty_six = try SDK.dispatch(&admin, List, by_age);
    try std.testing.expectEqual(@as(usize, 1), thirty_six.records.len);
    try std.testing.expectEqualStrings("Ada L.", thirty_six.records[0].title);

    const widened =
        \\{"handle":"person","name":"Person","title_field":"name",
        \\ "fields":[{"name":"name","label":"Name","kind":"string","validation":{"required":true}},
        \\ {"name":"handle","label":"Handle","kind":"slug","options":{"source":"name"}},
        \\ {"name":"age","label":"Age","kind":"number"}]}
    ;
    const evolved = try SDK.dispatch(
        &admin,
        types.Update,
        .{
            .type = "person",
            .definition = try model.content_type.read(admin.arena, widened),
        },
    );
    try std.testing.expectEqual(@as(u32, 2), evolved.records_rewritten);

    const as_number: List.In = .{
        .type = "person",
        .filter_field = "age",
        .filter_value = "36",
    };
    try std.testing.expectEqual(
        @as(usize, 1),
        (try SDK.dispatch(&admin, List, as_number)).records.len,
    );

    const narrowed =
        \\{"handle":"person","name":"Person","title_field":"name",
        \\ "fields":[{"name":"name","label":"Name","kind":"string","validation":{"required":true}},
        \\ {"name":"handle","label":"Handle","kind":"slug","options":{"source":"name"}}]}
    ;
    const refused = SDK.dispatch(
        &admin,
        types.Update,
        .{
            .type = "person",
            .definition = try model.content_type.read(admin.arena, narrowed),
        },
    );
    try std.testing.expectError(error.Failed, refused);
    try std.testing.expectEqualStrings("ContentHeld", admin.failure.?.name);
    try std.testing.expect(std.mem.indexOf(u8, admin.failure.?.message, "drop_content") != null);

    const dropped = try SDK.dispatch(&admin, types.Update, .{
        .type = "person",
        .definition = try model.content_type.read(admin.arena, narrowed),
        .drop_content = true,
    });
    try std.testing.expectEqual(@as(u32, 2), dropped.values_dropped);

    const shape =
        \\{"handle":"person","name":"Person","title_field":"name",
        \\ "fields":[{"name":"name","label":"Name","kind":"reference","options":{"to":["x"]}},
        \\ {"name":"handle","label":"Handle","kind":"slug","options":{"source":"name"}}]}
    ;
    const invalid = SDK.dispatch(&admin, types.Update, .{
        .type = "person",
        .definition = try model.content_type.read(admin.arena, shape),
    });
    try std.testing.expectError(error.Invalid, invalid);

    // A field whose values can't become its new kind: refused while it holds any, named,
    // with both kinds; one holding none changes; drop_content deletes them first.
    const with_nick =
        \\{"handle":"person","name":"Person","title_field":"name",
        \\ "fields":[{"name":"name","label":"Name","kind":"string","validation":{"required":true}},
        \\ {"name":"handle","label":"Handle","kind":"slug","options":{"source":"name"}},
        \\ {"name":"nick","label":"Nick","kind":"string"},
        \\ {"name":"alias","label":"Alias","kind":"string"}]}
    ;
    const as_references =
        \\{"handle":"person","name":"Person","title_field":"name",
        \\ "fields":[{"name":"name","label":"Name","kind":"string","validation":{"required":true}},
        \\ {"name":"handle","label":"Handle","kind":"slug","options":{"source":"name"}},
        \\ {"name":"nick","label":"Nick","kind":"reference","options":{"to":["person"]}},
        \\ {"name":"alias","label":"Alias","kind":"reference","options":{"to":["person"]}}]}
    ;

    _ = try SDK.dispatch(&admin, types.Update, .{
        .type = "person",
        .definition = try model.content_type.read(admin.arena, with_nick),
    });
    _ = try SDK.dispatch(&admin, Create, .{
        .type = "person",
        .document = .example_of("{\"name\":\"Zed\",\"nick\":\"Z\"}"),
    });

    const kind_refused = SDK.dispatch(&admin, types.Update, .{
        .type = "person",
        .definition = try model.content_type.read(admin.arena, as_references),
    });

    try std.testing.expectError(error.Invalid, kind_refused);
    try std.testing.expectEqualStrings("nick", admin.problems[0].field);
    try std.testing.expect(std.mem.startsWith(
        u8,
        admin.problems[0].message,
        "`nick` changes from string to reference, and the 1 value(s)",
    ));

    const converted = try SDK.dispatch(&admin, types.Update, .{
        .type = "person",
        .definition = try model.content_type.read(admin.arena, as_references),
        .drop_content = true,
    });

    try std.testing.expectEqual(@as(u32, 1), converted.values_dropped);
}

test "referrers: reverse index of reference values, filtered by what the caller may read" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();
    try seed_admin_type(&harness);

    var editor = harness.ctx(.{
        .user = .{
            .id = "u_ed",
            .roles = &.{"editor"},
        },
    });
    const target = try SDK.dispatch(
        &editor,
        Create,
        .{
            .type = "post",
            .document = .example_of(example_document),
        },
    );
    const pointing_document = try std.fmt.allocPrint(
        harness.fixed.allocator(),
        "{{\"title\":\"Pointing\",\"body\":\"x\",\"tags\":[\"{s}\"]}}",
        .{target.id},
    );
    const pointing = try SDK.dispatch(
        &editor,
        Create,
        .{
            .type = "post",
            .document = try Json.from_text(std.heap.page_allocator, pointing_document),
        },
    );

    const found = try SDK.dispatch(&editor, Referrers, .{
        .id = target.id,
    });
    try std.testing.expectEqual(@as(usize, 1), found.referrers.len);
    try std.testing.expectEqualStrings(pointing.id, found.referrers[0].record_id);
    try std.testing.expectEqualStrings("tags", found.referrers[0].field);

    var anon = harness.ctx(.anonymous);
    const hidden = try SDK.dispatch(&anon, Referrers, .{
        .id = target.id,
    });
    try std.testing.expectEqual(@as(usize, 0), hidden.referrers.len);
}

test "adding a slug field to a type backfills existing records, duplicates get suffixes" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var admin = harness.ctx(.{
        .user = .{
            .id = "u_admin",
            .roles = &.{"admin"},
        },
    });
    const without =
        \\{"handle":"hotel","name":"Hotel","title_field":"name",
        \\ "fields":[{"name":"name","label":"Name","kind":"string","validation":{"required":true}}]}
    ;
    _ = try SDK.dispatch(&admin, types.Create, .{
        .definition = try model.content_type.read(admin.arena, without),
    });
    const abc: Create.In = .{
        .type = "hotel",
        .document = .example_of("{\"name\":\"ABC\"}"),
    };
    const first = try SDK.dispatch(&admin, Create, abc);
    const second = try SDK.dispatch(&admin, Create, abc);
    try std.testing.expect(first.slug == null);

    const with_slug =
        \\{"handle":"hotel","name":"Hotel","title_field":"name",
        \\ "fields":[{"name":"name","label":"Name","kind":"string","validation":{"required":true}},
        \\ {"name":"slug","label":"Slug","kind":"slug","options":{"source":"name"}}]}
    ;
    const updated = try SDK.dispatch(&admin, types.Update, .{
        .type = "hotel",
        .definition = try model.content_type.read(admin.arena, with_slug),
    });
    try std.testing.expectEqual(@as(u32, 2), updated.records_rewritten);

    const one = try SDK.dispatch(&admin, Get, .{
        .id = first.id,
    });
    const two = try SDK.dispatch(&admin, Get, .{
        .id = second.id,
    });
    const slugs = [_][]const u8{ one.record.slug.?, two.record.slug.? };
    const has_plain = std.mem.eql(u8, slugs[0], "abc") or std.mem.eql(u8, slugs[1], "abc");
    const has_suffixed = std.mem.eql(u8, slugs[0], "abc-2") or std.mem.eql(u8, slugs[1], "abc-2");
    try std.testing.expect(has_plain and has_suffixed);
}

test "terms fields: a type opts into a taxonomy, records file under terms, ancestors count" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();
    try seed_admin_type(&harness);

    var admin = harness.ctx(.{
        .user = .{
            .id = "u_admin",
            .roles = &.{"admin"},
        },
    });
    const term_operations = @import("term.zig");
    const unknown_taxonomy = SDK.dispatch(&admin, types.Create, .{
        .definition = try model.content_type.read(
            admin.arena,
            \\{"handle":"article","name":"Article","fields":[
            \\{"name":"title","label":"Title","kind":"string","validation":{"required":true}},
            \\{"name":"topics","label":"Topics","kind":"terms","many":true,
            \\"options":{"taxonomy":"topics"}}]}
            ,
        ),
    });
    try std.testing.expectError(error.Invalid, unknown_taxonomy);

    _ = try SDK.dispatch(&admin, taxonomies.Create, .{
        .definition = taxonomies.example_definition,
    });
    _ = try SDK.dispatch(&admin, types.Create, .{
        .definition = try model.content_type.read(
            admin.arena,
            \\{"handle":"article","name":"Article","public":true,"fields":[
            \\{"name":"title","label":"Title","kind":"string","validation":{"required":true}},
            \\{"name":"topics","label":"Topics","kind":"terms","many":true,
            \\"options":{"taxonomy":"topics"}}]}
            ,
        ),
    });
    const tech = try term_operations.published(&admin, .{
        .taxonomy = "topics",
        .document = .example_of("{\"name\":\"Technology\"}"),
    });
    const engineering = try term_operations.published(&admin, .{
        .taxonomy = "topics",
        .document = .example_of("{\"name\":\"Engineering\"}"),
        .parent = tech.id,
    });
    const art = try term_operations.published(&admin, .{
        .taxonomy = "topics",
        .document = .example_of("{\"name\":\"Art\"}"),
    });

    const filed = try std.fmt.allocPrint(
        harness.fixed.allocator(),
        "{{\"title\":\"Filed\",\"topics\":[\"{s}\"]}}",
        .{engineering.id},
    );
    const record = try fixture.published(&admin, "article", filed);
    const painted = try std.fmt.allocPrint(
        harness.fixed.allocator(),
        "{{\"title\":\"Painted\",\"topics\":[\"{s}\"]}}",
        .{art.id},
    );
    _ = try fixture.published(&admin, "article", painted);

    const under_tech = try SDK.dispatch(&admin, List, .{
        .type = "article",
        .filter_field = "topics",
        .filter_value = tech.id,
    });
    try std.testing.expectEqual(@as(usize, 1), under_tech.records.len);
    try std.testing.expectEqualStrings("Filed", under_tech.records[0].title);
    const under_art = try SDK.dispatch(&admin, List, .{
        .type = "article",
        .filter_field = "topics",
        .filter_value = art.id,
    });
    try std.testing.expectEqual(@as(usize, 1), under_art.records.len);

    const got = try SDK.dispatch(&admin, Get, .{
        .id = record.id,
    });
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            (try got.document.to_text(std.heap.page_allocator)),
            engineering.id,
        ) != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, (try got.document.to_text(std.heap.page_allocator)), tech.id) == null,
    );

    const missing = SDK.dispatch(&admin, Create, .{
        .type = "article",
        .document = .example_of("{\"title\":\"Lost\",\"topics\":[\"nope\"]}"),
    });
    try std.testing.expectError(error.Invalid, missing);
    try std.testing.expectError(
        error.Conflict,
        SDK.dispatch(&admin, term_operations.Purge, .{
            .id = tech.id,
        }),
    );

    const moved = try SDK.dispatch(&admin, term_operations.Save, .{
        .id = engineering.id,
        .document = .example_of("{\"name\":\"Engineering\"}"),
        .parent = art.id,
    });
    try std.testing.expectEqualStrings(art.id, moved.parent.?);
    const under_tech_after = try SDK.dispatch(&admin, List, .{
        .type = "article",
        .filter_field = "topics",
        .filter_value = tech.id,
    });
    try std.testing.expectEqual(@as(usize, 0), under_tech_after.records.len);
    const under_art_after = try SDK.dispatch(&admin, List, .{
        .type = "article",
        .filter_field = "topics",
        .filter_value = art.id,
    });
    try std.testing.expectEqual(@as(usize, 2), under_art_after.records.len);
    const purged = try SDK.dispatch(&admin, term_operations.Purge, .{
        .id = tech.id,
    });
    try std.testing.expect(purged.purged);
}

test "a type filed under a taxonomy gets its implicit terms field; taking it off keeps terms" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();
    try seed_admin_type(&harness);

    var admin = harness.ctx(.{
        .user = .{
            .id = "u_admin",
            .roles = &.{"admin"},
        },
    });
    const arena = harness.fixed.allocator();
    const term_operations = @import("term.zig");
    _ = try SDK.dispatch(&admin, taxonomies.Create, .{
        .definition = try model.content_type.read(
            admin.arena,
            \\{"handle":"topics","name":"Topics","public":true,"title_field":"name",
            \\ "fields":[{"name":"name","label":"Name","kind":"string",
            \\ "validation":{"required":true}}]}
            ,
        ),
    });
    const naming_types = SDK.dispatch(&admin, taxonomies.Create, .{
        .definition = try model.content_type.read(
            admin.arena,
            \\{"handle":"tags","name":"Tags","taxonomies":[{"taxonomy":"topics"}],
            \\ "fields":[{"name":"name","label":"Name","kind":"string"}]}
            ,
        ),
    });
    try std.testing.expectError(error.Invalid, naming_types);

    const bare = try registry.SDK.dispatch(&admin, types.Get, .{
        .type = "post",
    });
    var filed_def = bare.definition;
    filed_def.taxonomies = &.{.{
        .taxonomy = "nope",
    }};
    const unknown = SDK.dispatch(&admin, types.Update, .{
        .type = "post",
        .definition = filed_def,
    });
    try std.testing.expectError(error.Invalid, unknown);

    filed_def.taxonomies = &.{.{
        .taxonomy = "topics",
    }};
    const filed_text = try model.content_type.encode(arena, filed_def);
    _ = try SDK.dispatch(&admin, types.Update, .{
        .type = "post",
        .definition = try model.content_type.read(admin.arena, filed_text),
    });

    const post = try registry.SDK.dispatch(&admin, types.Get, .{
        .type = "post",
    });
    const last = post.definition.fields[post.definition.fields.len - 1];
    try std.testing.expectEqualStrings("topics", last.name);
    try std.testing.expect(last.locked and last.many);
    try std.testing.expectEqualStrings("topics", last.options.taxonomy);

    const tech = try term_operations.published(&admin, .{
        .taxonomy = "topics",
        .document = .example_of("{\"name\":\"Technology\"}"),
    });
    const filed = try std.fmt.allocPrint(
        arena,
        "{{\"title\":\"Filed\",\"body\":\"x\",\"topics\":[\"{s}\"]}}",
        .{tech.id},
    );
    const record = try SDK.dispatch(&admin, Create, .{
        .type = "post",
        .document = try Json.from_text(arena, filed),
    });
    const got = try SDK.dispatch(&admin, Get, .{
        .id = record.id,
    });
    try std.testing.expect(std.mem.indexOf(u8, (try got.document.to_text(arena)), tech.id) != null);

    // The definition sent back whole, implicit field and all, changes nothing.
    const sent_back = try model.content_type.encode(arena, post.definition);
    const kept = try SDK.dispatch(&admin, types.Update, .{
        .type = "post",
        .definition = try model.content_type.read(admin.arena, sent_back),
    });
    try std.testing.expectEqual(@as(u32, 0), kept.values_dropped);
    const stored = try registry.SDK.dispatch(&admin, types.Get, .{
        .type = "post",
    });
    try std.testing.expectEqual(post.definition.fields.len, stored.definition.fields.len);

    // Taken off, the field goes and the record reads without it; ticked again, it is back.
    _ = try SDK.dispatch(&admin, types.Update, .{
        .type = "post",
        .definition = bare.definition,
    });
    const off = try registry.SDK.dispatch(&admin, types.Get, .{
        .type = "post",
    });
    try std.testing.expectEqual(post.definition.fields.len - 1, off.definition.fields.len);
    const after = try SDK.dispatch(&admin, Get, .{
        .id = record.id,
    });
    try std.testing.expect(
        std.mem.indexOf(u8, (try after.document.to_text(arena)), tech.id) == null,
    );

    _ = try SDK.dispatch(&admin, types.Update, .{
        .type = "post",
        .definition = try model.content_type.read(admin.arena, filed_text),
    });
    const back = try SDK.dispatch(&admin, Get, .{
        .id = record.id,
    });
    try std.testing.expect(
        std.mem.indexOf(u8, (try back.document.to_text(arena)), tech.id) != null,
    );
}
