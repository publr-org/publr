//! The activity log: one entry per top-level write that completed, written in its
//! transaction from the call's trail (`sdk/trail.zig`), its secrets masked
//! (`model/secret.zig`), what it changed named as units. Read only: `activity.list`.

const std = @import("std");
const db = @import("../lib/db.zig");
const sdk = @import("../sdk.zig");
const model = @import("../model.zig");
const store = @import("../store.zig");
const public = @import("../publr/operations/activity.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;
const Entry = sdk.trail.Entry;

pub const namespace = public.namespace;

/// The log seam the registry hands the SDK.
pub const log: sdk.trail.Log = .{
    .activity = &write_activity,
    .failure = &write_failure,
    .lines = &write_lines,
};

/// A line a plugin logged during the entry's call (`ctx.log`).
pub const Line = public.Line;
pub const Item = public.Item;

pub const List = struct {
    pub const shape = public.List;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());

        if (in.limit < 1 or in.limit > store.activity.list_max) {
            return ctx.refuse(&.{.{
                .field = "limit",
                .message = std.fmt.comptimePrint("A page is 1 to {d} entries.", .{
                    store.activity.list_max,
                }),
            }});
        }

        const page = try store.activity.list(ctx.db, ctx.arena, .{
            .actor = in.actor,
            .operation = in.operation,
            .unit = in.unit,
            .since = in.since,
            .until = in.until,
            .before = in.before,
        }, in.limit);
        const rows = page.rows;
        const items = ctx.arena.alloc(Item, rows.len) catch return error.OutOfMemory;
        const logged = try lines_of(ctx, .activity, rows);

        for (rows, items) |row, *item| {
            item.* = try item_of(ctx, row);
            item.lines = try lines_for(ctx, logged, .activity, row.id);
        }

        return .{
            .entries = items,
            .next_before = if (page.more and rows.len > 0) rows[rows.len - 1].id else 0,
        };
    }
};

/// One entry as a list answers it. Its input and names are read in the call's scratch, so
/// only what is answered stays: reading a bulk call's input takes many times its size.
fn item_of(ctx: *Ctx, row: store.activity.Row) Error!Item {
    std.debug.assert(row.id > 0);
    std.debug.assert(row.operation.len > 0);

    const kept = try kept_of(ctx, row.input, row.units, row.calls);

    return .{
        .id = row.id,
        .at = row.at,
        .actor = row.actor,
        .app = row.app,
        .operation = row.operation,
        .input = kept.input,
        .units = kept.units.shown,
        .units_total = kept.units.total,
        .calls = kept.calls.shown,
        .calls_total = kept.calls.total,
    };
}

/// What a log entry keeps as JSON text, read for an answer.
pub const Kept = struct {
    input: ?sdk.operation.Json,
    units: Shown,
    calls: Shown,
};

/// An entry's input and names read in the call's scratch, so that only what is answered
/// stays in its memory: reading a bulk call's input takes many times its size.
pub fn kept_of(ctx: *Ctx, input: []const u8, units: []const u8, calls: []const u8) Error!Kept {
    std.debug.assert(units.len > 0);
    std.debug.assert(calls.len > 0);

    const scratch = try ctx.scratch();
    const begun = scratch.mark();
    defer scratch.rewind(begun);

    var reading = ctx.*;

    reading.arena = scratch.allocator();

    const read = try input_of(&reading, input);
    const units_read = try names_shown(&reading, units);
    const calls_read = try names_shown(&reading, calls);

    return .{
        .input = if (read) |value| .{
            .bytes = try dupe(ctx.arena, value.bytes),
        } else null,
        .units = .{
            .shown = try names_copied(ctx.arena, units_read.shown),
            .total = units_read.total,
        },
        .calls = .{
            .shown = try names_copied(ctx.arena, calls_read.shown),
            .total = calls_read.total,
        },
    };
}

fn names_copied(arena: std.mem.Allocator, names: []const []const u8) Error![]const []const u8 {
    std.debug.assert(names.len <= names_shown_max);

    const copied = arena.alloc([]const u8, names.len) catch return error.OutOfMemory;

    for (names, copied) |name, *copy| {
        copy.* = try dupe(arena, name);
    }

    return copied;
}

fn dupe(arena: std.mem.Allocator, bytes: []const u8) Error![]const u8 {
    std.debug.assert(bytes.len <= std.math.maxInt(u32));

    return arena.dupe(u8, bytes) catch error.OutOfMemory;
}

