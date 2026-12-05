//! The rows of Settings › Branches: every copy of the site as a tree with its kind, base and
//! why it stays when it cannot be deleted.
const std = @import("std");
const admin = @import("../../admin.zig");

const Entry = @import("../../../publr/operations/branch.zig").Entry;
const Page = admin.views.SettingsBranches;
const depth_max: u32 = 16;

/// Production first, then the live copy when it is another, then the other environments (and
/// branches whose base is gone) by name; each followed by the branches made from it, one level
/// deeper each.
pub fn rows_of(arena: std.mem.Allocator, entries: []const Entry) ![]const Page.CopiesItem {
    std.debug.assert(entries.len > 0);

    var ordered: std.ArrayList(Placed) = .empty;

    for ([_]Rank{ .root, .live, .other }) |rank| {
        for (entries) |entry| {
            if (is_root(entries, entry) and rank_of(entry) == rank) {
                try add_tree(arena, &ordered, entries, entry);
            }
        }
    }

    var shown: std.ArrayList(Page.CopiesItem) = .empty;

    for (ordered.items) |placed| {
        try shown.append(arena, try row_of(arena, entries, placed));
    }

    return shown.items;
}

const Rank = enum { root, live, other };
/// A tree line in one indent column (the design system's TreeGuides).
const Guide = enum { none, pass, tee, elbow, stem };
const guide_columns: u32 = depth_shown_max + 1;
const Placed = struct {
    entry: Entry,
    depth: u32,
    guides: [guide_columns]Guide = @splat(.none),
};
const depth_shown_max: u32 = 3;

fn rank_of(entry: Entry) Rank {
    std.debug.assert(entry.name.len > 0);

    if (entry.root) {
        return .root;
    }

    return if (entry.live) .live else .other;
}

/// An entry, then the branches made from it and theirs, depth first, each with its depth
/// and its tree lines; bounded, as a broken `from` could loop.
fn add_tree(
    arena: std.mem.Allocator,
    ordered: *std.ArrayList(Placed),
    entries: []const Entry,
    root: Entry,
) !void {
    std.debug.assert(entries.len > 0);

    var stack: std.ArrayList(Placed) = .empty;

    try stack.append(arena, .{
        .entry = root,
        .depth = 0,
    });

    while (stack.pop()) |placed| {
        if (ordered.items.len >= entries.len) {
            break;
        }

        try ordered.append(arena, placed);

        var children: std.ArrayList(Entry) = .empty;

        for (entries) |child| {
            if (child.kind == .branch and std.mem.eql(u8, child.from, placed.entry.name)) {
                try children.append(arena, child);
            }
        }

        // Its own lane, below its icon, where its children's line starts.
        if (children.items.len > 0 and placed.depth < guide_columns) {
            ordered.items[ordered.items.len - 1].guides[placed.depth] = .stem;
        }

        var index = children.items.len;

        while (index > 0) {
            index -= 1;

            const last = index == children.items.len - 1;

            try stack.append(arena, .{
                .entry = children.items[index],
                .depth = placed.depth + 1,
                .guides = guides_of(placed, last),
            });
        }
    }
}

/// A child's tree lines: its parent's, continued (a tee or a line through goes on, an elbow
/// or nothing stops), then its own: an elbow for the last child, else a tee.
fn guides_of(parent: Placed, last: bool) [guide_columns]Guide {
    std.debug.assert(parent.entry.name.len > 0);

    var guides: [guide_columns]Guide = @splat(.none);

    for (parent.guides, 0..) |guide, column| {
        guides[column] = if (guide == .tee or guide == .pass) .pass else .none;
    }

    const own = parent.depth;

    if (own < guide_columns) {
        guides[own] = if (last) .elbow else .tee;
    }

    return guides;
}

/// An environment, or a branch whose base is gone or was never recorded: drawn at the top,
/// never lost.
fn is_root(entries: []const Entry, entry: Entry) bool {
    std.debug.assert(entry.name.len > 0);

    return entry.kind == .environment or find(entries, entry.from) == null;
}

