//! Approving what an agent did, at `/admin/merge/<branch>/approve`, in the branch itself:
//! the pages visitors will see differently first (`approve_pages.zig`), then every change
//! grouped by what it is, each opened read-only beside its page when it has one. The branch
//! draws its own side; its base's opens there, signed in. Nothing here edits: what changes
//! the base (resolving, publishing, discarding) is done in the base, which comes back here.
const std = @import("std");
const publr = @import("../../../publr/root.zig");
const calls = @import("../../../operations/merge.zig");
const shapes = @import("../../../publr/operations/merge.zig");
const merge_admin = @import("../merge.zig");
const merge = @import("../../../server/merge/operations.zig");
const remotes = @import("../../../operations/branch.zig");
const work = @import("../../../server/merge/work.zig");
const resolve = @import("resolve.zig");
const change_page = @import("change.zig");
const chips = @import("chips.zig");
const approve_pages = @import("approve_pages.zig");
const conversation = @import("approve_conversation.zig");
const tests_run = @import("../../../server/branches/tests_run.zig");

const admin = publr.Host.admin_pages;
const Request = publr.Host.Request;
const Response = publr.Host.Response;
const Context = publr.Host.Context;
const Error = publr.Host.HttpError;
const Session = admin.Page;
const Approve = publr.views.all.MergeApprove;
pub const Entry = Approve.EntriesItem;
const Change = shapes.Change;

/// The changes one page of the review draws, beside their pages on the site. Every binding
/// that reads the list carries all of it (measured 2026-11-29: about 15 KB a change, the page
/// itself 80 KB), and a response holds 2 MiB: 50 leaves room for a page of the site each.
const drawn_max: u32 = 50;

/// Signs the person in to a copy, as they are here, and opens a page of it.
const vouch_path = @import("../../../server/branches.zig").vouch_path;
/// Where a session is left for, or a refusal said: Build, which lists the sessions.
const sessions_page = "/admin/build";

/// One review: the branch reviewed here, in itself, and the copy it merges into.
pub const Review = struct {
    session: *Session,
    branch: []const u8,
    /// The copy it merges into: its base.
    into: []const u8,
    /// `<branch>@base`: what the branch changed is read against it.
    base: []const u8,

    /// One change part by part: its base, the branch, and the copy it merges into. A change
    /// that cannot be read fails the review, which says why: never a change left out.
    pub fn inspect(review: Review, unit: []const u8) publr.Error!shapes.Inspected {
        return inspected(review.session.ctx(), review.base, review.into, unit);
    }

    /// `path` in the copy merged into, signed in as here.
    pub fn there(review: Review, path: []const u8) Error![]const u8 {
        return into_copy(review.session, review.into, path);
    }
};

/// `unit` part by part: `base`, the branch, and `into`, the copy it merges into.
fn inspected(
    ctx: *publr.Ctx,
    base: []const u8,
    into: []const u8,
    unit: []const u8,
) publr.Error!shapes.Inspected {
    std.debug.assert(unit.len > 0);
    std.debug.assert(base.len > 0);

    return ctx.call(calls.InspectUnit, .{
        .from = base,
        .to = "",
        .unit = unit,
        .into = into,
    });
}

pub fn show(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .GET or request.method() == .HEAD);

    const session = try admin.require(request, response, ctx) orelse return;
    const branch = request.param("branch") orelse "";
    const arena = session.arena();
    const path = try std.fmt.allocPrint(arena, merge_admin.prefix ++ "/{s}/approve", .{branch});
    const here = session.ctx().call(remotes.Locate, .{}) catch |err| {
        return session.fail(err, sessions_page);
    };

    // Opened anywhere but the branch: the review is the branch's own.
    if (!std.mem.eql(u8, here.entry.name, branch)) {
        const moved = session.ctx().call(remotes.Switch, .{
            .name = branch,
            .path = path,
        }) catch |err| return session.fail(err, sessions_page);

        return response.redirect(.see_other, moved.url);
    }

    const found = merge.reviewed_on_branch(session.ctx(), branch) catch |err| {
        return session.fail(err, sessions_page);
    };
    const review: Review = .{
        .session = session,
        .branch = branch,
        .into = found.into,
        .base = try std.fmt.allocPrint(arena, "{s}@base", .{branch}),
    };
    const pair = try merge_admin.copies_of(session, branch, found.into) orelse return;
    var props = std.mem.zeroInit(Approve.Props, .{});

    try fill_changes(review, &props, found, path) orelse return;
    chips.fill(Approve.Props, &props, pair.from, pair.into);
    try fill_header(review, &props, found, pair.from);
    try fill_standing(review, &props, pair.from.created_at_ms);
    try fill_tests(review, &props);

    const Notice = std.meta.Elem(@FieldType(Approve.Props, "warnings"));

    props.warnings = merge.notices_of(
        Notice,
        session.ctx(),
        "",
        found.into,
        found.changes,
    ) catch |err| return session.fail(err, sessions_page);
    try session.screen(.ok, Approve, props, .{});
}

