//! `merge.review` and `merge.accept`: a branch merged into the copy it was made from (or
//! another), three ways against its base, so what changed there meanwhile is kept and a part
//! both changed is a conflict, never overwritten. The review lists every change; accepting
//! writes the ones not left out as one change (`merge.write`). Both run in the copy merged
//! into: the admin switches there first.
const std = @import("std");
const publr = @import("../../publr/root.zig");
const calls = @import("../../operations/merge.zig");
const shapes = @import("../../publr/operations/merge.zig");
const remotes = @import("../../operations/branch.zig");
const work = @import("work.zig");
const resolutions = @import("resolutions.zig");
const settling = @import("settling.zig");
const review_status = @import("review_status.zig");
const pulled = @import("pulled.zig");
const held = @import("held.zig");
const modules = @import("modules.zig");
const kept_diff = @import("kept.zig");
const kept_live = @import("kept_live.zig");
const units_module = @import("units.zig");
const engine_module = @import("engine.zig");
const labels_module = @import("labels.zig");
const carried = @import("carried.zig");
const compare = @import("compare.zig");
const unit_operations = @import("unit_operations.zig");

const Ctx = publr.Ctx;
const Error = publr.Error;
const Change = shapes.Change;

pub const Reviewed = struct {
    branch: remotes.Entry,
    into: []const u8,
    /// A page of the changes in the review's order; every one when walked.
    changes: []const Change,
    /// The page past this one starts after this unit; empty on the last.
    next: []const u8 = "",
    /// Every change counted.
    totals: shapes.Totals = .{},
    /// The changes listed, by kind of unit.
    kinds: []const shapes.KindCount = &.{},
    /// Every change with a conflict, on any page.
    conflicted: []const Change = &.{},
    /// The first changes' units, up to `units_max`.
    units: []const []const u8 = &.{},
    /// Units the branch touched still waiting to be merged: the review is whole at 0.
    pending: u32 = 0,
    /// Every change counted by group (`kept.zig`).
    groups: []const kept_diff.GroupCount = &.{},
    /// How many changes the page's filters match, every page together.
    matched: u32 = 0,
    /// Records added and trashed in the branch: merging leaves them out.
    trashed: u32 = 0,
    /// The conflicting changes settled already, by unit.
    settled: []const []const u8,
    /// What is kept for those, still fitting both sides.
    kept: []const resolutions.Row,
    /// Every plugin changed, on any page; every change when walked.
    plugins: []const Change = &.{},
};

/// A page of a branch's kept diff (`kept.zig`); null walks every unit, as pulling the live
/// site into a copy does (it keeps no diff).
pub const Page = kept_diff.Page;

/// A page of `branch`'s kept diff read here, from the branch's own database, once what the
/// copy it merges into (`from`) wrote since is followed (`kept_live.zig`): a batch merged
/// again, the rest counted as still to compare.
fn kept_read(ctx: *Ctx, branch: []const u8, from: []const u8, page: Page) Error!kept_diff.Read {
    std.debug.assert(branch.len > 0);
    std.debug.assert(from.len > 0);

    const here = try unit_operations.here_of(ctx);
    const arena = ctx.arena();
    var base = try based(here, arena, branch, "review");
    defer base.close();
    var there = compare.open(here, branch) catch |err| return unit_operations.failed("review", err);
    defer there.close();
    var into = compare.open(here, from) catch |err| return unit_operations.failed("review", err);
    defer into.close();

    const start = kept_diff.start_of(base.copy.database) catch |err| {
        return unit_operations.failed("review", err);
    };
    const copies: compare.Copies = .{
        .from = base.copy,
        .to = there.copy,
        .into = into.copy,
    };

    kept_live.follow(here, copies, start, kept_diff.batch_max) catch |err| {
        return unit_operations.failed("review", err);
    };

    var read = kept_diff.read(there.copy.database, arena, start, page) catch |err| {
        return unit_operations.failed("review", err);
    };

    const live = into.copy.database;

    read.pending += kept_live.waiting(live, there.copy.database, arena, start) catch |err| {
        return unit_operations.failed("review", err);
    };

    return read;
}

/// A walk's every change as a review reads them: the ones with a conflict, and the totals.
fn walked(
    arena: std.mem.Allocator,
    found: []const Change,
) Error!struct {
    conflicted: []const Change,
    totals: shapes.Totals,
} {
    std.debug.assert(found.len <= shapes.changes_max);

    var totals: shapes.Totals = .{};
    var conflicted: std.ArrayList(Change) = .empty;

    for (found) |change| {
        totals.changes += 1;

        if (std.mem.eql(u8, change.kind, "content")) totals.content += 1 else totals.structure += 1;
        if (std.mem.eql(u8, change.change, "added")) totals.added += 1;
        if (std.mem.eql(u8, change.change, "changed")) totals.changed += 1;
        if (std.mem.eql(u8, change.change, "removed")) totals.removed += 1;
        if (change.conflicts.len > 0) {
            totals.conflicts += 1;
            try conflicted.append(arena, change);
        }
        if (change.unchanged) totals.unchanged += 1;
    }

    return .{
        .conflicted = conflicted.items,
        .totals = totals,
    };
}

