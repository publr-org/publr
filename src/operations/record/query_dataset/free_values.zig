//! A value as Publr hands it on (`publr/free_value.zig`) read straight into a query's values:
//! one walk over its bytes, no text and no tree in between. A record's document crosses
//! into a query once, in the form the query works on; its texts stay where the value lies.

const std = @import("std");
const groq = @import("../../../lib/groq.zig");
const free_value = @import("../../../publr/free_value.zig");

const Value = groq.Value;

pub const Error = error{ OutOfMemory, Invalid };

/// The document `value` holds, as a query's value. `value` must outlive what is made.
pub fn read(arena: std.mem.Allocator, value: free_value.Value) Error!Value {
    if (!free_value.valid(value.bytes)) {
        return error.Invalid;
    }

    return walked(arena, value);
}

fn walked(arena: std.mem.Allocator, value: free_value.Value) error{OutOfMemory}!Value {
    std.debug.assert(value.bytes.len > 0);

    switch (value.kind()) {
        .null => return .null,
        .true => return Value.true_value,
        .false => return Value.false_value,
        .int => return Value.of_number(@floatFromInt(value.int().?)),
        .float => return Value.of_number(value.float().?),
        .text => return .{
            .string = value.text().?,
        },
        .list => {
            const items = try arena.alloc(Value, value.count());
            var walk = value.items();
            var at: usize = 0;

            while (walk.next()) |item| : (at += 1) {
                items[at] = try walked(arena, item);
            }

            std.debug.assert(at == items.len);

            return .{
                .array = items,
            };
        },
        .map => {
            const count = value.count();
            const keys = try arena.alloc([]const u8, count);
            const values = try arena.alloc(Value, count);
            var walk = value.entries();
            var at: usize = 0;

            while (walk.next()) |entry| : (at += 1) {
                keys[at] = entry.key;
                values[at] = try walked(arena, entry.value);
            }

            std.debug.assert(at == count);

            return .{
                .object = .{
                    .keys = keys,
                    .values = values,
                },
            };
        },
    }
}

/// A query's answer as the value Publr hands on: one walk over it, no JSON written. Numbers
/// as JSON writes them: whole ones as integers, the rest as floats.
pub fn written(arena: std.mem.Allocator, value: Value) BuildError!free_value.Value {
    var builder: Builder = .init(arena);

    std.debug.assert(builder.depth == 0);

    try put(arena, &builder, value);

    return builder.done();
}

const builder_module = @import("../../../publr/free_builder.zig");
const Builder = builder_module.Builder;
const BuildError = builder_module.Error;

fn put(arena: std.mem.Allocator, builder: *Builder, value: Value) BuildError!void {
    std.debug.assert(builder.depth <= 64);

    switch (value) {
        .null => try builder.nothing(),
        .boolean => |truth| try builder.boolean(truth),
        .number => |number| try put_number(builder, number),
        .string => |text| try builder.text(text),
        .datetime => |time| {
            var buffer: [40]u8 = undefined;
            const shown = groq.datetimes.format(&buffer, time);

            try builder.text(try arena.dupe(u8, shown));
        },
        .array => |items| {
            try builder.begin_list();

            for (items) |item| {
                try put(arena, builder, item);
            }

            try builder.end();
        },
        .object => |object| {
            try builder.begin_map();

            for (object.keys, object.values) |key, item| {
                try builder.key(key);
                try put(arena, builder, item);
            }

            try builder.end();
        },
        .pair, .range => {
            // Rare: written as GROQ writes them, a text (`1 => 2`, `1..3`).
            const text = groq.values.to_json(arena, value) catch return error.OutOfMemory;

            try builder.text(text[1 .. text.len - 1]);
        },
    }
}

fn put_number(builder: *Builder, number: f64) BuildError!void {
    std.debug.assert(builder.depth <= 64);

    const finite = std.math.isFinite(number);
    const whole = finite and @floor(number) == number and @abs(number) < 9.007199254740992e15;

    if (whole) {
        return builder.int(@intFromFloat(number));
    }

    if (finite) {
        return builder.float(number);
    }

    return builder.nothing();
}
