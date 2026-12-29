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
const merge_kept = @import("../../../server/merge/kept.zig");
const pager = @import("../pager.zig");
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
/// Pages listed a page on the Pages tab. Kept small while the UI compiler inlines the
/// entries into each expression that reads them (the page grows with entries × expressions).
const drawn_max: u32 = 20;
/// Changes listed a page on the other tabs: names in a table, each read when opened.
const listed_max: u32 = 50;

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
        }) catch |err| {
            if (try session.waits_for_copy(ctx, err)) {
                return;
            }

            return session.fail(err, sessions_page);
        };

        return response.redirect(.see_other, moved.url);
    }

    // Links carried in data (the lists loading in place) are absolute: nothing rewrites them.
    const link_path = try std.fmt.allocPrint(arena, "{s}{s}", .{ session.base_path(), path });

    // Counted first, by kind and group (`COUNT()` where the diff is kept): which tab holds
    // how many, and which types have pages for the Preview.
    const counted = merge.reviewed_on_branch(session.ctx(), branch, .{
        .limit = 1,
        .skip_unchanged = true,
    }) catch |err| {
        return session.fail(err, sessions_page);
    };
    const main = try main_groups(session, counted.groups);
    const asked = try Asked.of(session, counted.groups, main);
    const wanted = try asked.page(main);
    const found = merge.reviewed_on_branch(session.ctx(), branch, wanted) catch |err| {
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

    try fill_site(review, &props, link_path, counted.trashed);
    try fill_tabs(&props, arena, link_path, asked.tab, counted.groups, main);
    try fill_types(review, &props, link_path, counted.groups, main, asked.one_type);
    try fill_changes(review, &props, found, link_path, asked.tab, asked.number, asked.size) orelse
        return;

    if (asked.tab != .preview) {
        const groups = counted.groups;

        const search = asked.search;

        try fill_table(review, &props, link_path, asked.tab, groups, asked.table_type, search);
    }

    if (session.wants_json()) {
        return answer_list(session, &props, asked.tab);
    }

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
        found.plugins,
    ) catch |err| return session.fail(err, sessions_page);
    try session.screen(.ok, Approve, props, .{});
}

/// What the review page was asked for: its tab, page and filters.
const Asked = struct {
    tab: Tab,
    /// Changes a page lists.
    size: u32,
    number: u32,
    /// The Pages tab narrowed to one content type (`?type=`), when it is one with pages;
    /// empty for every type.
    one_type: []const u8,
    /// A table's own filters: one type (`?type=`, a group of its tab) and a name (`?q=`).
    table_type: []const u8,
    search: []const u8,
    arena: std.mem.Allocator,

    fn of(session: *Session, groups: []const merge_kept.GroupCount, main: Main) Error!Asked {
        const tab = tab_named(session.query_param("tab") orelse "");
        const page_text = session.query_param("page") orelse "1";
        // Dropped error: a page that is not a number is the first.
        const number = @max(1, std.fmt.parseInt(u32, page_text, 10) catch 1);
        const asked_type = session.query_param("type") orelse "";
        const pages_type = tab == .preview and asked_type.len > 0 and
            main_has(main, groups, asked_type);

        std.debug.assert(number >= 1);

        return .{
            .tab = tab,
            .size = if (tab == .preview) drawn_max else listed_max,
            .number = number,
            .one_type = if (pages_type) asked_type else "",
            .table_type = if (tab != .preview) asked_type else "",
            .search = if (tab != .preview) session.query_param("q") orelse "" else "",
            .arena = session.arena(),
        };
    }

    /// The page of the kept diff the tab lists.
    fn page(asked: Asked, main: Main) Error!merge.Page {
        std.debug.assert(asked.size > 0);

        // No type with pages: a group no change is in, so the Pages tab lists none.
        const pages_groups = if (asked.one_type.len > 0)
            try one_group(asked.arena, asked.one_type)
        else if (main.handles.len == 0) "[\"-\"]" else main.handles;

        return .{
            .search = asked.search,
            .limit = asked.size,
            .offset = (asked.number - 1) * asked.size,
            .skip_unchanged = true,
            .in_groups = if (asked.tab == .preview)
                pages_groups
            else if (asked.table_type.len > 0)
                try one_group(asked.arena, asked.table_type)
            else
                "",
            .prefixes = asked.tab.prefixes(),
            // The site's own pages before its products.
            .first_groups = if (asked.tab == .preview) main.first else "",
            .pages_only = asked.tab == .preview,
        };
    }
};

