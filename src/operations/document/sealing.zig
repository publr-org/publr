//! A type in a vault, encrypted at rest: its records' values are sealed as they are written
//! (`store/document_values.zig` `Sealing`) and opened as a document is put together from
//! its rows, for whoever reads it. The title and the slug stay plain, and so do references
//! (ids): lists, pickers, addresses and links work as for any type.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const model = @import("../../model.zig");
const store = @import("../../store.zig");
const registry = @import("../../server/registry.zig");
const vault = @import("../vault.zig");
const sealed_value = @import("../../model/sealed_value.zig");

const Ctx = sdk.Ctx;
const Error = sdk.Error;
const Def = store.definitions.Def;
const Row = model.document.Row;
const Sealing = store.values.Sealing;
const Vault = @import("../../publr/model/vault.zig").Vault;
const Chosen = @import("../../publr/model/vault.zig").Chosen;

/// The top-level fields a type in a vault keeps plain.
fn plain_of(arena: std.mem.Allocator, def: Def) error{OutOfMemory}![]const []const u8 {
    std.debug.assert(def.title_field.len > 0);

    const kept = try arena.alloc([]const u8, 2);

    kept[0] = def.title_field;
    kept[1] = "slug";

    return kept;
}

/// Whether the type's records are sealed in their sender's browser: a record type (not a
/// media type) in a vault that is end to end. Such a record keeps its title in clear and its
/// other fields as one sealed value only the sender's key opens (`store.sealed_records`).
pub fn end_to_end(def: Def) bool {
    std.debug.assert(def.handle.len > 0);

    const in = def.vault orelse return false;

    return def.kind != .media and in.encrypted == .end_to_end;
}

/// The definition a record of the type is checked and written by: for a type sealed end to
/// end, what it keeps in clear (its title, its slug, its references); any other as it is.
pub fn stored_def(ctx: *Ctx, def: Def) error{OutOfMemory}!Def {
    std.debug.assert(def.fields.len <= model.field.fields_max);

    if (!end_to_end(def)) {
        return def;
    }

    var kept: std.ArrayList(model.field.Def) = .empty;

    for (def.fields) |field| {
        if (in_clear(ctx, def, field)) {
            try kept.append(ctx.arena, field);
        }
    }

    var narrowed = def;

    narrowed.fields = kept.items;

    return narrowed;
}

/// Whether a field of a type sealed end to end stays in clear: its title, its slug, and its
/// references, which links between records need (a message's chat). Everything else is
/// sealed by the sender.
pub fn in_clear(ctx: *Ctx, def: Def, field: model.field.Def) bool {
    std.debug.assert(end_to_end(def));
    std.debug.assert(field.name.len > 0);

    if (std.mem.eql(u8, field.name, def.title_field) or std.mem.eql(u8, field.name, "slug")) {
        return true;
    }

    const kind = @import("../../model/kinds.zig").find(registry.kinds(ctx), field.kind) orelse
        return false;

    return kind.storage == .ref;
}

/// Whether the values of a type's field are sealed, all or some of them: what nothing is ever
/// put in order by. Not a reference, nor what a type in a vault keeps plain.
pub fn seals(ctx: *Ctx, def: Def, field: model.field.Def) bool {
    std.debug.assert(def.handle.len > 0);
    std.debug.assert(field.name.len > 0);

    if (def.kind == .media) {
        return false;
    }

    const kind = @import("../../model/kinds.zig").find(registry.kinds(ctx), field.kind);

    if (kind != null and kind.?.storage == .ref) {
        return false;
    }

    const plain = std.mem.eql(u8, field.name, def.title_field) or
        std.mem.eql(u8, field.name, "slug");

    return field.encrypted or (!plain and (def.vault != null or ruled(def)));
}

/// The vault a type's values are sealed in at rest; null for a type in clear, and for a media
/// type, whose files are what its vault seals (`operations/media`), not its record's values.
fn vault_of(def: Def) ?@import("../../publr/model/vault.zig").Vault {
    std.debug.assert(def.handle.len > 0);

    const in = def.vault orelse return null;

    if (def.kind == .media or in.encrypted != .at_rest) {
        return null;
    }

    return in;
}

