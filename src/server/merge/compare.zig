//! What one copy changed since another (a branch since its base), each unit in three states
//! (the base, theirs, ours: the copy answering) and merged three ways: what a merge
//! reviews and applies. Other copies' databases are opened beside this one's and closed
//! again; their files' contents are kept here, so what is merged can be written.
const std = @import("std");
const publr = @import("../../publr/root.zig");
const reach = @import("reach.zig");
const branches = @import("../../operations/branch.zig");
const units = @import("units.zig");
const listed = @import("listed.zig");
const merge = @import("three_way.zig");
const labels = @import("labels.zig");
const engine = @import("engine.zig");
const settle = @import("settle.zig");
const held = @import("held.zig");
const state_module = @import("state.zig");
const interface = @import("../../publr/operations/merge.zig");

const Here = engine.Here;
const Unit = units.Unit;
const changes_max: u32 = interface.changes_max;

/// A copy opened to read: its own connection, unless it is the copy answering.
pub const Opened = struct {
    copy: units.Copy,
    owned: ?publr.Host.Database = null,
    /// Where `owned` was opened.
    memory: ?std.mem.Allocator = null,

    pub fn close(opened: *Opened) void {
        if (opened.owned) |connection| {
            connection.close(opened.memory.?);
        }
    }
};

pub fn changes(
    here: Here,
    from_ref: []const u8,
    to_ref: []const u8,
    into_ref: []const u8,
) ![]const interface.Change {
    std.debug.assert(here.state.name.len > 0);

    var from = try open(here, from_ref);
    defer from.close();
    var to = try open(here, to_ref);
    defer to.close();
    var into = try open(here, into_ref);
    defer into.close();

    const arena = here.ctx.arena();
    var all: std.ArrayList(Unit) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;

    for ([_]units.Copy{ from.copy, to.copy }) |side| {
        for (try listed.list(publr.Host.io(here.ctx), arena, side)) |unit| {
            const entry = try seen.getOrPut(arena, try unit.text(arena));

            if (!entry.found_existing) {
                try all.append(arena, unit);
            }
        }
    }

    std.debug.assert(all.items.len == seen.count());

    // Each unit is captured and merged in the scratch, let go before the next; only what
    // the change says is kept.
    var found: std.ArrayList(interface.Change) = .empty;

    for (all.items) |unit| {
        var step = here.ctx.scope();
        defer step.end();

        const scoped = here.in_step(&step);

        if (found.items.len == changes_max) {
            return error.TooManyChanges;
        }

        if (try change_of(scoped, .{
            .from = from.copy,
            .to = to.copy,
            .into = into.copy,
        }, unit)) |change| {
            try found.append(arena, change);
        }
    }

    return found.items;
}

/// The three copies a change is read from: its base, its side, and the one it merges into.
const Copies = struct {
    from: units.Copy,
    to: units.Copy,
    into: units.Copy,
};

fn change_of(here: Here, copies: Copies, unit: Unit) !?interface.Change {
    std.debug.assert(unit.key.len > 0);
    std.debug.assert(here.step != null);

    const from = copies.from;
    const to = copies.to;

    const arena = here.kept();
    const working = here.transient();
    const io = publr.Host.io(here.ctx);
    const base_kept = try units.capture(io, working, from, unit);
    const theirs = try units.capture(io, working, to, unit);

    if (std.mem.eql(u8, base_kept, theirs)) {
        return null;
    }

    const ours = try units.capture(io, working, copies.into, unit);
    const base = try common_base(working, .{
        .from = from.database,
        .to = to.database,
        .into = copies.into.database,
    }, unit, .{
        .base = base_kept,
        .ours = ours,
        .theirs = theirs,
    });
    const merged = try merge.three_way(working, unit.kind, base, ours, theirs);
    const source = if (theirs.len > 0) to.ctx else from.ctx;
    const named = try labels.of(working, source, unit);
    const parts = try settle.conflicts_of(
        working,
        &.{ copies.into.ctx, to.ctx, from.ctx },
        unit,
        merged.parts,
    );

    return .{
        .unit = try unit.text(arena),
        .label = try arena.dupe(u8, named.label),
        .kind = if (unit.is_content()) "content" else "structure",
        .group = try arena.dupe(u8, named.group),
        .change = if (base.len == 0) "added" else if (theirs.len == 0) "removed" else "changed",
        .detail = try arena.dupe(u8, try detail_of(here, unit, base, theirs)),
        .base = try engine.keep(here, base),
        .theirs = try engine.keep(here, theirs),
        .ours = try engine.keep(here, ours),
        .merged = try engine.keep(here, merged.state),
        .conflicts = try engine.kept_strings(arena, merged.conflicts),
        .conflict_parts = try kept_conflicts(arena, parts),
        .unchanged = merged.unchanged,
    };
}

/// A unit's state in the base and on each side.
pub const Sides = struct {
    base: []const u8,
    ours: []const u8,
    theirs: []const u8,
};

/// The databases of the base and of each side: what each one's last merges left.
pub const Databases = struct {
    from: publr.Host.Database,
    to: publr.Host.Database,
    into: publr.Host.Database,
};