/// A JSON list of one group, as the kept diff filters by.
fn one_group(arena: std.mem.Allocator, handle: []const u8) Error![]const u8 {
    std.debug.assert(handle.len > 0);

    // JSON at the edge: the kept diff filters by a JSON list in SQL (`json_each`).
    return std.json.Stringify.valueAlloc(arena, [_][]const u8{handle}, .{});
}

/// The branch's own site, where a page opens in a tab of its own (its address already holds
/// the branch's part, `/branches/<name>`), and what the branch made and trashed: left out of
/// merging, offered to remove for good.
fn fill_site(
    review: Review,
    props: *Approve.Props,
    link_path: []const u8,
    trashed: u32,
) Error!void {
    std.debug.assert(std.mem.endsWith(u8, link_path, "/approve"));

    const session = review.session;
    const review_path = link_path[0 .. link_path.len - "/approve".len];

    props.site_base = std.mem.trimEnd(u8, try session.site_href(), "/");
    props.trashed = @floatFromInt(trashed);
    props.purge_action = try std.fmt.allocPrint(session.arena(), "{s}/purge", .{review_path});
}

/// A list loading in place: the Pages list (another page or type), or the table (a page, a
/// filter or a search), its data alone.
fn answer_list(session: *Session, props: *const Approve.Props, tab: Tab) Error!void {
    std.debug.assert(session.wants_json());

    if (tab == .preview) {
        return session.json(.{
            .entries = props.entries,
            .range = props.range,
            .page = props.page,
            .pages = props.pages,
            .page_href = props.page_href,
            .page_options = props.page_options,
            .types = props.types,
        });
    }

    return session.json(.{
        .data = .{
            .address = props.table_address,
            .columns = props.columns,
            .rows = props.rows,
            .filters = props.filters,
            .hidden = props.hidden,
            .search = props.search,
            .add_filters = [_]u8{},
            .empty_text = props.empty_text,
            .total = props.total,
            .range_text = props.range,
            .page = props.page,
            .page_count = props.pages,
            .page_href = props.page_href,
            .page_options = props.page_options,
            .page_sizes = [_]u8{},
            .sort_options = [_]u8{},
            .direction_options = [_]u8{},
            .properties = [_]u8{},
        },
    });
}

/// The review's tabs: the pages to look at first, then every change by kind.
const Tab = enum {
    preview,
    content,
    structure,
    internal,
    code,

    /// The kinds of unit it lists, by the start of their names, as the kept diff filters.
    fn prefixes(tab: Tab) []const u8 {
        std.debug.assert(@backingInt(tab) <= @backingInt(Tab.code));

        return switch (tab) {
            .preview => "[\"record:\"]",
            .content => "[\"record:\",\"term:\"]",
            .structure => "[\"content_type:\",\"taxonomy:\",\"field_group:\"]",
            .internal => "[\"internal:\"]",
            .code => "[\"app:\",\"plugin:\",\"file:\"]",
        };
    }

    fn holds(tab: Tab, prefix: []const u8) bool {
        std.debug.assert(tab != .preview);

        const names = tab.prefixes();
        var quoted: [32]u8 = undefined;
        // Dropped error: a prefix too long for the buffer is no tab's.
        const wanted = std.fmt.bufPrint(&quoted, "\"{s}\"", .{prefix}) catch return false;

        return std.mem.indexOf(u8, names, wanted) != null;
    }

    fn label(tab: Tab) []const u8 {
        std.debug.assert(@backingInt(tab) <= @backingInt(Tab.code));

        return switch (tab) {
            .preview => "Pages",
            .content => "Content",
            .structure => "Structure",
            .internal => "Internal records",
            .code => "Apps & plugins",
        };
    }
};

fn tab_named(name: []const u8) Tab {
    return std.meta.stringToEnum(Tab, name) orelse .preview;
}

