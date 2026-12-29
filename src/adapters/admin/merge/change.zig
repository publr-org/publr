//! One change the merge applies without asking, at `/admin/merge/<branch>/change?unit=…`:
//! opened from the merge's list, the branch's version beside this copy's, field by field,
//! with what changed marked. Nothing is chosen here: a change made on both sides opens in
//! the resolver until it is resolved, then here, with Resolve again.
const std = @import("std");
const publr = @import("../../../publr/root.zig");
const shapes = @import("../../../publr/operations/merge.zig");
const calls = @import("../../../operations/merge.zig");
const merge_admin = @import("../merge.zig");
const settling = @import("../../../server/merge/settling.zig");
const values = @import("values.zig");
const resolve = @import("resolve.zig");
const chips = @import("chips.zig");
const nav = @import("nav.zig");
const approve_detail = @import("approve_detail.zig");
const merge = @import("../../../server/merge/operations.zig");

const admin = publr.Host.admin_pages;
const Request = publr.Host.Request;
const Response = publr.Host.Response;
const Context = publr.Host.Context;
const Error = publr.Host.HttpError;
const Page = publr.views.all.MergeChange;

pub fn href_of(arena: std.mem.Allocator, branch: []const u8, unit: []const u8) Error![]const u8 {
    std.debug.assert(branch.len > 0 and unit.len > 0);

    return std.fmt.allocPrint(
        arena,
        merge_admin.prefix ++ "/{s}/change?unit={s}",
        .{ branch, unit },
    );
}

/// The change to `unit` among `changes`; null when the merge does not change it.
fn change_of(changes: []const shapes.Change, unit: []const u8) ?shapes.Change {
    std.debug.assert(changes.len <= 1 << 24);

    for (changes) |change| {
        if (std.mem.eql(u8, change.unit, unit)) {
            return change;
        }
    }

    return null;
}

pub fn show(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .GET or request.method() == .HEAD);

    const session = try admin.require(request, response, ctx) orelse return;
    const branch = request.param("branch") orelse "";

    // Opened from approving what an agent did: read in the branch, read only.
    if (std.mem.eql(u8, session.query_param("view") orelse "", "approve")) {
        return approve_detail.on_branch(session, branch);
    }

    const unit = session.query_param("unit") orelse "";
    const found = try merge_admin.reviewed(session, response, ctx, branch, .{
        .limit = 1,
        .only = if (unit.len == 0) "-" else unit,
    }) orelse return;
    const arena = session.arena();
    const review_href = try std.fmt.allocPrint(arena, merge_admin.prefix ++ "/{s}", .{branch});
    const change = change_of(found.changes, unit) orelse {
        return response.redirect(.see_other, review_href);
    };
    const conflict = change.conflicts.len > 0;
    const resolve_href = try resolve.href_of(arena, branch, unit);

    // Still to resolve: the resolver. Once resolved, compared here, with Resolve again.
    if (conflict and !listed(found.settled, unit)) {
        return response.redirect(.see_other, resolve_href);
    }

    const inspected = session.ctx().call(calls.Inspect, .{
        .branch = branch,
        .unit = unit,
    }) catch |err| return session.fail(err, review_href);
    const rows = try values.rows_of(
        arena,
        session.kinds(),
        inspected.inspected.parts,
        inspected.choices,
    );

    const pair = try merge_admin.copies_of(session, branch, found.into) orelse return;
    const label = inspected.inspected.label;
    const dot = std.mem.indexOf(u8, label, " · ");
    var props = std.mem.zeroInit(Page.Props, .{});

    chips.fill(Page.Props, &props, pair.from, pair.into);
    props.close_label = try merge_admin.close_label_of(arena, pair.from);
    props.branch = branch;
    props.window_title = try std.fmt.allocPrint(
        arena,
        "Merge {s} into {s}",
        .{ pair.from.title, pair.into.title },
    );
    props.type_label = if (dot) |at| label[0..at] else try resolve.kind_label(arena, unit);
    props.title = if (dot) |at| label[at + " · ".len ..] else label;
    props.review_href = review_href;
    props.resolve_href = if (conflict) resolve_href else "";
    props.close_href = "/admin/build";
    props.rows = try copy_as(@FieldType(Page.Props, "rows"), arena, try chosen(arena, rows));
    const listed_page = try nav.page_of(
        arena,
        branch,
        found.changes,
        found.settled,
        unit,
        .everything,
        list_after(session),
        merge.page_max,
    );
    const here = try href_of(arena, branch, unit);

    props.groups = try nav.into(@FieldType(Page.Props, "groups"), arena, listed_page.groups);
    try fill_pager(Page.Props, &props, arena, here, listed_page);

    try session.screen(
        .ok,
        Page,
        props,
        .{},
    );
}

