//! One change opened from approving what an agent did (`change?unit=…&view=approve`), read
//! only: Production now beside the change after approving, only what changed unless asked
//! for the rest, each value as it reads. Drawn on its own (it sits in the approval's pane),
//! with nothing that edits, publishes or merges.
const std = @import("std");
const publr = @import("../../../publr/root.zig");
const calls = @import("../../../operations/merge.zig");
const values = @import("values.zig");
const change_page = @import("change.zig");
const resolve = @import("resolve.zig");
const approve = @import("approve.zig");
const merge_admin = @import("../merge.zig");
const merge = @import("../../../server/merge/operations.zig");
const remotes = @import("../../../operations/branch.zig");
const settling = @import("../../../server/merge/settling.zig");
const chips = @import("chips.zig");

const admin = publr.Host.admin_pages;
const Error = publr.Host.HttpError;
const Session = admin.Page;
const Page = publr.views.all.MergeApproveDetail;

pub const Shown = struct {
    branch: []const u8,
    /// The copy it merges into.
    into: []const u8,
    unit: []const u8,
    /// `recipe · Tomato soup`, or a structure unit's key.
    label: []const u8,
    change: []const u8,
    unresolved: bool,
    rows: []const values.Row,
};

/// One change of the branch reviewed here, in the branch: read against the copy it merges
/// into, with what was settled there.
pub fn on_branch(session: *Session, branch: []const u8) Error!void {
    std.debug.assert(branch.len > 0);

    const arena = session.arena();
    const back = "/admin/build";
    const unit = session.query_param("unit") orelse "";
    const found = merge.reviewed_on_branch(session.ctx(), branch, .{
        .limit = 1,
        .only = if (unit.len == 0) "-" else unit,
    }) catch |err| {
        return session.fail(err, back);
    };
    const change = for (found.changes) |change| {
        if (std.mem.eql(u8, change.unit, unit)) {
            break change;
        }
    } else return session.fail(error.NotFound, back);
    const inspected = session.ctx().call(calls.InspectUnit, .{
        .from = try std.fmt.allocPrint(arena, "{s}@base", .{branch}),
        .to = "",
        .unit = unit,
        .into = found.into,
    }) catch |err| return session.fail(err, back);
    var choices: std.ArrayList(settling.Choice) = .empty;

    for (found.kept) |row| {
        if (!std.mem.eql(u8, row.unit, unit)) {
            continue;
        }

        try choices.append(arena, .{
            .part = row.part,
            .take = row.take,
            .values = row.chosen,
        });
    }

    const rows = try values.rows_of(arena, session.kinds(), inspected.parts, choices.items);
    var settled = false;

    for (found.settled) |done| {
        settled = settled or std.mem.eql(u8, done, unit);
    }

    return show(session, .{
        .branch = branch,
        .into = found.into,
        .unit = unit,
        .label = inspected.label,
        .change = change.change,
        .unresolved = change.conflicts.len > 0 and !settled,
        .rows = try change_page.chosen(arena, rows),
    });
}

/// The rows a change shows: what says nothing, bookkeeping and what is the same left out
/// (counted, unless `everything`), and what the change turns out to be.
const Kept = struct {
    items: []const values.Row,
    hidden: u32,
    change: []const u8,
};

fn kept_of(arena: std.mem.Allocator, shown: Shown, everything: bool) Error!Kept {
    std.debug.assert(shown.unit.len > 0);

    var kept: std.ArrayList(values.Row) = .empty;
    var hidden: u32 = 0;
    var change = shown.change;

    for (shown.rows) |row| {
        // A column that says nothing on either side (a request not made, nothing trashed),
        // and what the status already says.
        if ((says_nothing(row.ours) and says_nothing(row.theirs)) or is_bookkeeping(row.part)) {
            continue;
        }

        // A new type's field group comes with its defaults: its fields say what matters.
        const settings_only = std.mem.eql(u8, row.label, "Field settings") and
            !std.mem.eql(u8, shown.change, "changed");

        if (settings_only) {
            continue;
        }

        if (is_status(row.part) and moved_to_trash(row.theirs)) {
            change = "removed";
        }

        if (std.mem.eql(u8, row.state, "same") and !everything) {
            hidden += 1;
            continue;
        }

        const shown_row = if (is_status(row.part))
            try worded(arena, row)
        else if (is_settings(row.label))
            try without_repeats(arena, row)
        else
            row;

        try kept.append(arena, shown_row);
    }

    return .{
        .items = kept.items,
        .hidden = hidden,
        .change = change,
    };
}

