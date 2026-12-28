//! What a merge would leave without its module: a plugin of the branch whose module is not in
//! the branch, which cannot be merged, and one unchanged whose module is missing in the copy
//! merged into, which stays installed and does not run there. Said before anything goes live.
const std = @import("std");
const publr = @import("../../publr/root.zig");
const shapes = @import("../../publr/operations/merge.zig");
const plugin_missing = @import("../../operations/plugin/missing.zig");
const compare = @import("compare.zig");
const rows = @import("rows.zig");
const unit_operations = @import("unit_operations.zig");
const units = @import("units.zig");

const Copy = units.Copy;

/// A plugin without its module.
pub const Missing = struct {
    /// Its unit, `plugin:<name>`.
    unit: []const u8,
    /// What brings it back (`plugin/missing.zig`), and the same with where to do it.
    text: []const u8,
    message: []const u8,
    /// The branch changes it, and no copy holds its module: merging it would fail.
    blocks: bool,
};

const Row = struct {
    version: []const u8 = "",
    hash: []const u8 = "",
};

/// The plugins of `from` (a copy, "" for the one answering) that merging `changes` into `into`
/// leaves without their module.
pub fn missing(
    ctx: *publr.Ctx,
    from: []const u8,
    into: []const u8,
    changes: []const shapes.Change,
) publr.Error![]const Missing {
    std.debug.assert(changes.len <= 1 << 24);

    return found_in(ctx, from, into, changes) catch |err| unit_operations.failed("modules", err);
}

fn found_in(
    ctx: *publr.Ctx,
    from_ref: []const u8,
    into_ref: []const u8,
    changes: []const shapes.Change,
) ![]const Missing {
    std.debug.assert(!std.mem.eql(u8, from_ref, into_ref));

    const here = try unit_operations.here_of(ctx);
    var from = try compare.open(here, from_ref);
    defer from.close();
    var into = try compare.open(here, into_ref);
    defer into.close();

    const arena = ctx.arena();
    const io = publr.Host.io(ctx);
    var found: std.ArrayList(Missing) = .empty;

    for (try rows.keys(from.copy.ctx, arena, .plugin)) |name| {
        const unit = try std.fmt.allocPrint(arena, "plugin:{s}", .{name});
        const own = (try rows.read(from.copy.ctx, arena, .plugin, name))[0];
        const moved = brought(changes, unit);
        const gone = if (moved)
            try gone_everywhere(io, arena, &.{ from.copy, into.copy }, own)
        else
            try gone_live(io, arena, into.copy, (try rows.read(
                into.copy.ctx,
                arena,
                .plugin,
                name,
            ))[0]);

        if (gone) {
            const text = try plugin_missing.text(arena, name, (try row_of(arena, own)).version);
            const place = if (moved) "the branch" else "the copy it merges into";

            try found.append(arena, .{
                .unit = unit,
                .text = text,
                .message = try std.fmt.allocPrint(arena, "{s} Do it in {s}.", .{ text, place }),
                .blocks = moved,
            });
        }
    }

    return found.items;
}

/// Whether the merge writes `unit` where it goes.
fn brought(changes: []const shapes.Change, unit: []const u8) bool {
    std.debug.assert(unit.len > 0);

    for (changes) |change| {
        if (std.mem.eql(u8, change.unit, unit)) {
            return !change.unchanged and !std.mem.eql(u8, change.change, "removed");
        }
    }

    return false;
}

/// Whether a module the plugin's row names (its own, the next, the previous) is in none of
/// `copies`, nor kept from an earlier look at one.
fn gone_everywhere(
    io: std.Io,
    arena: std.mem.Allocator,
    copies: []const Copy,
    plugin_rows: []const u8,
) !bool {
    std.debug.assert(copies.len > 0);

    for (try rows.module_hashes(arena, plugin_rows)) |hash| {
        const held = for (copies) |copy| {
            if (try holds(io, arena, copy, hash) or
                try there(io, arena, &.{ copy.blobs, hash }))
            {
                break true;
            }
        } else false;

        if (!held) {
            return true;
        }
    }

    return false;
}