/// What merging `branch` into `into` (its base when empty) changes here, a page of its kept
/// diff (every change walked when `page` is null); `Elsewhere` when this copy is not `into`.
pub fn reviewed(ctx: *Ctx, branch: []const u8, into: []const u8, page: ?Page) Error!Reviewed {
    std.debug.assert(ctx.now().ms >= 0);

    const located = try ctx.call(remotes.Locate, .{
        .name = branch,
    });
    const here = try ctx.call(remotes.Locate, .{});

    if (located.entry.kind != .branch or located.base.len == 0) {
        return ctx.fail(
            .NotABranch,
            shapes.not_a_branch.message,
            .{},
        );
    }

    const target = if (into.len == 0) located.entry.from else into;

    if (!std.mem.eql(u8, target, here.entry.name)) {
        return ctx.fail(
            .Elsewhere,
            shapes.elsewhere.message,
            .{},
        );
    }

    // The kept diff is merged into the copy the branch was made from.
    if (page != null and std.mem.eql(u8, target, located.entry.from)) {
        const read = try kept_read(ctx, located.entry.name, located.entry.from, page.?);
        const kept = try fitting(ctx, located.entry.name, read.conflicted);

        return .{
            .branch = located.entry,
            .into = target,
            .changes = read.changes,
            .next = read.next,
            .totals = read.totals,
            .kinds = read.kinds,
            .conflicted = read.conflicted,
            .units = read.units,
            .pending = read.pending,
            .groups = read.groups,
            .matched = read.matched,
            .trashed = read.trashed,
            .settled = try settled_units(ctx, read.conflicted, kept),
            .kept = kept,
            .plugins = read.plugins,
        };
    }

    const base = try std.fmt.allocPrint(ctx.arena(), "{s}@base", .{located.entry.name});
    const found = try ctx.call(calls.Changes, .{
        .from = base,
        .to = located.entry.name,
    });
    const kept = try fitting(ctx, located.entry.name, found.changes);
    const all = try walked(ctx.arena(), found.changes);

    return .{
        .branch = located.entry,
        .into = target,
        .changes = found.changes,
        .totals = all.totals,
        .conflicted = all.conflicted,
        .settled = try settled_units(ctx, found.changes, kept),
        .kept = kept,
        .plugins = found.changes,
    };
}

/// This branch's diff kept: a batch of the units it touched merged, against its base and the
/// copy it merges into. Answers how many still wait; 0 in a copy that is no branch.
pub fn refresh_kept(ctx: *Ctx) Error!u32 {
    std.debug.assert(ctx.now().ms >= 0);

    const here_entry = try ctx.call(remotes.Locate, .{});

    if (here_entry.entry.kind != .branch or here_entry.base.len == 0) {
        return 0;
    }

    const here = try unit_operations.here_of(ctx);
    const name = here_entry.entry.name;
    var base = try based(here, ctx.arena(), name, "diff");
    defer base.close();
    var into = compare.open(here, here_entry.entry.from) catch |err| {
        return unit_operations.failed("diff", err);
    };
    defer into.close();

    const start = kept_diff.start_of(base.copy.database) catch |err| {
        return unit_operations.failed("diff", err);
    };

    const copies: compare.Copies = .{
        .from = base.copy,
        .to = here.copy(),
        .into = into.copy,
    };
    const left = kept_diff.refresh(here, copies, start) catch |err| {
        return unit_operations.failed("diff", err);
    };

    // What the copy merged into wrote since, followed too.
    kept_live.follow(here, copies, start, kept_diff.batch_max) catch |err| {
        return unit_operations.failed("diff", err);
    };

    const branch = here.copy().database;
    const live = kept_live.waiting(into.copy.database, branch, ctx.arena(), start) catch |err| {
        return unit_operations.failed("diff", err);
    };

    return left + live;
}

