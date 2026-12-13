//! A site of any size for the tests that hold a request to the same work on a small and a
//! large one (`operations/flat_tests.zig`): its records written straight into the tables.

const std = @import("std");
const db = @import("../lib/db.zig");

/// Books filling the site: each with its own title, five ratings shared by all but ten
/// without one, the same author, one in fifty a draft, ten on the shelf asked for wherever
/// the site ends.
const filling = [_][:0]const u8{
    \\INSERT INTO records (id, type_id, status, changed, version, created_at, updated_at)
    \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n
    \\    WHERE i < (SELECT books FROM size))
    \\SELECT printf('b%023x', i), (SELECT id FROM content_types WHERE handle = 'book'),
    \\    CASE WHEN i % 50 = 0 THEN 'draft' ELSE 'published' END, 0, 1, 1000000 + i * 10,
    \\    1000000 + i / 100 FROM n;
    ,
    \\INSERT INTO record_values (record, slot, type_id, field, ordinal, kind, value)
    \\SELECT id, 'live', type_id, 'title', 0, 'text', 'Book ' || substr(id, 18) FROM records
    \\WHERE id >= 'b';
    ,
    \\INSERT INTO record_values (record, slot, type_id, field, ordinal, kind, value)
    \\SELECT id, 'live', type_id, 'rating', 0, 'int', rowid % 5 FROM records WHERE id >= 'b'
    \\    AND rowid % ((SELECT books FROM size) / 10) <> 2;
    ,
    \\INSERT INTO record_values (record, slot, type_id, field, ordinal, kind, value)
    \\SELECT id, 'live', type_id, 'shelf', 0, 'text',
    \\    CASE WHEN rowid % ((SELECT books FROM size) / 10) = 1 THEN 'asked' ELSE 'other' END
    \\FROM records WHERE id >= 'b';
    ,
    \\INSERT INTO record_values (record, slot, type_id, field, ordinal, kind, value)
    \\SELECT id, 'live', type_id, 'author', 0, 'ref',
    \\    (SELECT r.id FROM records r JOIN content_types t ON t.id = r.type_id
    \\        WHERE t.handle = 'author')
    \\FROM records WHERE id >= 'b';
    ,
    \\INSERT INTO record_search (record, slot, type_id, field, text)
    \\SELECT record, slot, type_id, field, value || CASE WHEN rowid % 2 THEN ' tea' ELSE '' END
    \\FROM record_values WHERE field = 'title' AND record >= 'b';
};

/// As many customers as books and three more staff, as many files, each made in a
/// moment of its own.
const people_and_files = [_][:0]const u8{
    \\INSERT INTO users (id, email, display_name, created_at, updated_at)
    \\WITH RECURSIVE n(made) AS (SELECT 1 UNION ALL SELECT made + 1 FROM n
    \\    WHERE made < (SELECT books FROM size))
    \\SELECT printf('b%023x', made), 'person' || made || '@example.com',
    \\    'Person ' || made, made, made FROM n;
    ,
    \\INSERT INTO user_types (user_id, user_type)
    \\SELECT id, 'shop.customer' FROM users WHERE id >= 'b' AND created_at > 3;
    ,
    \\INSERT INTO records (id, type_id, status, changed, version, created_at, updated_at)
    \\SELECT 'c' || substr(id, 2), (SELECT id FROM content_types WHERE handle = 'media'),
    \\    'published', 0, 1, created_at, updated_at FROM users WHERE id >= 'b';
    ,
    \\INSERT INTO media (record, filename, mime_type, size, storage_key, hash, private, created_at)
    \\SELECT id, id || '.png', 'image/png', 10, id, id, 0, 1700000000000 + created_at * 1000000
    \\FROM records WHERE id >= 'c';
};

/// `books` more books, beside the author there is.
pub fn fill(connection: *db.Db, books: u32) !void {
    std.debug.assert(books >= 60);
    std.debug.assert(connection.transaction_depth == 0);

    try connection.exec("CREATE TEMP TABLE size (books INTEGER NOT NULL)");

    var size = try connection.prepare("INSERT INTO size (books) VALUES (?1)");
    defer size.finalize();

    try size.bind_int(1, books);
    try size.exec();

    inline for (filling ++ people_and_files) |sql| {
        try connection.exec(sql);
    }
}

/// A plugin's own records, `shop`'s lines, all paid and made in a few moments: each with the
/// same total but the last ten, without one.
pub fn fill_lines(connection: *db.Db, lines: u32) !void {
    std.debug.assert(lines > 10);
    std.debug.assert(connection.transaction_depth == 0);

    var made = try connection.prepare(
        "INSERT INTO internal_records (id, plugin, app, kind, document, version, created_at, " ++
            "updated_at) WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n " ++
            "WHERE i < ?1) SELECT printf('l%08d', i), 'shop', '', 'line', " ++
            "CASE WHEN i < ?1 - 9 THEN '{\"total\":3}' ELSE '{}' END, 1, i / 10000, 1 FROM n",
    );
    defer made.finalize();

    try made.bind_int(1, lines);
    try made.exec();
    try connection.exec("INSERT INTO internal_record_values (record, field, value) " ++
        "SELECT id, 'state', 'paid' FROM internal_records");
}
