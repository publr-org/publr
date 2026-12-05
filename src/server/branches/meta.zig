//! What each copy of the site records about itself (`data/environment.zon` in its folder:
//! its kind, its display name, its role, what it was made from).
const std = @import("std");
const place = @import("place.zig");

pub const meta_path = "data/environment.zon";
pub const title_len_max: u32 = 80;
const file_bytes_max: u32 = 1024;

pub const Kind = enum { environment, branch };

/// An environment's purpose; a branch has none.
pub const Role = enum { staging, development, none };

pub const Meta = struct {
    kind: Kind,
    /// The name people read ("Holiday 2026"); its slug names the folder.
    title: []const u8,
    role: Role = .none,
    /// The slug of the copy it was made from; empty for production.
    from: []const u8 = "",
    created_at_ms: i64 = 0,
    /// The device that made it; empty when a person did.
    made_by: []const u8 = "",
};

/// Production's record when it has none written: the site itself, staging once another
/// copy is live.
pub const production_meta: Meta = .{
    .kind = .environment,
    .title = "Production",
    .role = .staging,
};

/// A folder's record; `fallback` when the file is not there.
pub fn read(io: std.Io, arena: std.mem.Allocator, folder: []const u8, fallback: Meta) !Meta {
    std.debug.assert(folder.len > 0);

    const text = try read_file(io, arena, folder, meta_path) orelse return fallback;
    // One copy's unreadable record (cut short by a crash) never hides the others: it is
    // listed by its folder, to be looked at or removed.
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const meta = std.zon.parse.fromSlice(Meta, .{
        .gpa = arena,
        .arena = arena,
        .source = text,
        .diagnostics = &diagnostics,
    }) catch |err| {
        std.log.info("branches: {s}/{s} unreadable ({t}); listed by its folder", .{
            folder,
            meta_path,
            err,
        });
        return fallback;
    };

    if (meta.title.len == 0) {
        return fallback;
    }

    return meta;
}

pub fn write(io: std.Io, arena: std.mem.Allocator, folder: []const u8, meta: Meta) !void {
    std.debug.assert(meta.title.len > 0 and meta.title.len <= title_len_max);
    std.debug.assert(meta.kind == .environment or meta.role == .none);

    var text: std.Io.Writer.Allocating = .init(arena);

    try std.zon.stringify.serialize(meta, .{}, &text.writer);
    try text.writer.writeAll("\n");
    try write_file(io, arena, folder, meta_path, text.written());
}

/// The slug a display name gives: lowercase letters and digits, anything else one dash,
/// none at either end; null when nothing is left or it is longer than a name may be.
pub fn slug_of(arena: std.mem.Allocator, title: []const u8) !?[]const u8 {
    std.debug.assert(place.name_len_max > 0);

    if (title.len == 0 or title.len > title_len_max) {
        return null;
    }

    var slug: std.ArrayList(u8) = .empty;
    var dash = false;

    for (title) |char| {
        const lower = std.ascii.toLower(char);

        if (std.ascii.isAlphanumeric(lower) and lower < 0x80) {
            if (dash and slug.items.len > 0) {
                try slug.append(arena, '-');
            }

            try slug.append(arena, lower);
            dash = false;
        } else {
            dash = true;
        }
    }

    const done = slug.items;

    if (done.len == 0 or done.len > place.name_len_max) {
        return null;
    }

    std.debug.assert(done[0] != '-' and done[done.len - 1] != '-');

    return done;
}

fn read_file(
    io: std.Io,
    arena: std.mem.Allocator,
    folder: []const u8,
    relative: []const u8,
) !?[:0]const u8 {
    std.debug.assert(relative.len > 0);

    const path = try std.fs.path.join(arena, &.{ folder, relative });
    const limit: std.Io.Limit = .limited(file_bytes_max);
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, limit) catch |err| {
        return if (err == error.FileNotFound) null else err;
    };

    std.debug.assert(text.len <= file_bytes_max);

    return try arena.dupeSentinel(u8, text, 0);
}

fn write_file(
    io: std.Io,
    arena: std.mem.Allocator,
    folder: []const u8,
    relative: []const u8,
    text: []const u8,
) !void {
    std.debug.assert(text.len <= file_bytes_max);

    const path = try std.fs.path.join(arena, &.{ folder, relative });
    // Written beside, synced, then renamed in: a crash leaves the old record or the new
    // one, never an empty file.
    var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{
        .make_path = true,
        .replace = true,
    });
    defer file.deinit(io);

    try file.file.writeStreamingAll(io, text);
    try file.file.sync(io);
    try file.replace(io);
}

test "an empty record is read as its fallback; a record is written whole" {
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    const folder = try scratch.dir.realPathFileAlloc(io, ".", arena);

    try scratch.dir.createDirPath(io, "data");
    try scratch.dir.writeFile(io, .{
        .sub_path = meta_path,
        .data = "",
    });

    const fallback: Meta = .{
        .kind = .branch,
        .title = "crumb-co",
    };

    try std.testing.expectEqualStrings("crumb-co", (try read(io, arena, folder, fallback)).title);

    try write(io, arena, folder, .{
        .kind = .branch,
        .title = "Crumb & Co",
    });
    try std.testing.expectEqualStrings("Crumb & Co", (try read(io, arena, folder, fallback)).title);
}

test "a display name gives its slug" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("holiday-2026", (try slug_of(arena, "Holiday 2026")).?);
    try std.testing.expectEqualStrings("add-courses", (try slug_of(arena, "  Add  courses! ")).?);
    try std.testing.expectEqualStrings("a-b", (try slug_of(arena, "a--b")).?);
    try std.testing.expect(try slug_of(arena, "") == null);
    try std.testing.expect(try slug_of(arena, "!!!") == null);
    try std.testing.expect(try slug_of(arena, &@as([81]u8, @splat('x'))) == null);
}

test "a record reads back as written, production's when none is" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();
    const io = std.testing.io;
    const folder = try scratch.dir.realPathFileAlloc(io, ".", arena);

    const unwritten = try read(io, arena, folder, production_meta);
    try std.testing.expectEqualStrings("Production", unwritten.title);

    try write(io, arena, folder, .{
        .kind = .environment,
        .title = "Holiday 2026",
        .role = .development,
        .from = "production",
        .created_at_ms = 42,
    });

    const meta = try read(io, arena, folder, production_meta);
    try std.testing.expectEqualStrings("Holiday 2026", meta.title);
    try std.testing.expectEqual(Role.development, meta.role);
    try std.testing.expectEqual(@as(i64, 42), meta.created_at_ms);
}
