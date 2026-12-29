//! A branch's diff kept as it is built (`merge_diff`, in the branch's own database): every
//! unit the branch touched since it was made, merged three ways against its base and the
//! copy it merges into, one row each. Activity names the units each write touched
//! (`activity_units`, append-only), so what the branch touched is a range of an index from
//! the newest activity its base holds; queued work (`merge_diff`) merges the ones not merged
//! as they now are, a batch at a time. The review reads a page of rows in its order and
//! counts with `COUNT()`: neither ever walks the site's units.
const std = @import("std");
const publr = @import("../../publr/root.zig");
const units = @import("units.zig");
const compare = @import("compare.zig");
const listed = @import("listed.zig");
const engine = @import("engine.zig");
const interface = @import("../../publr/operations/merge.zig");

const Database = publr.Host.Database;
const Here = engine.Here;
const Unit = units.Unit;
const Change = interface.Change;

/// Units merged by one run of the job, each batch in its own scope.
pub const batch_max: u32 = 200;
/// Units merged in one scope of working memory.
const scope_units: u32 = 50;

/// What a touched unit that merge does not move (a user, a job) is kept as: merged, listed
/// nowhere.
const skipped = "skipped";
/// A unit written and left as it was in the base.
const same = "same";

/// Where a branch began: the newest activity its base holds.
pub fn start_of(base: Database) !i64 {
    var select = try base.prepare("SELECT coalesce(max(id), 0) FROM activity", .{});
    defer select.finalize();

    if (!try select.step()) {
        return 0;
    }

    const start = select.read_int();

    std.debug.assert(start >= 0);

    return start;
}

/// Whether `actor` made `unit` in the branch and it is still only theirs: the base has no
/// such record, its first write is past `start` and is `actor`'s, and no person and no other
/// device wrote it since (queued work, visitors and the system do not count).
pub fn made_here_by(
    branch: Database,
    base: Database,
    arena: std.mem.Allocator,
    start: i64,
    unit: []const u8,
    actor: []const u8,
) !bool {
    std.debug.assert(start >= 0);
    std.debug.assert(unit.len > 0 and actor.len > 0);

    if (!std.mem.startsWith(u8, unit, "record:")) {
        return false;
    }

    var in_base = try base.prepare("SELECT 1 FROM records WHERE id = ?1", .{});
    defer in_base.finalize();

    try in_base.bind_text(1, unit["record:".len..]);

    if (try in_base.step()) {
        return false;
    }

    var select = try branch.prepare(
        "SELECT coalesce(f.id, 0) AS first, coalesce(f.actor, '') AS made_by, " ++
            "(SELECT count(*) FROM activity_units AS u JOIN activity AS a ON a.id = u.activity " ++
            "WHERE u.unit = ?1 AND a.actor <> ?2 AND a.actor <> 'system' " ++
            "AND a.actor NOT LIKE 'job:%' AND a.actor NOT LIKE 'visitor:%') AS others " ++
            "FROM (SELECT 1) LEFT JOIN activity AS f ON f.id = " ++
            "(SELECT min(activity) FROM activity_units WHERE unit = ?1)",
        .{},
    );
    defer select.finalize();

    try select.bind_text(1, unit);
    try select.bind_text(2, actor);

    if (!try select.step()) {
        return false;
    }

    const Found = struct {
        first: i64,
        made_by: []const u8,
        others: i64,
    };
    const found = try select.read(Found, arena);

    return found.first > start and std.mem.eql(u8, found.made_by, actor) and found.others == 0;
}

