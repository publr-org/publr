//! One unit compared part by part across the base, the other side and here: what a person
//! reads to settle a merge. Every field of the document's type shows, in the type's order,
//! with who changed it; a column of the unit's own row or a pending copy shows only when it
//! changed. Search text is made from the values, so it never shows.
const std = @import("std");
const publr = @import("../../publr/root.zig");
const units = @import("units.zig");
const merge = @import("three_way.zig");
const labels = @import("labels.zig");
const settle = @import("settle.zig");
const compare = @import("compare.zig");
const engine = @import("engine.zig");
const states = @import("states.zig");
const settings = @import("readable.zig");
const shown_files = @import("shown_files.zig");
const shown_types = @import("shown_types.zig");
const admin_compare = publr.Host.admin_pages.compare;
const interface = @import("../../publr/operations/merge.zig");

const Here = engine.Here;
const Unit = units.Unit;

const Sides = struct {
    base: merge.Parts,
    ours: merge.Parts,
    theirs: merge.Parts,
    /// Where a document pointed at is looked up: here first, then the other side.
    here: *publr.Ctx,
    there: *publr.Ctx,
    /// Where the unit's files are read from, what this page has read of them.
    files: *shown_files.Reader,
    /// The unit's type as `here` and `there` have it, read once for every part's label.
    types: [2]?labels.Def,
};

pub fn unit(
    here: Here,
    from_ref: []const u8,
    to_ref: []const u8,
    into_ref: []const u8,
    text: []const u8,
) !interface.Inspected {
    const found = Unit.parse(text) orelse return error.Invalid;
    const arena = here.ctx.arena();
    const io = publr.Host.io(here.ctx);
    var from = try compare.open(here, from_ref);
    defer from.close();
    var to = try compare.open(here, to_ref);
    defer to.close();
    var into = try compare.open(here, into_ref);
    defer into.close();

    const theirs = try units.capture(io, arena, to.copy, found);
    const ours = try units.capture(io, arena, into.copy, found);
    const base = try compare.common_base(arena, .{
        .from = from.copy.database,
        .to = to.copy.database,
        .into = into.copy.database,
    }, found, .{
        .base = try units.capture(io, arena, from.copy, found),
        .ours = ours,
        .theirs = theirs,
    });
    var reader: shown_files.Reader = .{
        .io = io,
        .blobs = here.copy().blobs,
    };
    const sides: Sides = .{
        .base = try merge.parts_of(arena, found.kind, base),
        .ours = try merge.parts_of(arena, found.kind, ours),
        .theirs = try merge.parts_of(arena, found.kind, theirs),
        .here = into.copy.ctx,
        .there = to.copy.ctx,
        .files = &reader,
        .types = try types_here_there(arena, into.copy.ctx, to.copy.ctx, found),
    };
    const named = try labels.of(arena, if (ours.len > 0) into.copy.ctx else to.copy.ctx, found);

    return .{
        .unit = text,
        .label = named.label,
        .base = try engine.keep(here, base),
        .ours = try engine.keep(here, ours),
        .theirs = try engine.keep(here, theirs),
        .parts = try parts_of(arena, found, sides),
    };
}

/// One change made, part by part: what it replaced (`ours`, which is also the
/// base) beside what it put there (`theirs`), read from the states it kept in `connection`;
/// the documents it names looked up through `copy`, the calls on that copy.
pub fn step(
    here: Here,
    connection: publr.Host.Database,
    copy: *publr.Ctx,
    blobs: []const u8,
    text: []const u8,
    label: []const u8,
    before: []const u8,
    after: []const u8,
) !interface.Inspected {
    const found = Unit.parse(text) orelse return error.Invalid;
    const arena = here.ctx.arena();
    const replaced = try merge.parts_of(
        arena,
        found.kind,
        try states.state_of(connection, arena, before),
    );
    const put = try merge.parts_of(
        arena,
        found.kind,
        try states.state_of(connection, arena, after),
    );
    var reader: shown_files.Reader = .{
        .io = publr.Host.io(here.ctx),
        .blobs = blobs,
    };
    const sides: Sides = .{
        .base = replaced,
        .ours = replaced,
        .theirs = put,
        .here = copy,
        .there = copy,
        .files = &reader,
        .types = try types_here_there(arena, copy, copy, found),
    };

    return .{
        .unit = text,
        .label = label,
        .base = before,
        .ours = before,
        .theirs = after,
        .parts = try parts_of(arena, found, sides),
    };
}

