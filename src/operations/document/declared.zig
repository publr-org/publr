//! A definition declared in code, changed by hand: only the fields people added may differ.
//! What a change would alter of the declared part is refused by name, with what to do
//! instead, never dropped behind a success.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const model = @import("../../model.zig");
const equal = @import("../../publr/equal.zig");

const Ctx = sdk.Ctx;
const Error = sdk.Error;
const Def = model.content_type.Def;
const Field = model.field.Def;
const Problem = sdk.operation.Problem;

/// The definition's members people may change on a declared one, or that say who declared it.
const open_members = [_][]const u8{ "fields", "group", "taxonomies", "system", "owner" };

/// Refuses `given` when it changes what the plugin declared. `stored` is the definition as
/// kept, its first `locked` fields the declared ones; `read` is the same as it is read,
/// with what other plugins and the site lay over it: either sent back is no change.
pub fn refuse_changes(
    ctx: *Ctx,
    stored: Def,
    read: Def,
    given: Def,
    locked: u32,
) Error!void {
    std.debug.assert(stored.system);
    std.debug.assert(locked <= stored.fields.len);
    std.debug.assert(locked <= read.fields.len);

    var problems: std.ArrayList(Problem) = .empty;

    inline for (comptime std.meta.fieldNames(Def)) |name| {
        if (comptime !named_in(&open_members, name)) {
            const wanted = @field(given, name);
            const same = equal.deep(wanted, @field(stored, name)) or
                equal.deep(wanted, @field(read, name));

            if (!same) {
                try add(ctx, &problems, .{
                    .field = name,
                    .message = try member_kept(ctx, stored, name),
                });
            }
        }
    }

    for (stored.fields[0..locked], read.fields[0..locked], 0..) |own, shown, index| {
        const sent = index < given.fields.len and
            std.mem.eql(u8, given.fields[index].name, own.name);

        if (!sent) {
            try add(ctx, &problems, .{
                .field = own.name,
                .message = try field_missing(ctx, stored, own.name),
            });

            break;
        }

        try field_changes(ctx, &problems, stored, own, shown, given.fields[index]);
    }

    try taxonomy_changes(ctx, &problems, stored, given);

    if (problems.items.len > 0) {
        return ctx.refuse(problems.items);
    }
}

/// Each member of a declared field that `given` has otherwise.
fn field_changes(
    ctx: *Ctx,
    problems: *std.ArrayList(Problem),
    stored: Def,
    own: Field,
    shown: Field,
    given: Field,
) Error!void {
    std.debug.assert(own.locked);
    std.debug.assert(std.mem.eql(u8, own.name, given.name));

    inline for (comptime std.meta.fieldNames(Field)) |name| {
        // `locked` says who declared the field; leaving it out changes nothing.
        if (comptime !std.mem.eql(u8, name, "locked")) {
            const wanted = @field(given, name);
            const same = equal.deep(wanted, @field(own, name)) or
                equal.deep(wanted, @field(shown, name));

            if (!same) {
                try add(ctx, problems, .{
                    .field = own.name,
                    .message = try field_kept(ctx, stored, own.name, name),
                });
            }
        }
    }
}

/// Each declared taxonomy `given` leaves out or takes off.
fn taxonomy_changes(
    ctx: *Ctx,
    problems: *std.ArrayList(Problem),
    stored: Def,
    given: Def,
) Error!void {
    std.debug.assert(stored.system);

    for (stored.taxonomies) |own| {
        if (!own.locked) {
            continue;
        }

        const kept = for (given.taxonomies) |classified| {
            if (std.mem.eql(u8, classified.taxonomy, own.taxonomy)) {
                break !classified.removed;
            }
        } else false;

        if (!kept) {
            try add(ctx, problems, .{
                .field = "taxonomies",
                .message = try std.fmt.allocPrint(
                    ctx.arena,
                    "`{s}` is filed under `{s}` by {s}: it stays in `taxonomies`",
                    .{ stored.handle, own.taxonomy, try declarer(ctx, stored) },
                ),
            });
        }
    }
}

/// One more problem, while an answer holds more.
fn add(ctx: *Ctx, problems: *std.ArrayList(Problem), problem: Problem) Error!void {
    std.debug.assert(problem.message.len > 0);

    if (problems.items.len < sdk.operation.problems_max) {
        try problems.append(ctx.arena, problem);
    }
}

fn member_kept(ctx: *Ctx, stored: Def, member: []const u8) Error![]const u8 {
    std.debug.assert(member.len > 0);

    return std.fmt.allocPrint(
        ctx.arena,
        "`{s}` of `{s}` is declared by {s} and can't be changed here: send it as you " ++
            "read it, or make one of your own",
        .{ member, stored.handle, try declarer(ctx, stored) },
    );
}

fn field_kept(
    ctx: *Ctx,
    stored: Def,
    field: []const u8,
    member: []const u8,
) Error![]const u8 {
    std.debug.assert(field.len > 0);
    std.debug.assert(member.len > 0);

    return std.fmt.allocPrint(
        ctx.arena,
        "`{s}` of the field `{s}` is declared by {s} and can't be changed here: send the " ++
            "field as you read it. To have it another way, add a field of your own to `{s}`, " ++
            "or make one of your own",
        .{ member, field, try declarer(ctx, stored), stored.handle },
    );
}

fn field_missing(ctx: *Ctx, stored: Def, field: []const u8) Error![]const u8 {
    std.debug.assert(field.len > 0);

    return std.fmt.allocPrint(
        ctx.arena,
        "The field `{s}` is declared by {s} and stays where it is: send the declared fields " ++
            "first, in the order you read them, then your own",
        .{ field, try declarer(ctx, stored) },
    );
}

/// Who declared it, in words: `the pages plugin`.
fn declarer(ctx: *Ctx, stored: Def) Error![]const u8 {
    std.debug.assert(stored.system);

    if (stored.owner.len == 0) {
        return "Publr";
    }

    return std.fmt.allocPrint(ctx.arena, "the {s} plugin", .{stored.owner});
}

fn named_in(comptime names: []const []const u8, comptime name: []const u8) bool {
    comptime std.debug.assert(name.len > 0);

    for (names) |one| {
        if (std.mem.eql(u8, one, name)) {
            return true;
        }
    }

    return false;
}
