//! The merge review at `/admin/merge/<branch>`, in the copy merged into: opened from a
//! session in Build wherever you are, it switches you to the branch's
//! base first. Every change grouped, in unless left out; a change made here too, differently,
//! is settled in the resolver (`resolve.zig`) first, and the review shows how many are.
//! Accepting checks again: anything unsettled, or changed since, goes back to the resolver.
const std = @import("std");
const publr = @import("../../publr/root.zig");
const calls = @import("../../operations/merge.zig");
const plugin_routes = @import("../../server/plugin_routes.zig");
const sessions = @import("merge/sessions.zig");
const shapes = @import("../../publr/operations/merge.zig");
const remotes = @import("../../operations/branch.zig");
const merge = @import("../../server/merge/operations.zig");
const settling = @import("../../server/merge/settling.zig");
const resolve = @import("merge/resolve.zig");
const change_page = @import("merge/change.zig");
const chips = @import("merge/chips.zig");
const nav = @import("merge/nav.zig");
const pulled = @import("../../server/merge/pulled.zig");

const admin = publr.Host.admin_pages;
const Request = publr.Host.Request;
const Response = publr.Host.Response;
const Context = publr.Host.Context;
const Error = publr.Host.HttpError;
const Session = admin.Page;
const Page = publr.views.all.MergeReview;
const Change = shapes.Change;

pub const prefix = "/admin/merge";
/// Where a session is left for, or a refusal said: Build, which lists the sessions.
const sessions_page = "/admin/build";

/// Its pages, answered as the admin's own, and Build › Sessions.
pub const routes_count: u32 = routes.len + 1;

pub fn register(router: anytype) void {
    const before = router.routes_len;

    router.get(sessions.path, &sessions.show);

    inline for (routes) |one| {
        const handle = &plugin_routes.public.Adapted(one.handler.?).handle;

        switch (one.method) {
            .get => router.get(one.path, handle),
            .post => router.post(one.path, handle),
        }
    }

    std.debug.assert(router.routes_len == before + routes_count);
}

const routes = [_]publr.Host.Route{
    .{
        .path = prefix ++ "/:branch",
        .handler = &review,
    },
    .{
        .path = prefix ++ "/:branch/approve",
        .handler = &@import("merge/approve.zig").show,
    },
    .{
        .method = .post,
        .path = prefix ++ "/:branch/discard",
        .handler = &discard,
    },
    .{
        .path = prefix ++ "/:branch/publish",
        .handler = &publish_page,
    },
    .{
        .method = .post,
        .path = prefix ++ "/:branch/mark",
        .handler = &@import("merge/approve.zig").mark,
    },
    .{
        .method = .post,
        .path = prefix ++ "/:branch/purge",
        .handler = &@import("merge/approve_trashed.zig").purge,
    },
    .{
        .method = .post,
        .path = prefix ++ "/:branch",
        .handler = &accept,
    },
    .{
        .path = prefix ++ "/:branch/resolve",
        .handler = &resolve.show,
    },
    .{
        .method = .post,
        .path = prefix ++ "/:branch/resolve",
        .handler = &resolve.settle,
    },
    .{
        .path = prefix ++ "/:branch/change",
        .handler = &change_page.show,
    },
};

/// Approve: merged whole and closed by the review's own form; Discard: the branch and its
/// work deleted, asked first on the page.
/// Publishing what an agent did, or discarding it (`?discard=1`), asked once more in the copy
/// it merges into: the review is in the branch, what changes this copy is done here.
fn publish_page(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .GET or request.method() == .HEAD);

    const session = try admin.require(request, response, ctx) orelse return;
    const branch = request.param("branch") orelse "";
    const found = try reviewed(session, response, ctx, branch, .{
        .limit = 1,
    }) orelse return;
    const arena = session.arena();
    const pair = try copies_of(session, branch, found.into) orelse return;
    const discarding = std.mem.eql(u8, session.query_param("discard") orelse "", "1");

    try session.screen(.ok, publr.views.all.MergePublish, .{
        .title = pair.from.title,
        .into_label = pair.into.title,
        .discard = discarding,
        .action = if (discarding)
            try std.fmt.allocPrint(arena, prefix ++ "/{s}/discard", .{branch})
        else
            try std.fmt.allocPrint(arena, prefix ++ "/{s}", .{branch}),
        .back_href = try std.fmt.allocPrint(arena, prefix ++ "/{s}/approve", .{branch}),
        .warnings = if (discarding)
            &.{}
        else
            try warned(publr.views.all.MergePublish.Props, session, branch, found.plugins) orelse
                return,
    }, .{});
}