pub const operations = [_]type{List};

/// Who made a change, as a list of changes says it: the person reading, whoever runs the site
/// from its own computer, or someone or something by name.
pub const Who = enum { you, operator, named };

pub const Change = struct {
    at: i64,
    who: Who,
    /// Who it was, for `.named`.
    name: []const u8 = "",
    operation: []const u8,
    transition: []const u8,
    /// A record's title, a file's path, a type's or plugin's name; empty for a record gone.
    subject: []const u8,
    /// The record it was made to, when that still exists.
    record: []const u8 = "",
};

/// How many entries are read for each change shown: repeats fold into one.
const changes_read_factor: u32 = 8;

/// The newest changes to the site among the operations `names`, up to
/// `limit`: the same change made again and again is one. For administrators, as `List` is.
pub fn recent_changes(ctx: *Ctx, names: []const []const u8, limit: u32) Error![]const Change {
    std.debug.assert(limit > 0 and limit <= store.activity.list_max / changes_read_factor);
    std.debug.assert(names.len > 0);

    const rows = try store.activity.changes(ctx.db, ctx.arena, names, limit * changes_read_factor);
    var changes: std.ArrayList(Change) = .empty;
    var previous: ?store.activity.Change = null;

    for (rows) |row| {
        if (changes.items.len == limit) {
            break;
        }

        const again = if (previous) |last| same_change(last, row) else false;

        previous = row;

        if (!again) {
            changes.append(ctx.arena, try change_of(ctx, row)) catch return error.OutOfMemory;
        }
    }

    return changes.items;
}

fn same_change(left: store.activity.Change, right: store.activity.Change) bool {
    return std.mem.eql(u8, left.actor, right.actor) and
        std.mem.eql(u8, left.operation, right.operation) and
        std.mem.eql(u8, left.unit, right.unit) and std.mem.eql(u8, left.path, right.path);
}

fn change_of(ctx: *Ctx, row: store.activity.Change) Error!Change {
    std.debug.assert(row.operation.len > 0);
    std.debug.assert(row.actor.len > 0);

    var change: Change = .{
        .at = row.at,
        .who = .named,
        .operation = row.operation,
        .transition = row.transition,
        .subject = if (row.path.len > 0) row.path else after_colon(row.unit),
    };

    const merged = std.mem.eql(u8, row.operation, "merge.accept");

    if (std.mem.startsWith(u8, row.unit, "record:") and !merged) {
        const found = store.records.get(ctx.db, ctx.arena, after_colon(row.unit)) catch {
            return error.Failed;
        };

        change.subject = if (found) |record| record.title else "";
        change.record = if (found) |record| record.id else "";
    }

    try fill_who(ctx, row.actor, &change);

    return change;
}

/// `actor_of`'s word for who it was, as a name.
fn fill_who(ctx: *Ctx, actor: []const u8, change: *Change) Error!void {
    std.debug.assert(actor.len > 0);
    std.debug.assert(change.who == .named);

    if (std.mem.eql(u8, actor, "system")) {
        change.who = .operator;

        return;
    }

    if (std.mem.startsWith(u8, actor, "token:")) {
        const found = store.devices.find(ctx.db, ctx.arena, after_colon(actor)) catch {
            return error.Failed;
        };

        change.name = if (found) |device| device.name else actor;

        return;
    }

    if (std.mem.indexOfScalar(u8, actor, ':') != null) {
        change.name = after_colon(actor);

        return;
    }

    if (std.mem.eql(u8, actor, ctx.caller.user_id() orelse "")) {
        change.who = .you;

        return;
    }

    const found = store.users.find_by_id(ctx.db, ctx.arena, actor) catch return error.Failed;

    change.name = if (found) |account| account.user.display_name else actor;
}

fn after_colon(text: []const u8) []const u8 {
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse return text;

    return text[colon + 1 ..];
}

