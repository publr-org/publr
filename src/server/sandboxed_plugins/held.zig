//! A value core keeps between two plugins: copied whole out of the plugin that handed it over
//! (its memory may change or be given back before the other runs), in the layout that plugin
//! described, as one piece of bytes that can be copied and moved like any text. The piece is
//! the description, then the value's block placed at `base`, then its side table.
//!
//! A piece is only ever made here, from a value read with every check (`given.zig`); it is
//! read back with the same checks all the same.
const std = @import("std");
const shape_wire = @import("../../sdk/plugin/shape_wire.zig");
const described_module = @import("described.zig");
const given_module = @import("given.zig");
const laid_module = @import("laid.zig");
const transfer = @import("transfer.zig");

const Described = described_module.Described;
const Given = given_module.Given;

pub const Error = error{ Invalid, OutOfMemory };

/// Where a piece's block is placed: its addresses are never zero, which says none.
const base: u32 = 16;

const Header = extern struct {
    description_len: u32,
    block_len: u32,
    table_len: u32,
};

/// What an entry that answered nothing hands back: an empty object, one piece as any value a
/// plugin hands over, read as one everywhere (`{}` written, a struct at its defaults). One
/// that must tell nothing from a value asks `is_nothing`.
pub const nothing: []const u8 = made: {
    const text = shape_wire.describe(struct {});
    const header: Header = .{
        .description_len = text.len,
        .block_len = 1,
        .table_len = 0,
    };
    const whole = std.mem.toBytes(header) ++ text[0..text.len].* ++ [_]u8{0};

    break :made &whole;
};

/// Whether `piece` is `nothing`: the entry answered nothing.
pub fn is_nothing(piece: []const u8) bool {
    std.debug.assert(nothing.len > @sizeOf(Header));

    return std.mem.eql(u8, piece, nothing);
}

/// The value `given` describes, at `root` in its memory, copied whole: one piece in `arena`.
/// `scratch` holds what building it takes for a moment.
pub fn keep(
    arena: std.mem.Allocator,
    scratch: std.mem.Allocator,
    given: *Given,
    root: u32,
) Error![]u8 {
    var laid: laid_module.Laid = .{};
    var layout: laid_module.Layout = .{
        .gpa = scratch,
        .scratch = scratch,
        .described = given.described,
        .laid = &laid,
    };
    const window = try given.window(Described.root, root);

    try layout.begin();
    try transfer.move(&layout, Described.root, 0, given, Described.root, window);

    return pieced(arena, given.described.text, &laid);
}

/// `laid`, a value built by the description `text`, placed and made one piece in `arena`.
pub fn pieced(arena: std.mem.Allocator, text: []const u8, laid: *laid_module.Laid) Error![]u8 {
    std.debug.assert(text.len > 0);
    std.debug.assert(laid.block.items.len > 0);

    laid.place(base);

    const table = std.mem.sliceAsBytes(laid.table.items);
    const header: Header = .{
        .description_len = @intCast(text.len),
        .block_len = @intCast(laid.block.items.len),
        .table_len = @intCast(laid.table.items.len),
    };

    return std.mem.concat(arena, u8, &.{
        std.mem.asBytes(&header),
        text,
        laid.block.items,
        table,
    }) catch error.OutOfMemory;
}

/// A piece opened to be read: its description, and where its value lies.
pub const Held = struct {
    described: Described,
    block: []const u8,
    table: []const shape_wire.Entry,

    /// The piece's value, to read with `window`.
    pub fn given(held: *const Held, arena: std.mem.Allocator) Given {
        std.debug.assert(held.block.len > 0);

        return .{
            .described = &held.described,
            .memory = .{
                .block = .{
                    .base = base,
                    .bytes = held.block,
                },
            },
            .arena = arena,
            .table = held.table,
        };
    }

    /// The bytes of the piece's root value.
    pub fn window(held: *const Held, reading: *Given) Error![]const u8 {
        std.debug.assert(reading.described == &held.described);

        return reading.window(Described.root, base);
    }
};

