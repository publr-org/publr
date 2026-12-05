//! The list beside a merge: what it carries, grouped as the review groups it (the
//! structure's first, then each type's records), each item leading to where it is dealt
//! with. While resolving, only what both sides changed, checked once resolved; on the
//! summary, everything, a conflict leading back to the resolver and the rest to its row.
const std = @import("std");
const shapes = @import("../../../publr/operations/merge.zig");

const Change = shapes.Change;

pub const Item = struct {
    label: []const u8,
    href: []const u8,
    current: bool,
    marker: []const u8,
};
pub const Group = struct {
    label: []const u8,
    items: []const Item,
};

pub const Scope = enum { conflicts, everything };

pub fn groups_of(
    arena: std.mem.Allocator,
    branch: []const u8,
    changes: []const Change,
    settled: []const []const u8,
    current: []const u8,
    scope: Scope,
) ![]const Group {
    var names: std.ArrayList([]const u8) = .empty;

    for ([_][]const u8{ "structure", "content" }) |kind| {
        for (changes) |change| {
            if (!shown(change, scope) or !std.mem.eql(u8, change.kind, kind)) {
                continue;
            }

            if (listed(names.items, change.group)) {
                continue;
            }

            try names.append(arena, change.group);
        }
    }

    const groups = try arena.alloc(Group, names.items.len);

    for (names.items, groups) |name, *group| {
        var items: std.ArrayList(Item) = .empty;

        for (changes) |change| {
            if (!shown(change, scope) or !std.mem.eql(u8, change.group, name)) {
                continue;
            }

            try items.append(arena, try item_of(arena, branch, change, settled, current, scope));
        }

        group.* = .{
            .label = try group_label(arena, name),
            .items = items.items,
        };
    }

    return groups;
}

/// One page of the list, as the page beside it draws it: its groups, where it starts and
/// ends among every item (from 0), how many there are in all, and the next page's `after`
/// (its last unit), empty when it is the last.
pub const Page = struct {
    groups: []const Group,
    start: u32,
    end: u32,
    count: u32,
    next: []const u8,
};

/// A page of the list, at most `max` items: past the unit `after`, from the first when it is
/// empty or no longer listed; with no `after`, the page that holds `current`, so the change
/// open is always among the items drawn.
pub fn page_of(
    arena: std.mem.Allocator,
    branch: []const u8,
    changes: []const Change,
    settled: []const []const u8,
    current: []const u8,
    scope: Scope,
    after: ?[]const u8,
    max: u32,
) !Page {
    std.debug.assert(max > 0);

    const ordered = try ordered_of(arena, changes, scope);
    const start = if (after) |unit| start_after(ordered, unit) else start: {
        for (ordered, 0..) |change, index| {
            if (std.mem.eql(u8, change.unit, current)) {
                break :start index / max * max;
            }
        }

        break :start 0;
    };
    const end = @min(ordered.len, start + max);

    std.debug.assert(start <= end);

    return .{
        .groups = try groups_of(arena, branch, ordered[start..end], settled, current, scope),
        .start = @intCast(start),
        .end = @intCast(end),
        .count = @intCast(ordered.len),
        .next = if (end < ordered.len) ordered[end - 1].unit else "",
    };
}

/// Every change the list shows, in the order it draws them: group by group, the groups as
/// `groups_of` orders them.
fn ordered_of(arena: std.mem.Allocator, changes: []const Change, scope: Scope) ![]const Change {
    std.debug.assert(changes.len <= 1 << 24);

    var names: std.ArrayList([]const u8) = .empty;
    var ordered: std.ArrayList(Change) = .empty;

    for ([_][]const u8{ "structure", "content" }) |kind| {
        for (changes) |change| {
            if (!shown(change, scope) or !std.mem.eql(u8, change.kind, kind)) {
                continue;
            }

            if (listed(names.items, change.group)) {
                continue;
            }

            try names.append(arena, change.group);
        }
    }

    for (names.items) |name| for (changes) |change| {
        if (!shown(change, scope) or !std.mem.eql(u8, change.group, name)) {
            continue;
        }

        try ordered.append(arena, change);
    };

    return ordered.items;
}

/// Where the page past the unit `after` starts: the item after it, or the first when it is
/// empty or no longer listed.
fn start_after(ordered: []const Change, after: []const u8) u32 {
    std.debug.assert(ordered.len <= 1 << 24);

    if (after.len == 0) {
        return 0;
    }

    for (ordered, 0..) |change, index| {
        if (std.mem.eql(u8, change.unit, after)) {
            return @intCast(index + 1);
        }
    }

    return 0;
}

fn shown(change: Change, scope: Scope) bool {
    if (change.unchanged) {
        return false;
    }

    return scope == .everything or change.conflicts.len > 0;
}

