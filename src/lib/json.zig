//! Bound JSON nesting before typed parsing or later recursive rendering can consume the stack.
const std = @import("std");

pub const depth_max: u32 = 64;
pub const Error = std.json.ParseError(std.json.Scanner) || error{NestingTooDeep};

/// Returned values belong to the caller's arena, just as with parseFromSliceLeaky.
pub fn parse(
    comptime Shape: type,
    arena: std.mem.Allocator,
    text: []const u8,
    options: std.json.ParseOptions,
) Error!Shape {
    if (!nesting_fits(text)) {
        return error.NestingTooDeep;
    }

    return std.json.parseFromSliceLeaky(Shape, arena, text, options);
}

/// Whether `text` nests no deeper than `depth_max`, counted byte by byte: brackets inside
/// strings are skipped by the same rules the scanner reads strings with, so what it counts
/// is what the parse would recurse into before it could fail. A few instructions a byte, not
/// a second tokenizing.
pub fn nesting_fits(text: []const u8) bool {
    std.debug.assert(text.len <= 1 << 30);

    var depth: u32 = 0;
    var in_string = false;
    var escaped = false;

    for (text) |byte| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (byte == '\\') {
                escaped = true;
            } else if (byte == '"') {
                in_string = false;
            }

            continue;
        }

        switch (byte) {
            '"' => in_string = true,
            '[', '{' => {
                if (depth == depth_max) return false;
                depth += 1;
            },
            ']', '}' => depth -|= 1,
            else => {},
        }
    }

    return true;
}

/// Where and why `text` does not read as `Shape`, for a person to fix it:
/// `fields[1].kidn: no such field`. Null when it does read, or the explanation runs out of
/// memory. Called only once a parse has failed: it parses again, keeping the place.
pub fn misfit(
    comptime Shape: type,
    arena: std.mem.Allocator,
    text: []const u8,
    options: std.json.ParseOptions,
) ?[]const u8 {
    std.debug.assert(text.len <= 1 << 30);

    // Bounded first: the typed parse below recurses as deep as the text nests.
    if (parse(Shape, arena, text, options)) |_| {
        return null;
    } else |err| switch (err) {
        error.OutOfMemory => return null,
        error.NestingTooDeep => return "the value: nested too deep",
        else => {},
    }

    var scanner = std.json.Scanner.initCompleteInput(arena, text);
    defer scanner.deinit();
    var diagnostics: std.json.Diagnostics = .{};

    scanner.enableDiagnostics(&diagnostics);

    const failure = if (std.json.parseFromTokenSourceLeaky(Shape, arena, &scanner, options)) |_|
        return null
    else |err|
        err;
    const offset: u64 = @min(diagnostics.getByteOffset(), text.len);
    const broken = failure == error.SyntaxError or failure == error.UnexpectedEndOfInput;

    if (broken) {
        return std.fmt.allocPrint(arena, "not valid JSON at character {d}", .{offset}) catch null;
    }

    const place = path_at(arena, text, offset) catch return null;
    const where = if (place.len == 0) "the value" else place;

    std.debug.assert(where.len > 0);

    return std.fmt.allocPrint(arena, "{s}: {s}", .{ where, reason_of(failure) }) catch null;
}

/// Why a parse failed, in words.
fn reason_of(err: Error) []const u8 {
    std.debug.assert(@errorName(err).len > 0);

    return switch (err) {
        error.UnknownField => "no such field",
        error.MissingField => "a field it needs is missing",
        error.DuplicateField => "given twice",
        error.UnexpectedToken => "not the kind of value it takes",
        error.InvalidEnumTag => "not one of the values it takes",
        error.InvalidNumber, error.InvalidCharacter, error.Overflow => "not a number it takes",
        error.LengthMismatch => "not as many items as it takes",
        error.NestingTooDeep => "nested too deep",
        error.OutOfMemory => "too large to read",
        else => "not valid JSON",
    };
}

/// One object or array the place is inside, with the key or the item it is at.
const Level = struct {
    array: bool,
    key: []const u8 = "",
    items: u32 = 0,
    wants_key: bool = false,
};

