//! What a person settling a conflict sees and starts from: each side's values as they read
//! them, and both sides put together where that is clear. A list keeps what each side added
//! and drops what each removed; a text changed in two places apart takes both changes. Where
//! it is not clear (two changes to the same words), there is no suggestion: the person
//! writes it. Nothing here decides; the person always confirms.
const std = @import("std");
const publr = @import("../../publr/root.zig");
const units = @import("units.zig");
const labels = @import("labels.zig");
const merge = @import("three_way.zig");
const interface = @import("../../publr/operations/merge.zig");

const Unit = units.Unit;
const text_bytes_max: u32 = 1 << 20;

/// The parts of a conflicting unit, ready to settle.
pub fn conflicts_of(
    arena: std.mem.Allocator,
    copies: []const *publr.Ctx,
    unit: Unit,
    parts: []const merge.Part,
) ![]const interface.Conflict {
    std.debug.assert(unit.key.len > 0);

    const found = try arena.alloc(interface.Conflict, parts.len);
    const types = try labels.types_of(arena, copies, unit);

    for (parts, found) |part, *conflict| {
        const named = try labels.part_in(arena, types, unit, part.name);
        const both = if (std.mem.eql(u8, named.mode, "list"))
            try list_both(arena, part.base, part.ours, part.theirs)
        else if (std.mem.eql(u8, named.mode, "text"))
            try text_both(arena, part.base, part.ours, part.theirs)
        else
            null;

        conflict.* = .{
            .part = part.name,
            .label = named.label,
            .mode = named.mode,
            .base = try json_of(arena, part.base),
            .ours = try json_of(arena, part.ours),
            .theirs = try json_of(arena, part.theirs),
            .base_shown = try shown_of(arena, copies, named.refers, part.base),
            .ours_shown = try shown_of(arena, copies, named.refers, part.ours),
            .theirs_shown = try shown_of(arena, copies, named.refers, part.theirs),
            .both = if (both) |values| try json_of(arena, values) else "",
        };
    }

    return found;
}

fn json_of(arena: std.mem.Allocator, values: []const std.json.Value) ![]const u8 {
    return std.json.Stringify.valueAlloc(arena, values, .{});
}

/// Each value as a person reads it: a document pointed at by what it is called, text as
/// it is, anything else as written.
fn shown_of(
    arena: std.mem.Allocator,
    copies: []const *publr.Ctx,
    refers: bool,
    values: []const std.json.Value,
) ![]const []const u8 {
    const shown = try arena.alloc([]const u8, values.len);

    for (values, shown) |value, *text| {
        text.* = switch (value) {
            .string => |string| if (refers) try title_of(arena, copies, string) else string,
            .null => "",
            else => try std.json.Stringify.valueAlloc(arena, value, .{}),
        };
    }

    return shown;
}

/// The title of the document an id points at, from the first side that has it.
fn title_of(arena: std.mem.Allocator, copies: []const *publr.Ctx, id: []const u8) ![]const u8 {
    for (copies) |ctx| {
        if (try labels.card(arena, ctx, id)) |card| return card.title;
    }

    return id;
}

/// Ours in its order, with what they added after it, less what they removed.
pub fn list_both(
    arena: std.mem.Allocator,
    base: []const std.json.Value,
    ours: []const std.json.Value,
    theirs: []const std.json.Value,
) !?[]const std.json.Value {
    var both: std.ArrayList(std.json.Value) = .empty;

    for (ours) |value| {
        const removed_there = try contains(arena, base, value) and
            !try contains(arena, theirs, value);

        if (!removed_there) {
            try both.append(arena, value);
        }
    }

    for (theirs) |value| {
        const added_there = !try contains(arena, base, value) and !try contains(arena, ours, value);

        if (added_there) {
            try both.append(arena, value);
        }
    }

    return both.items;
}

/// Whether `values` holds `wanted`. Out of memory is an error, never "not there".
fn contains(
    arena: std.mem.Allocator,
    values: []const std.json.Value,
    wanted: std.json.Value,
) error{OutOfMemory}!bool {
    std.debug.assert(values.len <= 1 << 24);

    const wanted_text = try std.json.Stringify.valueAlloc(arena, wanted, .{});

    for (values) |value| {
        const text = try std.json.Stringify.valueAlloc(arena, value, .{});

        if (std.mem.eql(u8, text, wanted_text)) {
            return true;
        }
    }

    return false;
}

