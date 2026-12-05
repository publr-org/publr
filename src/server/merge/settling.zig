//! `merge.inspect` and `merge.settle`: one conflicting unit read part by part, and how a
//! person settled it kept until the merge is made. What is kept fits only the two states it
//! was settled against; the review drops it once either side changes, and accepting checks
//! it again.
const std = @import("std");
const publr = @import("../../publr/root.zig");
const calls = @import("../../operations/merge.zig");
const shapes = @import("../../publr/operations/merge.zig");
const remotes = @import("../../operations/branch.zig");
const resolutions = @import("resolutions.zig");

const Ctx = publr.Ctx;
const Error = publr.Error;
/// A choice for one part, as a person makes it.
pub const Choice = shapes.Choice;

/// The branch, checked: a branch with a base. Its base's ref and its own.
pub const Refs = struct {
    base: []const u8,
    branch: []const u8,
};

pub fn refs_of(ctx: *Ctx, branch: []const u8) Error!Refs {
    std.debug.assert(ctx.now().ms >= 0);

    const located = try ctx.call(remotes.Locate, .{
        .name = branch,
    });

    if (located.entry.kind != .branch or located.base.len == 0) {
        return ctx.fail(
            .NotABranch,
            shapes.not_a_branch.message,
            .{},
        );
    }

    const base = try std.fmt.allocPrint(ctx.arena(), "{s}@base", .{located.entry.name});

    return .{
        .base = base,
        .branch = located.entry.name,
    };
}

pub fn inspect(ctx: *publr.Ctx, in: shapes.Inspect.In) publr.Error!shapes.Inspect.Out {
    std.debug.assert(publr.Host.database(ctx).in_transaction());

    const refs = try refs_of(ctx, in.branch);
    const inspected = try ctx.call(calls.InspectUnit, .{
        .from = refs.base,
        .to = refs.branch,
        .unit = in.unit,
    });
    const kept = resolutions.of_branch(
        publr.Host.database(ctx),
        ctx.arena(),
        refs.branch,
    ) catch return error.Unavailable;
    var choices: std.ArrayList(Choice) = .empty;

    for (kept) |row| {
        const fits = std.mem.eql(u8, row.unit, in.unit) and
            std.mem.eql(u8, row.ours, inspected.ours) and
            std.mem.eql(u8, row.theirs, inspected.theirs);

        if (fits) {
            try choices.append(ctx.arena(), .{
                .part = row.part,
                .take = row.take,
                .values = row.chosen,
            });
        }
    }

    return .{
        .inspected = inspected,
        .choices = choices.items,
    };
}

pub fn settle(ctx: *publr.Ctx, in: shapes.Settle.In) publr.Error!shapes.Settle.Out {
    std.debug.assert(publr.Host.database(ctx).in_transaction());

    if (in.choices.len == 0) {
        return ctx.fail(
            .Unsettled,
            shapes.unsettled.message,
            .{},
        );
    }

    const refs = try refs_of(ctx, in.branch);
    const inspected = try ctx.call(calls.InspectUnit, .{
        .from = refs.base,
        .to = refs.branch,
        .unit = in.unit,
    });
    const choices = try ctx.arena().alloc(shapes.Choice, in.choices.len);

    for (in.choices, choices) |given, *choice| {
        choice.* = .{
            .part = given.part,
            .take = given.take,
            .values = given.values,
        };
    }

    const resolved = try ctx.call(calls.ResolveUnit, .{
        .unit = in.unit,
        .base = inspected.base,
        .ours = inspected.ours,
        .theirs = inspected.theirs,
        .choices = choices,
    });

    if (resolved.conflicts.len > 0) {
        return ctx.fail(
            .Unsettled,
            shapes.unsettled.message,
            .{},
        );
    }

    const rows = try ctx.arena().alloc(resolutions.Row, in.choices.len);

    for (in.choices, rows) |given, *row| {
        row.* = .{
            .unit = in.unit,
            .part = given.part,
            .take = given.take,
            .chosen = given.values,
            .ours = inspected.ours,
            .theirs = inspected.theirs,
        };
    }

    resolutions.put(
        publr.Host.database(ctx),
        refs.branch,
        rows,
        ctx.now().ms,
        ctx.caller().user_id(),
    ) catch {
        return error.Unavailable;
    };

    return .{
        .settled = @intCast(rows.len),
    };
}