/// Every tab with its count (from the counts by kind), its address, and which is open; a
/// tab with nothing in it is left out, the Pages tab always shown.
fn fill_tabs(
    props: *Approve.Props,
    arena: std.mem.Allocator,
    path: []const u8,
    open: Tab,
    groups: []const merge_kept.GroupCount,
    main: Main,
) Error!void {
    std.debug.assert(path.len > 0);

    var tabs: std.ArrayList(Approve.TabsItem) = .empty;

    for ([_]Tab{ .preview, .content, .structure, .internal, .code }) |tab| {
        var count: u32 = 0;

        if (tab == .preview) {
            count = main.count;
        } else for (groups) |group| {
            if (tab.holds(group.prefix)) count += group.count;
        }

        if (tab != .preview and count == 0) {
            continue;
        }

        try tabs.append(arena, .{
            .key = @tagName(tab),
            .label = tab.label(),
            .count = @floatFromInt(count),
            .href = try std.fmt.allocPrint(arena, "{s}?tab={s}", .{ path, @tagName(tab) }),
            .selected = tab == open,
        });

        if (tab == open) {
            props.change_count = @floatFromInt(count);
        }

        // Everything but the pages, behind one tab: its first kind opens it.
        if (tab != .preview) {
            if (props.full_href.len == 0) props.full_href = tabs.items[tabs.items.len - 1].href;

            props.full_count += @floatFromInt(count);
        }
    }

    props.tabs = tabs.items;
    props.tab = @tagName(open);
}

/// Whether a type's records carry a slug, the address of a page of their own: a type with
/// none (a site's settings) has no pages, whatever route takes its handle.
fn has_slug(session: *Session, handle: []const u8) bool {
    std.debug.assert(handle.len > 0);

    const read = session.ctx().call(publr.operations.content_type.Get, .{
        .type = handle,
        // Dropped error: a type that cannot be read has no slug to draw.
    }) catch return false;

    for (read.definition.fields) |field| {
        if (std.mem.eql(u8, field.kind, "slug")) return true;
    }

    return false;
}

/// The groups shown first: content types whose records have pages here, as a JSON list,
/// and how many changes they hold.
const Main = struct {
    handles: []const u8,
    count: u32,
    /// The types whose pages sit at the site's top level (`/about`): its own pages, shown
    /// first, a JSON list.
    first: []const u8 = "",
};

fn main_groups(session: *Session, groups: []const merge_kept.GroupCount) Error!Main {
    std.debug.assert(groups.len <= merge_kept.groups_max);

    const arena = session.arena();
    var handles: std.ArrayList([]const u8) = .empty;
    var first: std.ArrayList([]const u8) = .empty;
    var count: u32 = 0;

    for (groups) |group| {
        // Records only: a term's page, a variant's or a file's is no page of its own here.
        if (!std.mem.eql(u8, group.prefix, "record:") or group.group.len == 0) {
            continue;
        }

        // A type whose records are drawn at an address of their own.
        // Dropped error: a type with no address of its own has no pages.
        const path = session.record_path(group.group, "-") catch null;

        if (path == null or !has_slug(session, group.group)) {
            continue;
        }

        // Records with no page on either side (added, then trashed) are no page to look at.
        if (group.pages == 0) continue;

        try handles.append(arena, group.group);
        count += group.pages;

        if (std.mem.eql(u8, path.?, "/-")) {
            try first.append(arena, group.group);
        }
    }

    // JSON at the edge: the list SQL reads with `json_each`.
    const text = std.json.Stringify.valueAlloc(arena, handles.items, .{}) catch {
        return error.OutOfMemory;
    };

    // JSON at the edge: the kept diff filters by a JSON list in SQL (`json_each`).
    const first_text = std.json.Stringify.valueAlloc(arena, first.items, .{}) catch {
        return error.OutOfMemory;
    };

    return .{
        .handles = if (handles.items.len == 0) "" else text,
        .count = count,
        .first = if (first.items.len == 0) "" else first_text,
    };
}

