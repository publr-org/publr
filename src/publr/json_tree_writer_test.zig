//! The tree writer against std.json: every value built as a tree reads the same as its
//! JSON written and parsed back.
const std = @import("std");
const tree_writer = @import("json_tree_writer.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const of = tree_writer.of;

/// The tree std.json's writer and reader make of `value` in text, for the tests to compare.
fn through_text(arena: Allocator, value: anytype) !Value {
    const written = try std.json.Stringify.valueAlloc(arena, value, .{});

    std.debug.assert(written.len > 0);

    return std.json.parseFromSliceLeaky(Value, arena, written, .{});
}

fn expect_same(arena: Allocator, value: anytype) !void {
    const built = try of(arena, value);
    const parsed = try through_text(arena, value);
    const built_text = try std.json.Stringify.valueAlloc(arena, built, .{});
    const parsed_text = try std.json.Stringify.valueAlloc(arena, parsed, .{});

    std.debug.assert(built_text.len > 0);

    try std.testing.expectEqualStrings(parsed_text, built_text);
    try std.testing.expectEqual(std.meta.activeTag(parsed), std.meta.activeTag(built));
}

/// Writes itself as an object of currency to minor units, as `publr.Money` does.
const MoneyLike = struct {
    amounts: []const struct {
        currency: []const u8,
        minor: i64,
    },

    pub fn jsonStringify(money: MoneyLike, writer: anytype) !void {
        std.debug.assert(money.amounts.len <= 64);

        try writer.beginObject();

        for (money.amounts) |amount| {
            try writer.objectField(amount.currency);
            try writer.write(amount.minor);
        }

        try writer.endObject();
    }
};

/// Writes its digits from a buffer of its own, as `Decimal` does.
const DecimalLike = struct {
    cents: i64,

    pub fn jsonStringify(decimal: DecimalLike, writer: anytype) !void {
        std.debug.assert(decimal.cents > std.math.minInt(i64));

        var buffer: [32]u8 = undefined;
        const digits = std.fmt.bufPrint(&buffer, "{d}.{d:0>2}", .{
            @divTrunc(decimal.cents, 100),
            @rem(decimal.cents, 100),
        }) catch unreachable;

        try writer.write(digits);
    }
};

/// Writes itself as its id, as a reference does.
const RefLike = struct {
    id: []const u8,

    pub fn jsonStringify(ref: RefLike, writer: anytype) !void {
        std.debug.assert(ref.id.len > 0);

        return writer.write(ref.id);
    }
};

test "a tree built as std.json would write and read it back" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Kind = enum {
        book,
        film,
    };
    const Pick = union(enum) {
        none,
        one: u32,
        named: []const u8,
    };
    const Item = struct {
        title: []const u8,
        kind: Kind = .book,
        price: MoneyLike,
        weight: DecimalLike,
        author: ?RefLike = null,
        tags: []const []const u8 = &.{},
        pick: Pick = .none,
        rating: f64 = 4.5,
        whole: f32 = 3,
        count: u64 = std.math.maxInt(u64),
        small: i8 = -3,
        flag: bool = true,
        bytes: []const u8 = "\xff\x01",
        pair: struct {
            u8,
            []const u8,
        } = .{ 1, "a" },
        fixed: [2]u16 = .{ 7, 8 },
        nothing: void = {},
    };
    const items = [_]Item{
        .{
            .title = "Dune",
            .price = .{
                .amounts = &.{
                    .{
                        .currency = "EUR",
                        .minor = 1299,
                    },
                    .{
                        .currency = "PLN",
                        .minor = 5499,
                    },
                },
            },
            .weight = .{
                .cents = 1250,
            },
            .author = .{
                .id = "a1",
            },
            .tags = &.{ "sf", "classic" },
            .pick = .{
                .one = 3,
            },
        },
        .{
            .title = "Ran",
            .kind = .film,
            .price = .{
                .amounts = &.{},
            },
            .weight = .{
                .cents = 5,
            },
            .pick = .{
                .named = "x",
            },
        },
    };

    try expect_same(arena, items);
    try expect_same(arena, items[1]);
    try expect_same(arena, @as(?u32, null));
    try expect_same(arena, "plain");
    try expect_same(arena, Kind.film);
    try expect_same(arena, @as(i128, -1) << 100);
}

test "a tree already made is copied as its JSON reads back" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var map: std.json.ObjectMap = .empty;

    try map.put(arena, "n", .{
        .number_string = "12",
    });
    try map.put(arena, "f", .{
        .number_string = "1.5",
    });
    try map.put(arena, "big", .{
        .number_string = "123456789012345678901234567890",
    });

    const Wrapper = struct {
        rows: Value,
        list: []const Value,
    };
    const value: Wrapper = .{
        .rows = .{
            .object = map,
        },
        .list = &.{ .null, .{
            .bool = false,
        } },
    };

    try expect_same(arena, value);

    const built = try of(arena, value);

    try std.testing.expectEqual(@as(i64, 12), built.object.get("rows").?.object.get("n").?.integer);
}

test "a value that hands its tree over is not written" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Held = struct {
        kept: i64,

        pub fn tree(held: @This(), allocator: Allocator) error{OutOfMemory}!Value {
            std.debug.assert(held.kept >= 0);

            var map: std.json.ObjectMap = .empty;

            try map.put(allocator, "kept", .{
                .integer = held.kept,
            });

            return .{
                .object = map,
            };
        }

        pub fn jsonStringify(held: @This(), writer: anytype) !void {
            std.debug.assert(held.kept >= 0);

            try writer.beginWriteRaw();
            try writer.writer.print("{{\"kept\":{d}}}", .{held.kept});
            writer.endWriteRaw();
        }
    };
    const value: Held = .{
        .kept = 9,
    };

    try expect_same(arena, value);
    try std.testing.expectError(error.WriteFailed, of(arena, std.math.inf(f64)));
}