/// Whether every write to `unit` since `start` is `actor`'s (queued work, visitors and the
/// system aside), and there is one: what `actor` alone changed in the branch.
pub fn changed_only_by(
    branch: Database,
    arena: std.mem.Allocator,
    start: i64,
    unit: []const u8,
    actor: []const u8,
) !bool {
    std.debug.assert(start >= 0);
    std.debug.assert(unit.len > 0 and actor.len > 0);

    var select = try branch.prepare(
        "SELECT coalesce(sum(a.actor = ?2), 0) AS mine, coalesce(sum(a.actor <> ?2 AND " ++
            "a.actor <> 'system' AND a.actor NOT LIKE 'job:%' AND a.actor NOT LIKE " ++
            "'visitor:%'), 0) AS others FROM activity_units AS u " ++
            "JOIN activity AS a ON a.id = u.activity " ++
            "WHERE u.unit = ?1 AND u.activity > ?3",
        .{},
    );
    defer select.finalize();

    try select.bind_text(1, unit);
    try select.bind_text(2, actor);
    try select.bind_int(3, start);

    if (!try select.step()) {
        return false;
    }

    const Counted = struct {
        mine: i64,
        others: i64,
    };
    const counted = try select.read(Counted, arena);

    return counted.mine > 0 and counted.others == 0;
}

/// The units touched since `start` and not merged as they now are: the newest write of each
/// is past what its row was merged as of.
const pending_sql =
    "SELECT t.unit, t.written FROM (SELECT unit, max(activity) AS written " ++
    "FROM activity_units WHERE activity > ?1 GROUP BY unit) AS t " ++
    "WHERE NOT EXISTS (SELECT 1 FROM merge_diff AS d WHERE d.unit = t.unit " ++
    "AND d.activity >= t.written)";

/// How many units wait to be merged.
pub fn pending(branch: Database, start: i64) !u32 {
    std.debug.assert(start >= 0);

    var select = try branch.prepare("SELECT count(*) FROM (" ++ pending_sql ++ ")", .{});
    defer select.finalize();

    try select.bind_int(1, start);
    _ = try select.step();

    return @intCast(select.read_int());
}

/// Merges up to `batch_max` of the units waiting, and the copy's folders (apps, plugins'
/// sources, `publr.zon`: a handful, never written through activity); answers how many still
/// wait. `here` is the branch.
pub fn refresh(here: Here, copies: compare.Copies, start: i64) !u32 {
    std.debug.assert(start >= 0);

    const branch = publr.Host.database(here.ctx);
    const arena = here.ctx.arena();
    const Waiting = struct {
        unit: []const u8,
        written: i64,
    };
    var waiting: std.ArrayList(Waiting) = .empty;

    {
        var select = try branch.prepare(pending_sql ++ " ORDER BY t.unit LIMIT ?2", .{});
        defer select.finalize();

        try select.bind_int(1, start);
        try select.bind_int(2, batch_max);

        while (try select.step()) {
            try waiting.append(arena, try select.read(Waiting, arena));
        }
    }

    // Past `start` even in a branch with no write yet: a read keeps rows past it.
    const now = @max(try newest(branch), start + 1);
    var step = here.ctx.scope();
    defer step.end();
    var in_scope: u32 = 0;

    for (waiting.items) |one| {
        if (in_scope == scope_units) {
            step.end();
            step = here.ctx.scope();
            in_scope = 0;
        }

        in_scope += 1;

        const scoped = here.in_step(&step);
        const unit = Unit.parse(one.unit) orelse {
            try put_row(branch, scoped.transient(), one.unit, null, skipped, one.written);
            continue;
        };

        if (!unit.has_rows()) {
            try put_row(branch, scoped.transient(), one.unit, null, skipped, one.written);
            continue;
        }

        try merged_into(scoped, copies, branch, unit, one.unit, one.written);
    }

    // The folders, merged every run: their files change without activity.
    for ([_]units.Kind{ .app, .plugin, .file }) |kind| {
        for (try folder_units(here, copies, kind)) |unit| {
            var folder_step = here.ctx.scope();
            defer folder_step.end();

            const scoped = here.in_step(&folder_step);

            try merged_into(scoped, copies, branch, unit, try unit.text(scoped.transient()), now);
        }
    }

    return pending(branch, start);
}

/// One unit merged three ways and its row put.
pub fn merged_into(
    here: Here,
    copies: compare.Copies,
    branch: Database,
    unit: Unit,
    text: []const u8,
    written: i64,
) !void {
    std.debug.assert(text.len > 0);

    const working = here.transient();
    const change = try compare.change_of(here, copies, unit, working);

    try put_row(branch, working, text, change, if (change == null) same else "", written);
}

