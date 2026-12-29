const std = @import("std");
const sdk = @import("../../sdk.zig");
const model = @import("../../model.zig");
const registry = @import("../../server/registry.zig");
const record = @import("../record.zig");
const types = @import("../content_type.zig");
const groq = @import("../../lib/groq.zig");
const Json = @import("../../publr/operation.zig").Json;

const SDK = registry.SDK;
const Query = record.Query;

const author_type: model.content_type.Def = .{
    .handle = "author",
    .name = "Author",
    .public = true,
    .fields = &.{
        .{
            .validation = .{
                .required = true,
            },
            .name = "name",
            .label = "Name",
            .kind = "string",
        },
        .{
            .name = "books",
            .label = "Books",
            .kind = "virtual",
            .many = true,
            .options = .{
                .virtual = "referenced_by",
                .to = &.{"book"},
                .via = "author",
            },
        },
    },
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
        },
        .{
            .name = "views",
            .label = "Views",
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
        .{
            .name = "chapters",
            .label = "Chapters",
            .kind = "virtual",
            .many = true,
            .options = .{
                .virtual = "referenced_by",
                .to = &.{"chapter"},
                .via = "book",
            },
        },
    },
};
const chapter_type: model.content_type.Def = .{
    .handle = "chapter",
    .name = "Chapter",
    .public = true,
    .fields = &.{
        .{
            .validation = .{
                .required = true,
            },
            .name = "title",
            .label = "Title",
            .kind = "string",
        },
        .{
            .validation = .{
                .required = true,
            },
            .name = "book",
            .label = "Book",
            .kind = "reference",
            .options = .{
                .to = &.{"book"},
            },
        },
    },
};
const ledger_type: model.content_type.Def = .{
    .handle = "ledger",
    .name = "Ledger",
    .fields = &.{.{
        .validation = .{
            .required = true,
        },
        .name = "title",
        .label = "Title",
        .kind = "string",
    }},
};

const Library = struct {
    harness: sdk.testing.Harness = undefined,
    ada: []const u8 = "",
    hidden: []const u8 = "",

    fn init(library: *Library) !void {
        std.debug.assert(library.ada.len == 0);

        try library.harness.init();

        var system = library.harness.ctx(.system);

        try SDK.bootstrap(&system);

        for ([_]model.content_type.Def{
            author_type,
            book_type,
            chapter_type,
            ledger_type,
        }) |def| {
            const definition = try model.content_type.encode(system.arena, def);

            _ = try SDK.dispatch(&system, types.Create, .{
                .definition = try model.content_type.read(system.arena, definition),
            });
        }

        var admin = library.as_admin();
        const ada = try create(&admin, "author", "{\"name\":\"Ada\"}", "published");
        const hidden = try create(&admin, "author", "{\"name\":\"Hidden\"}", "draft");

        library.ada = ada;
        library.hidden = hidden;

        _ = try create(&admin, "book", try book(&admin, "First", 10, ada), "published");
        _ = try create(&admin, "book", try book(&admin, "Second", 30, ada), "published");
        _ = try create(&admin, "book", try book(&admin, "Unseen", 20, ada), "draft");
        _ = try create(&admin, "book", try book(&admin, "Orphan", 5, hidden), "published");
        _ = try create(&admin, "ledger", "{\"title\":\"Books\"}", "published");
    }

    fn as_admin(library: *Library) sdk.Ctx {
        return library.harness.ctx(.{
            .user = .{
                .id = "u_admin",
                .roles = &.{"admin"},
            },
        });
    }

    fn deinit(library: *Library) void {
        library.harness.deinit();
    }
};

fn book(ctx: *sdk.Ctx, title: []const u8, views: i64, author: []const u8) ![]const u8 {
    std.debug.assert(title.len > 0);

    const shape = "{{\"title\":\"{s}\",\"views\":{d},\"author\":\"{s}\"}}";

    return std.fmt.allocPrint(ctx.arena, shape, .{
        title,
        views,
        author,
    });
}

fn create(
    ctx: *sdk.Ctx,
    type_handle: []const u8,
    document: []const u8,
    status: []const u8,
) ![]const u8 {
    std.debug.assert(document.len > 0);

    const made = try SDK.dispatch(ctx, record.Create, .{
        .type = type_handle,
        .document = try Json.from_text(std.heap.page_allocator, document),
    });

    if (!std.mem.eql(u8, status, "draft")) {
        _ = try SDK.dispatch(ctx, record.Publish, .{
            .id = made.id,
        });
    }

    return made.id;
}

fn ask(ctx: *sdk.Ctx, query: []const u8) !Query.Out {
    std.debug.assert(query.len > 0);

    return SDK.dispatch(ctx, Query, .{
        .query = query,
    });
}

fn contains(text: []const u8, part: []const u8) bool {
    return std.mem.indexOf(u8, text, part) != null;
}

test "query: a visitor reads live public records, a draft reference is null with a problem" {
    var library: Library = .{};
    try library.init();
    defer library.deinit();

    var visitor = library.harness.ctx(.anonymous);
    const books = try ask(&visitor,
        \\*[_type == "book"] | order(views desc) { title, "by": author->name }
    );

    try std.testing.expectEqualStrings(
        \\[{"title":"Second","by":"Ada"},{"title":"First","by":"Ada"},{"title":"Orphan","by":null}]
    , (try books.result.to_text(std.heap.page_allocator)));
    try std.testing.expectEqual(@as(usize, 1), books.problems.len);
    try std.testing.expectEqualStrings(library.hidden, books.problems[0].id);
    try std.testing.expectEqualStrings("status", books.problems[0].reason);

    const nested = try ask(&visitor,
        \\*[_type == "author" && name == "Ada"][0]{ name,
        \\  "books": *[_type == "book" && author == ^._id] | order(views asc) { title } }
    );

    try std.testing.expectEqualStrings(
        \\{"name":"Ada","books":[{"title":"First"},{"title":"Second"}]}
    , (try nested.result.to_text(std.heap.page_allocator)));
    const ledgers = try ask(&visitor, "*[_type == \"ledger\"]");

    try std.testing.expectEqualStrings("[]", (try ledgers.result.to_text(std.heap.page_allocator)));

    const perspective = SDK.dispatch(&visitor, Query, .{
        .query = "*[_type == \"book\"]{ title }",
        .perspective = .all,
    });
    const seen = try perspective;

    try std.testing.expect(!contains((try seen.result.to_text(std.heap.page_allocator)), "Unseen"));
}

