//! The person's building sessions, from every tool, as Build and Build › Sessions list
//! them: each branch an agent or a person works in (its merge review), each
//! branch merged into the live site since, and the person's conversations with the model
//! provider here. The newest first.
const std = @import("std");
const admin = @import("../../admin.zig");
const registry = @import("../../../server/registry.zig");
const publr = @import("../../../publr/root.zig");
const branch = @import("../../../operations/branch.zig");
const activity = @import("../../../operations/activity.zig");
const ai = @import("../../../operations/ai.zig");
const ai_model = @import("../../../model/ai.zig");
const progress = @import("../../../server/merge/progress.zig");
const review_status = @import("../../../server/merge/review_status.zig");
const state_module = @import("../../../server/merge/state.zig");
const tools = @import("tools.zig");
const HostApi = @import("../../../sdk/plugin/context.zig").HostApi;

const Session = admin.Session;
const Error = admin.Error;

/// One session as the lists show it.
pub const Item = struct {
    /// Unique among the listed: `branch:<name>`, `merged:<name>`, `ai:<id>`.
    key: []const u8,
    /// Whose mark it carries (`tools.Tool`): `claude`, `codex`, `cursor`, `desktop`,
    /// `command`, `ai`, `person` or `other`.
    tool: []const u8,
    /// What was asked: the branch's name, the conversation's first words.
    title: []const u8,
    /// `working`, `review`, `changes`, `untouched` (open, and nobody touched it for a week),
    /// `live`, `closed` or `failed`.
    status: []const u8,
    /// The status in the person's words.
    label: []const u8,
    /// One line: how much was done and when (`34 changes · 1 h ago`).
    meta: []const u8,
    /// Who started it: the device's name, or the provider's for a conversation; empty for
    /// a person.
    by: []const u8,
    /// Its review, or its conversation; empty when there is nothing left to open.
    href: []const u8,
    /// An open session's own site, opened signed in; empty for any other.
    preview: []const u8 = "",
    /// Where its work goes live, asked first; empty while it has none.
    merge: []const u8 = "",
    /// Where it is discarded, asked first; empty for a session no longer open.
    discard: []const u8 = "",
    /// For ordering: when it last moved, in milliseconds.
    at_ms: i64,
};

/// Merges looked back on: the newest of them.
const merged_max: u32 = 20;

/// An open session nobody touched for this long says so; it never goes by itself.
const untouched_ms: i64 = 7 * std.time.ms_per_day;

/// Every session, the newest first.
pub fn list(session: *Session) Error![]Item {
    std.debug.assert(session.signed_in());
    std.debug.assert(merged_max > 0);

    var items: std.ArrayList(Item) = .empty;

    try add_branches(session, &items);
    try add_conversations(session, &items);
    std.mem.sort(Item, items.items, {}, newer);

    return items.items;
}

/// The sessions as a page's own item type, at most `limit`.
pub fn as(comptime Shown: type, session: *Session, found: []const Item, limit: u32) Error![]Shown {
    std.debug.assert(limit > 0);

    const count = @min(found.len, limit);
    const shown = try session.arena.alloc(Shown, count);

    for (found[0..count], shown) |item, *one| {
        one.* = .{
            .key = item.key,
            .tool = item.tool,
            .title = item.title,
            .status = item.status,
            .label = item.label,
            .meta = item.meta,
            .by = item.by,
            .href = item.href,
            .preview = item.preview,
            .merge = item.merge,
            .discard = item.discard,
        };
    }

    std.debug.assert(shown.len <= limit);

    return shown;
}

fn newer(_: void, left: Item, right: Item) bool {
    std.debug.assert(left.key.len > 0);
    std.debug.assert(right.key.len > 0);

    return left.at_ms > right.at_ms;
}

