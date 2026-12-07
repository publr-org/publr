//! Help text wrapped to a width: a long field type or doc broken at spaces.
const std = @import("std");

pub const Error = error{WriteFailed};

/// A text, at most, that one call wraps.
const text_len_max: u32 = 64 << 10;

/// Where a field's type or doc wraps, and how far its later lines are indented.
pub const wrap_columns_max: u32 = 96;
pub const wrap_indent = "      ";

/// `text` from `column` on, broken at spaces before `wrap_columns_max` so a long type (an
/// object's every field) stays readable; later lines start at `wrap_indent`. Ends the line.
pub fn print_wrapped(column_start: u32, text: []const u8, out: *std.Io.Writer) Error!void {
    std.debug.assert(column_start < wrap_columns_max);
    std.debug.assert(text.len <= text_len_max);

    var column = column_start;
    var words = std.mem.splitScalar(u8, text, ' ');
    var first = true;

    while (words.next()) |word| {
        const fits = column + 1 + word.len <= wrap_columns_max;

        // Two spaces in a row (`  (required)`) wrap as one break, never a line that
        // starts or ends with a space.
        if (word.len == 0 and !fits) {
            continue;
        }

        if (first) {
            first = false;
        } else if (fits) {
            out.writeAll(" ") catch return error.WriteFailed;
            column += 1;
        } else {
            out.writeAll("\n" ++ wrap_indent) catch return error.WriteFailed;
            column = wrap_indent.len;
        }

        out.writeAll(word) catch return error.WriteFailed;

        if (std.mem.lastIndexOfScalar(u8, word, '\n')) |at| {
            column = @intCast(word.len - at - 1);
        } else {
            column += @intCast(word.len);
        }
    }

    out.writeAll("\n") catch return error.WriteFailed;
}

fn wrapped(column_start: u32, text: []const u8, buffer: []u8) ![]const u8 {
    var out: std.Io.Writer = .fixed(buffer);

    try print_wrapped(column_start, text, &out);

    return out.buffered();
}

test "a short text stays on its line" {
    var buffer: [256]u8 = undefined;

    const text = try wrapped(10, "text  (required)", &buffer);

    try std.testing.expectEqualStrings("text  (required)\n", text);
}

test "a long text breaks at spaces, never leaving one at either end of a line" {
    var buffer: [512]u8 = undefined;
    const ten = "word word word word word word word word word word ";
    const long = ten ++ ten ++ ten ++ " (required)";
    const text = try wrapped(0, long, &buffer);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    var count: u32 = 0;

    while (lines.next()) |line| : (count += 1) {
        try std.testing.expect(line.len <= wrap_columns_max);
        try std.testing.expect(!std.mem.endsWith(u8, line, " "));
    }

    try std.testing.expect(count > 1);
    try std.testing.expect(std.mem.endsWith(u8, text, "(required)\n"));
}