fn write_activity(ctx: *Ctx, entry: *const Entry) Error!?sdk.trail.Logged {
    std.debug.assert(entry.operation.len > 0);
    std.debug.assert(ctx.db.transaction_depth >= 1);

    try store.activity.append(ctx.db, .{
        .id = 0,
        .at = ctx.now_ms,
        .actor = try actor_of(ctx),
        .app = ctx.app,
        .operation = entry.operation,
        .input = try masked_input(ctx, entry),
        .units = try json_of(ctx, try units_of(ctx, entry.events, entry.units)),
        .calls = try json_of(ctx, entry.calls),
    });

    const id = ctx.db.last_insert_rowid();

    // A copy's write changes what merging it would bring: its diff is merged again, kept as
    // it is built (`server/merge/kept.zig`).
    if (ctx.on_copy and !ctx.reading and !std.mem.eql(u8, ctx.job, "merge_diff")) {
        try @import("job.zig").enqueue_once(ctx, "merge_diff", @import("merge.zig").Diffing{});
    }

    const logged = try logged_error(ctx, entry.operation, entry.lines);
    const error_id = if (logged) |found| found.entry else 0;

    try append_lines(ctx, entry.operation, entry.lines, id, error_id);

    return logged;
}

/// What a read that answered, or a queued run, logged: after it ends, outside any
/// transaction, so a failure to write is reported, never raised.
fn write_lines(ctx: *Ctx, call: []const u8, lines: []const sdk.trail.Line) ?sdk.trail.Logged {
    std.debug.assert(call.len > 0);
    std.debug.assert(lines.len > 0);

    if (db.held(ctx.db)) {
        return null;
    }

    const logged = logged_error(ctx, call, lines) catch |err| {
        std.log.warn("plugin log: {s} not written: {s}", .{ call, @errorName(err) });
        return null;
    };
    const error_id = if (logged) |found| found.entry else 0;

    append_lines(ctx, call, lines, 0, error_id) catch |err| {
        std.log.warn("plugin log: {s} not written: {s}", .{ call, @errorName(err) });
    };

    return logged;
}

/// A call that answered but logged an `.err` line is in the Error log too: error `Logged`,
/// its first such line the message. Answers the entry; null when nothing logged an error.
fn logged_error(
    ctx: *Ctx,
    call: []const u8,
    lines: []const sdk.trail.Line,
) Error!?sdk.trail.Logged {
    std.debug.assert(call.len > 0);
    std.debug.assert(lines.len <= sdk.trail.lines_max + 1);

    const first = for (lines) |line| {
        if (line.level == .err) {
            break line;
        }
    } else {
        return null;
    };

    try store.errors.append(ctx.db, .{
        .id = 0,
        .at = ctx.now_ms,
        .actor = std.fmt.allocPrint(ctx.arena, "plugin:{s}", .{first.plugin}) catch
            return error.OutOfMemory,
        .app = ctx.app,
        .operation = call,
        .input = "",
        .calls = "[]",
        .@"error" = "Logged",
        .message = first.text,
        .failed_in = "",
    });

    return .{
        .what = call,
        .plugin = first.plugin,
        .error_name = "Logged",
        .message = first.text,
        .caller = caller_kind(ctx),
        .at = ctx.now_ms,
        .entry = ctx.db.last_insert_rowid(),
    };
}

/// The kind of caller `publr.errors.Failed` names: `job` for queued work.
fn caller_kind(ctx: *const Ctx) []const u8 {
    std.debug.assert(ctx.now_ms >= 0);

    if (ctx.job.len > 0) {
        return "job";
    }

    return @tagName(ctx.caller);
}

fn append_lines(
    ctx: *Ctx,
    call: []const u8,
    lines: []const sdk.trail.Line,
    activity_id: i64,
    error_id: i64,
) Error!void {
    std.debug.assert(call.len > 0);
    std.debug.assert(activity_id >= 0 and error_id >= 0);

    for (lines) |line| {
        try store.plugin_log.append(ctx.db, .{
            .id = 0,
            .at = ctx.now_ms,
            .plugin = line.plugin,
            .level = @tagName(line.level),
            .line = line.text,
            .call = call,
            .activity = activity_id,
            .@"error" = error_id,
        });
    }
}

/// The lines that went with a page of either log, in one read.
pub fn lines_of(
    ctx: *Ctx,
    comptime entries: store.plugin_log.Entries,
    rows: anytype,
) Error![]const store.plugin_log.Row {
    std.debug.assert(rows.len <= store.activity.list_max);

    if (rows.len == 0) {
        return &.{};
    }

    // Rows come newest first.
    const oldest = rows[rows.len - 1].id;

    return store.plugin_log.of_entries(ctx.db, ctx.arena, entries, oldest, rows[0].id);
}

