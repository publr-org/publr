//! Callers' API dates and legacy items (`.agents/specs/versioning.md` section 10a).
//!
//! Every caller has the day of Publr's API it was written against: a plugin's and an app's
//! manifest `.api`, an outside caller's `Publr-Api` header or `--api`. A breaking change keeps
//! the item's name; the code as it was moves into `legacy_<YYYY_MM_DD>_<name>`, named by the
//! day of the change (an operation keeps its namespace: `money.legacy_2027_03_01_texts`). A
//! caller gets the earliest legacy item dated after its own day, or the current item.
//!
//! A host function that changes keeps its one name, which a module's imports are bound to:
//! its native asks `before(ctx.api, day)` and runs the old body for callers dated before it.
const std = @import("std");

pub const prefix = "legacy_";

/// `legacy_2027_03_01_`: the prefix, the day, the underscore after it.
const marker_len: u32 = prefix.len + "2027_03_01_".len;

/// What a legacy item's name says: the day of the change and the current item's name.
pub const Legacy = struct {
    /// `2027-03-01`.
    day: [10]u8,
    /// `money.texts`: the item a caller dated before `day` asks for by this name.
    base_namespace: []const u8,
    base_rest: []const u8,

    pub fn is_of(legacy: *const Legacy, name: []const u8) bool {
        std.debug.assert(legacy.base_rest.len > 0);

        if (legacy.base_namespace.len == 0) {
            return std.mem.eql(u8, name, legacy.base_rest);
        }

        return name.len == legacy.base_namespace.len + 1 + legacy.base_rest.len and
            std.mem.startsWith(u8, name, legacy.base_namespace) and
            name[legacy.base_namespace.len] == '.' and
            std.mem.endsWith(u8, name, legacy.base_rest);
    }
};

/// What `name` says when it is a legacy item's; null for any other name.
pub fn parse(name: []const u8) ?Legacy {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.');
    const last = if (dot) |at| name[at + 1 ..] else name;

    if (last.len <= marker_len or !std.mem.startsWith(u8, last, prefix)) {
        return null;
    }

    const stamp = last[prefix.len..][0..10];

    if (stamp[4] != '_' or stamp[7] != '_' or last[marker_len - 1] != '_') {
        return null;
    }

    var day: [10]u8 = stamp.*;

    day[4] = '-';
    day[7] = '-';

    if (!valid_day(&day)) {
        return null;
    }

    std.debug.assert(last.len > marker_len);

    return .{
        .day = day,
        .base_namespace = if (dot) |at| name[0..at] else "",
        .base_rest = last[marker_len..],
    };
}

/// Whether a caller dated `api` gets what was before the change made on `day`: its API is
/// older than the change. A caller with no date is on today's API.
pub fn before(api: []const u8, day: []const u8) bool {
    std.debug.assert(day.len == 10);

    return api.len > 0 and std.mem.order(u8, api, day) == .lt;
}

/// The name a caller dated `api` gets when it asks for `name`, out of the items `names`
/// holds: the earliest legacy item of `name` dated after `api`, else `name`.
pub fn routed(api: []const u8, name: []const u8, names: anytype) []const u8 {
    std.debug.assert(api.len == 0 or api.len == 10);

    var router: Router = .init(api, name);

    for (names) |candidate| {
        router.consider(candidate);
    }

    return router.result();
}

/// `routed`, a candidate at a time, for names that are not in one list.
pub const Router = struct {
    api: []const u8,
    name: []const u8,
    best: ?[]const u8 = null,
    best_day: [10]u8 = undefined,

    pub fn init(api: []const u8, name: []const u8) Router {
        std.debug.assert(name.len > 0);

        return .{
            .api = api,
            .name = name,
        };
    }

    pub fn consider(router: *Router, candidate: []const u8) void {
        std.debug.assert(candidate.len > 0);

        if (router.api.len == 0) {
            return;
        }

        const legacy = parse(candidate) orelse return;

        if (!legacy.is_of(router.name) or !before(router.api, &legacy.day)) {
            return;
        }

        if (router.best == null or std.mem.order(u8, &legacy.day, &router.best_day) == .lt) {
            router.best = candidate;
            router.best_day = legacy.day;
        }
    }

    pub fn result(router: *const Router) []const u8 {
        return router.best orelse router.name;
    }
};

/// Whether `text` is a day, `YYYY-MM-DD`, with a month and a day that exist.
pub fn valid_day(text: []const u8) bool {
    return @import("operation.zig").valid_day(text);
}

test "a legacy name says its day and the item it stands in for" {
    const legacy = parse("money.legacy_2027_03_01_texts").?;

    try std.testing.expectEqualStrings("2027-03-01", &legacy.day);
    try std.testing.expect(legacy.is_of("money.texts"));
    try std.testing.expect(!legacy.is_of("money.text"));
    try std.testing.expect(!legacy.is_of("orders.texts"));
    try std.testing.expect(parse("legacy_2027_03_01_publr_log").?.is_of("publr_log"));
    try std.testing.expectEqual(@as(?Legacy, null), parse("money.texts"));
    try std.testing.expectEqual(@as(?Legacy, null), parse("money.legacy_2027_13_01_texts"));
    try std.testing.expectEqual(@as(?Legacy, null), parse("money.legacy_2027_03_01"));
    try std.testing.expectEqual(@as(?Legacy, null), parse("money.legacy_texts"));
}

test "a caller gets the earliest legacy item dated after its own day, else the item" {
    const names = [_][]const u8{
        "money.sign",
        "money.legacy_2027_09_01_sign",
        "money.legacy_2027_03_01_sign",
        "orders.legacy_2027_03_01_sign",
    };

    try std.testing.expectEqualStrings(
        "money.legacy_2027_03_01_sign",
        routed("2026-12-10", "money.sign", names),
    );
    try std.testing.expectEqualStrings(
        "money.legacy_2027_09_01_sign",
        routed("2027-05-14", "money.sign", names),
    );
    try std.testing.expectEqualStrings("money.sign", routed("2027-10-02", "money.sign", names));
    // On the day of a change, a caller is already on it; with no date, on today's API.
    try std.testing.expectEqualStrings("money.sign", routed("2027-09-01", "money.sign", names));
    try std.testing.expectEqualStrings("money.sign", routed("", "money.sign", names));
}

test "a host function's native runs the old body for callers dated before its change" {
    try std.testing.expect(before("2027-01-04", "2027-03-01"));
    try std.testing.expect(!before("2027-03-01", "2027-03-01"));
    try std.testing.expect(!before("", "2027-03-01"));
}
