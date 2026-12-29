//! What a unit is called where people read it: a record by its type and title
//! (`post · Hello world`), a term by its taxonomy and title, the rest by their kind and
//! name. And what it belongs to, which the review groups by. Read on a copy through its
//! ctx (`documents.zig`).
const std = @import("std");
const publr = @import("../../publr/root.zig");
const units = @import("units.zig");
const definitions = @import("definitions.zig");
const documents = @import("documents.zig");

const Ctx = publr.Ctx;
const Unit = units.Unit;
pub const Def = documents.Def;

pub const Named = struct {
    label: []const u8,
    group: []const u8,
};

/// The unit as one copy has it; its key alone when that copy has none of it.
pub fn of(arena: std.mem.Allocator, ctx: *Ctx, unit: Unit) !Named {
    std.debug.assert(unit.key.len > 0);

    return switch (unit.kind) {
        .record => try document(arena, ctx, unit, "record"),
        .term => try document(arena, ctx, unit, "term"),
        .content_type => .{
            .label = unit.key,
            .group = "Content types",
        },
        .taxonomy => .{
            .label = unit.key,
            .group = "Taxonomies",
        },
        .field_group => .{
            .label = unit.key,
            .group = "Custom fields",
        },
        .plugin => .{
            .label = unit.key,
            .group = "Plugins",
        },
        .app => .{
            .label = unit.key,
            .group = "Apps",
        },
        .file => .{
            .label = unit.key,
            .group = "Project",
        },
    };
}

fn document(
    arena: std.mem.Allocator,
    ctx: *Ctx,
    unit: Unit,
    comptime noun: []const u8,
) !Named {
    std.debug.assert(unit.key.len > 0);

    const unknown: Named = .{
        .label = try std.fmt.allocPrint(arena, noun ++ " {s}", .{unit.key}),
        .group = noun,
    };
    const found = try documents.document(ctx, arena, unit.kind, unit.key) orelse return unknown;
    const def = try documents.definition(ctx, unit.kind, found.type_id) orelse return unknown;
    const title = documents.title_of(found, def.title_field) orelse unit.key;

    return .{
        .label = try std.fmt.allocPrint(arena, "{s} · {s}", .{ def.handle, title }),
        .group = def.handle,
    };
}

/// A conflicting part as people read it, and how it may be settled: `list` (the values put
/// together and ordered), `text` (one text written from both), `single` (one side's).
pub const PartNamed = struct {
    label: []const u8,
    mode: []const u8,
    /// Its values point at documents: shown by what those are called.
    refers: bool = false,
    /// The field's kind (`string`, `reference`, ...), and whether it holds many values;
    /// empty for a part that is not a field.
    kind: []const u8 = "",
    many: bool = false,
    /// For a reference, the types it may point at, by handle; none means any.
    targets: []const []const u8 = &.{},
};

/// A part's label and how it is settled. A field's kind comes from the first of `copies`
/// whose type has it: a field added on one side only is in that side's definition alone.
pub fn part(
    arena: std.mem.Allocator,
    copies: []const *Ctx,
    unit: Unit,
    name: []const u8,
) !PartNamed {
    std.debug.assert(unit.key.len > 0);
    std.debug.assert(copies.len > 0);

    return part_in(arena, try types_of(arena, copies, unit), unit, name);
}

/// The unit's type definition in each of `copies`, in their order (null where a copy has
/// not the document or its type): read once for all the unit's parts, never once a part.
pub fn types_of(arena: std.mem.Allocator, copies: []const *Ctx, unit: Unit) ![]const ?Def {
    std.debug.assert(copies.len > 0);
    std.debug.assert(unit.key.len > 0);

    const found = try arena.alloc(?Def, copies.len);

    for (copies, found) |ctx, *def| {
        def.* = try definition_of(arena, ctx, unit);
    }

    return found;
}

/// `part`, with the copies' definitions already read (`types_of`).
pub fn part_in(
    arena: std.mem.Allocator,
    types: []const ?Def,
    unit: Unit,
    name: []const u8,
) !PartNamed {
    std.debug.assert(unit.key.len > 0);
    std.debug.assert(name.len > 0);

    if (std.mem.indexOf(u8, name, ", changed ") != null) {
        return .{
            .label = try std.fmt.allocPrint(arena, "The whole {t}", .{unit.kind}),
            .mode = "single",
        };
    }

    if (std.mem.startsWith(u8, name, "file:")) {
        return .{
            .label = name["file:".len..],
            .mode = "single",
        };
    }

    // A file's facts in the media library, beside its record's fields.
    if (std.mem.startsWith(u8, name, "media.")) {
        return .{
            .label = try media_label(arena, name["media.".len..]),
            .mode = "single",
        };
    }

    // The value says which field it is: its card shows the label, the name and the kind.
    if (definitions.field_name(name) != null) {
        return .{
            .label = "Field",
            .mode = "single",
        };
    }

    if (definitions.is_shell(name)) {
        return .{
            .label = "Settings",
            .mode = "single",
        };
    }

    const hash = std.mem.indexOfScalar(u8, name, '#') orelse {
        // A column of the unit's own row: `content_types.name`.
        const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return .{
            .label = try humanized(arena, name),
            .mode = "single",
        };

        return .{
            .label = try humanized(arena, name[dot + 1 ..]),
            .mode = "single",
        };
    };

    return value_part(arena, types, name[0..hash], name[hash + 1 ..]);
}

