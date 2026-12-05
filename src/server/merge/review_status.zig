//! What the people reviewing a branch said about it, kept in the branch, one row per review:
//! `approved`, `needs_changes`, `commented` or `withdrawn`, what they wrote, and the branch's
//! newest write when they said it. The last verdict (a comment is none) stands, unless
//! it was withdrawn since; once the branch changes past it, it was about an older version,
//! and the review shows again. Every one is listed in the review's conversation.
const std = @import("std");
const publr = @import("../../publr/root.zig");

const Database = publr.Host.Database;

pub const statuses = [_][]const u8{ "approved", "needs_changes", "commented", "withdrawn" };

/// What a review may say, in bytes: a few pages of text.
pub const body_max: u32 = 20_000;

/// The conversation lists this many reviews, the newest.
pub const listed_max: u32 = 200;

pub const Row = struct {
    status: []const u8,
    /// The branch's newest write when it was said.
    seq: i64,
};

pub const Said = @import("../../publr/operations/merge.zig").Said;

/// The verdict that stands: the last said, comments left out; none once it was withdrawn.
pub fn of(connection: Database, arena: std.mem.Allocator, branch: []const u8) !?Row {
    std.debug.assert(branch.len > 0);

    var select = try connection.prepare(
        "SELECT status, seq FROM merge_reviews WHERE branch = ?1 " ++
            "AND status != 'commented' ORDER BY id DESC LIMIT 1",
        .{},
    );
    defer select.finalize();

    try select.bind_text(1, branch);

    if (!try select.step()) {
        return null;
    }

    const row = try select.read(Row, arena);

    if (std.mem.eql(u8, row.status, "withdrawn")) {
        return null;
    }

    return row;
}

/// Every review said, oldest first; the newest `listed_max`.
pub fn list(connection: Database, arena: std.mem.Allocator, branch: []const u8) ![]const Said {
    std.debug.assert(branch.len > 0);

    var select = try connection.prepare(
        "SELECT status, body, seq, at, by FROM (SELECT * FROM merge_reviews " ++
            "WHERE branch = ?1 ORDER BY id DESC LIMIT ?2) ORDER BY id",
        .{},
    );
    defer select.finalize();

    try select.bind_text(1, branch);
    try select.bind_int(2, listed_max);

    var found: std.ArrayList(Said) = .empty;

    while (try select.step()) {
        try found.append(arena, try select.read(Said, arena));
    }

    std.debug.assert(found.items.len <= listed_max);

    return found.items;
}

pub const Put = struct {
    status: []const u8,
    body: []const u8,
    /// The branch's newest write.
    seq: i64,
    now_ms: i64,
    by: ?[]const u8,
};

pub fn put(connection: Database, branch: []const u8, row: Put) !void {
    std.debug.assert(branch.len > 0);
    std.debug.assert(known(row.status));
    std.debug.assert(row.body.len <= body_max);

    var insert = try connection.prepare(
        "INSERT INTO merge_reviews (branch, status, body, seq, at, by) " ++
            "VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
        .{},
    );
    defer insert.finalize();

    try insert.bind_text(1, branch);
    try insert.bind_text(2, row.status);
    try insert.bind_text(3, row.body);
    try insert.bind_int(4, row.seq);
    try insert.bind_int(5, row.now_ms);
    try insert.bind_optional_text(6, row.by);
    try insert.exec();
}

pub fn known(status: []const u8) bool {
    std.debug.assert(status.len <= 1 << 24);

    for (statuses) |name| {
        if (std.mem.eql(u8, name, status)) {
            return true;
        }
    }

    return false;
}
