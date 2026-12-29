//! Writing units into the copy answering, as a merge does: each unit's state captured and
//! kept by hash; the files of apps, plugins and `publr.zon` written here, and the bytes of
//! the media files records name put in place; every unit's rows (records, terms, types,
//! taxonomies, field groups, plugins') put at once through core's `project.put`, ids kept,
//! which lands records and terms as a person's change and raises the events the site
//! rebuilds by; the apps and the installed plugins reloaded once the operation commits.
const std = @import("std");
const publr = @import("../../publr/root.zig");
const reach = @import("reach.zig");
const units = @import("units.zig");
const states = @import("states.zig");
const held = @import("held.zig");
const labels = @import("labels.zig");
const merge = @import("three_way.zig");
const State = @import("state.zig").State;
const Json = @import("../../publr/operation.zig").Json;
const manifests = @import("manifests.zig");

const Ctx = publr.Ctx;
const Unit = units.Unit;
const Put = publr.operations.project.Put;
const PutUnit = @typeInfo(@FieldType(Put.In, "units")).pointer.child;

/// The rows of a write, put by `project.put` once the files are written, `put_chunk` units a
/// call, each call's rows in memory of their own given back after it; every call but the
/// last says `more`, so the units land together with the last: a record published in the same
/// write counts as live for another that points at it, a type put with its records is there
/// for them, and the write stays one change. Structure goes first, then content, as the
/// write's Activity entry lists them.
const Putting = struct {
    structure: std.ArrayList(PutUnit) = .empty,
    content: std.ArrayList(PutUnit) = .empty,
    /// The memory the rows waiting to be put are in.
    rows: publr.Ctx.Scope,
    /// A call said `more`: its units wait for the write's last call to land.
    waiting: bool = false,

    fn begin(ctx: *Ctx) Putting {
        std.debug.assert(put_chunk > 0);

        return .{
            .rows = ctx.scope(),
        };
    }

    fn count(putting: *const Putting) u32 {
        return @intCast(putting.structure.items.len + putting.content.items.len);
    }

    /// The unit kept in `arena` (the rows' memory) to put; its states read in `working`,
    /// given back before the next unit: only the rows to put stay.
    fn add(
        putting: *Putting,
        arena: std.mem.Allocator,
        working: std.mem.Allocator,
        unit: Unit,
        state: []const u8,
        before: []const u8,
        modules: Modules,
    ) !void {
        std.debug.assert(unit.has_rows());

        const list = if (unit.is_content()) &putting.content else &putting.structure;
        const rows = if (unit.kind == .plugin)
            try plugin_rows_of(arena, working, state, before, modules)
        else
            try rows_of(arena, working, state);

        try list.append(arena, .{
            .kind = @tagName(unit.kind),
            .id = try arena.dupe(u8, try id_of(working, unit, state, before)),
            .rows = rows,
        });
    }

    /// The units waiting put in one call, structure first, and their memory given back;
    /// `more` while others follow. Core lands each unit in memory given back after it, and
    /// finds a unit another one of the write points at in place, so a refusal is the whole
    /// write's.
    fn put(putting: *Putting, ctx: *Ctx, more: bool) !void {
        const count_now = putting.count();

        std.debug.assert(count_now <= put_chunk);

        // Nothing to put, and nothing waiting to land.
        if (count_now == 0 and (more or !putting.waiting)) {
            return;
        }

        try putting.structure.appendSlice(ctx.arena(), putting.content.items);

        // Core's own write, whoever asked for the merge.
        const core = try reach.as_core(ctx);

        _ = try core.call(Put, .{
            .units = putting.structure.items,
            .more = more,
        });

        putting.waiting = more;
        putting.structure = .empty;
        putting.content = .empty;
        putting.rows.end();
        putting.rows = ctx.scope();
    }

    fn end(putting: *Putting) void {
        std.debug.assert(!putting.waiting);

        putting.rows.end();
    }
};

/// Units one `project.put` of a write takes: a call's rows are in memory at once.
const put_chunk: u32 = 500;

/// A unit's rows by table, as `project.put` takes them, kept in `arena`; an empty object
/// when it is not there. The state is read in `working`.
fn rows_of(arena: std.mem.Allocator, working: std.mem.Allocator, state: []const u8) !Json {
    std.debug.assert(state.len == 0 or state[0] == '{');

    if (state.len == 0) {
        return Json.object;
    }

    // JSON at the edge: the unit's canonical state, as merge keeps it in `merge_states`.
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, working, state, .{});
    const rows = if (parsed == .object) parsed.object.get("rows") else null;

    std.debug.assert(rows == null or rows.? == .object);

    return Json.from_tree(arena, rows orelse return Json.object);
}