fn row_of(arena: std.mem.Allocator, entries: []const Entry, placed: Placed) !Page.CopiesItem {
    const entry = placed.entry;
    const depths = [_][]const u8{ "0", "1", "2", "3" };

    std.debug.assert(entry.name.len > 0);

    const kind: []const u8 = if (entry.live)
        "live"
    else if (entry.kind == .branch)
        "branch"
    else
        @tagName(entry.role);
    const kind_label: []const u8 = if (entry.live)
        "Live"
    else if (entry.kind == .branch)
        "Branch"
    else if (entry.role == .development)
        "Development"
    else
        "Staging";
    const base = if (find(entries, entry.from)) |parent|
        try path_of(arena, entries, parent)
    else
        "";

    const children = try children_of(arena, entries, entry);
    const standing = try standing_reason(arena, entry);
    const blocked_by_children = standing == null and children.len > 0;
    const kept = standing orelse if (blocked_by_children)
        try std.fmt.allocPrint(arena, "This {s} has children and cannot be removed. Remove " ++
            "them first:", .{noun_of(entry)})
    else
        "";

    return .{
        .name = entry.name,
        .title = entry.title,
        .kind = kind,
        .kind_label = kind_label,
        .base = base,
        .created = if (entry.created_at_ms > 0) admin.time_text(arena, entry.created_at_ms) else "",
        .aliases = try std.mem.join(arena, ", ", entry.aliases),
        .depth = depths[@min(placed.depth, depth_shown_max)],
        .guide_1 = @tagName(placed.guides[0]),
        .guide_2 = @tagName(placed.guides[1]),
        .guide_3 = @tagName(placed.guides[2]),
        .guide_4 = @tagName(placed.guides[3]),
        .icon = if (entry.root)
            "environment-root"
        else if (entry.kind == .branch) "branch" else "environment",
        .running = entry.running,
        .root = entry.root,
        .current = entry.current,
        .kept = kept,
        .children = if (blocked_by_children) children else &.{},
        .actions = &.{},
    };
}

fn noun_of(entry: Entry) []const u8 {
    std.debug.assert(entry.name.len > 0);

    return if (entry.kind == .branch) "branch" else "environment";
}

/// Why a copy cannot be deleted whatever was made from it, said of it by its kind; null
/// when nothing but its children could keep it.
fn standing_reason(arena: std.mem.Allocator, entry: Entry) !?[]const u8 {
    std.debug.assert(entry.name.len > 0);

    const noun = noun_of(entry);

    if (entry.current) {
        return try std.fmt.allocPrint(arena, "This is the {s} you are in and cannot be " ++
            "removed from here. Switch to another first.", .{noun});
    }

    if (entry.live and !entry.root) {
        return "This is the live site and cannot be removed. Make another copy live first.";
    }

    if (entry.root) {
        return "This is the site itself: its own folder, the one every copy began from. It " ++
            "cannot be removed.";
    }

    if (entry.aliases.len > 0) {
        return try std.fmt.allocPrint(arena, "This {s} is also named {s} and cannot be " ++
            "removed while it is. Take the name off it first.", .{
            noun,
            try std.mem.join(arena, ", ", entry.aliases),
        });
    }

    return null;
}

/// The copies made from this one, each with its kind: what keeps it from being deleted.
fn children_of(
    arena: std.mem.Allocator,
    entries: []const Entry,
    entry: Entry,
) ![]const Page.ChildrenItem {
    std.debug.assert(entry.name.len > 0);

    var children: std.ArrayList(Page.ChildrenItem) = .empty;

    for (entries) |other| {
        if (std.mem.eql(u8, other.from, entry.name)) {
            try children.append(arena, .{
                .title = other.title,
                .kind = if (other.kind == .branch) "branch" else "environment",
            });
        }
    }

    return children.items;
}

/// Environments only, or every copy for a branch's base; each labelled with its path.
pub fn bases_of(
    comptime Item: type,
    arena: std.mem.Allocator,
    entries: []const Entry,
    branches: bool,
) ![]Item {
    std.debug.assert(entries.len > 0);

    var bases: std.ArrayList(Item) = .empty;

    for (entries) |entry| {
        if (branches or entry.kind == .environment) {
            var item: Item = undefined;

            item.name = entry.name;
            item.label = try path_of(arena, entries, entry);

            // A base a copy is made from says whether it fits (`admin.zig`); a target does not.
            if (@hasField(Item, "needed")) {
                item.needed = "";
                item.free = "";
            }

            try bases.append(arena, item);
        }
    }

    return bases.items;
}

/// `Production › Holiday 2026 › Add courses`: the titles from the first copy down to this.
pub fn path_of(arena: std.mem.Allocator, entries: []const Entry, entry: Entry) ![]const u8 {
    std.debug.assert(entry.title.len > 0);

    var titles: [depth_max][]const u8 = undefined;
    var count: u32 = 0;
    var at: ?Entry = entry;

    while (at) |current| : (at = find(entries, current.from)) {
        if (count == depth_max) {
            break;
        }

        titles[count] = current.title;
        count += 1;
    }

    std.mem.reverse([]const u8, titles[0..count]);

    return std.mem.join(arena, " › ", titles[0..count]);
}

pub fn find(entries: []const Entry, name: []const u8) ?Entry {
    std.debug.assert(entries.len <= 1 << 16);

    if (name.len == 0) {
        return null;
    }

    for (entries) |entry| {
        if (std.mem.eql(u8, entry.name, name)) {
            return entry;
        }
    }

    return null;
}
