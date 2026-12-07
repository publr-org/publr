//! Structure's Sensitive data switch, on a type of your own and on a field of it: what turning
//! it on changes in the fields, and, before it is turned off, what will be kept in clear. A
//! plugin's type and its declared fields are its plugin's to seal.
const std = @import("std");
const admin = @import("../admin.zig");
const store = @import("../../store.zig");
const model = @import("../../model.zig");
const vault = @import("../../publr/model/vault.zig");

const Error = admin.Error;
const Session = admin.Session;
const Def = store.definitions.Def;
const FieldDef = model.field.Def;

/// Whether the type's records are sealed in the system vault, the one Structure turns on.
pub fn sealed(def: Def) bool {
    std.debug.assert(def.fields.len <= model.field.fields_max);

    const in = def.vault orelse return false;

    return std.mem.eql(u8, in.name, vault.system.name) and in.encrypted == .at_rest;
}

/// Whether Structure offers the switch on the type: a record or settings type of your own,
/// in clear or sealed in the system vault.
pub fn offered(def: Def) bool {
    std.debug.assert(def.fields.len <= model.field.fields_max);

    if (def.system or def.owner.len > 0) {
        return false;
    }

    if (def.kind != .record and def.kind != .settings) {
        return false;
    }

    return def.vault == null or sealed(def);
}

/// The type as the form asks: sealed in the system vault, its fields kept as sealed values
/// are (never searched, unique or sorted by), or back in clear.
pub fn chosen(
    arena: std.mem.Allocator,
    known: []const model.kinds.Kind,
    def: Def,
    wanted: bool,
) Error!Def {
    std.debug.assert(offered(def));

    var kept = def;

    if (!wanted) {
        kept.vault = null;

        return kept;
    }

    if (def.vault == null) {
        kept.vault = vault.system;
    }

    const fields = try arena.dupe(FieldDef, def.fields);

    for (fields) |*field| {
        const plain = std.mem.eql(u8, field.name, def.title_field) or
            std.mem.eql(u8, field.name, "slug");
        const kind = model.kinds.find(known, field.kind) orelse continue;

        if (!plain and kind.storage != .ref) {
            field.* = model.field.sealed(field.*);
        }
    }

    kept.fields = fields;

    std.debug.assert(sealed(kept));

    return kept;
}

/// Before a sealed type goes back to clear: how many records' values will be kept in clear.
pub fn type_text(session: *Session, handle: []const u8) Error![]const u8 {
    std.debug.assert(handle.len > 0);
    std.debug.assert(session.signed_in());

    const row = store.content_types.get_by_handle(session.ctx.db, session.arena, handle) catch
        null;
    const count: u32 = if (row) |found|
        store.records.count_by_type(session.ctx.db, found.id) catch 0
    else
        0;

    return session.translated_count(
        "The values of {count} record will be kept in clear in the database.",
        "The values of {count} records will be kept in clear in the database.",
        count,
    );
}

/// Before a sealed field goes back to clear: how many of its values will be kept in clear.
pub fn field_text(session: *Session, handle: []const u8, path: []const u8) Error![]const u8 {
    std.debug.assert(handle.len > 0);
    std.debug.assert(path.len > 0);

    const row = store.content_types.get_by_handle(session.ctx.db, session.arena, handle) catch
        null;
    const count: u32 = if (row) |found|
        store.values.count_field(session.ctx.db, found.id, path) catch 0
    else
        0;

    return session.translated_count(
        "{count} value of this field will be kept in clear in the database.",
        "{count} values of this field will be kept in clear in the database.",
        count,
    );
}

/// The field as the form asks: sealed in its type's vault (else the system vault), never
/// searched, unique or sorted by, and found by its whole value when `lookup`; or in clear.
pub fn field_chosen(field: FieldDef, wanted: bool, lookup: bool) FieldDef {
    std.debug.assert(field.name.len > 0);

    var kept = field;

    kept.encrypted = wanted;
    kept.lookup = wanted and lookup;

    if (wanted) {
        kept = model.field.sealed(kept);
    }

    std.debug.assert(kept.encrypted or !kept.lookup);

    return kept;
}
