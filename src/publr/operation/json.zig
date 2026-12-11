//! `publr.operation.Json`: a value whose shape comes with the data, as an operation's
//! `In` or `Out` holds it (a record's document, a query's result). Publr and an installed
//! plugin's module both hold it as its bytes, read where they lie (`publr.Value`): neither
//! writes or parses text to pass it on. A plugin works with one the same way wherever it
//! runs:
//!
//! ```zig
//! const facts = try record.document.as(Facts, ctx.arena());
//! const title = (try record.document.read(ctx.arena())).get("title");
//! const document = try Json.of(ctx.arena(), facts);
//! ```
const std = @import("std");
const builtin = @import("builtin");
const free_value = @import("../free_value.zig");
const free_json = @import("../../sdk/free_json.zig");
const free_typed = @import("../free_typed.zig");

pub const Error = error{ Invalid, OutOfMemory };

/// Whether this build is an installed plugin's module.
pub const sandboxed = builtin.cpu.arch == .wasm32 and builtin.os.tag == .freestanding;

/// The same in Publr and in an installed plugin's module: the value's own bytes. Publr
/// writes JSON from it only where it keeps or sends JSON (`jsonStringify`), and reads JSON
/// into it only there (`jsonParse`, `from_text`).
pub const Json = Laid;

/// How often a value was read from JSON text or written as it, counted in tests only: what
/// a test of the read path holds to zero between the database and the answer.
pub const counted = struct {
    pub var texts_read: u32 = 0;
    pub var texts_written: u32 = 0;
};

const label = "JSON (any value: `{ \"title\": \"Tea\" }`)";