/// The page of changes drawn, every change counted by tab, and the first one both sides
/// changed that is still to resolve; null when the page already said why it could not.
fn fill_changes(
    review: Review,
    props: *Approve.Props,
    found: merge.Reviewed,
    path: []const u8,
) Error!?void {
    std.debug.assert(path.len > 0);

    const session = review.session;
    const arena = session.arena();
    var entries: std.ArrayList(Entry) = .empty;
    // Every change counted, a page of them drawn: the page reads each one it lists.
    const ordered = try ordered_of(arena, found.changes);
    const start = start_after(ordered, session.query_param("after") orelse "");
    const end = @min(ordered.len, start + drawn_max);
    const shown = ordered[start..end];
    const records = records_of(review, shown) catch |err| {
        try session.fail(err, sessions_page);

        return null;
    };

    approve_pages.add(review, &entries, found.changes, records) catch |err| {
        try session.fail(err, sessions_page);

        return null;
    };
    try add_items(review, &entries, shown, found.settled, records);
    mark_groups(entries.items);
    try fill_counts(review, props, entries.items, ordered, found.settled);

    props.change_count = @floatFromInt(ordered.len);
    props.shown_from = @floatFromInt(if (shown.len == 0) start else start + 1);
    props.shown_to = @floatFromInt(end);
    props.first_href = if (start == 0) "" else path;
    props.next_href = if (end < ordered.len)
        try std.fmt.allocPrint(
            arena,
            "{s}?after={s}",
            .{ path, try admin.query_value(arena, shown[shown.len - 1].unit) },
        )
    else
        "";
    props.entries = entries.items;
}

/// Each entry marked where its group starts.
fn mark_groups(entries: []Entry) void {
    std.debug.assert(entries.len <= 1 << 24);

    for (entries, 0..) |*entry, index| {
        entry.group_start = index == 0 or !std.mem.eql(
            u8,
            entries[index - 1].group,
            entry.group,
        );
    }
}

/// How many changes each tab holds, the site's pages among them, and how many both sides
/// changed are still to resolve, with where the first is resolved.
fn fill_counts(
    review: Review,
    props: *Approve.Props,
    entries: []const Entry,
    ordered: []const Change,
    settled: []const []const u8,
) Error!void {
    std.debug.assert(ordered.len <= 1 << 24);

    var unresolved: u32 = 0;
    var tab_counts = std.mem.zeroInit(Approve.Tab_counts, .{});
    var first_unresolved: ?Change = null;

    for (entries) |entry| {
        tab_counts.site += @intFromBool(entry.page);
    }

    for (ordered) |change| {
        const tab = tab_of(kind_of(change.unit));

        inline for (comptime std.meta.fieldNames(Approve.Tab_counts)) |field_name| {
            if (std.mem.eql(u8, field_name, tab)) {
                @field(tab_counts, field_name) += 1;
            }
        }

        if (change.conflicts.len > 0 and !listed(settled, change.unit)) {
            unresolved += 1;

            if (first_unresolved == null) {
                first_unresolved = change;
            }
        }
    }

    const arena = review.session.arena();

    props.unresolved = unresolved;
    props.tab_counts = tab_counts;
    props.first_resolve_href = if (first_unresolved) |change|
        try review.there(try std.fmt.allocPrint(arena, "{s}&from=approve", .{
            try resolve.href_of(arena, review.branch, change.unit),
        }))
    else
        "";
}