/// The page of changes drawn (a page of the branch's kept diff), every change counted by tab,
/// and the first one both sides changed that is still to resolve; null when the page already
/// said why it could not.
fn fill_changes(
    review: Review,
    props: *Approve.Props,
    found: merge.Reviewed,
    path: []const u8,
    tab: Tab,
    number: u32,
    size: u32,
) Error!?void {
    std.debug.assert(path.len > 0);
    std.debug.assert(number >= 1);

    const session = review.session;
    const arena = session.arena();
    var entries: std.ArrayList(Entry) = .empty;
    const shown = found.changes;

    // The Pages tab draws each record's page; the other tabs list the changes by name in a
    // table, each read only when it is opened.
    if (tab == .preview) {
        const records = records_of(review, shown) catch |err| {
            try session.fail(err, sessions_page);

            return null;
        };

        approve_pages.add_records(review, &entries, shown, records) catch |err| {
            try session.fail(err, sessions_page);

            return null;
        };
        try group_names(review, entries.items);
        try fill_thumbs(review, entries.items, shown);

        // The home page, drawn by the site's code: first, when the branch changed that code
        // and the list shows the site's own pages (every type, or theirs).
        const listed_type = session.query_param("type") orelse "";

        if (number == 1 and (listed_type.len == 0 or listed_page_level(review, listed_type))) {
            const apps = merge.reviewed_on_branch(session.ctx(), review.branch, .{
                .limit = 1,
                .skip_unchanged = true,
                .prefixes = "[\"app:\"]",
                // Dropped error: the home page shows only when the apps' change reads.
            }) catch null;

            if (apps) |found_apps| if (found_apps.changes.len > 0) {
                const first_group = if (entries.items.len > 0) entries.items[0].group else "Pages";

                const change = found_apps.changes[0].change;

                try approve_pages.add_home(review, &entries, change, first_group);
            };
        }

        home_first(entries.items);
    } else {
        try add_items(review, &entries, shown, found.settled, &.{});
        if (tab == .content) try fill_thumbs(review, entries.items, shown);
        // Pictures for content only: structure, apps and plugins have none.
        props.rows = try rows_of(arena, entries.items, tab == .content, session.base_path());
        props.columns = try columns_of(arena, tab == .content);
    }

    mark_groups(entries.items);
    try fill_counts(review, props, entries.items, found);

    // Counted as filtered: the tab's type and name, every page together.
    const count: u32 = found.matched;
    // Dropped error: a page count that cannot be divided is one page.
    const pages = @max(1, std.math.divCeil(u32, count, size) catch 1);
    const first = (number - 1) * size + 1;
    const asked_type = session.query_param("type") orelse "";
    const asked_search = if (tab == .preview) "" else session.query_param("q") orelse "";
    var href: std.ArrayList(u8) = .empty;

    try href.print(arena, "{s}?tab={s}", .{ path, @tagName(tab) });

    if (asked_type.len > 0) {
        try href.print(arena, "&type={s}", .{try admin.query_value(arena, asked_type)});
    }

    if (asked_search.len > 0) {
        try href.print(arena, "&q={s}", .{try admin.query_value(arena, asked_search)});
    }

    try href.appendSlice(arena, "&page=");

    const page_href = href.items;

    props.comparing = @floatFromInt(found.pending);
    props.total = @floatFromInt(count);
    props.page = @floatFromInt(number);
    props.pages = @floatFromInt(pages);
    props.page_href = page_href;
    const Option = Approve.Page_optionsItem;

    props.page_options = try pager.options_of(Option, arena, page_href, number, pages);
    props.range = if (pages <= 1)
        ""
    else
        try std.fmt.allocPrint(arena, "{d}–{d} / {d}", .{
            first,
            first + @as(u32, @intCast(shown.len)) -| 1,
            count,
        });
    props.entries = entries.items;
}

/// Whether `handle` is a type whose records have pages here, with changes.
fn main_has(main: Main, groups: []const merge_kept.GroupCount, handle: []const u8) bool {
    std.debug.assert(handle.len > 0);

    _ = main;

    for (groups) |group| {
        if (std.mem.eql(u8, group.prefix, "record:") and std.mem.eql(u8, group.group, handle)) {
            return true;
        }
    }

    return false;
}

/// The Pages tab's filter: every type with pages first, then each one, named as its type is
/// and counted; `open` the one chosen, empty for all. The list's count is the chosen one's.
fn fill_types(
    review: Review,
    props: *Approve.Props,
    path: []const u8,
    groups: []const merge_kept.GroupCount,
    main: Main,
    open: []const u8,
) Error!void {
    std.debug.assert(path.len > 0);

    const arena = review.session.arena();
    var types: std.ArrayList(Approve.TypesItem) = .empty;
    const all = try std.fmt.allocPrint(arena, "{s} ({d})", .{
        try review.session.translated("All pages"),
        main.count,
    });

    try types.append(arena, .{
        .label = all,
        .href = try std.fmt.allocPrint(arena, "{s}?tab=preview", .{path}),
        .selected = open.len == 0,
    });

    for (groups) |group| {
        if (!std.mem.eql(u8, group.prefix, "record:")) continue;
        const quoted = try std.fmt.allocPrint(arena, "\"{s}\"", .{group.group});

        if (std.mem.indexOf(u8, main.handles, quoted) == null) continue;

        const name = try type_name(review, group.group);

        try types.append(arena, .{
            .label = try std.fmt.allocPrint(arena, "{s} ({d})", .{ name, group.pages }),
            .href = try std.fmt.allocPrint(arena, "{s}?tab=preview&type={s}", .{
                path,
                try admin.query_value(arena, group.group),
            }),
            .selected = std.mem.eql(u8, open, group.group),
        });

        if (std.mem.eql(u8, open, group.group)) {
            props.change_count = @floatFromInt(group.pages);
        }
    }

    props.types = types.items;
}

