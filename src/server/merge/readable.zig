//! A stored setting as people read it: an object one `Key: value` line per setting that says
//! something, a list as its words joined, nothing for what is empty or off.
const std = @import("std");

/// An object (a field's definition) as people read it: one `key: value` line per setting
/// that says something (not empty, not off).
pub fn readable(arena: std.mem.Allocator, value: std.json.Value) ![]const u8 {
    std.debug.assert(value == .object);

    var lines: std.ArrayList(u8) = .empty;

    try lines_of(arena, &lines, value.object);

    return lines.items;
}

/// One line per setting that says something, in words: `Label: Chapters`, `Required`; the
/// settings a setting holds (a field's options) as lines of their own.
fn lines_of(
    arena: std.mem.Allocator,
    lines: *std.ArrayList(u8),
    settings: std.json.ObjectMap,
) !void {
    var iterator = settings.iterator();

    while (iterator.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;

        if (value == .object) {
            try lines_of(arena, lines, value.object);
            continue;
        }

        const said = try setting_text(arena, value) orelse continue;

        if (lines.items.len > 0) {
            try lines.append(arena, '\n');
        }

        if (value == .bool) {
            try lines.appendSlice(arena, try key_text(arena, key));
        } else if (std.mem.eql(u8, key, "kind")) {
            // A kind reads as a word: `reference` is `Reference`.
            try lines.print(arena, "Kind: {s}", .{try key_text(arena, said)});
        } else {
            try lines.print(arena, "{s}: {s}", .{ try key_text(arena, key), said });
        }
    }
}

/// A setting's name as people say it: `many` is `Several values`, `to` is `Points at`.
fn key_text(arena: std.mem.Allocator, key: []const u8) ![]const u8 {
    std.debug.assert(key.len <= 1 << 24);

    if (std.mem.eql(u8, key, "many")) {
        return "Several values";
    }

    if (std.mem.eql(u8, key, "to")) {
        return "Points at";
    }

    const text = try arena.dupe(u8, key);

    for (text) |*char| {
        if (char.* == '_') {
            char.* = ' ';
        }
    }

    if (text.len > 0) {
        text[0] = std.ascii.toUpper(text[0]);
    }

    return text;
}

/// A setting's value as text; null when it says nothing (empty, off).
pub fn setting_text(arena: std.mem.Allocator, value: std.json.Value) !?[]const u8 {
    std.debug.assert(value != .number_string or value.number_string.len > 0);

    return switch (value) {
        .null => null,
        .bool => |on| if (on) "yes" else null,
        .string => |text| if (text.len == 0) null else text,
        .array => |list| if (list.items.len == 0) null else try list_text(arena, list.items),
        .object => |map| if (map.count() == 0) null else try notation(arena, value),
        else => try scalar_text(arena, value),
    };
}

/// A value as a person reads it written: a number or a word as it is, anything holding more
/// in its notation.
pub fn scalar_text(arena: std.mem.Allocator, value: std.json.Value) ![]const u8 {
    std.debug.assert(value != .number_string or value.number_string.len > 0);

    return switch (value) {
        .null => "null",
        .bool => |on| if (on) "true" else "false",
        .integer => |number| try std.fmt.allocPrint(arena, "{d}", .{number}),
        .float => |number| try std.fmt.allocPrint(arena, "{d}", .{number}),
        .string, .number_string => |text| text,
        .array, .object => try notation(arena, value),
    };
}

/// A setting that holds settings, as the person reading the merge sees it: written out.
fn notation(arena: std.mem.Allocator, value: std.json.Value) ![]const u8 {
    std.debug.assert(value == .object or value == .array);

    // JSON at the edge: a nested setting shown to the person as its notation, never read back.
    return std.json.Stringify.valueAlloc(arena, value, .{});
}

/// A list of words joined: `post, page`.
fn list_text(arena: std.mem.Allocator, items: []const std.json.Value) ![]const u8 {
    std.debug.assert(items.len <= 1 << 24);

    var text: std.ArrayList(u8) = .empty;

    for (items) |item| {
        if (text.items.len > 0) {
            try text.appendSlice(arena, ", ");
        }

        try text.appendSlice(arena, try scalar_text(arena, item));
    }

    return text.items;
}