/// Where the merge put the plugins' modules: the copy's data folder.
const Modules = struct {
    io: std.Io,
    data: []const u8,
};

/// An installed plugin's rows as `rows_of` reads them, with the manifest of each module this
/// copy has never had (`manifests.supply`): a state holds none.
fn plugin_rows_of(
    arena: std.mem.Allocator,
    working: std.mem.Allocator,
    state: []const u8,
    before: []const u8,
    modules: Modules,
) !Json {
    std.debug.assert(state.len == 0 or state[0] == '{');
    std.debug.assert(modules.data.len > 0);

    if (state.len == 0) {
        return Json.object;
    }

    var rows = try rows_in(working, state) orelse return Json.object;
    const was_rows = if (before.len > 0) try rows_in(working, before) else null;
    const before_rows = if (was_rows) |value| value.object else null;

    try manifests.supply(modules.io, working, modules.data, &rows.object, before_rows);

    return Json.from_tree(arena, rows);
}

/// The rows of a unit's state, null when it has none.
fn rows_in(working: std.mem.Allocator, state: []const u8) !?std.json.Value {
    std.debug.assert(state.len > 0);

    // JSON at the edge: the unit's canonical state, as merge keeps it in `merge_states`.
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, working, state, .{});

    return if (parsed == .object) parsed.object.get("rows") else null;
}

/// The id `project.put` knows a unit by: its key, but a type's and a taxonomy's (kept here
/// by handle) is its row's id, from what it becomes or, when removed, from what it was.
fn id_of(arena: std.mem.Allocator, unit: Unit, state: []const u8, before: []const u8) ![]const u8 {
    std.debug.assert(unit.key.len > 0);

    const table: []const u8 = switch (unit.kind) {
        .content_type => "content_types",
        .taxonomy => "taxonomies",
        else => return arena.dupe(u8, unit.key),
    };

    for ([_][]const u8{ state, before }) |text| {
        if (text.len == 0) {
            continue;
        }

        // JSON at the edge: the unit's canonical state, as merge keeps it in `merge_states`.
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
        const own = units.rows_in(parsed, table);

        if (own.len == 1) {
            return arena.dupe(u8, own[0].object.get("id").?.string);
        }
    }

    return error.InvalidState;
}

pub const Here = struct {
    ctx: *Ctx,
    state: *State,
    /// The step a loop over units is in (`in_step`): each unit's working memory is the
    /// step's, given back before the next.
    step: ?*publr.Ctx.Scope = null,

    pub fn copy(here: Here) units.Copy {
        return here.state.here(here.ctx);
    }

    pub fn target(here: Here) []const u8 {
        std.debug.assert(here.state.name.len > 0);

        return here.state.name;
    }

    /// For what is read about a unit and not kept past it: the step's memory inside one.
    pub fn transient(here: Here) std.mem.Allocator {
        return here.ctx.arena();
    }

    /// For what is kept past a unit: the memory the call had before the step.
    pub fn kept(here: Here) std.mem.Allocator {
        if (here.step) |step| {
            return step.outer;
        }

        return here.ctx.arena();
    }

    /// `here` inside `step`, a step of a loop over units: each unit's working memory is the
    /// step's, given back (`step.end()`) before the next, so the loop takes one unit's memory.
    pub fn in_step(here: Here, step: *publr.Ctx.Scope) Here {
        var scoped = here;

        scoped.step = step;

        return scoped;
    }
};

/// The strings kept past a unit's working memory.
pub fn kept_strings(arena: std.mem.Allocator, list: []const []const u8) ![]const []const u8 {
    const kept = try arena.alloc([]const u8, list.len);

    for (list, kept) |text, *slot| {
        slot.* = try arena.dupe(u8, text);
    }

    std.debug.assert(kept.len == list.len);

    return kept;
}

/// A state kept by hash; the hash.
pub fn keep(here: Here, state: []const u8) ![]const u8 {
    return keep_in(here, here.kept(), state);
}

/// `state` kept here; its hash, made in `memory`.
pub fn keep_in(here: Here, memory: std.mem.Allocator, state: []const u8) ![]const u8 {
    const hash = try units.hash_of(memory, state);

    try states.keep(publr.Host.database(here.ctx), hash, state);

    std.debug.assert(state.len == 0 or hash.len > 0);

    return hash;
}