/// The newest activity: what folders' rows are merged as of.
fn newest(branch: Database) !i64 {
    std.debug.assert(batch_max > 0);

    var select = try branch.prepare("SELECT coalesce(max(id), 0) FROM activity", .{});
    defer select.finalize();

    _ = try select.step();

    return select.read_int();
}

/// The apps, plugins' sources and `publr.zon` on either side, once each.
fn folder_units(here: Here, copies: compare.Copies, kind: units.Kind) ![]const Unit {
    std.debug.assert(kind == .app or kind == .plugin or kind == .file);

    const arena = here.ctx.arena();
    var found: std.ArrayList(Unit) = .empty;

    for ([_]units.Copy{ copies.from, copies.to }) |side| {
        for (try listed.folder_list(publr.Host.io(here.ctx), arena, side)) |unit| {
            if (unit.kind != kind or !unit.has_files()) {
                continue;
            }

            if (!listed.contains(found.items, unit.kind, unit.key)) {
                try found.append(arena, unit);
            }
        }
    }

    return found.items;
}

/// A unit's row: its change as merged, or what it is kept as (`same`, `skipped`).
fn put_row(
    branch: Database,
    working: std.mem.Allocator,
    text: []const u8,
    found: ?Change,
    kept_as: []const u8,
    written: i64,
) !void {
    std.debug.assert(text.len > 0);
    std.debug.assert(found != null or kept_as.len > 0);

    var insert = try branch.prepare(
        "INSERT INTO merge_diff (unit, rank, kind, grp, label, change, detail, base, theirs, " ++
            "ours, merged, conflicts, unchanged, activity) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, " ++
            "?8, ?9, ?10, ?11, ?12, ?13, ?14) ON CONFLICT (unit) DO UPDATE SET rank = ?2, " ++
            "kind = ?3, grp = ?4, label = ?5, change = ?6, detail = ?7, base = ?8, theirs = ?9, " ++
            "ours = ?10, merged = ?11, conflicts = ?12, unchanged = ?13, activity = ?14",
        .{},
    );
    defer insert.finalize();

    const change = found orelse Change{
        .unit = text,
        .label = "",
        .kind = "",
        .group = "",
        .change = kept_as,
    };
    // JSON at the edge: a list of part names, kept as one column.
    const conflicts = std.json.Stringify.valueAlloc(working, change.conflicts, .{}) catch {
        return error.OutOfMemory;
    };

    try insert.bind_text(1, text);
    try insert.bind_int(2, compare.rank_of(text));
    try insert.bind_text(3, change.kind);
    try insert.bind_text(4, change.group);
    try insert.bind_text(5, change.label);
    try insert.bind_text(6, change.change);
    try insert.bind_text(7, change.detail);
    try insert.bind_text(8, change.base);
    try insert.bind_text(9, change.theirs);
    try insert.bind_text(10, change.ours);
    try insert.bind_text(11, change.merged);
    try insert.bind_text(12, conflicts);
    try insert.bind_int(13, @intFromBool(change.unchanged));
    try insert.bind_int(14, written);
    try insert.exec();
}

/// What a page of the kept diff asks for.
pub const Page = struct {
    /// The page starts past this unit; empty for the first.
    after: []const u8 = "",
    limit: u32 = interface.page_max,
    /// Leave out the changes here already.
    skip_unchanged: bool = false,
    /// Only this unit's row (`record:<id>`); empty for every unit.
    only: []const u8 = "",
    /// Only changes of these groups (a content type's or taxonomy's handle), a JSON list;
    /// empty for any group.
    in_groups: []const u8 = "",
    /// Leave out changes of these groups, a JSON list; empty for none left out.
    out_groups: []const u8 = "",
    /// Only units of these kinds, by the start of their name (`record:`, `term:`), a JSON
    /// list; empty for every kind.
    prefixes: []const u8 = "",
    /// Changes skipped first, for a page by number (with no `after`).
    offset: u32 = 0,
    /// These groups' changes first (a site's pages before its products), a JSON list;
    /// empty for the review's order alone.
    first_groups: []const u8 = "",
    /// Only changes whose name holds this text, any case; empty for every name.
    search: []const u8 = "",
    /// Only changes that are a page on either side: a record added here and not published
    /// (trashed, a draft) has a page on neither, so it is left out.
    pages_only: bool = false,
    /// Leave out the records added here and trashed here: never merged as trash, offered to
    /// remove for good instead (`Read.trashed`).
    leave_trashed: bool = false,
};