test "query: a count is the store's, the same as counting the records read" {
    var library: Library = .{};
    try library.init();
    defer library.deinit();

    var visitor = library.harness.ctx(.anonymous);
    var admin = library.as_admin();
    const Case = struct {
        ctx: *sdk.Ctx,
        query: []const u8,
        expected: []const u8,
    };
    const cases = [_]Case{
        // Counted by the store: the filter is all types and ids.
        .{
            .ctx = &visitor,
            .query = "count(*[_type == \"book\"])",
            .expected = "3",
        },
        .{
            .ctx = &visitor,
            .query = "count(*[_type in [\"book\", \"author\"]])",
            .expected = "4",
        },
        .{
            .ctx = &visitor,
            .query = "count(*[_type == \"ledger\"])",
            .expected = "0",
        },
        .{
            .ctx = &admin,
            .query = "count(*[_type == \"book\"])",
            .expected = "4",
        },
        // Read and counted: the filter says more than the store is asked.
        .{
            .ctx = &visitor,
            .query = "count(*[_type == \"book\" && views > 5])",
            .expected = "2",
        },
    };

    for (cases) |case| {
        const counted = try ask(case.ctx, case.query);
        const listed = try ask(case.ctx, try std.fmt.allocPrint(
            case.ctx.arena,
            "count({s}[]{{ _id }})",
            .{case.query["count(".len .. case.query.len - 1]},
        ));

        const page = std.heap.page_allocator;

        try std.testing.expectEqualStrings(case.expected, try counted.result.to_text(page));
        try std.testing.expectEqualStrings(case.expected, try listed.result.to_text(page));
    }
}

test "query: a prepared query runs as kept, its brackets bound to each call's parameters" {
    var library: Library = .{};
    try library.init();
    defer library.deinit();

    const text = "*[_type == \"book\"] | order(views desc) [$from...$to] { title }";
    const prepared = groq.Prepared.parse(text).?;
    defer prepared.free();

    var visitor = library.harness.ctx(.anonymous);

    visitor.prepared = prepared;

    const first = try SDK.dispatch(&visitor, Query, .{
        .query = text,
        .params = .example_of("{\"from\":0,\"to\":1}"),
    });
    const second = try SDK.dispatch(&visitor, Query, .{
        .query = text,
        .params = .example_of("{\"from\":1,\"to\":3}"),
    });

    try std.testing.expectEqualStrings(
        "[{\"title\":\"Second\"}]",
        (try first.result.to_text(std.heap.page_allocator)),
    );
    try std.testing.expectEqualStrings(
        \\[{"title":"First"},{"title":"Orphan"}]
    , (try second.result.to_text(std.heap.page_allocator)));

    // The kept parse is what runs: one kept for this text answers as it was parsed.
    const other = groq.Prepared.parse("count(*[_type == \"book\"])").?;
    defer other.free();

    other.text = text;
    visitor.prepared = other;

    const counted = try SDK.dispatch(&visitor, Query, .{
        .query = text,
        .params = .example_of("{\"from\":0,\"to\":1}"),
    });

    try std.testing.expectEqualStrings("3", (try counted.result.to_text(std.heap.page_allocator)));
}

test "query: an editor reads drafts too, unless asking for published records only" {
    var library: Library = .{};
    try library.init();
    defer library.deinit();

    var admin = library.as_admin();
    const published = try SDK.dispatch(&admin, Query, .{
        .query = "*[_type == \"book\"]{ title }",
        .perspective = .published,
    });

    try std.testing.expect(
        !contains((try published.result.to_text(std.heap.page_allocator)), "Unseen"),
    );

    // A record's status is a field queries filter and project on.
    const drafts = try ask(&admin, "*[_type == \"book\" && status == \"draft\"]{ title, status }");

    try std.testing.expectEqualStrings(
        \\[{"title":"Unseen","status":"draft"}]
    , (try drafts.result.to_text(std.heap.page_allocator)));

    const everything = try SDK.dispatch(&admin, Query, .{
        .query = "*[_type == \"book\"]{ title, \"by\": author->name }",
    });

    try std.testing.expect(
        contains((try everything.result.to_text(std.heap.page_allocator)), "Unseen"),
    );
    try std.testing.expect(
        contains((try everything.result.to_text(std.heap.page_allocator)), "\"Hidden\""),
    );
    try std.testing.expectEqual(@as(usize, 0), everything.problems.len);
}

test "query: a page delivered to a signed-in editor reads live records only" {
    var library: Library = .{};
    try library.init();
    defer library.deinit();

    var admin = library.as_admin();

    admin.delivery = true;

    const page = try ask(&admin, "*[_type == \"book\"]{ title }");

    try std.testing.expect(!contains((try page.result.to_text(std.heap.page_allocator)), "Unseen"));
}

