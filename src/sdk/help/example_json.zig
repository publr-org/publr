//! An example value as JSON with only what it sets, so `--help` shows an example short
//! enough to read.
const std = @import("std");

pub const Error = error{WriteFailed};

/// A value as JSON with only what it sets: a field holding its default (a null or an empty
/// list with it) is left out, as the caller may leave it out, so an example stays short
/// enough to read. A field with no default is always written: the caller has to. A type that
/// writes its own JSON is written as it says.
pub fn write_set(comptime value: anytype, json: *std.json.Stringify) Error!void {
    const Value = @TypeOf(value);
    const info = @typeInfo(Value);

    comptime std.debug.assert(info != .void);
    comptime std.debug.assert(info != .@"fn");

    if (info == .pointer and info.pointer.size == .slice and info.pointer.child != u8) {
        json.beginArray() catch return error.WriteFailed;

        inline for (value) |item| {
            try write_set(item, json);
        }

        return json.endArray() catch error.WriteFailed;
    }

    const plain = info == .@"struct" and !info.@"struct".is_tuple and
        !@hasDecl(Value, "jsonStringify");

    if (!plain) {
        return json.write(value) catch error.WriteFailed;
    }

    const fields = info.@"struct";

    json.beginObject() catch return error.WriteFailed;

    inline for (fields.field_names, 0..) |field_name, index| {
        const field = @field(value, field_name);
        const FieldType = fields.field_types[index];
        const default = comptime fields.field_attrs[index].defaultValue(FieldType);
        const left_out = comptime default != null and
            (same_value(default.?, field) or (unset(default.?) and unset(field)));

        if (!left_out) {
            json.objectField(field_name) catch return error.WriteFailed;
            try write_set(field, json);
        }
    }

    json.endObject() catch return error.WriteFailed;
}

/// Equal as JSON would write them: text by its bytes, the rest as `std.meta.eql` sees it.
fn same_value(comptime left: anytype, comptime right: @TypeOf(left)) bool {
    const Value = @TypeOf(left);

    comptime std.debug.assert(@typeInfo(Value) != .void);
    comptime std.debug.assert(@typeInfo(Value) != .@"fn");

    if (Value == []const u8) {
        return std.mem.eql(u8, left, right);
    }

    return std.meta.eql(left, right);
}

/// A null or an empty list, wherever the list is.
fn unset(comptime value: anytype) bool {
    const Value = @TypeOf(value);

    comptime std.debug.assert(@typeInfo(Value) != .void);
    comptime std.debug.assert(@typeInfo(Value) != .@"fn");

    return switch (@typeInfo(Value)) {
        .optional => value == null,
        .pointer => |pointer| pointer.size == .slice and pointer.child != u8 and value.len == 0,
        else => false,
    };
}

const Row = struct {
    title: []const u8,
    body: []const u8 = "",
};

const Shape = struct {
    handle: []const u8,
    kind: enum { record, settings } = .record,
    public: bool = false,
    note: ?[]const u8 = null,
    tags: []const []const u8 = &.{},
    rows: []const Row = &.{},
};

fn written(comptime value: anytype, buffer: []u8) ![]const u8 {
    std.debug.assert(buffer.len > 0);

    var out: std.Io.Writer = .fixed(buffer);
    var stringify: std.json.Stringify = .{
        .writer = &out,
    };

    try write_set(value, &stringify);

    return out.buffered();
}

test "an example leaves out defaults, nulls and empty lists, nested ones too" {
    var buffer: [256]u8 = undefined;
    const value: Shape = .{
        .handle = "home",
        .kind = .settings,
        .rows = &.{.{
            .title = "Fast",
        }},
    };

    try std.testing.expectEqualStrings(
        "{\"handle\":\"home\",\"kind\":\"settings\",\"rows\":[{\"title\":\"Fast\"}]}",
        try written(value, &buffer),
    );
}

test "an example keeps a value set to something other than its default" {
    var buffer: [256]u8 = undefined;
    const value: Shape = .{
        .handle = "",
        .public = true,
        .note = "",
        .tags = &.{"a"},
    };

    try std.testing.expectEqualStrings(
        "{\"handle\":\"\",\"public\":true,\"note\":\"\",\"tags\":[\"a\"]}",
        try written(value, &buffer),
    );
}

test "a field with no default is written though its list is empty or its value null" {
    const Definition = struct {
        fields: []const Row,
        kind: ?[]const u8,
        tags: []const []const u8 = &.{"kept"},
        note: ?[]const u8 = "kept",
    };
    var buffer: [256]u8 = undefined;
    const value: Definition = .{
        .fields = &.{},
        .kind = null,
        .tags = &.{},
        .note = null,
    };

    try std.testing.expectEqualStrings(
        "{\"fields\":[],\"kind\":null,\"tags\":[],\"note\":null}",
        try written(value, &buffer),
    );
}