/// The state both sides started from: the base's, unless the last merge on one side left it
/// exactly as the other is now (a branch merged in both, say, after the base was made). That
/// side moved on from there, so only it changed the unit. In doubt the base decides, and a part
/// both changed is a conflict: when each side moved on from the other's state, when the base
/// was made after that merge, and when the copy merged into has a part of the other side's back
/// as the base has it, which a person undid there.
pub fn common_base(
    arena: std.mem.Allocator,
    databases: Databases,
    unit: Unit,
    sides: Sides,
) ![]const u8 {
    const settled = std.mem.eql(u8, sides.ours, sides.theirs) or
        std.mem.eql(u8, sides.ours, sides.base) or std.mem.eql(u8, sides.theirs, sides.base);

    if (settled) {
        return sides.base;
    }

    const name = try unit.text(arena);
    const there = try moved_on(arena, databases.to, databases.from, name, sides.ours);
    const here = try moved_on(arena, databases.into, databases.from, name, sides.theirs);

    if (there == here) {
        return sides.base;
    }

    if (there) {
        return sides.ours;
    }

    const undone = try merge.set_back(arena, unit.kind, sides.base, sides.ours, sides.theirs);

    return if (undone) sides.base else sides.theirs;
}

/// Whether `copy` moved on from `state` since its base was made: its last merge left the unit
/// there, and the base has not that merge already.
fn moved_on(
    arena: std.mem.Allocator,
    copy: publr.Host.Database,
    from: publr.Host.Database,
    name: []const u8,
    state: []const u8,
) !bool {
    std.debug.assert(name.len > 0);

    const hash = try units.hash_of(arena, state);

    return try held.is(copy, name, hash) and !try held.is(from, name, hash);
}

/// A change's conflicts kept past the unit's working memory.
fn kept_conflicts(
    arena: std.mem.Allocator,
    parts: []const interface.Conflict,
) ![]const interface.Conflict {
    const kept = try arena.alloc(interface.Conflict, parts.len);

    for (parts, kept) |part, *conflict| {
        conflict.* = .{
            .part = try arena.dupe(u8, part.part),
            .label = try arena.dupe(u8, part.label),
            .mode = try arena.dupe(u8, part.mode),
            .base = try arena.dupe(u8, part.base),
            .ours = try arena.dupe(u8, part.ours),
            .theirs = try arena.dupe(u8, part.theirs),
            .base_shown = try engine.kept_strings(arena, part.base_shown),
            .ours_shown = try engine.kept_strings(arena, part.ours_shown),
            .theirs_shown = try engine.kept_strings(arena, part.theirs_shown),
            .both = try arena.dupe(u8, part.both),
        };
    }

    std.debug.assert(kept.len == parts.len);

    return kept;
}

/// What a change says beyond its name: how many of an app's files change, a plugin that
/// only a build of Publr brings in.
fn detail_of(here: Here, unit: Unit, base: []const u8, theirs: []const u8) ![]const u8 {
    std.debug.assert(unit.key.len > 0);

    const arena = here.transient();

    return switch (unit.kind) {
        .app => blk: {
            const changed = try files_changed(arena, base, theirs);

            const noun = if (changed == 1) "file" else "files";

            break :blk try std.fmt.allocPrint(arena, "{d} {s} changed", .{ changed, noun });
        },
        .record => try media_detail(arena, base, theirs),
        .plugin => if (std.mem.indexOf(u8, theirs, "\"sandboxed_plugins\"") == null and
            std.mem.indexOf(u8, base, "\"sandboxed_plugins\"") == null)
            "Its source only: a plugin compiled in needs a build of Publr"
        else
            "",
        else => "",
    };
}

/// A file in the media library as a change names it.
const MediaRow = struct {
    filename: []const u8 = "",
    size: i64 = 0,
    storage_key: []const u8 = "",
};

/// The `media` row of a record's state; null when it is no file, or not there.
fn media_row(arena: std.mem.Allocator, state: []const u8) !?MediaRow {
    std.debug.assert(state.len <= 1 << 24);

    if (state.len == 0) {
        return null;
    }

    // JSON at the edge: the record's canonical state, as merge keeps it in `merge_states`.
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, state, .{});
    const found = units.rows_in(parsed, "media");

    if (found.len == 0) {
        return null;
    }

    return try std.json.parseFromValueLeaky(MediaRow, arena, found[0], .{
        .ignore_unknown_fields = true,
    });
}

/// What a file's change says beside its name: the file and its size when it comes or its
/// bytes change, where it goes when it goes; nothing for a record that is no file, nor for
/// a file whose words alone change.
pub fn media_detail(arena: std.mem.Allocator, base: []const u8, theirs: []const u8) ![]const u8 {
    std.debug.assert(base.len <= 1 << 24);

    const before = try media_row(arena, base);
    const after = try media_row(arena, theirs) orelse {
        return if (before == null) "" else "Goes to the trash, where it can be restored";
    };
    const same_file = before != null and std.mem.eql(u8, before.?.storage_key, after.storage_key);

    if (same_file) {
        return "";
    }

    const prefix = if (before == null) "" else "A new file: ";

    return std.fmt.allocPrint(
        arena,
        "{s}{s}, {s}",
        .{ prefix, after.filename, try size_text(arena, after.size) },
    );
}