/// The changes of one group (a content type's or taxonomy's handle; empty for structure,
/// apps and plugins), counted.
pub const GroupCount = struct {
    /// The start of its units' names: `record:`, `term:`, `content_type:`, `internal:`.
    prefix: []const u8,
    group: []const u8,
    kind: []const u8,
    count: u32,
    /// Those that are a page on either side (`Page.pages_only`).
    pages: u32,
};

/// A page of the kept diff, and the whole diff counted.
pub const Read = struct {
    changes: []const Change,
    next: []const u8 = "",
    totals: interface.Totals = .{},
    kinds: []const interface.KindCount = &.{},
    conflicted: []const Change = &.{},
    /// The first changes' units, up to `units_max`.
    units: []const []const u8 = &.{},
    /// Units still waiting to be merged: the review is not whole until it is 0.
    pending: u32 = 0,
    /// Every change counted by group: what a page shows first is chosen from these.
    groups: []const GroupCount = &.{},
    /// How many changes the page's filters match, every page together.
    matched: u32 = 0,
    /// Records added here and trashed here, which merging leaves out.
    trashed: u32 = 0,
    /// Every plugin changed, on any page: which ones a merge would leave without a module.
    plugins: []const Change = &.{},
};

const listed_changes = "change IN ('added', 'changed', 'removed')";

/// A change that is no page on either side: a record added here and not published.
const pageless = "(change = 'added' AND unit LIKE 'record:%' AND EXISTS (SELECT 1 " ++
    "FROM records AS r WHERE r.id = substr(unit, 8) AND r.status <> 'published'))";
/// A record added here and moved to the trash here: nobody restored it.
const trashed_here = "(change = 'added' AND unit LIKE 'record:%' AND EXISTS (SELECT 1 " ++
    "FROM records AS r WHERE r.id = substr(unit, 8) AND r.status = 'trashed'))";

/// How many records the branch added and trashed, by SQL.
pub fn trashed_count(branch: Database, start: i64) !u32 {
    std.debug.assert(start >= 0);

    var select = try branch.prepare(
        "SELECT count(*) FROM merge_diff WHERE activity > ?1 AND " ++ trashed_here,
        .{},
    );
    defer select.finalize();

    try select.bind_int(1, start);
    _ = try select.step();

    const count = select.read_int();

    std.debug.assert(count >= 0);

    return @intCast(count);
}

const columns = "unit, kind, grp, label, change, detail, base, theirs, ours, merged, " ++
    "conflicts, unchanged";

const Row = struct {
    unit: []const u8,
    kind: []const u8,
    grp: []const u8,
    label: []const u8,
    change: []const u8,
    detail: []const u8,
    base: []const u8,
    theirs: []const u8,
    ours: []const u8,
    merged: []const u8,
    conflicts: []const u8,
    unchanged: i64,
};

/// A page of the branch's kept diff in the review's order, with every change counted.
pub fn read(
    branch: Database,
    arena: std.mem.Allocator,
    start: i64,
    page: Page,
) !Read {
    std.debug.assert(start >= 0);
    std.debug.assert(page.limit > 0 and page.limit <= interface.changes_max);

    const shown = try page_of(branch, arena, start, page);
    const counted = try counts_of(branch, arena, start);

    return .{
        .changes = shown.changes,
        .next = shown.next,
        .totals = counted.totals,
        .kinds = counted.kinds,
        .conflicted = try rows_where(
            branch,
            arena,
            start,
            "conflicts != '[]'",
            interface.changes_max,
        ),
        .units = try units_of(branch, arena, start),
        .pending = try pending(branch, start),
        .groups = try groups_of(branch, arena, start),
        .matched = try matched_of(branch, start, page),
        .trashed = try trashed_count(branch, start),
        // A range of the unit key: every plugin unit starts `plugin:`, and `;` follows `:`.
        .plugins = try rows_where(
            branch,
            arena,
            start,
            "unit >= 'plugin:' AND unit < 'plugin;'",
            interface.changes_max,
        ),
    };
}