/// The vault a type's fields `.encrypted` one by one are sealed in: the type's (at rest),
/// else the system vault; null when none is.
fn fields_vault(def: Def) ?@import("../../publr/model/vault.zig").Vault {
    std.debug.assert(def.handle.len > 0);

    if (def.kind == .media) {
        return null;
    }

    for (def.fields) |field| {
        if (field.encrypted) {
            const own = def.vault orelse return @import("../../publr/model/vault.zig").system;

            return if (own.encrypted == .at_rest) own else null;
        }
    }

    return null;
}

/// The vault any of the type's values are sealed in, the whole type or some fields.
fn vault_for(def: Def) ?@import("../../publr/model/vault.zig").Vault {
    return vault_of(def) orelse fields_vault(def);
}

/// Whether the type seals any value: what the activity log masks.
pub fn seals_any(def: Def) bool {
    return vault_for(def) != null or ruled(def);
}

/// Whether the type's records are sealed record by record, as its vault rule chooses.
fn ruled(def: Def) bool {
    return def.vault_rule.len > 0 and def.kind != .media;
}

/// The vault the type's rule chooses for this record's document; null to keep it in clear.
fn chosen(ctx: *Ctx, def: Def, document: std.json.Value) Error!?Vault {
    std.debug.assert(ruled(def));

    const dot = std.mem.indexOfScalar(u8, def.vault_rule, '.') orelse return error.Invalid;
    const Json = sdk.operation.Json;
    const Asked = struct {
        type: []const u8,
        document: Json,
    };
    var plugin = ctx.*;

    plugin.caller = .system;
    plugin.plugin = def.vault_rule[0..dot];
    plugin.plugin_code = false;
    plugin.app_plugins = null;
    plugin.reads = null;

    const answer = try registry.SDK.call_named(&plugin, def.vault_rule, Asked, Chosen, .{
        .type = def.handle,
        .document = try Json.from_tree(ctx.arena, document),
    });

    ctx.next_operation_id = plugin.next_operation_id;

    if (answer.vault.len == 0) {
        return null;
    }

    for (def.vault_choices) |choice| {
        if (std.mem.eql(u8, choice.name, answer.vault)) {
            return choice;
        }
    }

    // A vault the type does not name: refused, never kept in clear by mistake.
    return error.Invalid;
}

/// The keys any of the type's sealed values may open with: its vault's, or each one its rule
/// may choose.
fn keys_of(ctx: *Ctx, def: Def) Error![]const sealed_value.Key {
    std.debug.assert(def.handle.len > 0);

    var keys: std.ArrayList(sealed_value.Key) = .empty;

    if (vault_for(def)) |in| {
        if (try vault.key_of(ctx, in, .read)) |key| {
            keys.append(ctx.arena, key) catch return error.OutOfMemory;
        }
    }

    if (ruled(def)) {
        for (def.vault_choices) |choice| {
            if (try vault.key_of(ctx, choice, .read)) |key| {
                keys.append(ctx.arena, key) catch return error.OutOfMemory;
            }
        }
    }

    return keys.items;
}

/// Whether the top-level field `name` is sealed in the type.
fn sealed_field(def: Def, name: []const u8) bool {
    std.debug.assert(name.len > 0);

    if (vault_of(def) != null or ruled(def)) {
        return !std.mem.eql(u8, name, def.title_field) and !std.mem.eql(u8, name, "slug");
    }

    for (def.fields) |field| {
        if (std.mem.eql(u8, field.name, name)) {
            return field.encrypted;
        }
    }

    return false;
}

/// The names of the top-level fields with `pick` set (`encrypted`, `lookup`).
fn names_with(
    arena: std.mem.Allocator,
    def: Def,
    comptime pick: []const u8,
) error{OutOfMemory}![]const []const u8 {
    std.debug.assert(def.fields.len <= model.field.fields_max);

    var names: std.ArrayList([]const u8) = .empty;

    for (def.fields) |field| {
        if (@field(field, pick)) {
            try names.append(arena, field.name);
        }
    }

    return names.items;
}

