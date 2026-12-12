//! What a Publr release finds opening a copy of a site (`publr site check`): what stops it,
//! what it changes on the way, and what was broken before it.
const std = @import("std");

/// How many problems one check names; the rest are counted.
pub const problems_max: u32 = 200;

const public = @import("../publr/model/site_check.zig");

pub const Kind = public.Kind;
pub const Problem = public.Problem;
pub const Moved = public.Moved;
pub const Report = public.Report;

/// One release's look at a copy.
pub const Found = struct {
    /// The release that looked.
    publr: []const u8,
    problems: []const Problem = &.{},
    /// Problems past `problems_max`.
    more: u32 = 0,
    plugins: []const Moved = &.{},
    /// How many plugins ran and how many pages and islands were drawn.
    plugins_checked: u32 = 0,
    pages_checked: u32 = 0,
};

/// `found` with `problems` after its own, at most `problems_max` named in all.
pub fn with(arena: std.mem.Allocator, found: Found, problems: []const Problem) !Found {
    std.debug.assert(found.problems.len <= problems_max);

    const room = problems_max - found.problems.len;
    const named = problems[0..@min(problems.len, room)];
    var whole = found;

    whole.problems = try std.mem.concat(arena, Problem, &.{ found.problems, named });
    whole.more += @intCast(problems.len - named.len);

    std.debug.assert(whole.problems.len <= problems_max);

    return whole;
}

/// `found` against what the release the site runs now finds on the same copy: only what is
/// new stops the move.
pub fn compared(arena: std.mem.Allocator, found: Found, before: ?Found) !Report {
    std.debug.assert(found.publr.len > 0);
    std.debug.assert(found.problems.len <= problems_max);

    var new: std.ArrayList(Problem) = .empty;
    var already: std.ArrayList(Problem) = .empty;

    for (found.problems) |problem| {
        const there = if (before) |earlier| has(earlier.problems, problem) else false;

        try (if (there) &already else &new).append(arena, problem);
    }

    // More than a check names: whether the rest are new cannot be said, so they count.
    const unsure = found.more > 0 and (before == null or before.?.more < found.more);

    const ok = new.items.len == 0 and !unsure;
    const against = if (before) |earlier| earlier.publr else "";

    return .{
        .publr = found.publr,
        .ok = ok,
        .problems = new.items,
        .more = found.more,
        .already = already.items,
        .against = against,
        .plugins = found.plugins,
        .plugins_checked = found.plugins_checked,
        .pages_checked = found.pages_checked,
        .prompt = if (ok) "" else try prompt_of(arena, found.publr, against, new.items),
    };
}

/// What to hand an agent that has the site's source.
fn prompt_of(
    arena: std.mem.Allocator,
    to: []const u8,
    from: []const u8,
    problems: []const Problem,
) ![]const u8 {
    std.debug.assert(to.len > 0);
    std.debug.assert(problems.len <= problems_max);

    var out: std.ArrayList(u8) = .empty;

    const now = if (from.len > 0)
        try std.fmt.allocPrint(arena, "; it runs Publr {s}", .{from})
    else
        "";
    const since = if (from.len > 0)
        try std.fmt.allocPrint(arena, " (the sections after {s})", .{from})
    else
        "";

    try out.print(arena, "Prepare this Publr site for Publr {s}{s}. That release cannot run " ++
        "the following, which works today:\n\n", .{ to, now });

    for (problems, 0..) |problem, index| {
        // One template fails on every page it draws: once is enough.
        if (problem.file.len > 0 and repeated(problems[0..index], problem)) {
            continue;
        }

        const file = if (problem.file.len > 0)
            try std.fmt.allocPrint(arena, " ({s})", .{problem.file})
        else
            "";

        try out.print(arena, "- {t} {s}{s}: {s}\n", .{
            problem.kind,
            problem.where,
            file,
            std.mem.trimEnd(u8, problem.why, "\n"),
        });
    }

    try out.print(arena, "\nWhat changed, with what to write instead: " ++
        "https://raw.githubusercontent.com/publr-org/publr/v{s}/BREAKING.md{s}\n\n" ++
        "Work on a copy of the site (`publr clone`), fix the templates and the plugins " ++
        "there, and build the site's own plugins again for {s}. Check it with " ++
        "`publr upgrade --check`, and do not touch the live site.\n", .{
        to,
        since,
        to,
    });

    return out.items;
}

fn repeated(earlier: []const Problem, problem: Problem) bool {
    std.debug.assert(problem.file.len > 0);

    for (earlier) |one| {
        if (one.kind == problem.kind and std.mem.eql(u8, one.file, problem.file) and
            std.mem.eql(u8, one.why, problem.why))
        {
            return true;
        }
    }

    return false;
}

/// Whether the same thing was broken before, whatever each release says of why.
fn has(problems: []const Problem, wanted: Problem) bool {
    std.debug.assert(wanted.where.len > 0);

    for (problems) |problem| {
        if (problem.kind == wanted.kind and std.mem.eql(u8, problem.where, wanted.where)) {
            return true;
        }
    }

    return false;
}

test "only what the release the site runs does not break already stops a move" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const broken: Problem = .{
        .kind = .page,
        .where = "www:/old",
        .why = "EntryNotFound",
    };
    const new: Problem = .{
        .kind = .plugin,
        .where = "smtp",
        .why = "uses host:publr_enqueue",
    };
    const found: Found = .{
        .publr = "0.11.0",
        .problems = &.{ broken, new },
    };
    const before: Found = .{
        .publr = "0.10.1",
        .problems = &.{broken},
    };
    const arena = arena_state.allocator();
    const report = try compared(arena, found, before);

    try std.testing.expect(!report.ok);
    try std.testing.expectEqual(1, report.problems.len);
    try std.testing.expectEqualStrings("smtp", report.problems[0].where);
    try std.testing.expectEqual(1, report.already.len);
    try std.testing.expectEqualStrings("0.10.1", report.against);
    try std.testing.expect(std.mem.indexOf(u8, report.prompt, "publr_enqueue") != null);
    try std.testing.expect(std.mem.indexOf(u8, report.prompt, "EntryNotFound") == null);

    const same = try compared(arena, before, before);
    try std.testing.expect(same.ok);

    const alone = try compared(arena, found, null);
    try std.testing.expectEqual(2, alone.problems.len);
}

test "problems past what a check names are never taken for fine" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const cut: Found = .{
        .publr = "0.11.0",
        .more = 3,
    };

    try std.testing.expect(!(try compared(arena, cut, null)).ok);
    try std.testing.expect((try compared(arena, cut, cut)).ok);
}