/// Whether every one of `units` was made in this branch by `actor` and is still only theirs
/// (`kept_diff.made_here_by`); false in a copy that is no branch.
pub fn made_here_by(ctx: *Ctx, made: []const []const u8, actor: []const u8) Error!bool {
    std.debug.assert(actor.len > 0);

    if (made.len == 0) {
        return false;
    }

    const here_entry = try ctx.call(remotes.Locate, .{});

    if (here_entry.entry.kind != .branch or here_entry.base.len == 0) {
        return false;
    }

    const here = try unit_operations.here_of(ctx);
    const name = here_entry.entry.name;
    var base = try based(here, ctx.arena(), name, "diff");
    defer base.close();

    const start = kept_diff.start_of(base.copy.database) catch |err| {
        return unit_operations.failed("diff", err);
    };

    for (made) |unit| {
        const own = kept_diff.made_here_by(
            here.copy().database,
            base.copy.database,
            ctx.arena(),
            start,
            unit,
            actor,
        ) catch |err| return unit_operations.failed("diff", err);

        if (!own) return false;
    }

    return true;
}

/// `wanted` made what this branch's base holds, written as one change (`merge.write`, source
/// `reset`). With `actor` (a device), only units every write to since the branch was made is
/// its own: any other refuses the whole reset.
pub fn reset(ctx: *Ctx, wanted: []const []const u8, actor: []const u8) Error!shapes.Reset.Out {
    std.debug.assert(wanted.len > 0);

    const here_entry = try ctx.call(remotes.Locate, .{});

    if (here_entry.entry.kind != .branch or here_entry.base.len == 0) {
        return ctx.fail(.NotABranch, shapes.not_a_branch.message, .{});
    }

    const here = try unit_operations.here_of(ctx);
    const name = here_entry.entry.name;
    const arena = ctx.arena();
    var base = try based(here, arena, name, "reset");
    defer base.close();

    const start = kept_diff.start_of(base.copy.database) catch |err| {
        return unit_operations.failed("reset", err);
    };
    const moves = try arena.alloc(shapes.Move, wanted.len);

    for (wanted, moves) |text, *move| {
        const unit = units_module.Unit.parse(text) orelse return error.Invalid;

        if (actor.len > 0) {
            const branch = here.copy().database;
            const own = kept_diff.changed_only_by(branch, arena, start, text, actor) catch |err| {
                return unit_operations.failed("reset", err);
            };

            if (!own) return ctx.fail(.NotOwnWork, shapes.not_own_work.message, .{});
        }

        const was = units_module.capture(publr.Host.io(ctx), arena, base.copy, unit) catch |err| {
            return unit_operations.failed("reset", err);
        };
        const to = engine_module.keep(here, was) catch |err| return reset_failed(err);
        const from = engine_module.current(here, unit) catch |err| return reset_failed(err);
        const named = labels_module.of(arena, ctx, unit) catch |err| return reset_failed(err);

        move.* = .{
            .unit = text,
            .label = named.label,
            .from = from,
            .to = to,
        };
    }

    const written = try unit_operations.write(ctx, .{
        .title = try std.fmt.allocPrint(arena, "Reset in {s}", .{name}),
        .source = "reset",
        .origin = name,
        .moves = moves,
    });

    return .{
        .items = written.items,
    };
}

/// The review as the branch itself reads it: every change it brings to the copy it merges
/// into, and which of its conflicts were settled there. Nothing is written in either copy
/// but its kept diff, following what that copy wrote since (`kept_read`).
pub fn reviewed_on_branch(ctx: *Ctx, branch: []const u8, page: Page) Error!Reviewed {
    std.debug.assert(ctx.now().ms >= 0);

    const located = try ctx.call(remotes.Locate, .{
        .name = branch,
    });
    const here = try ctx.call(remotes.Locate, .{});

    if (located.entry.kind != .branch or located.base.len == 0) {
        return ctx.fail(
            .NotABranch,
            shapes.not_a_branch.message,
            .{},
        );
    }

    if (!std.mem.eql(u8, located.entry.name, here.entry.name)) {
        return ctx.fail(
            .Elsewhere,
            "A branch's review is in the branch itself: switch to it, or `publr --env <branch>`",
            .{},
        );
    }

    const target = located.entry.from;
    const read = try kept_read(ctx, located.entry.name, located.entry.from, page);
    const kept = try kept_in(ctx, target, located.entry.name, read.conflicted);

    return .{
        .branch = located.entry,
        .into = target,
        .changes = read.changes,
        .next = read.next,
        .totals = read.totals,
        .kinds = read.kinds,
        .conflicted = read.conflicted,
        .units = read.units,
        .pending = read.pending,
        .groups = read.groups,
        .matched = read.matched,
        .trashed = read.trashed,
        .settled = try settled_units(ctx, read.conflicted, kept),
        .kept = kept,
        .plugins = read.plugins,
    };
}

