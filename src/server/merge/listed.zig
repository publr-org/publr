//! Every unit a copy holds: its rows' units through `project.get`, its apps' and plugins'
//! folders, `publr.zon`, its tests.
const std = @import("std");
const publr = @import("../../publr/root.zig");
const reach = @import("reach.zig");
const rows = @import("rows.zig");
const units = @import("units.zig");

const Copy = units.Copy;
const Kind = units.Kind;
const Unit = units.Unit;
const capture = units.capture;

/// Every unit a copy holds.
pub fn list(io: std.Io, arena: std.mem.Allocator, copy: Copy) ![]const Unit {
    std.debug.assert(copy.folder.len > 0);

    var found: std.ArrayList(Unit) = .empty;

    for ([_]Kind{ .content_type, .taxonomy, .field_group, .plugin, .term, .record }) |kind| {
        for (try rows.keys(copy.ctx, arena, kind)) |key| {
            try found.append(arena, .{
                .kind = kind,
                .key = key,
            });
        }
    }

    try in_folders(io, arena, copy, &found);

    return found.items;
}

/// The units a copy keeps as files: its apps, plugins' sources, `publr.zon` and its tests.
/// A handful, read off the folder; no row is read.
pub fn folder_list(io: std.Io, arena: std.mem.Allocator, copy: Copy) ![]const Unit {
    std.debug.assert(copy.folder.len > 0);

    var found: std.ArrayList(Unit) = .empty;

    try in_folders(io, arena, copy, &found);

    return found.items;
}

fn in_folders(
    io: std.Io,
    arena: std.mem.Allocator,
    copy: Copy,
    found: *std.ArrayList(Unit),
) !void {
    std.debug.assert(copy.folder.len > 0);

    for ([_]Kind{ .plugin, .app }) |kind| {
        for (try folders(io, arena, copy.folder, if (kind == .app) "apps" else "plugins")) |key| {
            if (!contains(found.items, kind, key)) {
                try found.append(arena, .{
                    .kind = kind,
                    .key = key,
                });
            }
        }
    }

    for (units.project_files) |name| {
        const path = try std.fs.path.join(arena, &.{ copy.folder, name });

        if (std.Io.Dir.cwd().access(io, path, .{})) |_| {
            try found.append(arena, .{
                .kind = .file,
                .key = name,
            });
        } else |_| {}
    }
}

pub fn contains(listed: []const Unit, kind: Kind, key: []const u8) bool {
    std.debug.assert(key.len > 0);

    for (listed) |unit| {
        if (unit.kind == kind and std.mem.eql(u8, unit.key, key)) {
            return true;
        }
    }

    return false;
}

fn folders(
    io: std.Io,
    arena: std.mem.Allocator,
    folder: []const u8,
    name: []const u8,
) ![]const []const u8 {
    std.debug.assert(name.len > 0);

    const path = try std.fs.path.join(arena, &.{ folder, name });
    var dir = std.Io.Dir.cwd().openDir(io, path, .{
        .iterate = true,
    }) catch return &.{};
    defer dir.close(io);
    var found: std.ArrayList([]const u8) = .empty;
    var iterator = dir.iterate();

    while (try iterator.next(io)) |entry| {
        const usable = entry.kind == .directory or entry.kind == .sym_link;

        if (usable and entry.name[0] != '.' and found.items.len < 1024) {
            try found.append(arena, try arena.dupe(u8, entry.name));
        }
    }

    return found.items;
}

/// The `"id"` an answer names first.
fn id_in(answer: []const u8) []const u8 {
    std.debug.assert(answer.len <= 1 << 24);

    const marker = "\"id\":\"";
    const start = (std.mem.indexOf(u8, answer, marker) orelse return "") + marker.len;
    const end = std.mem.indexOfScalarPos(u8, answer, start, '"') orelse return "";

    return answer[start..end];
}

