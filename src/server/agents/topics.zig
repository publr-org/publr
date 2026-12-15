//! The guide's topics: each `##` and `###` heading of `docs/agents.md` is one, named by its
//! words (`selling-orders-and-money`). `publr agents <topic>` prints one alone, found by its
//! name or any word of it (`publr agents selling`); `publr agents topics` lists them all.
const std = @import("std");

pub const topics_max: u32 = 128;
pub const name_len_max: u32 = 96;
const lines_max: u32 = 1 << 20;

pub const Topic = struct {
    /// 2 for a `##` heading, 3 for `###`.
    level: u8,
    /// The heading's words, after the hashes.
    heading: []const u8,
    /// The topic's text, its heading first, up to the next heading of its level or above.
    text: []const u8,
};

pub const Topics = struct {
    items: [topics_max]Topic = undefined,
    count: u32 = 0,

    pub fn slice(topics: *const Topics) []const Topic {
        std.debug.assert(topics.count <= topics_max);
        return topics.items[0..topics.count];
    }
};

/// Every topic of `guide`, in order. Lines inside a code block are never headings; past
/// `topics_max` headings the last topic runs to the end.
pub fn all(guide: []const u8) Topics {
    std.debug.assert(guide.len > 0);

    var topics: Topics = .{};
    var starts: [topics_max]u32 = undefined;
    var offset: u32 = 0;
    var in_code = false;
    var lines = std.mem.splitScalar(u8, guide, '\n');
    var line_count: u32 = 0;

    while (lines.next()) |line| : (line_count += 1) {
        std.debug.assert(line_count < lines_max);
        defer offset += @intCast(line.len + 1);

        if (std.mem.startsWith(u8, line, "```")) {
            in_code = !in_code;
            continue;
        }

        const level: u8 = if (std.mem.startsWith(u8, line, "## "))
            2
        else if (std.mem.startsWith(u8, line, "### "))
            3
        else
            continue;

        const heading = std.mem.trim(u8, line[level + 1 ..], " \r");

        if (in_code or topics.count == topics_max or heading.len == 0) {
            continue;
        }

        starts[topics.count] = offset;
        topics.items[topics.count] = .{
            .level = level,
            .heading = heading,
            .text = "",
        };
        topics.count += 1;
    }

    for (topics.items[0..topics.count], 0..) |*topic, index| {
        var end: u32 = @intCast(guide.len);

        const later = topics.items[index + 1 .. topics.count];

        for (later, starts[index + 1 .. topics.count]) |next, start| {
            if (next.level <= topic.level) {
                end = start;
                break;
            }
        }

        topic.text = std.mem.trimEnd(u8, guide[starts[index]..end], "\n");
    }

    std.debug.assert(topics.count <= topics_max);

    return topics;
}

/// `heading` as a topic's name: lowercase letters and digits, every other run one hyphen.
pub fn name_of(heading: []const u8, buffer: *[name_len_max]u8) []const u8 {
    std.debug.assert(heading.len > 0);

    var len: u32 = 0;
    var gap = false;

    for (heading) |char| {
        if (len + 2 > name_len_max) {
            break;
        }

        if (std.ascii.isAlphanumeric(char)) {
            if (gap and len > 0) {
                buffer[len] = '-';
                len += 1;
            }

            buffer[len] = std.ascii.toLower(char);
            len += 1;
            gap = false;
        } else {
            gap = true;
        }
    }

    std.debug.assert(len <= name_len_max);

    return buffer[0..len];
}

/// Whether `wanted` (a name already) begins one of the words of `name`, or is all of it.
fn fits(name: []const u8, wanted: []const u8) bool {
    std.debug.assert(wanted.len > 0);

    var start: u32 = 0;

    while (start < name.len) {
        if (std.mem.startsWith(u8, name[start..], wanted)) {
            return true;
        }

        const hyphen = std.mem.indexOfScalarPos(u8, name, start, '-') orelse return false;

        start = @intCast(hyphen + 1);
    }

    return false;
}

/// The topics `wanted` names: the one whose name it is, else every one with a word it begins.
pub fn find(topics: *const Topics, wanted: []const u8, found: *[topics_max]u32) []const u32 {
    std.debug.assert(wanted.len > 0);

    var wanted_buffer: [name_len_max]u8 = undefined;
    const wanted_name = name_of(wanted, &wanted_buffer);
    var count: u32 = 0;

    if (wanted_name.len == 0) {
        return found[0..0];
    }

    for (topics.slice(), 0..) |topic, index| {
        var buffer: [name_len_max]u8 = undefined;
        const name = name_of(topic.heading, &buffer);

        if (std.mem.eql(u8, name, wanted_name)) {
            found[0] = @intCast(index);
            return found[0..1];
        }

        if (fits(name, wanted_name)) {
            found[count] = @intCast(index);
            count += 1;
        }
    }

    std.debug.assert(count <= topics.count);

    return found[0..count];
}

/// Every topic, one line each: its name and length, a `###` one under its `##`.
pub fn list(out: *std.Io.Writer, topics: *const Topics) !void {
    std.debug.assert(topics.count > 0);

    try out.writeAll("The guide's topics. `publr agents <topic>` prints one: its name, " ++
        "or a word of it (`publr agents selling`). `publr agents` prints the whole guide; " ++
        "`publr find \"<task, in English>\"` names the parts that fit a task.\n\n");

    for (topics.slice()) |topic| {
        var buffer: [name_len_max]u8 = undefined;
        const name = name_of(topic.heading, &buffer);
        const indent: []const u8 = if (topic.level == 3) "    " else "  ";
        const lines = std.mem.count(u8, topic.text, "\n") + 1;

        try out.print("{s}{s}", .{ indent, name });
        try out.splatByteAll(' ', 44 -| (indent.len + name.len) + 1);
        try out.print("{d:>4} lines\n", .{lines});
    }
}

test "every heading is a topic, running to the next of its level or above" {
    const guide =
        \\# Guide
        \\
        \\## Start
        \\Do this.
        \\```sh
        \\## not a heading
        \\```
        \\## Selling: orders and money
        \\Orders.
        \\### Sell something: an item type
        \\Items.
        \\## Feedback
        \\Tell us.
    ;
    const topics = all(guide);

    try std.testing.expectEqual(@as(u32, 4), topics.count);
    try std.testing.expectEqualStrings("Start", topics.items[0].heading);
    try std.testing.expect(std.mem.indexOf(u8, topics.items[0].text, "not a heading") != null);
    try std.testing.expect(std.mem.endsWith(u8, topics.items[1].text, "Items."));

    const item = "### Sell something: an item type\nItems.";

    try std.testing.expectEqualStrings(item, topics.items[2].text);
    try std.testing.expectEqualStrings("## Feedback\nTell us.", topics.items[3].text);

    var found: [topics_max]u32 = undefined;

    try std.testing.expectEqualSlices(u32, &.{0}, find(&topics, "start", &found));
    try std.testing.expectEqualSlices(u32, &.{ 1, 2 }, find(&topics, "sell", &found));

    const heading = find(&topics, "Selling: orders and money", &found);

    try std.testing.expectEqualSlices(u32, &.{1}, heading);
    try std.testing.expectEqualSlices(u32, &.{1}, find(&topics, "orders", &found));
    try std.testing.expectEqual(@as(usize, 0), find(&topics, "nothing", &found).len);
    try std.testing.expectEqual(@as(usize, 0), find(&topics, "--", &found).len);
}