/// The parts to show, the type's fields first in its order.
fn parts_of(arena: std.mem.Allocator, found: Unit, sides: Sides) ![]const interface.Part {
    std.debug.assert(found.key.len > 0);

    const copy = if (sides.ours.count() > 0) sides.here else sides.there;
    const order = try labels.field_order(arena, copy, found);
    var names: merge.Parts = .empty;

    for ([_]merge.Parts{ sides.base, sides.ours, sides.theirs }) |side| {
        for (side.keys()) |name| {
            try names.put(arena, name, .null);
        }
    }

    var fields: std.ArrayList(interface.Part) = .empty;
    var others: std.ArrayList(interface.Part) = .empty;

    for (order) |field| {
        for (names.keys()) |name| {
            if (std.mem.eql(u8, field_of(name) orelse "", field) and is_live(name)) {
                try fields.append(arena, try part_of(arena, found, sides, name));
            }
        }
    }

    for (names.keys()) |name| {
        if (merge.is_derived(found.kind, name)) {
            continue;
        }

        const listed = field_of(name) != null and is_live(name) and contains(
            order,
            field_of(name).?,
        );

        if (listed) {
            continue;
        }

        // A file neither side changed is never read.

        if (shown_files.is_file(name) and try unchanged(arena, sides, name)) {
            continue;
        }

        const part = try part_of(arena, found, sides, name);

        const hidden = is_bookkeeping(name) and !std.mem.eql(u8, part.state, "conflict");

        if (!hidden and !std.mem.eql(u8, part.state, "same") and
            !std.mem.endsWith(u8, name, ".changed"))
        {
            try others.append(arena, part);
        }
    }

    try fields.appendSlice(arena, others.items);

    // A media record's file first: what it is, before its facts.
    for (fields.items, 0..) |part, index| {
        if (index > 0 and std.mem.eql(u8, part.part, file_part)) {
            const file = fields.orderedRemove(index);
            try fields.insert(arena, 0, file);
            break;
        }
    }

    if (found.kind == .plugin) {
        return plugin_parts(arena, sides, fields.items);
    }

    if (shown_types.applies(found.kind)) {
        return shown_types.parts(arena, fields.items);
    }

    return fields.items;
}

/// A plugin as its page shows it, not its row's columns: the plugin, whether it runs, what
/// it asks to do. While a column is in conflict the columns stay, since those are what a
/// person settles.
fn plugin_parts(
    arena: std.mem.Allocator,
    sides: Sides,
    raw: []const interface.Part,
) ![]const interface.Part {
    for (raw) |part| {
        if (std.mem.eql(u8, part.state, "conflict")) {
            return raw;
        }
    }

    const base = try plugin_values(arena, sides.base);
    const ours = try plugin_values(arena, sides.ours);
    const theirs = try plugin_values(arena, sides.theirs);
    const Field = struct {
        name: []const u8,
        label: []const u8,
        mode: []const u8,
    };
    const fields = [_]Field{
        .{
            .name = "plugin",
            .label = "Plugin",
            .mode = "single",
        },
        .{
            .name = "enabled",
            .label = "Enabled",
            .mode = "single",
        },
        .{
            .name = "requests",
            .label = "Asks to",
            .mode = "list",
        },
    };
    const parts = try arena.alloc(interface.Part, fields.len);

    inline for (fields, 0..) |field, index| {
        const sets = [_][]const []const u8{
            @field(base, field.name),
            @field(ours, field.name),
            @field(theirs, field.name),
        };
        var values: std.ArrayList(interface.Value) = .empty;

        for ([_][]const u8{ "base", "ours", "theirs" }, sets) |side, set| {
            for (set) |json| {
                try values.append(arena, .{
                    .side = side,
                    .json = json,
                    .text = try text_of(arena, json),
                });
            }
        }

        parts[index] = .{
            .part = "plugin~" ++ field.name,
            .label = field.label,
            .mode = field.mode,
            .state = derived_state(sets[0], sets[1], sets[2]),
            .values = values.items,
        };
    }

    return parts;
}

/// Who changed a shown part: `both` when each side did, which the columns merge on their own.
fn derived_state(
    base: []const []const u8,
    ours: []const []const u8,
    theirs: []const []const u8,
) []const u8 {
    std.debug.assert(base.len <= 1 << 24);

    if (same_json(ours, theirs)) {
        return "same";
    }

    if (same_json(theirs, base)) {
        return "ours";
    }

    if (same_json(ours, base)) {
        return "theirs";
    }

    return "both";
}

fn same_json(left: []const []const u8, right: []const []const u8) bool {
    std.debug.assert(left.len <= 1 << 24);

    if (left.len != right.len) {
        return false;
    }

    for (left, right) |one, other| {
        if (!std.mem.eql(u8, one, other)) {
            return false;
        }
    }

    return true;
}