/// `piece` opened; its description's parts and its side table are in `arena`, its block
/// stays where the piece is.
pub fn open(arena: std.mem.Allocator, piece: []const u8) Error!Held {
    var header: Header = undefined;

    if (piece.len < @sizeOf(Header)) {
        return error.Invalid;
    }

    std.debug.assert(piece.len >= @sizeOf(Header));

    @memcpy(std.mem.asBytes(&header), piece[0..@sizeOf(Header)]);

    const table_bytes = @as(u64, header.table_len) * @sizeOf(shape_wire.Entry);
    const total = @sizeOf(Header) + @as(u64, header.description_len) + header.block_len +
        table_bytes;

    if (total != piece.len or header.block_len == 0) {
        return error.Invalid;
    }

    const text = piece[@sizeOf(Header)..][0..header.description_len];
    const block = piece[@sizeOf(Header) + text.len ..][0..header.block_len];
    const table = arena.alloc(shape_wire.Entry, header.table_len) catch return error.OutOfMemory;

    @memcpy(std.mem.sliceAsBytes(table), piece[piece.len - @as(usize, @intCast(table_bytes)) ..]);

    return .{
        .described = try described_module.parse(arena, text),
        .block = block,
        .table = table,
    };
}

/// How many bytes of `piece` are the value itself: what a plugin's answer is measured by.
pub fn value_bytes(piece: []const u8) u32 {
    var header: Header = undefined;

    std.debug.assert(piece.len >= @sizeOf(Header));

    @memcpy(std.mem.asBytes(&header), piece[0..@sizeOf(Header)]);

    return header.block_len;
}

/// How a piece is written as JSON for what core keeps as JSON (the log, a queued event) and
/// for the outer edge.
pub const Form = enum {
    /// What a plugin sent: the call's own fields always written, an optional holding nothing
    /// as `null`; inside its values (a record's document) one that is not there is left
    /// out, as the plugin's own JSON writer leaves it out.
    request,
    /// What a plugin answered: a field that is not there is `null`.
    answer,
};

/// `piece` as JSON text, in `arena`.
pub fn json_of(arena: std.mem.Allocator, piece: []const u8, form: Form) Error![]const u8 {
    const held = try open(arena, piece);
    var reading = held.given(arena);
    const window = try held.window(&reading);

    std.debug.assert(piece.len > @sizeOf(Header));

    return switch (form) {
        .request => request_json(&reading, window),
        .answer => reading.json_of(Described.root, window, .null),
    };
}

/// The value at `window` as a request's JSON (`Form.request`).
pub fn request_json(reading: *Given, window: []const u8) Error![]const u8 {
    const described = reading.described;

    if (described.nodes[Described.root].kind != .object) {
        return reading.json_of(Described.root, window, .left_out);
    }

    var output: std.Io.Writer.Allocating = .init(reading.arena);

    request_fields(reading, &output.writer, window) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => |other| return other,
    };

    std.debug.assert(output.written().len >= 2);

    return output.written();
}

fn request_fields(
    reading: *Given,
    writer: *std.Io.Writer,
    window: []const u8,
) Given.WriteError!void {
    const fields = reading.described.fields_of(Described.root);

    std.debug.assert(fields.len <= described_module.nodes_max);

    try writer.writeByte('{');

    for (fields, 0..) |field, index| {
        if (index > 0) {
            try writer.writeByte(',');
        }

        try given_module.encoded(writer, field.name);
        try writer.writeByte(':');
        try reading.write_json(writer, field.node, window[field.offset..], .left_out);
    }

    try writer.writeByte('}');
}

/// The text of the root's field `name` in `piece`: the content type a call names. Null when
/// the piece has no such text.
pub fn text_field(arena: std.mem.Allocator, piece: []const u8, name: []const u8) ?[]const u8 {
    const held = open(arena, piece) catch return null;
    var reading = held.given(arena);
    const described = &held.described;

    std.debug.assert(name.len > 0);

    if (described.nodes[Described.root].kind != .object) {
        return null;
    }

    const window = held.window(&reading) catch return null;
    const index = described.field_named(Described.root, name, 0) orelse return null;
    const field = described.fields_of(Described.root)[index];
    var node = field.node;
    const inside = window[field.offset..];

    if (described.nodes[node].kind == .optional) {
        if (!reading.present(node, inside)) {
            return null;
        }

        node = described.nodes[node].child;
    }

    if (described.nodes[node].kind != .text) {
        return null;
    }

    return reading.text(inside) catch null;
}