/// What was settled for the branch in the copy it merges into, still fitting both sides;
/// read there, never written.
fn kept_in(
    ctx: *Ctx,
    target: []const u8,
    branch: []const u8,
    changes: []const Change,
) Error![]const resolutions.Row {
    std.debug.assert(target.len > 0 and branch.len > 0);

    const state = @import("state.zig").of(ctx) orelse return &.{};
    const there = try ctx.call(remotes.Locate, .{
        .name = target,
    });
    const path = try ctx.arena().dupeSentinel(u8, there.db_path, 0);
    const connection = state.databases.open(ctx.arena(), path) catch return error.Unavailable;
    defer connection.close(ctx.arena());

    const rows = resolutions.of_branch(
        connection,
        ctx.arena(),
        branch,
    ) catch return error.Unavailable;
    var fits: std.ArrayList(resolutions.Row) = .empty;

    for (rows) |row| {
        if (fits_change(changes, row)) {
            try fits.append(ctx.arena(), row);
        }
    }

    return fits.items;
}

fn fits_change(changes: []const Change, row: resolutions.Row) bool {
    std.debug.assert(changes.len <= 1 << 24);

    for (changes) |change| {
        const same_unit = std.mem.eql(u8, change.unit, row.unit);

        if (same_unit and change.conflicts.len > 0 and
            std.mem.eql(u8, change.ours, row.ours) and std.mem.eql(u8, change.theirs, row.theirs))
        {
            return true;
        }
    }

    return false;
}

/// What is kept for the branch that still fits: a choice made on a unit changed since, on
/// either side, is dropped, and the unit is to settle again.
fn fitting(ctx: *Ctx, branch: []const u8, changes: []const Change) Error![]const resolutions.Row {
    std.debug.assert(branch.len > 0);

    const kept = resolutions.of_branch(
        publr.Host.database(ctx),
        ctx.arena(),
        branch,
    ) catch return error.Unavailable;
    var fits: std.ArrayList(resolutions.Row) = .empty;

    for (kept) |row| {
        const still = for (changes) |change| {
            const same_unit = std.mem.eql(u8, change.unit, row.unit);

            if (same_unit and change.conflicts.len > 0 and
                std.mem.eql(u8, change.ours, row.ours) and std.mem.eql(
                u8,
                change.theirs,
                row.theirs,
            )) {
                break true;
            }
        } else false;

        if (still) {
            try fits.append(ctx.arena(), row);
        } else {
            resolutions.drop_unit(
                publr.Host.database(ctx),
                branch,
                row.unit,
            ) catch return error.Unavailable;
        }
    }

    return fits.items;
}

/// The conflicting changes with a choice kept for every conflicting part.
fn settled_units(
    ctx: *Ctx,
    changes: []const Change,
    kept: []const resolutions.Row,
) Error![]const []const u8 {
    std.debug.assert(ctx.now().ms >= 0);

    var units: std.ArrayList([]const u8) = .empty;

    for (changes) |change| {
        if (change.conflicts.len == 0) {
            continue;
        }

        const all = for (change.conflicts) |part| {
            if (choice_kept(kept, change.unit, part) == null) {
                break false;
            }
        } else true;

        if (all) {
            try units.append(ctx.arena(), change.unit);
        }
    }

    return units.items;
}

fn choice_kept(kept: []const resolutions.Row, unit: []const u8, part: []const u8) ?resolutions.Row {
    std.debug.assert(kept.len <= 1 << 24);

    for (kept) |row| {
        if (std.mem.eql(u8, row.unit, unit) and std.mem.eql(u8, row.part, part)) {
            return row;
        }
    }

    return null;
}

/// The most changes one page of the review holds.
pub const page_max = shapes.page_max;

pub fn review(ctx: *publr.Ctx, in: shapes.Review.In) publr.Error!shapes.Review.Out {
    std.debug.assert(publr.Host.database(ctx).in_transaction());

    const found = try reviewed(ctx, in.branch, in.into, .{
        .after = in.after,
        .limit = page_max,
    });
    var settled_here: std.ArrayList([]const u8) = .empty;

    for (found.changes) |change| {
        if (listed(found.settled, change.unit)) {
            try settled_here.append(ctx.arena(), change.unit);
        }
    }

    return .{
        .branch = found.branch.name,
        .into = found.into,
        .totals = totals_of(found),
        .changes = found.changes,
        .settled = settled_here.items,
        .next = found.next,
        .comparing = found.pending,
        .warnings = try warnings_of(ctx, found.branch.name, "", found.plugins),
    };
}

/// Each plugin that merging `changes` of `from` into `into` leaves without its module, in
/// words; "" is the copy answering.
pub fn warnings_of(
    ctx: *Ctx,
    from: []const u8,
    into: []const u8,
    changes: []const Change,
) Error![]const []const u8 {
    const said = try warned(ctx, from, into, changes);
    const texts = try ctx.arena().alloc([]const u8, said.len);

    for (said, texts) |one, *text| {
        text.* = one.message;
    }

    std.debug.assert(texts.len == said.len);

    return texts;
}

