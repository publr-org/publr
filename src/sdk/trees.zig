//! Values handed between two of Publr's own types that do not match field for field, as a
//! tree: built the way the value's JSON would read (`jsonStringify` followed), read by the
//! other type's fields. No text between, except for a type that reads only its own JSON
//! (`jsonParse` with no `jsonParseFromValue`), which can be read no other way.
const std = @import("std");
const operation = @import("operation.zig");
const json_module = @import("../lib/json.zig");
const tree_writer = @import("../publr/json_tree_writer.zig");
const from_value = @import("call_json.zig").from_value;

pub const Error = error{ OutOfMemory, Invalid };

/// `value` as a tree: a value's own, or built as its JSON would read.
pub fn of(arena: std.mem.Allocator, value: anytype) Error!std.json.Value {
    const Given = @TypeOf(value);

    if (comptime Given == operation.Json) {
        return value.tree(arena);
    }

    if (comptime Given == std.json.Value) {
        return value;
    }

    // Dropped error: a value with no JSON shape (a number not finite) is refused as invalid.
    const tree = tree_writer.of(arena, value) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
    };

    std.debug.assert(tree != .number_string or tree.number_string.len > 0);

    return tree;
}

/// A `To` read from `tree` by its fields; `ignore_unknown`: a field `To` does not have is left
/// out, else refused.
pub fn read(
    comptime To: type,
    arena: std.mem.Allocator,
    tree: std.json.Value,
    ignore_unknown: bool,
) Error!To {
    std.debug.assert(tree != .number_string or tree.number_string.len > 0);

    if (comptime To == std.json.Value) {
        return tree;
    }

    if (comptime To == operation.Json) {
        return operation.Json.from_tree(arena, tree);
    }

    const options: std.json.ParseOptions = .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = ignore_unknown,
    };

    if (comptime from_value(To, &.{})) {
        // Dropped error: a value that does not read as `To` is refused as invalid.
        return std.json.parseFromValueLeaky(To, arena, tree, options) catch |err| {
            return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
        };
    }

    // JSON at the edge: a type that reads only its own JSON (`jsonParse`), written for it.
    const text = std.json.Stringify.valueAlloc(arena, tree, .{}) catch {
        return error.OutOfMemory;
    };

    // Dropped error: a value that does not read as `To` is refused as invalid.
    // JSON at the edge: a type that reads only its own JSON (`jsonParse`), read that one way.
    return json_module.parse(To, arena, text, options) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
    };
}