/// Who made the branch and when, where its details, publishing and discarding are, and its
/// conversation.
fn fill_header(
    review: Review,
    props: *Approve.Props,
    found: merge.Reviewed,
    from: remotes.Entry,
) Error!void {
    std.debug.assert(from.name.len > 0);

    const arena = review.session.arena();
    const branch = review.branch;
    const base_review = try std.fmt.allocPrint(arena, merge_admin.prefix ++ "/{s}", .{branch});

    props.branch = found.branch.name;
    props.title = from.title;
    props.made_by = from.made_by;
    props.made_at = admin.time_text(arena, from.created_at_ms);
    props.details_href = try review.there(base_review);
    props.publish_href = try review.there(
        try std.fmt.allocPrint(arena, "{s}/publish", .{base_review}),
    );
    props.discard_href = try review.there(
        try std.fmt.allocPrint(arena, "{s}/publish?discard=1", .{base_review}),
    );
    props.mark_action = try std.fmt.allocPrint(arena, merge_admin.prefix ++ "/{s}/mark", .{
        branch,
    });
    props.timeline = try conversation.timeline(review, .{
        .by = from.made_by,
        .at_ms = from.created_at_ms,
    });
}

/// What was said about it last, while the branch is still as it was then, as the band under
/// the header says it (who, when, what they wrote); and its newest write, which the page
/// watches for the next change.
fn fill_standing(review: Review, props: *Approve.Props, made_ms: i64) Error!void {
    std.debug.assert(made_ms >= 0);

    const session = review.session;
    const said = session.ctx().call(calls.Status, .{
        .branch = review.branch,
    }) catch null;
    const done = work.newest(session.ctx(), made_ms) catch null;
    const standing = if (said) |found_status| found_status.current else false;

    props.status = if (standing) said.?.status else "";
    props.newest = if (done) |last| @floatFromInt(last.id) else 0;

    if (props.status.len == 0) {
        return;
    }

    var at = props.timeline.len;

    while (at > 0) : (at -= 1) {
        const item = props.timeline[at - 1];
        const verdict = std.mem.eql(u8, item.kind, "review") and
            std.mem.eql(u8, item.status, props.status);

        if (verdict) {
            props.standing_who = item.who;
            props.standing_when = item.when;
            props.standing_body = item.body;
            break;
        }
    }
}

/// The branch's last `publr test`, as `publr push` carried it up (`tests_run.zig`): run on the
/// agent's computer, shown as that; nothing when none came with it.
fn fill_tests(review: Review, props: *Approve.Props) Error!void {
    std.debug.assert(review.branch.len > 0);

    const session = review.session;
    const arena = session.arena();
    // The review is in the branch, which manages copies: only a site that has none refuses.
    const inner = @import("../../../sdk/plugin/context.zig").host_of(session.ctx()).inner;
    const host = remotes.host(inner) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    const found = try host.locate(arena, review.branch) orelse return;
    const kept = tests_run.read(host.io, arena, found.folder) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Dropped error: logged; the band says no run came, the review is still drawn.
        else => {
            std.log.warn("branch {s}: its test run could not be read: {t}", .{
                review.branch,
                err,
            });
            return;
        },
    };
    const run = kept orelse return;
    const Failure = @typeInfo(@FieldType(Approve.Props, "tests_failures")).pointer.child;
    const Untested = @typeInfo(@FieldType(Approve.Props, "tests_untested")).pointer.child;
    const failures = try arena.alloc(Failure, run.failures.len);
    const untested = try arena.alloc(Untested, run.untested.len);

    for (run.failures, failures) |one, *shown| {
        shown.* = .{
            .title = one.title,
            .where = one.where,
            .message = one.message,
        };
    }

    for (run.untested, untested) |one, *shown| {
        shown.* = .{
            .kind = one.kind,
            .name = one.name,
            .where = one.where,
        };
    }

    props.tests_ran = true;
    props.tests_when = admin.time_text(arena, run.at_ms);
    props.tests_passed = @floatFromInt(run.passed);
    props.tests_failed = @floatFromInt(run.failed);
    props.tests_skipped = @floatFromInt(run.skipped);
    props.tests_failures = failures;
    props.tests_failures_more = @floatFromInt(run.failures_more);
    props.tests_untested_known = run.untested_known;
    props.tests_untested = untested;
    props.tests_untested_more = @floatFromInt(run.untested_more);
}

