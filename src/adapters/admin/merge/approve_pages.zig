//! The pages visitors will see differently, for approving what an agent did: the app's
//! templates the branch added, changed or removed (a shared file, a stylesheet or a layout,
//! standing for the home page), each changed record's own page, and every page either copy's
//! dependency index says reads what changed. Pages drawn by the same template fold into one,
//! "+N more like it". The branch's side is drawn here; the base's opens there, signed in.
const std = @import("std");
const publr = @import("../../../publr/root.zig");
const calls = @import("../../../operations/merge.zig");
const shapes = @import("../../../publr/operations/merge.zig");
const remotes = @import("../../../operations/branch.zig");
const approve = @import("approve.zig");
const keys_module = publr.operations.project.changes;

const admin = publr.Host.admin_pages;
const Error = publr.Host.HttpError;
const Review = approve.Review;
const Entry = approve.Entry;
const Change = shapes.Change;

const preview_path = "/admin/preview/new?path=";
pub const home_label = "Home page";
const keys_max: u32 = 4096;

/// The pages for `changes`, every one of the review's: its templates and what the dependency
/// index says reads them; and the own page of each of `records`, the page of changes drawn.
/// A change or a dependency index that cannot be read fails it: the caller says so.
pub fn add(
    review: Review,
    entries: *std.ArrayList(Entry),
    changes: []const Change,
    records: []const approve.Record,
) !void {
    std.debug.assert(review.branch.len > 0);

    const arena = review.session.arena();
    var keys: std.ArrayList([]const u8) = .empty;

    for (changes) |change| {
        if (change.unchanged) {
            continue;
        }

        if (std.mem.startsWith(u8, change.unit, "app:")) {
            try add_templates(review, entries, &keys, change.unit);
        } else {
            try keys_of(arena, &keys, change);
        }
    }

    for (records) |record| for (changes) |change| {
        if (!std.mem.eql(u8, change.unit, record.unit)) {
            continue;
        }

        try add_record_page(review, entries, change, record);
        break;
    };

    try add_rebuilt(review, entries, keys.items);
    std.mem.sort(Entry, entries.items, {}, page_first);
}

/// The pages of the records drawn, one each: what the review shows first. Nothing else is
/// read (no page a change rebuilds), so a page of them costs the same at any size.
pub fn add_records(
    review: Review,
    entries: *std.ArrayList(Entry),
    changes: []const Change,
    records: []const approve.Record,
) !void {
    std.debug.assert(review.branch.len > 0);

    for (records) |record| for (changes) |change| {
        if (!std.mem.eql(u8, change.unit, record.unit)) {
            continue;
        }

        try add_record_page(review, entries, change, record);
        break;
    };
}

/// The site's home page, drawn by an app the branch changed: `added` when the copy merged
/// into has no such app yet. Shown first, its group the site's own pages'.
pub fn add_home(
    review: Review,
    entries: *std.ArrayList(Entry),
    change: []const u8,
    group: []const u8,
) !void {
    std.debug.assert(change.len > 0);

    try add_page(review, entries, "/", change, "app");

    const added = &entries.items[entries.items.len - 1];

    added.group = group;
}

/// What a change raises in the dependency index, as the core raises it on a write.
fn keys_of(arena: std.mem.Allocator, keys: *std.ArrayList([]const u8), change: Change) Error!void {
    std.debug.assert(change.unit.len > 0);

    const colon = std.mem.indexOfScalar(u8, change.unit, ':') orelse return;
    const kind = change.unit[0..colon];
    const key = change.unit[colon + 1 ..];
    const handle = approve.type_of(change.label);

    if (std.mem.eql(u8, kind, "record")) {
        try put(arena, keys, try std.fmt.allocPrint(arena, "record:{s}", .{key}));
        try put(arena, keys, try std.fmt.allocPrint(arena, "type:{s}", .{handle}));
        try put(arena, keys, keys_module.all_records_key);
    } else if (std.mem.eql(u8, kind, "term")) {
        try put(arena, keys, try std.fmt.allocPrint(arena, "term:{s}", .{key}));
        try put(arena, keys, try std.fmt.allocPrint(arena, "taxonomy:{s}", .{handle}));
        try put(arena, keys, keys_module.all_terms_key);
    } else if (std.mem.eql(u8, kind, "content_type")) {
        try put(arena, keys, try std.fmt.allocPrint(arena, "type:{s}", .{key}));
    } else if (std.mem.eql(u8, kind, "taxonomy")) {
        try put(arena, keys, try std.fmt.allocPrint(arena, "taxonomy:{s}", .{key}));
    }
}