/// Both texts' changes, when each changed the base in one place and the places are apart;
/// null when they touch.
pub fn text_both(
    arena: std.mem.Allocator,
    base: []const std.json.Value,
    ours: []const std.json.Value,
    theirs: []const std.json.Value,
) !?[]const std.json.Value {
    const from = one_text(base) orelse return null;
    const mine = one_text(ours) orelse return null;
    const other = one_text(theirs) orelse return null;

    if (from.len > text_bytes_max or mine.len > text_bytes_max or other.len > text_bytes_max) {
        return null;
    }

    const left = hunk_of(from, mine);
    const right = hunk_of(from, other);

    // Apart: one ends before the other starts; two insertions at one place are not.
    const apart = left.end < right.start or right.end < left.start or
        (left.end == right.start and left.start < left.end) or
        (right.end == left.start and right.start < right.end);

    if (!apart) {
        return null;
    }

    const first = if (left.start <= right.start) left else right;
    const second = if (left.start <= right.start) right else left;
    const text = try std.mem.concat(arena, u8, &.{
        from[0..first.start],
        first.with,
        from[first.end..second.start],
        second.with,
        from[second.end..],
    });

    return try arena.dupe(std.json.Value, &.{.{
        .string = text,
    }});
}

fn one_text(values: []const std.json.Value) ?[]const u8 {
    if (values.len != 1 or values[0] != .string) {
        return null;
    }

    return values[0].string;
}

/// Where `changed` differs from `base`: the base's span `start..end`, replaced by `with`.
const Hunk = struct {
    start: u32,
    end: u32,
    with: []const u8,
};

fn hunk_of(base: []const u8, changed: []const u8) Hunk {
    var prefix: usize = 0;

    while (prefix < base.len and prefix < changed.len and base[prefix] == changed[prefix]) {
        prefix += 1;
    }

    var suffix: usize = 0;

    while (same_from_end(base, changed, prefix, suffix)) {
        suffix += 1;
    }

    std.debug.assert(prefix + suffix <= base.len);

    return .{
        .start = @intCast(prefix),
        .end = @intCast(base.len - suffix),
        .with = changed[prefix .. changed.len - suffix],
    };
}

/// Whether `base` and `changed` still agree `suffix` bytes from their ends, past the
/// `prefix` they share.
fn same_from_end(base: []const u8, changed: []const u8, prefix: u64, suffix: u64) bool {
    std.debug.assert(prefix <= base.len and prefix <= changed.len);

    if (suffix >= base.len - prefix or suffix >= changed.len - prefix) {
        return false;
    }

    return base[@intCast(base.len - 1 - suffix)] == changed[@intCast(changed.len - 1 - suffix)];
}

fn texts(comptime values: []const []const u8) [values.len]std.json.Value {
    var made: [values.len]std.json.Value = undefined;

    std.debug.assert(made.len == values.len);

    for (values, 0..) |value, index| {
        made[index] = .{
            .string = value,
        };
    }

    return made;
}

test "text changed in two places apart takes both; in one place, none" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = texts(&.{"Hello world"});

    const hi = texts(&.{"Hi world"});
    const again = texts(&.{"Hello world, again"});
    const both = (try text_both(arena, &base, &hi, &again)).?;
    try std.testing.expectEqualStrings("Hi world, again", both[0].string);

    const bang = texts(&.{"Hello world!"});
    const oh = texts(&.{"Oh, Hello world"});
    const appended = (try text_both(arena, &base, &bang, &oh)).?;
    try std.testing.expectEqualStrings("Oh, Hello world!", appended[0].string);

    try std.testing.expect(
        try text_both(arena, &base, &texts(&.{"Hello there"}), &texts(&.{"Hello you"})) == null,
    );
}

test "a list keeps what each side added and drops what each removed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const both = (try list_both(
        arena,
        &texts(&.{ "a", "b", "c" }),
        &texts(&.{ "a", "b", "c", "d" }),
        &texts(&.{ "a", "c", "e" }),
    )).?;

    try std.testing.expectEqual(@as(usize, 4), both.len);
    try std.testing.expectEqualStrings("a", both[0].string);
    try std.testing.expectEqualStrings("c", both[1].string);
    try std.testing.expectEqualStrings("d", both[2].string);
    try std.testing.expectEqualStrings("e", both[3].string);
}