fn item_of(
    arena: std.mem.Allocator,
    branch: []const u8,
    change: Change,
    settled: []const []const u8,
    current: []const u8,
    scope: Scope,
) !Item {
    std.debug.assert(change.unit.len > 0);

    const conflict = change.conflicts.len > 0;
    const dot = std.mem.indexOf(u8, change.label, " · ");
    const label = if (dot) |at| change.label[at + " · ".len ..] else change.label;
    const href = if (conflict and scope == .conflicts)
        try std.fmt.allocPrint(arena, "/admin/merge/{s}/resolve?unit={s}", .{ branch, change.unit })
    else
        try std.fmt.allocPrint(arena, "/admin/merge/{s}/change?unit={s}", .{ branch, change.unit });

    return .{
        .label = label,
        .href = href,
        .current = std.mem.eql(u8, change.unit, current),
        .marker = if (!conflict) "" else if (listed(settled, change.unit)) "done" else "todo",
    };
}

/// `post` as `Post`; the structure's groups are named already.
fn group_label(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    std.debug.assert(name.len <= 1 << 24);

    if (name.len == 0) {
        return name;
    }

    const label = try arena.dupe(u8, name);

    for (label) |*char| {
        if (char.* == '_') {
            char.* = ' ';
        }
    }

    label[0] = std.ascii.toUpper(label[0]);

    return label;
}

/// A unit as an element id: letters and digits, the rest dashes.
pub fn key_of(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    std.debug.assert(text.len <= 1 << 24);

    const key = try arena.dupe(u8, text);

    for (key) |*char| {
        if (!std.ascii.isAlphanumeric(char.*)) {
            char.* = '-';
        }
    }

    return key;
}

fn listed(list: []const []const u8, text: []const u8) bool {
    std.debug.assert(list.len <= 1 << 24);

    for (list) |entry| {
        if (std.mem.eql(u8, entry, text)) {
            return true;
        }
    }

    return false;
}

/// The groups as a page's own list type (each page declares its own), copied by field.
pub fn into(comptime Groups: type, arena: std.mem.Allocator, groups: []const Group) !Groups {
    std.debug.assert(groups.len <= 1 << 24);

    const GroupItem = std.meta.Elem(Groups);
    const ItemItem = std.meta.Elem(@FieldType(GroupItem, "items"));
    const made = try arena.alloc(GroupItem, groups.len);

    for (groups, made) |group, *copy| {
        const items = try arena.alloc(ItemItem, group.items.len);

        for (group.items, items) |item, *item_copy| {
            item_copy.* = .{
                .label = item.label,
                .href = item.href,
                .current = item.current,
                .marker = item.marker,
            };
        }

        copy.* = .{
            .label = group.label,
            .items = items,
        };
    }

    return made;
}

test "the list pages by unit and opens at the page of the change open" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var changes: [7]Change = undefined;

    for (&changes, 0..) |*change, index| {
        change.* = .{
            .unit = try std.fmt.allocPrint(arena, "record:{d}", .{index}),
            .label = "post · Hello",
            .kind = if (index == 6) "structure" else "content",
            .group = if (index == 6) "Types" else if (index % 2 == 0) "post" else "page",
            .change = "added",
            .conflicts = if (index == 3) &.{"title"} else &.{},
        };
    }

    // In the order drawn: Types first, then post, then page.
    const first = try page_of(arena, "b", &changes, &.{}, "", .everything, "", 3);

    try std.testing.expectEqual(@as(usize, 0), first.start);
    try std.testing.expectEqual(@as(usize, 3), first.end);
    try std.testing.expectEqual(@as(usize, 7), first.count);
    try std.testing.expectEqualStrings("record:2", first.next);
    try std.testing.expectEqualStrings("Types", first.groups[0].label);

    var after: []const u8 = first.next;
    var seen: usize = first.end;

    while (after.len > 0) {
        const page = try page_of(arena, "b", &changes, &.{}, "", .everything, after, 3);

        try std.testing.expectEqual(seen, page.start);
        seen = page.end;
        after = page.next;
    }

    try std.testing.expectEqual(@as(usize, 7), seen);

    // No `after`: the page holding the change open, marked.
    const holding = try page_of(arena, "b", &changes, &.{}, "record:5", .everything, null, 3);

    try std.testing.expectEqual(@as(usize, 6), holding.start);
    try std.testing.expectEqual(@as(usize, 7), holding.end);
    try std.testing.expect(holding.groups[0].items[0].current);

    // A unit no longer listed: the first page.
    const gone = try page_of(arena, "b", &changes, &.{}, "", .everything, "record:99", 3);

    try std.testing.expectEqual(@as(usize, 0), gone.start);

    // Resolving lists only what both sides changed.
    const conflicts = try page_of(arena, "b", &changes, &.{}, "record:3", .conflicts, null, 3);

    try std.testing.expectEqual(@as(usize, 1), conflicts.count);
    try std.testing.expectEqualStrings("", conflicts.next);
}