/// A shown value's words: a plugin's name, a request's sentence, Yes or No.
fn text_of(arena: std.mem.Allocator, json: []const u8) ![]const u8 {
    std.debug.assert(json.len <= 1 << 24);

    // JSON at the edge: a value as the database writes it out; one that is no JSON is shown
    // as it is.
    const read = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
    const parsed = read catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return json,
    };

    return switch (parsed) {
        .string => |text| text,
        .object => |object| for ([_][]const u8{ "plugin", "sentence" }) |key| {
            const value = object.get(key) orelse continue;

            if (value == .string) {
                break value.string;
            }
        } else json,
        else => json,
    };
}

/// One version's plugin row, from its columns, as it shows.
fn plugin_values(arena: std.mem.Allocator, parts: merge.Parts) !admin_compare.plugin.RowValues {
    const enabled = parts.get("sandboxed_plugins.enabled");

    return admin_compare.plugin.values_of(arena, .{
        .manifest = column_text(parts, "sandboxed_plugins.manifest", ""),
        .granted = column_text(parts, "sandboxed_plugins.granted", "[]"),
        .denied = column_text(parts, "sandboxed_plugins.denied", "[]"),
        .enabled = if (enabled) |value| value == .integer and value.integer != 0 else null,
    });
}

/// The unit's type here and there, each read once.
fn types_here_there(
    arena: std.mem.Allocator,
    here: *publr.Ctx,
    there: *publr.Ctx,
    found: Unit,
) ![2]?labels.Def {
    std.debug.assert(found.key.len > 0);

    const read = try labels.types_of(arena, &.{ here, there }, found);

    return .{ read[0], read[1] };
}

fn column_text(parts: merge.Parts, name: []const u8, empty: []const u8) []const u8 {
    const value = parts.get(name) orelse return empty;

    return if (value == .string and value.string.len > 0) value.string else empty;
}

fn part_of(arena: std.mem.Allocator, found: Unit, sides: Sides, name: []const u8) !interface.Part {
    std.debug.assert(name.len > 0);

    const base = sides.base.get(name);
    const ours = sides.ours.get(name);
    const theirs = sides.theirs.get(name);

    if (shown_files.is_file(name)) {
        const state = try state_of(arena, base, ours, theirs);

        return shown_files.part(arena, sides.files, found, name, state, .{ base, ours, theirs });
    }

    const types: []const ?labels.Def = if (sides.ours.count() > 0)
        &.{ sides.types[0], sides.types[1] }
    else
        &.{ sides.types[1], sides.types[0] };
    const named = try labels.part_in(arena, types, found, name);
    const state = try state_of(arena, base, ours, theirs);
    const base_values = try merge.values_of(arena, base);
    const our_values = try merge.values_of(arena, ours);
    const their_values = try merge.values_of(arena, theirs);
    const both = if (!std.mem.eql(u8, state, "conflict"))
        null
    else if (std.mem.eql(u8, named.mode, "list"))
        try settle.list_both(arena, base_values, our_values, their_values)
    else if (std.mem.eql(u8, named.mode, "text"))
        try settle.text_both(arena, base_values, our_values, their_values)
    else
        null;

    return .{
        .part = name,
        .label = named.label,
        .mode = named.mode,
        .kind = named.kind,
        .many = named.many,
        .targets = named.targets,
        .state = state,
        .values = try std.mem.concat(arena, interface.Value, &.{
            try shown(arena, sides, named.refers, "base", base_values, own_file(found, name)),
            try shown(arena, sides, named.refers, "ours", our_values, own_file(found, name)),
            try shown(arena, sides, named.refers, "theirs", their_values, own_file(found, name)),
        }),
        .both = if (both) |values| try std.json.Stringify.valueAlloc(arena, values, .{}) else "",
    };
}

fn unchanged(arena: std.mem.Allocator, sides: Sides, name: []const u8) error{OutOfMemory}!bool {
    std.debug.assert(name.len > 0);

    const state = try state_of(
        arena,
        sides.base.get(name),
        sides.ours.get(name),
        sides.theirs.get(name),
    );

    return std.mem.eql(u8, state, "same");
}

fn state_of(
    arena: std.mem.Allocator,
    base: ?std.json.Value,
    ours: ?std.json.Value,
    theirs: ?std.json.Value,
) error{OutOfMemory}![]const u8 {
    if (try merge.same(arena, ours, theirs)) {
        return "same";
    }

    if (try merge.same(arena, theirs, base)) {
        return "ours";
    }

    if (try merge.same(arena, ours, base)) {
        return "theirs";
    }

    return "conflict";
}

