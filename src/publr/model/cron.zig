//! A cron schedule, `minute hour day month weekday` (`0 3 * * *` is every day at 03:00), read
//! on a clock with no zone: the caller turns the site's time into it and back. Each field is
//! `*`, a number, a range `a-b`, a step `*/n` or `a-b/n`, or a list of those (`0,30`). The
//! weekday is 0 to 7, Sunday 0 or 7. When both the day and the weekday are given, a day
//! matching either runs, as cron has it.
const std = @import("std");
const calendar = @import("calendar.zig");

const minute_ms: i64 = 60 * 1000;
const hour_ms: i64 = 60 * minute_ms;
const day_ms: i64 = 24 * hour_ms;
/// How far ahead the next moment is looked for: past any 29 February.
const days_ahead_max: u32 = 8 * 366;

/// The longest schedule text.
pub const text_len_max: u32 = 120;

pub const Cron = struct {
    /// Bit n set: minute n runs.
    minutes: u64,
    hours: u32,
    /// Bit n set: day n of the month (1 to 31).
    days: u32,
    /// Bit n set: month n (1 to 12).
    months: u16,
    /// Bit n set: weekday n, Sunday 0.
    weekdays: u8,
    /// The day field was `*`: only the weekday decides.
    any_day: bool,
    /// The weekday field was `*`: only the day decides.
    any_weekday: bool,

    /// The first moment after `local_ms` it runs, on the same zoneless clock; null when none
    /// comes within eight years (`0 0 30 2 *`).
    pub fn next_after(cron: Cron, local_ms: i64) ?i64 {
        std.debug.assert(local_ms >= 0);
        std.debug.assert(cron.minutes != 0 and cron.hours != 0);

        var day = @divFloor(local_ms, day_ms);
        var from = @divFloor(local_ms - day * day_ms, minute_ms) + 1;
        var looked: u32 = 0;

        while (looked <= days_ahead_max) : (looked += 1) {
            if (cron.runs_on(day)) {
                if (cron.first_from(from)) |minute_of_day| {
                    return day * day_ms + minute_of_day * minute_ms;
                }
            }

            day += 1;
            from = 0;
        }

        return null;
    }

    fn runs_on(cron: Cron, day: i64) bool {
        std.debug.assert(day >= 0);

        const date = calendar.date_of(day);
        // 1970-01-01 was a Thursday.
        const weekday: u3 = @intCast(@mod(day + 4, 7));

        if (cron.months & (@as(u16, 1) << @intCast(date.month)) == 0) {
            return false;
        }

        const by_day = cron.days & (@as(u32, 1) << @intCast(date.day)) != 0;
        const by_weekday = cron.weekdays & (@as(u8, 1) << weekday) != 0;

        if (cron.any_day) {
            return by_weekday;
        }

        if (cron.any_weekday) {
            return by_day;
        }

        return by_day or by_weekday;
    }

    /// The first minute of the day, from `from` on, it runs at.
    fn first_from(cron: Cron, from: i64) ?i64 {
        std.debug.assert(from >= 0 and from <= 24 * 60);

        var minute_of_day = from;

        while (minute_of_day < 24 * 60) : (minute_of_day += 1) {
            const hour: u5 = @intCast(@divFloor(minute_of_day, 60));
            const minute: u6 = @intCast(@mod(minute_of_day, 60));

            if (cron.hours & (@as(u32, 1) << hour) == 0) {
                minute_of_day = (@as(i64, hour) + 1) * 60 - 1;
                continue;
            }

            if (cron.minutes & (@as(u64, 1) << minute) != 0) {
                return minute_of_day;
            }
        }

        return null;
    }
};

pub const Problem = error{Invalid};

/// `text` read as a schedule; usable at build time too, so a job's `.schedule` that does not
/// read fails the build.
pub fn parse(text: []const u8) Problem!Cron {
    if (text.len == 0 or text.len > text_len_max) {
        return error.Invalid;
    }

    std.debug.assert(text.len <= text_len_max);

    var fields = std.mem.tokenizeScalar(u8, text, ' ');
    var parts: [5][]const u8 = undefined;
    var count: u32 = 0;

    while (fields.next()) |field| {
        if (count == 5) {
            return error.Invalid;
        }

        parts[count] = field;
        count += 1;
    }

    if (count != 5) {
        return error.Invalid;
    }

    var weekdays: u64 = try field_of(parts[4], 0, 7);

    // Sunday is 0 or 7.
    if (weekdays & (1 << 7) != 0) {
        weekdays = (weekdays | 1) & 0x7f;
    }

    return .{
        .minutes = try field_of(parts[0], 0, 59),
        .hours = @intCast(try field_of(parts[1], 0, 23)),
        .days = @intCast(try field_of(parts[2], 1, 31)),
        .months = @intCast(try field_of(parts[3], 1, 12)),
        .weekdays = @intCast(weekdays),
        .any_day = std.mem.eql(u8, parts[2], "*"),
        .any_weekday = std.mem.eql(u8, parts[4], "*"),
    };
}

