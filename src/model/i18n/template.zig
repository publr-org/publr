//! A gettext template (`.pot`): each marked message once, with the places it is written, as
//! translators' editors read it. Core's lists each place with its line; a plugin's
//! (`i18n/<plugin>.pot`) only the file, so moving a line leaves it current.
const std = @import("std");
const marks = @import("marks.zig");

const Message = marks.Message;

pub const Places = enum { lines, files };

pub const header =
    \\msgid ""
    \\msgstr ""
    \\"MIME-Version: 1.0\n"
    \\"Content-Type: text/plain; charset=UTF-8\n"
    \\"Content-Transfer-Encoding: 8bit\n"
    \\
    \\
;

pub fn write(out: *std.Io.Writer, messages: []const Message, places: Places) !void {
    try out.writeAll(header);

    for (messages, 0..) |message, index| {
        std.debug.assert(message.places.items.len > 0);

        // A template holds each message once, whichever domains share it.
        if (written_before(messages[0..index], message)) {
            continue;
        }

        for (message.places.items, 0..) |place, at| {
            const shown = if (places == .files) file_of(place) else place;

            if (places == .files and listed_before(message.places.items[0..at], shown)) {
                continue;
            }

            try out.print("#: {s}\n", .{shown});
        }

        if (message.context.len > 0) {
            try quoted(out, "msgctxt", message.context);
        }

        try quoted(out, "msgid", message.id);

        if (message.plural.len > 0) {
            try quoted(out, "msgid_plural", message.plural);
            try out.writeAll("msgstr[0] \"\"\nmsgstr[1] \"\"\n\n");
        } else {
            try out.writeAll("msgstr \"\"\n\n");
        }
    }
}

/// `ui/Orders.ptsx` of `ui/Orders.ptsx:12`.
fn file_of(place: []const u8) []const u8 {
    std.debug.assert(place.len > 0);

    const colon = std.mem.lastIndexOfScalar(u8, place, ':') orelse return place;

    return place[0..colon];
}

fn listed_before(earlier: []const []const u8, file: []const u8) bool {
    std.debug.assert(file.len > 0);

    for (earlier) |place| {
        if (std.mem.eql(u8, file_of(place), file)) {
            return true;
        }
    }

    return false;
}

fn written_before(earlier: []const Message, message: Message) bool {
    std.debug.assert(message.places.items.len > 0);

    for (earlier) |known| {
        const same_context = std.mem.eql(u8, known.context, message.context);

        if (same_context and std.mem.eql(u8, known.id, message.id)) {
            return true;
        }
    }

    return false;
}

fn quoted(out: *std.Io.Writer, keyword: []const u8, text: []const u8) !void {
    std.debug.assert(keyword.len > 0);

    try out.print("{s} \"", .{keyword});

    for (text) |char| {
        switch (char) {
            '"' => try out.writeAll("\\\""),
            '\\' => try out.writeAll("\\\\"),
            '\n' => try out.writeAll("\\n"),
            '\t' => try out.writeAll("\\t"),
            else => try out.writeByte(char),
        }
    }

    try out.writeAll("\"\n");
}

test "a plugin's template names each file once, without lines" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var messages: std.ArrayList(Message) = .empty;

    const view = "Publr.t(\"Save\")\nPublr.t(\"Save\")\n";

    try marks.scan(arena, "ui/Orders.ptsx", view, "", &messages);

    var out: std.Io.Writer.Allocating = .init(arena);

    try write(&out.writer, messages.items, .files);

    const text = out.written();

    try std.testing.expect(std.mem.indexOf(u8, text, "#: ui/Orders.ptsx\nmsgid \"Save\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, ":1") == null);
}