pub fn show(session: *Session, shown: Shown) Error!void {
    std.debug.assert(shown.branch.len > 0);
    std.debug.assert(shown.unit.len > 0);

    const arena = session.arena();
    const asked_all = std.mem.eql(u8, session.query_param("all") orelse "", "1");
    const marks = !std.mem.eql(u8, session.query_param("marks") orelse "", "0");
    // Something going away is shown whole: all of it is what goes.
    const everything = asked_all or removing(shown);
    const kept = try kept_of(arena, shown, everything);
    const change = kept.change;
    const hidden = kept.hidden;
    const dot = std.mem.indexOf(u8, shown.label, " · ");

    const pair = try merge_admin.copies_of(session, shown.branch, shown.into) orelse return;
    var props = std.mem.zeroInit(Page.Props, .{});

    chips.fill(Page.Props, &props, pair.from, pair.into);
    props.title = if (dot) |at|
        shown.label[at + " · ".len ..]
    else if (std.mem.startsWith(u8, shown.unit, "field_group:"))
        try std.fmt.allocPrint(arena, "Fields on {s}s", .{shown.label})
    else
        try approve.humanized(arena, shown.label);
    props.kind_label = if (dot) |at| try approve.humanized(
        arena,
        shown.label[0..at],
    ) else try kind_of(arena, shown.unit);
    props.change = change;
    props.resolve_href = if (shown.unresolved)
        try std.fmt.allocPrint(
            arena,
            "{s}&from=approve",
            .{try resolve.href_of(arena, shown.branch, shown.unit)},
        )
    else
        "";
    props.hidden = hidden;
    props.everything = everything;
    props.rows = try change_page.copy_as(
        @FieldType(Page.Props, "rows"),
        arena,
        try flipped(arena, kept.items, marks),
    );

    try session.screen(.ok, Page, props, .{});
}

/// The resolver's rows as this view reads them: Production on the left, after approving on
/// the right, what changed marked in the value itself (`marks`), or every value plain.
fn flipped(arena: std.mem.Allocator, rows: []const values.Row, marks: bool) Error![]const Flipped {
    std.debug.assert(rows.len <= 1 << 24);

    const made = try arena.alloc(Flipped, rows.len);

    for (rows, made) |row, *item| {
        item.* = .{
            .label = row.label,
            .state = row.state,
            .before = if (marks) row.ours else try plain(arena, row.ours),
            .after = if (marks) try marked_in(arena, row) else try plain(arena, row.theirs),
            .before_changes = &.{},
            .after_changes = &.{},
        };
    }

    return made;
}

/// A text changed: the words it changed marked in its value. Anything else as it came (a
/// file's lines are marked already; a list or a card says itself).
fn marked_in(arena: std.mem.Allocator, row: values.Row) Error!@FieldType(values.Row, "theirs") {
    const single = row.theirs.len == 1 and !row.theirs[0].card and !row.theirs[0].definition;

    std.debug.assert(row.label.len > 0 or row.part.len > 0);

    if (!single or row.theirs_diff.len == 0 or std.mem.eql(u8, row.mode, "lines")) {
        return row.theirs;
    }

    const Item = std.meta.Elem(@FieldType(values.Row, "theirs"));
    const Segment = std.meta.Elem(@FieldType(Item, "segments"));
    const segments = try arena.alloc(Segment, row.theirs_diff.len);

    for (row.theirs_diff, segments) |part, *segment| {
        segment.* = .{
            .text = part.text,
            .mark = part.mark,
        };
    }

    const copy = try arena.dupe(Item, row.theirs);

    copy[0].segments = segments;

    return copy;
}

/// Every value as it reads, nothing marked.
fn plain(arena: std.mem.Allocator, shown: anytype) Error!@TypeOf(shown) {
    const Item = std.meta.Elem(@TypeOf(shown));
    const Segment = std.meta.Elem(@FieldType(Item, "segments"));
    const made = try arena.dupe(Item, shown);

    std.debug.assert(made.len == shown.len);

    for (made) |*item| {
        if (item.card or item.definition) {
            continue;
        }

        item.mark = "same";
        item.segments = try arena.dupe(Segment, &.{.{
            .text = item.title,
            .mark = "same",
        }});
    }

    return made;
}

fn removing(shown: Shown) bool {
    std.debug.assert(shown.unit.len > 0);

    if (std.mem.eql(u8, shown.change, "removed")) {
        return true;
    }

    for (shown.rows) |row| {
        if (is_status(row.part) and moved_to_trash(row.theirs)) {
            return true;
        }
    }

    return false;
}

fn says_nothing(shown: anytype) bool {
    std.debug.assert(shown.len <= 1 << 16);

    for (shown) |value| {
        if (value.card or value.definition or value.title.len > 0) {
            return false;
        }
    }

    return true;
}

/// What says where a row is kept, not what it is: when it was trashed from, a field
/// group's scope and owner (its title says whose fields they are).
fn is_bookkeeping(part: []const u8) bool {
    return std.mem.endsWith(u8, part, ".trashed_from") or
        std.mem.endsWith(u8, part, ".scope") or std.mem.endsWith(u8, part, ".owner");
}