/// `POST /admin/merge/<branch>/mark`: the review kept (`status`, `body`), then the review
/// again, which says what follows; with `then=deploy`, the page in the copy merged into that
/// deploys the branch, asking once more.
pub fn mark(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .POST);

    const post = try admin.accept(request, response, ctx, sessions_page) orelse return;
    const session = post.page;
    const branch = request.param("branch") orelse "";
    const arena = session.arena();
    const back = try std.fmt.allocPrint(arena, merge_admin.prefix ++ "/{s}/approve", .{branch});
    const deploy = std.mem.eql(u8, post.form.text("then") orelse "", "deploy");

    const said = session.ctx().call(calls.Mark, .{
        .branch = branch,
        .status = post.form.text("status") orelse "",
        .body = post.form.text("body") orelse "",
    }) catch |err| return session.fail(err, back);

    if (!deploy) {
        // The review says what was just said: `reviewed` is only ever a known status.
        const told = try std.fmt.allocPrint(arena, "{s}?reviewed={s}", .{ back, said.status });

        return response.redirect(.see_other, told);
    }

    const here = session.ctx().call(remotes.Locate, .{}) catch |err| {
        return session.fail(err, back);
    };
    const publish = try std.fmt.allocPrint(arena, merge_admin.prefix ++ "/{s}/publish", .{branch});

    std.debug.assert(here.entry.from.len > 0);

    try response.redirect(.see_other, try into_copy(session, here.entry.from, publish));
}

/// What the page reads of one record it lists, each read in a scope of its own.
pub const Record = struct {
    unit: []const u8,
    /// The branch moved it to the trash: shown as removed, not changed.
    trashed: bool,
    /// Its slug, the branch's when it has one, else the base's: its page on the site.
    slug: ?[]const u8,
};

/// The records among `changes`, each read part by part once; the rest let go before the next.
/// One that cannot be read fails them all: the caller says why.
fn records_of(review: Review, changes: []const Change) ![]const Record {
    std.debug.assert(review.branch.len > 0);

    const arena = review.session.arena();
    var found: std.ArrayList(Record) = .empty;

    for (changes) |change| {
        if (change.unchanged or !std.mem.startsWith(u8, change.unit, "record:")) {
            continue;
        }

        var step = review.session.ctx().scope();
        defer step.end();

        const parts = (try review.inspect(change.unit)).parts;
        const changed = std.mem.eql(u8, change.change, "changed");
        const slug = slug_of(parts);

        try found.append(arena, .{
            .unit = change.unit,
            .trashed = changed and trashed_there(parts),
            .slug = if (slug) |text| try step.keep(text) else null,
        });
    }

    return found.items;
}

fn trashed_there(parts: []const shapes.Part) bool {
    std.debug.assert(parts.len <= 1 << 24);

    for (parts) |part| {
        if (!std.mem.eql(u8, part.part, "records.status")) {
            continue;
        }

        for (part.values) |value| {
            const theirs = std.mem.eql(u8, value.side, "theirs");

            if (theirs and std.mem.eql(u8, value.json, "\"trashed\"")) {
                return true;
            }
        }
    }

    return false;
}

/// The record's slug, the branch's when it has one, else the base's: its slug field's value,
/// or its row's column.
fn slug_of(parts: []const shapes.Part) ?[]const u8 {
    std.debug.assert(parts.len <= 1 << 24);

    for (parts) |part| {
        const named = std.mem.eql(u8, part.part, "records.slug") or
            std.mem.endsWith(u8, part.part, "#live.slug");

        if (!named) {
            continue;
        }

        for ([_][]const u8{ "theirs", "ours" }) |side| for (part.values) |value| {
            if (!std.mem.eql(u8, value.side, side) or value.json.len < 3) {
                continue;
            }

            return std.mem.trim(u8, value.json, "\"");
        };
    }

    return null;
}

/// Whether the record `unit` is one the branch moved to the trash.
pub fn is_trashed(records: []const Record, unit: []const u8) bool {
    std.debug.assert(records.len <= 1 << 24);

    for (records) |record| {
        if (record.trashed and std.mem.eql(u8, record.unit, unit)) {
            return true;
        }
    }

    return false;
}

