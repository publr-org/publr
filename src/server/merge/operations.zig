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

const Ctx = publr.Ctx;
const Error = publr.Error;
const Change = shapes.Change;

pub const Reviewed = struct {
    branch: remotes.Entry,
    into: []const u8,
    changes: []const Change,
    /// The conflicting changes settled already, by unit.
    settled: []const []const u8,
    /// What is kept for those, still fitting both sides.
    kept: []const resolutions.Row,
};

/// What merging `branch` into `into` (its base when empty) changes here; `Elsewhere` when
/// this copy is not `into`.
pub fn reviewed(ctx: *Ctx, branch: []const u8, into: []const u8) Error!Reviewed {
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

    const base = try std.fmt.allocPrint(ctx.arena(), "{s}@base", .{located.entry.name});
    const found = try ctx.call(calls.Changes, .{
        .from = base,
        .to = located.entry.name,
    });
    const kept = try fitting(ctx, located.entry.name, found.changes);

    return .{
        .branch = located.entry,
        .into = target,
        .changes = found.changes,
        .settled = try settled_units(ctx, found.changes, kept),
        .kept = kept,
    };
}

/// What is kept for the branch that still fits: a choice made on a unit changed since, on
/// either side, is dropped, and the unit is to settle again.
/// The review as the branch itself reads it: every change it brings to the copy it merges
/// into, and which of its conflicts were settled there. Nothing is written in either copy.
pub fn reviewed_on_branch(ctx: *Ctx, branch: []const u8) Error!Reviewed {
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
    const base = try std.fmt.allocPrint(ctx.arena(), "{s}@base", .{located.entry.name});
    const found = try ctx.call(calls.Changes, .{
        .from = base,
        .to = "",
        .into = target,
    });
    const kept = try kept_in(ctx, target, located.entry.name, found.changes);

    return .{
        .branch = located.entry,
        .into = target,
        .changes = found.changes,
        .settled = try settled_units(ctx, found.changes, kept),
        .kept = kept,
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

    const found = try reviewed(ctx, in.branch, in.into);
    const sorted = try ctx.arena().dupe(Change, found.changes);

    std.mem.sort(Change, sorted, {}, unit_first);

    const start = start_after(sorted, in.after);
    const end = @min(sorted.len, start + page_max);
    const page = sorted[start..end];
    var settled_here: std.ArrayList([]const u8) = .empty;

    for (page) |change| {
        if (listed(found.settled, change.unit)) {
            try settled_here.append(ctx.arena(), change.unit);
        }
    }

    return .{
        .branch = found.branch.name,
        .into = found.into,
        .totals = totals_of(found),
        .changes = page,
        .settled = settled_here.items,
        .next = if (end < sorted.len) sorted[end - 1].unit else "",
        .warnings = try warnings_of(ctx, found.branch.name, "", found.changes),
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

    for (try modules.missing(ctx, found.branch.name, "", found.changes)) |one| {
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

pub fn accept(ctx: *publr.Ctx, in: shapes.Accept.In) publr.Error!shapes.Accept.Out {
    std.debug.assert(publr.Host.database(ctx).in_transaction());

    const found = try reviewed(ctx, in.branch, in.into);
    var moves: std.ArrayList(shapes.Move) = .empty;
    var left_out: u32 = 0;

    for (found.changes) |change| {
        if (change.unchanged) {
            continue;
        }

        if (listed(in.exclude, change.unit) or listed(in.exclude, change.group)) {
            left_out += 1;
            continue;
        }

        const after = if (change.conflicts.len == 0)
            change.merged
        else
            try settled(ctx, change, in.resolve, found.kept);

        try moves.append(ctx.arena(), .{
            .unit = change.unit,
            .label = change.label,
            .from = change.ours,
            .to = after,
        });
    }

    if (moves.items.len == 0) {
        return ctx.fail(
            .NothingToMerge,
            shapes.nothing_to_merge.message,
            .{},
        );
    }

    try refuse_missing(ctx, found, moves.items);

    const written = try ctx.call(calls.Write, .{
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

    const found = try reviewed(ctx, pulled.name, "");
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

        try text.print(arena, "{s}{s}", .{ separator, conflict.label });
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
