//! A document: parsing and validating it, assembling it from rows, titles and slugs,
//! filters, and keeping the old live copy as a revision.

const std = @import("std");
const currencies = @import("../../sdk/site_currencies.zig");
const sdk = @import("../../sdk.zig");
const model = @import("../../model.zig");
const registry = @import("../../server/registry.zig");
const slugs = @import("../../lib/text.zig");
const site_dimensions = @import("../dimensions.zig");
const store = @import("../../store.zig");
const jobs = @import("../../sdk/jobs.zig");

const Ctx = sdk.Ctx;
const Error = sdk.Error;
const Def = store.definitions.Def;
const Record = store.documents.Record;
const document_rules = model.document;
const Value = std.json.Value;
pub const Problem = model.field.Problem;

pub fn Of(comptime Domain: type) type {
    return struct {
        const documents = Domain.documents;
        const values = Domain.values;
        const definitions = Domain.definition;

        /// The document text as a validated value; a new document (`fresh`) first takes
        /// the defaults of the fields it leaves out. A draft (`drafting`) may leave required
        /// values out: they are asked for when it goes live (`refuse_incomplete`).
        pub fn parse_document(
            ctx: *Ctx,
            given: Def,
            text: []const u8,
            fresh: bool,
            drafting: bool,
        ) Error!Value {
            std.debug.assert(given.fields.len <= model.field.fields_max);
            std.debug.assert(ctx.now_ms >= 0);

            // A record sealed end to end holds its title alone here.
            const def = try @import("sealing.zig").stored_def(ctx, given);

            if (text.len == 0 or text.len > documents.document_bytes_max) {
                return error.Invalid;
            }

            const parsed = @import("../../lib/json.zig").parse(
                std.json.Value,
                ctx.arena,
                text,
                .{},
            ) catch {
                return error.Invalid;
            };

            return checked_document(ctx, def, parsed, fresh, drafting);
        }

        /// A document already a tree (a save's merge, a value handed over) validated as
        /// `parse_document` validates text: no text written to be parsed again. `def` as
        /// `stored_def` gives it.
        pub fn checked_document(
            ctx: *Ctx,
            def: Def,
            given: Value,
            fresh: bool,
            drafting: bool,
        ) Error!Value {
            var parsed = given;
            const known = registry.kinds(ctx);

            if (parsed == .object) {
                try model.normalize.apply(known, def.fields, ctx.arena, &parsed.object);
            }

            if (fresh and parsed == .object) {
                try model.defaults.apply(known, def.fields, ctx.arena, &parsed.object, .{
                    .now_ms = ctx.now_ms,
                    .zone = try jobs.zone_rule(ctx),
                });
            }

            try refuse_problems(ctx, def, parsed, drafting);
            try currencies.refuse_others(ctx, def.fields, parsed);

            return parsed;
        }

        /// A document going live checked whole, a required value or the title left out among
        /// the rest.
        pub fn refuse_incomplete(ctx: *Ctx, given: Def, document: Value) Error!void {
            std.debug.assert(document == .object);
            std.debug.assert(given.fields.len <= model.field.fields_max);

            const def = try @import("sealing.zig").stored_def(ctx, given);

            try refuse_problems(ctx, def, document, false);
            _ = try titled(ctx, def, document, false);
        }

        fn refuse_problems(ctx: *Ctx, def: Def, parsed: Value, drafting: bool) Error!void {
            std.debug.assert(def.fields.len <= model.field.fields_max);
            std.debug.assert(ctx.now_ms >= 0);

            var problems: model.field.Problems = .{
                .reader = ctx,
                .drafting = drafting,
            };
            const known = registry.kinds(ctx);
            const active = model.field_group.applies(def.group, .{
                .destination = if (comptime std.mem.eql(
                    u8,
                    Domain.namespace,
                    "term",
                )) .taxonomy else if (def.kind == .settings) .settings else .content,
                .type = def.handle,
            });
            model.validate.validate_document(
                known,
                try model.field_group.checked_fields(
                    ctx.arena,
                    def.fields,
                    active,
                ),
                parsed,
                ctx.now_ms,
                &problems,
            );

            if (!problems.is_empty()) {
                return ctx.refuse(try refusal_of(ctx, &problems));
            }
        }

        pub fn document_of(
            ctx: *Ctx,
            record_id: []const u8,
            slot: []const u8,
            def: Def,
        ) Error!std.json.Value {
            std.debug.assert(record_id.len > 0);
            std.debug.assert(def.fields.len <= model.field.fields_max);

            const stored = try values.read(ctx.db, ctx.arena, record_id, slot);
            const rows = try @import("sealing.zig").opened(ctx, def, record_id, stored);

            return try document_rules.assemble(registry.kinds(ctx), ctx.arena, def.fields, rows);
        }

        /// A value of a unique field is held by no other document of the definition:
        /// refused as a conflict when it is. Top-level single text or whole-number fields
        /// only, which is all a unique field can be; a pending copy is checked again when
        /// it goes live.
        pub fn refuse_taken_values(
            ctx: *Ctx,
            type_id: []const u8,
            def: Def,
            document: std.json.Value,
            own_id: ?[]const u8,
        ) Error!void {
            std.debug.assert(type_id.len > 0);
            std.debug.assert(document == .object);

            for (def.fields) |field| {
                if (!field.validation.unique) {
                    continue;
                }

                const value = document.object.get(field.name) orelse continue;
                const name = field.name;
                const except = own_id orelse "";
                const holder = switch (value) {
                    .string => |text| if (text.len == 0)
                        null
                    else
                        try values.find_by_text(ctx.db, ctx.arena, type_id, name, text, except),
                    .integer => |number| try values.find_by_integer(
                        ctx.db,
                        ctx.arena,
                        type_id,
                        name,
                        number,
                        except,
                    ),
                    else => null,
                };

                if (holder) |other| {
                    if (own_id == null or !std.mem.eql(u8, other, own_id.?)) {
                        return error.Conflict;
                    }
                }
            }
        }

        /// A reference field that takes live documents only refuses a pointer at
        /// anything else.
        pub fn refuse_unpublished_targets(ctx: *Ctx, def: Def, document: Value) Error!void {
            std.debug.assert(document == .object);
            std.debug.assert(def.fields.len <= model.field.fields_max);

            const has_targets = model.field.contains_kind(def.fields, "reference") or
                model.field.contains_kind(def.fields, "user");

            if (!has_targets) {
                return;
            }

            const Checking = struct {
                ctx: *Ctx,
                fields: []const model.field.Def,
                failed: ?Error = null,

                // Each pointer checked as the walk reaches it: nothing is held for the
                // whole document.
                fn row(context: *anyopaque, item: model.document.Flat) model.document.Error!void {
                    const checking: *@This() = @ptrCast(@alignCast(context));

                    std.debug.assert(item.field.len > 0);

                    if (item.column != .ref) {
                        return;
                    }

                    const field = model.document.find_path(checking.fields, item.field) orelse {
                        return error.Invalid;
                    };
                    const reference = std.mem.eql(u8, field.kind, "reference");
                    const user = std.mem.eql(u8, field.kind, "user");
                    const narrowed = field.validation.reference.live_only or
                        field.validation.reference.public_only;

                    if (user or (reference and narrowed)) {
                        refuse_target(checking.ctx, field.*, item.value.text) catch |err| {
                            checking.failed = err;
                            return error.Invalid;
                        };
                    }
                }
            };
            var checking: Checking = .{
                .ctx = ctx,
                .fields = def.fields,
            };

            _ = model.document.each_row(registry.kinds(ctx), def.fields, document, .{
                .context = &checking,
                .row = Checking.row,
            }) catch |err| {
                if (checking.failed) |failure| {
                    return failure;
                }

                return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
            };
        }

        /// A value a field must hold in a dimension (`site_dimensions.required_of`) left empty
        /// is refused as the record goes live, each under its own key (`headline@language=pl`):
        /// `Required in Polski`; never in a combination the record holds back (`held_back`).
        /// Saving a draft never is.
        pub fn refuse_missing_required(
            ctx: *Ctx,
            def: Def,
            document: Value,
            held_back: []const u8,
        ) Error!void {
            std.debug.assert(document == .object);
            std.debug.assert(def.fields.len <= model.field.fields_max);

            var problems: model.field.Problems = .{
                .reader = ctx,
            };

            for (def.fields) |field| {
                if (field.dimensions.len == 0 or model.field.is_layout(field.kind)) {
                    continue;
                }

                for (try site_dimensions.required_of(ctx, field)) |required| {
                    const pair: model.dimension.Pair = .{
                        .dimension = required.dimension,
                        .code = required.code,
                    };
                    const key = try model.dimension.key_of(ctx.arena, field.name, &.{pair});
                    const combination = model.dimension.split(key).combination;
                    const kept = model.dimension.live.held(held_back, combination);

                    if (kept or filled(document.object.get(key))) {
                        continue;
                    }

                    const message = std.fmt.allocPrint(
                        ctx.arena,
                        "Required in {s}",
                        .{required.label},
                    ) catch return error.OutOfMemory;

                    problems.add(key, message);
                }
            }

            if (!problems.is_empty()) {
                return ctx.refuse(try refusal_of(ctx, &problems));
            }
        }

        fn refuse_target(ctx: *Ctx, field: model.field.Def, id: []const u8) Error!void {
            if (id.len > model.validate.id_len_max) {
                return error.Invalid;
            }

            std.debug.assert(ctx.db.transaction_depth >= 1);

            if (std.mem.eql(u8, field.kind, "user")) {
                if (try store.users.find_by_id(ctx.db, ctx.arena, id) == null) {
                    return error.Invalid;
                }
                return;
            }

            if (id.len == 0) {
                return;
            }

            const target = try store.records.get(ctx.db, ctx.arena, id) orelse return error.Invalid;

            if (field.validation.reference.public_only) {
                const target_type = try store.content_types.get_by_id(
                    ctx.db,
                    ctx.arena,
                    target.type_id,
                ) orelse return error.Invalid;
                if (!target_type.def.public or target_type.def.kind != .record) {
                    return error.Invalid;
                }
            }

            const live = try @import("../status.zig").is_live(ctx, target.status);

            if (field.validation.reference.live_only and !live) {
                return error.Invalid;
            }
        }

        /// What purging a document does to the fields that point at it: refused as a
        /// conflict when any of them blocks, else the pointers of the fields that clear
        /// are removed and the rest stay as they are.
        pub fn unlink_or_block(ctx: *Ctx, target_id: []const u8) Error!void {
            std.debug.assert(target_id.len > 0);
            std.debug.assert(ctx.db.transaction_depth >= 1);

            const pointing = try values.referrers(ctx.db, ctx.arena, target_id, .live);
            var clears = false;

            for (pointing) |referrer| {
                const source = referrer.record_id;
                const row = try documents.get(ctx.db, ctx.arena, source) orelse continue;
                const type_row = try definitions.find(ctx, row.type_id) orelse continue;
                const fields = type_row.def.fields;
                const field = document_rules.find_path(fields, referrer.field) orelse continue;

                switch (field.options.reference.on_delete) {
                    .block => return error.Conflict,
                    .clear => clears = true,
                    .keep => {},
                }
            }

            if (clears) {
                _ = try values.delete_references(ctx.db, target_id);
            }
        }

        /// The slug for a write: the document's own when set, else the current one on
        /// save, else derived from the slug field's source or the title; suffixed until
        /// unique per definition. Null when the definition has no slug field. Sets it
        /// into the document. A slug locked on publish keeps its current value on a live
        /// document whatever the document says.
        pub fn unique_slug(
            ctx: *Ctx,
            type_id: []const u8,
            def: Def,
            document: *std.json.Value,
            title: []const u8,
            own_id: ?[]const u8,
            live: bool,
        ) Error!?[]const u8 {
            std.debug.assert(document.* == .object);
            std.debug.assert(type_id.len > 0);

            const slug_field = document_rules.slug_field_of(def) orelse return null;
            const given = document.object.get(slug_field.name);
            const locked = live and slug_field.options.slug.lock_on_publish;
            var base: []const u8 = undefined;
            var given_text = false;

            if (locked and try current_slug(ctx, own_id, slug_field.name) != null) {
                const kept = (try current_slug(ctx, own_id, slug_field.name)).?;

                try put_slug(ctx, document, slug_field.name, kept);

                return kept;
            }

            if (given != null and given.? == .string and given.?.string.len > 0) {
                base = given.?.string;
                given_text = true;
            } else if (try current_slug(ctx, own_id, slug_field.name)) |kept| {
                try put_slug(ctx, document, slug_field.name, kept);

                return kept;
            } else {
                const source = document_rules.slug_source(def, slug_field, document.*, title);
                base = try slugs.slugify(ctx.arena, source);
            }

            // A draft with nothing to make one from has no slug yet: the first save that
            // has a title makes it.
            if (base.len == 0) {
                return null;
            }

            var candidate = base;
            var attempt: u32 = 1;

            while (attempt <= slugs.attempts_max) : (attempt += 1) {
                const holder = try values.find_by_text(
                    ctx.db,
                    ctx.arena,
                    type_id,
                    slug_field.name,
                    candidate,
                    own_id orelse "",
                );
                const taken_by_other = holder != null and
                    (own_id == null or !std.mem.eql(u8, holder.?, own_id.?));
                // A slug the site keeps is never anyone's: a derived one is numbered past it
                // (a given one was refused when the document was checked).
                const kept = model.field.options.contains(
                    slug_field.validation.slug.reserved,
                    candidate,
                );

                if (!taken_by_other and !kept) {
                    try put_slug(ctx, document, slug_field.name, candidate);

                    return candidate;
                }

                if (given_text and slug_field.validation.slug.refuse_taken) {
                    return error.Conflict;
                }

                candidate = try slugs.with_suffix(ctx.arena, base, attempt + 1);
            }

            return error.Conflict;
        }

        /// A file field that may not be replaced or emptied (`.options.media.replaceable`,
        /// `.removable`) keeps the file the record holds: a write changing it is refused
        /// beside the field, unless its own plugin or Publr writes it.
        pub fn refuse_held_files(
            ctx: *Ctx,
            def: Def,
            document: std.json.Value,
            id: []const u8,
        ) Error!void {
            std.debug.assert(document == .object);
            std.debug.assert(id.len > 0);

            if (ctx.caller == .system or ctx.caller == .plugin) {
                return;
            }

            for (def.fields) |field| {
                const held = field.options.media;

                if (held.replaceable and held.removable) {
                    continue;
                }

                const kept = try current_slug(ctx, id, field.name) orelse continue;

                if (kept.len == 0) {
                    continue;
                }

                const given = document.object.get(field.name);
                const now = if (given != null and given.? == .string) given.?.string else "";

                if (std.mem.eql(u8, now, kept)) {
                    continue;
                }

                const message = if (now.len == 0 and !held.removable)
                    "This file stays with the record; it cannot be removed."
                else if (now.len > 0 and !held.replaceable)
                    "This file stays with the record; it cannot be replaced."
                else
                    continue;

                const uploads = @import("../../sdk/uploads.zig");

                return ctx.refuse(try uploads.problem(ctx, field.name, message));
            }
        }

        fn current_slug(ctx: *Ctx, own_id: ?[]const u8, path: []const u8) Error!?[]const u8 {
            std.debug.assert(path.len > 0);
            std.debug.assert(ctx.now_ms >= 0);

            const id = own_id orelse return null;
            const slot = slot_in_use(ctx, id);

            return try values.read_text(ctx.db, ctx.arena, id, slot, path);
        }

        fn put_slug(
            ctx: *Ctx,
            document: *std.json.Value,
            name: []const u8,
            slug: []const u8,
        ) Error!void {
            std.debug.assert(document.* == .object);
            std.debug.assert(slug.len > 0);

            const key = try ctx.arena.dupe(u8, name);

            try document.object.put(ctx.arena, key, .{
                .string = slug,
            });
        }

        /// Where a document's edits currently live: its pending copy when one exists,
        /// else live.
        pub fn slot_in_use(ctx: *Ctx, id: []const u8) []const u8 {
            std.debug.assert(id.len > 0);
            std.debug.assert(ctx.now_ms >= 0);

            const parked = values.has_slot(ctx.db, id, values.pending) catch false;

            return if (parked) values.pending else values.live;
        }

        /// Keep the live document as a revision before it is replaced.
        pub fn snapshot_live(ctx: *Ctx, row: Record, def: Def) Error!void {
            std.debug.assert(row.id.len > 0);
            std.debug.assert(ctx.db.transaction_depth >= 1);

            const has_live = try values.has_slot(ctx.db, row.id, values.live);

            if (!has_live) {
                return;
            }

            const document = try document_of(ctx, row.id, values.live, def);
            const text = try @import("sealing.zig").sealed_tree(ctx, def, row.id, document);

            _ = try store.snapshots.take(
                ctx.db,
                row.id,
                store.snapshots.revision,
                ctx.now_ms,
                ctx.author(),
                text,
            );
        }

        pub fn filter_of(
            ctx: *Ctx,
            def: Def,
            field_name: ?[]const u8,
            value: ?[]const u8,
        ) Error!?store.documents.Filter {
            std.debug.assert(def.fields.len <= model.field.fields_max);
            std.debug.assert(def.handle.len > 0);

            const name = field_name orelse return null;
            const text = value orelse return error.Invalid;
            const found = document_rules.find_path(def.fields, name) orelse return error.Invalid;

            // A sealed field is found only by its exact value, through its fingerprint.
            if (found.encrypted) {
                if (!found.lookup) {
                    return error.Invalid;
                }

                const sealing = @import("sealing.zig");
                const lookup = try sealing.lookup_of(ctx, def, name, text) orelse return .{
                    .field = try sealed_value_lookup(ctx, name),
                    .text = "",
                };

                return .{
                    .field = lookup.field,
                    .text = lookup.fingerprint,
                };
            }

            const kind = model.kinds.lookup(registry.kinds(ctx), found.kind);

            return switch (model.kinds.column_of(kind.storage)) {
                .text => .{
                    .field = name,
                    .text = text,
                },
                .ref => .{
                    .field = name,
                    .ref = text,
                    .membership = kind.has.taxonomy,
                },
                .int => .{
                    .field = name,
                    .int = document_rules.parse_int_like(text) orelse return error.Invalid,
                },
                .real => .{
                    .field = name,
                    .real = std.fmt.parseFloat(f64, text) catch return error.Invalid,
                },
                .long => error.Invalid,
            };
        }
    };
}

