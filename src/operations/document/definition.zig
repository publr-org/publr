//! The definitions of a domain (content types, taxonomies): find, visibility, and the
//! create/update/get/list/delete/validate bodies. An update makes the existing documents
//! follow the new definition.

const std = @import("std");
const sealing = @import("sealing.zig");
const sdk = @import("../../sdk.zig");
const registry = @import("../../server/registry.zig");
const model = @import("../../model.zig");
const store = @import("../../store.zig");
const document_module = @import("document.zig");
const trash = @import("../trash.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;
const Failure = sdk.operation.Failure;
const content_type = model.content_type;
const evolution = model.evolution;
const Def = store.definitions.Def;
const Row = store.definitions.Row;
const Brief = store.definitions.Brief;

pub const Problem = model.field.Problem;
pub const Summary = @import("../../publr/model/content_type.zig").Summary;
/// Which page of definitions a list answers.
pub const Window = struct {
    offset: u32 = 0,
    limit: u32 = 50,
};

pub const Listed = struct {
    summaries: []const Summary,
    total: u32,
};

const list_chunk: u32 = 100;
/// The longest name or id a definition has.
const key_len_max: u32 = 256;

fn summary_of(arena: std.mem.Allocator, brief: anytype) Error!Summary {
    std.debug.assert(brief.id.len > 0);
    std.debug.assert(brief.handle.len > 0);

    return .{
        .id = try arena.dupe(u8, brief.id),
        .handle = try arena.dupe(u8, brief.handle),
        .name = try arena.dupe(u8, brief.name),
        .kind = brief.kind,
        .public = brief.public,
        .system = brief.system,
        .owner = try arena.dupe(u8, brief.owner),
        .editor = try arena.dupe(u8, brief.editor),
        .fields = @intCast(brief.fields_len),
        .app = try arena.dupe(u8, brief.app),
        .menu_parents = try texts_copied(arena, brief.menu.parents),
        .menu_hidden = brief.menu.hidden,
        .view = try view_copied(arena, brief.view),
        .icon = try arena.dupe(u8, brief.icon),
    };
}

/// Texts copied into `arena`: a brief's lists point into the chunk `list` reads, which is
/// given back before the summaries are answered.
fn texts_copied(arena: std.mem.Allocator, texts: []const []const u8) Error![]const []const u8 {
    std.debug.assert(texts.len <= 1024);

    const copied = try arena.alloc([]const u8, texts.len);

    for (texts, copied) |text, *copy| {
        copy.* = try arena.dupe(u8, text);
    }

    return copied;
}

/// A type's saved view copied into `arena`, as `texts_copied` copies texts.
fn view_copied(
    arena: std.mem.Allocator,
    view: model.content_type.View,
) Error!model.content_type.View {
    const filters = try arena.alloc(@TypeOf(view.filters[0]), view.filters.len);

    std.debug.assert(filters.len == view.filters.len);

    for (view.filters, filters) |clause, *copy| {
        copy.* = .{
            .key = try arena.dupe(u8, clause.key),
            .operator = try arena.dupe(u8, clause.operator),
            .value = try arena.dupe(u8, clause.value),
        };
    }

    return .{
        .columns = try texts_copied(arena, view.columns),
        .filters = filters,
        .order = if (view.order) |order| try arena.dupe(u8, order) else null,
    };
}

pub const Updated = struct {
    id: []const u8,
    handle: []const u8,
    rewritten: u32,
    dropped: u32,
};
/// What a delete did: whether it went, how many documents went with it, and its trash entry.
pub const Deleted = struct {
    deleted: bool,
    handle: []const u8,
    removed: u32,
    trash: []const u8 = "",
};
pub const Report = struct {
    valid: bool,
    problems: []const Problem,
};

pub fn Of(comptime Domain: type) type {
    return struct {
        const definitions = Domain.definitions;
        const documents = Domain.documents;
        const values = Domain.values;
        const document = Domain.document;
        const copy_problems = document_module.copy_problems;
        const namespace = Domain.config.definition_namespace;

        /// The definition as every reader wants it: with what the domain adds.
        pub fn find(ctx: *Ctx, handle_or_id: []const u8) Error!?Row {
            if (handle_or_id.len > 64 << 10) {
                return error.Invalid;
            }

            std.debug.assert(ctx.now_ms >= 0);

            // The site's side reads a type without its internal taxonomies: kept apart.
            var key_buffer: [160]u8 = undefined;
            const side = if (@import("../record.zig").site_side(ctx)) "@site" else "";
            const key = std.fmt.bufPrint(&key_buffer, "{s}{s}:{s}", .{
                Domain.config.noun,
                side,
                handle_or_id,
            }) catch "";

            const cache = ctx.definitions orelse return find_uncached(ctx, handle_or_id);

            // Kept from request to request while the schema stays as it was: decoded once.
            if (key.len > 0) {
                if (cache.lasting_get(key)) |kept| {
                    const found: *const Row = @ptrCast(@alignCast(kept));

                    return found.*;
                }

                if (cache.lasting_memory()) |lasting| {
                    var reading = ctx.*;

                    reading.arena = lasting;
                    defer ctx.next_operation_id = reading.next_operation_id;

                    const expanded = try find_uncached(&reading, handle_or_id) orelse return null;
                    const kept = lasting.create(Row) catch return error.OutOfMemory;

                    kept.* = expanded;
                    cache.lasting_put(key, kept);

                    return expanded;
                }
            }

            // A read on the scratch or on the calls' scratch (children read within a query's
            // page) keeps what it decodes in the request's arena all the same.
            const arena = cache.arena_for(ctx.arena, ctx.scratch_set_aside) orelse
                cache.arena_for(ctx.arena, ctx.calls_set_aside) orelse
                return find_uncached(ctx, handle_or_id);

            if (key.len == 0) {
                return find_uncached(ctx, handle_or_id);
            }

            if (cache.get(key)) |kept| {
                const found: *const Row = @ptrCast(@alignCast(kept));

                return found.*;
            }

            // Decoded into the request's arena, so a page read on the scratch keeps it too.
            var reading = ctx.*;

            reading.arena = arena;
            defer ctx.next_operation_id = reading.next_operation_id;

            const expanded = try find_uncached(&reading, handle_or_id) orelse return null;
            const kept = try arena.create(Row);

            kept.* = expanded;
            cache.put(key, kept);

            return expanded;
        }

        fn find_uncached(ctx: *Ctx, handle_or_id: []const u8) Error!?Row {
            std.debug.assert(ctx.now_ms >= 0);

            const row = try find_raw(ctx, handle_or_id) orelse return null;
            var expanded = try Domain.config.expand_def(ctx, row);
            const added = @import("../status.zig").added_statuses(ctx);
            const handle = expanded.def.handle;

            const flow = expanded.def.flow;

            expanded.def.flow = try model.flow.with_added(ctx.arena, handle, flow, added);

            // What the site changed of a type's flow, laid over it (`flow` operations).
            if (comptime std.mem.eql(u8, Domain.config.noun, "record")) {
                const changes = try @import("../flow.zig").changes_of(ctx, handle);

                expanded.def.flow = try model.flow.with_changes(
                    ctx.arena,
                    expanded.def.flow,
                    changes,
                );

                // A type that lists the statuses it takes takes the site's own too.
                if (expanded.def.statuses.len > 0) {
                    for (changes.statuses) |own| {
                        expanded.def.statuses = try std.mem.concat(ctx.arena, []const u8, &.{
                            expanded.def.statuses,
                            &.{own.id},
                        });
                    }
                }
            }

            try resolve_aliases(ctx, &expanded.def.flow);

            // What a dimension holds a field that says nothing of it by (an A/B test's family:
            // on demand), laid over a content type's fields.
            if (comptime std.mem.eql(u8, Domain.config.noun, "record")) {
                if (!expanded.def.internal) {
                    const site_dimensions = @import("../dimensions.zig");

                    const fields = expanded.def.fields;

                    expanded.def.fields = try site_dimensions.with_defaults(ctx, fields);
                }
            }

            return expanded;
        }

        /// A type's statuses standing in for another plugin's (`.alias`) given that one's
        /// meaning, when the site knows it.
        fn resolve_aliases(ctx: *Ctx, flow: *model.flow.Flow) Error!void {
            std.debug.assert(flow.statuses.len <= model.status.statuses_max);
            std.debug.assert(ctx.now_ms >= 0);

            for (flow.statuses) |own| {
                if (own.alias.len > 0) {
                    break;
                }
            } else return;

            const known = try @import("../status.zig").known(ctx);
            const statuses = ctx.arena.dupe(model.status.Status, flow.statuses) catch {
                return error.OutOfMemory;
            };

            for (statuses) |*own| {
                const resolved = @import("../status.zig").find_in(known, own.id) orelse continue;

                own.label = resolved.label;
                own.color = resolved.color;
                own.live = resolved.live;
            }

            flow.statuses = statuses;
        }

        /// The definition as stored.
        pub fn find_raw(ctx: *Ctx, handle_or_id: []const u8) Error!?Row {
            if (handle_or_id.len > 64 << 10) {
                return error.Invalid;
            }

            std.debug.assert(ctx.now_ms >= 0);

            // No type is named or keyed longer than the store keeps.
            if (handle_or_id.len == 0 or handle_or_id.len > definitions.key_len_max) {
                return null;
            }

            const by_handle = try definitions.get_by_handle(ctx.db, ctx.arena, handle_or_id);

            if (by_handle) |row| {
                return row;
            }

            return definitions.get_by_id(ctx.db, ctx.arena, handle_or_id);
        }

        pub fn visible(granted: *const Grant, def: Def) bool {
            std.debug.assert(granted.allows());
            std.debug.assert(def.handle.len > 0);

            return visible_type(granted, brief_of(.{
                .id = def.handle,
                .def = def,
                .created_at = 0,
                .updated_at = 0,
            }));
        }

        /// A type in the grant's reach: public when only public ones are, a Private one's
        /// roles held, one of its types, no plugin's outside its plugins, and living in or
        /// shared with the app read for.
        pub fn visible_type(granted: *const Grant, brief: Brief) bool {
            std.debug.assert(granted.allows());
            std.debug.assert(brief.handle.len > 0);

            // A reader's records are each open or not by access; a type is no gate.
            const by_access = Domain.with_access and granted.reader != null and
                brief.kind == .record;

            if (granted.public_only_on(brief.handle) and !brief.public and !by_access) {
                return false;
            }

            if (brief.internal and !granted.internal_on(brief.handle)) {
                return false;
            }

            if (!brief.public and !granted.reaches_roles(brief.roles)) {
                return false;
            }

            const shared = model.content_type.shared_of(.{
                .handle = brief.handle,
                .name = brief.name,
                .app = brief.app,
                .shared = brief.shared,
                .fields = &.{},
            });

            return granted.allows_type(brief.handle) and granted.allows_owner(brief.owner) and
                granted.allows_placement(brief.app, shared);
        }

        /// A loaded definition as the list sees it.
        pub fn brief_of(row: Row) Brief {
            std.debug.assert(row.id.len > 0);
            std.debug.assert(row.def.fields.len <= model.field.fields_max);

            return .{
                .id = row.id,
                .handle = row.def.handle,
                .name = row.def.name,
                .kind = row.def.kind,
                .public = row.def.public,
                .system = row.def.system,
                .owner = row.def.owner,
                .editor = row.def.editor,
                .fields_len = @intCast(row.def.fields.len),
                .app = row.def.app,
                .shared = row.def.shared,
                .roles = row.def.roles,
                .internal = row.def.internal,
            };
        }

        pub fn create(ctx: *Ctx, definition: Def) Error!Row {
            std.debug.assert(ctx.db.transaction_depth >= 1);

            const def = try prepared(ctx, definition);
            const id = try definitions.insert(ctx.db, ctx.arena, def, ctx.now_ms);

            return .{
                .id = id,
                .def = def,
                .created_at = ctx.now_ms,
                .updated_at = ctx.now_ms,
            };
        }

        pub fn update(
            ctx: *Ctx,
            handle_or_id: []const u8,
            definition: Def,
            drop_content: bool,
        ) Error!Updated {
            std.debug.assert(ctx.db.transaction_depth >= 1);

            if (handle_or_id.len > 64 << 10) {
                return error.Invalid;
            }

            const row = try find_raw(ctx, handle_or_id) orelse return error.NotFound;
            var def = if (row.def.system and by_hand(ctx))
                try added_by_hand(ctx, row.def, definition)
            else
                try prepared(ctx, definition);

            // The flow as read back unchanged keeps the stored one: what other plugins and
            // the site's changes lay over it is never copied in.
            if (try find(ctx, handle_or_id)) |read| {
                if (@import("../../publr/equal.zig").deep(def.flow, read.def.flow)) {
                    def.flow = row.def.flow;
                }
            }

            const known = registry.kinds(ctx);
            const plan = try evolution.plan(known, ctx.arena, row.def.fields, def.fields);

            var dropped: u32 = try kinds_changed(ctx, row.id, plan.refused, drop_content);

            for (plan.removed) |path| {
                const held = try values.count_field(ctx.db, row.id, path);

                if (held > 0 and !drop_content) {
                    return ctx.fail(try content_held(ctx, path, held, .removed));
                }

                dropped += try values.delete_field(ctx.db, row.id, path);
            }

            for (plan.unvaried) |lost| {
                const held = try values.count_in_dimension(
                    ctx.db,
                    row.id,
                    lost.path,
                    lost.dimension,
                );

                if (held > 0 and !drop_content) {
                    return ctx.fail(try content_held(ctx, lost.path, held, .{
                        .unvaried = lost.dimension,
                    }));
                }

                dropped += held;
            }

            // Sealing switched on, off or moved: every record is written again as the new
            // definition seals it, and so is every version kept of it.
            const resealed = sealing.changed(row.def, def);
            const rewritten = if (plan.needs_rewrite or resealed)
                try rewrite_all(ctx, row.id, row.def, def)
            else
                0;

            if (resealed) {
                try reseal_versions(ctx, row.id, row.def, def);
            }

            const filled = try backfill_slugs(ctx, row.id, row.def, def);
            const updated = try definitions.update(ctx.db, ctx.arena, row.id, def, ctx.now_ms);

            std.debug.assert(updated);

            return .{
                .id = row.id,
                .handle = def.handle,
                .rewritten = rewritten + filled,
                .dropped = dropped,
            };
        }

        /// Fields changing to a kind their values can't become (`string` to `reference`): a
        /// top-level one holding no values changes, its values deleted first with
        /// `drop_content`; otherwise the change is refused, naming the field, both kinds and
        /// the ways on. How many values went.
        fn kinds_changed(
            ctx: *Ctx,
            type_id: []const u8,
            refused: []const evolution.Refused,
            drop_content: bool,
        ) Error!u32 {
            std.debug.assert(type_id.len > 0);
            std.debug.assert(refused.len <= evolution.paths_max);

            var dropped: u32 = 0;

            for (refused) |change| {
                // A group's or a row's field is kept under paths the count does not see.
                const top = std.mem.indexOfScalar(u8, change.path, '.') == null;
                const path = change.path;
                const held: u32 = if (top) try values.count_field(ctx.db, type_id, path) else 1;

                if (top and held == 0) {
                    continue;
                }

                if (top and drop_content) {
                    dropped += try values.delete_field(ctx.db, type_id, change.path);
                    continue;
                }

                return ctx.refuse(try kind_refusal(ctx, change, held, top));
            }

            return dropped;
        }

        pub fn get(ctx: *Ctx, granted: *const Grant, handle_or_id: []const u8) Error!Row {
            if (handle_or_id.len > 64 << 10) {
                return error.Invalid;
            }

            std.debug.assert(granted.allows());

            const row = try find(ctx, handle_or_id) orelse return error.NotFound;

            if (!visible(granted, row.def)) {
                return error.NotFound;
            }

            return row;
        }

        /// A page of the definitions the caller sees, by name, and how many it sees in all.
        /// Read a chunk at a time into the scratch; only the page is kept.
        pub fn list(ctx: *Ctx, granted: *const Grant, window: Window) Error!Listed {
            std.debug.assert(ctx.now_ms >= 0);
            std.debug.assert(granted.allows());

            const scratch = try ctx.scratch();
            var key_name: [key_len_max]u8 = undefined;
            var key_name_len: u32 = 0;
            var key_id: [key_len_max]u8 = undefined;
            var key_id_len: u32 = 0;
            var summaries: std.ArrayList(Summary) = .empty;
            var seen: u32 = 0;

            while (true) {
                const begun = scratch.mark();
                defer scratch.rewind(begun);

                const briefs = try definitions.briefs_after(ctx.db, scratch.allocator(), .{
                    .name = key_name[0..key_name_len],
                    .id = key_id[0..key_id_len],
                }, list_chunk);

                for (briefs) |brief| {
                    if (!visible_type(granted, brief)) {
                        continue;
                    }

                    if (seen >= window.offset and summaries.items.len < window.limit) {
                        try summaries.append(ctx.arena, try summary_of(ctx.arena, brief));
                    }

                    seen += 1;
                }

                if (briefs.len < list_chunk) {
                    break;
                }

                const last = briefs[briefs.len - 1];

                std.debug.assert(last.name.len <= key_len_max and last.id.len <= key_len_max);

                @memcpy(key_name[0..last.name.len], last.name);
                key_name_len = @intCast(last.name.len);
                @memcpy(key_id[0..last.id.len], last.id);
                key_id_len = @intCast(last.id.len);
            }

            return .{
                .summaries = summaries.items,
                .total = seen,
            };
        }

        pub fn delete(ctx: *Ctx, handle_or_id: []const u8, force: bool) Error!Deleted {
            std.debug.assert(ctx.db.transaction_depth >= 1);

            if (handle_or_id.len > 64 << 10) {
                return error.Invalid;
            }

            const row = try find_raw(ctx, handle_or_id) orelse return error.NotFound;

            if (row.def.system and ctx.caller != .system) {
                return error.Denied;
            }

            const held = try documents.count_by_type(ctx.db, row.id);

            if (held > 0 and !force) {
                return error.Conflict;
            }

            const trash_id = try keep(ctx, row.id, row.def.name, held);

            const deleted = try definitions.delete(ctx.db, row.id);

            return .{
                .deleted = deleted,
                .handle = row.def.handle,
                .removed = held,
                .trash = trash_id,
            };
        }

        /// A copy of the definition and all it holds, kept in the trash before it goes:
        /// its documents with their values and terms, their search text and snapshots, and
        /// its field group.
        fn keep(ctx: *Ctx, id: []const u8, name: []const u8, held: u32) Error![]const u8 {
            std.debug.assert(id.len > 0);
            std.debug.assert(ctx.db.transaction_depth >= 1);

            const types = comptime std.mem.eql(u8, namespace, "content_type");
            const what = if (types) "Content type" else "Taxonomy";
            const holds = if (types) "records" else "terms";
            const label = std.fmt.allocPrint(ctx.arena, "{s} {s}, and its {d} {s}", .{
                what,
                name,
                held,
                holds,
            }) catch return error.OutOfMemory;

            return trash.keep(ctx, .{
                .kind = namespace,
                .key = id,
                .label = label,
                .roots = try roots_of(ctx, id),
            });
        }

        /// What a copy of the definition holds, for a trash entry: its row (its documents,
        /// values and terms follow by key), their search text and snapshots, its field group.
        pub fn roots_of(ctx: *Ctx, id: []const u8) Error![]const store.trash_copy.Root {
            std.debug.assert(id.len > 0);
            std.debug.assert(ctx.db.transaction_depth >= 1);

            const names = definitions.names;
            const key = ctx.arena.dupe([]const u8, &.{id}) catch {
                return error.OutOfMemory;
            };
            const of_type: store.trash_copy.Root = .{
                .table = names.documents,
                .column = "type_id",
                .keys = key,
            };
            const held_ids = store.trash_copy.keys_of(ctx.db, ctx.arena, of_type, "id") catch {
                return error.Invalid;
            };
            const roots = [_]store.trash_copy.Root{
                .{
                    .table = names.definitions,
                    .column = "id",
                    .keys = key,
                },
                .{
                    .table = names.search,
                    .column = "type_id",
                    .keys = key,
                },
                .{
                    .table = "snapshots",
                    .column = "record",
                    .keys = held_ids,
                },
                .{
                    .table = "field_groups",
                    .column = "owner",
                    .keys = key,
                },
            };

            return ctx.arena.dupe(store.trash_copy.Root, &roots) catch error.OutOfMemory;
        }

        /// Deletes a definition and all it holds, its copy kept by the caller already.
        pub fn drop_kept(ctx: *Ctx, id: []const u8) Error!void {
            std.debug.assert(id.len > 0);
            std.debug.assert(ctx.db.transaction_depth >= 1);

            _ = try definitions.delete(ctx.db, id);
        }

        pub fn validate(ctx: *Ctx, definition: Def) Error!Report {
            std.debug.assert(ctx.now_ms >= 0);

            var problems: model.field.Problems = .{};
            const def = try content_type.with_presets(ctx.arena, definition);

            content_type.validate_def(registry.kinds(ctx), def, &problems);

            if (!problems.is_empty()) {
                return .{
                    .valid = false,
                    .problems = try copy_problems(ctx, &problems),
                };
            }

            check_statuses(def, &problems);
            try Domain.config.check_def(ctx, def, &problems);

            return .{
                .valid = problems.is_empty(),
                .problems = try copy_problems(ctx, &problems),
            };
        }

        /// A slug field that just appeared: existing documents get theirs from its source
        /// (or the title), unique per definition, in every slot they have.
        fn backfill_slugs(ctx: *Ctx, type_id: []const u8, old: Def, new: Def) Error!u32 {
            std.debug.assert(ctx.db.transaction_depth >= 1);
            std.debug.assert(type_id.len > 0);

            const slug_field = model.document.slug_field_of(new) orelse return 0;

            if (model.document.slug_field_of(old) != null) {
                return 0;
            }

            var offset: u32 = 0;
            var filled: u32 = 0;

            while (true) {
                const rows = try documents.list(ctx.db, ctx.arena, .{
                    .type_ids = &.{type_id},
                    .order = .created_desc,
                    .limit = documents.list_max,
                    .offset = offset,
                });

                for (rows) |record| {
                    const slots = try values.slots_of(ctx.db, ctx.arena, record.id);

                    for (slots) |slot| {
                        var parsed = try document.document_of(ctx, record.id, slot, new);
                        const title = model.document.title_of(new, parsed) catch continue;
                        const own = record.id;
                        const doc = &parsed;

                        _ = try document.unique_slug(ctx, type_id, new, doc, title, own, false);

                        const fields = new.fields;

                        try sealing.write(
                            values,
                            ctx,
                            new,
                            record.id,
                            slot,
                            type_id,
                            fields,
                            parsed,
                        );
                    }

                    filled += 1;
                }

                if (rows.len < documents.list_max) {
                    break;
                }

                offset += documents.list_max;
            }

            std.debug.assert(model.field.is_slug(slug_field.kind));

            return filled;
        }

        fn rewrite_all(ctx: *Ctx, type_id: []const u8, old: Def, new: Def) Error!u32 {
            std.debug.assert(ctx.db.transaction_depth >= 1);
            std.debug.assert(type_id.len > 0);

            var offset: u32 = 0;
            var rewritten: u32 = 0;

            while (true) {
                const rows = try documents.list(ctx.db, ctx.arena, .{
                    .type_ids = &.{type_id},
                    .order = .created_desc,
                    .limit = documents.list_max,
                    .offset = offset,
                });

                for (rows) |row| {
                    const slots = try values.slots_of(ctx.db, ctx.arena, row.id);

                    for (slots) |slot| {
                        try rewrite_slot(ctx, type_id, row.id, slot, old, new);
                    }

                    rewritten += 1;
                }

                if (rows.len < documents.list_max) {
                    return rewritten;
                }

                offset += documents.list_max;
            }
        }

        /// Every version and snapshot kept of the type's records opened as `old` sealed it
        /// and sealed again as `new` says.
        fn reseal_versions(ctx: *Ctx, type_id: []const u8, old: Def, new: Def) Error!void {
            std.debug.assert(ctx.db.transaction_depth >= 1);
            std.debug.assert(type_id.len > 0);

            var offset: u32 = 0;

            while (true) {
                const rows = try documents.list(ctx.db, ctx.arena, .{
                    .type_ids = &.{type_id},
                    .order = .created_desc,
                    .limit = documents.list_max,
                    .offset = offset,
                });

                for (rows) |row| {
                    for (try store.snapshots.all_of(ctx.db, ctx.arena, row.id)) |kept| {
                        const opened = try sealing.opened_text(ctx, old, row.id, kept.document);
                        const again = try sealing.sealed_text(ctx, new, row.id, opened);

                        if (!std.mem.eql(u8, again, kept.document)) {
                            try store.snapshots.replace(ctx.db, row.id, kept.seq, again);
                        }
                    }
                }

                if (rows.len < documents.list_max) {
                    return;
                }

                offset += documents.list_max;
            }
        }

        fn rewrite_slot(
            ctx: *Ctx,
            type_id: []const u8,
            record_id: []const u8,
            slot: []const u8,
            old: Def,
            new: Def,
        ) Error!void {
            std.debug.assert(record_id.len > 0);
            std.debug.assert(slot.len > 0);

            const known = registry.kinds(ctx);
            const stored = try values.read(ctx.db, ctx.arena, record_id, slot);
            // Opened as the old definition sealed them, sealed again as the new one says.
            const rows = try sealing.opened(ctx, old, record_id, stored);
            const parsed = try model.document.assemble(known, ctx.arena, old.fields, rows);
            const converted = evolution.convert_document(
                known,
                ctx.arena,
                old.fields,
                new.fields,
                parsed,
            ) catch |err| {
                return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => error.Conflict,
                };
            };

            try sealing.write(values, ctx, new, record_id, slot, type_id, new.fields, converted);
        }

        fn prepared(ctx: *Ctx, definition: Def) Error!Def {
            std.debug.assert(ctx.now_ms >= 0);
            std.debug.assert(content_type.definition_bytes_max > 0);

            const given = try content_type.with_presets(ctx.arena, definition);
            const def = try Domain.config.prepare_def(ctx, given);
            var problems: model.field.Problems = .{};

            content_type.validate_def(registry.kinds(ctx), def, &problems);

            if (!problems.is_empty()) {
                return ctx.refuse(try document_module.refusal_of(ctx, &problems));
            }

            check_statuses(def, &problems);
            try Domain.config.check_def(ctx, def, &problems);

            if (ctx.caller != .system) {
                if (def.system or def.owner.len > 0) {
                    problems.add("system", "system definitions are declared in code, not by hand");
                }

                if (def.kind == .media) {
                    problems.add("kind", "media types are declared in code, not by hand");
                }

                for (def.fields) |candidate| {
                    if (candidate.locked) {
                        problems.add(candidate.name, "locked fields are declared in code");
                    }
                }

                for (def.taxonomies) |classified| {
                    if (classified.locked) {
                        problems.add("taxonomies", "locked taxonomies are declared in code");
                    }
                }
            }

            if (!problems.is_empty()) {
                return ctx.refuse(try document_module.refusal_of(ctx, &problems));
            }

            return def;
        }

        /// Whether a person asks for the change, the local operator's own command
        /// (`--as-admin`) included: never core writing what a plugin declares.
        fn by_hand(ctx: *const Ctx) bool {
            std.debug.assert(ctx.now_ms >= 0);

            if (ctx.caller != .system) {
                return true;
            }

            return ctx.operator.len > 0 and !ctx.declaring;
        }

        /// A system definition edited by hand: only fields added by hand (after the locked
        /// ones), its field group and its own taxonomies may change; a change to anything
        /// declared is refused by name.
        fn added_by_hand(ctx: *Ctx, current: Def, definition: Def) Error!Def {
            std.debug.assert(current.system);
            std.debug.assert(!ctx.declaring);

            const with_presets = try content_type.with_presets(ctx.arena, definition);
            const given = try Domain.config.prepare_def(ctx, with_presets);
            const unlocked = @import("../../sdk/plugin/types.zig").unlocked_of(current).len;
            const locked: u32 = @intCast(current.fields.len - unlocked);
            const read = try find(ctx, current.handle) orelse return error.NotFound;

            try @import("declared.zig").refuse_changes(ctx, current, read.def, given, locked);

            for (given.fields[locked..]) |candidate| {
                if (candidate.locked) {
                    return ctx.refuse(&.{.{
                        .field = candidate.name,
                        .message = "`locked` marks a field declared in code: leave it out of " ++
                            "a field of your own",
                    }});
                }
            }

            var def = current;
            const fields = try ctx.arena.alloc(model.field.Def, given.fields.len);

            @memcpy(fields[0..locked], current.fields[0..locked]);
            @memcpy(fields[locked..], given.fields[locked..]);
            def.fields = fields;
            def.group = given.group;
            def.taxonomies = try content_type.with_locked(
                ctx.arena,
                current.taxonomies,
                given.taxonomies,
            );

            var problems: model.field.Problems = .{};

            content_type.validate_def(registry.kinds(ctx), def, &problems);

            if (!problems.is_empty()) {
                return ctx.refuse(try document_module.refusal_of(ctx, &problems));
            }

            try Domain.config.check_def(ctx, def, &problems);

            if (!problems.is_empty()) {
                return ctx.refuse(try document_module.refusal_of(ctx, &problems));
            }

            return def;
        }

        fn check_statuses(def: Def, problems: *model.field.Problems) void {
            std.debug.assert(def.handle.len > 0);
            std.debug.assert(def.statuses.len <= content_type.statuses_max);

            for (def.statuses) |id| {
                if (model.flow.find(def.flow, id) == null) {
                    problems.add("statuses", "unknown status");
                }
            }
        }
    };
}