/// The lines of one entry, out of a page's.
pub fn lines_for(
    ctx: *Ctx,
    logged: []const store.plugin_log.Row,
    entries: store.plugin_log.Entries,
    id: i64,
) Error![]const Line {
    std.debug.assert(id > 0);

    var lines: std.ArrayList(Line) = .empty;

    for (logged) |row| {
        const of = switch (entries) {
            .activity => row.activity,
            .@"error" => row.@"error",
        };

        if (of == id) {
            lines.append(ctx.arena, .{
                .plugin = row.plugin,
                .level = row.level,
                .line = row.line,
            }) catch return error.OutOfMemory;
        }
    }

    return lines.items;
}

/// After the rollback, outside any transaction: a failure to write is reported, never
/// raised, since the call has already failed. A call that ran its memory out is logged
/// all the same, in memory of the entry's own (`write_reserved`).
fn write_failure(ctx: *Ctx, entry: *const Entry) ?sdk.trail.Logged {
    std.debug.assert(entry.operation.len > 0);
    std.debug.assert(entry.error_name.len > 0);

    if (db.held(ctx.db)) {
        return null;
    }

    const failed = if (append_failure(ctx, entry)) |logged| return logged else |err| err;

    if (failed == error.OutOfMemory) {
        if (write_reserved(ctx, entry)) |logged| {
            return logged;
        } else |err| {
            std.log.warn("error log: {s} not written: {t}", .{ entry.operation, err });
            return null;
        }
    }

    std.log.warn("error log: {s} not written: {t}", .{ entry.operation, failed });

    return null;
}

/// The room an entry is written in when the call's memory is gone: on the stack, never
/// the call's arena. Its input is kept when short, else named by its size.
const reserved_bytes: u32 = 32 * 1024;
const reserved_input_max: u32 = 2 * 1024;

fn write_reserved(ctx: *Ctx, entry: *const Entry) Error!sdk.trail.Logged {
    std.debug.assert(entry.operation.len > 0);
    std.debug.assert(reserved_input_max < reserved_bytes / 4);

    var buffer: [reserved_bytes]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    const arena = ctx.arena;

    ctx.arena = fixed.allocator();
    defer ctx.arena = arena;

    // A record call's input may carry what a vault seals: telling would read its type,
    // more than this room holds, so it is not kept.
    const record_call = std.mem.startsWith(u8, entry.operation, "record.");
    const short = entry.input.len <= reserved_input_max and !record_call;
    const input = if (short)
        try kept_input(ctx.arena, try model.secret.masked(ctx.arena, entry.input, entry.secret))
    else
        try std.fmt.allocPrint(ctx.arena, "Input of {d} bytes, not kept: the call ran out " ++
            "of memory", .{entry.input.len});
    // Dropped error: a call list longer than this room holds is left out, the entry kept.
    const calls = json_of(ctx, entry.calls) catch "[]";

    return append_row(ctx, entry, input, calls);
}

fn append_failure(ctx: *Ctx, entry: *const Entry) Error!sdk.trail.Logged {
    std.debug.assert(entry.operation.len > 0);

    return append_row(ctx, entry, try masked_input(ctx, entry), try json_of(ctx, entry.calls));
}

fn append_row(
    ctx: *Ctx,
    entry: *const Entry,
    input: []const u8,
    calls: []const u8,
) Error!sdk.trail.Logged {
    std.debug.assert(entry.operation.len > 0);
    std.debug.assert(entry.error_name.len > 0);

    try store.errors.append(ctx.db, .{
        .id = 0,
        .at = ctx.now_ms,
        .actor = try actor_of(ctx),
        .app = ctx.app,
        .operation = entry.operation,
        .input = input,
        .calls = calls,
        .@"error" = entry.error_name,
        .message = entry.message,
        .failed_in = entry.failed_in,
    });

    const id = ctx.db.last_insert_rowid();

    try append_lines(ctx, entry.operation, entry.lines, 0, id);

    return .{
        .what = if (entry.failed_in.len > 0) entry.failed_in else entry.operation,
        .plugin = ctx.plugin,
        .error_name = entry.error_name,
        .message = entry.message,
        .caller = caller_kind(ctx),
        .at = ctx.now_ms,
        .entry = id,
    };
}