/// Each value as people see it: a document pointed at as its card.
fn shown(
    arena: std.mem.Allocator,
    sides: Sides,
    refers: bool,
    side: []const u8,
    values: []const std.json.Value,
    /// A media record's id when these are its file's values: the file is drawn as itself.
    file_of: []const u8,
) ![]interface.Value {
    const found = try arena.alloc(interface.Value, values.len);

    for (values, found) |value, *item| {
        const json = try std.json.Stringify.valueAlloc(arena, value, .{});
        const text = switch (value) {
            .string => |string| string,
            .null => "",
            .object => try settings.readable(arena, value),
            else => json,
        };

        item.* = .{
            .side = side,
            .json = json,
            .text = text,
        };

        if (refers and value == .string and value.string.len > 0) {
            const id = value.string;
            const card = try labels.card(arena, sides.here, id) orelse try labels.card(
                arena,
                sides.there,
                id,
            );

            if (card) |seen| {
                item.card_title = seen.title;
                item.card_type = seen.type_name;
                item.card_status = seen.status;
                item.card_href = seen.href;
            } else {
                item.card_title = id;
            }

            item.card_thumb = try thumb_of(arena, sides, id);
        }

        if (file_of.len > 0 and value == .string and value.string.len > 0) {
            item.card_thumb = try thumb_of(arena, sides, file_of);
        }
    }

    return found;
}

/// The media record a part is the file of (`…file`), for the file to be drawn; empty for
/// any other part.
/// A media record's file: where the library keeps it (`media.storage_key`).
const file_part = "media.storage_key";

fn own_file(found: Unit, name: []const u8) []const u8 {
    std.debug.assert(name.len > 0);

    if (found.kind != .record) {
        return "";
    }

    if (!std.mem.eql(u8, name, file_part)) {
        return "";
    }

    return found.key;
}

/// A media file's picture, read here first, then on the other side; empty for a document
/// that is no image.
fn thumb_of(arena: std.mem.Allocator, sides: Sides, id: []const u8) ![]const u8 {
    std.debug.assert(id.len > 0);

    for ([_]*publr.Ctx{ sides.here, sides.there }) |ctx| {
        const got = ctx.call(publr.operations.media.Get, .{
            .id = id,
            // Dropped error: a file one side cannot read is looked for on the other.
        }) catch continue;
        const file = got.media;

        if (!std.mem.eql(u8, file.family, "image") or file.missing or file.url.len == 0) return "";

        return try std.fmt.allocPrint(arena, "{s}?w=480", .{file.url});
    }

    return "";
}

/// `record_values#live.title` names the field `title`; null for anything not a value.
fn field_of(name: []const u8) ?[]const u8 {
    std.debug.assert(name.len <= 1 << 24);

    const hash = std.mem.indexOfScalar(u8, name, '#') orelse return null;
    const rest = name[hash + 1 ..];
    const dot = std.mem.indexOfScalar(u8, rest, '.') orelse return null;
    const path = rest[dot + 1 ..];

    return path[0 .. std.mem.indexOfScalar(u8, path, '.') orelse path.len];
}

/// A column people never manage (`records.id`, `records.created_at`): merged like any
/// other, shown only when both sides changed it.
fn is_bookkeeping(name: []const u8) bool {
    std.debug.assert(name.len <= 1 << 24);

    if (std.mem.indexOfScalar(u8, name, '#') != null) {
        return false;
    }

    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return false;
    const column = name[dot + 1 ..];

    // A file's: which record it is, its hash, and what the library marks it as itself.
    if (std.mem.startsWith(u8, name, "media.")) {
        const kept = [_][]const u8{
            "record",
            "hash",
            "created_at",
            "unreviewed",
            "missing",
            "pending",
        };

        for (kept) |known| {
            if (std.mem.eql(u8, column, known)) {
                return true;
            }
        }

        return false;
    }

    const columns = [_][]const u8{
        "id",
        "app",
        "created_at",
        "created_by",
        "updated_at",
        "updated_by",
    };

    for (columns) |known| {
        if (std.mem.eql(u8, column, known)) {
            return true;
        }
    }

    return std.mem.endsWith(u8, column, "_id");
}

fn is_live(name: []const u8) bool {
    return std.mem.indexOf(u8, name, "#live.") != null;
}

fn contains(list: []const []const u8, wanted: []const u8) bool {
    std.debug.assert(list.len <= 1 << 24);

    for (list) |item| {
        if (std.mem.eql(u8, item, wanted)) {
            return true;
        }
    }

    return false;
}
