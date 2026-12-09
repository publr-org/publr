//! JSON text read straight into a query's values: one pass over its tokens, no tree in
//! between. A record's document crosses into a query once, in the form the query works on.

const std = @import("std");
const groq = @import("../../../lib/groq.zig");

const Value = groq.Value;

/// How deep objects and arrays may nest; a document deeper than this is refused.
const depth_max = 64;

pub const Error = error{ OutOfMemory, Invalid };

const Frame = struct {
    object: bool,
    keys: std.ArrayList([]const u8) = .empty,
    values: std.ArrayList(Value) = .empty,
    /// An object's key read, waiting for its value.
    key: ?[]const u8 = null,
};

const Reader = struct {
    arena: std.mem.Allocator,
    stack: [depth_max]Frame = undefined,
    depth: u32 = 0,
    result: ?Value = null,

    /// A value read: the document when nothing is open, else the open object's or array's.
    fn place(reader: *Reader, value: Value) Error!void {
        std.debug.assert(reader.depth <= depth_max);

        if (reader.depth == 0) {
            if (reader.result != null) {
                return error.Invalid;
            }

            reader.result = value;

            return;
        }

        const frame = &reader.stack[reader.depth - 1];

        if (frame.object) {
            const key = frame.key orelse return error.Invalid;

            try frame.keys.append(reader.arena, key);
            frame.key = null;
        }

        try frame.values.append(reader.arena, value);
    }

    fn open(reader: *Reader, object: bool) Error!void {
        std.debug.assert(reader.depth <= depth_max);

        if (reader.depth == depth_max) {
            return error.Invalid;
        }

        reader.stack[reader.depth] = .{
            .object = object,
        };
        reader.depth += 1;
    }

    fn close(reader: *Reader, object: bool) Error!void {
        std.debug.assert(reader.depth <= depth_max);

        if (reader.depth == 0 or reader.stack[reader.depth - 1].object != object) {
            return error.Invalid;
        }

        reader.depth -= 1;

        const frame = &reader.stack[reader.depth];
        const made: Value = if (object) .{
            .object = .{
                .keys = frame.keys.items,
                .values = frame.values.items,
            },
        } else .{
            .array = frame.values.items,
        };

        try reader.place(made);
    }

    /// A string: an object's next key when one is awaited, else a value.
    fn text(reader: *Reader, read_text: []const u8) Error!void {
        std.debug.assert(reader.depth <= depth_max);

        if (reader.depth > 0) {
            const frame = &reader.stack[reader.depth - 1];

            if (frame.object and frame.key == null) {
                frame.key = read_text;

                return;
            }
        }

        try reader.place(.{
            .string = read_text,
        });
    }
};

/// The document `json` holds, as a query's value. Strings are read in place where they
/// need no unescaping: `json` must outlive the value, or the value be copied.
pub fn read(arena: std.mem.Allocator, json: []const u8) Error!Value {
    std.debug.assert(json.len > 0);

    var scanner = std.json.Scanner.initCompleteInput(arena, json);
    var reader: Reader = .{
        .arena = arena,
    };

    while (true) {
        const token = scanner.nextAlloc(arena, .alloc_if_needed) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Invalid,
        };

        switch (token) {
            .object_begin => try reader.open(true),
            .array_begin => try reader.open(false),
            .object_end => try reader.close(true),
            .array_end => try reader.close(false),
            .string => |read_text| try reader.text(read_text),
            .allocated_string => |read_text| try reader.text(read_text),
            .number => |digits| try reader.place(number_of(digits)),
            .allocated_number => |digits| try reader.place(number_of(digits)),
            .true => try reader.place(Value.true_value),
            .false => try reader.place(Value.false_value),
            .null => try reader.place(.null),
            .end_of_document => break,
            else => return error.Invalid,
        }
    }

    std.debug.assert(reader.depth == 0);

    return reader.result orelse error.Invalid;
}

/// A number as GROQ holds it: `null` when it does not read or is not finite.
fn number_of(digits: []const u8) Value {
    std.debug.assert(digits.len > 0);

    // Dropped error: the scanner passed only JSON numbers; one a float cannot hold reads
    // as `null`, as GROQ holds any number it cannot.
    const number = std.fmt.parseFloat(f64, digits) catch return .null;

    return Value.of_number(number);
}

test "a document reads the same as through a JSON tree" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const json =
        \\{"title":"Pan é","price":{"USD":1999},"tags":["a","b"],"rows":[{"n":1.5},{}],
        \\"none":null,"yes":true,"no":false,"empty":[],"nested":{"deep":{"deeper":[[1],[2]]}}}
    ;
    const tree = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
    const expected = try groq.values.from_json(arena, tree);
    const direct = try read(arena, json);

    // GROQ's equality never holds for objects and arrays: the two are compared as JSON.
    try std.testing.expectEqualStrings(
        try groq.values.to_json(arena, expected),
        try groq.values.to_json(arena, direct),
    );
    try std.testing.expectEqualStrings("Pan é", direct.object.get("title").?.string);
}

test "text that is not one JSON value is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectError(error.Invalid, read(arena, "{\"a\":"));
    try std.testing.expectError(error.Invalid, read(arena, "[1,]"));
    try std.testing.expectError(error.Invalid, read(arena, "{\"a\":1}{"));
    try std.testing.expectEqual(Value.null, try read(arena, "null"));
}
