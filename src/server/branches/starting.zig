//! Copies whose servers this server started for a request and that do not answer yet: the
//! request waits without the loop waiting (`forward.zig` asks again in a moment), and the
//! next look finds the copy answering, still starting, or past `process.start_wait_ms`.
const std = @import("std");
const place = @import("place.zig");

/// Copies starting at once; one more takes the place of the one started longest ago.
pub const starting_max: u32 = 8;

pub const Starting = struct {
    name: [place.name_len_max]u8 = undefined,
    name_len: u32 = 0,
    since_ms: i64 = 0,
    /// Asked to stop first (an older build, or serving at no path): started once it has.
    stopping: bool = false,
};

pub const Table = [starting_max]Starting;

/// The copy `name`, if it is starting (or stopping to start again).
pub fn of(table: *const Table, name: []const u8) ?Starting {
    std.debug.assert(name.len <= place.name_len_max);
    std.debug.assert(table.len == starting_max);

    const at = find(table, name) orelse return null;

    return table[at];
}

/// When the copy `name` was started, if it is starting.
pub fn since(table: *const Table, name: []const u8) ?i64 {
    std.debug.assert(name.len <= place.name_len_max);
    std.debug.assert(table.len == starting_max);

    const at = find(table, name) orelse return null;

    return table[at].since_ms;
}

/// The copy `name` started at `now_ms`, or asked to stop then (`stopping`).
pub fn mark(table: *Table, name: []const u8, now_ms: i64, stopping: bool) void {
    std.debug.assert(name.len > 0 and name.len <= place.name_len_max);
    std.debug.assert(now_ms > 0);

    var at: u32 = 0;

    for (table, 0..) |entry, index| {
        if (entry.name_len == 0 or entry.since_ms < table[at].since_ms) {
            at = @intCast(index);
        }

        if (entry.name_len == 0) {
            break;
        }
    }

    table[at] = .{
        .name_len = @intCast(name.len),
        .since_ms = now_ms,
        .stopping = stopping,
    };
    @memcpy(table[at].name[0..name.len], name);
}

/// The copy `name` answers, or will not: it is no longer starting.
pub fn clear(table: *Table, name: []const u8) void {
    std.debug.assert(name.len <= place.name_len_max);
    std.debug.assert(table.len == starting_max);

    const at = find(table, name) orelse return;

    table[at] = .{};
}

/// When the longest stopping copy but `except` was asked to stop; null when none is.
pub fn stopping_since(table: *const Table, except: []const u8) ?i64 {
    std.debug.assert(except.len <= place.name_len_max);
    std.debug.assert(table.len == starting_max);

    var oldest: ?i64 = null;

    for (table) |*one| {
        const other = !std.mem.eql(u8, one.name[0..one.name_len], except);

        if (one.name_len > 0 and one.stopping and other) {
            oldest = if (oldest) |seen| @min(seen, one.since_ms) else one.since_ms;
        }
    }

    return oldest;
}
fn find(table: *const Table, name: []const u8) ?u32 {
    std.debug.assert(table.len == starting_max);

    for (table, 0..) |*entry, index| {
        if (entry.name_len > 0 and std.mem.eql(u8, entry.name[0..entry.name_len], name)) {
            return @intCast(index);
        }
    }

    return null;
}

test "a copy marked starting is found until cleared, and a full table drops its oldest" {
    var table: Table = @splat(.{});

    mark(&table, "one", 10, false);
    try std.testing.expectEqual(@as(?i64, 10), since(&table, "one"));
    try std.testing.expectEqual(@as(?i64, null), since(&table, "two"));

    clear(&table, "one");
    try std.testing.expectEqual(@as(?i64, null), since(&table, "one"));

    var names: [starting_max + 1][2]u8 = undefined;

    for (&names, 0..) |*name, index| {
        name.* = .{ 'a', @intCast('a' + index) };
        mark(&table, name, @intCast(100 + index), true);
    }

    try std.testing.expectEqual(@as(?i64, null), since(&table, &names[0]));
    try std.testing.expectEqual(@as(?i64, 108), since(&table, &names[starting_max]));
}

test "copies asked to stop for room are counted, the one starting left out" {
    var table: Table = @splat(.{});

    try std.testing.expectEqual(@as(?i64, null), stopping_since(&table, "new"));

    mark(&table, "old", 20, true);
    mark(&table, "older", 10, true);
    mark(&table, "new", 5, true);
    mark(&table, "plain", 1, false);

    try std.testing.expectEqual(@as(?i64, 10), stopping_since(&table, "new"));

    clear(&table, "older");

    try std.testing.expectEqual(@as(?i64, 20), stopping_since(&table, "new"));
}
