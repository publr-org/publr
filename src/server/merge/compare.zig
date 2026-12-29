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
/// Units merged in one scope of working memory before it is given back.
const batch_units: u32 = 64;
/// The changed units a walk names with `count`: the first ones; `totals` counts them all.
const units_kept_max: u32 = interface.units_max;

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

/// How a walk over the units goes: its order, where its page starts and how long it is,
/// and whether it goes on past the page to count every change.
pub const Walk = struct {
    order: interface.Order = .unit,
    after: []const u8 = "",
    /// The most changes on the page; 0 for every one.
    limit: u32 = 0,
    skip_unchanged: bool = false,
    count: bool = false,
    only: []const u8 = "",
};

/// A walk's page, and with `count`, every change counted.
pub const Walked = struct {
    changes: []const interface.Change,
    next: []const u8 = "",
    totals: interface.Totals = .{},
    kinds: []const interface.KindCount = &.{},
    conflicted: []const interface.Change = &.{},
    units: []const []const u8 = &.{},
};

/// What `to` changed since `from`, merged with `into`, a page at a time. Every unit is
/// merged in its own working memory and let go before the next; a change is kept only when
/// it is on the page or, with `count`, has a conflict. So the memory a walk takes grows with
/// its page and its conflicts, not with how much the branch changed.
pub fn changes(
    here: Here,
    from_ref: []const u8,
    to_ref: []const u8,
    into_ref: []const u8,
    walk: Walk,
) !Walked {
    std.debug.assert(here.state.name.len > 0);
    std.debug.assert(walk.limit <= changes_max);

    var from = try open(here, from_ref);
    defer from.close();
    var to = try open(here, to_ref);
    defer to.close();
    var into = try open(here, into_ref);
    defer into.close();

    const arena = here.ctx.arena();
    const listed_units = try listed_of(here, arena, &.{ from.copy, to.copy }, walk);
    const copies: Copies = .{
        .from = from.copy,
        .to = to.copy,
        .into = into.copy,
    };
    var page: std.ArrayList(interface.Change) = .empty;
    var conflicted: std.ArrayList(interface.Change) = .empty;
    var units_changed = try std.ArrayList([]const u8).initCapacity(arena, units_kept_max);
    var kinds = std.mem.zeroes([interface.kinds_order.len + 1]u32);
    var totals: interface.Totals = .{};
    var next: []const u8 = "";
    // Units are merged in batches, each in a scope of its own given back at its end: a
    // scope's own bookkeeping lies in the memory it began in, so one per unit would grow
    // with the branch.
    var step = here.ctx.scope();
    defer step.end();
    var in_batch: u32 = 0;

    const after: ?Unit = if (walk.after.len == 0)
        null
    else
        Unit.parse(walk.after) orelse return error.InvalidState;

    for (listed_units) |unit| {
        if (after != null and !unit_precedes(walk.order, after.?, unit)) {
            continue;
        }

        const full = walk.limit > 0 and page.items.len == walk.limit;

        if (full and !walk.count) {
            break;
        }

        if (in_batch == batch_units) {
            step.end();
            step = here.ctx.scope();
            in_batch = 0;
        }

        in_batch += 1;

        const scoped = here.in_step(&step);
        const change = try change_of(scoped, copies, unit, scoped.transient()) orelse
            continue;
        const shown = !(walk.skip_unchanged and change.unchanged);

        if (walk.count) {
            counted(&totals, change);

            if (!change.unchanged) {
                kinds[rank_of(change.unit)] += 1;
            }

            if (units_changed.items.len < units_kept_max) {
                try units_changed.append(arena, try arena.dupe(u8, change.unit));
            }

            if (change.conflicts.len > 0) {
                try conflicted.append(arena, try copy_change(arena, change));
            }
        }

        if (!shown) {
            continue;
        }

        if (full) {
            // A change past a full page: there is a next page.
            if (next.len == 0) {
                next = page.items[page.items.len - 1].unit;
            }

            continue;
        }

        if (page.items.len == changes_max) {
            return error.TooManyChanges;
        }

        try page.append(arena, try copy_change(arena, change));
    }

    // Without counting, a full page may be the last: the next one then answers empty.
    if (!walk.count and walk.limit > 0 and page.items.len == walk.limit) {
        next = page.items[page.items.len - 1].unit;
    }

    return .{
        .changes = page.items,
        .next = next,
        .totals = totals,
        .kinds = if (walk.count) try kinds_counted(arena, &kinds) else &.{},
        .conflicted = conflicted.items,
        .units = units_changed.items,
    };
}

/// The units on either side, once each, in the walk's order; only `only` when it names one.
/// Kept as units (a kind and a key) without their names: a copy holds tens of thousands.
fn listed_of(
    here: Here,
    arena: std.mem.Allocator,
    sides: []const units.Copy,
    walk: Walk,
) ![]const Unit {
    std.debug.assert(sides.len > 0);

    if (walk.only.len > 0) {
        const unit = Unit.parse(walk.only) orelse return error.InvalidState;
        const one = try arena.alloc(Unit, 1);

        one[0] = unit;

        return one;
    }

    var per_side: [2][]const Unit = .{ &.{}, &.{} };
    var total: usize = 0;

    std.debug.assert(sides.len <= per_side.len);

    for (sides, 0..) |side, index| {
        per_side[index] = try listed.list(publr.Host.io(here.ctx), arena, side);
        total += per_side[index].len;
    }

    const all = try arena.alloc(Unit, total);
    var at: usize = 0;

    for (per_side[0..sides.len]) |side_units| {
        @memcpy(all[at..][0..side_units.len], side_units);
        at += side_units.len;
    }

    std.mem.sort(Unit, all, walk.order, unit_precedes);

    // Both sides listed: a unit on each is listed once.
    var kept: usize = 0;

    for (all) |unit| {
        if (kept > 0 and same_unit(all[kept - 1], unit)) {
            continue;
        }

        all[kept] = unit;
        kept += 1;
    }

    return all[0..kept];
}