/// How the record's values are sealed as they are written; null to keep them in clear. A type
/// with a vault rule asks it, with the record's `document`. The vault's key is made the first
/// time a record is written into it.
pub fn of(ctx: *Ctx, def: Def, document: std.json.Value) Error!?Sealing {
    std.debug.assert(def.fields.len <= model.field.fields_max);

    const picked = if (ruled(def)) try chosen(ctx, def, document) else null;
    const in = picked orelse vault_for(def) orelse return null;
    const key = try vault.key_of(ctx, in, .make) orelse return null;
    const whole = picked != null or vault_of(def) != null;

    return .{
        .key = key,
        .arena = ctx.arena,
        .plain = if (whole) try plain_of(ctx.arena, def) else &.{},
        .only = if (whole) &.{} else try names_with(ctx.arena, def, "encrypted"),
        .lookups = try names_with(ctx.arena, def, "lookup"),
    };
}

/// An exact lookup of a `.lookup` field: the row to compare and the fingerprint of `text`;
/// null when the vault holds no key yet (nothing was sealed, so nothing matches).
pub const Lookup = struct {
    field: []const u8,
    fingerprint: []const u8,
};

pub fn lookup_of(ctx: *Ctx, def: Def, field: []const u8, text: []const u8) Error!?Lookup {
    std.debug.assert(field.len > 0);

    const in = vault_for(def) orelse return null;
    const key = try vault.key_of(ctx, in, .read) orelse return null;

    return .{
        .field = try sealed_value.lookup_field(ctx.arena, field),
        .fingerprint = try sealed_value.fingerprint(ctx.arena, key, field, text),
    };
}

/// The record's values written into `slot` of `values` (the records' store), sealed when its
/// type is in a vault.
pub fn write(
    comptime values: type,
    ctx: *Ctx,
    def: Def,
    record_id: []const u8,
    slot: []const u8,
    type_id: []const u8,
    fields: []const model.field.Def,
    value: std.json.Value,
) Error!void {
    std.debug.assert(record_id.len > 0);
    std.debug.assert(slot.len > 0);

    const known = registry.kinds(ctx);

    if (comptime @hasDecl(values, "write_sealed")) {
        if (end_to_end(def)) {
            return write_end_to_end(values, ctx, def, record_id, slot, type_id, value);
        }

        if (try of(ctx, def, value)) |sealing| {
            return values.write_sealed(
                known,
                ctx,
                ctx.db,
                record_id,
                slot,
                type_id,
                fields,
                value,
                &sealing,
            );
        }
    }

    return values.write(known, ctx, ctx.db, record_id, slot, type_id, fields, value);
}

/// A record sealed end to end written again (its title changed, a version restored, its
/// type's fields moved): its title as any record's, its sealed rows kept as they came.
fn write_end_to_end(
    comptime values: type,
    ctx: *Ctx,
    def: Def,
    record_id: []const u8,
    slot: []const u8,
    type_id: []const u8,
    value: std.json.Value,
) Error!void {
    std.debug.assert(end_to_end(def));
    std.debug.assert(record_id.len > 0);

    const kept = try store.sealed_records.of(ctx.db, ctx.arena, record_id);
    const stored = try stored_def(ctx, def);

    const known = registry.kinds(ctx);

    try values.write(known, ctx, ctx.db, record_id, slot, type_id, stored.fields, value);

    if (kept) |sealed| {
        try store.sealed_records.put(ctx.db, record_id, slot, type_id, sealed);
    }
}

