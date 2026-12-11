//! A value as `std.json.Stringify` would write it, built as a `std.json.Value` tree instead
//! of text: what Publr hands to a part of itself that takes a tree (the template engine)
//! with no JSON written to be parsed back. It takes the calls a type's own `jsonStringify`
//! makes (`beginObject`, `objectField`, `write`, `endObject`, `beginArray`, `endArray`,
//! `options`), so `Money`, `Decimal` and references come out in the shape their JSON has.
//! A type that writes raw text (`beginWriteRaw`, `print`) cannot be built as a tree: it
//! fails to compile here, unless it hands its tree over itself (`tree(arena)`, as
//! `operation.Json` does).
const std = @import("std");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// How deep a value may nest, as the JSON reader allows it.
pub const depth_max = 512;

pub const WriteError = error{
    OutOfMemory,
    WriteFailed,
};

/// `value` as the tree its JSON would parse back to, every string and key copied into
/// `arena`.
pub fn of(arena: Allocator, value: anytype) WriteError!Value {
    var writer: TreeWriter = .init(arena);

    try writer.write(value);

    return writer.finished();
}

pub const TreeWriter = struct {
    arena: Allocator,
    options: std.json.Stringify.Options = .{},
    frames: std.ArrayList(Frame) = .empty,
    root: ?Value = null,

    /// What a type's own `jsonStringify` names as `@TypeOf(writer.*).Error`.
    pub const Error = WriteError;

    /// An object or array begun and not yet ended, and the key its next value goes under.
    const Frame = struct {
        container: Value,
        key: ?[]const u8 = null,
    };

    pub fn init(arena: Allocator) TreeWriter {
        const writer: TreeWriter = .{
            .arena = arena,
        };

        std.debug.assert(writer.frames.items.len == 0);

        return writer;
    }

    /// The value written; every object and array begun must have ended.
    pub fn finished(writer: *const TreeWriter) Value {
        std.debug.assert(writer.frames.items.len == 0);

        return writer.root.?;
    }

    pub fn beginObject(writer: *TreeWriter) WriteError!void {
        std.debug.assert(writer.frames.items.len <= depth_max);

        if (writer.frames.items.len == depth_max) {
            return error.WriteFailed;
        }

        try writer.frames.append(writer.arena, .{
            .container = .{
                .object = .empty,
            },
        });
    }

    pub fn beginArray(writer: *TreeWriter) WriteError!void {
        std.debug.assert(writer.frames.items.len <= depth_max);

        if (writer.frames.items.len == depth_max) {
            return error.WriteFailed;
        }

        try writer.frames.append(writer.arena, .{
            .container = .{
                .array = .init(writer.arena),
            },
        });
    }

    pub fn endObject(writer: *TreeWriter) WriteError!void {
        const frame = writer.frames.pop().?;

        std.debug.assert(frame.container == .object);
        std.debug.assert(frame.key == null);

        try writer.add(frame.container);
    }

    pub fn endArray(writer: *TreeWriter) WriteError!void {
        const frame = writer.frames.pop().?;

        std.debug.assert(frame.container == .array);

        try writer.add(frame.container);
    }

    /// The key the next value is written under.
    pub fn objectField(writer: *TreeWriter, key: []const u8) WriteError!void {
        const top = &writer.frames.items[writer.frames.items.len - 1];

        std.debug.assert(top.container == .object);
        std.debug.assert(top.key == null);

        top.key = try writer.arena.dupe(u8, key);
    }

    /// One complete value, as `std.json.Stringify.write` writes it.
    pub fn write(writer: *TreeWriter, value: anytype) WriteError!void {
        const Shape = @TypeOf(value);

        std.debug.assert(writer.frames.items.len <= depth_max);

        switch (@typeInfo(Shape)) {
            .int, .comptime_int => return writer.integer(value),
            .float, .comptime_float => return writer.float(value),
            .bool => return writer.add(.{
                .bool = value,
            }),
            .null => return writer.add(.null),
            .optional => {
                if (value) |payload| {
                    return writer.write(payload);
                }

                return writer.add(.null);
            },
            .@"enum" => return writer.enumerated(value),
            .enum_literal => return writer.text(@tagName(value)),
            .error_set => return writer.text(@errorName(value)),
            .@"union" => return writer.tagged(value),
            .@"struct" => return writer.structure(value),
            .pointer => return writer.pointed(value),
            .array => return writer.write(&value),
            .vector => |info| {
                const array: [info.len]info.child = value;

                return writer.write(&array);
            },
            else => @compileError("Unable to build a tree of type '" ++ @typeName(Shape) ++ "'"),
        }
    }

    /// A finished value: the root, an array's next item, or the value of an object's key.
    fn add(writer: *TreeWriter, value: Value) WriteError!void {
        std.debug.assert(writer.root == null);

        if (writer.frames.items.len == 0) {
            writer.root = value;

            return;
        }

        const top = &writer.frames.items[writer.frames.items.len - 1];

        switch (top.container) {
            .array => |*list| try list.append(value),
            .object => |*map| {
                // The last of two values under one key is kept.
                try map.put(writer.arena, top.key.?, value);
                top.key = null;
            },
            else => unreachable,
        }
    }

    fn text(writer: *TreeWriter, value: []const u8) WriteError!void {
        std.debug.assert(value.len <= std.math.maxInt(u32));

        try writer.add(.{
            .string = try writer.arena.dupe(u8, value),
        });
    }

    /// An integer as its digits read back: one that fits `i64` as itself, a larger one as
    /// its digits.
    fn integer(writer: *TreeWriter, value: anytype) WriteError!void {
        var buffer: [64]u8 = undefined;
        const digits = std.fmt.bufPrint(&buffer, "{}", .{value}) catch unreachable;

        std.debug.assert(digits.len > 0);

        const read = Value.parseFromNumberSlice(digits);

        if (read == .number_string) {
            return writer.add(.{
                .number_string = try writer.arena.dupe(u8, digits),
            });
        }

        try writer.add(read);
    }

    /// A float an `f64` holds exactly as a number; one it does not as its digits in text, as
    /// JSON writes it. One that is not finite has no JSON: refused.
    fn float(writer: *TreeWriter, value: anytype) WriteError!void {
        const wide: f64 = @floatCast(value);

        std.debug.assert(writer.frames.items.len <= depth_max);

        if (wide != value) {
            return writer.add(.{
                .string = try std.fmt.allocPrint(writer.arena, "{}", .{value}),
            });
        }

        if (!std.math.isFinite(wide)) {
            return error.WriteFailed;
        }

        try writer.add(.{
            .float = wide,
        });
    }

    fn enumerated(writer: *TreeWriter, value: anytype) WriteError!void {
        const Shape = @TypeOf(value);
        const info = @typeInfo(Shape).@"enum";

        std.debug.assert(info.field_names.len > 0 or info.mode == .nonexhaustive);

        if (comptime std.meta.hasFn(Shape, "jsonStringify")) {
            return value.jsonStringify(writer);
        }

        if (info.mode == .nonexhaustive) {
            inline for (info.field_names) |name| {
                if (value == @field(Shape, name)) {
                    break;
                }
            } else {
                return writer.write(@backingInt(value));
            }
        }

        return writer.text(@tagName(value));
    }

    fn tagged(writer: *TreeWriter, value: anytype) WriteError!void {
        const Shape = @TypeOf(value);

        if (comptime Shape == Value) {
            return writer.copied(value);
        }

        if (comptime std.meta.hasFn(Shape, "jsonStringify")) {
            return value.jsonStringify(writer);
        }

        const info = @typeInfo(Shape).@"union";
        const Tag = info.tag_type orelse
            @compileError("Unable to build a tree of untagged union '" ++ @typeName(Shape) ++ "'");

        std.debug.assert(info.field_names.len > 0);

        try writer.beginObject();

        inline for (info.field_names, info.field_types) |name, Payload| {
            if (value == @field(Tag, name)) {
                try writer.objectField(name);

                if (Payload == void) {
                    try writer.beginObject();
                    try writer.endObject();
                } else {
                    try writer.write(@field(value, name));
                }

                break;
            }
        } else {
            unreachable;
        }

        try writer.endObject();
    }

    fn structure(writer: *TreeWriter, value: anytype) WriteError!void {
        const Shape = @TypeOf(value);
        const info = @typeInfo(Shape).@"struct";

        // A value that hands its tree over itself (`operation.Json`).
        if (comptime has_tree(Shape)) {
            return writer.copied(try value.tree(writer.arena));
        }

        if (comptime std.meta.hasFn(Shape, "jsonStringify")) {
            return value.jsonStringify(writer);
        }

        std.debug.assert(info.field_names.len == info.field_types.len);

        if (info.is_tuple) {
            try writer.beginArray();
        } else {
            try writer.beginObject();
        }

        inline for (info.field_names, info.field_types) |name, Field| {
            const omitted = Field == void or (@typeInfo(Field) == .optional and
                !writer.options.emit_null_optional_fields and @field(value, name) == null);

            if (!omitted) {
                if (!info.is_tuple) {
                    try writer.objectField(name);
                }

                try writer.write(@field(value, name));
            }
        }

        if (info.is_tuple) {
            try writer.endArray();
        } else {
            try writer.endObject();
        }
    }

    fn pointed(writer: *TreeWriter, value: anytype) WriteError!void {
        const Shape = @TypeOf(value);
        const info = @typeInfo(Shape).pointer;

        std.debug.assert(writer.frames.items.len <= depth_max);

        switch (info.size) {
            .one => {
                if (@typeInfo(info.child) == .array) {
                    const Slice = []const std.meta.Elem(info.child);

                    return writer.write(@as(Slice, value));
                }

                return writer.write(value.*);
            },
            .many, .slice => {
                if (info.size == .many and info.sentinel() == null) {
                    @compileError("Unable to build a tree of unbounded " ++ @typeName(Shape));
                }

                const slice = if (info.size == .many) std.mem.span(value) else value;
                const string = info.child == u8 and !writer.options.emit_strings_as_arrays;

                if (string and std.unicode.utf8ValidateSlice(slice)) {
                    return writer.text(slice);
                }

                try writer.beginArray();

                for (slice) |item| {
                    try writer.write(item);
                }

                try writer.endArray();
            },
            else => @compileError("Unable to build a tree of type '" ++ @typeName(Shape) ++ "'"),
        }
    }

    /// A tree as JSON would carry it: its numbers as they read back, its text copied.
    fn copied(writer: *TreeWriter, value: Value) WriteError!void {
        std.debug.assert(writer.frames.items.len <= depth_max);

        switch (value) {
            .number_string => |digits| {
                if (digits.len == 0) {
                    return error.WriteFailed;
                }

                const read = Value.parseFromNumberSlice(digits);

                if (read == .number_string) {
                    return writer.add(.{
                        .number_string = try writer.arena.dupe(u8, digits),
                    });
                }

                return writer.add(read);
            },
            .string => |string| return writer.text(string),
            .float => |number| return writer.float(number),
            .array => |list| {
                try writer.beginArray();

                for (list.items) |item| {
                    try writer.copied(item);
                }

                try writer.endArray();
            },
            .object => |map| {
                try writer.beginObject();

                var entries = map.iterator();

                while (entries.next()) |entry| {
                    try writer.objectField(entry.key_ptr.*);
                    try writer.copied(entry.value_ptr.*);
                }

                try writer.endObject();
            },
            else => try writer.add(value),
        }
    }
};

/// Whether `Shape` hands its tree over itself: `tree(value, arena)` answering a
/// `std.json.Value`.
fn has_tree(comptime Shape: type) bool {
    comptime {
        if (!std.meta.hasFn(Shape, "tree")) {
            return false;
        }

        const Function = @typeInfo(@TypeOf(Shape.tree)).@"fn";

        std.debug.assert(Function.param_types.len == Function.param_attrs.len);

        if (Function.param_types.len != 2 or Function.param_types[1] != Allocator) {
            return false;
        }

        const Answer = Function.return_type orelse return false;

        return @typeInfo(Answer) == .error_union and
            @typeInfo(Answer).error_union.payload == Value;
    }
}

test {
    _ = @import("json_tree_writer_test.zig");
}
