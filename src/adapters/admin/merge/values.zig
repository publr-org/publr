//! Each field of a change as the resolver draws it: the branch's values beside this copy's,
//! each marked against the version before both (`publr.Host.admin_pages.compare` does the
//! drawing). A field both changed carries its choice and, when a value of one's own can be
//! made (a text, a list), what to make it from.
const std = @import("std");
const publr = @import("../../../publr/root.zig");
const shapes = @import("../../../publr/operations/merge.zig");
const remotes = @import("../../../operations/branch.zig");
const settling = @import("../../../server/merge/settling.zig");

const admin = publr.Host.admin_pages;
const compare = admin.compare;
const Page = publr.views.all.MergeResolve;
pub const Row = Page.RowsItem;
const Value = shapes.Value;
const Shown = compare.Shown;

pub fn rows_of(
    arena: std.mem.Allocator,
    known: compare.Kinds,
    parts: []const shapes.Part,
    choices: []const settling.Choice,
) ![]const Row {
    const rows = try arena.alloc(Row, parts.len);
    var numbered: u32 = 0;

    for (parts, rows) |part, *row| {
        const conflict = std.mem.eql(u8, part.state, "conflict");
        const index = if (conflict) try std.fmt.allocPrint(arena, "{d}", .{numbered}) else "";
        const kept = choice_of(choices, part.part);
        const base = try compared(arena, side_of(part.values, "base"));
        const theirs_values = side_of(part.values, "theirs");
        const ours_values = side_of(part.values, "ours");
        const theirs = try compared(arena, theirs_values);
        const ours = try compared(arena, ours_values);
        const input = input_of(part);

        numbered += @intFromBool(conflict);
        row.* = .{
            .index = index,
            .part = part.part,
            .label = part.label,
            .state = part.state,
            .theirs_note = if (std.mem.eql(u8, part.state, "theirs")) "From the session" else "",
            .ours_note = if (std.mem.eql(u8, part.state, "ours")) "Kept here" else "",
            .mode = part.mode,
            .custom = conflict and input.len > 0,
            .input = input,
            .targets = part.targets,
            .take = if (kept) |choice| choice.take else "",
            .theirs = try compare.into(
                ItemOf("theirs"),
                arena,
                try compare.marked(arena, known, part.mode, base, theirs),
            ),
            .ours = try compare.into(
                ItemOf("ours"),
                arena,
                try compare.marked(arena, known, part.mode, base, ours),
            ),
            .theirs_diff = try compare.segments_into(
                ItemOf("theirs_diff"),
                arena,
                try compare.changes(arena, part.mode, base, theirs),
            ),
            .ours_diff = try compare.segments_into(
                ItemOf("ours_diff"),
                arena,
                try compare.changes(arena, part.mode, base, ours),
            ),
            .pool = try compare.into(
                ItemOf("pool"),
                arena,
                try pool_of(arena, known, theirs, ours),
            ),
            .suggestion = try suggestion_of(arena, part.both),
            .own_text = try own_text(
                arena,
                kept,
                std.mem.eql(u8, input, "line") or std.mem.eql(u8, input, "text"),
            ),
            .own_items = try compare.into(
                ItemOf("own_items"),
                arena,
                try own_items(arena, known, kept, theirs, ours),
            ),
        };
    }

    return rows;
}

/// A side's values as the comparison takes them.
fn compared(arena: std.mem.Allocator, values: []const Value) ![]const compare.Value {
    std.debug.assert(values.len <= 1 << 24);

    const found = try arena.alloc(compare.Value, values.len);

    for (values, found) |value, *item| {
        item.* = .{
            .json = value.json,
            .text = value.text,
            .card_title = value.card_title,
            .card_type = value.card_type,
            .card_status = value.card_status,
            .card_href = value.card_href,
            .card_thumb = value.card_thumb,
        };
    }

    return found;
}