/// The record's rows with every sealed value opened; as they are for a type in clear. A
/// value that does not open (no key here, or damaged) stays sealed text.
pub fn opened(ctx: *Ctx, def: Def, record_id: []const u8, rows: []const Row) Error![]const Row {
    std.debug.assert(record_id.len > 0);
    std.debug.assert(rows.len <= model.document.rows_max);

    if (!seals_any(def)) {
        return rows;
    }

    const keys = try keys_of(ctx, def);
    const out = ctx.arena.dupe(Row, rows) catch return error.OutOfMemory;

    for (out) |*row| {
        if (row.value != .text or !sealed_value.is_sealed(row.value.text)) {
            continue;
        }

        const at = try store.values.sealing_context(ctx.arena, record_id, row.field, row.ordinal);
        const value = for (keys) |key| {
            if (try sealed_value.open(ctx.arena, key, at, row.value.text)) |found| break found;
        } else continue;

        row.value = switch (value) {
            .text => |text| .{
                .text = text,
            },
            .integer => |number| .{
                .integer = number,
            },
            .real => |number| .{
                .real = number,
            },
        };
    }

    return out;
}

/// A whole copy of a record's document as JSON (a version, a named snapshot, a scheduled
/// change) with each value of a type in a vault sealed, top-level field by field: the title,
/// the slug and references stay as they are, so a list of versions still shows titles. As it
/// is for a type in clear.
pub fn sealed_text(ctx: *Ctx, def: Def, record_id: []const u8, text: []const u8) Error![]const u8 {
    std.debug.assert(record_id.len > 0);

    // JSON at the edge: a kept copy (a snapshot as stored) read to seal it again.
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, text, .{}) catch
        return error.Invalid;
    const sealing = try of(ctx, def, parsed) orelse return text;

    return rewritten(ctx, def, record_id, text, .{
        .seal = &sealing,
    });
}

/// `sealed_text` for a document Publr holds as a tree (the live one, assembled): sealed and
/// written once, as the copy is kept.
pub fn sealed_tree(
    ctx: *Ctx,
    def: Def,
    record_id: []const u8,
    document: std.json.Value,
) Error![]const u8 {
    std.debug.assert(record_id.len > 0);

    const sealing = try of(ctx, def, document) orelse return kept_text(ctx, document);

    return sealed_with(ctx, def, record_id, document, &sealing);
}

/// `sealed_tree` for part of a record (a scheduled change's fields): the type's rule, if it
/// has one, is asked about `judged`, the record as it will be, not about the part.
pub fn sealed_part(
    ctx: *Ctx,
    def: Def,
    record_id: []const u8,
    part: std.json.Value,
    judged: std.json.Value,
) Error![]const u8 {
    std.debug.assert(record_id.len > 0);

    const sealing = try of(ctx, def, judged) orelse return kept_text(ctx, part);

    return sealed_with(ctx, def, record_id, part, &sealing);
}

/// `document` with its sealed fields sealed (on a copy of its top level), written once.
fn sealed_with(
    ctx: *Ctx,
    def: Def,
    record_id: []const u8,
    document: std.json.Value,
    sealing: *const Sealing,
) Error![]const u8 {
    std.debug.assert(record_id.len > 0);

    if (document != .object) {
        return kept_text(ctx, document);
    }

    var tree: std.json.Value = .{
        .object = document.object.clone(ctx.arena) catch return error.OutOfMemory,
    };

    try rewrite(ctx, def, record_id, &tree, .{
        .seal = sealing,
    });

    return kept_text(ctx, tree);
}

fn kept_text(ctx: *Ctx, value: std.json.Value) Error![]const u8 {
    std.debug.assert(value != .number_string or value.number_string.len > 0);

    // JSON at the edge: the copy as it is stored (a snapshot, a scheduled change).
    return std.json.Stringify.valueAlloc(ctx.arena, value, .{}) catch error.OutOfMemory;
}

/// `sealed_text` opened again; a value that does not open stays sealed text.
pub fn opened_text(ctx: *Ctx, def: Def, record_id: []const u8, text: []const u8) Error![]const u8 {
    std.debug.assert(record_id.len > 0);

    if (!seals_any(def) or text.len == 0) {
        return text;
    }

    var opened_so_far = text;

    // Each key opens what it sealed; the rest stays as it is for the next.
    for (try keys_of(ctx, def)) |key| {
        opened_so_far = try rewritten(ctx, def, record_id, opened_so_far, .{
            .open = key,
        });
    }

    return opened_so_far;
}

const Way = union(enum) {
    seal: *const Sealing,
    open: sealed_value.Key,
};