test "units captured, listed and named through project.get, here and on another copy" {
    const labels = @import("labels.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();
    const io = std.testing.io;
    const folder = try scratch.dir.realPathFileAlloc(io, ".", arena);
    var site: publr.testing.Site = undefined;
    try site.init();
    defer site.deinit();

    _ = try site.json(.admin, "content_type.create", "{\"definition\":{\"handle\":\"post\"," ++
        "\"name\":\"Post\",\"fields\":[{\"name\":\"title\",\"label\":\"Title\"," ++
        "\"kind\":\"string\"}," ++
        "{\"name\":\"count\",\"label\":\"Count\",\"kind\":\"integer\"}]}}");

    const created = try site.json(.admin, "record.create", "{\"type\":\"post\",\"document\":" ++
        "{\"title\":\"Hello\",\"count\":7}}");
    const id = try arena.dupe(u8, id_in(created));
    const ctx = try site.ctx(.{
        .plugin = .{
            .name = "merge",
        },
    });
    const copy: Copy = .{
        .database = publr.Host.database(ctx),
        .ctx = ctx,
        .folder = folder,
        .data = folder,
        .blobs = folder,
    };
    const record: Unit = .{
        .kind = .record,
        .key = id,
    };
    const post: Unit = .{
        .kind = .content_type,
        .key = "post",
    };
    const record_state = try capture(io, arena, copy, record);
    const post_state = try capture(io, arena, copy, post);

    try std.testing.expect(id.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, record_state, "\"value\":7") != null);
    // Search text is made from the values: never captured.
    try std.testing.expect(std.mem.indexOf(u8, record_state, "record_search") == null);
    try std.testing.expect(std.mem.indexOf(u8, post_state, "field_groups") != null);
    try std.testing.expect(std.mem.indexOf(u8, post_state, "\"handle\":\"post\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, post_state, "\"files\":{}") != null);
    try std.testing.expect(record.has_rows() and !record.has_files());

    const here = try list(io, arena, copy);

    try std.testing.expect(contains(here, .record, id));
    try std.testing.expect(contains(here, .content_type, "post"));
    try std.testing.expectEqualStrings("post · Hello", (try labels.of(arena, ctx, record)).label);
    try std.testing.expectEqualStrings("Hello", (try labels.card(arena, ctx, id)).?.title);
    const title_part = try labels.part(arena, &.{ctx}, record, "record_values#live.title");

    try std.testing.expectEqualStrings("Title", title_part.label);
    try std.testing.expectEqual(@as(usize, 2), (try labels.field_order(arena, ctx, record)).len);

    // Another copy of the site, opened beside this one, read through its own ctx.
    const path = try std.fs.path.join(arena, &.{ folder, "other.db" });
    const other_database = try site.new_database(arena, try arena.dupeSentinel(u8, path, 0));
    defer other_database.close(arena);

    try other_database.run("INSERT INTO content_types VALUES ('t2', 'page', 'Page', 'file', " ++
        "0, 0, 'form', '{}', '{}', 1, 1)");

    const other: Copy = .{
        .database = other_database,
        .ctx = try reach.on(ctx, other_database),
        .folder = folder,
        .data = folder,
        .blobs = folder,
    };
    const there = try list(io, arena, other);

    try std.testing.expectEqualStrings("", try capture(io, arena, other, record));
    try std.testing.expectEqualStrings("", try capture(io, arena, other, post));
    try std.testing.expect(contains(there, .content_type, "page"));
    try std.testing.expect(!contains(there, .content_type, "post"));
    try std.testing.expect(!contains(there, .record, id));
    try std.testing.expect(try labels.card(arena, other.ctx, id) == null);
    const unknown = try labels.of(arena, other.ctx, record);

    try std.testing.expect(std.mem.startsWith(u8, unknown.label, "record "));
    // Reading there left this copy's own calls as they were.
    try std.testing.expectEqualStrings(post_state, try capture(io, arena, copy, post));
}

test "a record of many fields is labelled part by part from its type read once" {
    const labels = @import("labels.zig");
    const fields_count = 40;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var site: publr.testing.Site = undefined;
    try site.init();
    defer site.deinit();

    var definition: std.ArrayList(u8) = .empty;

    try definition.appendSlice(arena, "{\"definition\":{\"handle\":\"home\",\"name\":\"Home\"," ++
        "\"fields\":[");

    for (0..fields_count) |index| {
        const comma = if (index == 0) "" else ",";

        try definition.print(arena, "{s}{{\"name\":\"f{d}\",\"label\":\"Field {d}\"," ++
            "\"kind\":\"string\"}}", .{ comma, index, index });
    }

    try definition.appendSlice(arena, "]}}");
    _ = try site.json(.admin, "content_type.create", definition.items);

    const created = try site.json(.admin, "record.create", "{\"type\":\"home\",\"document\":" ++
        "{\"f0\":\"Stepwise\"}}");
    const ctx = try site.ctx(.{
        .plugin = .{
            .name = "merge",
        },
    });
    const record: Unit = .{
        .kind = .record,
        .key = try arena.dupe(u8, id_in(created)),
    };
    // Read once for the unit; every part's label then reads nothing more.
    const types = try labels.types_of(arena, &.{ ctx, ctx }, record);

    try std.testing.expectEqual(@as(usize, 2), types.len);
    try std.testing.expect(types[0] != null);

    for (0..fields_count) |index| {
        const part = try std.fmt.allocPrint(arena, "record_values#live.f{d}", .{index});
        const label = try std.fmt.allocPrint(arena, "Field {d}", .{index});
        const named = try labels.part_in(arena, types, record, part);

        try std.testing.expectEqualStrings(label, named.label);
        try std.testing.expectEqualStrings("text", named.mode);
    }
}