/// What the review lists, in the order it lists them: by what each is (`kinds`), then by
/// unit, here already left out.
const kinds = [_][]const u8{
    "record:",
    "term:",
    "content_type:",
    "taxonomy:",
    "field_group:",
    "app:",
    "file:",
    "plugin:",
};

fn ordered_of(arena: std.mem.Allocator, changes: []const Change) Error![]const Change {
    std.debug.assert(changes.len <= 1 << 24);

    var listed_changes: std.ArrayList(Change) = .empty;

    for (changes) |change| {
        if (change.unchanged or rank_of(change.unit) == null) {
            continue;
        }

        try listed_changes.append(arena, change);
    }

    std.mem.sort(Change, listed_changes.items, {}, listed_first);

    return listed_changes.items;
}

fn rank_of(unit: []const u8) ?u32 {
    std.debug.assert(unit.len <= 1 << 24);

    for (kinds, 0..) |kind, index| {
        if (std.mem.startsWith(u8, unit, kind)) {
            return @intCast(index);
        }
    }

    return null;
}

fn listed_first(_: void, left: Change, right: Change) bool {
    return precedes(left.unit, right.unit);
}

/// `left` comes before `right` in the review: by kind, then by unit.
fn precedes(left: []const u8, right: []const u8) bool {
    std.debug.assert(left.len <= 1 << 24);

    const left_rank = rank_of(left) orelse kinds.len;
    const right_rank = rank_of(right) orelse kinds.len;

    if (left_rank != right_rank) {
        return left_rank < right_rank;
    }

    return std.mem.lessThan(u8, left, right);
}

/// Where the page past the unit `after` starts: the first change listed after it, whether or
/// not it is still there.
fn start_after(ordered: []const Change, after: []const u8) u32 {
    var start: u32 = 0;

    while (after.len > 0 and start < ordered.len and !precedes(after, ordered[start].unit)) {
        start += 1;
    }

    std.debug.assert(start <= ordered.len);

    return start;
}

/// `record:` of `record:<id>`.
fn kind_of(unit: []const u8) []const u8 {
    const colon = std.mem.indexOfScalar(u8, unit, ':') orelse return unit;

    return unit[0 .. colon + 1];
}

/// The page's changes, grouped by what each is (`ordered_of`): content, then structure, the
/// site's code and plugins.
fn add_items(
    review: Review,
    entries: *std.ArrayList(Entry),
    changes: []const Change,
    settled: []const []const u8,
    records: []const Record,
) Error!void {
    std.debug.assert(review.branch.len > 0);

    const session = review.session;
    const arena = session.arena();

    for (changes) |change| {
        const kind = kind_of(change.unit);

        const described = try describe(arena, change);
        const unresolved = change.conflicts.len > 0 and !listed(settled, change.unit);
        const gone = is_trashed(records, change.unit);
        const detail = try std.fmt.allocPrint(arena, "{s}&view=approve", .{
            try change_page.href_of(arena, review.branch, change.unit),
        });
        const change_word = if (gone) "removed" else change.change;
        const resolver = try std.fmt.allocPrint(arena, "{s}&from=approve", .{
            try resolve.href_of(arena, review.branch, change.unit),
        });

        try entries.append(arena, .{
            .page = false,
            .group = described.group,
            .tab = tab_of(kind),
            .label = described.label,
            .address = described.label,
            .kind = described.kind,
            .icon = described.icon,
            .change = if (unresolved) "conflict" else change_word,
            .tone = if (unresolved) .warning else tone_of(change_word),
            .before_href = "",
            .after_href = "",
            .detail_href = detail,
            .resolve_href = if (unresolved) try review.there(resolver) else "",
            .group_start = false,
            .source = change.label,
        });
    }
}

/// The tab a change is listed in: `content`, `structure` or `code` (apps and plugins).
fn tab_of(kind: []const u8) []const u8 {
    std.debug.assert(kind.len > 0);

    if (std.mem.eql(u8, kind, "record:") or std.mem.eql(u8, kind, "term:")) {
        return "content";
    }

    if (std.mem.eql(u8, kind, "app:") or std.mem.eql(u8, kind, "file:")) {
        return "code";
    }

    if (std.mem.eql(u8, kind, "plugin:")) {
        return "code";
    }

    return "structure";
}

