//! A moment written on a zone's clock by a pattern: `YYYY-MM-DD HH:mm` is `2026-12-10 14:05`.
//! Pure: the caller gives the zone's offset at that moment and the month and weekday names in
//! the page's language.
const std = @import("std");
const calendar = @import("../publr/model/calendar.zig");

pub const format_len_max: u32 = 64;
/// A pattern that names none: the date and the time to the minute.
pub const format_default = "YYYY-MM-DD HH:mm";

const day_ms: i64 = 24 * 60 * 60 * 1000;
const minute_ms: i64 = 60 * 1000;
/// The widest number a token writes: a year with its sign.
const number_len_max: u32 = 16;

pub const Error = error{ FormatTooLong, OutOfMemory };

/// The names a pattern writes, the page's language's: January first, Sunday first.
pub const Names = struct {
    months: [12][]const u8,
    months_short: [12][]const u8,
    weekdays: [7][]const u8,
    weekdays_short: [7][]const u8,
};

pub const english: Names = .{
    .months = .{
        "January", "February", "March",     "April",   "May",      "June",
        "July",    "August",   "September", "October", "November", "December",
    },
    .months_short = .{
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    },
    .weekdays = .{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" },
    .weekdays_short = .{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" },
};

const Token = enum {
    year,
    year_short,
    month_name,
    month_name_short,
    month_padded,
    month,
    day_padded,
    day,
    weekday_name,
    weekday_name_short,
    hour_padded,
    hour,
    hour_twelve_padded,
    hour_twelve,
    minute,
    second,
    meridiem,
    meridiem_lower,
    offset,
};

/// Longest first, so `MMMM` is never read as `MM` twice.
const tokens = [_]struct {
    text: []const u8,
    token: Token,
}{
    .{
        .text = "YYYY",
        .token = .year,
    },
    .{
        .text = "MMMM",
        .token = .month_name,
    },
    .{
        .text = "dddd",
        .token = .weekday_name,
    },
    .{
        .text = "MMM",
        .token = .month_name_short,
    },
    .{
        .text = "ddd",
        .token = .weekday_name_short,
    },
    .{
        .text = "YY",
        .token = .year_short,
    },
    .{
        .text = "MM",
        .token = .month_padded,
    },
    .{
        .text = "DD",
        .token = .day_padded,
    },
    .{
        .text = "HH",
        .token = .hour_padded,
    },
    .{
        .text = "hh",
        .token = .hour_twelve_padded,
    },
    .{
        .text = "mm",
        .token = .minute,
    },
    .{
        .text = "ss",
        .token = .second,
    },
    .{
        .text = "M",
        .token = .month,
    },
    .{
        .text = "D",
        .token = .day,
    },
    .{
        .text = "H",
        .token = .hour,
    },
    .{
        .text = "h",
        .token = .hour_twelve,
    },
    .{
        .text = "A",
        .token = .meridiem,
    },
    .{
        .text = "a",
        .token = .meridiem_lower,
    },
    .{
        .text = "Z",
        .token = .offset,
    },
};

/// The parts of a moment on a clock `offset_ms` ahead of UTC.
const Moment = struct {
    date: calendar.Date,
    /// 0 is Sunday.
    weekday: u8,
    hour: u8,
    minute: u8,
    second: u8,
    offset_ms: i64,

    fn of(utc_ms: i64, offset_ms: i64) Moment {
        std.debug.assert(@abs(offset_ms) < day_ms);
        std.debug.assert(@abs(utc_ms) < (1 << 60));

        const local_ms = utc_ms + offset_ms;
        const days = @divFloor(local_ms, day_ms);
        const time_ms = @mod(local_ms, day_ms);

        return .{
            .date = calendar.date_of(days),
            .weekday = @intCast(@mod(days + 4, 7)),
            .hour = @intCast(@divFloor(time_ms, 60 * minute_ms)),
            .minute = @intCast(@mod(@divFloor(time_ms, minute_ms), 60)),
            .second = @intCast(@mod(@divFloor(time_ms, 1000), 60)),
            .offset_ms = offset_ms,
        };
    }
};

/// Whether `format` writes a month's or a weekday's name, so the caller looks them up only
/// when it does.
pub fn uses_names(format: []const u8) bool {
    std.debug.assert(format.len <= format_len_max);
    std.debug.assert(tokens.len > 0);

    return std.mem.indexOf(u8, format, "MMM") != null or
        std.mem.indexOf(u8, format, "ddd") != null;
}

/// `utc_ms` on a clock `offset_ms` ahead of UTC, written by `format` (empty: the default).
/// Text in `[brackets]` is written as it is; any other character not part of a token too.
pub fn write(
    arena: std.mem.Allocator,
    format: []const u8,
    utc_ms: i64,
    offset_ms: i64,
    names: *const Names,
) Error![]const u8 {
    std.debug.assert(@abs(offset_ms) < day_ms);
    std.debug.assert(names.months[0].len > 0);

    const pattern = if (format.len == 0) format_default else format;

    if (pattern.len > format_len_max) {
        return error.FormatTooLong;
    }

    const moment = Moment.of(utc_ms, offset_ms);
    var out: std.ArrayList(u8) = .empty;
    var index: u32 = 0;

    while (index < pattern.len) {
        const rest = pattern[index..];

        if (rest[0] == '[') {
            const close = std.mem.indexOfScalar(u8, rest, ']') orelse rest.len;

            try out.appendSlice(arena, rest[1..close]);
            index += @intCast(@min(close + 1, rest.len));
            continue;
        }

        if (token_at(rest)) |found| {
            try write_token(arena, &out, found.token, moment, names);
            index += @intCast(found.text.len);
            continue;
        }

        try out.append(arena, rest[0]);
        index += 1;
    }

    std.debug.assert(index == pattern.len);

    return out.items;
}

fn token_at(rest: []const u8) ?@TypeOf(tokens[0]) {
    std.debug.assert(rest.len > 0);
    std.debug.assert(tokens[0].text.len >= tokens[tokens.len - 1].text.len);

    for (tokens) |candidate| {
        if (std.mem.startsWith(u8, rest, candidate.text)) {
            return candidate;
        }
    }

    return null;
}

fn write_token(
    arena: std.mem.Allocator,
    out: *std.ArrayList(u8),
    token: Token,
    moment: Moment,
    names: *const Names,
) Error!void {
    std.debug.assert(moment.date.month >= 1 and moment.date.month <= 12);
    std.debug.assert(moment.weekday < 7);

    const month_index = moment.date.month - 1;
    const twelve = if (moment.hour % 12 == 0) 12 else moment.hour % 12;
    var buffer: [number_len_max]u8 = undefined;
    const text: []const u8 = switch (token) {
        .year => year_text(&buffer, moment.date.year),
        .year_short => number(&buffer, "{d:0>2}", @as(u32, @intCast(@mod(moment.date.year, 100)))),
        .month_name => names.months[month_index],
        .month_name_short => names.months_short[month_index],
        .month_padded => number(&buffer, "{d:0>2}", moment.date.month),
        .month => number(&buffer, "{d}", moment.date.month),
        .day_padded => number(&buffer, "{d:0>2}", moment.date.day),
        .day => number(&buffer, "{d}", moment.date.day),
        .weekday_name => names.weekdays[moment.weekday],
        .weekday_name_short => names.weekdays_short[moment.weekday],
        .hour_padded => number(&buffer, "{d:0>2}", moment.hour),
        .hour => number(&buffer, "{d}", moment.hour),
        .hour_twelve_padded => number(&buffer, "{d:0>2}", twelve),
        .hour_twelve => number(&buffer, "{d}", twelve),
        .minute => number(&buffer, "{d:0>2}", moment.minute),
        .second => number(&buffer, "{d:0>2}", moment.second),
        .meridiem => if (moment.hour < 12) "AM" else "PM",
        .meridiem_lower => if (moment.hour < 12) "am" else "pm",
        .offset => offset_text(&buffer, moment.offset_ms),
    };

    try out.appendSlice(arena, text);
}

fn number(buffer: *[number_len_max]u8, comptime format: []const u8, value: anytype) []const u8 {
    std.debug.assert(format.len > 0);
    std.debug.assert(buffer.len == number_len_max);

    // Dropped error: a year of a moment JavaScript can hold has at most 6 digits and a sign.
    return std.fmt.bufPrint(buffer, format, .{value}) catch unreachable;
}

/// `2026`, `0476`; a year before the first, `-44`.
fn year_text(buffer: *[number_len_max]u8, year: i32) []const u8 {
    std.debug.assert(buffer.len == number_len_max);
    std.debug.assert(@abs(year) < 1_000_000);

    if (year < 0) {
        return number(buffer, "{d}", year);
    }

    return number(buffer, "{d:0>4}", @as(u32, @intCast(year)));
}

/// `+01:00`, `-03:30`, `+00:00`.
fn offset_text(buffer: *[number_len_max]u8, offset_ms: i64) []const u8 {
    std.debug.assert(@abs(offset_ms) < day_ms);
    std.debug.assert(buffer.len >= 6);

    const sign: u8 = if (offset_ms < 0) '-' else '+';
    const minutes: u64 = @divFloor(@abs(offset_ms), @as(u64, minute_ms));
    const format = "{c}{d:0>2}:{d:0>2}";

    // Dropped error: six characters always fit.
    return std.fmt.bufPrint(buffer, format, .{ sign, minutes / 60, minutes % 60 }) catch
        unreachable;
}

const testing = std.testing;

fn written(format: []const u8, utc_ms: i64, offset_ms: i64) ![]const u8 {
    std.debug.assert(format.len > 0);
    std.debug.assert(@abs(offset_ms) < day_ms);

    return write(testing.allocator, format, utc_ms, offset_ms, &english);
}

test "the default pattern writes the date and the minute on the zone's clock" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // 2026-12-10 13:05:09 UTC, an hour ahead in Warsaw's winter.
    const moment_ms: i64 = 1_796_907_909_000;

    try testing.expectEqualStrings(
        "2026-12-10 14:05",
        try write(arena, "", moment_ms, 60 * minute_ms, &english),
    );
    try testing.expectEqualStrings(
        "Thursday 10 December 2026, 2.05.09 PM +01:00",
        try write(arena, "dddd D MMMM YYYY, h.mm.ss A Z", moment_ms, 60 * minute_ms, &english),
    );
    try testing.expectEqualStrings(
        "Thu, Dec 10 '26 at 01:05 pm",
        try write(arena, "ddd, MMM D 'YY [at] hh:mm a", moment_ms, 0, &english),
    );
}

test "a clock behind UTC can fall on the day before" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // 2026-12-10 02:30 UTC is 2026-12-09 23:00 in Newfoundland (-03:30).
    const moment_ms: i64 = 1_796_869_800_000;
    const behind_ms: i64 = -(3 * 60 + 30) * minute_ms;

    try testing.expectEqualStrings(
        "Wed 2026-12-09 23:00 -03:30",
        try write(arena, "ddd YYYY-MM-DD HH:mm Z", moment_ms, behind_ms, &english),
    );
    try testing.expectEqualStrings(
        "12 AM",
        try write(arena, "h A", 0, 0, &english),
    );
}

test "brackets keep their text, an unclosed one runs to the end" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const kept = try write(arena, "[YYYY is] YYYY", 0, 0, &english);

    try testing.expectEqualStrings("YYYY is 1970", kept);
    try testing.expectEqualStrings("1970 DD", try write(arena, "YYYY [DD", 0, 0, &english));
    try testing.expectEqualStrings("", try write(arena, "[]", 0, 0, &english));
}

test "a moment before 1970 is written too" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings(
        "1969-12-31 23:59:59 Wed",
        try write(arena, "YYYY-MM-DD HH:mm:ss ddd", -1000, 0, &english),
    );
}

test "a pattern past the limit is refused, and names are looked up only when written" {
    const long: [format_len_max + 1]u8 = @splat('Y');

    try testing.expectError(error.FormatTooLong, written(&long, 0, 0));
    try testing.expect(uses_names("D MMM"));
    try testing.expect(uses_names("dddd"));
    try testing.expect(!uses_names("YYYY-MM-DD HH:mm"));
}
