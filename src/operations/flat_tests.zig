//! The same request costs the same at any site size: each of these runs on a small site
//! and on one a hundred times larger, and the work SQLite does for it is counted, not timed.
//! A request whose work grows fails here. A new operation that reads records belongs here.

const std = @import("std");
const sdk = @import("../sdk.zig");
const model = @import("../model.zig");
const store = @import("../store.zig");
const registry = @import("../server/registry.zig");
const db = @import("../lib/db.zig");
const record = @import("record.zig");
const types = @import("content_type.zig");
const health = @import("health.zig");
const trash = @import("trash.zig");
const user = @import("user.zig");
const media = @import("media.zig");
const activity = @import("activity.zig");
const Json = @import("../publr/operation.zig").Json;

const SDK = registry.SDK;

const small: u32 = 60;
const large: u32 = 20_000;

/// Steps a request may take more on the large site: indexes are a level or two deeper.
const more_max: u64 = 5_000;
/// The same for a list some condition narrows: a way of reading it that is given up takes
/// its share first (`raced` in `store/documents/list.zig`). Far below what reading every
/// record takes.
const more_raced: u64 = 70_000;

const author_type: model.content_type.Def = .{
    .handle = "author",
    .name = "Author",
    .public = true,
    .fields = &.{.{
        .validation = .{
            .required = true,
        },
        .name = "title",
        .label = "Title",
        .kind = "string",
    }},
};
const book_type: model.content_type.Def = .{
    .handle = "book",
    .name = "Book",
    .public = true,
    .fields = &.{
        .{
            .validation = .{
                .required = true,
            },
            .name = "title",
            .label = "Title",
            .kind = "string",
            .searchable = true,
        },
        .{
            .name = "shelf",
            .label = "Shelf",
            .kind = "string",
        },
        .{
            .name = "rating",
            .label = "Rating",
            .kind = "integer",
        },
        .{
            .name = "author",
            .label = "Author",
            .kind = "reference",
            .options = .{
                .to = &.{"author"},
            },
        },
    },
};

const Site = struct {
    harness: sdk.testing.Harness = undefined,
    memory: std.heap.ArenaAllocator = undefined,
    /// A book like the rest, to read, save and publish.
    book: []const u8 = "",
    made: u32 = 0,

    fn init(site: *Site, books: u32) !void {
        std.debug.assert(books >= 60);

        site.* = .{};
        try site.harness.init();
        site.memory = .init(std.testing.allocator);

        var system = site.harness.ctx(.system);

        try SDK.bootstrap(&system);

        for ([_]model.content_type.Def{ author_type, book_type }) |def| {
            _ = try SDK.dispatch(&system, types.Create, .{
                .definition = def,
            });
        }

        const author = try record.fixture.published(&system, "author", "{\"title\":\"Ada\"}");
        const connection = system.db;

        try store.filled_site.fill(connection, books);

        const book = try record.fixture.published(&system, "book", try std.fmt.allocPrint(
            system.arena,
            "{{\"title\":\"Own\",\"rating\":3,\"author\":\"{s}\"}}",
            .{author.id},
        ));

        site.book = book.id;
    }

    fn deinit(site: *Site) void {
        std.debug.assert(site.book.len > 0);

        site.memory.deinit();
        site.harness.deinit();
    }

    /// The steps SQLite takes for one request, after it ran once: what a process keeps
    /// from request to request is kept.
    fn cost(site: *Site, comptime request: Request) !u64 {
        std.debug.assert(site.book.len > 0);

        var counted: u64 = 0;

        for (0..2) |_| {
            _ = site.memory.reset(.retain_capacity);

            var ctx = site.harness.ctx(if (request.visitor) .anonymous else .{
                .user = .{
                    .id = "u_ad",
                    .roles = &.{"admin"},
                },
            });

            ctx.arena = site.memory.allocator();
            site.made += 1;

            const before = db.work_done();

            try request.run(site, &ctx);
            counted = db.work_done() - before;
        }

        return counted;
    }
};

const Request = struct {
    name: []const u8,
    visitor: bool = false,
    /// Narrowed by a condition that any number of records may meet.
    narrowed: bool = false,
    run: fn (site: *Site, ctx: *sdk.Ctx) anyerror!void,
};