fn same_unit(left: Unit, right: Unit) bool {
    return left.kind == right.kind and std.mem.eql(u8, left.key, right.key);
}

/// Whether `left` comes before `right` in `order`, as their names (`kind:key`) would sort.
fn unit_precedes(order: interface.Order, left: Unit, right: Unit) bool {
    std.debug.assert(left.key.len > 0 and right.key.len > 0);

    if (order == .kinds) {
        const left_rank = rank_of_kind(@tagName(left.kind));
        const right_rank = rank_of_kind(@tagName(right.kind));

        if (left_rank != right_rank) {
            return left_rank < right_rank;
        }
    }

    // A kind's name never begins another's, and `:` ends it: name, then key.
    const left_name = @tagName(left.kind);
    const right_name = @tagName(right.kind);

    if (!std.mem.eql(u8, left_name, right_name)) {
        return std.mem.lessThan(u8, left_name, right_name);
    }

    return std.mem.lessThan(u8, left.key, right.key);
}

/// Where a kind (`record`) stands in the review's order; past them when it is none.
fn rank_of_kind(kind: []const u8) u32 {
    std.debug.assert(kind.len > 0);

    for (interface.kinds_order, 0..) |prefix, index| {
        if (std.mem.eql(u8, prefix[0 .. prefix.len - 1], kind)) {
            return @intCast(index);
        }
    }

    return interface.kinds_order.len;
}

/// Where a unit stands among the kinds of the review's order; past them when it is none.
pub fn rank_of(unit: []const u8) u32 {
    std.debug.assert(unit.len <= 1 << 24);

    for (interface.kinds_order, 0..) |kind, index| {
        if (std.mem.startsWith(u8, unit, kind)) {
            return @intCast(index);
        }
    }

    return interface.kinds_order.len;
}

/// Whether `left` comes before `right` in `order`.
pub fn precedes(order: interface.Order, left: []const u8, right: []const u8) bool {
    std.debug.assert(left.len <= 1 << 24);

    if (order == .kinds) {
        const left_rank = rank_of(left);
        const right_rank = rank_of(right);

        if (left_rank != right_rank) {
            return left_rank < right_rank;
        }
    }

    return std.mem.lessThan(u8, left, right);
}

/// One more change counted.
fn counted(totals: *interface.Totals, change: interface.Change) void {
    std.debug.assert(change.unit.len > 0);

    totals.changes += 1;

    if (std.mem.eql(u8, change.kind, "content")) {
        totals.content += 1;
    } else {
        totals.structure += 1;
    }

    if (std.mem.eql(u8, change.change, "added")) {
        totals.added += 1;
    }

    if (std.mem.eql(u8, change.change, "changed")) {
        totals.changed += 1;
    }

    if (std.mem.eql(u8, change.change, "removed")) {
        totals.removed += 1;
    }

    if (change.conflicts.len > 0) {
        totals.conflicts += 1;
    }

    if (change.unchanged) {
        totals.unchanged += 1;
    }
}

/// The kinds counted, the ones with changes only, in the review's order.
fn kinds_counted(
    arena: std.mem.Allocator,
    kinds: *const [interface.kinds_order.len + 1]u32,
) ![]const interface.KindCount {
    var found: std.ArrayList(interface.KindCount) = .empty;

    for (interface.kinds_order, 0..) |kind, index| {
        if (kinds[index] > 0) {
            try found.append(arena, .{
                .kind = kind,
                .count = kinds[index],
            });
        }
    }

    std.debug.assert(found.items.len <= interface.kinds_max);

    return found.items;
}

/// A change made in a unit's working memory, copied into `arena` to outlive it.
pub fn copy_change(arena: std.mem.Allocator, change: interface.Change) !interface.Change {
    std.debug.assert(change.unit.len > 0);

    return .{
        .unit = try arena.dupe(u8, change.unit),
        .label = try arena.dupe(u8, change.label),
        .kind = try arena.dupe(u8, change.kind),
        .group = try arena.dupe(u8, change.group),
        .change = try arena.dupe(u8, change.change),
        .detail = try arena.dupe(u8, change.detail),
        .base = try arena.dupe(u8, change.base),
        .theirs = try arena.dupe(u8, change.theirs),
        .ours = try arena.dupe(u8, change.ours),
        .merged = try arena.dupe(u8, change.merged),
        .conflicts = try engine.kept_strings(arena, change.conflicts),
        .conflict_parts = try kept_conflicts(arena, change.conflict_parts),
        .unchanged = change.unchanged,
    };
}

/// The three copies a change is read from: its base, its side, and the one it merges into.
pub const Copies = struct {
    from: units.Copy,
    to: units.Copy,
    into: units.Copy,
};

/// One unit's change, made in `arena`; null when it is the same on both sides.
pub fn change_of(
    here: Here,
    copies: Copies,
    unit: Unit,
    arena: std.mem.Allocator,
) !?interface.Change {
    std.debug.assert(unit.key.len > 0);
    std.debug.assert(here.step != null);

    const from = copies.from;
    const to = copies.to;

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
        .base = try engine.keep_in(here, arena, base),
        .theirs = try engine.keep_in(here, arena, theirs),
        .ours = try engine.keep_in(here, arena, ours),
        .merged = try engine.keep_in(here, arena, merged.state),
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
