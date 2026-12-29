const std = @import("std");
const db = @import("../../db.zig");

pub const one_way = false;

/// The state the last merge written here left each unit in. The media library's files of
/// 10 MiB or more, by size: Health's large images read only them, however many small files
/// the library holds. A branch's diff kept as it is built: each unit the branch touched,
/// merged three ways against the branch's base and the copy it merges into, a row each, read
/// a page at a time in the review's order and counted with `COUNT()`, and how far it has
/// followed what that copy wrote since. And activity's units by when they were written, so
/// the units a branch touched since it was made are a range of an index.
pub fn up(connection: *db.Db) db.Error!void {
    std.debug.assert(connection.transaction_depth <= 8);
    std.debug.assert(try db.schema.has_table(connection, "media"));

    try connection.exec(
        "CREATE INDEX IF NOT EXISTS media_large ON media(size, record) " ++
            "WHERE size >= 10485760",
    );
    try connection.exec(
        \\CREATE TABLE IF NOT EXISTS merge_diff (
        \\    unit      TEXT PRIMARY KEY,
        \\    rank      INTEGER NOT NULL,
        \\    kind      TEXT NOT NULL,
        \\    grp       TEXT NOT NULL,
        \\    label     TEXT NOT NULL,
        \\    change    TEXT NOT NULL,
        \\    detail    TEXT NOT NULL,
        \\    base      TEXT NOT NULL,
        \\    theirs    TEXT NOT NULL,
        \\    ours      TEXT NOT NULL,
        \\    merged    TEXT NOT NULL,
        \\    conflicts TEXT NOT NULL,
        \\    unchanged INTEGER NOT NULL,
        \\    activity  INTEGER NOT NULL
        \\) STRICT;
        \\CREATE INDEX IF NOT EXISTS merge_diff_order ON merge_diff (rank, unit);
        \\CREATE INDEX IF NOT EXISTS merge_diff_counts ON merge_diff (kind, change);
        \\CREATE TABLE IF NOT EXISTS merge_seen (
        \\    id       INTEGER PRIMARY KEY CHECK (id = 1),
        \\    activity INTEGER NOT NULL,
        \\    unit     TEXT NOT NULL
        \\) STRICT;
        \\CREATE INDEX IF NOT EXISTS activity_units_written ON activity_units (activity, unit);
        \\CREATE TABLE IF NOT EXISTS merge_held (
        \\    unit TEXT PRIMARY KEY,
        \\    hash TEXT NOT NULL
        \\) STRICT;
    );
    std.debug.assert(try db.schema.has_column(connection, "merge_diff", "activity"));
    std.debug.assert(try db.schema.has_table(connection, "merge_held"));
}