fn listed(comptime in: record.List.In, comptime wanted: u32) fn (*Site, *sdk.Ctx) anyerror!void {
    std.debug.assert(wanted <= in.limit);

    return struct {
        fn run(_: *Site, ctx: *sdk.Ctx) anyerror!void {
            std.debug.assert(ctx.now_ms >= 0);

            const found = try SDK.dispatch(ctx, record.List, in);

            try std.testing.expectEqual(@as(usize, wanted), found.records.len);
        }
    }.run;
}

fn asked(comptime text: []const u8) fn (*Site, *sdk.Ctx) anyerror!void {
    std.debug.assert(text.len > 0);

    return struct {
        fn run(_: *Site, ctx: *sdk.Ctx) anyerror!void {
            std.debug.assert(ctx.now_ms >= 0);

            const found = try SDK.dispatch(ctx, record.Query, .{
                .query = text,
            });

            try std.testing.expect((try found.result.to_text(ctx.arena)).len > 2);
        }
    }.run;
}

const requests = [_]Request{
    .{
        .name = "content, last changed first",
        .run = listed(.{
            .limit = 20,
        }, 20),
    },
    .{
        .name = "one type, last changed first",
        .run = listed(.{
            .type = "book",
            .limit = 20,
            .documents = true,
        }, 20),
    },
    .{
        .name = "one type, its second page",
        .run = listed(.{
            .type = "book",
            .limit = 20,
            .offset = 20,
        }, 20),
    },
    .{
        .name = "one type by title, as a reference is picked",
        .run = listed(.{
            .type = "book",
            .order = .title_asc,
            .limit = 20,
        }, 20),
    },
    .{
        .name = "content by title, last first",
        .run = listed(.{
            .order = .title_desc,
            .limit = 20,
        }, 20),
    },
    .{
        .name = "content by status",
        .run = listed(.{
            .order = .status_asc,
            .limit = 20,
        }, 20),
    },
    .{
        .name = "oldest first",
        .run = listed(.{
            .type = "book",
            .order = .created_asc,
            .limit = 20,
        }, 20),
    },
    .{
        .name = "by a field, greatest first",
        .run = listed(.{
            .type = "book",
            .sort = "-rating",
            .limit = 20,
        }, 20),
    },
    .{
        .name = "a filter few match",
        .narrowed = true,
        .run = listed(.{
            .type = "book",
            .filters = &.{"field.shelf:is:asked"},
            .limit = 5,
        }, 5),
    },
    .{
        .name = "a filter many match",
        .narrowed = true,
        .run = listed(.{
            .type = "book",
            .filters = &.{"field.rating:more:1"},
            .limit = 20,
        }, 20),
    },
    .{
        .name = "a filter nothing matches",
        .narrowed = true,
        .run = listed(.{
            .type = "book",
            .filters = &.{"field.rating:more:90"},
        }, 0),
    },
    .{
        .name = "a search many match",
        .narrowed = true,
        .run = listed(.{
            .search = "tea",
            .limit = 20,
        }, 20),
    },
    .{
        .name = "a search nothing matches",
        .narrowed = true,
        .run = listed(.{
            .search = "nowhere",
        }, 0),
    },
    .{
        .name = "a visitor's list",
        .visitor = true,
        .run = listed(.{
            .type = "book",
            .limit = 20,
            .documents = true,
        }, 20),
    },
    .{
        .name = "query: a page by a field",
        .visitor = true,
        .run = asked("*[_type == \"book\"] | order(title)[0...20]{ title }"),
    },
    .{
        .name = "query: a page by a field many share, reversed",
        .visitor = true,
        .run = asked("*[_type == \"book\"] | order(rating desc)[0...20]{ title }"),
    },
    .{
        .name = "query: last changed, many at one moment",
        .visitor = true,
        .run = asked("*[_type == \"book\"] | order(_updatedAt desc)[0...20]{ title }"),
    },
    .{
        .name = "query: a page without an order",
        .visitor = true,
        .run = asked("*[_type == \"book\"][0...20]{ title }"),
    },
    .{
        .name = "query: a page of several types",
        .visitor = true,
        .run = asked("*[_type in [\"book\", \"author\"]] | order(title)[0...20]{ title }"),
    },
    .{
        .name = "query: a page of everything",
        .run = asked("*[0...20]{ _id }"),
    },
    .{
        .name = "query: a range few match",
        .narrowed = true,
        .visitor = true,
        .run = asked("count(*[_type == \"book\" && rating > 90][0...5]) + 100"),
    },
    .{
        .name = "query: one field or another",
        .narrowed = true,
        .visitor = true,
        .run = asked("*[_type == \"book\" && (title == \"Own\" || title == \"None\")]{ title }"),
    },
    .{
        .name = "query: some of a field's values",
        .narrowed = true,
        .visitor = true,
        .run = asked("*[_type == \"book\" && title in [\"Own\", \"None\"]]{ title }"),
    },
    .{
        .name = "query: how many of a type",
        .visitor = true,
        .run = asked("count(*[_type == \"book\"]) + 100"),
    },
    .{
        .name = "health: how many broken references",
        .run = struct {
            fn run(_: *Site, ctx: *sdk.Ctx) anyerror!void {
                std.debug.assert(ctx.now_ms >= 0);

                _ = try SDK.dispatch(ctx, health.Count, .{});
            }
        }.run,
    },
    .{
        .name = "health: the broken references",
        .run = struct {
            fn run(_: *Site, ctx: *sdk.Ctx) anyerror!void {
                std.debug.assert(ctx.now_ms >= 0);

                _ = try SDK.dispatch(ctx, health.List, .{});
            }
        }.run,
    },
    .{
        .name = "health: the large images",
        .run = struct {
            fn run(_: *Site, ctx: *sdk.Ctx) anyerror!void {
                std.debug.assert(ctx.now_ms >= 0);

                const found = try SDK.dispatch(ctx, health.large_images.LargeImages, .{});

                try std.testing.expectEqual(store.filled_site.large_files, found.images.len);
            }
        }.run,
    },
    .{
        .name = "the trash",
        .run = struct {
            fn run(_: *Site, ctx: *sdk.Ctx) anyerror!void {
                std.debug.assert(ctx.now_ms >= 0);

                _ = try SDK.dispatch(ctx, trash.List, .{});
            }
        }.run,
    },
    .{
        .name = "staff",
        .run = struct {
            fn run(_: *Site, ctx: *sdk.Ctx) anyerror!void {
                std.debug.assert(ctx.now_ms >= 0);

                const found = try SDK.dispatch(ctx, user.List, .{});

                try std.testing.expect(found.users.len >= 3 and found.users.len < 10);
            }
        }.run,
    },
    .{
        .name = "the media library",
        .run = struct {
            fn run(_: *Site, ctx: *sdk.Ctx) anyerror!void {
                std.debug.assert(ctx.now_ms >= 0);

                const found = try SDK.dispatch(ctx, media.List, .{
                    .limit = 20,
                });

                try std.testing.expectEqual(20, found.items.len);
                try std.testing.expect(found.all >= small);
                try std.testing.expectEqual(found.all, found.unsorted);
            }
        }.run,
    },
    .{
        .name = "activity",
        .run = struct {
            fn run(_: *Site, ctx: *sdk.Ctx) anyerror!void {
                std.debug.assert(ctx.now_ms >= 0);

                _ = try SDK.dispatch(ctx, activity.List, .{});
            }
        }.run,
    },
    .{
        .name = "the content types",
        .run = struct {
            fn run(_: *Site, ctx: *sdk.Ctx) anyerror!void {
                std.debug.assert(ctx.now_ms >= 0);

                _ = try SDK.dispatch(ctx, types.List, .{});
            }
        }.run,
    },
    .{
        .name = "one record read",
        .run = struct {
            fn run(site: *Site, ctx: *sdk.Ctx) anyerror!void {
                std.debug.assert(ctx.now_ms >= 0);

                _ = try SDK.dispatch(ctx, record.Get, .{
                    .id = site.book,
                });
            }
        }.run,
    },
    .{
        .name = "a save, then published",
        .run = struct {
            fn run(site: *Site, ctx: *sdk.Ctx) anyerror!void {
                std.debug.assert(ctx.now_ms >= 0);

                _ = try SDK.dispatch(ctx, record.Save, .{
                    .id = site.book,
                    .document = try Json.from_text(ctx.arena, try std.fmt.allocPrint(
                        ctx.arena,
                        "{{\"title\":\"Own {d}\"}}",
                        .{site.made},
                    )),
                });
                _ = try SDK.dispatch(ctx, record.Publish, .{
                    .id = site.book,
                });
                _ = try SDK.dispatch(ctx, record.Save, .{
                    .id = site.book,
                    .document = try Json.from_text(ctx.arena, "{\"title\":\"Own\"}"),
                });
                _ = try SDK.dispatch(ctx, record.Publish, .{
                    .id = site.book,
                });
            }
        }.run,
    },
    .{
        .name = "records named and moved at once",
        .run = struct {
            fn run(site: *Site, ctx: *sdk.Ctx) anyerror!void {
                std.debug.assert(ctx.now_ms >= 0);

                for ([_][]const u8{ "unpublish", "publish" }) |transition| {
                    const out = try SDK.dispatch(ctx, record.TransitionMany, .{
                        .transition = transition,
                        .ids = &.{site.book},
                    });

                    try std.testing.expectEqual(@as(u32, 1), out.moved);
                }
            }
        }.run,
    },
    .{
        .name = "a record made, published and deleted",
        .run = struct {
            fn run(site: *Site, ctx: *sdk.Ctx) anyerror!void {
                std.debug.assert(ctx.now_ms >= 0);

                const made = try record.fixture.published(ctx, "book", try std.fmt.allocPrint(
                    ctx.arena,
                    "{{\"title\":\"Made {d}\",\"rating\":2}}",
                    .{site.made},
                ));

                _ = try SDK.dispatch(ctx, record.Delete, .{
                    .id = made.id,
                });
            }
        }.run,
    },
};

