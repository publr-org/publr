//! The category tree: as many levels as lapkop's, each `scale` times as wide, the same share
//! of nodes holding children, and products spread over the leaves as unevenly as there.
const std = @import("std");
const shape = @import("shape.zig");
const words = @import("words.zig");

const Allocator = std.mem.Allocator;

pub const Category = struct {
    key: u32,
    parent: ?u32,
    depth: u32,
    name: []const u8,
    slug: []const u8,
    position: u32,
    children: u32 = 0,
    /// Products listed here, drawn for a leaf; zero for any node holding children.
    weight: u32 = 0,
};

/// Slugs handed out once each: a name seen again gets `-2`, `-3`, ...
pub const Slugs = struct {
    seen: std.StringHashMapUnmanaged(void) = .empty,

    pub fn take(slugs: *Slugs, arena: Allocator, name: []const u8) ![]const u8 {
        std.debug.assert(name.len > 0);

        var out: std.Io.Writer.Allocating = .init(arena);

        try words.slug(&out.writer, name);

        const base = out.written();
        var candidate = base;
        var copy: u32 = 1;

        while (slugs.seen.contains(candidate)) {
            copy += 1;
            candidate = try std.fmt.allocPrint(arena, "{s}-{d}", .{ base, copy });
        }

        try slugs.seen.put(arena, candidate, {});

        std.debug.assert(candidate.len > 0);

        return candidate;
    }
};

pub fn grow(arena: Allocator, random: std.Random, scale: f64, slugs: *Slugs) ![]Category {
    std.debug.assert(scale > 0);
    std.debug.assert(shape.levels[shape.levels.len - 1].parents == 0);

    var categories: std.ArrayList(Category) = .empty;
    var level_start: u32 = 0;
    var level_end: u32 = 0;

    for (shape.levels, 1..) |level, depth| {
        const nodes = scaled(level.nodes, scale);
        const parents_start = level_start;
        const parents_end = level_end;

        level_start = @intCast(categories.items.len);

        for (0..nodes) |index| {
            const parent = parent_of(
                random,
                categories.items,
                parents_start,
                parents_end,
                @intCast(index),
            );

            try categories.append(arena, try made(arena, random, .{
                .key = @intCast(categories.items.len),
                .parent = parent,
                .depth = @intCast(depth),
            }, slugs));

            if (parent) |above| {
                categories.items[above].children += 1;
            }
        }

        level_end = @intCast(categories.items.len);
        level_end = level_start + @min(level_end - level_start, scaled(level.parents, scale));
    }

    weigh(random, categories.items);

    return categories.items;
}

fn scaled(count: u32, scale: f64) u32 {
    std.debug.assert(scale > 0);

    const result: u32 = @intFromFloat(@round(@as(f64, @floatFromInt(count)) * scale));

    std.debug.assert(result <= count * 1000);

    return if (count > 0) @max(result, 1) else 0;
}

/// The first nodes of the level give each parent a child; the rest go to parents at random.
fn parent_of(
    random: std.Random,
    categories: []const Category,
    start: u32,
    end: u32,
    index: u32,
) ?u32 {
    std.debug.assert(start <= end);
    std.debug.assert(end <= categories.len);

    if (start == end) {
        return null;
    }

    const parents = end - start;

    if (index < parents) {
        return start + index;
    }

    return start + random.uintLessThan(u32, parents);
}

const Placed = struct {
    key: u32,
    parent: ?u32,
    depth: u32,
};

fn made(arena: Allocator, random: std.Random, placed: Placed, slugs: *Slugs) !Category {
    std.debug.assert(placed.depth >= 1);
    std.debug.assert(placed.parent == null or placed.parent.? < placed.key);

    var name: std.Io.Writer.Allocating = .init(arena);

    try words.category(random, &name.writer, placed.depth);

    return .{
        .key = placed.key,
        .parent = placed.parent,
        .depth = placed.depth,
        .name = name.written(),
        .slug = try slugs.take(arena, name.written()),
        .position = placed.key,
    };
}

fn weigh(random: std.Random, categories: []Category) void {
    std.debug.assert(categories.len > 0);

    var leaves: u32 = 0;

    for (categories) |*category| {
        if (category.children == 0) {
            category.weight = @intFromFloat(@round(shape.draw(random, &shape.leaf_products)));
            leaves += 1;
        }
    }

    std.debug.assert(leaves > 0);
}

/// A leaf drawn by its weight, as a product is filed.
pub fn leaf(random: std.Random, categories: []const Category, total: u64) u32 {
    std.debug.assert(total > 0);
    std.debug.assert(categories.len > 0);

    var left = random.uintLessThan(u64, total);

    for (categories) |category| {
        if (left < category.weight) {
            return category.key;
        }

        left -= category.weight;
    }

    unreachable;
}

pub fn total_weight(categories: []const Category) u64 {
    std.debug.assert(categories.len > 0);

    var total: u64 = 0;

    for (categories) |category| {
        total += category.weight;
    }

    std.debug.assert(total > 0);

    return total;
}

test "the tree has lapkop's levels at scale 1" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var prng = std.Random.DefaultPrng.init(1);
    var slugs: Slugs = .{};

    const categories = try grow(arena_state.allocator(), prng.random(), 1.0, &slugs);

    try std.testing.expectEqual(@as(usize, 307), categories.len);
    try std.testing.expect(categories[0].parent == null);
    try std.testing.expect(categories[306].depth == 4);
}
