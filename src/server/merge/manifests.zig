//! An installed plugin's manifests in a merge. A merge reads and compares a plugin's row
//! without them (`stored_rows`' `follows`): each is the custom section `publr` of the module
//! its hash names, hundreds of kilobytes for a large plugin. Writing a row whose module this
//! copy has never had, the manifest is read from that module, which the merge has just put
//! in place: section by section, keeping only the manifest, as a module may be megabytes.
const std = @import("std");
const plugin_manifest = @import("../../sdk/plugin/manifest.zig");

/// The row's manifest columns and the hash each one is the module's of.
/// A manifest column and the hash column naming its module.
pub const Slot = struct {
    column: []const u8,
    from: []const u8,
};

pub const slots = [_]Slot{
    .{
        .column = "manifest",
        .from = "hash",
    },
    .{
        .column = "next_manifest",
        .from = "next_hash",
    },
    .{
        .column = "previous_manifest",
        .from = "previous_hash",
    },
};

const custom_id: u8 = 0;
const manifest_bytes_max: u32 = 16 << 20;
const read_buffer_bytes: u32 = 64 << 10;

pub const Error = error{ Malformed, NoManifest, OutOfMemory } || std.Io.File.OpenError ||
    std.Io.Reader.Error;

/// The manifest of the module at `path`, in `arena`.
pub fn of_module(io: std.Io, arena: std.mem.Allocator, path: []const u8) Error![]const u8 {
    std.debug.assert(path.len > 0);

    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);

    var buffer: [read_buffer_bytes]u8 = undefined;
    var file_reader = file.reader(io, &buffer);

    return in_sections(arena, &file_reader.interface);
}

/// The plugin's row in `rows` (`{"sandboxed_plugins":[{…}]}`) given each manifest its module
/// carries whose hash the row this copy has now (`before`, its own rows) does not name: the
/// others this copy holds already, and its put takes them from there. `folder` is the copy's,
/// where the merge put the modules (`data/plugins/<hash>.wasm`).
pub fn supply(
    io: std.Io,
    arena: std.mem.Allocator,
    folder: []const u8,
    rows: *std.json.ObjectMap,
    before: ?std.json.ObjectMap,
) Error!void {
    std.debug.assert(folder.len > 0);

    const own = rows.get("sandboxed_plugins") orelse return;

    if (own != .array or own.array.items.len != 1 or own.array.items[0] != .object) {
        return;
    }

    const row = &own.array.items[0].object;

    for (slots) |slot| {
        const hash = text_of(row.get(slot.from)) orelse continue;

        if (text_of(row.get(slot.column)) != null or named_before(before, hash)) {
            continue;
        }

        const name = try std.fmt.allocPrint(arena, "{s}.wasm", .{hash});
        const path = try std.fs.path.join(arena, &.{ folder, "data", "plugins", name });

        try row.put(arena, slot.column, .{
            .string = try of_module(io, arena, path),
        });
    }
}

/// Whether the plugin's row here names the module `hash` in any of its slots.
fn named_before(before: ?std.json.ObjectMap, hash: []const u8) bool {
    std.debug.assert(hash.len > 0);

    const tables = before orelse return false;
    const own = tables.get("sandboxed_plugins") orelse return false;

    if (own != .array) {
        return false;
    }

    for (own.array.items) |row| {
        if (row != .object) {
            continue;
        }

        for (slots) |slot| {
            const named = text_of(row.object.get(slot.from)) orelse continue;

            if (std.mem.eql(u8, named, hash)) {
                return true;
            }
        }
    }

    return false;
}

fn text_of(value: ?std.json.Value) ?[]const u8 {
    const given = value orelse return null;
    const text = switch (given) {
        .string => |string| string,
        else => return null,
    };

    std.debug.assert(text.len <= manifest_bytes_max * 2);

    return if (text.len > 0) text else null;
}

/// The payload of the custom section `publr` among the module's sections, read one by one.
fn in_sections(arena: std.mem.Allocator, reader: *std.Io.Reader) Error![]const u8 {
    std.debug.assert(plugin_manifest.section_name.len < 128);

    var header: [8]u8 = undefined;

    reader.readSliceAll(&header) catch |err| return ended(err);

    if (!std.mem.eql(u8, header[0..4], "\x00asm")) {
        return error.Malformed;
    }

    while (true) {
        const id = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => return error.NoManifest,
            else => |other| return other,
        };
        // Dropped error: a size that does not read, or runs past the file, is no module.
        const size = reader.takeLeb128(u32) catch return error.Malformed;

        if (id != custom_id) {
            reader.discardAll64(size) catch |err| return ended(err);
            continue;
        }

        // Dropped error: a name's length that does not read is no module.
        const name_len = reader.takeLeb128(u32) catch return error.Malformed;
        const used = leb_len(name_len) + name_len;

        if (used > size) {
            return error.Malformed;
        }

        const wanted = plugin_manifest.section_name;
        const named = name_len == wanted.len and
            std.mem.eql(u8, reader.take(name_len) catch |err| return ended(err), wanted);

        if (!named) {
            const left = if (name_len == wanted.len) size - used else size - leb_len(name_len);

            reader.discardAll64(left) catch |err| return ended(err);
            continue;
        }

        const payload_len = size - used;

        if (payload_len > manifest_bytes_max) {
            return error.Malformed;
        }

        const payload = try arena.alloc(u8, payload_len);

        reader.readSliceAll(payload) catch |err| return ended(err);

        return payload;
    }
}

/// A module that ends in the middle of a section is no module.
fn ended(err: std.Io.Reader.Error) Error {
    return switch (err) {
        error.EndOfStream => error.Malformed,
        else => |other| other,
    };
}

/// How many bytes `value` takes as an unsigned LEB128.
fn leb_len(value: u32) u32 {
    var left = value;
    var count: u32 = 1;

    while (left >= 0x80) : (count += 1) {
        left >>= 7;
    }

    std.debug.assert(count <= 5);

    return count;
}

fn module_with(arena: std.mem.Allocator, sections: []const []const u8) ![]const u8 {
    std.debug.assert(sections.len > 0);

    var bytes: std.ArrayList(u8) = .empty;

    try bytes.appendSlice(arena, "\x00asm\x01\x00\x00\x00");

    for (sections) |section| {
        try bytes.appendSlice(arena, section);
    }

    return bytes.items;
}

test "a module's manifest is read past the sections before it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A type section, a custom section of another name, then `publr`.
    const bytes = try module_with(arena, &.{
        "\x01\x04\x01\x60\x00\x00",
        "\x00\x07\x04name\xaa\xbb",
        "\x00\x0d\x05publr{\"a\":1}",
    });
    var reader: std.Io.Reader = .fixed(bytes);

    try std.testing.expectEqualStrings("{\"a\":1}", try in_sections(arena, &reader));
}

test "a module without a manifest, or cut short, says so" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const without = try module_with(arena, &.{"\x00\x07\x04publ\xaa\xbb"});
    var reader: std.Io.Reader = .fixed(without);

    try std.testing.expectError(error.NoManifest, in_sections(arena, &reader));

    const cut = try module_with(arena, &.{"\x00\x20\x05publr{"});
    var cut_reader: std.Io.Reader = .fixed(cut);

    try std.testing.expectError(error.Malformed, in_sections(arena, &cut_reader));
    try std.testing.expectEqual(1, leb_len(127));
    try std.testing.expectEqual(2, leb_len(128));
}