/// A logged input as a value: null when the call had none, the mark as text when the
/// whole input was masked.
pub fn input_of(ctx: *Ctx, logged: []const u8) Error!?sdk.operation.Json {
    std.debug.assert(ctx.now_ms >= 0);
    std.debug.assert(logged.len <= std.math.maxInt(u32));

    if (logged.len == 0) {
        return null;
    }

    // A logged input cut short is no JSON: kept as the text it is.
    if (logged[0] == '{' or logged[0] == '[') {
        return try sdk.operation.Json.from_form(ctx.arena, logged);
    }

    return try sdk.operation.Json.of(ctx.arena, logged);
}

fn masked_input(ctx: *Ctx, entry: *const Entry) Error![]const u8 {
    std.debug.assert(entry.secret.len <= 64);

    const declared = if (try sealed_record(ctx, entry))
        try std.mem.concat(ctx.arena, []const u8, &.{ entry.secret, &sealed_parts })
    else
        entry.secret;
    const masked = try model.secret.masked(ctx.arena, entry.input, declared);

    return kept_input(ctx.arena, masked);
}

/// The parts of a record call's input that carry its values: masked like secrets when its
/// type is in a vault, so the log never holds what the database keeps sealed.
const sealed_parts = [_][]const u8{ "document", "documents", "changes", "values" };

/// The type a record call names: its `type`, else the type of the record its `id` names.
fn type_named(ctx: *Ctx, input: std.json.Value) Error!?[]const u8 {
    std.debug.assert(input == .object);

    if (input.object.get("type")) |given| {
        if (given == .string and given.string.len > 0) {
            return given.string;
        }
    }

    const id = input.object.get("id") orelse return null;

    if (id != .string) {
        return null;
    }

    const row = try store.records.get(ctx.db, ctx.arena, id.string) orelse return null;

    return row.type_id;
}

/// Whether the call is a record's whose type is in a vault (named by `type`, or by the
/// record its `id` names). What cannot be told counts as sealed: the log masks rather than
/// keeps a value the database seals; a type that cannot be read is an error, never "not
/// sealed".
fn sealed_record(ctx: *Ctx, entry: *const Entry) Error!bool {
    std.debug.assert(entry.operation.len > 0);

    if (!std.mem.startsWith(u8, entry.operation, "record.") or entry.input.len == 0) {
        return false;
    }

    const json = std.json;
    // JSON at the edge: the call's input as the activity log keeps it.
    const parsed = json.parseFromSliceLeaky(json.Value, ctx.arena, entry.input, .{}) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else true;
    };

    if (parsed != .object) {
        return false;
    }

    const definitions = @import("record.zig").domain.definition;
    const type_of = try type_named(ctx, parsed) orelse return false;
    const type_row = try definitions.find(ctx, type_of) orelse return false;
    return @import("document/sealing.zig").seals_any(type_row.def);
}

/// The most of a call's input a log entry keeps, in bytes: a bulk call's whole input
/// (`project.put` with thousands of records) would make every entry megabytes.
pub const input_kept_max = 64 * 1024;

/// The masked input as logged: whole up to `input_kept_max`, past it a note with the full
/// size and the input's start, cut where a character starts. The note is text, never JSON,
/// so a reader shows it as it is.
fn kept_input(arena: std.mem.Allocator, input: []const u8) error{OutOfMemory}![]const u8 {
    std.debug.assert(input.len <= std.math.maxInt(u32));

    if (input.len <= input_kept_max) {
        return input;
    }

    var end: usize = input_kept_max;

    while (end > 0 and (input[end] & 0xC0) == 0x80) {
        end -= 1;
    }

    return std.fmt.allocPrint(
        arena,
        "Input of {d} bytes, the first {d} kept: {s}",
        .{ input.len, end, input[0..end] },
    );
}

test "logs: a bulk call's input is kept up to its first 64 KiB, with its size" {
    const arena = std.testing.allocator;

    const small = "{\"a\":1}";
    try std.testing.expectEqualStrings(small, try kept_input(arena, small));

    const big = try arena.alloc(u8, input_kept_max + 10);
    defer arena.free(big);
    @memset(big, 'x');
    big[0] = '[';
    // A two-byte character across the cut is left out whole.
    big[input_kept_max - 1] = 0xC5;
    big[input_kept_max] = 0x82;

    const kept = try kept_input(arena, big);
    defer arena.free(kept);

    const note = std.fmt.comptimePrint("Input of {d} bytes, the first {d} kept: ", .{
        input_kept_max + 10,
        input_kept_max - 1,
    });
    try std.testing.expect(std.mem.startsWith(u8, kept, note));
    try std.testing.expectEqual(note.len + input_kept_max - 1, kept.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(kept[note.len..]));
}