fn put(arena: std.mem.Allocator, keys: *std.ArrayList([]const u8), key: []const u8) Error!void {
    if (keys.items.len >= keys_max or approve.listed(keys.items, key)) {
        return;
    }

    try keys.append(arena, key);
}

/// An app's template files as the pages they draw, and the keys its changed files raise:
/// `template:<app>/<path>`, and `asset:<app>` for a stylesheet every page carries.
fn add_templates(
    review: Review,
    entries: *std.ArrayList(Entry),
    keys: *std.ArrayList([]const u8),
    unit: []const u8,
) !void {
    std.debug.assert(unit.len > 0);

    const arena = review.session.arena();
    const app = unit["app:".len..];
    const inspected = try review.inspect(unit);
    const folder = try std.fmt.allocPrint(arena, "file:apps/{s}/", .{app});
    var shared = false;

    for (inspected.parts) |part| {
        if (std.mem.eql(u8, part.state, "same") or !std.mem.startsWith(u8, part.part, folder)) {
            continue;
        }

        const rel = part.part[folder.len..];

        if (std.mem.endsWith(u8, rel, ".css")) {
            try put(arena, keys, try std.fmt.allocPrint(arena, "asset:{s}", .{app}));
        } else if (std.mem.endsWith(u8, rel, ".publr")) {
            try put(arena, keys, try std.fmt.allocPrint(arena, "template:{s}/{s}", .{ app, rel }));
        }

        const url = approve.url_of(arena, part.part["file:".len..]) catch null orelse {
            shared = shared or approve.is_shared(part.part);
            continue;
        };

        try add_page(review, entries, url, side_change(part.values), "");
    }

    if (shared and !has_address(entries.items, "/")) {
        // A stylesheet or a layout changes every page: the home page stands for them.
        try add_page(review, entries, "/", "changed", "");
    }
}

/// A record's own page, when its type has one on the site.
fn add_record_page(
    review: Review,
    entries: *std.ArrayList(Entry),
    change: Change,
    record: approve.Record,
) Error!void {
    std.debug.assert(change.unit.len > 0);

    const session = review.session;
    const handle = approve.type_of(change.label);
    const slug = record.slug orelse return;
    const path = session.record_path(handle, slug) catch null orelse return;
    const gone = record.trashed or std.mem.eql(u8, change.change, "removed");

    if (has_address(entries.items, path)) {
        return;
    }

    try add_page(review, entries, path, if (gone) "removed" else change.change, change.label);

    // Named by its title, under its type, as the list groups them.
    const added = &entries.items[entries.items.len - 1];
    const described = try approve.described_of(review.session.arena(), change);

    if (!std.mem.eql(u8, path, "/")) {
        added.label = described.label;
    }

    // The type's handle for now: named by the page (`approve.group_names`).
    added.group = handle;
}

/// Every page either copy's index says reads what changed: there in the base, changed; only
/// in the branch, new. Pages of the same template fold into the first, "+N more like it".
fn add_rebuilt(review: Review, entries: *std.ArrayList(Entry), keys: []const []const u8) !void {
    if (keys.len == 0) {
        return;
    }

    const session = review.session;
    const arena = session.arena();
    var folds: std.ArrayList(Fold) = .empty;

    // A page of keys at a time, the base's first: a call takes at most a page of them, and
    // answers a page of pages at a time, every one read. A call that fails fails the page.
    for ([_][]const u8{ review.into, "" }, 0..) |copy, side| {
        var start: usize = 0;

        while (start < keys.len) : (start += keys_page) {
            const batch = keys[start..@min(keys.len, start + keys_page)];
            var after: []const u8 = "";

            while (true) {
                const affected = try session.ctx().call(calls.Affected, .{
                    .copy = copy,
                    .keys = batch,
                    .after = after,
                });

                try fold_in(session, entries.items, &folds, affected.artifacts, side == 0);

                if (affected.next.len == 0) {
                    break;
                }

                std.debug.assert(std.mem.lessThan(u8, after, affected.next));
                after = affected.next;
            }
        }
    }

    for (folds.items) |fold| {
        try add_page(review, entries, fold.url, fold.change, "");

        if (fold.more > 0) {
            const last = &entries.items[entries.items.len - 1];

            last.kind = try std.fmt.allocPrint(arena, "Page · +{d} more like it", .{fold.more});
        }
    }
}