/// How many changes `page`'s filters match (kinds, groups, name, unit), by SQL.
fn matched_of(branch: Database, start: i64, page: Page) !u32 {
    std.debug.assert(start >= 0);

    var select = try branch.prepare(
        "SELECT count(*) FROM merge_diff WHERE activity > ?1 AND " ++ listed_changes ++
            " AND (?2 = 0 OR unchanged = 0) AND (?3 = '' OR unit = ?3) " ++
            "AND (?4 = '' OR grp IN (SELECT value FROM json_each(?4))) " ++
            "AND (?5 = '' OR grp NOT IN (SELECT value FROM json_each(?5))) " ++
            "AND (?6 = '' OR substr(unit, 1, instr(unit, ':')) IN " ++
            "(SELECT value FROM json_each(?6))) " ++
            "AND (?7 = '' OR instr(lower(label), lower(?7)) > 0) " ++
            "AND (?8 = 0 OR NOT " ++ pageless ++ ")",
        .{},
    );
    defer select.finalize();

    try select.bind_int(1, start);
    try select.bind_int(2, @intFromBool(page.skip_unchanged));
    try select.bind_text(3, page.only);
    try select.bind_text(4, page.in_groups);
    try select.bind_text(5, page.out_groups);
    try select.bind_text(6, page.prefixes);
    try select.bind_text(7, page.search);
    try select.bind_int(8, @intFromBool(page.pages_only));
    _ = try select.step();

    return @intCast(select.read_int());
}

/// The changes counted by group, by SQL; the groups are a site's types and taxonomies, and
/// the few that are no content.
fn groups_of(branch: Database, arena: std.mem.Allocator, start: i64) ![]const GroupCount {
    std.debug.assert(start >= 0);

    var select = try branch.prepare(
        "SELECT substr(unit, 1, instr(unit, ':')) AS prefix, grp, kind, count(*) AS changes, " ++
            "sum(NOT " ++ pageless ++ ") AS pages " ++
            "FROM merge_diff WHERE activity > ?1 AND " ++ listed_changes ++
            " AND unchanged = 0 GROUP BY prefix, grp, kind ORDER BY prefix, grp LIMIT ?2",
        .{},
    );
    defer select.finalize();

    try select.bind_int(1, start);
    try select.bind_int(2, groups_max);

    const Counted = struct {
        prefix: []const u8,
        grp: []const u8,
        kind: []const u8,
        changes: i64,
        pages: i64,
    };
    var found: std.ArrayList(GroupCount) = .empty;

    while (try select.step()) {
        const row = try select.read(Counted, arena);

        try found.append(arena, .{
            .prefix = row.prefix,
            .group = row.grp,
            .kind = row.kind,
            .count = @intCast(row.changes),
            .pages = @intCast(row.pages),
        });
    }

    return found.items;
}

/// The most groups counted: a site's content types and taxonomies.
pub const groups_max: u32 = 1000;