/// Who called: a user's id, `system`, `anonymous`, `plugin:<name>`, `token:<id>`.
pub fn actor_of(ctx: *Ctx) Error![]const u8 {
    std.debug.assert(ctx.now_ms >= 0);

    // A job's run is the author of its changes, whoever it runs as.
    if (ctx.job.len > 0) {
        return std.fmt.allocPrint(ctx.arena, "job:{s}", .{ctx.job}) catch error.OutOfMemory;
    }

    const text = switch (ctx.caller) {
        .anonymous => if (ctx.visitor.len > 0)
            std.fmt.allocPrint(ctx.arena, "visitor:{s}", .{ctx.visitor})
        else
            return "anonymous",
        .system => return "system",
        .user => |user| return user.id,
        .token => |token| std.fmt.allocPrint(ctx.arena, "token:{s}", .{token.id}),
        .plugin => |plugin| std.fmt.allocPrint(ctx.arena, "plugin:{s}", .{plugin.name}),
    };

    return text catch error.OutOfMemory;
}

/// What the call changed, as units, each once, in order: what the writes' `after` hooks and
/// the records' moves said (`changed`), each where its write started, and core's typed
/// events that name something in their payload's first field (`auth.user_created
/// {"user":"u_1"}` is `user:u_1`). A plugin's own events name nothing.
fn units_of(
    ctx: *Ctx,
    events: []const sdk.trail.Emitted,
    changed: []const sdk.trail.Changed,
) Error![]const []const u8 {
    std.debug.assert(events.len <= sdk.trail.events_max);
    std.debug.assert(changed.len <= sdk.trail.events_max);

    var units: Units = .{};
    const placed = ctx.arena.dupe(sdk.trail.Changed, changed) catch return error.OutOfMemory;
    var next: u32 = 0;

    std.mem.sort(sdk.trail.Changed, placed, {}, earlier);

    for (events, 0..) |emitted, position| {
        while (next < placed.len and placed[next].at <= position) : (next += 1) {
            try units.add(ctx, placed[next].unit);
        }

        const prefix = unit_prefix(emitted.name) orelse continue;

        if (emitted.key.len == 0) {
            continue;
        }

        const unit = std.fmt.allocPrint(ctx.arena, "{s}:{s}", .{ prefix, emitted.key }) catch {
            return error.OutOfMemory;
        };

        try units.add(ctx, unit);
    }

    for (placed[next..]) |rest| {
        try units.add(ctx, rest.unit);
    }

    return units.list.items;
}

fn earlier(_: void, one: sdk.trail.Changed, other: sdk.trail.Changed) bool {
    return one.at < other.at;
}

const Units = struct {
    list: std.ArrayList([]const u8) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,

    fn add(units: *Units, ctx: *Ctx, unit: []const u8) Error!void {
        std.debug.assert(unit.len > 0);
        std.debug.assert(units.list.items.len == units.seen.count());

        if (!units.seen.contains(unit)) {
            units.list.append(ctx.arena, unit) catch return error.OutOfMemory;
            units.seen.put(ctx.arena, unit, {}) catch return error.OutOfMemory;
        }
    }
};

/// The units the call's writes changed, kept on its trail where each write started: each
/// write's `publr.after` hook, run as core's.
pub const hooks = core_hooks(&changed_units.hooks(every_kind, keep_unit));

const every_kind = std.enums.values(changed_units.Kind);

fn core_hooks(comptime defined: []const type) [defined.len]type {
    comptime {
        var list: [defined.len]type = undefined;

        std.debug.assert(defined.len > 0);

        for (defined, &list) |Defined, *hook| {
            hook.* = hook_define.Described(Defined, "core", null);
        }

        return list;
    }
}

const hook_define = @import("../publr/plugin/hook_define.zig");
const changed_units = sdk.changed_units;

fn keep_unit(ctx: *Ctx, operation: []const u8, unit: changed_units.Unit) void {
    std.debug.assert(operation.len > 0);
    std.debug.assert(unit.key.len > 0);

    const open = ctx.trail orelse return;
    const text = unit.text(ctx.arena) catch return;

    open.changed(ctx.trail_start, text);
}

