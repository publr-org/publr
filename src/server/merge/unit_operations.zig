//! The units of a copy, as merging reads and writes them: what one copy changed since
//! another (`changes`), one unit part by part (`inspect`, `compare`), a conflict settled
//! (`resolve`), the pages a change rebuilds (`affected`), units as they are now (`capture`),
//! and units written three ways (`write`). States are kept here by hash.
const std = @import("std");
const publr = @import("../../publr/root.zig");
const interface = @import("../../publr/operations/merge.zig");
const engine = @import("engine.zig");
const compare = @import("compare.zig");
const three_way = @import("three_way.zig");
const inspect = @import("inspect.zig");
const units = @import("units.zig");
const labels = @import("labels.zig");
const captures = @import("captures.zig");
const states = @import("states.zig");
const state_module = @import("state.zig");
const branches = @import("../../operations/branch.zig");

const Ctx = publr.Ctx;
const Error = publr.Error;

/// This copy, as the operations find it; `Unavailable` where the process keeps none.
pub fn here_of(ctx: *Ctx) Error!engine.Here {
    const state = state_module.of(ctx) orelse return error.Unavailable;

    state.resolve(ctx) catch |err| return failed("locate", err);

    return .{
        .ctx = ctx,
        .state = state,
    };
}

/// What went wrong below an operation: the SDK's own errors as they are, anything else
/// logged and heard as `Unavailable`.
pub fn failed(what: []const u8, err: anyerror) Error {
    std.debug.assert(what.len > 0);

    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotFound => error.NotFound,
        error.Invalid, error.NoBase, error.NothingToDo => error.Invalid,
        error.Denied => error.Denied,
        error.Failed => error.Failed,
        else => blk: {
            std.log.warn("merge {s}: {t}", .{ what, err });
            break :blk error.Unavailable;
        },
    };
}

pub fn changes(ctx: *publr.Ctx, in: interface.Changes.In) publr.Error!interface.Changes.Out {
    std.debug.assert(publr.Host.database(ctx).in_transaction());

    const here = try here_of(ctx);
    const found = compare.changes(here, in.from, in.to, in.into, .{
        .order = in.order,
        .after = in.after,
        .limit = in.limit,
        .skip_unchanged = in.skip_unchanged,
        .count = in.count,
        .only = in.only,
    }) catch |err| {
        return failed("changes", err);
    };

    return .{
        .changes = found.changes,
        .next = found.next,
        .totals = found.totals,
        .kinds = found.kinds,
        .conflicted = found.conflicted,
        .units = found.units,
    };
}

pub fn write(ctx: *publr.Ctx, in: interface.Write.In) publr.Error!interface.Write.Out {
    std.debug.assert(publr.Host.database(ctx).in_transaction());

    if (in.title.len == 0) {
        return error.Invalid;
    }

    if (in.held or in.moves.len == 0) {
        return .{
            .items = &.{},
            .conflicts = &.{},
            .held = in.held,
        };
    }

    const here = try here_of(ctx);

    return written(here, in.source, in.moves) catch |err| failed("write", err);
}

fn written(
    here: engine.Here,
    source: []const u8,
    moves: []const interface.Move,
) !interface.Write.Out {
    std.debug.assert(moves.len > 0);

    const arena = here.ctx.arena();
    var plan: engine.Plan = .{};

    // One entry a unit, made room for once: grown in the arena it would leave each smaller
    // table behind.
    try plan.units.ensureTotalCapacity(arena, moves.len);

    for (moves) |move| {
        try plan.play(here, .{
            .unit = move.unit,
            .label = move.label,
            .from = move.from,
            .to = move.to,
        });
    }

    if (plan.conflicts.items.len > 0) {
        const conflicts = try arena.alloc(interface.Unwritten, plan.conflicts.items.len);

        for (plan.conflicts.items, conflicts) |conflict, *out| {
            out.* = .{
                .unit = conflict.unit,
                .label = conflict.label,
                .parts = conflict.parts,
            };
        }

        return .{
            .items = &.{},
            .conflicts = conflicts,
        };
    }

    try engine.begin(here);
    defer engine.end(here);

    const made = try plan.write_all(here);

    try plan.hold(publr.Host.database(here.ctx), source, made);

    const items = try arena.alloc(interface.Item, made.len);

    for (made, items) |item, *out| {
        out.* = .{
            .unit = item.unit,
            .label = item.label,
            .before = item.before,
            .after = item.after,
        };
    }

    return .{
        .items = items,
        .conflicts = &.{},
    };
}

pub fn capture(ctx: *publr.Ctx, in: interface.Capture.In) publr.Error!interface.Capture.Out {
    std.debug.assert(publr.Host.database(ctx).in_transaction());

    const here = try here_of(ctx);
    const arena = ctx.arena();
    const captured = try arena.alloc(interface.Captured, in.units.len);
    const parsed = try arena.alloc(units.Unit, in.units.len);

    for (in.units, parsed, captured) |text, *unit, *slot| {
        unit.* = units.Unit.parse(text) orelse return error.Invalid;
        slot.* = .{
            .unit = text,
            .state = "",
        };
    }

    captured_all(here, in.committed, parsed, captured) catch |err| return failed("capture", err);

    if (in.labels) {
        for (parsed, captured) |unit, *slot| {
            slot.label = (labels.of(arena, ctx, unit) catch |err| {
                return failed("capture", err);
            }).label;
        }
    }

    return .{
        .captured = captured,
    };
}