/// The path to the value the scanner reached at `offset`: `fields[1].kind`. Read with a
/// stack bounded by `depth_max`, never recursion.
fn path_at(arena: std.mem.Allocator, text: []const u8, offset: u64) ![]const u8 {
    std.debug.assert(offset <= text.len);

    var scanner = std.json.Scanner.initCompleteInput(arena, text);
    defer scanner.deinit();
    var levels: [depth_max]Level = undefined;
    var depth: u32 = 0;

    while (scanner.cursor < offset) {
        const token = scanner.nextAlloc(arena, .alloc_if_needed) catch break;
        const top: ?*Level = if (depth > 0) &levels[depth - 1] else null;
        const key: ?[]const u8 = switch (token) {
            .string, .allocated_string => |text_read| text_read,
            else => null,
        };
        const naming = top != null and !top.?.array and top.?.wants_key and key != null;

        if (top) |level| {
            if (naming) {
                level.key = key.?;
                level.wants_key = false;
                continue;
            }

            level.items += @intFromBool(level.array and token != .array_end);
        }

        switch (token) {
            .object_begin, .array_begin => {
                if (depth == depth_max) break;
                levels[depth] = .{
                    .array = token == .array_begin,
                    .wants_key = token == .object_begin,
                };
                depth += 1;
            },
            .object_end, .array_end => depth -|= 1,
            .end_of_document => break,
            else => {},
        }

        if (depth > 0 and !levels[depth - 1].array and token != .object_begin) {
            levels[depth - 1].wants_key = true;
        }
    }

    std.debug.assert(depth <= depth_max);

    return written_path(arena, levels[0..depth]);
}

fn written_path(arena: std.mem.Allocator, levels: []const Level) ![]const u8 {
    std.debug.assert(levels.len <= depth_max);

    var path: std.Io.Writer.Allocating = .init(arena);

    for (levels) |level| {
        if (level.array and level.items > 0) {
            try path.writer.print("[{d}]", .{level.items - 1});
        } else if (!level.array and level.key.len > 0) {
            const dot = if (path.written().len > 0) "." else "";

            try path.writer.print("{s}{s}", .{ dot, level.key });
        }
    }

    return path.written();
}

test "a misfit names the place and the reason" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Field = struct {
        name: []const u8,
        kind: enum { string, money },
        required: bool = false,
    };
    const Shape = struct {
        handle: []const u8,
        fields: []const Field = &.{},
    };
    const cases = [_][2][]const u8{
        .{
            \\{"handle":"a","fields":[{"name":"t","kind":"string"},{"name":"p","kidn":1}]}
            ,
            "fields[1].kidn: no such field",
        },
        .{
            \\{"handle":"a","fields":[{"name":"t","kind":"strin"}]}
            ,
            "fields[0].kind: not one of the values it takes",
        },
        .{
            \\{"handle":"a","fields":[{"name":"t","kind":"string","required":"yes"}]}
            ,
            "fields[0].required: not the kind of value it takes",
        },
        .{
            \\{"handle":"a","fields":[{"name":"t"}]}
            ,
            "fields[0]: a field it needs is missing",
        },
        .{
            \\{"fields":{}}
            ,
            "fields: not the kind of value it takes",
        },
        .{
            \\{"handle":"a",
            ,
            "not valid JSON at character 14",
        },
    };

    for (cases) |case| {
        const said = misfit(Shape, arena, case[0], .{}) orelse return error.TestExpectedMisfit;

        try std.testing.expectEqualStrings(case[1], said);
    }

    try std.testing.expectEqual(null, misfit(Shape, arena, "{\"handle\":\"a\"}", .{}));
}

test "JSON nesting is bounded before parsing recursive structures" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const opening: [depth_max + 1]u8 = @splat('[');
    const closing: [depth_max + 1]u8 = @splat(']');
    const deep = &opening ++ "0" ++ &closing;
    try std.testing.expectError(error.NestingTooDeep, parse(std.json.Value, arena, deep, .{}));
    const boundary = &@as([depth_max]u8, @splat('[')) ++ "0" ++ &@as([depth_max]u8, @splat(']'));
    _ = try parse(std.json.Value, arena, boundary, .{});
    const text = try parse([]const u8, arena, "\"[[[{\\\"quoted\\\": true}]]]\"", .{});
    try std.testing.expectEqualStrings("[[[{\"quoted\": true}]]]", text);
}