const Described = struct {
    group: []const u8,
    label: []const u8,
    kind: []const u8,
    icon: Approve.EntriesIcon,
};

/// What a change is, in words: its group in the list, its name, its kind.
fn describe(arena: std.mem.Allocator, change: Change) Error!Described {
    std.debug.assert(change.unit.len > 0);

    const colon = std.mem.indexOfScalar(u8, change.unit, ':').?;
    const kind = change.unit[0..colon];
    const key = change.unit[colon + 1 ..];
    const content = "Content";
    const structure = "Structure";

    if (std.mem.eql(u8, kind, "record")) return .{
        .group = content,
        .label = name_of(change.label),
        .kind = try humanized(arena, type_of(change.label)),
        .icon = .file,
    };

    if (std.mem.eql(u8, kind, "term")) return .{
        .group = content,
        .label = name_of(change.label),
        .kind = try std.fmt.allocPrint(
            arena,
            "{s} term",
            .{try humanized(arena, type_of(change.label))},
        ),
        .icon = .tag,
    };

    if (std.mem.eql(u8, kind, "content_type")) return .{
        .group = structure,
        .label = try humanized(arena, key),
        .kind = "Content type",
        .icon = .layout,
    };

    if (std.mem.eql(u8, kind, "taxonomy")) return .{
        .group = structure,
        .label = try humanized(arena, key),
        .kind = "Taxonomy",
        .icon = .tag,
    };

    if (std.mem.eql(u8, kind, "field_group")) return .{
        .group = structure,
        .label = try std.fmt.allocPrint(arena, "Fields on {s}", .{try plural_of(arena, key)}),
        .kind = "Custom fields",
        .icon = .user,
    };

    if (std.mem.eql(u8, kind, "plugin")) return .{
        .group = "Plugins",
        .label = try humanized(arena, key),
        .kind = "Plugin",
        .icon = .package,
    };

    if (std.mem.eql(u8, kind, "app")) return .{
        .group = "Site code",
        .label = try std.fmt.allocPrint(arena, "The {s} app", .{key}),
        .kind = if (change.detail.len > 0) change.detail else "App files",
        .icon = .code,
    };

    return .{
        .group = "Site code",
        .label = key,
        .kind = "Project settings",
        .icon = .settings,
    };
}

/// A template's page: `content/index.publr` is `/`, `content/recipes/index.publr` and
/// `content/recipes.publr` are `/recipes`; null for a file that is not a fixed page (a
/// public file, a layout, a page of many addresses like `[slug].publr`).
pub fn url_of(arena: std.mem.Allocator, path: []const u8) !?[]const u8 {
    std.debug.assert(path.len > 0);

    const marker = "/content/";
    const at = std.mem.indexOf(u8, path, marker) orelse return null;
    var rest = path[at + marker.len ..];

    if (!std.mem.endsWith(u8, rest, ".publr") or std.mem.indexOfScalar(u8, rest, '[') != null) {
        return null;
    }

    rest = rest[0 .. rest.len - ".publr".len];

    if (std.mem.endsWith(u8, rest, ".dynamic")) {
        rest = rest[0 .. rest.len - ".dynamic".len];
    }

    if (std.mem.eql(u8, rest, "index")) {
        return "/";
    }

    if (std.mem.endsWith(u8, rest, "/index")) {
        rest = rest[0 .. rest.len - "/index".len];
    }

    return try std.fmt.allocPrint(arena, "/{s}", .{rest});
}

/// A file every page may use: anything under the app but its templates and its public
/// images and documents (a stylesheet counts).
pub fn is_shared(part: []const u8) bool {
    std.debug.assert(part.len > 0);

    if (std.mem.endsWith(u8, part, ".css")) {
        return true;
    }

    return std.mem.indexOf(u8, part, "/public/") == null and std.mem.indexOf(
        u8,
        part,
        "/content/",
    ) == null;
}

pub fn tone_of(change: []const u8) Approve.EntriesTone {
    return std.meta.stringToEnum(Approve.EntriesTone, @tagName(resolve.tone_of(change))).?;
}

/// The address that opens `path` in the copy `name`, signed in as the person here.
fn into_copy(session: *Session, name: []const u8, path: []const u8) Error![]const u8 {
    std.debug.assert(name.len > 0);
    std.debug.assert(path.len > 0);

    return std.fmt.allocPrint(session.arena(), "{s}?name={s}&return={s}", .{
        vouch_path,
        name,
        try admin.query_value(session.arena(), path),
    });
}