/// The page itself: one more row asked for than shown, to know there is a next page.
fn page_of(
    branch: Database,
    arena: std.mem.Allocator,
    start: i64,
    page: Page,
) !struct {
    changes: []const Change,
    next: []const u8,
} {
    const after_rank: i64 = if (page.after.len == 0) -1 else compare.rank_of(page.after);
    var select = try branch.prepare(
        "SELECT " ++ columns ++ " FROM merge_diff WHERE activity > ?1 AND " ++ listed_changes ++
            " AND (?2 = 0 OR unchanged = 0) AND (rank, unit) > (?3, ?4) " ++
            "AND (?6 = '' OR unit = ?6) " ++
            "AND (?7 = '' OR grp IN (SELECT value FROM json_each(?7))) " ++
            "AND (?8 = '' OR grp NOT IN (SELECT value FROM json_each(?8))) " ++
            "AND (?9 = '' OR substr(unit, 1, instr(unit, ':')) IN " ++
            "(SELECT value FROM json_each(?9))) " ++
            "AND (?12 = '' OR instr(lower(label), lower(?12)) > 0) " ++
            "AND (?13 = 0 OR NOT " ++ pageless ++ ") " ++
            "AND (?14 = 0 OR NOT " ++ trashed_here ++ ") " ++
            "ORDER BY (?10 != '' AND grp IN (SELECT value FROM json_each(?10))) DESC, " ++
            "rank, unit LIMIT ?5 OFFSET ?11",
        .{},
    );
    defer select.finalize();

    try select.bind_int(1, start);
    try select.bind_int(2, @intFromBool(page.skip_unchanged));
    try select.bind_int(3, after_rank);
    try select.bind_text(4, page.after);
    try select.bind_int(5, page.limit + 1);
    try select.bind_text(6, page.only);
    try select.bind_text(7, page.in_groups);
    try select.bind_text(8, page.out_groups);
    try select.bind_text(9, page.prefixes);
    try select.bind_text(10, page.first_groups);
    try select.bind_int(11, page.offset);
    try select.bind_text(12, page.search);
    try select.bind_int(13, @intFromBool(page.pages_only));
    try select.bind_int(14, @intFromBool(page.leave_trashed));

    var found: std.ArrayList(Change) = .empty;
    var more = false;

    while (try select.step()) {
        if (found.items.len == page.limit) {
            more = true;
            break;
        }

        try found.append(arena, try change_of_row(arena, try select.read(Row, arena)));
    }

    return .{
        .changes = found.items,
        .next = if (more) found.items[found.items.len - 1].unit else "",
    };
}

/// Every change counted by SQL, and by kind of unit.
fn counts_of(
    branch: Database,
    arena: std.mem.Allocator,
    start: i64,
) !struct {
    totals: interface.Totals,
    kinds: []const interface.KindCount,
} {
    std.debug.assert(start >= 0);

    var totals: interface.Totals = .{};
    var select = try branch.prepare(
        "SELECT kind, change, unchanged, conflicts != '[]' AS conflicted, count(*) AS changes " ++
            "FROM merge_diff WHERE activity > ?1 AND " ++ listed_changes ++
            " GROUP BY kind, change, unchanged, conflicted",
        .{},
    );
    defer select.finalize();

    try select.bind_int(1, start);

    const Counted = struct {
        kind: []const u8,
        change: []const u8,
        unchanged: i64,
        conflicted: i64,
        changes: i64,
    };

    while (try select.step()) {
        const row = try select.read(Counted, arena);
        const changes: u32 = @intCast(row.changes);

        totals.changes += changes;

        if (std.mem.eql(u8, row.kind, "content")) {
            totals.content += changes;
        } else {
            totals.structure += changes;
        }

        if (std.mem.eql(u8, row.change, "added")) {
            totals.added += changes;
        }

        if (std.mem.eql(u8, row.change, "changed")) {
            totals.changed += changes;
        }

        if (std.mem.eql(u8, row.change, "removed")) {
            totals.removed += changes;
        }

        if (row.conflicted != 0) {
            totals.conflicts += changes;
        }

        if (row.unchanged != 0) {
            totals.unchanged += changes;
        }
    }

    var kinds: std.ArrayList(interface.KindCount) = .empty;
    var by_rank = try branch.prepare(
        "SELECT rank, count(*) FROM merge_diff WHERE activity > ?1 AND " ++ listed_changes ++
            " AND unchanged = 0 GROUP BY rank ORDER BY rank",
        .{},
    );
    defer by_rank.finalize();

    try by_rank.bind_int(1, start);

    const Ranked = struct {
        rank: i64,
        changes: i64,
    };

    while (try by_rank.step()) {
        const row = try by_rank.read(Ranked, arena);

        if (row.rank < interface.kinds_order.len) {
            try kinds.append(arena, .{
                .kind = interface.kinds_order[@intCast(row.rank)],
                .count = @intCast(row.changes),
            });
        }
    }

    std.debug.assert(totals.content + totals.structure == totals.changes);

    return .{
        .totals = totals,
        .kinds = kinds.items,
    };
}