/// The plugins merging `branch` here leaves without their module, as `Props.warnings` lists
/// them (`plugins`: every plugin the branch changes); null once a failure is shown.
fn warned(
    comptime Props: type,
    session: *Session,
    branch: []const u8,
    plugins: []const Change,
) Error!?@FieldType(Props, "warnings") {
    std.debug.assert(branch.len > 0);

    const Item = std.meta.Elem(@FieldType(Props, "warnings"));

    return merge.notices_of(Item, session.ctx(), branch, "", plugins) catch |err| {
        try session.fail(err, sessions_page);

        return null;
    };
}

fn discard(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .POST);

    const post = try admin.accept(request, response, ctx, sessions_page) orelse return;
    const session = post.page;
    const branch = request.param("branch") orelse "";

    _ = session.ctx().call(remotes.Delete, .{
        .name = branch,
    }) catch |err| return session.fail(err, sessions_page);

    try response.redirect(.see_other, "/admin");
}

/// The merge: straight to the resolver while a record changed on both sides is unresolved,
/// else everything the merge applies, with Merge.
fn review(request: *Request, response: *Response, ctx: *Context) Error!void {
    std.debug.assert(request.method() == .GET or request.method() == .HEAD);

    const session = try admin.require(request, response, ctx) orelse return;
    const branch = request.param("branch") orelse "";
    const after = session.query_param("after") orelse "";
    const found = try reviewed(session, response, ctx, branch, .{
        .after = after,
        .limit = merge.page_max,
    }) orelse return;
    const arena = session.arena();
    const rows = try rows_of(arena, branch, found.changes);
    const totals = merge.totals_of(found);

    if (totals.conflicts > found.settled.len) {
        const resolver = try std.fmt.allocPrint(arena, prefix ++ "/{s}/resolve", .{branch});

        return response.redirect(.see_other, resolver);
    }

    const pair = try copies_of(session, branch, found.into) orelse return;
    var props = std.mem.zeroInit(Page.Props, .{});
    // Every change counted where the diff is kept, a page of them drawn: past the unit
    // `after`, where `at` (carried by the links) says it starts.
    // Dropped error: a start that is not a number is the first.
    const start = std.fmt.parseInt(u32, session.query_param("at") orelse "0", 10) catch 0;
    const shown = rows.items;
    const end: u32 = start + @as(u32, @intCast(shown.len));
    const count: u32 = totals.changes;
    const path = try std.fmt.allocPrint(arena, prefix ++ "/{s}", .{branch});

    chips.fill(Page.Props, &props, pair.from, pair.into);
    props.warnings = try warned(Page.Props, session, branch, found.plugins) orelse return;
    props.close_label = try close_label_of(arena, pair.from);
    props.branch = found.branch.name;
    props.title = try std.fmt.allocPrint(arena, "Merge {s} into {s}", .{
        pair.from.title,
        pair.into.title,
    });
    props.rows = shown;
    props.groups = try nav.into(
        @FieldType(Page.Props, "groups"),
        arena,
        try nav.groups_of(
            arena,
            branch,
            found.changes,
            found.settled,
            "",
            .everything,
        ),
    );
    props.change_count = @floatFromInt(count);
    props.shown_from = @floatFromInt(if (shown.len == 0) start else start + 1);
    props.shown_to = @floatFromInt(end);
    props.first_href = if (after.len == 0) "" else path;
    props.next_href = if (found.next.len > 0)
        try std.fmt.allocPrint(
            arena,
            "{s}?after={s}&at={d}",
            .{ path, try admin.query_value(arena, found.next), end },
        )
    else
        "";
    props.summary = if (totals.conflicts == 0)
        try std.fmt.allocPrint(arena, "{d} {s}", .{ count, noun_of(count) })
    else
        try std.fmt.allocPrint(arena, "{d} {s}, {d} resolved", .{
            count,
            noun_of(count),
            totals.conflicts,
        });

    try session.screen(
        .ok,
        Page,
        props,
        .{},
    );
}