/// The branches open, each with how far its work came and what its review said, and the
/// branches merged into this copy since, as the activity log tells them. Nothing where this
/// process keeps no copies.
fn add_branches(session: *Session, items: *std.ArrayList(Item)) Error!void {
    std.debug.assert(session.signed_in());
    std.debug.assert(items.items.len == 0);

    const listed = registry.SDK.dispatch(&session.ctx, branch.List, .{}) catch |err| {
        session.ctx.failure = null;

        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => {},
        };
    };
    var api: HostApi = .{
        .inner = &session.ctx,
    };
    const merges = activity.recent_changes(&session.ctx, "[\"merge.accept\"]", merged_max) catch
        &.{};

    for (listed.copies) |entry| {
        if (entry.kind != .branch) {
            continue;
        }

        try items.append(session.arena, try branch_item(session, api.ctx(), entry, merges));
    }

    for (merges, 0..) |merge, index| {
        if (merge.subject.len == 0 or open(listed.copies, merge.subject) or
            merged_before(merges[0..index], merge.subject))
        {
            continue;
        }

        try items.append(session.arena, try merged_item(session, merge));
    }
}

fn open(copies: []const branch.Entry, name: []const u8) bool {
    std.debug.assert(name.len > 0);
    std.debug.assert(copies.len <= 4096);

    for (copies) |entry| {
        if (std.mem.eql(u8, entry.name, name)) {
            return true;
        }
    }

    return false;
}

fn merged_before(newer_merges: []const activity.Change, name: []const u8) bool {
    std.debug.assert(name.len > 0);
    std.debug.assert(newer_merges.len < merged_max);

    for (newer_merges) |merge| {
        if (std.mem.eql(u8, merge.subject, name)) {
            return true;
        }
    }

    return false;
}

/// An open branch: working until its first change, then ready to review; changes asked for
/// once its review says so; live once merged after its last change; untouched while open a
/// week after anything last happened in it.
fn branch_item(
    session: *Session,
    ctx: *publr.Ctx,
    entry: branch.Entry,
    merges: []const activity.Change,
) Error!Item {
    std.debug.assert(entry.name.len > 0);
    std.debug.assert(entry.kind == .branch);

    const arena = session.arena;
    const own_review = try std.fmt.allocPrint(arena, branch.review_path, .{entry.name});
    const done = standing(ctx, entry);
    const last_ms = @max(done.progress.last_ms, entry.created_at_ms);
    var status: []const u8 = if (done.progress.changes == 0) "working" else "review";

    if (std.mem.eql(u8, done.verdict, "needs_changes")) {
        status = "changes";
    }

    for (merges) |merge| {
        if (std.mem.eql(u8, merge.subject, entry.name) and merge.at >= last_ms) {
            status = "live";
            break;
        }
    }

    if (!std.mem.eql(u8, status, "live") and session.ctx.now_ms - last_ms >= untouched_ms) {
        status = "untouched";
    }

    return .{
        .key = try std.fmt.allocPrint(arena, "branch:{s}", .{entry.name}),
        .tool = tools.of_device(entry.made_by),
        .title = entry.title,
        .status = status,
        .label = try label_of(session, status),
        .meta = try meta_of(session, done.progress.changes, last_ms),
        .by = entry.made_by,
        // Core's own review on this admin's path, whatever address it was reached at.
        .href = if (entry.review.len > 0 and !std.mem.endsWith(u8, entry.review, own_review))
            entry.review
        else
            own_review,
        .preview = try std.fmt.allocPrint(arena, "/admin/branches/switch/{s}?path=/", .{
            entry.name,
        }),
        .merge = if (done.progress.changes == 0)
            ""
        else
            try std.fmt.allocPrint(arena, "/admin/merge/{s}/publish", .{entry.name}),
        .discard = try std.fmt.allocPrint(arena, "/admin/merge/{s}/publish?discard=1", .{
            entry.name,
        }),
        .at_ms = last_ms,
    };
}