/// What a value of one's own is written in, as the field is edited: `line` (one line of
/// text), `text` (more lines), `list` (values put in order), `refs` (documents pointed at,
/// picked and put in order), `one` (one document pointed at, picked); empty when the field
/// takes one side or the other only, as a file (`lines`) always does: its value is a hash.
fn input_of(part: shapes.Part) []const u8 {
    std.debug.assert(part.part.len > 0);
    const refers = std.mem.eql(u8, part.kind, "reference") or std.mem.eql(u8, part.kind, "image");

    if (refers and part.many) {
        return "refs";
    }

    if (std.mem.eql(u8, part.mode, "list")) {
        return "list";
    }

    if (std.mem.eql(u8, part.mode, "text")) {
        return if (std.mem.eql(u8, part.kind, "string")) "line" else "text";
    }

    if (refers and !part.many) {
        return "one";
    }

    return "";
}

fn ItemOf(comptime field: []const u8) type {
    return std.meta.Elem(@FieldType(Row, field));
}

fn choice_of(choices: []const settling.Choice, part: []const u8) ?settling.Choice {
    std.debug.assert(choices.len <= 1 << 24);

    for (choices) |choice| {
        if (std.mem.eql(u8, choice.part, part)) {
            return choice;
        }
    }

    return null;
}

fn side_of(all: []const Value, side: []const u8) []const Value {
    std.debug.assert(all.len <= 1 << 24);

    var start: usize = 0;

    while (start < all.len and !std.mem.eql(u8, all[start].side, side)) start += 1;

    var end = start;

    while (end < all.len and std.mem.eql(u8, all[end].side, side)) end += 1;

    return all[start..end];
}

/// Every item either side has, once: what a value of one's own is made from.
fn pool_of(
    arena: std.mem.Allocator,
    kinds: compare.Kinds,
    theirs: []const compare.Value,
    ours: []const compare.Value,
) ![]const Shown {
    std.debug.assert(theirs.len <= 1 << 24);

    var found: std.ArrayList(Shown) = .empty;
    var seen: std.ArrayList(compare.Value) = .empty;

    for ([_][]const compare.Value{ theirs, ours }) |side| {
        for (side) |value| {
            if (compare.has(seen.items, value.json)) {
                continue;
            }

            try seen.append(arena, value);
            try found.append(arena, try compare.one(arena, kinds, value, "same"));
        }
    }

    return found.items;
}

fn suggestion_of(arena: std.mem.Allocator, both: []const u8) ![]const u8 {
    std.debug.assert(both.len <= 1 << 24);

    if (both.len == 0) {
        return "";
    }

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, both, .{}) catch return "";

    if (parsed != .array or parsed.array.items.len != 1 or parsed.array.items[0] != .string) {
        return "";
    }

    return parsed.array.items[0].string;
}

/// The text a person's own value starts from: what they kept, else empty.
fn own_text(arena: std.mem.Allocator, kept: ?settling.Choice, text: bool) ![]const u8 {
    if (!text) {
        return "";
    }

    const choice = kept orelse return "";

    std.debug.assert(choice.part.len > 0);

    if (!std.mem.eql(u8, choice.take, "values")) {
        return "";
    }

    return suggestion_of(arena, choice.values);
}

/// The items a person's own list starts from: what they kept, else none.
fn own_items(
    arena: std.mem.Allocator,
    kinds: compare.Kinds,
    kept: ?settling.Choice,
    theirs: []const compare.Value,
    ours: []const compare.Value,
) ![]const Shown {
    const choice = kept orelse return &.{};

    if (!std.mem.eql(u8, choice.take, "values")) {
        return &.{};
    }

    const parsed = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        choice.values,
        .{},
    ) catch return &.{};

    if (parsed != .array) {
        return &.{};
    }

    var found: std.ArrayList(Shown) = .empty;

    for (parsed.array.items) |item| {
        const json = try std.json.Stringify.valueAlloc(arena, item, .{});
        const known = find(theirs, json) orelse find(ours, json);
        const value: compare.Value = known orelse .{
            .json = json,
            .text = json,
        };

        try found.append(arena, try compare.one(arena, kinds, value, "same"));
    }

    return found.items;
}

fn find(list: []const compare.Value, json: []const u8) ?compare.Value {
    std.debug.assert(list.len <= 1 << 24);

    for (list) |value| {
        if (std.mem.eql(u8, value.json, json)) {
            return value;
        }
    }

    return null;
}