/// `warnings_of` as a page's notice lists them (`Item`: `code` and `text`).
pub fn notices_of(
    comptime Item: type,
    ctx: *Ctx,
    from: []const u8,
    into: []const u8,
    changes: []const Change,
) Error![]const Item {
    const said = try warned(ctx, from, into, changes);
    const items = try ctx.arena().alloc(Item, said.len);

    for (said, items) |one, *item| {
        item.* = .{
            .code = "",
            .text = one.message,
        };
    }

    std.debug.assert(items.len == said.len);

    return items;
}

const warned = modules.missing;

/// Refuses to write a plugin among `moves` whose module is nowhere: the write would fail, or
/// the site would go live with a plugin that does not run.
fn refuse_missing(ctx: *Ctx, found: Reviewed, moves: []const shapes.Move) Error!void {
    std.debug.assert(found.branch.name.len > 0);

    for (try modules.missing(ctx, found.branch.name, "", found.plugins)) |one| {
        const written = for (moves) |move| {
            if (std.mem.eql(u8, move.unit, one.unit)) {
                break true;
            }
        } else false;

        if (one.blocks and written) {
            // What a pull brought down is only a copy: the site itself is put right.
            const place = if (std.mem.eql(u8, found.branch.name, pulled.name))
                "on the site it came from, then pull again"
            else
                "in the branch, then merge again";

            return ctx.fail(.ModuleMissing, "{text} Do it {place}.", .{
                .text = one.text,
                .place = place,
            });
        }
    }
}

fn unit_first(_: void, left: Change, right: Change) bool {
    return std.mem.lessThan(u8, left.unit, right.unit);
}

/// Whether `unit` is listed no later than `after`: on a page before the one past it.
fn listed_before(unit: []const u8, after: []const u8) bool {
    std.debug.assert(unit.len > 0);

    return after.len > 0 and !std.mem.lessThan(u8, after, unit);
}

/// Where the page past the unit `after` starts in `sorted` (ordered by unit): the first
/// unit after it, whether or not it is still listed.
pub fn start_after(sorted: []const Change, after: []const u8) u32 {
    var start: u32 = 0;

    while (start < sorted.len and listed_before(sorted[start].unit, after)) {
        start += 1;
    }

    std.debug.assert(start <= sorted.len);

    return start;
}