/// Where the page past the unit `after` starts: the row after it, or the first when it is
/// no longer listed.
fn start_after(rows: []const Page.RowsItem, after: []const u8) u32 {
    std.debug.assert(rows.len <= 1 << 24);

    if (after.len == 0) {
        return 0;
    }

    for (rows, 0..) |row, index| {
        if (std.mem.eql(u8, row.unit, after)) {
            return @intCast(index + 1);
        }
    }

    return 0;
}

/// The changes `shown` lists, in its order.
fn changes_of(
    arena: std.mem.Allocator,
    changes: []const Change,
    shown: []const Page.RowsItem,
) Error![]const Change {
    std.debug.assert(changes.len <= 1 << 24);

    const found = try arena.alloc(Change, shown.len);
    var count: usize = 0;

    for (shown) |row| for (changes) |change| {
        if (!std.mem.eql(u8, change.unit, row.unit)) {
            continue;
        }

        found[count] = change;
        count += 1;
        break;
    };

    return found[0..count];
}

fn noun_of(count: u64) []const u8 {
    return if (count == 1) "change" else "changes";
}

/// A branch is offered closing once merged: `Close AAA after merging`. An environment
/// stays; the live site pulled into a copy goes by itself once all of it is in.
pub fn close_label_of(arena: std.mem.Allocator, from: remotes.Entry) Error![]const u8 {
    if (from.kind != .branch or from.live) {
        return "";
    }

    return std.fmt.allocPrint(arena, "Close {s} after merging", .{from.title});
}

pub const Pair = struct {
    from: remotes.Entry,
    into: remotes.Entry,
};

/// The branch and the copy it merges into, as the branches list has them; null when the
/// answer is already sent (failed).
pub fn copies_of(session: *Session, branch: []const u8, into: []const u8) Error!?Pair {
    std.debug.assert(branch.len > 0);

    const from = session.ctx().call(remotes.Locate, .{
        .name = branch,
    }) catch |err| {
        try session.fail(err, sessions_page);

        return null;
    };
    const target = session.ctx().call(remotes.Locate, .{
        .name = into,
    }) catch |err| {
        try session.fail(err, sessions_page);

        return null;
    };

    // The live site pulled into a copy merges into the copy itself.
    var into_entry = target.entry;

    if (std.mem.eql(u8, from.entry.name, pulled.name) and from.entry.live) {
        into_entry.title = "This copy";
    }

    return .{
        .from = from.entry,
        .into = into_entry,
    };
}

/// A page of the review (`page`: one unit, or past one), every change counted, or null when
/// the answer is already sent: switched to the branch's base when this copy is not it, or
/// failed.
pub fn reviewed(
    session: *Session,
    response: *Response,
    ctx: *Context,
    branch: []const u8,
    page: merge.Page,
) Error!?merge.Reviewed {
    const found = merge.reviewed(session.ctx(), branch, "", page) catch |err| {
        if (err == error.Failed and is_elsewhere(session)) {
            try switch_to_base(session, response, ctx, branch);

            return null;
        }

        try session.fail(err, sessions_page);

        return null;
    };

    return found;
}

fn is_elsewhere(session: *const Session) bool {
    return std.mem.eql(u8, session.ctx().failure(), "Elsewhere");
}

/// To the branch's base, signed in, at this same review.
fn switch_to_base(
    session: *Session,
    response: *Response,
    ctx: *Context,
    branch: []const u8,
) Error!void {
    std.debug.assert(branch.len > 0);

    const located = session.ctx().call(
        remotes.Locate,
        .{
            .name = branch,
        },
    ) catch |err| {
        return session.fail(err, sessions_page);
    };
    const path = try std.fmt.allocPrint(session.arena(), prefix ++ "/{s}", .{located.entry.name});
    const answer = session.ctx().call(remotes.Switch, .{
        .name = located.entry.from,
        .path = path,
    }) catch |err| {
        // The base at rest is starting: this same review again in a moment, by itself.
        if (try session.waits_for_copy(ctx, err)) {
            return;
        }

        return session.fail(err, sessions_page);
    };

    try response.redirect(.see_other, answer.url);
}