/// `recipe · Tomato soup` is a `recipe`'s.
pub fn type_of(label: []const u8) []const u8 {
    const dot = std.mem.indexOf(u8, label, " · ") orelse return label;

    return label[0..dot];
}

fn name_of(label: []const u8) []const u8 {
    const dot = std.mem.indexOf(u8, label, " · ") orelse return label;

    return label[dot + " · ".len ..];
}

/// `blog_topic` as `Blog topic`.
pub fn humanized(arena: std.mem.Allocator, name: []const u8) Error![]const u8 {
    std.debug.assert(name.len <= 1 << 24);

    if (name.len == 0) {
        return name;
    }

    const text = try arena.dupe(u8, name);

    for (text) |*char| {
        if (char.* == '_' or char.* == '.') {
            char.* = ' ';
        }
    }

    text[0] = std.ascii.toUpper(text[0]);

    return text;
}

/// `user` as `users`: the owner a field group's fields go on.
fn plural_of(arena: std.mem.Allocator, name: []const u8) Error![]const u8 {
    std.debug.assert(name.len > 0);

    return std.fmt.allocPrint(arena, "{s}s", .{name});
}

pub fn listed(list: []const []const u8, text: []const u8) bool {
    std.debug.assert(list.len <= 1 << 24);

    for (list) |entry| {
        if (std.mem.eql(u8, entry, text)) {
            return true;
        }
    }

    return false;
}

test "a template's page" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("/", (try url_of(arena, "apps/www/content/index.publr")).?);
    try std.testing.expectEqualStrings(
        "/recipes",
        (try url_of(arena, "apps/www/content/recipes/index.publr")).?,
    );
    try std.testing.expectEqualStrings(
        "/about",
        (try url_of(arena, "apps/www/content/about.publr")).?,
    );
    try std.testing.expectEqualStrings(
        "/visit",
        (try url_of(arena, "apps/www/content/visit.dynamic.publr")).?,
    );
    try std.testing.expect(try url_of(arena, "apps/www/content/recipes/[slug].publr") == null);
    try std.testing.expect(try url_of(arena, "apps/www/public/style.css") == null);
}

test "the session review lists by kind, then by unit, a page past the one asked" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const units = [_][]const u8{
        "plugin:seo",
        "record:b2",
        "content_type:post",
        "record:a1",
        "app:www",
        "settings:x",
    };
    var changes: [units.len]Change = undefined;

    for (units, &changes) |unit, *change| {
        change.* = .{
            .unit = unit,
            .label = unit,
            .kind = "content",
            .group = "",
            .change = "added",
        };
    }

    const ordered = try ordered_of(arena, &changes);

    // A kind the review does not list is left out; here already, too.
    try std.testing.expectEqual(@as(usize, 5), ordered.len);
    try std.testing.expectEqualStrings("record:a1", ordered[0].unit);
    try std.testing.expectEqualStrings("record:b2", ordered[1].unit);
    try std.testing.expectEqualStrings("content_type:post", ordered[2].unit);
    try std.testing.expectEqualStrings("app:www", ordered[3].unit);
    try std.testing.expectEqualStrings("plugin:seo", ordered[4].unit);
    try std.testing.expectEqual(@as(usize, 2), start_after(ordered, "record:b2"));
    try std.testing.expectEqual(@as(usize, 1), start_after(ordered, "record:a5"));
    try std.testing.expectEqual(@as(usize, 5), start_after(ordered, "plugin:seo"));
    try std.testing.expectEqualStrings("record:", kind_of("record:a1"));
    try std.testing.expect(drawn_max <= merge.page_max);
}

test "a change that cannot be read fails the review: never left out of it" {
    var site: publr.testing.Site = undefined;
    try site.init();
    defer site.deinit();

    // A test site is no copy `branches` can name: its templates cannot be read.
    const ctx = try site.ctx(.admin);

    if (inspected(ctx, "nowhere@base", "nowhere", "app:www")) |_| {
        return error.TestUnexpectedResult;
    } else |err| {
        try std.testing.expect(err != error.OutOfMemory);
    }
}
