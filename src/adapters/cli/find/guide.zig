//! The guide's entries as `publr find` reads them: each `- **Title.**` item and each heading
//! with its first paragraph, and the words a last `Find:` line gives it.
const std = @import("std");
const find = @import("../find.zig");

const Document = find.Document;
const Error = find.Error;

/// The guide's entries: each `- **Title.**` item with the lines indented under it, and each
/// heading with the first paragraph after it. Code blocks never start one.
pub fn entries(
    arena: std.mem.Allocator,
    text: []const u8,
    list: *std.ArrayList(Document),
) Error!void {
    const Reading = enum { none, item, heading, paragraph };

    var lines = std.mem.splitScalar(u8, text, '\n');
    var reading: Reading = .none;
    var title: []const u8 = "";
    var start: usize = 0;
    var fenced = false;

    while (lines.next()) |line| {
        const begins = @intFromPtr(line.ptr) - @intFromPtr(text.ptr);
        const fence = std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "```");
        const inside = fenced;

        if (fence) fenced = !fenced;

        const indented = line.len > 0 and line[0] == ' ';
        const blank = std.mem.trim(u8, line, " ").len == 0;

        // What is being read ends here.
        switch (reading) {
            .item => if (!inside and !fence and !indented) {
                try add_entry(arena, list, title, text[start..begins]);
                reading = .none;
            },
            .paragraph => if (!inside and !fence and blank) {
                try add_entry(arena, list, title, text[start..begins]);
                reading = .none;
            },
            .heading => if (!blank) {
                start = begins;
                reading = .paragraph;
            },
            .none => {},
        }

        if (inside or fence or reading != .none) continue;

        if (std.mem.startsWith(u8, line, "- **")) {
            const close = std.mem.indexOfPos(u8, line, 4, "**") orelse continue;

            title = std.mem.trimEnd(u8, line[4..close], ".:");
            start = begins;
            reading = .item;
        } else if (std.mem.startsWith(u8, line, "#")) {
            title = std.mem.trim(u8, std.mem.trimStart(u8, line, "#"), " ");
            reading = .heading;
        }
    }

    if (reading == .item or reading == .paragraph) {
        try add_entry(arena, list, title, text[start..]);
    }
}

fn add_entry(
    arena: std.mem.Allocator,
    list: *std.ArrayList(Document),
    title: []const u8,
    body: []const u8,
) Error!void {
    const found = find_line(body);
    const trimmed = std.mem.trim(u8, found.text, " \n");

    if (title.len == 0 or trimmed.len == 0) {
        return;
    }

    var cut = trimmed;

    if (cut.len > find.entry_len_max) {
        const end = std.mem.indexOfScalarPos(u8, cut, find.entry_len_max, '\n') orelse cut.len;

        cut = cut[0..end];
    }

    try list.append(arena, .{
        .guide = title,
        .details = cut,
        .words = found.words,
    });
}

const find_label = "\n  Find: ";

/// An entry's last lines, from one starting `Find: <words>` to its end: the words `publr
/// find` matches it by, as an operation's `Find:` line; the text is what comes before them.
const Found = struct {
    text: []const u8,
    words: []const u8 = "",
};

fn find_line(body: []const u8) Found {
    std.debug.assert(find_label.len > 0);

    const at = std.mem.lastIndexOf(u8, body, find_label) orelse return .{
        .text = body,
    };
    const found: Found = .{
        .text = body[0 .. at + 1],
        .words = std.mem.trim(u8, body[at + find_label.len ..], " \n"),
    };

    std.debug.assert(found.text.len < body.len);

    return found;
}

test "a guide entry's `Find:` line gives its words and leaves its text" {
    const found = find_line("- **Currencies.** The site's currencies.\n  Find: euro, zloty\n");

    try std.testing.expectEqualStrings("euro, zloty", found.words);
    try std.testing.expectEqualStrings("- **Currencies.** The site's currencies.\n", found.text);
    try std.testing.expectEqualStrings("", find_line("- **Money.** Find: here").words);

    const wrapped = find_line("- **Pages.** Lists.\n  Find: homepage,\n  prices, photos\n");

    try std.testing.expectEqualStrings("homepage,\n  prices, photos", wrapped.words);
}