test "query: own records are the caller's alone" {
    var library: Library = .{};
    try library.init();
    defer library.deinit();

    var bob = library.harness.ctx(.{
        .user = .{
            .id = "u_bob",
            .roles = &.{"editor"},
        },
    });

    bob.parent = bob.allocate_operation_id();
    _ = try create(&bob, "book", try book(&bob, "Bob's", 1, library.ada), "published");

    const own: sdk.Grant = .{
        .record_filter = .{
            .flags = .{
                .own_only = true,
            },
        },
    };
    const mine = try Query.run(&bob, .{
        .query = "*[_type == \"book\"]{ title }",
    }, &own);

    try std.testing.expectEqualStrings(
        "[{\"title\":\"Bob's\"}]",
        (try mine.result.to_text(std.heap.page_allocator)),
    );
}

test "query: a grant naming types by handle, as a plugin's own types are, reaches just those" {
    var library: Library = .{};
    try library.init();
    defer library.deinit();

    var admin = library.as_admin();

    admin.parent = admin.allocate_operation_id();

    const own_types: sdk.Grant = .{
        .types = &.{"book"},
    };
    const books = try Query.run(&admin, .{
        .query = "count(*[_type == \"book\"])",
    }, &own_types);

    try std.testing.expect(
        !std.mem.eql(u8, (try books.result.to_text(std.heap.page_allocator)), "0"),
    );

    const authors = Query.run(&admin, .{
        .query = "*[_type == \"author\"]",
    }, &own_types);

    try std.testing.expectError(error.Denied, authors);
}

test "virtual: an author's books are the books pointing at it, in the order kept, then made" {
    var library: Library = .{};
    try library.init();
    defer library.deinit();

    var visitor = library.harness.ctx(.anonymous);
    const titles = "*[_type == \"author\" && name == \"Ada\"][0]{ \"titles\": books[].title }";
    const made = try ask(&visitor, titles);

    // Live ones only for a visitor, in the order they were made: "Unseen" is a draft.
    try std.testing.expectEqualStrings(
        "{\"titles\":[\"First\",\"Second\"]}",
        (try made.result.to_text(std.heap.page_allocator)),
    );

    var admin = library.as_admin();
    const second = try ask(&admin, "*[_type == \"book\" && title == \"Second\"][0]._id");
    const first = try ask(&admin, "*[_type == \"book\" && title == \"First\"][0]._id");
    const order = try std.fmt.allocPrint(admin.arena, "{{\"books\":[{s},{s}]}}", .{
        (try second.result.to_text(std.heap.page_allocator)),
        (try first.result.to_text(std.heap.page_allocator)),
    });

    _ = try SDK.dispatch(&admin, record.Save, .{
        .id = library.ada,
        .document = try Json.from_text(std.heap.page_allocator, order),
    });
    // Ada is published: the new order is a pending change until it is published too.
    _ = try SDK.dispatch(&admin, record.Publish, .{
        .id = library.ada,
    });

    const kept = try ask(&admin, titles);

    try std.testing.expectEqualStrings(
        "{\"titles\":[\"Second\",\"First\"]}",
        (try kept.result.to_text(std.heap.page_allocator)),
    );

    // One level deep: a book's author is its id, not the author with its books again.
    const nested = try ask(&admin, "*[_type == \"author\" && name == \"Ada\"][0].books[0].author");

    const ada_id = try std.fmt.allocPrint(admin.arena, "\"{s}\"", .{library.ada});

    try std.testing.expectEqualStrings(
        ada_id,
        (try nested.result.to_text(std.heap.page_allocator)),
    );
}

test "virtual: a page of authors reads its books together, each placed with its own author" {
    var library: Library = .{};
    try library.init();
    defer library.deinit();

    var admin = library.as_admin();

    admin.parent = admin.allocate_operation_id();

    const grace = try create(&admin, "author", "{\"name\":\"Grace\"}", "published");

    _ = try create(&admin, "book", try book(&admin, "Third", 7, grace), "published");

    var visitor = library.harness.ctx(.anonymous);
    const shelves = try ask(
        &visitor,
        "*[_type == \"author\"] | order(name asc){ name, \"titles\": books[].title }",
    );

    try std.testing.expectEqualStrings(
        "[{\"name\":\"Ada\",\"titles\":[\"First\",\"Second\"]}," ++
            "{\"name\":\"Grace\",\"titles\":[\"Third\"]}]",
        (try shelves.result.to_text(std.heap.page_allocator)),
    );

    // A query that does not read `books` answers the same without them.
    const names = try ask(&visitor, "*[_type == \"author\"] | order(name asc).name");

    try std.testing.expectEqualStrings(
        "[\"Ada\",\"Grace\"]",
        (try names.result.to_text(std.heap.page_allocator)),
    );

    // Naming `books` alone hands each book on whole: every field of it, not only the names
    // the query reads.
    const whole_books = try ask(&visitor, "*[_type == \"author\" && name == \"Grace\"]{ books }");
    const answer = try whole_books.result.to_text(std.heap.page_allocator);

    try std.testing.expect(std.mem.indexOf(u8, answer, "\"title\":\"Third\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, answer, "\"views\":7") != null);
}

