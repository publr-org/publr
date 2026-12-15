//! `srcset` and `imagesrcset`: a list of image candidates, each an address and what it is
//! for (`/media/a.jpg 1x, /media/a@2x.jpg 2x`). Each address is written under the site's
//! base as `href` and `src` are (`address.prefix_of`), so a branch's preview loads them too.
const std = @import("std");

/// The value is read up to this many candidates; the rest is written as it is.
pub const candidates_max: u32 = 64;

/// Attributes whose value is a list of image candidates.
pub fn attribute(name: []const u8) bool {
    std.debug.assert(name.len > 0);

    return std.ascii.eqlIgnoreCase(name, "srcset") or std.ascii.eqlIgnoreCase(name, "imagesrcset");
}

/// One candidate: what comes before its address (a comma, spaces), the address, and what
/// follows it up to the next comma (its width or density).
pub const Candidate = struct {
    before: []const u8,
    url: []const u8,
    after: []const u8,
};

/// The candidates of `value`, in order; together they are all of it.
pub const Candidates = struct {
    value: []const u8,
    position: u32 = 0,
    count: u32 = 0,

    pub fn next(candidates: *Candidates) ?Candidate {
        std.debug.assert(candidates.position <= candidates.value.len);

        const value = candidates.value;
        const start = candidates.position;

        if (start == value.len) {
            return null;
        }

        // Past the limit the rest goes out unchanged, as what comes before nothing.
        if (candidates.count == candidates_max) {
            candidates.position = @intCast(value.len);
            return .{
                .before = value[start..],
                .url = "",
                .after = "",
            };
        }

        var url_start = start;

        while (url_start < value.len and (value[url_start] == ',' or is_space(value[url_start]))) {
            url_start += 1;
        }

        var url_end = url_start;

        while (url_end < value.len and !is_space(value[url_end])) {
            url_end += 1;
        }

        // An address ending in commas has no descriptor: the commas separate.
        while (url_end > url_start and value[url_end - 1] == ',') {
            url_end -= 1;
        }

        const after_end = std.mem.indexOfScalarPos(u8, value, url_end, ',') orelse value.len;
        candidates.position = @intCast(after_end);
        candidates.count += 1;

        std.debug.assert(candidates.position >= start);

        return .{
            .before = value[start..url_start],
            .url = value[url_start..url_end],
            .after = value[url_end..after_end],
        };
    }
};

pub fn candidates_of(value: []const u8) Candidates {
    std.debug.assert(value.len <= std.math.maxInt(u32));

    return .{
        .value = value,
    };
}

/// Whitespace as HTML reads it between candidates.
fn is_space(char: u8) bool {
    return char == ' ' or char == '\t' or char == '\n' or char == '\r' or char == '\x0c';
}

test "a srcset is read candidate by candidate, all of it kept" {
    const value = "/media/a.jpg 1x, /media/b.jpg 2x,https://cdn.test/c.jpg 3x";
    var each = candidates_of(value);
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(std.testing.allocator);

    const first = each.next().?;

    try std.testing.expectEqualStrings("", first.before);
    try std.testing.expectEqualStrings("/media/a.jpg", first.url);
    try std.testing.expectEqualStrings(" 1x", first.after);

    const second = each.next().?;

    try std.testing.expectEqualStrings(", ", second.before);
    try std.testing.expectEqualStrings("/media/b.jpg", second.url);

    const third = each.next().?;

    try std.testing.expectEqualStrings(",", third.before);
    try std.testing.expectEqualStrings("https://cdn.test/c.jpg", third.url);
    try std.testing.expect(each.next() == null);

    var again = candidates_of("/a.jpg,/b.jpg");

    while (again.next()) |candidate| {
        try joined.appendSlice(std.testing.allocator, candidate.before);
        try joined.appendSlice(std.testing.allocator, candidate.url);
        try joined.appendSlice(std.testing.allocator, candidate.after);
    }

    try std.testing.expectEqualStrings("/a.jpg,/b.jpg", joined.items);
    try std.testing.expect(attribute("srcSet") and attribute("imagesrcset"));
    try std.testing.expect(!attribute("data-srcset"));
}
