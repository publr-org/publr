//! The two logs, read only, tabs of Health:
//! Activity log and Error log, newest first, a page at a time (`?before=<id>`).

const std = @import("std");
const admin = @import("../admin.zig");
const registry = @import("../../server/registry.zig");
const time = @import("../../lib/time.zig");
const activity = @import("../../operations/activity.zig");
const errors = @import("../../operations/errors.zig");
const settings_nav = @import("settings_nav.zig");
const devices = @import("../../operations/device/people.zig");
const page_tabs = @import("page_tabs.zig");

const views = admin.views;
const Entry = views.Activity.EntriesItem;
const page_size: u32 = 50;
const activity_path = "/admin/health/activity";
const errors_path = "/admin/health/errors";

pub fn show_activity(
    request: *admin.Request,
    response: *admin.Response,
    ctx: *admin.Context,
) admin.Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const before = before_of(request.query());
    const listed = registry.SDK.dispatch(&session.ctx, activity.List, .{
        .before = before,
        .limit = page_size,
    }) catch |err| return admin.fail(&session, err, "/admin/settings");
    const entries = try session.arena.alloc(Entry, listed.entries.len);
    const known = try devices_of(&session);

    for (listed.entries, entries) |item, *entry| {
        const shown = try shown_of(&session, item, "activity");

        entry.* = .{
            .date = (try when_of(session.arena, session.local_ms(item.at))).date,
            .time = (try when_of(session.arena, session.local_ms(item.at))).time,
            .who = try who_of(session.arena, item.actor, known),
            .operation = item.operation,
            .what = try cut(
                session.arena,
                try changed_text(session.arena, item.units, item.calls),
                row_changed_max,
                "",
            ),
            .input = shown.input,
            .lines = try lines_of(session.arena, item.lines),
            .json = shown.json,
        };
    }

    const oldest = listed.next_before;

    try render(&session, "activity", entries, try older(session.arena, activity_path, oldest));
}

pub fn show_errors(
    request: *admin.Request,
    response: *admin.Response,
    ctx: *admin.Context,
) admin.Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;
    const listed = registry.SDK.dispatch(&session.ctx, errors.List, .{
        .before = before_of(request.query()),
        .limit = page_size,
    }) catch |err| return admin.fail(&session, err, "/admin/settings");
    const entries = try session.arena.alloc(Entry, listed.entries.len);

    for (listed.entries, entries) |item, *entry| {
        const shown = try shown_of(&session, item, "errors");
        const from = if (item.failed_in.len > 0)
            try std.fmt.allocPrint(session.arena, " (in {s})", .{item.failed_in})
        else
            "";
        const said = if (item.message.len > 0)
            try std.fmt.allocPrint(session.arena, ": {s}", .{item.message})
        else
            "";

        entry.* = .{
            .date = (try when_of(session.arena, session.local_ms(item.at))).date,
            .time = (try when_of(session.arena, session.local_ms(item.at))).time,
            .who = item.actor,
            .operation = item.operation,
            .what = try std.fmt.allocPrint(session.arena, "{s}{s}{s}", .{
                item.@"error",
                from,
                said,
            }),
            .input = shown.input,
            .lines = try lines_of(session.arena, item.lines),
            .json = shown.json,
        };
    }

    const oldest = listed.next_before;

    try render(&session, "errors", entries, try older(session.arena, errors_path, oldest));
}

fn lines_of(
    arena: std.mem.Allocator,
    lines: []const activity.Line,
) admin.Error![]const views.Activity.LinesItem {
    std.debug.assert(lines.len <= @import("../../sdk.zig").trail.lines_max + 1);

    const shown = try arena.alloc(views.Activity.LinesItem, lines.len);

    for (lines, shown) |line, *item| {
        item.* = .{
            .plugin = line.plugin,
            .level = line.level,
            .line = line.line,
        };
    }

    return shown;
}

fn render(
    session: *admin.Session,
    tab: []const u8,
    entries: []const Entry,
    older_href: []const u8,
) admin.Error!void {
    std.debug.assert(tab.len > 0);
    std.debug.assert(session.signed_in());

    const path = if (std.mem.eql(u8, tab, "errors")) errors_path else activity_path;

    try admin.screen(session, .ok, views.Activity, .{
        .tabs = try page_tabs.of(views.Activity.TabsItem, &page_tabs.health, session, path),
        .tab = tab,
        .entries = entries,
        .older_href = older_href,
    }, .{});
}