test "virtual: authors read in groups each get all their own books, in the order made" {
    var library: Library = .{};
    try library.init();
    defer library.deinit();

    var admin = library.as_admin();

    admin.parent = admin.allocate_operation_id();

    // More authors than the first group of parents, with more books between the first
    // group's than one statement reads: made in turns, so authors' books interleave.
    const authors = 30;
    const books_each = 11;
    var ids: [authors][]const u8 = undefined;
    // Each record made in memory of its own: as many writes as these outgrow one arena.
    var each = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer each.deinit();

    var maker = admin;

    maker.arena = each.allocator();

    for (&ids, 0..) |*id, index| {
        defer _ = each.reset(.retain_capacity);

        const fields = try std.fmt.allocPrint(maker.arena, "{{\"name\":\"z{d:0>2}\"}}", .{index});

        id.* = try admin.arena.dupe(u8, try create(&maker, "author", fields, "published"));
    }

    for (0..books_each) |turn| {
        for (ids, 0..) |id, index| {
            defer _ = each.reset(.retain_capacity);

            const title = try std.fmt.allocPrint(maker.arena, "a{d:0>2}-{d:0>2}", .{
                index,
                turn,
            });

            _ = try create(&maker, "book", try book(&maker, title, 1, id), "published");
        }
    }

    var expected: std.Io.Writer.Allocating = .init(admin.arena);

    try expected.writer.writeAll("[");

    for (0..authors) |index| {
        if (index > 0) {
            try expected.writer.writeAll(",");
        }

        try expected.writer.writeAll("{\"t\":[");

        for (0..books_each) |turn| {
            if (turn > 0) {
                try expected.writer.writeAll(",");
            }

            try expected.writer.print("\"a{d:0>2}-{d:0>2}\"", .{ index, turn });
        }

        try expected.writer.writeAll("]}");
    }

    try expected.writer.writeAll("]");

    var visitor = library.harness.ctx(.anonymous);
    const shelves = try ask(
        &visitor,
        "*[_type == \"author\" && name > \"y\"] | order(name asc){ \"t\": books[].title }",
    );

    try std.testing.expectEqualStrings(
        expected.written(),
        try shelves.result.to_text(std.heap.page_allocator),
    );
}

test "virtual: saving the list repoints the records it adds and leaves out" {
    var library: Library = .{};
    try library.init();
    defer library.deinit();

    var admin = library.as_admin();
    const first = try ask(&admin, "*[_type == \"book\" && title == \"First\"][0]._id");
    const orphan = try ask(&admin, "*[_type == \"book\" && title == \"Orphan\"][0]._id");
    // Ada keeps First, drops Second and the draft, takes Orphan from Hidden.
    const list = try std.fmt.allocPrint(admin.arena, "{{\"books\":[{s},{s}]}}", .{
        (try orphan.result.to_text(std.heap.page_allocator)),
        (try first.result.to_text(std.heap.page_allocator)),
    });

    _ = try SDK.dispatch(&admin, record.Save, .{
        .id = library.ada,
        .document = try Json.from_text(std.heap.page_allocator, list),
    });

    const got = try SDK.dispatch(&admin, record.Get, .{
        .id = library.ada,
        .purpose = .edit,
    });
    const expected = try std.fmt.allocPrint(admin.arena, "\"books\":[{s},{s}]", .{
        (try orphan.result.to_text(std.heap.page_allocator)),
        (try first.result.to_text(std.heap.page_allocator)),
    });

    try std.testing.expect(contains((try got.document.to_text(std.heap.page_allocator)), expected));

    // A live book's reference changes live: Second has left Ada for site visitors too.
    const live = try ask(&admin, "*[_type == \"book\" && title == \"Second\"][0].author");

    try std.testing.expectEqualStrings("null", (try live.result.to_text(std.heap.page_allocator)));
}

test "virtual: leaving out a record that needs its parent deletes it, restorable" {
    var library: Library = .{};
    try library.init();
    defer library.deinit();

    var admin = library.as_admin();
    const first = try ask(&admin, "*[_type == \"book\" && title == \"First\"][0]._id");
    const first_text = try first.result.to_text(std.heap.page_allocator);
    const book_id = first_text[1 .. first_text.len - 1];
    const shape = "{{\"title\":\"{s}\",\"book\":\"{s}\"}}";
    const one = try create(&admin, "chapter", try std.fmt.allocPrint(admin.arena, shape, .{
        "One",
        book_id,
    }), "published");
    const two = try create(&admin, "chapter", try std.fmt.allocPrint(admin.arena, shape, .{
        "Two",
        book_id,
    }), "published");
    const kept = try std.fmt.allocPrint(admin.arena, "{{\"chapters\":[\"{s}\"]}}", .{one});

    _ = try SDK.dispatch(&admin, record.Save, .{
        .id = book_id,
        .document = try Json.from_text(std.heap.page_allocator, kept),
    });

    const gone = try SDK.dispatch(&admin, record.Get, .{
        .id = two,
        .purpose = .edit,
    });

    try std.testing.expectEqualStrings("trashed", gone.record.status);
    try std.testing.expect(contains((try gone.document.to_text(std.heap.page_allocator)), book_id));

    const got = try SDK.dispatch(&admin, record.Get, .{
        .id = book_id,
        .purpose = .edit,
    });

    try std.testing.expect(!contains((try got.document.to_text(std.heap.page_allocator)), two));
}

test "query: a reference into a Private type stands in place, saying its type and why" {
    var library: Library = .{};
    try library.init();
    defer library.deinit();

    var admin = library.as_admin();
    const books = try create(&admin, "ledger", "{\"title\":\"Costs\"}", "published");
    _ = try create(&admin, "book", try book(&admin, "Kept", 1, books), "published");

    var visitor = library.harness.ctx(.anonymous);
    const kept = try ask(&visitor,
        \\*[_type == "book" && title == "Kept"] { title, "by": author-> }
    );

    try std.testing.expectEqualStrings(
        "[{\"title\":\"Kept\",\"by\":{\"restricted\":true,\"type\":\"ledger\"," ++
            "\"reason\":\"sign_in\",\"message\":\"Sign in to see this content\"}}]",
        (try kept.result.to_text(std.heap.page_allocator)),
    );

    const seen = try ask(&admin,
        \\*[_type == "book" && title == "Kept"] { "by": author->title }
    );
    try std.testing.expectEqualStrings(
        \\[{"by":"Costs"}]
    , (try seen.result.to_text(std.heap.page_allocator)));
}