/// The unit kind an event names, by its namespace; null for one that changes nothing kept.
fn unit_prefix(emitted: []const u8) ?[]const u8 {
    std.debug.assert(emitted.len > 0);

    const kept = [_][2][]const u8{
        .{ "internal.", "internal" },
        .{ "auth.user_", "user" },
    };

    for (kept) |pair| {
        if (std.mem.startsWith(u8, emitted, pair[0])) {
            return pair[1];
        }
    }

    return null;
}

fn listed(names: []const []const u8, name: []const u8) bool {
    std.debug.assert(name.len > 0);

    for (names) |each| {
        if (std.mem.eql(u8, each, name)) {
            return true;
        }
    }

    return false;
}

pub fn json_of(ctx: *Ctx, names: []const []const u8) Error![]const u8 {
    std.debug.assert(names.len <= sdk.trail.events_max);

    // JSON at the edge: the names as the activity and error logs store them.
    return std.json.Stringify.valueAlloc(ctx.arena, names, .{}) catch error.OutOfMemory;
}

pub fn names_of(ctx: *Ctx, text: []const u8) Error![]const []const u8 {
    std.debug.assert(text.len > 0);

    // JSON at the edge: the names as a log entry stored them.
    return std.json.parseFromSliceLeaky([]const []const u8, ctx.arena, text, .{}) catch |err| {
        if (err == error.OutOfMemory) {
            return error.OutOfMemory;
        }

        // Dropped error: names an older release stored otherwise are shown as none.
        return &.{};
    };
}

/// The most names an entry answers in one list: a log entry is read a page of entries at
/// a time, and a call that touched thousands of units (a trash emptied) still reads.
pub const names_shown_max: u32 = sdk.operation.lists.items_max;

pub const Shown = struct {
    shown: []const []const u8,
    total: u32,
};

/// The first `names_shown_max` of the names `text` keeps, and how many it keeps in all.
pub fn names_shown(ctx: *Ctx, text: []const u8) Error!Shown {
    const names = try names_of(ctx, text);
    const total: u32 = @intCast(names.len);

    std.debug.assert(names_shown_max > 0);

    return .{
        .shown = names[0..@min(names.len, names_shown_max)],
        .total = total,
    };
}

test "secrets: every operation with a field the net catches declares it" {
    const registry = @import("../server/registry.zig");
    var missing: std.ArrayList([]const u8) = .empty;
    defer missing.deinit(std.testing.allocator);

    // Each operation's fields, unrolled: a few branches a field.
    @setEvalBranchQuota(registry.SDK.operations.len * 32);

    inline for (registry.SDK.operations) |Operation| {
        const declared = comptime sdk.trail.secret_of(Operation);

        inline for (
            comptime std.meta.fieldNames(Operation.In),
            comptime std.meta.fieldTypes(Operation.In),
        ) |field_name, FieldType| {
            const text = FieldType == []const u8 or FieldType == ?[]const u8;

            if (text and model.secret.caught(field_name) and !listed(declared, field_name)) {
                try missing.append(std.testing.allocator, Operation.name ++ "." ++ field_name);
            }
        }
    }

    for (missing.items) |name| {
        std.debug.print("undeclared secret: {s}\n", .{name});
    }

    try std.testing.expectEqual(@as(usize, 0), missing.items.len);
}