pub fn load(here: Here, hash: []const u8) ![]const u8 {
    return states.state_of(publr.Host.database(here.ctx), here.transient(), hash);
}

/// The unit as it is here now, kept; its hash.
pub fn current(here: Here, unit: Unit) ![]const u8 {
    std.debug.assert(unit.key.len > 0);

    const state = try units.capture(publr.Host.io(here.ctx), here.transient(), here.copy(), unit);

    return keep(here, state);
}

/// Writing begins: references between the units written are checked when the transaction
/// commits, whatever order they are written in.
pub fn begin(here: Here) !void {
    std.debug.assert(publr.Host.database(here.ctx).in_transaction());
    std.debug.assert(!here.state.applying);

    here.state.applying = true;
    try publr.Host.database(here.ctx).run("PRAGMA defer_foreign_keys = ON");
}

pub fn end(here: Here) void {
    std.debug.assert(here.state.applying);

    here.state.applying = false;
}

/// The unit's files made what `state` keeps; its rows are put by `project.put`.
fn write_files(here: Here, unit: Unit, state: []const u8) !void {
    std.debug.assert(here.state.applying);
    std.debug.assert(unit.has_files());

    try units.apply(publr.Host.io(here.ctx), here.transient(), here.copy(), unit, state);

    switch (unit.kind) {
        .app => here.state.apps_dirty = true,
        .plugin => here.state.plugins_dirty = true,
        else => {},
    }
}

/// A unit written: what it was and became, by hash, and what it is called.
pub const Item = struct {
    unit: []const u8,
    label: []const u8,
    before: []const u8,
    after: []const u8,
};

/// A unit and what it was and becomes, played over what is here now.
pub const Move = struct {
    unit: []const u8,
    label: []const u8,
    from: []const u8,
    to: []const u8,
};

/// A conflict: the unit, what it is called, and the parts both sides changed.
pub const Conflict = struct {
    unit: []const u8,
    label: []const u8,
    parts: []const []const u8,
};

/// The units' moves played in order over what is here now: a unit still as the move
/// expects takes its new state; one changed meanwhile merges three ways (the move's `from`
/// as base), and a part changed on both sides is a conflict. Nothing is written: the
/// units' resulting states, and the conflicts.
pub const Plan = struct {
    units: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    conflicts: std.ArrayList(Conflict) = .empty,

    pub fn play(plan: *Plan, unscoped: Here, move: Move) !void {
        std.debug.assert(move.unit.len > 0);

        var step = unscoped.ctx.scope();
        defer step.end();

        const here = unscoped.in_step(&step);
        const arena = here.kept();
        const unit = Unit.parse(move.unit) orelse return error.InvalidState;
        const entry = try plan.units.getOrPut(arena, move.unit);

        // What is here now, read in the step: kept past it only when it is not what the move
        // was made from (a merge of thousands keeps one hash a unit, never two).
        const now = if (entry.found_existing)
            entry.value_ptr.*
        else
            try keep_in(here, here.transient(), try units.capture(
                publr.Host.io(here.ctx),
                here.transient(),
                here.copy(),
                unit,
            ));

        if (std.mem.eql(u8, now, move.from)) {
            entry.value_ptr.* = move.to;
            return;
        }

        const merged = try merge.three_way(
            here.transient(),
            unit.kind,
            try load(here, move.from),
            try load(here, now),
            try load(here, move.to),
        );

        if (merged.conflicts.len > 0) {
            try plan.conflicts.append(arena, .{
                .unit = move.unit,
                .label = move.label,
                .parts = try kept_strings(arena, merged.conflicts),
            });
        }

        entry.value_ptr.* = try keep(here, merged.state);
    }

    /// Every unit the plan changes written; the moves as made. Structure first, then
    /// content: a type is there before its records are put. The rows are put once the files
    /// are written, a call at a time (`Putting`), landing together with the last.
    pub fn write_all(plan: *Plan, unscoped: Here) ![]const Item {
        std.debug.assert(plan.conflicts.items.len == 0);

        const arena = unscoped.kept();
        var written: Written = .{};

        // Room for every unit once, as the plan's table has.
        try written.items.ensureTotalCapacity(arena, plan.units.count());
        try written.put.ensureTotalCapacity(arena, plan.units.count());
        var putting: Putting = .begin(unscoped.ctx);
        defer putting.end();

        for ([_]bool{ false, true }) |content| {
            for (plan.units.keys(), plan.units.values()) |text, wanted| {
                if (Unit.parse(text).?.is_content() != content) {
                    continue;
                }

                if (putting.count() == put_chunk) {
                    try putting.put(unscoped.ctx, true);
                }

                try write_one(unscoped, arena, &written, &putting, text, wanted);
            }
        }

        try putting.put(unscoped.ctx, false);
        try settle_items(unscoped, written.items.items, written.put.items);

        return written.items.items;
    }

    /// What the write of `items` leaves the copy moving on from: each unit's state after a
    /// merge or a promotion; nothing for one taken back, even one that was so already.
    pub fn hold(
        plan: *const Plan,
        database: publr.Host.Database,
        source: []const u8,
        items: []const Item,
    ) !void {
        std.debug.assert(items.len <= plan.units.count());

        if (!held.moves_on(source)) {
            for (plan.units.keys()) |unit| {
                try held.forget(database, unit);
            }

            return;
        }

        for (plan.units.keys(), plan.units.values()) |unit, wanted| {
            try held.set(database, unit, wanted);
        }

        // Core may have written a unit a little differently from what was asked.
        for (items) |item| {
            try held.set(database, item.unit, item.after);
        }
    }
};