test "query: accounts are user documents, names for users.names, emails too for users.read" {
    var library: Library = .{};
    try library.init();
    defer library.deinit();

    const users = @import("../../store/users.zig");

    const connection = &library.harness.fixture.connection;
    const arena = library.harness.fixed.allocator();

    _ = try users.insert(connection, std.testing.io, arena, .{
        .email = "kim@example.com",
        .display_name = "Kim",
        .password_hash = null,
        .roles = &.{"editor"},
        .now_ms = 0,
    });

    var admin = library.as_admin();
    const accounts = "*[_type == \"user\"]{ name, email }";
    const read = try SDK.dispatch(&admin, Query, .{
        .query = accounts,
    });

    try std.testing.expectEqualStrings(
        \\[{"name":"Kim","email":"kim@example.com"}]
    , (try read.result.to_text(std.heap.page_allocator)));

    var editor = library.harness.ctx(.{
        .user = .{
            .id = "u_ed",
            .roles = &.{"editor"},
        },
    });
    const named = try SDK.dispatch(&editor, Query, .{
        .query = accounts,
    });

    try std.testing.expectEqualStrings(
        "[{\"name\":\"Kim\",\"email\":null}]",
        (try named.result.to_text(std.heap.page_allocator)),
    );

    var visitor = library.harness.ctx(.anonymous);

    try std.testing.expectError(error.Denied, SDK.dispatch(&visitor, Query, .{
        .query = accounts,
    }));
}

/// A menu: a public taxonomy `section` the type `dish` is filed under, with a live term and
/// a draft one, and a Private taxonomy `desk` with a live term.
const Menu = struct {
    library: Library = .{},
    starters: []const u8 = "",
    mains: []const u8 = "",
    desk: []const u8 = "",

    fn init(menu: *Menu) !void {
        std.debug.assert(menu.starters.len == 0);

        try menu.library.init();

        var admin = menu.library.as_admin();
        const taxonomies = @import("../taxonomy.zig");
        const terms = @import("../term.zig");

        for ([_][]const u8{
            \\{"handle":"section","name":"Section","public":true,"title_field":"name",
            \\ "fields":[{"name":"name","label":"Name","kind":"string",
            \\ "validation":{"required":true}},
            \\ {"name":"slug","label":"Slug","kind":"slug","options":{"source":"name"}}]}
            ,
            \\{"handle":"desk","name":"Desk","title_field":"name",
            \\ "fields":[{"name":"name","label":"Name","kind":"string",
            \\ "validation":{"required":true}}]}
            ,
        }) |text| {
            _ = try SDK.dispatch(&admin, taxonomies.Create, .{
                .definition = try model.content_type.read(admin.arena, text),
            });
        }

        _ = try SDK.dispatch(&admin, types.Create, .{
            .definition = try model.content_type.read(admin.arena,
                \\{"handle":"dish","name":"Dish","public":true,"title_field":"title",
                \\ "taxonomies":[{"taxonomy":"section"},{"taxonomy":"desk"}],
                \\ "fields":[{"name":"title","label":"Title","kind":"string",
                \\ "validation":{"required":true}}]}
            ),
        });

        const starters = try terms.published(&admin, .{
            .taxonomy = "section",
            .document = .example_of("{\"name\":\"Starters\"}"),
        });
        const mains = try SDK.dispatch(&admin, terms.Create, .{
            .taxonomy = "section",
            .document = .example_of("{\"name\":\"Mains\"}"),
        });
        const desk = try terms.published(&admin, .{
            .taxonomy = "desk",
            .document = .example_of("{\"name\":\"Cold\"}"),
        });

        menu.starters = starters.id;
        menu.mains = mains.id;
        menu.desk = desk.id;

        const soup = try std.fmt.allocPrint(
            admin.arena,
            "{{\"title\":\"Soup\",\"section\":[\"{s}\",\"{s}\"],\"desk\":[\"{s}\"]}}",
            .{ starters.id, mains.id, desk.id },
        );

        _ = try create(&admin, "dish", soup, "published");
        _ = try create(&admin, "dish", "{\"title\":\"Bread\"}", "published");
    }

    fn deinit(menu: *Menu) void {
        menu.library.deinit();
    }
};

fn ask_with(ctx: *sdk.Ctx, query: []const u8, id: []const u8) !Query.Out {
    std.debug.assert(query.len > 0);

    return SDK.dispatch(ctx, Query, .{
        .query = query,
        .params = try Json.from_text(
            std.heap.page_allocator,
            try std.fmt.allocPrint(ctx.arena, "{{\"id\":\"{s}\"}}", .{id}),
        ),
    });
}

test "query: a public taxonomy's live terms are documents of its type, for a visitor" {
    var menu: Menu = .{};
    try menu.init();
    defer menu.deinit();

    var visitor = menu.library.harness.ctx(.anonymous);
    const listed = try ask(&visitor, "*[_type == \"section\"]{ _type, name, slug }");

    try std.testing.expectEqualStrings(
        \\[{"_type":"section","name":"Starters","slug":"starters"}]
    , (try listed.result.to_text(std.heap.page_allocator)));

    const by_id = try ask_with(&visitor, "*[_id == $id][0].name", menu.starters);

    try std.testing.expectEqualStrings(
        "\"Starters\"",
        (try by_id.result.to_text(std.heap.page_allocator)),
    );

    const draft = try ask_with(&visitor, "*[_id == $id]", menu.mains);

    try std.testing.expectEqualStrings("[]", (try draft.result.to_text(std.heap.page_allocator)));

    // A Private taxonomy is out of a visitor's reach: named, the query is refused.
    try std.testing.expectError(error.Denied, ask(&visitor, "*[_type == \"desk\"]"));

    // An editor reads the draft term too, unless asking for published ones only.
    var editor = menu.library.harness.ctx(.{
        .user = .{
            .id = "u_ed",
            .roles = &.{"editor"},
        },
    });
    const all = try ask(&editor, "*[_type == \"section\"] | order(name asc).name");

    try std.testing.expectEqualStrings(
        "[\"Mains\",\"Starters\"]",
        (try all.result.to_text(std.heap.page_allocator)),
    );

    const live = try SDK.dispatch(&editor, Query, .{
        .query = "*[_type == \"section\"].name",
        .perspective = .published,
    });

    try std.testing.expectEqualStrings(
        "[\"Starters\"]",
        (try live.result.to_text(std.heap.page_allocator)),
    );

    var admin = menu.library.as_admin();
    const desk = try ask(&admin, "*[_type == \"desk\"].name");

    try std.testing.expectEqualStrings(
        "[\"Cold\"]",
        (try desk.result.to_text(std.heap.page_allocator)),
    );
}