/// A kind change refused: the field, its kind and the new one, and the ways on.
fn kind_refusal(
    ctx: *Ctx,
    change: evolution.Refused,
    held: u32,
    top: bool,
) Error![]const sdk.operation.Problem {
    std.debug.assert(change.path.len > 0);
    std.debug.assert(held > 0);

    const problems = try ctx.arena.alloc(sdk.operation.Problem, 1);
    const message = if (top)
        std.fmt.allocPrint(ctx.arena, "`{s}` changes from {s} to {s}, and the {d} value(s) " ++
            "it holds can't become {s}: give the field a new name (its old values stay " ++
            "behind), or remove its values first (drop_content deletes them)", .{
            change.path,
            change.from,
            change.to,
            held,
            change.to,
        })
    else
        std.fmt.allocPrint(ctx.arena, "`{s}` changes from {s} to {s}, which its values " ++
            "can't become: give the field a new name, or remove the field and add it back", .{
            change.path,
            change.from,
            change.to,
        });

    problems[0] = .{
        .field = change.path,
        .message = message catch return error.OutOfMemory,
    };

    return problems;
}

const Loss = union(enum) {
    removed,
    /// The dimension the field stops varying by.
    unvaried: []const u8,
};

/// A change refused because `path` holds `held` values it would delete: which, how many,
/// and the two ways on.
fn content_held(ctx: *Ctx, path: []const u8, held: u64, loss: Loss) Error!Failure {
    std.debug.assert(path.len > 0);
    std.debug.assert(held > 0);

    const message = switch (loss) {
        .removed => std.fmt.allocPrint(ctx.arena, "`{s}` holds {d} value(s) that removing it " ++
            "deletes: keep the field, or send drop_content to delete them with it", .{
            path,
            held,
        }),
        .unvaried => |dimension| std.fmt.allocPrint(ctx.arena, "`{s}` holds {d} value(s) per " ++
            "{s} that taking {s} off it deletes: keep {s} on it, or send drop_content to " ++
            "delete them", .{ path, held, dimension, dimension, dimension }),
    } catch return error.OutOfMemory;

    return .{
        .name = "ContentHeld",
        .status = 409,
        .message = message,
    };
}
