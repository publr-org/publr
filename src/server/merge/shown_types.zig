//! A content type or a taxonomy as its settings page shows it, not its row's columns: Public
//! as Yes or No, the editor by name, a stored setting as its lines; what people never manage
//! (whether the system owns it, the row its fields are kept in) left out, and so is a setting
//! that says nothing on any side. A part in conflict stays whole: it is what a person settles.
const std = @import("std");
const units = @import("units.zig");
const settings = @import("readable.zig");
const interface = @import("../../publr/operations/merge.zig");

const Part = interface.Part;
const Value = interface.Value;

pub fn applies(kind: units.Kind) bool {
    return kind == .content_type or kind == .taxonomy;
}

pub fn parts(arena: std.mem.Allocator, raw: []const Part) ![]const Part {
    std.debug.assert(raw.len <= std.math.maxInt(u32));

    var found: std.ArrayList(Part) = .empty;

    for (raw) |part| {
        if (std.mem.eql(u8, part.state, "conflict")) {
            try found.append(arena, part);
            continue;
        }

        const shown = try shown_part(arena, part) orelse continue;

        if (shown.values.len > 0) {
            try found.append(arena, shown);
        }
    }

    std.debug.assert(found.items.len <= raw.len);

    return found.items;
}

/// The part relabelled and its values in words, the ones that say nothing dropped; null for a
/// part people never manage.
fn shown_part(arena: std.mem.Allocator, part: Part) !?Part {
    std.debug.assert(part.part.len > 0);

    if (std.mem.eql(u8, part.part, "field_groups#row")) {
        return null;
    }

    var shown = part;

    if (std.mem.eql(u8, part.part, "fields~shell")) {
        shown.label = "Field settings";
    }

    const column = column_of(part.part) orelse {
        shown.values = try saying(arena, part.values, .as_is);
        return shown;
    };

    if (std.mem.eql(u8, column, "system")) {
        return null;
    }

    const Said = struct {
        name: []const u8,
        label: []const u8,
        way: Way,
    };
    const known = [_]Said{
        .{
            .name = "public",
            .label = "Public",
            .way = .yes_no,
        },
        .{
            .name = "editor",
            .label = "Editor",
            .way = .word,
        },
        .{
            .name = "editor_config",
            .label = "Editor settings",
            .way = .setting_lines,
        },
        .{
            .name = "definition",
            .label = "Settings",
            .way = .setting_lines,
        },
    };
    const way = for (known) |said| {
        if (std.mem.eql(u8, said.name, column)) {
            shown.label = said.label;
            break said.way;
        }
    } else Way.as_is;

    shown.values = try saying(arena, part.values, way);

    return shown;
}

const Way = enum { as_is, yes_no, word, setting_lines };

/// Each value in words, those saying nothing left out.
fn saying(arena: std.mem.Allocator, values: []const Value, way: Way) ![]const Value {
    std.debug.assert(values.len <= std.math.maxInt(u32));

    var found: std.ArrayList(Value) = .empty;

    for (values) |value| {
        var said = value;

        said.text = try text_of(arena, value, way);

        if (said.text.len > 0) {
            try found.append(arena, said);
        }
    }

    std.debug.assert(found.items.len <= values.len);

    return found.items;
}

fn text_of(arena: std.mem.Allocator, value: Value, way: Way) ![]const u8 {
    std.debug.assert(value.json.len > 0);

    return switch (way) {
        .as_is => value.text,
        .yes_no => if (std.mem.eql(u8, value.json, "1") or std.mem.eql(u8, value.json, "true"))
            "Yes"
        else
            "No",
        .word => try capitalized(arena, value.text),
        .setting_lines => try lines_of(arena, value.text),
    };
}

/// A setting kept as JSON text, as its lines; the text as it is when it is not an object.
fn lines_of(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    std.debug.assert(text.len <= std.math.maxInt(u32));

    // JSON at the edge: a setting column's value, stored in its row as JSON text.
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return text;

    if (parsed != .object) {
        return text;
    }

    return settings.readable(arena, parsed);
}

fn capitalized(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    std.debug.assert(text.len <= std.math.maxInt(u32));

    if (text.len == 0) {
        return text;
    }

    const copy = try arena.dupe(u8, text);

    copy[0] = std.ascii.toUpper(copy[0]);

    return copy;
}

/// `content_types.public` is the column `public`; null for any other part.
fn column_of(name: []const u8) ?[]const u8 {
    std.debug.assert(name.len <= 1 << 24);

    for ([_][]const u8{ "content_types.", "taxonomies." }) |table| {
        if (std.mem.startsWith(u8, name, table)) {
            return name[table.len..];
        }
    }

    return null;
}

test "a type's columns read as its settings page shows them" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const raw = [_]Part{
        column_part("content_types.handle", "\"recipe\"", "recipe"),
        column_part("content_types.public", "1", "1"),
        column_part("content_types.system", "0", "0"),
        column_part("content_types.editor", "\"form\"", "form"),
        column_part("content_types.editor_config", "\"{}\"", "{}"),
        column_part(
            "content_types.definition",
            "\"{\\\"title_field\\\":\\\"title\\\"}\"",
            "{\"title_field\":\"title\"}",
        ),
        column_part("field_groups#row", "{}", ""),
    };
    const shown = try parts(arena, &raw);

    try std.testing.expectEqual(@as(usize, 4), shown.len);
    try std.testing.expectEqualStrings("recipe", shown[0].values[0].text);
    try std.testing.expectEqualStrings("Public", shown[1].label);
    try std.testing.expectEqualStrings("Yes", shown[1].values[0].text);
    try std.testing.expectEqualStrings("Form", shown[2].values[0].text);
    try std.testing.expectEqualStrings("Settings", shown[3].label);
    try std.testing.expectEqualStrings("Title field: title", shown[3].values[0].text);

    var clash = column_part("content_types.system", "1", "1");

    clash.state = "conflict";
    try std.testing.expectEqual(@as(usize, 1), (try parts(arena, &.{clash})).len);
}

fn column_part(
    comptime name: []const u8,
    comptime json: []const u8,
    comptime text: []const u8,
) Part {
    std.debug.assert(name.len > 0);
    std.debug.assert(json.len > 0);

    const values = comptime &[_]Value{.{
        .side = "theirs",
        .json = json,
        .text = text,
    }};

    return .{
        .part = name,
        .label = name,
        .mode = "single",
        .state = "theirs",
        .values = values,
    };
}
