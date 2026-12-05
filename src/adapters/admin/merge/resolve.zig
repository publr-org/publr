//! The resolver at `/admin/merge/<branch>/resolve`: one change made on both sides at a
//! time, the branch's version beside this copy's, every field of it with what each side
//! added and removed marked, and a choice for each field both changed: the branch's, this
//! copy's, or a value of the person's own. Resolving keeps the choices and moves on to the
//! next change still to settle; Next and Previous move without keeping anything.
const std = @import("std");
const publr = @import("../../../publr/root.zig");
const calls = @import("../../../operations/merge.zig");
const shapes = @import("../../../publr/operations/merge.zig");
const remotes = @import("../../../operations/branch.zig");
const merge_admin = @import("../merge.zig");
const settling = @import("../../../server/merge/settling.zig");
const values = @import("values.zig");
const chips = @import("chips.zig");
const nav = @import("nav.zig");
const change_page = @import("change.zig");
const merge = @import("../../../server/merge/operations.zig");

const admin = publr.Host.admin_pages;
const Request = publr.Host.Request;
const Response = publr.Host.Response;
const Context = publr.Host.Context;
const Error = publr.Host.HttpError;
const Session = admin.Page;
const Page = publr.views.all.MergeResolve;
const Change = shapes.Change;

pub fn tone_of(change: []const u8) @FieldType(publr.views.all.MergeReview.RowsItem, "tone") {
    std.debug.assert(change.len <= 1 << 24);

    if (std.mem.eql(u8, change, "added")) {
        return .success;
    }

    if (std.mem.eql(u8, change, "changed")) {
        return .info;
    }

    if (std.mem.eql(u8, change, "removed")) {
        return .@"error";
    }

    return .neutral;
}

pub fn href_of(arena: std.mem.Allocator, branch: []const u8, unit: []const u8) Error![]const u8 {
    std.debug.assert(branch.len > 0 and unit.len > 0);

    return std.fmt.allocPrint(
        arena,
        merge_admin.prefix ++ "/{s}/resolve?unit={s}",
        .{ branch, unit },
    );
}

/// The resolver at `unit`, still going back to approving when it came from there.
fn kept_href(
    arena: std.mem.Allocator,
    branch: []const u8,
    unit: []const u8,
    back_to: []const u8,
) ![]const u8 {
    std.debug.assert(branch.len > 0 and unit.len > 0);
    std.debug.assert(back_to.len == 0 or std.mem.eql(u8, back_to, "approve"));

    const href = try href_of(arena, branch, unit);

    return if (back_to.len == 0) href else std.fmt.allocPrint(arena, "{s}&from=approve", .{href});
}

/// Where resolving ends: approving what an agent did when it came from there, else the review.
fn done_href(arena: std.mem.Allocator, branch: []const u8, back_to: []const u8) ![]const u8 {
    std.debug.assert(branch.len > 0);
    std.debug.assert(back_to.len == 0 or std.mem.eql(u8, back_to, "approve"));

    return std.fmt.allocPrint(arena, merge_admin.prefix ++ "/{s}{s}", .{
        branch,
        if (back_to.len == 0) "" else "/approve",
    });
}

/// The bar's filled share as CSS.
pub fn width_of(arena: std.mem.Allocator, done: u32, total: u32) Error![]const u8 {
    std.debug.assert(done <= total);

    const percent = if (total == 0) 100 else done * 100 / total;

    return std.fmt.allocPrint(arena, "{d}%", .{percent});
}

/// The changes made on both sides, in the review's order.
fn conflicting(arena: std.mem.Allocator, changes: []const Change) Error![]const []const u8 {
    std.debug.assert(changes.len <= 1 << 24);

    var found: std.ArrayList([]const u8) = .empty;

    for (changes) |change| {
        if (!change.unchanged and change.conflicts.len > 0) {
            try found.append(arena, change.unit);
        }
    }

    return found.items;
}

fn position_of(list: []const []const u8, unit: []const u8) ?u32 {
    std.debug.assert(list.len <= 1 << 24);

    for (list, 0..) |entry, index| {
        if (std.mem.eql(u8, entry, unit)) {
            return @intCast(index);
        }
    }

    return null;
}

fn listed(list: []const []const u8, unit: []const u8) bool {
    return position_of(list, unit) != null;
}

/// The next change still to settle after `from`, looping round; null when none is.
fn next_unsettled(units: []const []const u8, settled: []const []const u8, from: u32) ?u32 {
    std.debug.assert(units.len <= 1 << 24);

    var step: u32 = 1;

    while (step <= units.len) : (step += 1) {
        const index: u32 = @intCast((from + step) % units.len);

        if (!listed(settled, units[index])) {
            return index;
        }
    }

    return null;
}