test "a value is kept whole in one piece and read back as it was" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Line = struct {
        count: u16,
        kind: enum { item, step },
        weight: ?f32,
        inner: struct {
            on: bool,
            level: ?i8,
        },
    };
    const line: Line = .{
        .count = 7,
        .kind = .step,
        .weight = null,
        .inner = .{
            .on = true,
            .level = -1,
        },
    };
    const described = try described_module.parse(arena, comptime shape_wire.describe(Line));
    var given: Given = .{
        .described = &described,
        .memory = .{
            .block = .{
                .base = 4096,
                .bytes = std.mem.asBytes(&line),
            },
        },
        .arena = arena,
    };
    const piece = try keep(arena, arena, &given, 4096);

    try std.testing.expectEqualStrings(
        "{\"count\":7,\"kind\":\"step\",\"weight\":null,\"inner\":{\"on\":true,\"level\":-1}}",
        try json_of(arena, piece, .answer),
    );
    try std.testing.expectEqualStrings(
        "{\"count\":7,\"kind\":\"step\",\"weight\":null,\"inner\":{\"on\":true,\"level\":-1}}",
        try json_of(arena, piece, .request),
    );
    try std.testing.expect(text_field(arena, piece, "type") == null);
    try std.testing.expectEqual(@as(u32, @sizeOf(Line)), value_bytes(piece));

    // A piece cut short, or one whose lengths do not add up, is not opened.
    try std.testing.expectError(error.Invalid, open(arena, piece[0 .. piece.len - 1]));
    try std.testing.expectError(error.Invalid, open(arena, piece[0..8]));

    // A value that lies outside the memory it came from is never kept.
    try std.testing.expectError(error.Invalid, keep(arena, arena, &given, 4097));
}

/// One of core's own values as a piece, described by its own type: what reaches an installed
/// plugin's operation with no JSON in between, its fields moved into the plugin's layout by
/// name (`transfer`), as a value another plugin handed over does.
pub fn typed_piece(comptime Shape: type, arena: std.mem.Allocator, value: *const Shape) Error![]u8 {
    std.debug.assert(@sizeOf(Shape) < 1 << 24);

    const laid_typed = @import("laid_typed.zig");
    const text = comptime shape_wire.describe(Shape);
    const described = try described_module.parse(arena, text);
    var laid: laid_module.Laid = .{};
    var layout: laid_module.Layout = .{
        .gpa = arena,
        .scratch = arena,
        .described = &described,
        .laid = &laid,
    };

    try layout.begin();
    try laid_typed.lay(Shape, &layout, Described.root, value, 0);

    return pieced(arena, text, &laid);
}

/// The value a piece holds, read into one of core's own types: fields by their names, ones
/// the type does not know left behind.
pub fn typed_of(comptime Shape: type, arena: std.mem.Allocator, piece: []const u8) Error!Shape {
    std.debug.assert(piece.len > 0);

    const given_typed = @import("given_typed.zig");
    const held = try open(arena, piece);
    var reading = held.given(arena);
    const window = try held.window(&reading);

    return given_typed.read(Shape, &reading, Described.root, window, .{
        .ignore_unknown = true,
        .absent = .null,
    });
}

/// The value a piece holds as a tree, read where it lies: no JSON written to be parsed. A
/// field that is not there is `null`.
pub fn tree_of(arena: std.mem.Allocator, piece: []const u8) Error!std.json.Value {
    std.debug.assert(piece.len > 0);

    return tree_absent(arena, piece, .null);
}

/// `tree_of`, a field that is not there left out of its object, as a request leaves it out
/// (`Form.request`).
pub fn tree_absent(
    arena: std.mem.Allocator,
    piece: []const u8,
    absent: given_module.Absent,
) Error!std.json.Value {
    std.debug.assert(piece.len > 0);

    const given_tree = @import("given_tree.zig");
    const held = try open(arena, piece);
    var reading = held.given(arena);
    const window = try held.window(&reading);

    return given_tree.of(&reading, Described.root, window, absent);
}