/// Whether the plugin is installed in `copy` without the module it runs.
fn gone_live(io: std.Io, arena: std.mem.Allocator, copy: Copy, plugin_rows: []const u8) !bool {
    std.debug.assert(plugin_rows.len > 0);

    const row = try row_of(arena, plugin_rows);

    return row.hash.len > 0 and !try holds(io, arena, copy, row.hash);
}

fn row_of(arena: std.mem.Allocator, plugin_rows: []const u8) !Row {
    std.debug.assert(plugin_rows.len > 0);

    // JSON at the edge: a plugin's row as `project.get` answers it.
    const parsed = try std.json.parseFromSliceLeaky([]const Row, arena, plugin_rows, .{
        .ignore_unknown_fields = true,
    });

    return if (parsed.len > 0) parsed[0] else .{};
}

fn holds(io: std.Io, arena: std.mem.Allocator, copy: Copy, hash: []const u8) !bool {
    std.debug.assert(copy.data.len > 0);

    const file = try std.fmt.allocPrint(arena, "{s}.wasm", .{hash});

    return there(io, arena, &.{ copy.data, "plugins", file });
}

fn there(io: std.Io, arena: std.mem.Allocator, parts: []const []const u8) !bool {
    std.debug.assert(parts.len > 0);

    const path = try std.fs.path.join(arena, parts);

    std.Io.Dir.cwd().access(io, path, .{}) catch |err| return switch (err) {
        error.FileNotFound => false,
        else => err,
    };

    return true;
}

test "a plugin's module is looked for in both copies, and in what was kept of them" {
    const io = std.testing.io;
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try scratch.dir.realPathFileAlloc(io, ".", arena);
    const branch: Copy = .{
        .database = undefined,
        .ctx = undefined,
        .folder = try std.fs.path.join(arena, &.{ root, "work" }),
        .data = try std.fs.path.join(arena, &.{ root, "work", "data" }),
        .blobs = try std.fs.path.join(arena, &.{ root, "merge" }),
    };
    const live: Copy = .{
        .database = undefined,
        .ctx = undefined,
        .folder = root,
        .data = root,
        .blobs = branch.blobs,
    };
    const both: []const Copy = &.{ branch, live };
    const row = "[{\"name\":\"shop\",\"version\":\"0.2.1\",\"hash\":\"aa\",\"next_hash\":null}]";

    try std.testing.expect(try gone_everywhere(io, arena, both, row));
    try std.testing.expect(try gone_live(io, arena, live, row));
    try std.testing.expect(!try gone_live(io, arena, live, "[]"));

    try scratch.dir.createDirPath(io, "work/data/plugins");
    try scratch.dir.writeFile(io, .{
        .sub_path = "work/data/plugins/aa.wasm",
        .data = "module",
    });
    try std.testing.expect(!try gone_everywhere(io, arena, both, row));
    // The branch has it; the site it merges into still runs without it.
    try std.testing.expect(try gone_live(io, arena, live, row));
}

test "only a plugin the merge writes blocks it" {
    const changes = [_]shapes.Change{
        change_of("plugin:shop", "changed", false),
        change_of("plugin:old", "removed", false),
        change_of("plugin:same", "changed", true),
    };

    try std.testing.expect(brought(&changes, "plugin:shop"));
    try std.testing.expect(!brought(&changes, "plugin:old"));
    try std.testing.expect(!brought(&changes, "plugin:same"));
    try std.testing.expect(!brought(&changes, "plugin:other"));
}

fn change_of(unit: []const u8, change: []const u8, unchanged: bool) shapes.Change {
    std.debug.assert(unit.len > 0);

    return .{
        .unit = unit,
        .label = unit,
        .kind = "structure",
        .group = "Plugins",
        .change = change,
        .unchanged = unchanged,
    };
}