/// A size as people read it: `640 bytes`, `12 KB`, `1.2 MB`.
fn size_text(arena: std.mem.Allocator, bytes: i64) ![]const u8 {
    std.debug.assert(bytes >= std.math.minInt(i64));

    const size: u64 = @intCast(@max(bytes, 0));

    if (size < 1024) {
        return std.fmt.allocPrint(arena, "{d} bytes", .{size});
    }

    if (size < 1024 * 1024) {
        return std.fmt.allocPrint(arena, "{d} KB", .{(size + 512) / 1024});
    }

    const tenths = (size * 10 + 512 * 1024) / (1024 * 1024);

    return std.fmt.allocPrint(arena, "{d}.{d} MB", .{ tenths / 10, tenths % 10 });
}

test "a file's change says what comes, what goes, and nothing when only its words change" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cake = "{\"rows\":{\"records\":[{\"id\":\"m1\"}]," ++
        "\"media\":[{\"filename\":\"cake.webp\"," ++
        "\"size\":1258291,\"storage_key\":\"2026/11/cake-ab12.webp\"}]},\"files\":{}}";
    const tart = "{\"rows\":{\"records\":[{\"id\":\"m1\"}]," ++
        "\"media\":[{\"filename\":\"tart.png\"," ++
        "\"size\":640,\"storage_key\":\"2026/11/tart-cd34.png\"}]},\"files\":{}}";
    const post = "{\"rows\":{\"records\":[{\"id\":\"p1\"}]},\"files\":{}}";

    try std.testing.expectEqualStrings("cake.webp, 1.2 MB", try media_detail(arena, "", cake));
    try std.testing.expectEqualStrings(
        "A new file: tart.png, 640 bytes",
        try media_detail(arena, cake, tart),
    );
    try std.testing.expectEqualStrings("", try media_detail(arena, cake, cake));
    try std.testing.expectEqualStrings(
        "Goes to the trash, where it can be restored",
        try media_detail(arena, cake, ""),
    );
    try std.testing.expectEqualStrings("", try media_detail(arena, "", post));
    try std.testing.expectEqualStrings("12 KB", try size_text(arena, 12 * 1024));
}

fn files_changed(arena: std.mem.Allocator, base: []const u8, theirs: []const u8) !u32 {
    // JSON at the edge: both canonical states, as merge keeps them in `merge_states`.
    const parse = std.json.parseFromSliceLeaky;
    const before = try units.entries_in(arena, if (base.len == 0)
        null
    else
        try parse(std.json.Value, arena, base, .{}));
    const after = try units.entries_in(arena, if (theirs.len == 0)
        null
    else
        try parse(std.json.Value, arena, theirs, .{}));
    var changed: u32 = 0;

    for (after) |entry| {
        const was = @import("files.zig").find(before, entry.path);

        if (was == null or !std.mem.eql(u8, was.?.hash, entry.hash)) {
            changed += 1;
        }
    }

    for (before) |entry| {
        if (@import("files.zig").find(after, entry.path) == null) {
            changed += 1;
        }
    }

    std.debug.assert(changed <= before.len + after.len);

    return changed;
}

/// `""` is the copy answering; `<name>` a copy; `<name>@base` a branch's base.
pub fn open(here: Here, ref: []const u8) !Opened {
    if (ref.len == 0) {
        return .{
            .copy = here.copy(),
        };
    }

    const at = std.mem.indexOfScalar(u8, ref, '@');
    const name = if (at) |index| ref[0..index] else ref;
    const based = at != null and std.mem.eql(u8, ref[at.? + 1 ..], "base");

    if (at != null and !based) {
        return error.Invalid;
    }

    const arena = here.ctx.arena();
    const located = try here.ctx.call(branches.Locate, .{
        .name = name,
    });

    if (based and located.base.len == 0) {
        return error.NoBase;
    }

    std.debug.assert(!based or located.base.len > 0);

    if (!based and located.entry.current) {
        return .{
            .copy = here.copy(),
        };
    }

    const folder = if (based) located.base else located.folder;
    const db_path = if (based)
        try std.fs.path.join(arena, &.{ located.base, "data", "publr.db" })
    else
        located.db_path;
    const connection = try here.state.databases.open(arena, try arena.dupeSentinel(u8, db_path, 0));
    errdefer connection.close(arena);

    // Core's tables there are read as Publr itself, through operations on that copy.
    const reader = try reach.on(here.ctx, connection);

    return .{
        .copy = .{
            .database = connection,
            .ctx = reader,
            .folder = folder,
            .data = state_module.data_of(db_path),
            .blobs = here.state.blobs,
        },
        .owned = connection,
        .memory = arena,
    };
}

test {
    _ = @import("compare_test.zig");
}