test "query: a record's terms are followed by reference, and records filter by term" {
    var menu: Menu = .{};
    try menu.init();
    defer menu.deinit();

    var visitor = menu.library.harness.ctx(.anonymous);
    const followed = try ask(&visitor,
        \\*[_type == "dish" && title == "Soup"][0]{ title, "s": section[]->name }
    );

    // The draft term is null, the Private one stands in place saying its type and why.
    try std.testing.expectEqualStrings(
        \\{"title":"Soup","s":["Starters",null]}
    , (try followed.result.to_text(std.heap.page_allocator)));

    const private = try ask(&visitor, "*[_type == \"dish\" && title == \"Soup\"][0].desk[]->");

    try std.testing.expectEqualStrings(
        \\[{"restricted":true,"type":"desk","reason":"access"}]
    , (try private.result.to_text(std.heap.page_allocator)));

    const within = try ask_with(&visitor,
        \\*[_type == "dish" && $id in section].title
    , menu.starters);

    try std.testing.expectEqualStrings(
        "[\"Soup\"]",
        (try within.result.to_text(std.heap.page_allocator)),
    );

    const nested = try ask(&visitor,
        \\*[_type == "section"]{ name, "dishes": *[_type == "dish" && ^._id in section].title }
    );

    try std.testing.expectEqualStrings(
        \\[{"name":"Starters","dishes":["Soup"]}]
    , (try nested.result.to_text(std.heap.page_allocator)));
}

test "query: a term's records are its own ones, in order, never those of the terms below" {
    var library: Library = .{};
    try library.init();
    defer library.deinit();

    var admin = library.as_admin();
    const taxonomies = @import("../taxonomy.zig");
    const terms = @import("../term.zig");

    _ = try SDK.dispatch(&admin, taxonomies.Create, .{
        .definition = try model.content_type.read(admin.arena,
            \\{"handle":"aisle","name":"Aisle","public":true,"hierarchical":true,
            \\ "title_field":"name","fields":[{"name":"name","label":"Name","kind":"string",
            \\ "validation":{"required":true}}]}
        ),
    });
    _ = try SDK.dispatch(&admin, types.Create, .{
        .definition = try model.content_type.read(admin.arena,
            \\{"handle":"item","name":"Item","public":true,"title_field":"title",
            \\ "taxonomies":[{"taxonomy":"aisle"}],
            \\ "fields":[{"name":"title","label":"Title","kind":"string",
            \\ "validation":{"required":true}}]}
        ),
    });

    const drinks = try terms.published(&admin, .{
        .taxonomy = "aisle",
        .document = .example_of("{\"name\":\"Drinks\"}"),
    });
    const tea = try terms.published(&admin, .{
        .taxonomy = "aisle",
        .document = .example_of("{\"name\":\"Tea\"}"),
        .parent = drinks.id,
    });

    for ([_][2][]const u8{
        .{ "Water", drinks.id },
        .{ "Green", tea.id },
        .{ "Cola", drinks.id },
    }) |item| {
        _ = try create(&admin, "item", try std.fmt.allocPrint(
            admin.arena,
            "{{\"title\":\"{s}\",\"aisle\":[\"{s}\"]}}",
            .{ item[0], item[1] },
        ), "published");
    }

    _ = try create(&admin, "item", "{\"title\":\"Chips\"}", "published");

    var visitor = library.harness.ctx(.anonymous);
    const listing = "*[_type == \"item\" && $id in aisle] | order(title) [0...10].title";
    const above = try ask_with(&visitor, listing, drinks.id);

    try std.testing.expectEqualStrings(
        "[\"Cola\",\"Water\"]",
        (try above.result.to_text(std.heap.page_allocator)),
    );

    const below = try ask_with(&visitor, listing, tea.id);

    try std.testing.expectEqualStrings(
        "[\"Green\"]",
        (try below.result.to_text(std.heap.page_allocator)),
    );

    const counting = "count(*[_type == \"item\" && $id in aisle])";
    const counted = try ask_with(&visitor, counting, drinks.id);

    try std.testing.expectEqualStrings("2", (try counted.result.to_text(std.heap.page_allocator)));

    const none = try ask_with(&visitor, listing, "nothing");

    try std.testing.expectEqualStrings("[]", (try none.result.to_text(std.heap.page_allocator)));
}

