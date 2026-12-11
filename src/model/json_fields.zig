//! A top-level text field of a JSON object, read where the text lies: nothing is built in
//! between.
const std = @import("std");

pub const Error = error{ Invalid, OutOfMemory };

/// How deep a value kept or passed over may nest.
const nesting_bytes: u32 = 512;

/// The text field `name` at the top of `document`, a JSON object, read where it lies: null
/// when it has none, when the field is not text, or when the text is written with escapes
/// (an id, a type's handle and a name are written plain).
pub fn text_of(document: []const u8, name: []const u8) ?[]const u8 {
    std.debug.assert(name.len > 0);

    var nesting: [nesting_bytes]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&nesting);
    var scanner = std.json.Scanner.initCompleteInput(fixed.allocator(), document);

    if ((scanner.next() catch return null) != .object_begin) {
        return null;
    }

    while (true) {
        const field_name = switch (scanner.next() catch return null) {
            .string => |text| text,
            // A name written with escapes is none an operation's input has.
            .partial_string, .partial_string_escaped_1, .partial_string_escaped_2 => "",
            .partial_string_escaped_3, .partial_string_escaped_4 => "",
            else => return null,
        };

        if (field_name.len == 0) {
            skip_rest(&scanner) catch return null;
            scanner.skipValue() catch return null;
            continue;
        }

        if (!std.mem.eql(u8, field_name, name)) {
            scanner.skipValue() catch return null;
            continue;
        }

        return switch (scanner.next() catch return null) {
            .string => |text| text,
            else => null,
        };
    }
}

/// The rest of a text the scanner hands over in parts.
fn skip_rest(scanner: *std.json.Scanner) !void {
    std.debug.assert(scanner.cursor <= scanner.input.len);

    while (true) {
        switch (try scanner.next()) {
            .string => return,
            .partial_string, .partial_string_escaped_1, .partial_string_escaped_2 => {},
            .partial_string_escaped_3, .partial_string_escaped_4 => {},
            else => return error.SyntaxError,
        }
    }
}

fn index_of(fields: []const []const u8, name: []const u8) ?u32 {
    std.debug.assert(fields.len <= 64);

    for (fields, 0..) |wanted, index| {
        if (std.mem.eql(u8, wanted, name)) {
            return @intCast(index);
        }
    }

    return null;
}

test "a top-level text field is read where it lies" {
    const input = "{\"document\":{\"kind\":\"inner\"},\"kind\":\"visit\",\"plugin\":null}";

    try std.testing.expectEqualStrings("visit", text_of(input, "kind").?);
    try std.testing.expectEqual(@as(?[]const u8, null), text_of(input, "plugin"));
    try std.testing.expectEqual(@as(?[]const u8, null), text_of(input, "type"));
    try std.testing.expectEqual(@as(?[]const u8, null), text_of("[1]", "kind"));
    try std.testing.expectEqual(@as(?[]const u8, null), text_of("{\"kind\":", "kind"));
    try std.testing.expectEqualStrings("b", text_of("{\"a\\n\":1,\"kind\":\"b\"}", "kind").?);
}