/// A value's part, `<table>#<slot>.<path>`: labelled by its field, settled by its kind.
fn value_part(
    arena: std.mem.Allocator,
    types: []const ?Def,
    table: []const u8,
    rest: []const u8,
) !PartNamed {
    std.debug.assert(table.len > 0);

    const dot = std.mem.indexOfScalar(u8, rest, '.') orelse {
        return .{
            .label = try table_label(arena, table),
            .mode = "single",
        };
    };
    const slot = rest[0..dot];
    const path = rest[dot + 1 ..];

    if (path.len == 0) {
        return .{
            .label = try table_label(arena, table),
            .mode = "single",
        };
    }

    const top = path[0 .. std.mem.indexOfScalar(u8, path, '.') orelse path.len];
    const field = for (types) |given| {
        const def = given orelse continue;

        if (documents.field_of(def, top)) |found| {
            break found;
        }
    } else null;
    const nested = top.len < path.len;
    const shown = if (field) |found| found.label else try humanized(arena, top);
    const label = if (nested)
        try std.fmt.allocPrint(arena, "{s} › {s}", .{ shown, path[top.len + 1 ..] })
    else
        shown;
    const slotted = if (std.mem.eql(u8, slot, "live"))
        label
    else if (std.mem.eql(u8, slot, "pending"))
        try std.fmt.allocPrint(arena, "{s} (unpublished edits)", .{label})
    else
        try std.fmt.allocPrint(arena, "{s} ({s})", .{ label, slot });
    const kind = if (field) |found| found.kind else "";
    const many = if (field) |found| found.many else false;
    const mode = if (nested)
        "single"
    else if (many or std.mem.eql(u8, kind, "terms"))
        "list"
    else if (is_one_of(kind, &.{ "string", "text", "richtext" }))
        "text"
    else
        "single";

    return .{
        .label = slotted,
        .mode = mode,
        .refers = is_one_of(kind, &.{ "reference", "image", "terms", "media" }),
        .kind = kind,
        .many = many,
        .targets = if (field) |found| found.options.to else &.{},
    };
}

/// The definition of the document's type as this copy has it; null when the copy has not
/// the document or its type, and for a unit that is not a document.
fn definition_of(arena: std.mem.Allocator, ctx: *Ctx, unit: Unit) !?Def {
    std.debug.assert(ctx.now().ms >= 0);

    if (unit.kind != .record and unit.kind != .term) {
        return null;
    }

    const found = try documents.document(ctx, arena, unit.kind, unit.key) orelse return null;

    return documents.definition(ctx, unit.kind, found.type_id);
}

fn is_one_of(text: []const u8, options: []const []const u8) bool {
    std.debug.assert(text.len <= 1 << 24);

    for (options) |option| {
        if (std.mem.eql(u8, text, option)) {
            return true;
        }
    }

    return false;
}

/// A column of a file's `media` row as the media library names it.
fn media_label(arena: std.mem.Allocator, column: []const u8) ![]const u8 {
    std.debug.assert(column.len <= 1 << 24);

    const named = [_][2][]const u8{
        .{ "filename", "File name" },
        .{ "mime_type", "File type" },
        .{ "storage_key", "File" },
        .{ "hash", "File contents" },
        .{ "private", "Private" },
    };

    for (named) |pair| {
        if (std.mem.eql(u8, pair[0], column)) {
            return pair[1];
        }
    }

    return humanized(arena, column);
}

/// What a table's rows are called when they change as one.
fn table_label(arena: std.mem.Allocator, table: []const u8) ![]const u8 {
    std.debug.assert(table.len <= 1 << 24);

    if (std.mem.eql(u8, table, "field_groups")) {
        return "Field group";
    }

    if (std.mem.eql(u8, table, "record_terms")) {
        return "Terms";
    }

    return humanized(arena, table);
}

/// `seo_title` as `Seo title`.
fn humanized(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    std.debug.assert(name.len <= 1 << 24);

    if (name.len == 0) {
        return name;
    }

    const text = try arena.dupe(u8, name);

    for (text) |*char| {
        if (char.* == '_') {
            char.* = ' ';
        }
    }

    text[0] = std.ascii.toUpper(text[0]);

    return text;
}

/// A document pointed at, as a card shows it; null when this copy does not have it.
pub const Card = struct {
    title: []const u8,
    type_name: []const u8,
    status: []const u8,
    /// Where it is edited in the admin.
    href: []const u8,
};

/// What a reference points at, named: a record, or a term (a category, a media folder).
pub fn card(arena: std.mem.Allocator, ctx: *Ctx, id: []const u8) !?Card {
    std.debug.assert(id.len > 0);

    for ([_]@import("units.zig").Kind{ .record, .term }) |kind| {
        const found = try documents.document(ctx, arena, kind, id) orelse continue;
        const def = try documents.definition(ctx, kind, found.type_id) orelse continue;

        return .{
            .title = documents.title_of(found, def.title_field) orelse id,
            .type_name = def.name,
            .status = found.status,
            .href = try std.fmt.allocPrint(arena, "/admin/{s}/{s}", .{
                if (kind == .record) "content" else "terms",
                id,
            }),
        };
    }

    return null;
}

/// The fields of the document's type, in the order the type lists them.
pub fn field_order(arena: std.mem.Allocator, ctx: *Ctx, unit: Unit) ![]const []const u8 {
    std.debug.assert(unit.key.len > 0);

    const def = try definition_of(arena, ctx, unit) orelse return &.{};
    const names = try arena.alloc([]const u8, def.fields.len);

    for (def.fields, names) |field, *name| {
        name.* = field.name;
    }

    return names;
}