test "query: a term's parent is a reference to the term above it, null at the root" {
    var library: Library = .{};
    try library.init();
    defer library.deinit();

    var admin = library.as_admin();
    const taxonomies = @import("../taxonomy.zig");
    const terms = @import("../term.zig");

    _ = try SDK.dispatch(&admin, taxonomies.Create, .{
        .definition = try model.content_type.read(admin.arena,
            \\{"handle":"aisle","name":"Aisle","public":true,"hierarchical":true,
            \\ "title_field":"name","fields":[{"name":"name","label":"Name","kind":"string",
            \\ "validation":{"required":true}}]}
        ),
    });

    const drinks = try terms.published(&admin, .{
        .taxonomy = "aisle",
        .document = .example_of("{\"name\":\"Drinks\"}"),
    });

    for ([_][]const u8{ "{\"name\":\"Tea\"}", "{\"name\":\"Coffee\"}" }) |text| {
        _ = try terms.published(&admin, .{
            .taxonomy = "aisle",
            .document = try Json.from_text(std.heap.page_allocator, text),
            .parent = drinks.id,
        });
    }

    // Under a draft: a visitor reads it at the root, as the tree shows it.
    const stock = try SDK.dispatch(&admin, terms.Create, .{
        .taxonomy = "aisle",
        .document = .example_of("{\"name\":\"Stock\"}"),
    });
    const herbal = try terms.published(&admin, .{
        .taxonomy = "aisle",
        .document = .example_of("{\"name\":\"Herbal\"}"),
        .parent = stock.id,
    });

    var visitor = library.harness.ctx(.anonymous);
    const tree = try ask(&visitor,
        \\*[_type == "aisle" && !defined(parent)] | order(name asc){ name,
        \\ "children": *[_type == "aisle" && parent == ^._id] | order(name asc).name }
    );

    try std.testing.expectEqualStrings(
        \\[{"name":"Drinks","children":["Coffee","Tea"]},{"name":"Herbal","children":[]}]
    , (try tree.result.to_text(std.heap.page_allocator)));

    const followed = try ask(&visitor, "*[_type == \"aisle\" && name == \"Tea\"][0].parent->name");

    try std.testing.expectEqualStrings(
        "\"Drinks\"",
        (try followed.result.to_text(std.heap.page_allocator)),
    );

    const root = try ask_with(&visitor, "*[_id == $id][0]{ parent }", drinks.id);

    try std.testing.expectEqualStrings(
        "{\"parent\":null}",
        (try root.result.to_text(std.heap.page_allocator)),
    );

    // An editor reads the draft too, and the term under it there.
    const placed = try ask_with(&admin, "*[_id == $id][0].parent->name", herbal.id);

    try std.testing.expectEqualStrings(
        "\"Stock\"",
        (try placed.result.to_text(std.heap.page_allocator)),
    );
}

/// The keys a read wrote down, as a page being built collects them.
const Collected = struct {
    arena: std.mem.Allocator,
    keys: std.ArrayList([]const u8) = .empty,

    fn reads(collected: *Collected) sdk.Reads {
        return .{
            .context = collected,
            .read = read,
        };
    }

    fn read(context: *anyopaque, key: []const u8) void {
        const collected: *Collected = @ptrCast(@alignCast(context));
        const owned = collected.arena.dupe(u8, key) catch return;

        collected.keys.append(collected.arena, owned) catch return;
    }

    fn holds(collected: *const Collected, key: []const u8) bool {
        std.debug.assert(key.len > 0);

        for (collected.keys.items) |each| {
            if (std.mem.eql(u8, each, key)) {
                return true;
            }
        }

        return false;
    }
};

test "query: a query reading terms depends on them, so a term's change rebuilds its page" {
    var menu: Menu = .{};
    try menu.init();
    defer menu.deinit();

    var visitor = menu.library.harness.ctx(.anonymous);
    var collected: Collected = .{
        .arena = visitor.arena,
    };

    visitor.reads = collected.reads();
    _ = try ask(&visitor, "*[_type == \"section\"]{ name }");

    const changes = @import("../project/changes.zig");

    try std.testing.expect(collected.holds(changes.all_terms_key));
    try std.testing.expect(collected.holds(changes.all_records_key));
    try std.testing.expect(collected.holds("taxonomy:section"));

    var followed: Collected = .{
        .arena = visitor.arena,
    };

    visitor.reads = followed.reads();
    _ = try ask(&visitor, "*[_type == \"dish\" && title == \"Soup\"]{ \"s\": section[]->name }");

    var key_buffer: [changes.key_len_max]u8 = undefined;

    try std.testing.expect(followed.holds(try changes.term_key(&key_buffer, menu.starters)));
    try std.testing.expect(followed.holds(changes.all_terms_key));
}

test "reads: a record, a list's page and a query reach their answer with no JSON between" {
    var library: Library = .{};
    try library.init();
    defer library.deinit();

    const json = @import("../../publr/operation/json.zig");
    var visitor = library.harness.ctx(.anonymous);
    const read_before = json.counted.texts_read;
    const written_before = json.counted.texts_written;

    _ = try SDK.dispatch(&visitor, record.Get, .{
        .id = library.ada,
    });
    _ = try SDK.dispatch(&visitor, record.List, .{
        .type = "book",
        .documents = true,
    });
    _ = try SDK.dispatch(&visitor, Query, .{
        .query = "*[_type == \"book\"] | order(views desc) { title, \"by\": author->name }",
    });

    try std.testing.expectEqual(read_before, json.counted.texts_read);
    try std.testing.expectEqual(written_before, json.counted.texts_written);
}

