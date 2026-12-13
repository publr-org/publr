//! A page of a list is the same however it is found: walked in the list's order, its
//! matches gathered and sorted, or both tried in turn.

const std = @import("std");
const db = @import("../../lib/db.zig");
const tables = @import("../tables.zig");
const list_module = @import("list.zig");

const Lists = list_module.List(tables.records);
const Query = list_module.Query;

/// Records of three types in every status, many sharing a time, a rating or a title, some
/// without one, some with pending changes.
const records = [_][:0]const u8{
    \\INSERT INTO content_types (id, handle, name, icon, public, system, editor,
    \\    editor_config, definition, created_at, updated_at)
    \\WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM n WHERE i < 2)
    \\SELECT 't' || i, 'type' || i, 'Type', '', 1, 0, '', '',
    \\    CASE i WHEN 2 THEN '{"kind":"record"}'
    \\        ELSE '{"kind":"record","title_field":"title"}' END, 1, 1 FROM n;
    ,
    \\INSERT INTO records (id, type_id, status, changed, version, created_at, updated_at,
    \\    created_by, app)
    \\WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM n WHERE i < 699)
    \\SELECT printf('r%03d', (i * 271) % 700), 't' || (i % 3),
    \\    CASE i % 11 WHEN 0 THEN 'trashed' WHEN 1 THEN 'draft' WHEN 2 THEN 'draft'
    \\        ELSE 'published' END,
    \\    i % 7 = 3, 1, 1000 * (i % 5) + 500 * (i % 2), 1000 * (i % 4) + 250 * (i % 3),
    \\    'u' || (i % 60), CASE WHEN i % 90 = 0 THEN 'shop' END FROM n;
    ,
    \\INSERT INTO record_values (record, slot, type_id, field, ordinal, kind, value)
    \\SELECT id, 'live', type_id, 'title', 0, 'text', 'title ' || (substr(id, 2) * 37 % 90)
    \\    FROM records WHERE substr(id, 2) % 13 <> 0;
    ,
    \\INSERT INTO record_values (record, slot, type_id, field, ordinal, kind, value)
    \\SELECT id, 'live', type_id, 'rating', 0, 'int', substr(id, 2) * 31 % 6
    \\    FROM records WHERE substr(id, 2) % 17 <> 0;
    ,
    \\INSERT INTO record_values (record, slot, type_id, field, ordinal, kind, value)
    \\SELECT id, 'pending', type_id, 'title', 0, 'text', 'title ' || (substr(id, 2) * 53 % 80)
    \\    FROM records WHERE changed = 1 AND substr(id, 2) % 5 <> 0;
    ,
    \\INSERT INTO record_values (record, slot, type_id, field, ordinal, kind, value)
    \\SELECT id, 'pending', type_id, 'rating', 0, 'int', substr(id, 2) * 7 % 9
    \\    FROM records WHERE changed = 1;
    ,
    \\INSERT INTO record_search (record, slot, type_id, field, text)
    \\SELECT record, slot, type_id, field, value FROM record_values WHERE field = 'title';
};

fn same(
    connection: *db.Db,
    arena: std.mem.Allocator,
    query: Query,
) !u32 {
    std.debug.assert(query.way == .gather);

    const sorted = try Lists.list_sorted(connection, arena, query);
    const found = try Lists.list(connection, arena, query);
    var walking = query;

    walking.way = .walk;

    const walked = if (Lists.walkable(query))
        try Lists.list_walked(connection, arena, walking)
    else
        sorted;

    for ([_][]const list_module.Record{ found, walked }) |given| {
        errdefer std.debug.print("{any}\n", .{query});

        try std.testing.expectEqual(sorted.len, given.len);

        for (sorted, given) |wanted, row| {
            try std.testing.expectEqualStrings(wanted.id, row.id);
            try std.testing.expectEqualStrings(wanted.title, row.title);
        }
    }

    return @intCast(sorted.len);
}

test "a list page is the same walked in order as gathered and sorted" {
    var fixture: db.testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const connection = &fixture.connection;

    inline for (records) |sql| {
        try connection.exec(sql);
    }

    const types: []const []const u8 = &.{ "t0", "t1", "t2" };
    const base: Query = .{
        .type_ids = types,
        .statuses = &.{ "draft", "published" },
    };
    const by: Query = .{
        .type_ids = &.{"t1"},
    };
    const queries = [_]Query{
        base,
        .{
            .type_ids = types,
        },
        .{
            .type_ids = types,
            .live_type_ids = &.{"t1"},
            .live_statuses = &.{"published"},
        },
        .{
            .type_ids = types,
            .live_type_ids = &.{ "t0", "t2" },
        },
        with(base, "changed", true),
        with(base, "changed", false),
        with(base, "created_by", .{
            .id = "u7",
        }),
        with(base, "created_after_ms", 2_500),
        with(base, "app", .{
            .name = "shop",
        }),
        with(base, "search", "title"),
        with(base, "search", "17"),
        with(by, "search", "nothing"),
        with(by, "statuses", &.{"draft"}),
        with(by, "filters", &.{.{
            .field = "rating",
            .int = 3,
        }}),
        with(by, "filters", &.{.{
            .field = "rating",
            .operator = .more,
            .int = 4,
        }}),
        with(by, "filters", &.{.{
            .field = "rating",
            .operator = .more,
            .int = 90,
        }}),
        with(by, "filters", &.{.{
            .field = "rating",
            .operator = .is_not,
            .int = 1,
        }}),
    };
    const sorts = [_]?list_module.Sort{
        null,
        .{
            .field = "rating",
        },
        .{
            .field = "rating",
            .descending = true,
        },
        .{
            .field = "title",
            .descending = true,
            .missing_first = true,
        },
        .{
            .field = "",
            .column = .id,
            .descending = true,
        },
        .{
            .field = "",
            .column = .created,
        },
        .{
            .field = "",
            .column = .updated,
            .descending = true,
        },
    };
    var seen: u32 = 0;

    for (queries) |given| {
        for (sorts) |sort| {
            if (sort != null and given.type_ids.len > 1) {
                continue;
            }

            for (std.enums.values(list_module.Order)) |order| {
                if (sort != null and order != .updated_desc) {
                    continue;
                }

                for ([_]u32{ 0, 1, 30, 190 }) |offset| {
                    for ([_]bool{ false, true }) |latest| {
                        _ = arena_state.reset(.retain_capacity);

                        var query = given;

                        query.sort = sort;
                        query.order = order;
                        query.offset = offset;
                        query.limit = 20;
                        query.latest = latest;
                        // So little that either way is given up and tried again, many times.
                        query.tried_for = 500;
                        seen += try same(connection, arena_state.allocator(), query);
                    }
                }
            }
        }
    }

    try std.testing.expect(seen > 5_000);

    // How many there are is kept, and the same as counting them.
    const arena = arena_state.allocator();

    for (queries[0..4]) |query| {
        var all = query;
        var counted: u32 = 0;

        all.limit = 200;

        while (true) : (all.offset += 200) {
            const rows = try Lists.list_sorted(connection, arena, all);

            counted += @intCast(rows.len);

            if (rows.len < 200) {
                break;
            }
        }

        try std.testing.expectEqual(counted, try Lists.count(connection, arena, query));
    }
}

fn with(base: Query, comptime name: []const u8, value: @FieldType(Query, name)) Query {
    var query = base;

    @field(query, name) = value;

    return query;
}