/// A branch merged here and closed since: live, with nothing left to open.
fn merged_item(session: *Session, merge: activity.Change) Error!Item {
    std.debug.assert(merge.subject.len > 0);
    std.debug.assert(merge.at >= 0);

    const arena = session.arena;

    return .{
        .key = try std.fmt.allocPrint(arena, "merged:{s}", .{merge.subject}),
        .tool = if (merge.who == .named) tools.of_device(merge.name) else "person",
        .title = try title_of_slug(arena, merge.subject),
        .status = "live",
        .label = try label_of(session, "live"),
        .meta = try session.translated("Merged · {when}", .{
            .values = &.{.{
                .name = "when",
                .value = try ago(session, merge.at),
            }},
        }),
        .by = "",
        .href = "",
        .at_ms = merge.at,
    };
}

/// A slug as words: `add-courses` is `Add courses`.
fn title_of_slug(arena: std.mem.Allocator, slug: []const u8) Error![]const u8 {
    std.debug.assert(slug.len > 0);

    const title = try arena.dupe(u8, slug);

    std.debug.assert(title.len == slug.len);

    std.mem.replaceScalar(u8, title, '-', ' ');
    title[0] = std.ascii.toUpper(title[0]);

    return title;
}

const Standing = struct {
    progress: progress.Progress = .{
        .changes = 0,
        .last_ms = 0,
    },
    /// The verdict standing: `approved`, `needs_changes`, or empty.
    verdict: []const u8 = "",
};

/// What the branch did and what its review said, read from its own database; nothing when
/// it cannot be read.
fn standing(ctx: *publr.Ctx, entry: branch.Entry) Standing {
    std.debug.assert(entry.name.len > 0);
    std.debug.assert(entry.created_at_ms >= 0);

    const state = state_module.of(ctx) orelse return .{};
    const there = ctx.call(branch.Locate, .{
        .name = entry.name,
    }) catch return .{};
    const arena = ctx.arena();
    const db_path = arena.dupeSentinel(u8, there.db_path, 0) catch return .{};
    const connection = state.databases.open(arena, db_path) catch return .{};
    defer connection.close(arena);

    const done = progress.of(connection, arena, entry.created_at_ms) catch return .{};
    const verdict = review_status.of(connection, arena, entry.name) catch null;

    return .{
        .progress = done,
        .verdict = if (verdict) |row| row.status else "",
    };
}

/// The person's conversations with the provider here: working while its agent runs or waits
/// for them, live once it finished (it builds on the live site), closed once stopped.
fn add_conversations(session: *Session, items: *std.ArrayList(Item)) Error!void {
    std.debug.assert(session.signed_in());
    std.debug.assert(items.items.len <= 1 << 16);

    const arena = session.arena;
    const listed = registry.SDK.dispatch(&session.ctx, ai.List, .{}) catch |err| {
        session.ctx.failure = null;

        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => {},
        };
    };

    for (listed.conversations) |conversation| {
        const status = conversation_status(conversation.state);

        try items.append(arena, .{
            .key = try std.fmt.allocPrint(arena, "ai:{s}", .{conversation.id}),
            .tool = "ai",
            .title = ai_model.summary_of(conversation.prompt),
            .status = status,
            .label = try label_of(session, status),
            .meta = try ago(session, conversation.updated_at),
            .by = conversation.provider,
            .href = try std.fmt.allocPrint(arena, "/admin/ai/{s}", .{conversation.id}),
            .at_ms = conversation.updated_at,
        });
    }
}

fn conversation_status(state: []const u8) []const u8 {
    std.debug.assert(state.len <= 64);
    std.debug.assert(state.len == 0 or state[0] != ' ');

    const pairs = [_][2][]const u8{
        .{ "running", "working" },
        .{ "stopping", "working" },
        .{ "waiting", "working" },
        .{ "finished", "live" },
        .{ "stopped", "closed" },
        .{ "failed", "failed" },
    };

    for (pairs) |pair| {
        if (std.mem.eql(u8, pair[0], state)) {
            return pair[1];
        }
    }

    return "closed";
}