test "query: a page in a field's order is read from the store's index, the same as sorting all" {
    var library: Library = .{};
    try library.init();
    defer library.deinit();

    var admin = library.as_admin();

    // Ties, a record without the field, and drafts around the page's edges.
    _ = try create(&admin, "book", try book(&admin, "Tie", 10, library.ada), "published");
    _ = try create(&admin, "book", try book(&admin, "Zed", 30, library.ada), "published");
    _ = try create(&admin, "book", try book(&admin, "Draft", 15, library.ada), "draft");
    _ = try create(&admin, "book", "{\"title\":\"Unread\"}", "published");
    _ = try create(&admin, "book", "{\"title\":\"Unsold\"}", "draft");

    var visitor = library.harness.ctx(.anonymous);
    const readers = [_]*sdk.Ctx{ &visitor, &admin };
    const orders = [_][]const u8{
        "views",
        "views asc",
        "views desc",
        "title",
        "title desc",
        "_createdAt desc",
        "_updatedAt",
        "_id desc",
        "views desc, title",
        "views, _createdAt desc",
        "status, title desc",
    };
    const filters = [_][]const u8{
        "_type == \"book\"",
        // More than the store is asked: kept as each record is read.
        "_type == \"book\" && views > 5",
        "_type == \"book\" && title != \"Tie\"",
        "_type == \"book\" && views > 25",
        "_type == \"book\" && views == 10",
        "_type == \"book\" && 11 >= views && title >= \"T\"",
        "_type == \"book\" && title in [\"Tie\", \"Zed\", \"None\"]",
        "_type == \"book\" && (title == \"Zed\" || views < 11)",
        "_type == \"book\" && _createdAt > \"2001-01-01\" && _createdAt <= now()",
        "_type in [\"book\", \"author\"]",
        "defined(title)",
    };
    const windows = [_][]const u8{
        "[0...2]", "[1...4]", "[0..20]",   "[3]",
        "[0]",     "[5...9]", "[40...50]",
    };

    for (readers) |given| {
        for (filters) |filter| {
            for (orders) |order| {
                for (windows) |window| {
                    // Each pair of queries in memory of its own, given back after: the
                    // harness's arena holds a few queries, not hundreds.
                    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
                    defer memory.deinit();

                    var copy = given.*;
                    const reader = &copy;

                    reader.arena = memory.allocator();

                    const arena = reader.arena;
                    const windowed = try ask(reader, try std.fmt.allocPrint(
                        arena,
                        "*[{s}] | order({s}){s}{{ title, views }}",
                        .{ filter, order, window },
                    ));
                    // In brackets the order is the query's own: every record read, sorted.
                    const sorted = try ask(reader, try std.fmt.allocPrint(
                        arena,
                        "(*[{s}] | order({s})){s}{{ title, views }}",
                        .{ filter, order, window },
                    ));
                    const page = std.heap.page_allocator;

                    try std.testing.expectEqualStrings(
                        try sorted.result.to_text(page),
                        try windowed.result.to_text(page),
                    );
                }
            }
        }
    }

    // Without an order, a slice or an index is in id order, the same either way.
    for (readers) |given| {
        for (filters) |filter| {
            for (windows) |window| {
                var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
                defer memory.deinit();

                var reader = given.*;

                reader.arena = memory.allocator();

                const shape = "{s}*[{s}]{s}{s}{{ title, views }}";
                const page = memory.allocator();
                const cut = try ask(&reader, try std.fmt.allocPrint(page, shape, .{
                    "", filter, "", window,
                }));
                const read = try ask(&reader, try std.fmt.allocPrint(page, shape, .{
                    "(", filter, ")", window,
                }));

                try std.testing.expectEqualStrings(
                    try read.result.to_text(page),
                    try cut.result.to_text(page),
                );
            }
        }
    }

    // A record saved, published with changes, and one deleted: the kept counts move with
    // each write, the same as counting the rows.
    const written = try book(&admin, "Saved", 7, library.ada);
    const saved = try create(&admin, "book", written, "published");

    _ = try SDK.dispatch(&admin, record.Save, .{
        .id = saved,
        .document = try Json.from_text(std.heap.page_allocator, "{\"title\":\"Saved again\"}"),
    });
    _ = try SDK.dispatch(&admin, record.Publish, .{
        .id = saved,
    });
    _ = try SDK.dispatch(&admin, record.Delete, .{
        .id = try create(&admin, "book", "{\"title\":\"Gone\"}", "published"),
    });

    var differ = try admin.db.prepare(
        \\SELECT COUNT(*) AS wrong FROM (
        \\  SELECT type_id, field, n FROM record_counts WHERE n <> 0
        \\  EXCEPT SELECT * FROM (SELECT type_id, '', COUNT(*) FROM records GROUP BY type_id
        \\    UNION ALL SELECT type_id, field, COUNT(*) FROM record_values
        \\    WHERE slot = 'live' AND ordinal = 0 AND kind NOT IN ('ref', 'long')
        \\    AND instr(field, '.') = 0 GROUP BY type_id, field))
    );
    defer differ.finalize();

    try std.testing.expect(try differ.step());
    try std.testing.expectEqual(@as(i64, 0), (try differ.read(struct {
        wrong: i64,
    }, admin.arena)).wrong);

    // The visitor's first page by views, written out: Second and Zed tie, by when made.
    const first = try ask(&visitor, "*[_type == \"book\"] | order(views desc)[0...3]{ title }");

    try std.testing.expectEqualStrings(
        \\[{"title":"Unread"},{"title":"Second"},{"title":"Zed"}]
    , try first.result.to_text(std.heap.page_allocator));
}

test "query: a field that varies by language is ordered by its main value, as sorting all" {
    var library: Library = .{};
    try library.init();
    defer library.deinit();

    var admin = library.as_admin();

    _ = try SDK.dispatch(&admin, types.Create, .{
        .definition = .{
            .handle = "poster",
            .name = "Poster",
            .public = true,
            .fields = &.{.{
                .name = "title",
                .label = "Title",
                .kind = "string",
                .dimensions = &.{"language"},
            }},
        },
    });

    for ([_][]const u8{
        "{\"title\":\"Cup\",\"title@language=pl\":\"Ala\"}",
        "{\"title\":\"Ant\",\"title@language=pl\":\"Zoo\"}",
        "{\"title\":\"Bee\",\"title@language=pl\":\"Kot\"}",
    }) |document| {
        _ = try create(&admin, "poster", document, "published");
    }

    var visitor = library.harness.ctx(.anonymous);
    const windowed = try ask(&visitor, "*[_type == \"poster\"] | order(title)[0...2].title");
    const sorted = try ask(&visitor, "(*[_type == \"poster\"] | order(title))[0...2].title");
    const page = std.heap.page_allocator;

    try std.testing.expectEqualStrings("[\"Ant\",\"Bee\"]", try windowed.result.to_text(page));
    try std.testing.expectEqualStrings(
        try sorted.result.to_text(page),
        try windowed.result.to_text(page),
    );
}