/// Which page of the list beside it a page draws: `?first=1` the first, `?after=<unit>`
/// the one past it; neither, the one holding the change open.
pub fn list_after(session: *const admin.Page) ?[]const u8 {
    if (std.mem.eql(u8, session.query_param("first") orelse "", "1")) {
        return "";
    }

    return session.query_param("after");
}

/// The list's page counted, and the way to the first and the next, `here` (the page as it
/// is, the change open kept) with which page of the list.
pub fn fill_pager(
    comptime Props: type,
    props: *Props,
    arena: std.mem.Allocator,
    here: []const u8,
    listed_page: nav.Page,
) Error!void {
    std.debug.assert(listed_page.start <= listed_page.end and listed_page.end <= listed_page.count);
    std.debug.assert(std.mem.indexOfScalar(u8, here, '?') != null);

    props.list_count = @floatFromInt(listed_page.count);
    props.list_from = @floatFromInt(
        if (listed_page.end == listed_page.start) listed_page.start else listed_page.start + 1,
    );
    props.list_to = @floatFromInt(listed_page.end);
    props.list_first_href = if (listed_page.start == 0) "" else try std.fmt.allocPrint(
        arena,
        "{s}&first=1",
        .{here},
    );
    props.list_next_href = if (listed_page.next.len == 0)
        ""
    else
        try std.fmt.allocPrint(
            arena,
            "{s}&after={s}",
            .{ here, try admin.query_value(arena, listed_page.next) },
        );
}

/// A field both changed shows the side chosen for it as the side it comes from; a value of
/// one's own is said so.
pub fn chosen(arena: std.mem.Allocator, rows: []const values.Row) ![]const values.Row {
    std.debug.assert(rows.len <= 1 << 24);

    const copies = try arena.dupe(values.Row, rows);

    for (copies) |*row| {
        if (row.take.len == 0) {
            continue;
        }

        const take = row.take;

        row.state = take;
        row.theirs_note = if (std.mem.eql(u8, take, "theirs")) "From the session" else "";
        row.ours_note = if (std.mem.eql(u8, take, "ours")) "Kept here" else "";

        if (std.mem.eql(u8, take, "values")) {
            row.theirs_note = "Your own value";
        }
    }

    return copies;
}

fn listed(list: []const []const u8, text: []const u8) bool {
    std.debug.assert(list.len <= 1 << 24);

    for (list) |entry| {
        if (std.mem.eql(u8, entry, text)) {
            return true;
        }
    }

    return false;
}

/// The resolver's rows as this page's own types (each page declares its own), copied by the
/// fields this page has.
pub fn copy_as(comptime Target: type, arena: std.mem.Allocator, source: anytype) !Target {
    const info = @typeInfo(Target);
    const of_structs = info == .pointer and info.pointer.size == .slice and
        @typeInfo(info.pointer.child) == .@"struct";

    if (of_structs) {
        const made = try arena.alloc(info.pointer.child, source.len);

        for (source, made) |item, *copy| {
            copy.* = try copy_as(info.pointer.child, arena, item);
        }

        return made;
    }

    if (info == .@"struct") {
        var made: Target = undefined;

        inline for (
            info.@"struct".field_names,
            info.@"struct".field_types,
        ) |field_name, FieldType| {
            @field(made, field_name) = try copy_as(FieldType, arena, @field(source, field_name));
        }

        return made;
    }

    if (info == .@"enum") {
        return std.meta.stringToEnum(Target, @tagName(source)) orelse unreachable;
    }

    return source;
}