/// Keys one `merge.affected` call reads: a page.
const keys_page: u32 = publr.operation.page_limit_max;

/// Each artifact's page folded into the one of its template, or kept as the first of it.
fn fold_in(
    session: *admin.Page,
    entries: []const Entry,
    folds: *std.ArrayList(Fold),
    artifacts: []const []const u8,
    there: bool,
) Error!void {
    const arena = session.arena();

    for (artifacts) |artifact| {
        const colon = std.mem.indexOfScalar(u8, artifact, ':') orelse continue;
        const app = artifact[0..colon];
        const url = artifact[colon + 1 ..];

        if (url.len == 0 or url[0] != '/' or std.mem.startsWith(u8, url, "/_islands/")) {
            continue;
        }

        if (has_address(entries, url) or folded(folds.items, url)) {
            continue;
        }

        const pattern = pattern_of(session, app, url) orelse url;

        for (folds.items) |*fold| {
            if (std.mem.eql(u8, fold.pattern, pattern)) {
                fold.more += 1;
                break;
            }
        } else try folds.append(arena, .{
            .pattern = pattern,
            .url = url,
            .change = if (there) "changed" else "added",
            .more = 0,
        });
    }
}

const Fold = struct {
    pattern: []const u8,
    url: []const u8,
    change: []const u8,
    more: u32,
};

fn folded(folds: []const Fold, url: []const u8) bool {
    std.debug.assert(folds.len <= 1 << 24);

    for (folds) |fold| {
        if (std.mem.eql(u8, fold.url, url)) {
            return true;
        }
    }

    return false;
}

/// The route that draws `url` in the branch's app: what pages of one template share.
fn pattern_of(session: *admin.Page, app_name: []const u8, url: []const u8) ?[]const u8 {
    return session.route_of(app_name, url);
}

fn add_page(
    review: Review,
    entries: *std.ArrayList(Entry),
    url: []const u8,
    change: []const u8,
    source: []const u8,
) Error!void {
    std.debug.assert(url.len > 0 and url[0] == '/');

    const arena = review.session.arena();
    const path = try std.fmt.allocPrint(
        arena,
        "{s}{s}",
        .{ preview_path, try admin.query_value(arena, url) },
    );

    try entries.append(arena, .{
        .page = true,
        .group = "On the site",
        .tab = "site",
        .label = if (std.mem.eql(u8, url, "/")) home_label else url,
        .address = url,
        .kind = "Page",
        .icon = .globe,
        .change = change,
        .tone = approve.tone_of(change),
        .before_href = if (std.mem.eql(u8, change, "added")) "" else try review.there(path),
        .after_href = if (std.mem.eql(u8, change, "removed")) "" else path,
        .detail_href = "",
        .resolve_href = "",
        .group_start = false,
        .source = source,
        .thumb = "",
    });
}

fn has_address(entries: []const Entry, url: []const u8) bool {
    std.debug.assert(entries.len <= 1 << 24);

    for (entries) |entry| {
        if (entry.page and std.mem.eql(u8, entry.address, url)) {
            return true;
        }
    }

    return false;
}

/// Added, removed or changed, from which sides have the file.
fn side_change(values: []const shapes.Value) []const u8 {
    std.debug.assert(values.len <= 1 << 24);

    var ours = false;
    var theirs = false;

    for (values) |value| {
        ours = ours or std.mem.eql(u8, value.side, "ours");
        theirs = theirs or std.mem.eql(u8, value.side, "theirs");
    }

    if (!ours) {
        return "added";
    }

    if (!theirs) {
        return "removed";
    }

    return "changed";
}

/// The home page first, then what is new, what changed, what goes.
fn page_first(_: void, left: Entry, right: Entry) bool {
    const left_rank = rank_of(left);
    const right_rank = rank_of(right);

    std.debug.assert(left_rank <= 3 and right_rank <= 3);

    if (left_rank != right_rank) {
        return left_rank < right_rank;
    }

    return std.mem.lessThan(u8, left.label, right.label);
}

fn rank_of(entry: Entry) u8 {
    std.debug.assert(entry.label.len > 0);

    if (std.mem.eql(u8, entry.label, home_label)) {
        return 0;
    }

    if (std.mem.eql(u8, entry.change, "added")) {
        return 1;
    }

    if (std.mem.eql(u8, entry.change, "changed")) {
        return 2;
    }

    return 3;
}