/// How far resolving is: the units settled of all, and this one's fields chosen of those
/// both sides changed.
fn fill_progress(
    arena: std.mem.Allocator,
    props: *Page.Props,
    rows: []const values.Row,
    done: u32,
    total: u32,
) Error!void {
    std.debug.assert(done <= total);

    var conflicts: u32 = 0;
    var chosen: u32 = 0;

    for (rows) |row| {
        conflicts += @intFromBool(row.index.len > 0);
        chosen += @intFromBool(row.index.len > 0 and row.take.len > 0);
    }

    props.progress = try std.fmt.allocPrint(arena, "Resolved {d} / {d}", .{ done, total });
    props.width = try width_of(arena, done, total);
    props.done = done;
    props.total = total;
    props.complete = chosen == conflicts;
    props.button = try button_of(arena, conflicts - chosen);
    props.conflicts = conflicts;
    props.quiet = @as(u32, @intCast(rows.len)) - conflicts;
}

/// The list beside the resolver: the page of conflicting changes with `unit` among them.
fn fill_list(
    session: *Session,
    props: *Page.Props,
    found: merge.Reviewed,
    unit: []const u8,
    back_to: []const u8,
) Error!void {
    std.debug.assert(unit.len > 0);

    const arena = session.arena();
    const branch = found.branch.name;
    const listed_page = try nav.page_of(
        arena,
        branch,
        found.changes,
        found.settled,
        unit,
        .conflicts,
        change_page.list_after(session),
        merge.page_max,
    );

    props.groups = try nav.into(@FieldType(Page.Props, "groups"), arena, listed_page.groups);
    try change_page.fill_pager(
        Page.Props,
        props,
        arena,
        try kept_href(arena, branch, unit, back_to),
        listed_page,
    );
}

pub fn show(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .GET or request.method() == .HEAD);

    const session = try admin.require(request, response, ctx) orelse return;
    const branch = request.param("branch") orelse "";
    const found = try merge_admin.reviewed(session, response, branch) orelse return;
    const arena = session.arena();
    const units = try conflicting(arena, found.changes);
    const back_to = if (std.mem.eql(u8, session.query_param("from") orelse "", "approve"))
        "approve"
    else
        "";
    const review_href = try done_href(arena, branch, back_to);

    if (units.len == 0) {
        return response.redirect(.see_other, review_href);
    }

    const asked = session.query_param("unit") orelse "";
    const at = position_of(units, asked) orelse
        next_unsettled(units, found.settled, @intCast(units.len - 1)) orelse 0;
    const unit = units[at];
    const inspected = session.ctx().call(calls.Inspect, .{
        .branch = branch,
        .unit = unit,
    }) catch |err| return session.fail(err, review_href);
    const previous = units[(at + units.len - 1) % units.len];
    const next = units[(at + 1) % units.len];
    const done: u32 = @intCast(found.settled.len);
    const total: u32 = @intCast(units.len);
    const rows = try values.rows_of(
        arena,
        session.kinds(),
        inspected.inspected.parts,
        inspected.choices,
    );
    const pair = try merge_admin.copies_of(session, branch, found.into) orelse return;
    var props = std.mem.zeroInit(Page.Props, .{});

    chips.fill(Page.Props, &props, pair.from, pair.into);
    props.branch = branch;
    props.window_title = try std.fmt.allocPrint(
        arena,
        "Merge {s} into {s}",
        .{ pair.from.title, pair.into.title },
    );
    const label = inspected.inspected.label;
    const dot = std.mem.indexOf(u8, label, " · ");

    props.type_label = if (dot) |at_dot| label[0..at_dot] else try kind_label(arena, unit);
    props.title = if (dot) |at_dot| label[at_dot + " · ".len ..] else label;
    props.unit = unit;
    props.back_to = back_to;
    try fill_progress(arena, &props, rows, done, total);
    props.previous_href = try kept_href(arena, branch, previous, back_to);
    props.next_href = try kept_href(arena, branch, next, back_to);
    props.close_href = "/admin/settings/branches";
    props.rows = rows;
    try fill_list(session, &props, found, unit, back_to);

    try session.screen(
        .ok,
        Page,
        props,
        .{
            .settings_path = "/admin/settings/branches",
        },
    );
}