pub fn totals_of(found: Reviewed) shapes.Totals {
    // Counted where the review was read (`COUNT()` over the kept diff, or as it was walked);
    // counted here only from a list given whole.
    if (found.totals.changes > 0) {
        var kept_totals = found.totals;

        kept_totals.settled = @intCast(found.settled.len);

        return kept_totals;
    }

    var totals = std.mem.zeroes(shapes.Totals);

    for (found.changes) |change| {
        totals.changes += 1;

        if (std.mem.eql(u8, change.kind, "content")) totals.content += 1 else totals.structure += 1;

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

    totals.settled = @intCast(found.settled.len);

    std.debug.assert(totals.content + totals.structure == totals.changes);

    return totals;
}

/// Changes read per page while accepting: each page in its own memory, only its moves kept.
const accept_page: u32 = 500;

pub fn accept(ctx: *publr.Ctx, in: shapes.Accept.In) publr.Error!shapes.Accept.Out {
    std.debug.assert(publr.Host.database(ctx).in_transaction());

    const found = try reviewed(ctx, in.branch, in.into, .{
        .limit = 1,
    });

    if (found.pending > 0) {
        return ctx.fail(.Comparing, shapes.comparing.message, .{
            .count = try std.fmt.allocPrint(ctx.arena(), "{d}", .{found.pending}),
        });
    }

    const gathered = try moves_of(ctx, in, found);
    const moves = gathered.moves;
    var left_out = gathered.left_out;

    // Records the branch added and trashed: never merged as trash.
    left_out += found.trashed;

    if (moves.items.len == 0) {
        return ctx.fail(
            .NothingToMerge,
            shapes.nothing_to_merge.message,
            .{},
        );
    }

    try refuse_missing(ctx, found, moves.items);

    // The write's own code, as `merge.write` runs it: its moves and what it made stay where
    // they are, never copied across a call (thousands of units).
    const written = try unit_operations.write(ctx, .{
        .title = try std.fmt.allocPrint(ctx.arena(), "Merge {s}", .{found.branch.title}),
        .source = "merge",
        .origin = found.branch.name,
        .moves = moves.items,
    });

    if (written.conflicts.len > 0) {
        return ctx.fail(.Conflict, "Changed here since, on both sides: {conflicts}", .{
            .conflicts = try conflicts_text(ctx.arena(), written.conflicts),
        });
    }

    resolutions.drop_branch(
        publr.Host.database(ctx),
        found.branch.name,
    ) catch return error.Unavailable;

    // The live site pulled into a copy, all of it in: the copy's base is what was pulled.
    if (!written.held and left_out == 0 and std.mem.eql(u8, found.branch.name, pulled.name)) {
        try pulled_in(ctx);
    }

    return .{
        .state = if (written.held) "held" else "applied",
        .merged = @intCast(moves.items.len),
        .left_out = left_out,
    };
}

/// The live site as pulled into this copy merged here: every change that merges cleanly
/// written as one change; the ones both changed differently left for the copy's review.
/// With none left, the copy's base is what was pulled.
pub fn pull(ctx: *publr.Ctx, in: shapes.Pull.In) publr.Error!shapes.Pull.Out {
    std.debug.assert(publr.Host.database(ctx).in_transaction());

    _ = in;

    if (try pulled_folder(ctx) == null) {
        return ctx.fail(.NothingPulled, shapes.nothing_pulled.message, .{});
    }

    const found = try reviewed(ctx, pulled.name, "", null);
    var moves: std.ArrayList(shapes.Move) = .empty;
    var waiting: u32 = 0;

    for (found.changes) |change| {
        if (change.unchanged) {
            continue;
        }

        if (change.conflicts.len > 0) {
            waiting += 1;
            continue;
        }

        try moves.append(ctx.arena(), .{
            .unit = change.unit,
            .label = change.label,
            .from = change.ours,
            .to = change.merged,
        });
    }

    try refuse_missing(ctx, found, moves.items);

    const written = try ctx.call(calls.Write, .{
        .title = try std.fmt.allocPrint(ctx.arena(), "Pulled {s}", .{found.branch.title}),
        .source = "merge",
        .origin = pulled.name,
        .moves = moves.items,
    });

    if (written.conflicts.len > 0) {
        return ctx.fail(.Conflict, "Changed here since, on both sides: {conflicts}", .{
            .conflicts = try conflicts_text(ctx.arena(), written.conflicts),
        });
    }

    const merged: u32 = if (written.held) 0 else @intCast(moves.items.len);

    if (written.held or waiting > 0) {
        return .{
            .state = if (written.held) "held" else "settling",
            .merged = merged,
            .conflicts = waiting,
            .review = pulled.review_path,
        };
    }

    try pulled_in(ctx);

    return .{
        .state = "taken",
        .merged = merged,
        .conflicts = 0,
    };
}

/// The folder the live site was pulled into, when this copy has one waiting; null for none,
/// or for a branch of another site that is only named `pulled`.
fn pulled_folder(ctx: *Ctx) Error!?[]const u8 {
    std.debug.assert(pulled.name.len > 0);

    const here = try ctx.call(remotes.Locate, .{});
    const there = ctx.call(remotes.Locate, .{
        .name = pulled.name,
    }) catch |err| switch (err) {
        error.NotFound => return null,
        else => return err,
    };
    const expected = try std.fs.path.join(ctx.arena(), &.{ here.folder, pulled.folder });

    return if (std.mem.eql(u8, there.folder, expected)) there.folder else null;
}

/// All of what was pulled is in: the copy's base becomes it, and what was settled for it goes.
fn pulled_in(ctx: *Ctx) Error!void {
    std.debug.assert(ctx.now().ms >= 0);

    if (try pulled_folder(ctx) == null) {
        return;
    }

    const here = try ctx.call(remotes.Locate, .{});

    pulled.finish(publr.Host.io(ctx), ctx.arena(), here.folder) catch |err| {
        std.log.warn("merge: the copy's base not moved to what was pulled: {t}", .{err});

        return error.Unavailable;
    };
    resolutions.drop_branch(
        publr.Host.database(ctx),
        pulled.name,
    ) catch return error.Unavailable;
    held.forget_all(publr.Host.database(ctx)) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Unavailable,
    };
}

/// The units changed on both sides, by name, up to what a failure's message holds.
fn conflicts_text(arena: std.mem.Allocator, conflicts: []const shapes.Unwritten) Error![]const u8 {
    std.debug.assert(conflicts.len > 0);

    var text: std.ArrayList(u8) = .empty;

    for (conflicts, 0..) |conflict, index| {
        const separator = if (index == 0) "" else ", ";

        const name = if (conflict.label.len > 0) conflict.label else conflict.unit;

        try text.print(arena, "{s}{s}", .{ separator, name });
    }

    const limit = publr.operation.failure_message_len_max / 2;

    return text.items[0..@min(text.items.len, limit)];
}