test "flat: no request takes more work on a site a hundred times larger" {
    var few: Site = undefined;
    try few.init(small);
    defer few.deinit();

    var many: Site = undefined;
    try many.init(large);
    defer many.deinit();

    var grown: u32 = 0;

    inline for (requests) |request| {
        const on_small = try few.cost(request);
        const on_large = try many.cost(request);

        const more = if (request.narrowed) more_raced else more_max;

        if (on_large > on_small * 2 + more) {
            std.debug.print("grows: {s}: {d} steps at {d} records, {d} at {d}\n", .{
                request.name, on_small, small, on_large, large,
            });
            grown += 1;
        }
    }

    try std.testing.expectEqual(0, grown);
}

/// Steps for one call over a plugin's own records, in a collection of `lines`: a sum of all,
/// a sum of most, the ones without a value first, the last made, and a write.
fn lines_cost(lines: u32) ![5]u64 {
    std.debug.assert(lines > store.internal_records.sum_added_max * 2);

    var fixture: db.testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const connection = &fixture.connection;
    const kept = store.internal_records;
    const scope: kept.Scope = .{
        .plugin = "shop",
        .app = "",
        .kind = "line",
    };
    const paid: kept.Match = .{
        .field = "state",
        .value = "paid",
    };
    try store.filled_site.fill_lines(connection, lines);

    const total = (lines - 10) * 3;
    var steps: [5]u64 = undefined;

    // What the first time keeps is read the second.
    for (0..2) |_| {
        var before = db.work_done();

        try std.testing.expectEqual(total, try kept.sum(connection, scope, null, "$.total"));
        steps[0] = db.work_done() - before;
        before = db.work_done();
        try std.testing.expectEqual(total, try kept.sum(connection, scope, paid, "$.total"));
        steps[1] = db.work_done() - before;
        before = db.work_done();

        const first = (try store.internal_fields.first(connection, arena, .{
            .scope = scope,
            .order = .{
                .by = .field,
                .field = "total",
                .descending = true,
            },
        }, 20)).?;

        try std.testing.expectEqual(20, first.len);
        steps[2] = db.work_done() - before;
        before = db.work_done();
        _ = try kept.update(connection, scope, "l00000001", "{\"total\":4}", null, 1);
        _ = try kept.update(connection, scope, "l00000001", "{\"total\":3}", null, 1);
        steps[3] = db.work_done() - before;
        before = db.work_done();

        const latest = (try store.internal_fields.first(connection, arena, .{
            .scope = scope,
            .order = .{
                .by = .created,
                .descending = true,
            },
        }, 20)).?;

        try std.testing.expectEqual(20, latest.len);
        steps[4] = db.work_done() - before;
    }

    return steps;
}

test "flat: a plugin's sums, orders and writes take no more work among more records" {
    const few = try lines_cost(500);
    const many = try lines_cost(large);

    for (few, many) |on_few, on_many| {
        errdefer std.debug.print("{any} at 500, {any} at {d}\n", .{ few, many, large });

        try std.testing.expect(on_many <= on_few + 500);
    }
}