test "logs: a write and what it set off, secrets masked, failures apart, never changed" {
    const registry = @import("../server/registry.zig");
    const records = @import("record.zig");
    const snapshots = @import("snapshot.zig");
    const content_types = @import("content_type.zig");
    const users = @import("user.zig");
    const errors = @import("errors.zig");
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    try registry.SDK.bootstrap(&system);

    _ = try registry.SDK.dispatch(&system, content_types.Create, .{
        .definition = try model.content_type.read(
            system.arena,
            "{\"handle\":\"note\",\"name\":\"Note\",\"fields\":[" ++
                "{\"name\":\"title\",\"label\":\"Title\",\"kind\":\"string\"," ++
                "\"validation\":{\"required\":true}}]}",
        ),
    });
    const created = try registry.SDK.dispatch(&system, records.Create, .{
        .type = "note",
        .document = .example_of("{\"title\":\"One\"}"),
    });
    _ = try registry.SDK.dispatch(&system, records.Publish, .{
        .id = created.id,
    });
    _ = try registry.SDK.dispatch(&system, records.Save, .{
        .id = created.id,
        .document = .example_of("{\"title\":\"Two\"}"),
    });
    _ = try registry.SDK.dispatch(&system, records.Publish, .{
        .id = created.id,
    });
    _ = try registry.SDK.dispatch(&system, snapshots.Restore, .{
        .id = created.id,
        .seq = 1,
    });

    const restored = try registry.SDK.dispatch(&system, List, .{
        .operation = "snapshot.restore",
    });
    const unit = try std.fmt.allocPrint(system.arena, "record:{s}", .{created.id});

    try std.testing.expectEqual(@as(usize, 1), restored.entries.len);
    try std.testing.expectEqualStrings("system", restored.entries[0].actor);
    try std.testing.expectEqualStrings("record.save", restored.entries[0].calls[0]);
    try std.testing.expect(listed(restored.entries[0].units, unit));

    const saves = try registry.SDK.dispatch(&system, List, .{
        .operation = "record.save",
    });
    try std.testing.expectEqual(@as(usize, 1), saves.entries.len);

    _ = try registry.SDK.dispatch(&system, users.Create, .{
        .email = "ada@example.com",
        .display_name = "Ada",
        .roles = &.{"editor"},
        .password = "correct horse battery",
    });
    const made = try registry.SDK.dispatch(&system, List, .{
        .operation = "user.create",
    });
    const logged_input = (try made.entries[0].input.?.to_text(std.heap.page_allocator));

    try std.testing.expect(std.mem.indexOf(u8, logged_input, "horse") == null);
    try std.testing.expect(std.mem.indexOf(u8, logged_input, model.secret.mark) != null);

    const broken = registry.SDK.dispatch(&system, records.Create, .{
        .type = "note",
        .document = .example_of("{\"title\":7}"),
    });
    try std.testing.expectError(error.Invalid, broken);

    var anonymous = harness.ctx(.anonymous);
    const denied = registry.SDK.dispatch(&anonymous, List, .{});
    try std.testing.expectError(error.Denied, denied);

    const creates = try registry.SDK.dispatch(&system, List, .{
        .operation = "record.create",
    });
    try std.testing.expectEqual(@as(usize, 1), creates.entries.len);

    const failed = try registry.SDK.dispatch(&system, errors.List, .{});
    try std.testing.expectEqual(@as(usize, 2), failed.entries.len);
    try std.testing.expectEqualStrings("Denied", failed.entries[0].@"error");
    try std.testing.expectEqualStrings("activity.list", failed.entries[0].operation);
    try std.testing.expectEqualStrings("record.create", failed.entries[1].operation);
    // Invalid input keeps why: its first problem, named by field.
    try std.testing.expect(std.mem.indexOf(u8, failed.entries[1].message, "title") != null);
}

test "logs: an entry that made thousands of calls and changed thousands of units still reads" {
    const errors = @import("errors.zig");
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    var names: std.ArrayList(u8) = .empty;

    try names.append(system.arena, '[');

    for (0..250) |index| {
        if (index > 0) try names.append(system.arena, ',');
        try names.print(system.arena, "\"record:{d}\"", .{index});
    }

    try names.append(system.arena, ']');

    try store.activity.append(system.db, .{
        .id = 0,
        .at = 1,
        .actor = "system",
        .app = "",
        .operation = "trash.empty",
        .input = "",
        .units = names.items,
        .calls = names.items,
    });
    try store.errors.append(system.db, .{
        .id = 0,
        .at = 1,
        .actor = "system",
        .app = "",
        .operation = "merge.review",
        .input = "",
        .calls = names.items,
        .@"error" = "Invalid",
        .message = "",
        .failed_in = "",
    });

    const done = try registry_sdk().dispatch(&system, List, .{});
    const failed = try registry_sdk().dispatch(&system, errors.List, .{});

    try std.testing.expectEqual(@as(usize, names_shown_max), done.entries[0].units.len);
    try std.testing.expectEqual(@as(u32, 250), done.entries[0].units_total);
    try std.testing.expectEqual(@as(u32, 250), done.entries[0].calls_total);
    try std.testing.expectEqual(@as(usize, names_shown_max), failed.entries[0].calls.len);
    try std.testing.expectEqual(@as(u32, 250), failed.entries[0].calls_total);
}

fn registry_sdk() type {
    return @import("../server/registry.zig").SDK;
}

test {
    _ = @import("activity/tracker_tests.zig");
    _ = @import("activity/units_tests.zig");
    _ = @import("activity/memory_tests.zig");
}