/// Every unit's state into `captured`: records and terms as the write running sees them
/// read together, a part at a time; the rest one by one.
fn captured_all(
    here: engine.Here,
    committed: bool,
    parsed: []const units.Unit,
    captured: []interface.Captured,
) !void {
    std.debug.assert(parsed.len == captured.len);

    if (committed) {
        const copy = try here.state.committed(here.ctx);
        const io = publr.Host.io(here.ctx);

        for (parsed, captured) |unit, *slot| {
            const state = try units.capture(io, here.ctx.arena(), copy, unit);

            slot.state = try engine.keep(here, state);
        }

        return;
    }

    for ([_]units.Kind{ .record, .term }) |kind| {
        try captured_many(here, kind, parsed, captured);
    }

    for (parsed, captured) |unit, *slot| {
        if (unit.kind != .record and unit.kind != .term) {
            slot.state = try engine.current(here, unit);
        }
    }
}

fn captured_many(
    here: engine.Here,
    kind: units.Kind,
    parsed: []const units.Unit,
    captured: []interface.Captured,
) !void {
    std.debug.assert(kind == .record or kind == .term);

    const arena = here.ctx.arena();
    var keys: std.ArrayList([]const u8) = .empty;
    var positions: std.ArrayList(u32) = .empty;

    for (parsed, 0..) |unit, index| {
        if (unit.kind == kind) {
            try keys.append(arena, unit.key);
            try positions.append(arena, @intCast(index));
        }
    }

    var start: usize = 0;

    while (start < keys.items.len) : (start += captures.keys_max) {
        const end = @min(keys.items.len, start + captures.keys_max);
        const found = try captures.capture_many(arena, here.ctx, kind, keys.items[start..end]);

        for (positions.items[start..end], found) |position, state| {
            captured[position].state = try engine.keep(here, state);
        }
    }
}

pub fn resolve(
    ctx: *publr.Ctx,
    in: interface.ResolveUnit.In,
) publr.Error!interface.ResolveUnit.Out {
    std.debug.assert(publr.Host.database(ctx).in_transaction());

    const here = try here_of(ctx);
    const unit = units.Unit.parse(in.unit) orelse return error.Invalid;
    const choices = try ctx.arena().alloc(three_way.Choice, in.choices.len);

    for (in.choices, choices) |given, *choice| {
        const take = std.meta.stringToEnum(three_way.Take, given.take) orelse {
            return error.Invalid;
        };
        const values: []const std.json.Value = if (take == .values) blk: {
            const parsed = std.json.parseFromSliceLeaky(
                std.json.Value,
                ctx.arena(),
                given.values,
                .{},
            ) catch return error.Invalid;

            if (parsed != .array) {
                return error.Invalid;
            }

            break :blk parsed.array.items;
        } else &.{};

        choice.* = .{
            .part = given.part,
            .take = take,
            .values = values,
        };
    }

    const hashes = [_][]const u8{ in.base, in.ours, in.theirs };
    var loaded: [3][]const u8 = undefined;

    for (hashes, &loaded) |hash, *state| {
        state.* = engine.load(here, hash) catch |err| return failed("resolve", err);
    }

    const merged = three_way.resolve(
        ctx.arena(),
        unit.kind,
        loaded[0],
        loaded[1],
        loaded[2],
        choices,
    ) catch |err| {
        if (err == error.InvalidChoice) {
            return error.Invalid;
        }

        return failed("resolve", err);
    };
    const kept = engine.keep(here, merged.state) catch |err| return failed("resolve", err);

    return .{
        .merged = kept,
        .conflicts = merged.conflicts,
    };
}

pub fn inspect_unit(ctx: *publr.Ctx, in: interface.InspectUnit.In) publr.Error!interface.Inspected {
    std.debug.assert(publr.Host.database(ctx).in_transaction());

    const here = try here_of(ctx);

    return inspect.unit(here, in.from, in.to, in.into, in.unit) catch |err| failed("inspect", err);
}

pub fn compare_unit(ctx: *publr.Ctx, in: interface.Compare.In) publr.Error!interface.Inspected {
    std.debug.assert(in.unit.len <= 1 << 12);

    const here = try here_of(ctx);
    var opened = compare.open(here, in.copy) catch |err| return failed("compare", err);
    defer opened.close();

    const copy = opened.copy;
    const blobs = if (in.copy.len == 0) copy.blobs else try blobs_there(ctx, in.copy);

    return inspect.step(
        here,
        copy.database,
        copy.ctx,
        blobs,
        in.unit,
        in.label,
        in.was,
        in.became,
    ) catch |err| failed("compare", err);
}

/// Where the copy `name` keeps its files' contents: beside its own database.
fn blobs_there(ctx: *Ctx, name: []const u8) Error![]const u8 {
    std.debug.assert(name.len > 0);

    const located = try ctx.call(branches.Locate, .{
        .name = name,
    });

    return state_module.blobs_of(ctx.arena(), located.db_path) catch error.OutOfMemory;
}

pub fn affected(ctx: *publr.Ctx, in: interface.Affected.In) publr.Error!interface.Affected.Out {
    std.debug.assert(in.keys.len <= 1 << 16);

    const here = try here_of(ctx);
    var opened = compare.open(here, in.copy) catch |err| return failed("affected", err);
    defer opened.close();

    const database = opened.copy.database;
    const arena = ctx.arena();
    const page = database.affected_page(
        arena,
        in.keys,
        in.after,
        interface.affected_page_max,
    ) catch |err| {
        return failed("affected", err);
    };

    return .{
        .artifacts = page.artifacts,
        .next = page.next,
    };
}

test {
    std.testing.refAllDecls(states);
}