/// The changes a condition keeps, in the review's order, at most `max`.
fn rows_where(
    branch: Database,
    arena: std.mem.Allocator,
    start: i64,
    comptime condition: []const u8,
    max: u32,
) ![]const Change {
    var select = try branch.prepare(
        "SELECT " ++ columns ++ " FROM merge_diff WHERE activity > ?1 AND " ++ listed_changes ++
            " AND " ++ condition ++ " ORDER BY rank, unit LIMIT ?2",
        .{},
    );
    defer select.finalize();

    try select.bind_int(1, start);
    try select.bind_int(2, max);

    var found: std.ArrayList(Change) = .empty;

    while (try select.step()) {
        try found.append(arena, try change_of_row(arena, try select.read(Row, arena)));
    }

    return found.items;
}

/// The first changes' units, up to `units_max`.
fn units_of(branch: Database, arena: std.mem.Allocator, start: i64) ![]const []const u8 {
    std.debug.assert(start >= 0);

    var select = try branch.prepare(
        "SELECT unit FROM merge_diff WHERE activity > ?1 AND " ++ listed_changes ++
            " AND unchanged = 0 ORDER BY rank, unit LIMIT ?2",
        .{},
    );
    defer select.finalize();

    try select.bind_int(1, start);
    try select.bind_int(2, interface.units_max);

    var found: std.ArrayList([]const u8) = .empty;
    const One = struct {
        unit: []const u8,
    };

    while (try select.step()) {
        try found.append(arena, (try select.read(One, arena)).unit);
    }

    return found.items;
}

/// A row as a change: its conflicts read back from JSON.
fn change_of_row(arena: std.mem.Allocator, row: Row) !Change {
    std.debug.assert(row.unit.len > 0);

    // JSON at the edge: the part names kept as one column.
    const conflicts = std.json.parseFromSliceLeaky([]const []const u8, arena, row.conflicts, .{
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Written by `put_row` alone: a list it cannot read is none.
        else => &.{},
    };

    return .{
        .unit = row.unit,
        .label = row.label,
        .kind = row.kind,
        .group = row.grp,
        .change = row.change,
        .detail = row.detail,
        .base = row.base,
        .theirs = row.theirs,
        .ours = row.ours,
        .merged = row.merged,
        .conflicts = conflicts,
        .unchanged = row.unchanged != 0,
    };
}

/// A record as the review's Pages list draws it: its status and its live slug.
pub const PageRecord = struct {
    status: []const u8,
    /// Empty when it has no live slug.
    slug: []const u8,
};

/// A record's status and live slug here; null when there is no such record.
pub fn page_record(branch: Database, arena: std.mem.Allocator, id: []const u8) !?PageRecord {
    std.debug.assert(id.len > 0);

    var select = try branch.prepare(
        "SELECT r.status, coalesce((SELECT v.value FROM record_values AS v WHERE " ++
            "v.record = r.id AND v.slot = 'live' AND v.field = 'slug' AND v.ordinal = 0 " ++
            "AND v.kind = 'text'), '') AS slug FROM records AS r WHERE r.id = ?1",
        .{},
    );
    defer select.finalize();

    try select.bind_text(1, id);

    if (!try select.step()) {
        return null;
    }

    const row = try select.read(PageRecord, arena);

    std.debug.assert(row.status.len > 0);

    return row;
}

/// The records the branch added and moved to its trash, by id, up to `max`.
pub fn trashed_ids(branch: Database, arena: std.mem.Allocator, max: u32) ![]const []const u8 {
    std.debug.assert(max > 0);

    var select = try branch.prepare(
        "SELECT substr(d.unit, 8) AS id FROM merge_diff AS d JOIN records AS r " ++
            "ON r.id = substr(d.unit, 8) WHERE d.change = 'added' AND d.unit LIKE 'record:%' " ++
            "AND r.status = 'trashed' ORDER BY d.unit LIMIT ?1",
        .{},
    );
    defer select.finalize();

    try select.bind_int(1, max);

    var found: std.ArrayList([]const u8) = .empty;
    const One = struct {
        id: []const u8,
    };

    while (try select.step()) {
        try found.append(arena, (try select.read(One, arena)).id);
    }

    std.debug.assert(found.items.len <= max);

    return found.items;
}

test {
    _ = @import("kept_tests.zig");
}