fn moved_to_trash(shown: anytype) bool {
    std.debug.assert(shown.len <= 1 << 16);

    for (shown) |value| {
        if (std.mem.eql(u8, value.json, "\"trashed\"")) {
            return true;
        }
    }

    return false;
}

fn is_settings(label: []const u8) bool {
    return std.mem.eql(u8, label, "Settings");
}

/// A type's settings without what its own rows above already say (its handle, name, icon,
/// whether it is public, its editor), nor a setting left as it comes.
fn without_repeats(arena: std.mem.Allocator, row: values.Row) Error!values.Row {
    var copy = row;

    copy.ours = try trimmed_values(arena, row.ours);
    copy.theirs = try trimmed_values(arena, row.theirs);

    std.debug.assert(copy.theirs.len == row.theirs.len);
    copy.ours_diff = &.{};
    copy.theirs_diff = &.{};

    return copy;
}

fn trimmed_values(arena: std.mem.Allocator, shown: anytype) Error!@TypeOf(shown) {
    const Item = std.meta.Elem(@TypeOf(shown));
    const made = try arena.alloc(Item, shown.len);
    const repeated = [_][]const u8{ "Handle:", "Name:", "Icon:", "Public", "Editor:", "Kind:" };

    std.debug.assert(made.len == shown.len);

    for (shown, made) |value, *item| {
        var kept: std.ArrayList(u8) = .empty;
        var lines = std.mem.splitScalar(u8, value.title, '\n');

        while (lines.next()) |line| {
            const repeats = for (repeated) |start| {
                if (std.mem.startsWith(u8, line, start)) {
                    break true;
                }
            } else false;
            // A setting left as it comes says nothing: `Editor config: {}`.
            const empty = std.mem.endsWith(u8, line, ": {}") or std.mem.endsWith(u8, line, ": []");

            if (repeats or empty or line.len == 0) {
                continue;
            }

            if (kept.items.len > 0) {
                try kept.append(arena, '\n');
            }

            try kept.appendSlice(arena, line);
        }

        const Segment = std.meta.Elem(@TypeOf(value.segments));

        item.* = value;
        item.title = kept.items;
        item.segments = try arena.dupe(Segment, &.{.{
            .text = kept.items,
            .mark = "same",
        }});
    }

    return made;
}

fn is_status(part: []const u8) bool {
    return std.mem.eql(u8, part, "records.status") or std.mem.eql(u8, part, "terms.status");
}

/// A status as people read it: `trashed` is `In the trash`.
fn worded(arena: std.mem.Allocator, row: values.Row) Error!values.Row {
    var copy = row;

    copy.ours = try worded_values(arena, row.ours);
    copy.theirs = try worded_values(arena, row.theirs);

    std.debug.assert(copy.theirs.len == row.theirs.len);
    copy.ours_diff = &.{};
    copy.theirs_diff = &.{};

    return copy;
}

fn worded_values(arena: std.mem.Allocator, shown: anytype) Error!@TypeOf(shown) {
    const Item = std.meta.Elem(@TypeOf(shown));
    const made = try arena.alloc(Item, shown.len);

    std.debug.assert(made.len == shown.len);

    for (shown, made) |value, *item| {
        item.* = value;
        item.title = status_words(value.title);

        const Segment = std.meta.Elem(@TypeOf(value.segments));

        item.segments = try arena.dupe(Segment, &.{.{
            .text = item.title,
            .mark = "same",
        }});
    }

    return made;
}

fn status_words(status: []const u8) []const u8 {
    std.debug.assert(status.len <= 1 << 24);

    if (std.mem.eql(u8, status, "published")) {
        return "Published";
    }

    if (std.mem.eql(u8, status, "draft")) {
        return "Draft";
    }

    if (std.mem.eql(u8, status, "trashed")) {
        return "In the trash";
    }

    if (std.mem.eql(u8, status, "archived")) {
        return "Archived";
    }

    return status;
}

const Flipped = struct {
    label: []const u8,
    state: []const u8,
    before: @FieldType(values.Row, "ours"),
    after: @FieldType(values.Row, "theirs"),
    before_changes: @FieldType(values.Row, "ours_diff"),
    after_changes: @FieldType(values.Row, "theirs_diff"),
};

fn kind_of(arena: std.mem.Allocator, unit: []const u8) Error![]const u8 {
    std.debug.assert(unit.len > 0);

    const colon = std.mem.indexOfScalar(u8, unit, ':') orelse return "";
    const kind = unit[0..colon];

    if (std.mem.eql(u8, kind, "app")) {
        return "App files";
    }

    if (std.mem.eql(u8, kind, "field_group")) {
        return "Custom fields";
    }

    if (std.mem.eql(u8, kind, "file")) {
        return "Project settings";
    }

    return approve.humanized(arena, kind);
}
