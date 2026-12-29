//! The review's conversation: what happened on the branch, oldest first. It was made; the
//! work on it, the writes in its activity log in runs (one run while the next follows within
//! a few minutes), each saying what it did to what; and every review said about it, the
//! ones the branch has changed past marked outdated.
const std = @import("std");
const publr = @import("../../../publr/root.zig");
const calls = @import("../../../operations/merge.zig");
const work = @import("../../../server/merge/work.zig");
const merge = @import("../../../server/merge/operations.zig");
const approve = @import("approve.zig");
const review_status = @import("../../../server/merge/review_status.zig");

const admin = publr.Host.admin_pages;
const Error = publr.Host.HttpError;
const Approve = publr.views.all.MergeApprove;
pub const Item = Approve.TimelineItem;
const Line = Approve.LinesItem;
const Done = work.Done;

/// A write this long after the one before starts a new run of work.
const run_gap_ms: i64 = 10 * std.time.ms_per_min;
/// A run lists this many things it changed, then says how many more.
const lines_max: u32 = 6;
/// The most writes the history shows, asked for (`?history=1`): a page of it stays small.
pub const done_max: u32 = 100;

pub const Made = struct {
    /// The device that made the branch; empty when a person did.
    by: []const u8,
    at_ms: i64,
};

/// `writes_max` writes at most, newest first; 0 for the reviews said alone, the history
/// folded away.
pub fn timeline(review: approve.Review, made: Made, writes_max: u32) Error![]const Item {
    std.debug.assert(review.branch.len > 0);
    std.debug.assert(made.at_ms >= 0);
    std.debug.assert(writes_max <= done_max);

    const session = review.session;
    const arena = session.arena();
    const listed = if (writes_max == 0)
        null
    else
        work.done_since(session.ctx(), made.at_ms, writes_max) catch null;
    const said = session.ctx().call(calls.Status, .{
        .branch = review.branch,
    }) catch null;
    const writes: []const Done = listed orelse &.{};
    const reviews = if (said) |found| found.reviews else &.{};
    const newest: i64 = if (writes.len > 0) writes[0].id else 0;
    var items: std.ArrayList(Item) = .empty;
    var next_review: u32 = 0;
    var at: u32 = @intCast(writes.len);

    try items.append(arena, .{
        .kind = "made",
        .who = made.by,
        .when = admin.time_text(arena, made.at_ms),
        .count = 0,
        .lines = &.{},
        .more = 0,
        .status = "",
        .body = "",
        .outdated = false,
        .withdrawn = false,
        .withdrew = "",
    });

    // Newest first as listed: walked from the end, a run at a time, the reviews said
    // before each run put in before it.
    while (at > 0) {
        const first = writes[at - 1];

        while (next_review < reviews.len and
            reviews[next_review].at < first.at) : (next_review += 1)
        {
            try items.append(arena, try review_item(review, reviews, next_review, newest));
        }

        var end = at - 1;

        while (end > 0 and writes[end - 1].at - writes[end].at < run_gap_ms) {
            end -= 1;
        }

        try items.append(arena, try run_item(arena, made.by, writes[end..at]));
        at = end;
    }

    while (next_review < reviews.len) : (next_review += 1) {
        try items.append(arena, try review_item(review, reviews, next_review, newest));
    }

    return items.items;
}

/// The review `at` of `reviews`: a verdict withdrawn since is marked so; a withdrawal says
/// which verdict it took back.
fn review_item(
    review: approve.Review,
    reviews: []const review_status.Said,
    at: u32,
    newest: i64,
) Error!Item {
    std.debug.assert(at < reviews.len);

    const said = reviews[at];
    const arena = review.session.arena();
    const me = review.session.ctx().caller().user_id();
    const mine = said.by != null and me != null and std.mem.eql(u8, said.by.?, me.?);
    const verdict = is_verdict(said.status);

    std.debug.assert(said.status.len > 0);

    return .{
        .kind = "review",
        .who = if (mine) "you" else "",
        .when = admin.time_text(arena, said.at),
        .count = 0,
        .lines = &.{},
        .more = 0,
        .status = said.status,
        .body = said.body,
        .outdated = verdict and said.seq != newest and !withdrawn_later(reviews, at),
        .withdrawn = verdict and withdrawn_later(reviews, at),
        .withdrew = if (std.mem.eql(u8, said.status, "withdrawn")) taken_back(reviews, at) else "",
    };
}

fn is_verdict(status: []const u8) bool {
    return std.mem.eql(u8, status, "approved") or std.mem.eql(u8, status, "needs_changes");
}

/// Whether the verdict at `at` was taken back before another was said.
fn withdrawn_later(reviews: []const review_status.Said, at: u32) bool {
    std.debug.assert(reviews.len <= 1 << 24);

    for (reviews[at + 1 ..]) |later| {
        if (std.mem.eql(u8, later.status, "withdrawn")) {
            return true;
        }

        if (is_verdict(later.status)) {
            return false;
        }
    }

    return false;
}

/// The verdict a withdrawal at `at` took back: the last said before it.
fn taken_back(reviews: []const review_status.Said, at: u32) []const u8 {
    std.debug.assert(reviews.len <= 1 << 24);

    var index = at;

    while (index > 0) : (index -= 1) {
        if (is_verdict(reviews[index - 1].status)) {
            return reviews[index - 1].status;
        }
    }

    return "";
}