/// Every working device, to name the changes they made; none when they cannot be listed.
fn devices_of(session: *admin.Session) admin.Error![]const devices.Item {
    std.debug.assert(session.signed_in());

    const listed = registry.SDK.dispatch(&session.ctx, devices.List, .{
        .all = true,
    }) catch {
        return &.{};
    };

    return listed.devices;
}

/// Who made an entry: a device by its name and its account, `token:<id>` once revoked.
fn who_of(
    arena: std.mem.Allocator,
    actor: []const u8,
    known: []const devices.Item,
) admin.Error![]const u8 {
    std.debug.assert(actor.len > 0);

    const prefix = "token:";

    if (!std.mem.startsWith(u8, actor, prefix)) {
        return actor;
    }

    for (known) |device| {
        if (std.mem.eql(u8, device.id, actor[prefix.len..])) {
            return std.fmt.allocPrint(arena, "{s} ({s})", .{ device.name, device.email });
        }
    }

    return actor;
}

/// `record:7f…, plugin:cart; set off record.save`.
fn changed_text(
    arena: std.mem.Allocator,
    units: []const []const u8,
    calls: []const []const u8,
) admin.Error![]const u8 {
    std.debug.assert(units.len <= 4096);

    const changed = try std.mem.join(arena, ", ", units);

    if (calls.len == 0) {
        return changed;
    }

    const set_off = try std.mem.join(arena, ", ", calls);
    const gap = if (changed.len > 0) "; " else "";

    return std.fmt.allocPrint(arena, "{s}{s}set off {s}", .{ changed, gap, set_off });
}

/// How much of an entry a page shows: the start of its input and of what it changed in its
/// row, the entry in its dialog up to `dialog_bytes_max`. A page is fifty entries, a page
/// is sent from 2 MiB, and a bulk call keeps up to 64 KiB of input and 200 names a list.
const row_input_max: u32 = 300;
const row_changed_max: u32 = 1024;
const dialog_bytes_max: u32 = 8 * 1024;
/// An input up to this size is shown laid out in the dialog; a longer one as it is kept.
const laid_out_max: u32 = 8 * 1024;

const Shown = struct {
    input: []const u8,
    json: []const u8,
};

/// An entry's input and JSON as its row and dialog show them, made in the request's scratch
/// so that only what is shown stays.
fn shown_of(session: *admin.Session, item: anytype, log: []const u8) admin.Error!Shown {
    std.debug.assert(item.id > 0);
    std.debug.assert(log.len > 0);

    const command = try std.fmt.allocPrint(session.arena, "publr {s} list --before {d} " ++
        "--limit 1", .{ log, item.id + 1 });
    const note = try session.translated("Cut short: `{command}` gives the whole entry.", .{
        .values = &.{.{
            .name = "command",
            .value = command,
        }},
    });
    const scratch = try session.ctx.scratch();
    const begun = scratch.mark();
    defer scratch.rewind(begun);

    const memory = scratch.allocator();
    const input = if (item.input) |value| try value.to_text(memory) else "";

    return .{
        .input = try cut(session.arena, input, row_input_max, ""),
        .json = try cut(session.arena, try json_of(memory, item), dialog_bytes_max, note),
    };
}

/// `text` copied into `arena`, past `bytes_max` cut where a character starts, `…` and the
/// note after it.
fn cut(
    arena: std.mem.Allocator,
    text: []const u8,
    bytes_max: u32,
    note: []const u8,
) admin.Error![]const u8 {
    std.debug.assert(bytes_max > 0);
    std.debug.assert(note.len < bytes_max);

    if (text.len <= bytes_max) {
        return arena.dupe(u8, text);
    }

    var end: usize = bytes_max;

    while (end > 0 and (text[end] & 0xC0) == 0x80) {
        end -= 1;
    }

    const gap = if (note.len > 0) "\n" else "";

    return std.mem.concat(arena, u8, &.{ text[0..end], "…", gap, note });
}