/// Whether a type of core's own can be described for a plugin: none of it reads its own
/// JSON in a way only it knows. One that does goes as JSON, written once.
pub fn describable(comptime Shape: type) bool {
    comptime {
        @setEvalBranchQuota(100_000);

        return describable_in(Shape, &.{});
    }
}

fn describable_in(comptime Shape: type, comptime seen: []const type) bool {
    comptime {
        std.debug.assert(seen.len <= 256);

        for (seen) |known| {
            if (known == Shape) {
                return true;
            }
        }

        if (Shape == std.json.Value) {
            return false;
        }

        const next = seen ++ [_]type{Shape};

        switch (@typeInfo(Shape)) {
            .@"struct" => |info| {
                if (@hasDecl(Shape, "publr_form")) {
                    // A struct lying as one of its fields hands over that field alone.
                    const lone = std.mem.eql(u8, @tagName(Shape.publr_form), "lone");
                    var crossing: u32 = 0;

                    for (info.field_types) |Field| {
                        crossing += @intFromBool(Field != void);
                    }

                    return !lone or crossing == 1;
                }

                if (info.layout == .@"packed") {
                    return false;
                }

                const reads_own = std.meta.hasFn(Shape, "jsonParse") or
                    std.meta.hasFn(Shape, "jsonParseFromValue");

                if (reads_own) {
                    return false;
                }

                for (info.field_types) |Field| {
                    if (!describable_in(Field, next)) {
                        return false;
                    }
                }

                return true;
            },
            .optional => |info| return describable_in(info.child, next),
            .pointer => |info| return describable_in(info.child, next),
            .array => |info| return describable_in(info.child, next),
            .@"union" => |info| {
                if (info.tag_type == null) {
                    return false;
                }

                for (info.field_types) |Field| {
                    if (!describable_in(Field, next)) {
                        return false;
                    }
                }

                return true;
            },
            .@"enum" => return !std.meta.hasFn(Shape, "jsonParse"),
            .int, .float, .bool, .void => return true,
            else => return false,
        }
    }
}

/// One of core's own values as a plugin takes it: laid out from the struct when its type
/// can be described, else its JSON, written once.
pub fn passed_of(
    comptime Shape: type,
    arena: std.mem.Allocator,
    value: *const Shape,
) error{ OutOfMemory, Invalid }!@import("../../sdk/sandboxed_plugins.zig").Passed {
    if (comptime describable(Shape)) {
        return .{
            .laid = typed_piece(Shape, arena, value) catch |err| {
                return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
            },
        };
    }

    return .{
        // JSON at the edge: a type that cannot be described crosses as its own JSON.
        .json = std.json.Stringify.valueAlloc(arena, value.*, .{}) catch return error.OutOfMemory,
    };
}

/// What a plugin answered, read into one of core's own types: from its layout, or its JSON.
pub fn answer_of(
    comptime Shape: type,
    arena: std.mem.Allocator,
    passed: @import("../../sdk/sandboxed_plugins.zig").Passed,
) error{ OutOfMemory, Invalid }!Shape {
    std.debug.assert(passed.bytes().len > 0);

    return switch (passed) {
        .laid => |piece| typed_of(Shape, arena, piece) catch |err| {
            return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
        },
        // A type that cannot be described was handed over as its own JSON (`passed_of`), and
        // comes back so when no hook changed it.
        // JSON at the edge: that type's own JSON, read the one way it can be.
        .json => |text| std.json.parseFromSliceLeaky(Shape, arena, text, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid,
    };
}

test "nothing answered reads as an empty object, told apart only by asking" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Defaults = struct {
        count: u32 = 2,
        note: ?[]const u8 = null,
    };

    try std.testing.expectEqualStrings("{}", try json_of(arena, nothing, .answer));
    try std.testing.expectEqual(@as(usize, 0), (try tree_of(arena, nothing)).object.count());
    try std.testing.expectEqual(@as(u32, 2), (try typed_of(Defaults, arena, nothing)).count);
    try std.testing.expect(is_nothing(nothing));
    try std.testing.expect(!is_nothing(try typed_piece(Defaults, arena, &.{})));
}