/// The document's title; an empty or missing one refused under the title field's name, as
/// any other required field is.
/// Whether a write in `status` is a draft, whose required values wait for it to go live: a
/// record's, in a status that is not live. Settings and components are checked whole.
fn sealed_value_lookup(ctx: *Ctx, name: []const u8) Error![]const u8 {
    std.debug.assert(name.len > 0);

    return @import("../../model/sealed_value.zig").lookup_field(ctx.arena, name) catch
        error.OutOfMemory;
}

pub fn drafts(def: Def, status: []const u8) bool {
    std.debug.assert(def.handle.len > 0);
    std.debug.assert(status.len > 0);

    return def.kind == .record and !model.flow.is_live(def.flow, status);
}

/// The document's title; a draft (`drafting`) may have none yet, and reads as empty.
pub fn titled(ctx: *Ctx, def: Def, document: Value, drafting: bool) Error![]const u8 {
    std.debug.assert(document == .object);
    std.debug.assert(def.fields.len <= model.field.fields_max);

    return model.document.title_of(def, document) catch |err| {
        if (drafting) {
            return "";
        }

        const title_field = model.content_type.title_field_of(def) orelse return err;
        const told = try ctx.arena.alloc(sdk.operation.Problem, 1);

        told[0] = .{
            .field = title_field.name,
            .message = "required",
        };

        return ctx.refuse(told);
    };
}