fn rewritten(
    ctx: *Ctx,
    def: Def,
    record_id: []const u8,
    text: []const u8,
    way: Way,
) Error![]const u8 {
    std.debug.assert(record_id.len > 0);

    // JSON at the edge: a kept copy (a snapshot) as stored.
    var parsed = std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, text, .{}) catch
        return error.Invalid;

    if (parsed != .object) {
        return text;
    }

    try rewrite(ctx, def, record_id, &parsed, way);

    // JSON at the edge: the copy written back as it is stored.
    return std.json.Stringify.valueAlloc(ctx.arena, parsed, .{}) catch error.OutOfMemory;
}

/// Each sealed field of `parsed` sealed or opened in place.
fn rewrite(
    ctx: *Ctx,
    def: Def,
    record_id: []const u8,
    parsed: *std.json.Value,
    way: Way,
) Error!void {
    std.debug.assert(record_id.len > 0);
    std.debug.assert(parsed.* == .object);

    for (def.fields) |field| {
        const value = parsed.object.getPtr(field.name) orelse continue;
        const kept = !sealed_field(def, field.name);
        const kind = @import("../../model/kinds.zig").find(registry.kinds(ctx), field.kind);
        const reference = if (kind) |found| found.storage == .ref else false;

        if (kept or reference or value.* == .null) {
            continue;
        }

        const at = try std.fmt.allocPrint(ctx.arena, "{s}.{s}#copy", .{ record_id, field.name });

        switch (way) {
            .seal => |sealing| {
                // JSON at the edge: the field's value as its sealed copy stores it.
                const json = std.json.Stringify.valueAlloc(ctx.arena, value.*, .{}) catch
                    return error.OutOfMemory;

                value.* = .{
                    .string = try sealed_value.seal(ctx.arena, sealing.key, at, .{
                        .text = json,
                    }),
                };
            },
            .open => |key| {
                if (value.* != .string) {
                    continue;
                }

                const opened_value = try sealed_value.open(ctx.arena, key, at, value.string) orelse
                    continue;

                // JSON at the edge: the field's value as its sealed copy stored it.
                value.* = std.json.parseFromSliceLeaky(
                    std.json.Value,
                    ctx.arena,
                    opened_value.text,
                    .{},
                ) catch continue;
            },
        }
    }
}

/// What a type's own pages (its list of records) say of its sealing; empty for a type in
/// clear.
pub fn type_notice(arena: std.mem.Allocator, def: Def) Error![]const u8 {
    std.debug.assert(def.handle.len > 0);

    if (end_to_end(def)) {
        return end_to_end_type_notice;
    }

    if (vault_of(def)) |in| {
        return std.fmt.allocPrint(arena, "Records of this type are kept sealed in {s}; " ++
            "their titles stay in clear.", .{try vault_words(arena, in)}) catch
            error.OutOfMemory;
    }

    if (ruled(def)) {
        return "Its plugin decides, record by record, which records are kept sealed.";
    }

    const in = fields_vault(def) orelse return "";
    var labels: std.ArrayList(u8) = .empty;

    for (def.fields) |field| {
        if (field.encrypted) {
            const comma = if (labels.items.len > 0) ", " else "";

            labels.print(arena, "{s}{s}", .{ comma, field.label }) catch
                return error.OutOfMemory;
        }
    }

    const where = try vault_words(arena, in);

    return std.fmt.allocPrint(arena, "Some fields of this type are kept sealed in {s}: " ++
        "{s}.", .{ where, labels.items }) catch error.OutOfMemory;
}