/// The whole entry as indented JSON, its input shown as the object it is.
fn json_of(arena: std.mem.Allocator, item: anytype) admin.Error![]const u8 {
    std.debug.assert(item.operation.len > 0);

    var out: std.Io.Writer.Allocating = .init(arena);
    // JSON at the edge: the entry shown on the Activity page for the person to read.
    var json: std.json.Stringify = .{
        .writer = &out.writer,
        .options = .{
            .whitespace = .indent_2,
        },
    };
    const fields = @typeInfo(@TypeOf(item)).@"struct".field_names;

    json.beginObject() catch return error.OutOfMemory;

    inline for (fields) |field_name| {
        const value = @field(item, field_name);

        json.objectField(field_name) catch return error.OutOfMemory;

        if (comptime std.mem.eql(u8, field_name, "input")) {
            // A long input as it is kept: laid out, it would take many times its size.
            const small = if (value) |input| input.bytes.len <= laid_out_max else true;

            if (small) {
                const tree: std.json.Value = if (value) |input| try input.tree(arena) else .null;

                json.write(tree) catch return error.OutOfMemory;
            } else {
                json.write(value) catch return error.OutOfMemory;
            }
        } else {
            json.write(value) catch return error.OutOfMemory;
        }
    }

    json.endObject() catch return error.OutOfMemory;

    return out.written();
}

pub const When = struct {
    date: []const u8,
    time: []const u8,
};

/// The day and the time of day, UTC, from one stored moment.
pub fn when_of(arena: std.mem.Allocator, at: i64) admin.Error!When {
    std.debug.assert(at >= 0);

    const text = time.datetime_text(arena, at) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{
            .date = "",
            .time = "",
        },
    };
    const space = std.mem.indexOfScalar(u8, text, ' ') orelse return .{
        .date = text,
        .time = "",
    };

    return .{
        .date = text[0..space],
        .time = text[space + 1 ..],
    };
}

/// `before=<id>` from the query, the page asked for.
pub fn before_of(query: []const u8) ?i64 {
    std.debug.assert(query.len <= 1 << 16);

    const prefix = "before=";

    if (!std.mem.startsWith(u8, query, prefix)) {
        return null;
    }

    return std.fmt.parseInt(i64, query[prefix.len..], 10) catch null;
}

pub fn older(arena: std.mem.Allocator, path: []const u8, oldest: i64) admin.Error![]const u8 {
    std.debug.assert(path.len > 0);

    if (oldest == 0) {
        return "";
    }

    return std.fmt.allocPrint(arena, "{s}?before={d}", .{ path, oldest });
}

test "activity pages: what was done and what was refused, read only" {
    const sdk = @import("../../sdk.zig");
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var flow: admin.Flow = .{
        .inner = undefined,
    };
    flow.inner.init(.{
        .connection = &harness.fixture.connection,
        .auth = &harness.auth,
        .io = std.testing.io,
    }, arena);

    var system = harness.ctx(.system);
    try registry.SDK.bootstrap(&system);
    const setup_body = "email=ada%40example.com&display_name=Ada&password=correct+horse+battery";
    _ = try flow.call("POST", "/admin/setup", setup_body);

    const users = @import("../../operations/user.zig");
    _ = try registry.SDK.dispatch(&system, users.Create, .{
        .email = "bob@example.com",
        .display_name = "Bob",
        .roles = &.{"editor"},
        .password = "hunter2hunter2",
    });
    const refused = registry.SDK.dispatch(&system, users.Create, .{
        .email = "not an email",
        .display_name = "Nobody",
        .roles = &.{"editor"},
    });
    try std.testing.expect(std.meta.isError(refused));

    const done = try flow.call("GET", activity_path, "");
    try std.testing.expectEqual(.ok, done.status);
    try std.testing.expect(std.mem.indexOf(u8, done.body, "bob@example.com") != null);
    try std.testing.expect(std.mem.indexOf(u8, done.body, "hunter2") == null);

    const failed = try flow.call("GET", errors_path, "");
    try std.testing.expectEqual(.ok, failed.status);
    try std.testing.expect(std.mem.indexOf(u8, failed.body, "not an email") != null);
}