/// A taxonomy's name as people see it: its plural, else its name, else its handle.
fn taxonomy_name(review: Review, handle: []const u8) Error![]const u8 {
    std.debug.assert(handle.len > 0);

    const read = review.session.ctx().call(publr.operations.taxonomy.Get, .{
        .taxonomy = handle,
        // Dropped error: a taxonomy no longer there is named by its handle.
    }) catch return handle;

    if (read.definition.plural_name.len > 0) {
        return read.definition.plural_name;
    }

    if (read.definition.name.len > 0) {
        return read.definition.name;
    }

    return handle;
}

/// Whether another record type in the tab goes by the same name.
fn named_twice(
    review: Review,
    groups: []const merge_kept.GroupCount,
    tab: Tab,
    group: merge_kept.GroupCount,
    name: []const u8,
) bool {
    if (!std.mem.eql(u8, group.prefix, "record:")) {
        return false;
    }

    for (groups) |other| {
        if (!tab.holds(other.prefix) or !std.mem.eql(u8, other.prefix, "record:")) continue;
        if (std.mem.eql(u8, other.group, group.group)) continue;

        // Dropped error: a type that cannot be read is not counted as named twice.
        const other_name = type_name(review, other.group) catch continue;

        if (std.mem.eql(u8, other_name, name)) return true;
    }

    return false;
}

/// A content type's name as people see it: its plural, else its name, else its handle.
fn type_name(review: Review, handle: []const u8) Error![]const u8 {
    std.debug.assert(handle.len > 0);

    const read = review.session.ctx().call(publr.operations.content_type.Get, .{
        .type = handle,
        // Dropped error: a type no longer there is named by its handle.
    }) catch return handle;

    if (read.definition.plural_name.len > 0) {
        return read.definition.plural_name;
    }

    if (read.definition.name.len > 0) {
        return read.definition.name;
    }

    return handle;
}