/// What the record's editor says of its sealing, in a sentence; empty when none of it is
/// sealed. `record_id` empty for a record not saved yet.
pub fn notice_of(ctx: *Ctx, def: Def, record_id: []const u8) Error![]const u8 {
    std.debug.assert(def.handle.len > 0);

    const arena = ctx.arena;

    if (end_to_end(def)) {
        return end_to_end_notice;
    }

    if (vault_of(def)) |in| {
        return std.fmt.allocPrint(arena, "This record's values are kept sealed in {s}; " ++
            "its title stays in clear.", .{try vault_words(arena, in)}) catch
            error.OutOfMemory;
    }

    if (ruled(def)) {
        if (record_id.len == 0) {
            return "Its plugin decides, as it is saved, whether this record is kept sealed.";
        }

        for (try store.values.read(ctx.db, arena, record_id, store.values.live)) |row| {
            if (row.value == .text and sealed_value.is_sealed(row.value.text)) {
                return "This record is kept sealed in a vault, as its plugin decided; its " ++
                    "title stays in clear.";
            }
        }

        return "";
    }

    const in = fields_vault(def) orelse return "";

    // Which fields is said beside each of them: here only that some are.
    return std.fmt.allocPrint(arena, "Some of this record's data is kept sealed in {s}.", .{
        try vault_words(arena, in),
    }) catch error.OutOfMemory;
}

const end_to_end_notice = "Only its sender and the people who hold its vault can read " ++
    "it, each on their own device. Nobody else can: not this site, not Publr, not anyone " ++
    "with a copy of the database. Its title stays in clear.";

const end_to_end_type_notice = "Only each record's sender and the people who hold its " ++
    "vault can read it, each on their own device. Nobody else can: not this site, not " ++
    "Publr, not anyone with a copy of the database. Titles stay in clear.";

/// What a banner over the type's records or one of them is called: end-to-end encryption is
/// not sensitive data kept by the site, but data the site never reads.
pub fn notice_title(def: Def) []const u8 {
    std.debug.assert(def.handle.len > 0);

    return if (end_to_end(def)) "End-to-end encrypted." else "Sensitive data.";
}

fn vault_words(arena: std.mem.Allocator, in: Vault) Error![]const u8 {
    std.debug.assert(in.name.len > 0);

    if (std.mem.eql(u8, in.name, "system")) {
        return "the system vault";
    }

    return std.fmt.allocPrint(arena, "the {s} vault", .{in.name}) catch error.OutOfMemory;
}

/// Whether the whole record is kept sealed: its type is in a vault, or its rule put this one
/// in one (a record not saved yet: not known, so not).
pub fn whole_of(ctx: *Ctx, def: Def, record_id: []const u8) Error!bool {
    std.debug.assert(def.handle.len > 0);

    if (vault_of(def) != null) {
        return true;
    }

    if (!ruled(def) or record_id.len == 0) {
        return false;
    }

    for (try store.values.read(ctx.db, ctx.arena, record_id, store.values.live)) |row| {
        if (row.value == .text and sealed_value.is_sealed(row.value.text)) {
            return true;
        }
    }

    return false;
}

/// Whether two definitions of a type seal its records differently: a vault given, taken or
/// changed, a rule or its vaults changed, a field sealed or opened, a lookup added or
/// dropped. Then its records and their versions are written again.
pub fn changed(old: Def, new: Def) bool {
    std.debug.assert(old.handle.len > 0);
    std.debug.assert(new.handle.len > 0);

    if (!same_vault(vault_for(old), vault_for(new))) {
        return true;
    }

    const rule_moved = !std.mem.eql(u8, old.vault_rule, new.vault_rule) or
        old.vault_choices.len != new.vault_choices.len;

    if (rule_moved) {
        return true;
    }

    for (old.vault_choices, new.vault_choices) |before, after| {
        if (!std.mem.eql(u8, before.name, after.name)) {
            return true;
        }
    }

    for (new.fields) |field| {
        const before = for (old.fields) |was| {
            if (std.mem.eql(u8, was.name, field.name)) break was;
        } else {
            if (field.encrypted) return true;
            continue;
        };

        if (before.encrypted != field.encrypted or before.lookup != field.lookup) {
            return true;
        }
    }

    for (old.fields) |was| {
        const kept = for (new.fields) |field| {
            if (std.mem.eql(u8, was.name, field.name)) break true;
        } else false;

        if (!kept and was.encrypted) {
            return true;
        }
    }

    return false;
}

fn same_vault(before: ?Vault, after: ?Vault) bool {
    if (before == null or after == null) {
        return before == null and after == null;
    }

    return std.mem.eql(u8, before.?.name, after.?.name);
}