/// One run of work, `run` newest first: each thing it changed once, with what was done to
/// it last.
fn run_item(arena: std.mem.Allocator, by: []const u8, run: []const Done) Error!Item {
    std.debug.assert(run.len > 0);

    var lines: std.ArrayList(Line) = .empty;
    var seen: std.ArrayList([]const u8) = .empty;

    for (run) |written| {
        if (approve.listed(seen.items, written.title)) {
            continue;
        }

        try seen.append(arena, written.title);

        if (lines.items.len < lines_max) {
            try lines.append(arena, try line_of(arena, written));
        }
    }

    return .{
        .kind = "work",
        .who = by,
        .when = admin.time_text(arena, run[0].at),
        .count = @floatFromInt(seen.items.len),
        .lines = lines.items,
        .more = @floatFromInt(seen.items.len - lines.items.len),
        .status = "",
        .body = "",
        .outdated = false,
        .withdrawn = false,
        .withdrew = "",
    };
}

/// What a write did, as a verb (`added`, `changed`, `published`, `removed`,
/// `unpublished`), and to what, in words: `Recipe “Tomato soup”`.
fn line_of(arena: std.mem.Allocator, written: Done) Error!Line {
    std.debug.assert(written.source.len > 0);

    const source = written.source;
    const dot = std.mem.indexOfScalar(u8, source, '.') orelse source.len;
    const namespace = source[0..dot];
    const action = if (dot < source.len) source[dot + 1 ..] else "";
    const title = written.title;

    return .{
        .verb = verb_of(action),
        .what = try what_of(arena, namespace, title),
        .source = written.first,
    };
}

fn verb_of(action: []const u8) []const u8 {
    std.debug.assert(action.len <= 1 << 24);

    const words = [_][2][]const u8{
        .{ "create", "added" },
        .{ "add", "added" },
        .{ "install", "added" },
        .{ "publish", "published" },
        .{ "unpublish", "unpublished" },
        .{ "delete", "removed" },
        .{ "remove", "removed" },
        .{ "trash", "removed" },
    };

    for (words) |pair| {
        if (std.mem.eql(u8, pair[0], action)) {
            return pair[1];
        }
    }

    return "changed";
}

fn what_of(arena: std.mem.Allocator, namespace: []const u8, title: []const u8) Error![]const u8 {
    std.debug.assert(namespace.len > 0);

    const kind = approve.type_of(title);
    const name = name_of(title);

    if (std.mem.eql(u8, namespace, "record")) {
        return std.fmt.allocPrint(
            arena,
            "{s} “{s}”",
            .{ try approve.humanized(arena, kind), name },
        );
    }

    if (std.mem.eql(u8, namespace, "term")) {
        return std.fmt.allocPrint(
            arena,
            "{s} term “{s}”",
            .{ try approve.humanized(arena, kind), name },
        );
    }

    if (std.mem.eql(u8, namespace, "content_type")) {
        return std.fmt.allocPrint(arena, "the {s} content type", .{try lower(arena, title)});
    }

    if (std.mem.eql(u8, namespace, "taxonomy")) {
        return std.fmt.allocPrint(arena, "the {s} taxonomy", .{try lower(arena, title)});
    }

    if (std.mem.eql(u8, namespace, "custom_fields")) {
        return std.fmt.allocPrint(arena, "the fields on {s}s", .{title});
    }

    if (std.mem.eql(u8, namespace, "plugin")) {
        return std.fmt.allocPrint(arena, "the {s} plugin", .{try approve.humanized(arena, title)});
    }

    if (std.mem.eql(u8, namespace, "apps")) {
        return std.fmt.allocPrint(arena, "the {s} app's files", .{app_of(title)});
    }

    return title;
}

/// `App www loaded` is `www`'s.
fn app_of(title: []const u8) []const u8 {
    std.debug.assert(title.len <= 1 << 24);

    const prefix = "App ";
    const suffix = " loaded";

    if (!std.mem.startsWith(u8, title, prefix) or !std.mem.endsWith(u8, title, suffix)) {
        return title;
    }

    if (title.len <= prefix.len + suffix.len) {
        return title;
    }

    return title[prefix.len .. title.len - suffix.len];
}

fn name_of(label: []const u8) []const u8 {
    const dot = std.mem.indexOf(u8, label, " · ") orelse return label;

    return label[dot + " · ".len ..];
}

/// `blog_topic` as `blog topic`.
fn lower(arena: std.mem.Allocator, name: []const u8) Error![]const u8 {
    std.debug.assert(name.len <= 1 << 24);

    const text = try arena.dupe(u8, name);

    for (text) |*char| {
        if (char.* == '_') {
            char.* = ' ';
        }
    }

    return text;
}

test "what a write did, in words" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const written: Done = .{
        .id = 3,
        .at = 1,
        .by = "u_ada",
        .source = "record.publish",
        .title = "recipe · Tomato soup",
    };
    const line = try line_of(arena, written);

    try std.testing.expectEqualStrings("published", line.verb);
    try std.testing.expectEqualStrings("Recipe “Tomato soup”", line.what);
    try std.testing.expectEqualStrings("www", app_of("App www loaded"));
    try std.testing.expectEqualStrings("changed", verb_of("load"));
    try std.testing.expectEqualStrings(
        "the blog topic taxonomy",
        try what_of(arena, "taxonomy", "blog_topic"),
    );
}