/// One field's values as bits, each within `low` to `high`.
fn field_of(text: []const u8, low: u6, high: u6) Problem!u64 {
    std.debug.assert(low <= high and high < 64);

    if (text.len == 0) {
        return error.Invalid;
    }

    var bits: u64 = 0;
    var items = std.mem.splitScalar(u8, text, ',');

    while (items.next()) |item| {
        const slash = std.mem.indexOfScalar(u8, item, '/');
        const span = if (slash) |at| item[0..at] else item;
        const step: u64 = if (slash) |at| try number_of(item[at + 1 ..], 1, 59) else 1;
        var first: u64 = low;
        var last: u64 = high;

        if (!std.mem.eql(u8, span, "*")) {
            if (std.mem.indexOfScalar(u8, span, '-')) |dash| {
                first = try number_of(span[0..dash], low, high);
                last = try number_of(span[dash + 1 ..], low, high);
            } else {
                first = try number_of(span, low, high);
                // `5/15` is 5, 20, 35, 50.
                last = if (slash != null) high else first;
            }
        }

        if (first > last) {
            return error.Invalid;
        }

        var value = first;

        while (value <= last) : (value += step) {
            bits |= @as(u64, 1) << @intCast(value);
        }
    }

    std.debug.assert(bits != 0);

    return bits;
}

fn number_of(text: []const u8, low: u64, high: u64) Problem!u64 {
    std.debug.assert(low <= high);

    if (text.len == 0 or text.len > 2) {
        return error.Invalid;
    }

    // Dropped error: anything but a number is a schedule that does not read.
    const value = std.fmt.parseInt(u64, text, 10) catch return error.Invalid;

    if (value < low or value > high) {
        return error.Invalid;
    }

    return value;
}

test "a schedule's next moment" {
    // 2026-10-19 10:30, a Monday.
    const now: i64 = 1_792_405_800_000;

    const nightly = try parse("0 3 * * *");
    try std.testing.expectEqual(now + 16 * hour_ms + 30 * minute_ms, nightly.next_after(now).?);

    const quarter = try parse("*/15 * * * *");
    try std.testing.expectEqual(now + 15 * minute_ms, quarter.next_after(now).?);

    const at_quarter_past = try parse("15 * * * *");
    try std.testing.expectEqual(now + 45 * minute_ms, at_quarter_past.next_after(now).?);

    // Mondays at 08:00: today's has gone, next Monday's.
    const mondays = try parse("0 8 * * 1");
    const next_monday = now + 7 * day_ms - 2 * hour_ms - 30 * minute_ms;
    try std.testing.expectEqual(next_monday, mondays.next_after(now).?);

    // Sundays as 7.
    const sundays = try parse("0 0 * * 7");
    const next_sunday = now + 6 * day_ms - 10 * hour_ms - 30 * minute_ms;
    try std.testing.expectEqual(next_sunday, sundays.next_after(now).?);

    // Quarterly: 1 January, April, July, October at midnight; next is 1 January 2027.
    const quarterly = try parse("0 0 1 1,4,7,10 *");
    const next = quarterly.next_after(now).?;
    try std.testing.expectEqual(calendar.Date{
        .year = 2027,
        .month = 1,
        .day = 1,
    }, calendar.date_of(@divFloor(next, day_ms)));

    try std.testing.expectEqual(null, (try parse("0 0 30 2 *")).next_after(now));
}

test "a schedule that does not read" {
    const wrong = [_][]const u8{
        "",            "* * * *",     "* * * * * *", "60 * * * *",
        "* 24 * * *",  "* * 0 * *",   "* * * 13 *",  "* * * * 8",
        "5-1 * * * *", "*/0 * * * *", "a * * * *",   "1,,2 * * * *",
    };

    for (wrong) |text| {
        try std.testing.expectError(error.Invalid, parse(text));
    }

    _ = comptime parse("0 3 * * 1-5") catch unreachable;
}