/// The change merged again with the person's choices, given here or kept from settling it;
/// `Unsettled` while a part has none.
fn settled(
    ctx: *Ctx,
    change: Change,
    given: []const shapes.Resolution,
    kept: []const resolutions.Row,
) Error![]const u8 {
    std.debug.assert(change.conflicts.len > 0);

    var choices: std.ArrayList(shapes.Choice) = .empty;

    for (given) |resolution| {
        if (std.mem.eql(u8, resolution.unit, change.unit)) {
            try choices.append(ctx.arena(), .{
                .part = resolution.part,
                .take = resolution.take,
                .values = resolution.values,
            });
        }
    }

    if (choices.items.len == 0) {
        for (kept) |row| {
            if (std.mem.eql(u8, row.unit, change.unit)) {
                try choices.append(ctx.arena(), .{
                    .part = row.part,
                    .take = row.take,
                    .values = row.chosen,
                });
            }
        }
    }

    if (choices.items.len == 0) {
        return ctx.fail(
            .Unsettled,
            shapes.unsettled.message,
            .{},
        );
    }

    const resolved = try ctx.call(calls.ResolveUnit, .{
        .unit = change.unit,
        .base = change.base,
        .ours = change.ours,
        .theirs = change.theirs,
        .choices = choices.items,
    });

    if (resolved.conflicts.len > 0) {
        return ctx.fail(
            .Unsettled,
            shapes.unsettled.message,
            .{},
        );
    }

    return resolved.merged;
}

fn listed(list: []const []const u8, text: []const u8) bool {
    for (list) |entry| {
        if (std.mem.eql(u8, entry, text)) {
            std.debug.assert(entry.len == text.len);

            return true;
        }
    }

    return false;
}

/// The newest write that changed this copy since it was made, by its activity entry; 0 for
/// none.
fn newest_here(ctx: *Ctx) Error!i64 {
    const here = try ctx.call(remotes.Locate, .{});
    const done = try work.newest(ctx, here.entry.created_at_ms);

    std.debug.assert(here.entry.name.len > 0);

    return if (done) |last| last.id else 0;
}

fn in_branch(ctx: *Ctx, branch: []const u8) Error!void {
    const here = try ctx.call(remotes.Locate, .{});

    std.debug.assert(branch.len > 0);

    if (here.entry.kind != .branch or !std.mem.eql(u8, here.entry.name, branch)) {
        return ctx.fail(.Elsewhere, shapes.in_the_branch.message, .{});
    }
}

/// What a review says, checked before anything is read: a status it knows, a body that fits,
/// and words for a comment.
fn said_well(ctx: *Ctx, status_said: []const u8, body: []const u8) Error!void {
    std.debug.assert(body.len <= 1 << 30);

    if (!review_status.known(status_said)) {
        return ctx.fail(.UnknownStatus, "A review says `approved`, `needs_changes`, " ++
            "`commented` or `withdrawn`", .{});
    }

    if (body.len > review_status.body_max) {
        return ctx.fail(.TooLong, "A review says at most 20,000 bytes", .{});
    }

    if (body.len == 0 and std.mem.eql(u8, status_said, "commented")) {
        return ctx.fail(.EmptyComment, "A comment says something: write a `body`", .{});
    }
}

pub fn mark(ctx: *publr.Ctx, in: shapes.Mark.In) publr.Error!shapes.Status.Out {
    std.debug.assert(publr.Host.database(ctx).in_transaction());

    const body = std.mem.trim(u8, in.body, " \t\r\n");
    const database = publr.Host.database(ctx);

    try said_well(ctx, in.status, body);
    try in_branch(ctx, in.branch);

    const newest = try newest_here(ctx);

    if (std.mem.eql(u8, in.status, "withdrawn")) {
        const standing = review_status.of(database, ctx.arena(), in.branch) catch {
            return error.Unavailable;
        };
        const current = if (standing) |row| row.seq == newest else false;

        if (!current) {
            return ctx.fail(.NothingToWithdraw, "No verdict stands on the branch as it is", .{});
        }
    }

    review_status.put(database, in.branch, .{
        .status = in.status,
        .body = body,
        .seq = newest,
        .now_ms = ctx.now().ms,
        .by = ctx.caller().user_id(),
    }) catch return error.Unavailable;

    return .{
        .status = in.status,
        .seq = newest,
        .current = true,
        .newest = newest,
    };
}

pub fn status(ctx: *publr.Ctx, in: shapes.Status.In) publr.Error!shapes.Status.Out {
    std.debug.assert(in.branch.len > 0);

    try in_branch(ctx, in.branch);

    const database = publr.Host.database(ctx);
    const said = review_status.of(database, ctx.arena(), in.branch) catch {
        return error.Unavailable;
    };
    const reviews = review_status.list(database, ctx.arena(), in.branch) catch {
        return error.Unavailable;
    };
    const newest = try newest_here(ctx);
    const row = said orelse return .{
        .status = "",
        .seq = 0,
        .current = false,
        .newest = newest,
        .reviews = reviews,
    };

    std.debug.assert(reviews.len > 0);

    return .{
        .status = row.status,
        .seq = row.seq,
        .current = row.seq == newest,
        .newest = newest,
        .reviews = reviews,
    };
}