/// As an installed plugin's module holds it: the value's own bytes, handed over as they
/// lie.
pub const Laid = struct {
    bytes: []const u8 = &.{@backingInt(free_value.Kind.null)},

    pub const publr_form = .free;
    pub const json_object = true;
    pub const json_label = label;
    pub const object: Laid = .{
        .bytes = &.{ @backingInt(free_value.Kind.map), 0, 0, 0, 0, 0, 0, 0, 0 },
    };

    pub fn written(json: Laid) []const u8 {
        return json.bytes;
    }

    /// Stored JSON (a setting, a kept answer) read into a value, once.
    pub fn from_text(arena: std.mem.Allocator, text: []const u8) Error!Laid {
        std.debug.assert(text.len > 0);

        if (builtin.is_test) {
            counted.texts_read += 1;
        }

        const made = try free_json.from_text(arena, text);

        return .{
            .bytes = made.bytes,
        };
    }

    /// What a form sent as JSON, read into a value: JSON that does not read is kept as the
    /// text it is, so the operation refuses it in its own words like any wrong value.
    pub fn from_form(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!Laid {
        std.debug.assert(text.len <= 1 << 30);

        if (text.len > 0) {
            if (from_text(arena, text)) |made| {
                return made;
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Invalid => {},
            }
        }

        var builder: @import("../free_builder.zig").Builder = .init(arena);

        builder.text(text) catch return error.OutOfMemory;

        const made = builder.done() catch return error.OutOfMemory;

        return .{
            .bytes = made.bytes,
        };
    }

    /// A tree Publr worked on (a record's document, assembled) as a value: no text between.
    pub fn from_tree(arena: std.mem.Allocator, tree_given: std.json.Value) Error!Laid {
        std.debug.assert(tree_given != .number_string or tree_given.number_string.len > 0);

        const made = free_json.from_tree(arena, tree_given) catch return error.OutOfMemory;

        return .{
            .bytes = made.bytes,
        };
    }

    /// Each tree as a value.
    pub fn from_trees(arena: std.mem.Allocator, trees: []const std.json.Value) Error![]Laid {
        std.debug.assert(trees.len <= 1 << 20);

        const made = arena.alloc(Laid, trees.len) catch return error.OutOfMemory;

        for (trees, made) |one, *slot| {
            slot.* = try from_tree(arena, one);
        }

        return made;
    }

    /// Each stored JSON text as a value.
    pub fn list(arena: std.mem.Allocator, texts: []const []const u8) Error![]Laid {
        std.debug.assert(texts.len <= 1 << 20);

        const made = arena.alloc(Laid, texts.len) catch return error.OutOfMemory;

        for (texts, made) |text, *slot| {
            slot.* = try from_text(arena, text);
        }

        return made;
    }

    /// It as a tree to work on; its texts stay where the value lies. Its bytes are well
    /// made by how every one is made (built, or checked as a plugin handed it over).
    pub fn tree(json: Laid, arena: std.mem.Allocator) error{OutOfMemory}!std.json.Value {
        std.debug.assert(json.bytes.len > 0);

        return free_json.tree_of(arena, .{
            .bytes = json.bytes,
        }) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => unreachable,
        };
    }

    /// It written as JSON: for what is kept as JSON or sent out as JSON, nothing else.
    pub fn to_text(json: Laid, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        std.debug.assert(json.bytes.len > 0);

        if (builtin.is_test) {
            counted.texts_written += 1;
        }

        return free_json.text_of(arena, .{
            .bytes = json.bytes,
        }) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => unreachable,
        };
    }

    /// Whether it holds nothing: never set, or null.
    pub fn is_null(json: Laid) bool {
        std.debug.assert(json.bytes.len <= 1 << 30);

        return json.bytes.len == 0 or json.bytes[0] == @backingInt(free_value.Kind.null);
    }

    /// An example written as JSON, read when the plugin is built.
    pub fn example_of(comptime text: []const u8) Laid {
        return .{
            .bytes = comptime @import("../../sdk/free_comptime.zig").of(text),
        };
    }

    pub fn of(arena: std.mem.Allocator, value: anytype) Error!Laid {
        const made = try free_typed.of(arena, value);

        std.debug.assert(made.bytes.len > 0);

        return .{
            .bytes = made.bytes,
        };
    }

    /// `value` as a record's document: a field holding nothing is left out.
    pub fn document(arena: std.mem.Allocator, value: anytype) Error!Laid {
        const made = try free_typed.document_of(arena, value);

        std.debug.assert(made.bytes.len > 0);

        return .{
            .bytes = made.bytes,
        };
    }

    pub fn as(json: Laid, comptime Shape: type, arena: std.mem.Allocator) Error!Shape {
        std.debug.assert(json.bytes.len > 0);

        return free_typed.as(Shape, arena, .{
            .bytes = json.bytes,
        });
    }

    pub fn read(json: Laid, arena: std.mem.Allocator) Error!free_value.Value {
        _ = arena;

        std.debug.assert(json.bytes.len > 0);

        return .{
            .bytes = json.bytes,
        };
    }

    pub fn from(arena: std.mem.Allocator, made: free_value.Value) Error!Laid {
        _ = arena;

        std.debug.assert(made.bytes.len > 0);

        return .{
            .bytes = made.bytes,
        };
    }

    /// For a plugin that keeps JSON of its own: written as the JSON it stands for.
    pub fn jsonStringify(json: Laid, writer: anytype) !void {
        std.debug.assert(json.bytes.len > 0);

        try writer.beginWriteRaw();
        free_json.write(writer.writer, .{
            .bytes = json.bytes,
        }) catch return error.WriteFailed;
        writer.endWriteRaw();
    }

    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) !Laid {
        const parsed = try std.json.Value.jsonParse(allocator, source, options);

        return jsonParseFromValue(allocator, parsed, options);
    }

    pub fn jsonParseFromValue(
        allocator: std.mem.Allocator,
        source: std.json.Value,
        options: std.json.ParseOptions,
    ) !Laid {
        std.debug.assert(options.max_value_len == null or options.max_value_len.? > 0);

        const made = free_json.from_tree(allocator, source) catch return error.OutOfMemory;

        return .{
            .bytes = made.bytes,
        };
    }
};

test "Json reads from text and from a value already parsed alike" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const memory = arena_state.allocator();
    const Line = struct {
        total: Laid,
    };
    const text = "{\"total\":{\"GBP\":1800}}";
    const from_text = try std.json.parseFromSliceLeaky(Line, memory, text, .{});
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, memory, text, .{});
    const from_value = try std.json.parseFromValueLeaky(Line, memory, parsed, .{});

    try std.testing.expectEqualStrings("{\"GBP\":1800}", try from_text.total.to_text(memory));
    try std.testing.expectEqualSlices(u8, from_text.total.bytes, from_value.total.bytes);
}

test "a plugin works with one the same way as a value" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Facts = struct {
        title: []const u8,
        count: u32 = 1,
    };
    const facts: Facts = .{
        .title = "Tea",
        .count = 3,
    };

    inline for (.{Laid}) |Form| {
        const json = try Form.of(arena, facts);
        const back = try json.as(Facts, arena);
        const held = try json.read(arena);

        try std.testing.expectEqualStrings("Tea", back.title);
        try std.testing.expectEqual(@as(u32, 3), back.count);
        try std.testing.expectEqual(@as(?i64, 3), held.get("count").?.int());
        try std.testing.expectEqualStrings("Tea", (try (try Form.from(arena, held)).as(
            Facts,
            arena,
        )).title);
    }
}