/// A status in the person's words.
fn label_of(session: *const Session, status: []const u8) Error![]const u8 {
    std.debug.assert(status.len > 0);
    std.debug.assert(session.signed_in());

    const labels = [_][2][]const u8{
        .{ "working", try session.translated("Working", .{}) },
        .{ "review", try session.translated("Ready to review", .{}) },
        .{ "changes", try session.translated("Changes requested", .{}) },
        .{ "untouched", try session.translated("Untouched for a week", .{}) },
        .{ "live", try session.translated("Live", .{}) },
        .{ "closed", try session.translated("Closed", .{}) },
        .{ "failed", try session.translated("Failed", .{}) },
    };

    for (labels) |pair| {
        if (std.mem.eql(u8, pair[0], status)) {
            return pair[1];
        }
    }

    return status;
}

/// `34 changes · 1 h ago`; `No changes yet · just now`.
fn meta_of(session: *const Session, changes: u32, at_ms: i64) Error![]const u8 {
    std.debug.assert(at_ms >= 0);
    std.debug.assert(session.signed_in());

    const when = try ago(session, at_ms);
    const values: []const admin.Placeholder = &.{
        .{
            .name = "count",
            .value = try std.fmt.allocPrint(session.arena, "{d}", .{changes}),
        },
        .{
            .name = "when",
            .value = when,
        },
    };

    if (changes == 0) {
        return session.translated("No changes yet · {when}", .{
            .values = values,
        });
    }

    if (changes == 1) {
        return session.translated("1 change · {when}", .{
            .values = values,
        });
    }

    return session.translated("{count} changes · {when}", .{
        .values = values,
    });
}

/// The `{count}` of whole units of `size_ms` in `past_ms`, for an `ago` message.
fn counted(
    session: *const Session,
    past_ms: i64,
    size_ms: i64,
) Error!Session.TranslatedOptions {
    std.debug.assert(past_ms >= size_ms);
    std.debug.assert(size_ms > 0);

    const values = try session.arena.alloc(admin.Placeholder, 1);

    values[0] = .{
        .name = "count",
        .value = try std.fmt.allocPrint(session.arena, "{d}", .{@divFloor(past_ms, size_ms)}),
    };

    return .{
        .values = values,
    };
}

/// How long ago `at_ms` was, in the person's words: `just now`, `4 min ago`, `1 h ago`,
/// `3 d ago`, and past a month the date.
pub fn ago(session: *const Session, at_ms: i64) Error![]const u8 {
    std.debug.assert(at_ms >= 0);
    std.debug.assert(session.ctx.now_ms >= 0);

    const minute_ms: i64 = 60 * 1000;
    const hour_ms = 60 * minute_ms;
    const day_ms = 24 * hour_ms;
    const past = @max(session.ctx.now_ms - at_ms, 0);

    // Each message written out in its own call, so the translators' template finds it.
    if (past < minute_ms) {
        return session.translated("just now", .{});
    }

    if (past < hour_ms) {
        return session.translated("{count} min ago", try counted(session, past, minute_ms));
    }

    if (past < day_ms) {
        return session.translated("{count} h ago", try counted(session, past, hour_ms));
    }

    if (past < 31 * day_ms) {
        return session.translated("{count} d ago", try counted(session, past, day_ms));
    }

    const date = admin.time_text(session.arena, at_ms);

    return date[0..@min(date.len, "YYYY-MM-DD".len)];
}

test "a merged branch's slug reads as words" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();

    const arena = state.allocator();

    try std.testing.expectEqualStrings("Add courses", try title_of_slug(arena, "add-courses"));
    try std.testing.expectEqualStrings("X", try title_of_slug(arena, "x"));
}

test "a conversation's state is a session's status" {
    try std.testing.expectEqualStrings("working", conversation_status("waiting"));
    try std.testing.expectEqualStrings("live", conversation_status("finished"));
    try std.testing.expectEqualStrings("closed", conversation_status("unknown"));
}