test "a review answers a page past the unit asked, counting every change" {
    const units = [_][]const u8{ "app:www", "record:a1", "record:a2", "record:b7" };
    var changes: [units.len]Change = undefined;

    for (units, &changes, 0..) |unit, *change, index| {
        change.* = .{
            .unit = unit,
            .label = unit,
            .kind = if (index == 0) "structure" else "content",
            .group = "post",
            .change = if (index == 3) "removed" else "added",
            .conflicts = if (index == 2) &.{"record_values#live.title"} else &.{},
            .unchanged = index == 1,
        };
    }

    try std.testing.expectEqual(@as(usize, 0), start_after(&changes, ""));
    try std.testing.expectEqual(@as(usize, 2), start_after(&changes, "record:a1"));
    // A unit no longer listed: the page starts at the first after it.
    try std.testing.expectEqual(@as(usize, 3), start_after(&changes, "record:b"));
    try std.testing.expectEqual(@as(usize, 4), start_after(&changes, "record:b7"));

    const totals = totals_of(.{
        .branch = .{
            .name = "big",
            .title = "Big",
            .kind = .branch,
        },
        .into = "staging",
        .changes = &changes,
        .settled = &.{"record:a2"},
        .kept = &.{},
    });

    try std.testing.expectEqual(@as(u32, 4), totals.changes);
    try std.testing.expectEqual(@as(u32, 3), totals.content);
    try std.testing.expectEqual(@as(u32, 1), totals.structure);
    try std.testing.expectEqual(@as(u32, 3), totals.added);
    try std.testing.expectEqual(@as(u32, 1), totals.removed);
    try std.testing.expectEqual(@as(u32, 1), totals.conflicts);
    try std.testing.expectEqual(@as(u32, 1), totals.settled);
    try std.testing.expectEqual(@as(u32, 1), totals.unchanged);
    try std.testing.expect(page_max == 200);
    try std.testing.expect(shapes.changes_max > page_max);
}

/// `<name>@base`, the copy a branch was made from as it was then, opened here.
fn based(
    here: engine_module.Here,
    arena: std.mem.Allocator,
    name: []const u8,
    comptime what: []const u8,
) Error!compare.Opened {
    std.debug.assert(name.len > 0);
    std.debug.assert(what.len > 0);

    const ref = try std.fmt.allocPrint(arena, "{s}@base", .{name});

    return compare.open(here, ref) catch |err| unit_operations.failed(what, err);
}

fn reset_failed(err: anyerror) Error {
    std.debug.assert(@intFromError(err) > 0);

    return unit_operations.failed("reset", err);
}

/// What accepting writes, and how many changes it leaves out.
const Gathered = struct {
    moves: std.ArrayList(shapes.Move),
    left_out: u32,
};

/// Every change accepting writes, read a page of the kept diff at a time, each page's states
/// carried here and let go once its moves are kept; and how many were left out.
fn moves_of(
    ctx: *Ctx,
    in: shapes.Accept.In,
    found: Reviewed,
) Error!Gathered {
    std.debug.assert(found.pending == 0);
    std.debug.assert(in.branch.len > 0);

    const outer = ctx.arena();
    // Room for every change once (counted by the kept diff): grown, it would leave each
    // smaller list behind in the arena.
    var moves: std.ArrayList(shapes.Move) = try .initCapacity(outer, found.totals.changes);
    var left_out: u32 = 0;
    var after: []const u8 = "";

    while (true) {
        var step = ctx.scope();
        defer step.end();

        const page = try reviewed(ctx, in.branch, in.into, .{
            .after = after,
            .limit = accept_page,
            .leave_trashed = true,
        });

        try carried.from_branch(ctx, in.branch, page.changes);

        for (page.changes) |change| {
            if (change.unchanged) {
                continue;
            }

            if (listed(in.exclude, change.unit) or listed(in.exclude, change.group)) {
                left_out += 1;
                continue;
            }

            const to = if (change.conflicts.len == 0)
                change.merged
            else
                try settled(ctx, change, in.resolve, found.kept);

            try moves.append(outer, .{
                .unit = try outer.dupe(u8, change.unit),
                // Named by its unit: a name is read only for a conflict's message.
                .label = "",
                .from = try outer.dupe(u8, change.ours),
                .to = try outer.dupe(u8, to),
            });
        }

        if (page.next.len == 0) {
            break;
        }

        after = try outer.dupe(u8, page.next);
    }

    return .{
        .moves = moves,
        .left_out = left_out,
    };
}