/// Each page's group named as its type is (its plural, else its name), each type read once.
fn group_names(review: Review, entries: []Entry) Error!void {
    std.debug.assert(entries.len <= 1 << 24);

    const arena = review.session.arena();
    var named: std.StringHashMapUnmanaged([]const u8) = .empty;

    for (entries) |*entry| {
        const handle = entry.group;
        const found = try named.getOrPut(arena, handle);

        if (!found.found_existing) {
            const read = review.session.ctx().call(publr.operations.content_type.Get, .{
                .type = handle,
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // A type no longer there: named by its handle.
                else => null,
            };
            const read_definition = if (read) |got| got.definition else null;

            found.value_ptr.* = if (read_definition) |definition|
                if (definition.plural_name.len > 0) definition.plural_name else definition.name
            else
                handle;
        }

        entry.group = found.value_ptr.*;
    }
}

/// A table's filters: its type, one of the groups in its tab (a content type, a taxonomy,
/// apps or plugins), always shown as the CMS's list shows it; the name typed in its search,
/// and what its search form carries along (`tab`, `type`).
fn fill_table(
    review: Review,
    props: *Approve.Props,
    path: []const u8,
    tab: Tab,
    groups: []const merge_kept.GroupCount,
    chosen: []const u8,
    search: []const u8,
) Error!void {
    std.debug.assert(tab != .preview);

    const arena = review.session.arena();
    const base = try std.fmt.allocPrint(arena, "{s}?tab={s}", .{ path, @tagName(tab) });
    const searched = if (search.len > 0)
        try std.fmt.allocPrint(arena, "&q={s}", .{try admin.query_value(arena, search)})
    else
        "";
    var options: std.ArrayList(Approve.OptionsItem) = .empty;
    var chosen_label: []const u8 = try review.session.translated("Any");

    for (groups) |group| {
        if (!tab.holds(group.prefix)) continue;

        const named = if (std.mem.eql(u8, group.prefix, "record:"))
            try type_name(review, group.group)
        else if (std.mem.eql(u8, group.prefix, "term:"))
            try taxonomy_name(review, group.group)
        else if (group.group.len > 0) group.group else group.prefix;
        // Two types of one name told apart by their handles.
        const name = if (named_twice(review, groups, tab, group, named))
            try std.fmt.allocPrint(arena, "{s} · {s}", .{ named, group.group })
        else
            named;
        const selected = std.mem.eql(u8, chosen, group.group);

        if (selected) chosen_label = name;

        try options.append(arena, .{
            .label = try std.fmt.allocPrint(arena, "{s} ({d})", .{ name, group.count }),
            .href = try std.fmt.allocPrint(arena, "{s}&type={s}{s}", .{
                base,
                try admin.query_value(arena, group.group),
                searched,
            }),
            .selected = selected,
        });
    }

    const filters = try arena.alloc(Approve.FiltersItem, 1);
    const only = try arena.alloc(Approve.OperatorsItem, 1);

    only[0] = .{
        .label = "is",
        .href = "",
        .selected = true,
    };
    filters[0] = .{
        .id = "filter-type",
        .name = "type",
        .label = try review.session.translated("Content type"),
        .operator = "is",
        .operator_id = "is",
        .operator_name = "type_operator",
        .operators = only,
        .value = chosen_label,
        .value_kind = "choice",
        .day = "",
        .low = "",
        .high = "",
        .low_name = "",
        .high_name = "",
        .count = "",
        .unit = "",
        .count_name = "",
        .unit_name = "",
        .options = options.items,
        .carried = &.{},
        .remove_href = "",
        .reset_href = try std.fmt.allocPrint(arena, "{s}{s}", .{ base, searched }),
        .searchable = options.items.len > 8,
    };

    var hidden: std.ArrayList(Approve.HiddenItem) = .empty;

    try hidden.append(arena, .{
        .id = "tab",
        .name = "tab",
        .value = @tagName(tab),
    });

    if (chosen.len > 0) {
        try hidden.append(arena, .{
            .id = "type",
            .name = "type",
            .value = chosen,
        });
    }

    props.filters = filters;
    props.table_address = base;
    props.hidden = hidden.items;
    props.search = search;
    props.empty_text = try review.session.translated("Nothing here matches.");
}

/// Whether the type's pages sit at the site's top level (`/about`): the site's own pages.
fn listed_page_level(review: Review, handle: []const u8) bool {
    // Dropped error: a type with no address has no top-level pages.
    const path = review.session.record_path(handle, "-") catch null;

    return if (path) |found| std.mem.eql(u8, found, "/-") else false;
}

/// Each entry's thumbnail, by the change it stands for (its `source` is the change's label).
fn fill_thumbs(review: Review, entries: []Entry, changes: []const Change) Error!void {
    std.debug.assert(entries.len <= changes.len + 1);

    var fields: MediaFields = .empty;

    for (entries) |*entry| {
        for (changes) |change| {
            if (std.mem.eql(u8, change.label, entry.source)) {
                entry.thumb = try thumb_of(review, &fields, change);
                break;
            }
        }
    }
}

/// A blank square, the muted tone, for a row with no picture.
const blank_thumb = "data:image/svg+xml;utf8,<svg xmlns='http://www.w3.org/2000/svg' " ++
    "width='1' height='1'><rect width='1' height='1' fill='%23eceef1'/></svg>";

/// Each record type's first media field, read once a page: where its thumbnail is.
const MediaFields = std.StringHashMapUnmanaged([]const u8);

/// A small picture for a change: a media file's own, or the first file in a record's first
/// media field; empty for anything else. Read in a step of its own: a record can be large,
/// and only the address is kept.
fn thumb_of(review: Review, fields: *MediaFields, change: Change) Error![]const u8 {
    std.debug.assert(change.unit.len > 0);

    if (!std.mem.startsWith(u8, change.unit, "record:")) {
        return "";
    }

    const arena = review.session.arena();
    const id = change.unit["record:".len..];
    const handle = type_of(change.label);
    const ctx = review.session.ctx();
    var step = ctx.scope();
    defer step.end();

    if (std.mem.eql(u8, handle, "media")) {
        return try step.keep(media_thumb(ctx, id));
    }

    const found = try fields.getOrPut(arena, handle);

    if (!found.found_existing) {
        found.value_ptr.* = "";

        const read = ctx.call(publr.operations.content_type.Get, .{
            .type = handle,
            // Dropped error: a type no longer there is named by its handle.
        }) catch null;

        if (read) |got| for (got.definition.fields) |field| {
            if (std.mem.eql(u8, field.kind, "media")) {
                found.value_ptr.* = try arena.dupe(u8, field.name);
                break;
            }
        };
    }

    const field = found.value_ptr.*;

    if (field.len == 0) {
        return "";
    }

    const got = ctx.call(publr.operations.record.Get, .{
        .id = id,
        // Dropped error: a record that cannot be read has no thumbnail; the list stands without it.
    }) catch return "";
    const tree = got.document.tree(ctx.arena()) catch return "";
    const value = switch (tree) {
        .object => |object| object.get(field) orelse return "",
        else => return "",
    };
    const first = switch (value) {
        .string => |text| text,
        .array => |list| if (list.items.len > 0 and list.items[0] == .string)
            list.items[0].string
        else
            return "",
        else => return "",
    };

    return try step.keep(media_thumb(ctx, first));
}

/// A media file's thumbnail address; empty when it is no image, or gone.
fn media_thumb(ctx: *publr.Ctx, id: []const u8) []const u8 {
    std.debug.assert(id.len > 0);

    const got = ctx.call(publr.operations.media.Get, .{
        .id = id,
        // Dropped error: a file that cannot be read has no thumbnail; the list stands without it.
    }) catch return "";
    const file = got.media;

    if (!std.mem.eql(u8, file.family, "image") or file.missing or file.url.len == 0) {
        return "";
    }

    // Dropped error: no room for the address: the row shows the blank square.
    return std.fmt.allocPrint(ctx.arena(), "{s}?w=96&h=96&fit=cover", .{file.url}) catch "";
}

/// The home page first, wherever its group put it.
fn home_first(entries: []Entry) void {
    std.debug.assert(entries.len <= 1 << 24);

    for (entries, 0..) |entry, index| {
        if (index > 0 and std.mem.eql(u8, entry.address, "/")) {
            std.mem.rotate(Entry, entries[0 .. index + 1], index);
            return;
        }
    }
}

/// The table's columns: what changed, what it is, and how.
fn columns_of(arena: std.mem.Allocator, pictures: bool) Error![]const Approve.ColumnsItem {
    const columns = try arena.alloc(Approve.ColumnsItem, 4);

    std.debug.assert(columns.len == 4);

    const ids = [_][]const u8{ "thumb", "name", "type", "change" };
    const labels = [_][]const u8{ "", "Name", "Type", "Change" };

    for (columns, ids, labels) |*column, id, label| {
        column.* = .{
            .id = id,
            .label = label,
            .href = "",
            .active = false,
            .sort = "",
            .@"align" = "",
            .menu = &.{},
        };
    }

    return if (pictures) columns else columns[1..];
}

/// A table row for each change listed: its name opens it in the drawer (`#change-<n>`).
fn rows_of(
    arena: std.mem.Allocator,
    entries: []const Entry,
    pictures: bool,
    base: []const u8,
) Error![]const Approve.RowsItem {
    const rows = try arena.alloc(Approve.RowsItem, entries.len);

    for (entries, rows, 0..) |entry, *row, index| {
        const cells = try arena.alloc(Approve.CellsItem, 4);
        const thumb = try arena.alloc(Approve.ItemsItem, 1);

        // Without a picture, a blank square of the same size: every row one height.
        thumb[0] = .{
            .id = "thumb",
            .label = entry.label,
            .href = "",
            .thumb = if (entry.thumb.len > 0) entry.thumb else blank_thumb,
        };

        cells[3] = cell_of("thumb", "", "", "thumbs", "");
        cells[3].items = thumb;
        // The change itself, opened in the drawer (`#open`): the row says which, whatever page
        // or filter the table has loaded since.
        const in_admin = std.mem.startsWith(u8, entry.detail_href, "/admin");
        const opened = try std.fmt.allocPrint(arena, "{s}{s}#open", .{
            if (in_admin) base else "",
            entry.detail_href,
        });

        cells[0] = cell_of("name", entry.label, opened, "", "");
        cells[1] = cell_of("type", entry.kind, "", "", "");
        const tone = tone_text(entry.change);

        cells[2] = cell_of("change", change_text(entry.change), "", "status", tone);
        std.mem.rotate(Approve.CellsItem, cells, 3);
        row.* = .{
            .id = try std.fmt.allocPrint(arena, "{d}", .{index}),
            .cells = if (pictures) cells else cells[1..],
        };
    }

    return rows;
}

fn cell_of(
    id: []const u8,
    text: []const u8,
    href: []const u8,
    kind: []const u8,
    tone: []const u8,
) Approve.CellsItem {
    return .{
        .id = id,
        .text = text,
        .href = href,
        .kind = kind,
        .tone = tone,
        .extra = "",
        .extra_tone = "",
        .items = &.{},
    };
}

fn change_text(change: []const u8) []const u8 {
    std.debug.assert(change.len > 0);

    if (std.mem.eql(u8, change, "added")) {
        return "New";
    }

    if (std.mem.eql(u8, change, "removed")) {
        return "Removed";
    }

    if (std.mem.eql(u8, change, "conflict")) {
        return "Needs your choice";
    }

    return "Changed";
}

fn tone_text(change: []const u8) []const u8 {
    std.debug.assert(change.len > 0);

    if (std.mem.eql(u8, change, "added")) {
        return "success";
    }

    if (std.mem.eql(u8, change, "removed")) {
        return "error";
    }

    if (std.mem.eql(u8, change, "conflict")) {
        return "warning";
    }

    return "accent";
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
    found: merge.Reviewed,
) Error!void {
    std.debug.assert(found.kinds.len <= shapes.kinds_max);

    _ = entries;

    var unresolved: u32 = 0;
    var first_unresolved: ?Change = null;

    for (found.conflicted) |change| {
        if (!listed(found.settled, change.unit)) {
            unresolved += 1;

            if (first_unresolved == null) {
                first_unresolved = change;
            }
        }
    }

    const arena = review.session.arena();

    props.unresolved = unresolved;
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
    // The reviews said, for the verdict standing; the history of writes is not the review.
    props.timeline = try conversation.timeline(review, .{
        .by = from.made_by,
        .at_ms = from.created_at_ms,
    }, 0);
}

/// What was said about it last, while the branch is still as it was then, as the band under
/// the header says it (who, when, what they wrote); and its newest write, which the page
/// watches for the next change.
fn fill_standing(review: Review, props: *Approve.Props, made_ms: i64) Error!void {
    std.debug.assert(made_ms >= 0);

    const session = review.session;
    const said = session.ctx().call(calls.Status, .{
        .branch = review.branch,
        // Dropped error: the verdict and newest write show only when they read.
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

/// The records among `changes`: each one's status and slug read here in the branch, by SQL,
/// so a page of them costs the same at any size. A record whose page is only in the base (the
/// branch removed it, or took its page down) is read there part by part, in a scope of its
/// own. One that cannot be read fails them all: the caller says why.
fn records_of(review: Review, changes: []const Change) ![]const Record {
    std.debug.assert(review.branch.len > 0);

    const arena = review.session.arena();
    var found: std.ArrayList(Record) = .empty;

    for (changes) |change| {
        if (change.unchanged or !std.mem.startsWith(u8, change.unit, "record:")) {
            continue;
        }

        const here = try row_here(review, arena, change.unit["record:".len..]);
        const changed = std.mem.eql(u8, change.change, "changed");

        if (here) |row| if (row.slug.len > 0) {
            try found.append(arena, .{
                .unit = change.unit,
                .trashed = changed and std.mem.eql(u8, row.status, "trashed"),
                .slug = row.slug,
            });
            continue;
        };

        var step = review.session.ctx().scope();
        defer step.end();

        const parts = (try review.inspect(change.unit)).parts;
        const slug = slug_of(parts);

        try found.append(arena, .{
            .unit = change.unit,
            .trashed = changed and trashed_there(parts),
            .slug = if (slug) |text| try step.keep(text) else null,
        });
    }

    return found.items;
}

/// A record's status and live slug in the branch (`merge_kept.page_record`); null when the
/// branch has no such record, an empty slug when it has no live one.
fn row_here(review: Review, arena: std.mem.Allocator, id: []const u8) !?merge_kept.PageRecord {
    std.debug.assert(id.len > 0);
    std.debug.assert(review.branch.len > 0);

    return merge_kept.page_record(publr.Host.database(review.session.ctx()), arena, id);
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
            .thumb = "",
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
pub fn described_of(arena: std.mem.Allocator, change: Change) Error!Described {
    return describe(arena, change);
}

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