/// What kind of thing a unit is, as people say it: `content_type:post` is a content type.
pub fn kind_label(arena: std.mem.Allocator, unit: []const u8) Error![]const u8 {
    std.debug.assert(unit.len <= 1 << 24);

    const colon = std.mem.indexOfScalar(u8, unit, ':') orelse return "";
    const kind = try arena.dupe(u8, unit[0..colon]);

    for (kind) |*char| {
        if (char.* == '_') {
            char.* = ' ';
        }
    }

    return kind;
}

/// The resolve button's words: how many fields are still to choose.
fn button_of(arena: std.mem.Allocator, left: u32) Error![]const u8 {
    std.debug.assert(left <= std.math.maxInt(u32));

    if (left == 0) {
        return "Confirm Resolve";
    }

    return std.fmt.allocPrint(arena, "Confirm Resolve ({d} {s})", .{
        left,
        if (left == 1) "conflict" else "conflicts",
    });
}

/// The choices posted for the change kept, then on to the next change still to settle, or
/// back to the review (or to approving, when it was opened from there) once none is.
pub fn settle(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .POST);
    const post = try admin.accept(request, response, ctx, "/admin/settings/branches") orelse return;
    const session = post.page;
    const arena = session.arena();
    const branch = request.param("branch") orelse "";
    const pairs = post.form.pairs;
    const unit = pair_value(pairs, "unit") orelse "";
    const asked_back = pair_value(pairs, "back_to") orelse "";
    const back_to = if (std.mem.eql(u8, asked_back, "approve")) "approve" else "";
    const back = try kept_href(arena, branch, if (unit.len > 0) unit else "-", back_to);

    _ = session.ctx().call(calls.Settle, .{
        .branch = branch,
        .unit = unit,
        .choices = try choices_of(arena, pairs),
    }) catch |err| return session.fail(err, back);

    const found = try merge_admin.reviewed(session, response, branch) orelse return;
    const units = try conflicting(arena, found.changes);
    const at = position_of(units, unit) orelse 0;
    const review_href = try done_href(arena, branch, back_to);
    const after = if (units.len == 0) null else next_unsettled(units, found.settled, at);
    const target = if (after) |index|
        try kept_href(arena, branch, units[index], back_to)
    else
        review_href;

    try response.redirect(.see_other, target);
}

fn pair_value(pairs: anytype, name: []const u8) ?[]const u8 {
    std.debug.assert(name.len <= 1 << 24);

    for (pairs) |pair| {
        if (std.mem.eql(u8, pair.name, name)) {
            return pair.value;
        }
    }

    return null;
}

/// One choice per numbered part: `part_<n>` names it, `take_<n>` is the choice; a value of
/// the person's own posts a text (`text_<n>`) or a list's items in order (`item_<n>`, each
/// JSON).
fn choices_of(arena: std.mem.Allocator, pairs: anytype) Error![]const settling.Choice {
    var found: std.ArrayList(settling.Choice) = .empty;

    std.debug.assert(pairs.len <= 1 << 16);

    for (pairs) |pair| {
        if (!std.mem.startsWith(u8, pair.name, "take_") or pair.value.len == 0) {
            continue;
        }

        const index = pair.name["take_".len..];
        const part = numbered(arena, pairs, "part_", index) orelse continue;
        const own = std.mem.eql(u8, pair.value, "values");

        try found.append(arena, .{
            .part = part,
            .take = pair.value,
            .values = if (own) try own_values(arena, pairs, index) else "",
        });
    }

    return found.items;
}

fn numbered(
    arena: std.mem.Allocator,
    pairs: anytype,
    comptime name: []const u8,
    index: []const u8,
) ?[]const u8 {
    const wanted = std.fmt.allocPrint(arena, name ++ "{s}", .{index}) catch return null;

    return pair_value(pairs, wanted);
}

fn own_values(arena: std.mem.Allocator, pairs: anytype, index: []const u8) Error![]const u8 {
    std.debug.assert(index.len <= 1 << 24);

    if (numbered(arena, pairs, "text_", index)) |text| {
        const quoted = try std.json.Stringify.valueAlloc(arena, text, .{});

        return std.fmt.allocPrint(arena, "[{s}]", .{quoted});
    }

    const wanted = try std.fmt.allocPrint(arena, "item_{s}", .{index});
    var items: std.ArrayList(u8) = .empty;

    try items.append(arena, '[');

    for (pairs) |pair| {
        if (!std.mem.eql(u8, pair.name, wanted)) {
            continue;
        }

        if (items.items.len > 1) {
            try items.append(arena, ',');
        }

        try items.appendSlice(arena, pair.value);
    }

    try items.append(arena, ']');

    return items.items;
}
