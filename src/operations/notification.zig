//! Notifications (`publr/operations/notification.zig`): messages sent and the bell's reads,
//! which list the caller's messages beside the runs of background work shown to them.
const std = @import("std");
const sdk = @import("../sdk.zig");
const store = @import("../store.zig");
const role = @import("../model/role.zig");
const reporting = @import("../sdk/background_work.zig");
const public = @import("../publr/operations/notification.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;

pub const namespace = public.namespace;

/// A run is news once it has gone on this long.
pub const shown_after_ms: i64 = 2000;
/// How many the bell lists, and how many recent runs and messages it looks through.
pub const shown_max: u32 = 10;
const looked_max: u32 = 40;
/// Where each run's page is.
const run_page = "/admin/settings/background-work/";

pub const Send = struct {
    pub const shape = public.Send;
    pub const name = shape.name;
    pub const plugins_too = shape.plugins_too;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;
    pub const run = send;
};

pub const Now = struct {
    pub const shape = public.Now;
    pub const name = shape.name;
    pub const open = shape.open;
    pub const example_signed_in = shape.example_signed_in;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;
    pub const run = now;
};

pub const Read = struct {
    pub const shape = public.Read;
    pub const name = shape.name;
    pub const open = shape.open;
    pub const example_signed_in = shape.example_signed_in;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;
    pub const run = read;
};

pub const operations = [_]type{ Send, Now, Read };

fn send(ctx: *Ctx, in: public.Send.In, granted: *const Grant) Error!public.Send.Out {
    std.debug.assert(granted.allows());
    std.debug.assert(ctx.now_ms >= 0);

    if (in.title.len == 0 or in.title.len > public.title_len_max) {
        return error.Invalid;
    }

    if (in.text.len > public.text_len_max or !link_valid(in.link)) {
        return error.Invalid;
    }

    // One person, one role, or everyone: never both.
    if (in.person.len > 0 and in.role.len > 0) {
        return error.Invalid;
    }

    if (in.person.len > 64 or in.role.len > 64) {
        return error.Invalid;
    }

    const id = store.notifications.add(ctx.db, .{
        .owner = reporting.owner_of(ctx),
        .title = in.title,
        .text = in.text,
        .link = in.link,
        .for_person = in.person,
        .for_role = in.role,
        .now_ms = ctx.now_ms,
    }) catch |err| return failed(err);

    reporting.changed(ctx);

    return .{
        .id = id,
    };
}

/// A link a notification may lead to: a path on the site, or an https address; never a
/// script's or another scheme's.
fn link_valid(link: []const u8) bool {
    std.debug.assert(public.link_len_max > 0);

    if (link.len == 0) {
        return true;
    }

    if (link.len > public.link_len_max) {
        return false;
    }

    for (link) |byte| {
        if (byte < 0x21 or byte == 0x7f) {
            return false;
        }
    }

    if (std.mem.startsWith(u8, link, "https://")) {
        return link.len > "https://".len;
    }

    // `//host` would leave the site.
    return link[0] == '/' and !std.mem.startsWith(u8, link, "//");
}

/// Who reads: a person signed in to the admin; never through an app's address.
fn reader(ctx: *const Ctx) Error![]const u8 {
    if (ctx.app_plugins != null) {
        return error.Denied;
    }

    return ctx.caller.user_id() orelse error.Denied;
}

fn now(ctx: *Ctx, in: public.Now.In, granted: *const Grant) Error!public.Now.Out {
    std.debug.assert(granted.allows());
    std.debug.assert(ctx.now_ms >= 0);
    _ = in;

    const person = try reader(ctx);
    const roles = ctx.caller.roles() orelse &.{};
    const administrator = held(roles, role.admin);
    const runs = store.background_work.list_for(
        ctx.db,
        ctx.arena,
        person,
        administrator,
        looked_max,
    ) catch |err| return failed(err);
    const messages = store.notifications.list_for(
        ctx.db,
        ctx.arena,
        person,
        roles,
        shown_max,
    ) catch |err| return failed(err);
    const read_at = try read_at_of(ctx);
    var going: std.ArrayList(public.Notification) = .empty;
    var rest: std.ArrayList(public.Notification) = .empty;

    for (runs) |run| {
        const shown = try run_shown(ctx, run, read_at);

        // A run quicker than two seconds is no news.
        if (shown.elapsed_ms < shown_after_ms) {
            continue;
        }

        if (run.finished_at == 0) {
            try going.append(ctx.arena, shown);
        } else {
            try rest.append(ctx.arena, shown);
        }
    }

    for (messages) |message| {
        try rest.append(ctx.arena, try message_shown(ctx, message, read_at));
    }

    std.mem.sort(public.Notification, rest.items, {}, newer);
    try going.appendSlice(ctx.arena, rest.items);

    const listed = going.items[0..@min(going.items.len, shown_max)];
    var unread: u32 = 0;
    var news_ms: i64 = 0;

    for (listed) |one| {
        news_ms = @max(news_ms, one.at);
        unread += @intFromBool(one.unread);
    }

    return .{
        .notifications = listed,
        .unread = unread,
        .news_ms = news_ms,
    };
}

fn newer(_: void, left: public.Notification, right: public.Notification) bool {
    return left.at > right.at;
}

fn held(roles: []const []const u8, wanted: []const u8) bool {
    std.debug.assert(wanted.len > 0);

    for (roles) |one| {
        if (std.mem.eql(u8, one, wanted)) {
            return true;
        }
    }

    return false;
}

fn run_shown(
    ctx: *Ctx,
    run: store.background_work.Run,
    read_at: i64,
) Error!public.Notification {
    std.debug.assert(run.id > 0);
    std.debug.assert(run.started_at >= 0);

    const end = if (run.finished_at > 0) run.finished_at else ctx.now_ms;
    // News twice: when it shows, two seconds in, and when it ends.
    const at = if (run.finished_at > 0) run.finished_at else run.started_at + shown_after_ms;

    return .{
        .key = try std.fmt.allocPrint(ctx.arena, "work-{d}", .{run.id}),
        .kind = "work",
        .title = run.label,
        .text = run.cause,
        .link = try std.fmt.allocPrint(ctx.arena, run_page ++ "{d}", .{run.id}),
        .owner = run.owner,
        .at = at,
        .unread = at > read_at,
        .state = run.state,
        .done = run.done,
        .total = run.total,
        .failed = run.failed,
        .elapsed_ms = @max(end - run.started_at, 0),
    };
}

fn message_shown(
    ctx: *Ctx,
    message: store.notifications.Notification,
    read_at: i64,
) Error!public.Notification {
    std.debug.assert(message.id > 0);

    return .{
        .key = try std.fmt.allocPrint(ctx.arena, "message-{d}", .{message.id}),
        .kind = "message",
        .title = message.title,
        .text = message.text,
        .link = message.link,
        .owner = message.owner,
        .at = message.created_at,
        .unread = message.created_at > read_at,
    };
}

fn read(ctx: *Ctx, in: public.Read.In, granted: *const Grant) Error!public.Read.Out {
    std.debug.assert(granted.allows());
    std.debug.assert(ctx.now_ms >= 0);

    if (in.upto_ms < 0) {
        return error.Invalid;
    }

    const key = try read_key(ctx);
    // Never later than now, and never back: a list read earlier leaves newer reads standing.
    const upto = if (in.upto_ms == 0) ctx.now_ms else @min(in.upto_ms, ctx.now_ms);
    const read_until = @max(upto, try read_at_of(ctx));
    const value = try std.fmt.allocPrint(ctx.arena, "{d}", .{read_until});

    store.settings.set(ctx.db, key, value, ctx.now_ms) catch |err| return failed(err);
    reporting.changed(ctx);

    return .{};
}

/// Where the caller's last read is kept.
fn read_key(ctx: *const Ctx) Error![]const u8 {
    const person = try reader(ctx);

    std.debug.assert(person.len > 0);

    return try std.fmt.allocPrint(ctx.arena, "notifications.read_at.{s}", .{person});
}

/// When the caller last read their notifications; 0 for never.
fn read_at_of(ctx: *Ctx) Error!i64 {
    std.debug.assert(ctx.now_ms >= 0);

    const key = try read_key(ctx);
    const kept = store.settings.get(ctx.db, ctx.arena, key) catch |err| return failed(err);
    const text = kept orelse return 0;

    // Dropped error: a value that is not a time reads as never read.
    return std.fmt.parseInt(i64, text, 10) catch 0;
}

fn failed(err: anytype) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Failed,
    };
}

test "a link leads to the site or an https address, nowhere else" {
    try std.testing.expect(link_valid(""));
    try std.testing.expect(link_valid("/admin/settings/providers"));
    try std.testing.expect(link_valid("https://example.com/help"));
    try std.testing.expect(!link_valid("//evil.example"));
    try std.testing.expect(!link_valid("javascript:alert(1)"));
    try std.testing.expect(!link_valid("http://example.com"));
    try std.testing.expect(!link_valid("/admin/a b"));
}