const Rows = struct {
    items: []const Page.RowsItem,
    conflicts: u32,
};

/// Every change the merge applies, the structure's first (apps, plugins, types), then each
/// type's records.
fn rows_of(arena: std.mem.Allocator, branch: []const u8, changes: []const Change) Error!Rows {
    std.debug.assert(branch.len <= 1 << 24);

    var rows: std.ArrayList(Page.RowsItem) = .empty;
    var conflicts: u32 = 0;

    for ([_][]const u8{ "structure", "content" }) |kind| {
        for (changes) |change| {
            if (change.unchanged or !std.mem.eql(u8, change.kind, kind)) {
                continue;
            }

            const conflict = change.conflicts.len > 0;

            conflicts += @intFromBool(conflict);
            try rows.append(arena, .{
                .unit = change.unit,
                .key = try nav.key_of(arena, change.unit),
                .label = name_of(change.label),
                .group = change.group,
                .change = change.change,
                .tone = resolve.tone_of(change.change),
                .detail = change.detail,
                .conflict = conflict,
                .href = try change_page.href_of(arena, branch, change.unit),
            });
        }
    }

    return .{
        .items = rows.items,
        .conflicts = conflicts,
    };
}

/// `post · Hello` names `Hello`; its type has a column of its own.
fn name_of(label: []const u8) []const u8 {
    const dot = std.mem.indexOf(u8, label, " · ") orelse return label;

    return label[dot + " · ".len ..];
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

/// A unit or a group as an element id: letters and digits, the rest dashes.
fn key_of(arena: std.mem.Allocator, text: []const u8) Error![]const u8 {
    const key = try arena.dupe(u8, text);

    for (key) |*char| {
        if (!std.ascii.isAlphanumeric(char.*)) {
            char.* = '-';
        }
    }

    std.debug.assert(key.len == text.len);

    return key;
}

/// Merging: what is left out stays in the branch; a conflict unsettled, or settled against
/// a side that changed since, sends the person back to the resolver. A branch merged whole
/// is closed when Close after merging is ticked.
fn accept(request: *Request, response: *Response, ctx: *Context) Error!void {
    const post = try admin.accept(request, response, ctx, sessions_page) orelse return;
    const session = post.page;
    const branch = request.param("branch") orelse "";
    const pairs = post.form.pairs;
    var exclude: std.ArrayList([]const u8) = .empty;
    var close = false;

    std.debug.assert(request.method() == .POST);

    for (pairs) |pair| {
        const leave = std.mem.eql(u8, pair.name, "leave") or
            std.mem.eql(u8, pair.name, "leave_group");

        if (leave and pair.value.len > 0) {
            try exclude.append(session.arena(), pair.value);
        }

        if (std.mem.eql(u8, pair.name, "close") and std.mem.eql(u8, pair.value, "1")) {
            close = true;
        }
    }

    const done = session.ctx().call(calls.Accept, .{
        .branch = branch,
        .exclude = exclude.items,
    }) catch |err| {
        const failure_name = session.ctx().failure();
        const unsettled = std.mem.eql(u8, failure_name, "Unsettled");
        const back = if (unsettled)
            try std.fmt.allocPrint(session.arena(), prefix ++ "/{s}/resolve", .{branch})
        else
            try std.fmt.allocPrint(session.arena(), prefix ++ "/{s}", .{branch});

        return session.fail(err, back);
    };
    // The live site pulled into a copy: back to the copy's admin, which keeps no branches.
    const path = if (std.mem.eql(u8, branch, pulled.name)) "/admin" else sessions_page;

    std.debug.assert(done.merged > 0);

    const approved = post.form.text("approved") != null;

    // Merged whole: the branch has nothing left to give, so it is closed when asked to be.
    if (close and done.left_out == 0) {
        _ = session.ctx().call(remotes.Delete, .{
            .name = branch,
        }) catch |err| {
            const failure = if (err == error.Failed) session.ctx().failure_message() else "";
            const reason = if (failure.len > 0) failure else @errorName(err);

            return session.message("Merged; the session was kept", reason, path);
        };
    }

    try response.redirect(.see_other, if (approved) "/admin" else path);
}