/// The units a write wrote, in the memory the write began in.
const Written = struct {
    items: std.ArrayList(Item) = .empty,
    /// Where each unit put waits for what it became.
    put: std.ArrayList(u32) = .empty,
};

/// One unit written: its files, its media's bytes, its rows to put; nothing when it is as
/// wanted already. Its states are read in a step of its own, given back after it.
fn write_one(
    unscoped: Here,
    arena: std.mem.Allocator,
    written: *Written,
    putting: *Putting,
    text: []const u8,
    wanted: []const u8,
) !void {
    std.debug.assert(text.len > 0);

    var step = unscoped.ctx.scope();
    defer step.end();

    const here = unscoped.in_step(&step);
    const unit = Unit.parse(text).?;
    const before = try current(here, unit);

    if (std.mem.eql(u8, before, wanted)) {
        return;
    }

    const state = try load(here, wanted);
    // A unit removed is named as it was: once written, this copy no longer has it.
    const was_named = if (state.len == 0)
        try arena.dupe(u8, (try labels.of(here.transient(), here.ctx, unit)).label)
    else
        "";

    if (unit.has_files()) {
        try write_files(here, unit, state);
    }

    // A file's bytes are in the media folder before its row lands; one removed goes to the
    // trash with its row, as `project.put` removes a file.
    if (unit.kind == .record) {
        try units.place_media(publr.Host.io(here.ctx), here.transient(), here.copy(), state);
    }

    if (unit.has_rows()) {
        // The rows' memory: the step began in it.
        try putting.add(here.kept(), here.transient(), unit, state, try load(here, before), .{
            .io = publr.Host.io(here.ctx),
            .data = here.copy().data,
        });
        try written.put.append(arena, @intCast(written.items.items.len));
    }

    const after = if (unit.has_rows()) "" else try current(here, unit);

    try written.items.append(arena, .{
        .unit = text,
        .label = was_named,
        .before = try arena.dupe(u8, before),
        .after = try arena.dupe(u8, after),
    });
}

/// What the units put became, and every item's label.
fn settle_items(unscoped: Here, items: []Item, put: []const u32) !void {
    std.debug.assert(put.len <= items.len);

    const arena = unscoped.kept();

    for (put) |position| {
        var step = unscoped.ctx.scope();
        defer step.end();

        const here = unscoped.in_step(&step);

        items[position].after = try current(here, Unit.parse(items[position].unit).?);
    }

    for (items) |*item| {
        var step = unscoped.ctx.scope();
        defer step.end();

        if (item.label.len > 0) {
            continue;
        }

        const named = try labels.of(unscoped.ctx.arena(), unscoped.ctx, Unit.parse(item.unit).?);

        item.label = try arena.dupe(u8, named.label);
    }
}

/// The conflicts as a failure's message: the units first, up to what a message holds.
pub fn conflict_message(arena: std.mem.Allocator, conflicts: []const Conflict) []const u8 {
    std.debug.assert(conflicts.len > 0);

    var text: std.ArrayList(u8) = .empty;

    text.appendSlice(arena, "Changed here since, on both sides: ") catch return "Conflicts";

    for (conflicts, 0..) |conflict, index| {
        const separator = if (index == 0) "" else ", ";

        text.print(arena, "{s}{s}", .{ separator, conflict.label }) catch break;
    }

    const limit = publr.operation.failure_message_len_max;

    if (text.items.len > limit) {
        return text.items[0..limit];
    }

    return text.items;
}
