//! A unit's files as people compare them: each by its path inside the app or plugin, its
//! text read from what was kept by hash, compared line by line. A file that is not text, or
//! too long for one page, is said by its size. The hash stays each value's JSON: choosing a
//! side keeps a file's hash, never its text.
const std = @import("std");
const files = @import("files.zig");
const units = @import("units.zig");
const merge = @import("three_way.zig");
const interface = @import("../../publr/operations/merge.zig");

/// Above this a file is said by its size. Everything a unit's files read on one page stops
/// at `unit_bytes_max`: an admin page has 4 MiB for all it reads and draws.
const file_bytes_max: u32 = 64 << 10;
const unit_bytes_max: u32 = 512 << 10;

pub const prefix = "file:";

/// Where the files' contents are kept, and what this page has read of them so far.
pub const Reader = struct {
    io: std.Io,
    blobs: []const u8,
    read_bytes: u32 = 0,
};

pub fn is_file(name: []const u8) bool {
    return std.mem.startsWith(u8, name, prefix);
}

/// One file changed, as a part: `lines`, its values each side's hash with the file's text.
pub fn part(
    arena: std.mem.Allocator,
    reader: *Reader,
    unit: units.Unit,
    name: []const u8,
    state: []const u8,
    sides: [3]?std.json.Value,
) !interface.Part {
    std.debug.assert(is_file(name));
    std.debug.assert(state.len > 0);

    const names = [_][]const u8{ "base", "ours", "theirs" };
    var values: std.ArrayList(interface.Value) = .empty;

    for (names, sides) |side, value| {
        for (try merge.values_of(arena, value)) |hash| {
            if (hash != .string) {
                continue;
            }

            try values.append(arena, .{
                .side = side,
                .json = try std.json.Stringify.valueAlloc(arena, hash, .{}),
                .text = try text_of(arena, reader, hash.string),
            });
        }
    }

    return .{
        .part = name,
        .label = try label_of(arena, unit, name[prefix.len..]),
        .mode = "lines",
        .state = state,
        .values = values.items,
    };
}

/// The path inside the unit's folder: `content/index.publr` for `apps/www/content/index.publr`.
fn label_of(arena: std.mem.Allocator, unit: units.Unit, path: []const u8) ![]const u8 {
    std.debug.assert(path.len > 0);

    const root = try units.root_of(arena, unit) orelse return path;
    const inside = path.len > root.len + 1 and std.mem.startsWith(u8, path, root) and
        path[root.len] == '/';

    return if (inside) path[root.len + 1 ..] else path;
}

/// The file's text, or what it is when it cannot be shown as text.
fn text_of(arena: std.mem.Allocator, reader: *Reader, hash: []const u8) ![]const u8 {
    std.debug.assert(reader.blobs.len > 0);
    std.debug.assert(reader.read_bytes <= unit_bytes_max);

    if (hash.len != files.hash_len) {
        return "Contents not kept in this copy";
    }

    const cwd = std.Io.Dir.cwd();
    const path = try std.fs.path.join(arena, &.{ reader.blobs, hash });
    const stat = cwd.statFile(reader.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return "Contents not kept in this copy",
        else => return err,
    };
    const size = try size_text(arena, stat.size);

    if (stat.size > file_bytes_max) {
        return std.fmt.allocPrint(arena, "A file of {s}, too long to show here", .{size});
    }

    if (reader.read_bytes + stat.size > unit_bytes_max) {
        const said = "A file of {s}, not shown: too much changed to show at once";

        return std.fmt.allocPrint(arena, said, .{size});
    }

    const bytes = try cwd.readFileAlloc(reader.io, path, arena, .limited(file_bytes_max + 1));

    reader.read_bytes += @intCast(bytes.len);

    if (std.mem.indexOfScalar(u8, bytes, 0) != null or !std.unicode.utf8ValidateSlice(bytes)) {
        return std.fmt.allocPrint(arena, "Binary file, {s}", .{size});
    }

    return bytes;
}

fn size_text(arena: std.mem.Allocator, size: u64) ![]const u8 {
    std.debug.assert(size <= std.math.maxInt(u32) * 2);

    if (size < 1024) {
        return std.fmt.allocPrint(arena, "{d} bytes", .{size});
    }

    if (size < 1 << 20) {
        return std.fmt.allocPrint(arena, "{d} KB", .{(size + 1023) / 1024});
    }

    return std.fmt.allocPrint(arena, "{d:.1} MB", .{@as(f64, @floatFromInt(size)) / (1 << 20)});
}

test "a file is named by its path inside its app" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const www: units.Unit = .{
        .kind = .app,
        .key = "www",
    };
    const zon: units.Unit = .{
        .kind = .file,
        .key = "publr.zon",
    };

    const page = try label_of(arena, www, "apps/www/content/index.publr");

    try std.testing.expectEqualStrings("content/index.publr", page);
    try std.testing.expectEqualStrings("apps/wwwx/a", try label_of(arena, www, "apps/wwwx/a"));
    try std.testing.expectEqualStrings("publr.zon", try label_of(arena, zon, "publr.zon"));
    try std.testing.expectEqualStrings("12 bytes", try size_text(arena, 12));
    try std.testing.expectEqualStrings("2 KB", try size_text(arena, 1500));
}

test "a file's text is read from what was kept, a binary or long one said by its size" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();
    const io = std.testing.io;
    const blobs = try scratch.dir.realPathFileAlloc(io, ".", arena);
    const text_hash = files.hash_of("hello\n");
    const binary_hash = files.hash_of("a\x00b");

    try scratch.dir.writeFile(io, .{
        .sub_path = &text_hash,
        .data = "hello\n",
    });
    try scratch.dir.writeFile(io, .{
        .sub_path = &binary_hash,
        .data = "a\x00b",
    });

    var reader: Reader = .{
        .io = io,
        .blobs = blobs,
    };

    try std.testing.expectEqualStrings("hello\n", try text_of(arena, &reader, &text_hash));
    const binary = try text_of(arena, &reader, &binary_hash);
    const missing = try text_of(arena, &reader, &files.hash_of("x"));

    try std.testing.expectEqualStrings("Binary file, 3 bytes", binary);
    try std.testing.expectEqualStrings("Contents not kept in this copy", missing);
    try std.testing.expectEqual(@as(u32, 9), reader.read_bytes);
}