/// The document's problems as a refusal answers them: each under its field's path.
pub fn refusal_of(
    ctx: *Ctx,
    problems: *const model.field.Problems,
) Error![]const sdk.operation.Problem {
    std.debug.assert(!problems.is_empty());
    std.debug.assert(problems.len <= sdk.operation.problems_max);

    const told = try ctx.arena.alloc(sdk.operation.Problem, problems.len);

    for (problems.slice(), told) |problem, *one| {
        one.* = .{
            .field = ctx.arena.dupe(u8, problem.path) catch return error.OutOfMemory,
            .message = problem.message,
        };
    }

    return told;
}

pub fn copy_problems(ctx: *Ctx, problems: *const model.field.Problems) Error![]const Problem {
    std.debug.assert(problems.len <= model.field.problems_max);
    std.debug.assert(ctx.now_ms >= 0);

    const copy = try ctx.arena.alloc(Problem, problems.len);

    for (problems.slice(), 0..) |problem, index| {
        copy[index] = .{
            .path = ctx.arena.dupe(u8, problem.path) catch return error.OutOfMemory,
            .message = problem.message,
        };
    }

    return copy;
}

/// A value that says something: not missing, null, an empty text or an empty list.
pub fn filled(value: ?Value) bool {
    const held = value orelse return false;

    std.debug.assert(@backingInt(held) <= @backingInt(Value.object));

    return switch (held) {
        .null => false,
        .string => |text| std.mem.trim(u8, text, " \t\r\n").len > 0,
        .array => |items| items.items.len > 0,
        .object => |object| object.count() > 0,
        else => true,
    };
}
