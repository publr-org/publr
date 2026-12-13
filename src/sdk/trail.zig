//! What one top-level call did, gathered while it runs: the calls it set off inside, the
//! events they raised, and where it failed. The core's activity and error logs are written
//! from it (`Log`, a seam the registry fills); the SDK only gathers, it stores nothing.

const std = @import("std");
const Ctx = @import("context.zig").Ctx;
const operation = @import("operation.zig");

pub const calls_max: u32 = 1024;
pub const events_max: u32 = 4096;
/// The lines one call or one queued run keeps: past it, one more says how many were left out.
pub const lines_max: u32 = 100;
pub const line_bytes_max: u32 = 1024;

pub const Level = enum { info, warn, err };

/// A line a plugin logged: `ctx.log`.
pub const Line = struct {
    plugin: []const u8,
    level: Level,
    text: []const u8,
};

/// An event emitted during the call, by name, with what its payload names.
pub const Emitted = struct {
    name: []const u8,
    /// The payload's first field when it is text (`{"user":"u_1"}` names `u_1`); empty for
    /// any other payload. The payload itself is never kept: a call that emits thousands of
    /// events keeps a name and an id for each.
    key: []const u8,
};

/// A unit a write changed, as an `after` hook on it said (`plugin:shelf`): `at`, how many
/// events the trail held when that write started, keeps it in order among them.
pub const Changed = struct {
    at: u32,
    unit: []const u8,
};

/// A finished top-level call, as the log receives it.
pub const Entry = struct {
    operation: []const u8,
    /// The input as JSON, before any masking: the log masks it.
    input: []const u8,
    /// The input fields the operation declares secret.
    secret: []const []const u8,
    calls: []const []const u8,
    events: []const Emitted,
    units: []const Changed = &.{},
    /// Set for a refused or failed call.
    error_name: []const u8 = "",
    message: []const u8 = "",
    /// The inner operation the failure came from, when it came from one.
    failed_in: []const u8 = "",
    /// What plugins logged during the call.
    lines: []const Line = &.{},
};

/// Where finished calls go: `activity` inside a write's transaction just before it commits,
/// `failure` after a refused or rolled-back call, outside any transaction.
/// `lines`: what a call that left no entry logged (a read that answered) or what a queued
/// run logged (`call` is `job:<plugin>.<name>`), after it ends. Each answers the Error log
/// entry it wrote, if any, for `publr.errors.Failed`.
pub const Log = struct {
    activity: *const fn (*Ctx, *const Entry) operation.Error!?Logged,
    failure: *const fn (*Ctx, *const Entry) ?Logged,
    lines: *const fn (*Ctx, call: []const u8, lines: []const Line) ?Logged,
};

/// An Error log entry as `publr.errors.Failed` carries it.
pub const Logged = @import("error_events.zig").Failed.Payload;

/// What plugins logged during one top-level call (`root`, its operation id) or one queued
/// run (`root` 0), on `Ctx.lines` while it runs.
pub const Lines = struct {
    root: u64,
    /// The call's or run's arena: a line logged in an inner call is copied here.
    arena: std.mem.Allocator,
    items: std.ArrayList(Line) = .empty,
    left_out: u32 = 0,
    /// Set once the lines went with the call's activity or error entry.
    stored: bool = false,

    pub fn add(lines: *Lines, line: Line) void {
        std.debug.assert(line.plugin.len > 0);
        std.debug.assert(lines.items.items.len <= lines_max);

        if (lines.items.items.len == lines_max) {
            lines.left_out += 1;
            return;
        }

        const copy: Line = .{
            .plugin = lines.arena.dupe(u8, line.plugin) catch return,
            .level = line.level,
            .text = lines.arena.dupe(u8, cut(line.text)) catch return,
        };

        lines.items.append(lines.arena, copy) catch return;
    }

    /// The lines as stored: one more at the end when some were left out.
    pub fn kept(lines: *const Lines) []const Line {
        std.debug.assert(lines.items.items.len <= lines_max);
        std.debug.assert(lines.left_out == 0 or lines.items.items.len == lines_max);

        if (lines.left_out == 0) {
            return lines.items.items;
        }

        const last = lines.items.items[lines.items.items.len - 1];
        const said = std.fmt.allocPrint(lines.arena, "{d} more lines left out", .{
            lines.left_out,
        }) catch return lines.items.items;
        const all = lines.arena.alloc(Line, lines.items.items.len + 1) catch
            return lines.items.items;

        @memcpy(all[0..lines.items.items.len], lines.items.items);
        all[lines.items.items.len] = .{
            .plugin = last.plugin,
            .level = .warn,
            .text = said,
        };

        return all;
    }

    /// `text` up to `line_bytes_max`, never inside a character.
    fn cut(text: []const u8) []const u8 {
        if (text.len <= line_bytes_max) {
            return text;
        }

        var end: usize = line_bytes_max;

        while (end > 0 and text[end] & 0xC0 == 0x80) {
            end -= 1;
        }

        std.debug.assert(end <= line_bytes_max);

        return text[0..end];
    }
};

/// A line said to whoever looks after the site: kept with the call it was said in, for the
/// Error log, else in the server's own log (what runs outside a call). Never an answer: a
/// visitor reads neither.
pub fn say(lines: ?*Lines, line: Line) void {
    std.debug.assert(line.plugin.len > 0);
    std.debug.assert(line.text.len > 0);

    if (lines) |kept| {
        return kept.add(line);
    }

    switch (line.level) {
        .info => std.log.info("plugin {s}: {s}", .{ line.plugin, line.text }),
        .warn => std.log.warn("plugin {s}: {s}", .{ line.plugin, line.text }),
        .err => std.log.err("plugin {s}: {s}", .{ line.plugin, line.text }),
    }
}

/// `plugin` asked for `name`, another plugin's, which is switched off, and `why`: kept in the
/// trail, for the Error log when the call fails of it (a plugin may well go on without), and
/// where no call is open (a queued run) said as a line of it.
pub fn switched_off(ctx: *const Ctx, plugin: []const u8, name: []const u8, why: []const u8) void {
    var buffer: [line_bytes_max]u8 = undefined;
    // Dropped error: best-effort wording, one too long says the reason alone.
    const text = std.fmt.bufPrint(&buffer, "{s} is switched off: {s}", .{ name, why }) catch why;

    std.debug.assert(name.len > 0);
    std.debug.assert(why.len > 0);

    if (ctx.trail) |trail| {
        return trail.refused_off(name, text);
    }

    say(ctx.lines, .{
        .plugin = plugin,
        .level = .warn,
        .text = text,
    });
}

/// What a failed call said, copied into `arena`: its failure's message, else its first
/// problem (`name: name must be 1 to 50 characters`), else nothing.
fn said_of(arena: std.mem.Allocator, ctx: *const Ctx) []const u8 {
    std.debug.assert(ctx.now_ms >= 0);

    if (ctx.failure) |failure| {
        return arena.dupe(u8, failure.message) catch "";
    }

    if (ctx.problems.len == 0) {
        return "";
    }

    const first = ctx.problems[0];

    return std.fmt.allocPrint(arena, "{s}: {s}", .{ first.field, first.message }) catch "";
}

/// What was asked for, and that it is switched off, and why, in words.
pub const SwitchedOff = struct {
    name: []const u8,
    text: []const u8,
};

pub const Trail = struct {
    /// The top-level call's operation id.
    root: u64,
    /// The top-level call's arena: an inner call may run on a scratch given back before the
    /// trail is read, so what it adds is copied here.
    arena: std.mem.Allocator,
    calls: std.ArrayList([]const u8) = .empty,
    events: std.ArrayList(Emitted) = .empty,
    units: std.ArrayList(Changed) = .empty,
    failed_in: []const u8 = "",
    message: []const u8 = "",
    /// The last of another plugin's operations or records asked for while switched off.
    off: ?SwitchedOff = null,
    /// What plugins log during the call, set when the trail opens; a queued run's own
    /// lines stand instead when the call runs inside one.
    lines: ?Lines = null,

    /// An inner call finished: kept by name, and the first failure with its message.
    pub fn called(trail: *Trail, ctx: *Ctx, name: []const u8, failed: bool) void {
        std.debug.assert(name.len > 0);
        std.debug.assert(trail.root != 0);

        const kept = trail.arena.dupe(u8, name) catch return;

        if (trail.calls.items.len < calls_max) {
            trail.calls.append(trail.arena, kept) catch return;
        }

        if (failed and trail.failed_in.len == 0) {
            trail.failed_in = kept;
            trail.message = said_of(trail.arena, ctx);
        }
    }

    /// Another plugin's `name` was asked for and is switched off, which `text` says.
    fn refused_off(trail: *Trail, name: []const u8, text: []const u8) void {
        std.debug.assert(name.len > 0);
        std.debug.assert(text.len > 0);

        // A loop that goes on without it asks many times: kept once.
        if (trail.off) |off| {
            if (std.mem.eql(u8, off.text, text)) {
                return;
            }
        }

        // Dropped error: best-effort wording for the log; the call is refused all the same.
        const kept = trail.arena.dupe(u8, name) catch return;

        trail.off = .{
            .name = kept,
            // Dropped error: as above.
            .text = trail.arena.dupe(u8, text) catch return,
        };
    }

    /// An event emitted during the call: its name and what its payload names
    /// (`Emitted.key`) are kept, copied here.
    pub fn emitted(trail: *Trail, name: []const u8, key: []const u8) void {
        std.debug.assert(name.len > 0);
        std.debug.assert(trail.root != 0);

        if (trail.events.items.len < events_max) {
            const kept: Emitted = .{
                .name = trail.arena.dupe(u8, name) catch return,
                .key = if (key.len > 0) trail.arena.dupe(u8, key) catch return else "",
            };

            trail.events.append(trail.arena, kept) catch return;
        }
    }

    /// Where the next event goes: what a write starting now passes to `changed`.
    pub fn mark(trail: *const Trail) u32 {
        std.debug.assert(trail.root != 0);
        std.debug.assert(trail.events.items.len <= events_max);

        return @intCast(trail.events.items.len);
    }

    pub fn changed(trail: *Trail, at: u32, unit: []const u8) void {
        std.debug.assert(unit.len > 0);
        std.debug.assert(at <= trail.events.items.len);

        if (trail.units.items.len < events_max) {
            const kept: Changed = .{
                .at = at,
                .unit = trail.arena.dupe(u8, unit) catch return,
            };

            trail.units.append(trail.arena, kept) catch return;
        }
    }

    pub fn entry(
        trail: *const Trail,
        name: []const u8,
        input: []const u8,
        secret: []const []const u8,
    ) Entry {
        std.debug.assert(name.len > 0);
        std.debug.assert(trail.root != 0);

        return .{
            .operation = name,
            .input = input,
            .secret = secret,
            .calls = trail.calls.items,
            .events = trail.events.items,
            .units = trail.units.items,
            .failed_in = trail.failed_in,
            .message = trail.message,
        };
    }
};

/// The input fields an operation declares secret: `pub const secret = .{"password"}`.
pub fn secret_of(comptime Operation: type) []const []const u8 {
    comptime {
        if (!@hasDecl(Operation, "secret")) {
            return &.{};
        }

        var names: [Operation.secret.len][]const u8 = undefined;

        for (Operation.secret, 0..) |field, index| {
            std.debug.assert(@hasField(Operation.In, field));
            names[index] = field;
        }

        const kept = names;

        return &kept;
    }
}

test "lines: bounded per call, the rest counted, long ones cut at a character" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var lines: Lines = .{
        .root = 1,
        .arena = arena_state.allocator(),
    };
    const long = repeated(line_bytes_max, "ł");

    lines.add(.{
        .plugin = "shop",
        .level = .info,
        .text = long,
    });

    try std.testing.expectEqual(@as(usize, line_bytes_max), lines.items.items[0].text.len);

    for (0..lines_max + 2) |_| {
        lines.add(.{
            .plugin = "shop",
            .level = .info,
            .text = "Receipt queued",
        });
    }

    const kept = lines.kept();

    try std.testing.expectEqual(@as(usize, lines_max + 1), kept.len);
    try std.testing.expectEqualStrings("3 more lines left out", kept[lines_max].text);
}

/// `text` written `count` times over.
inline fn repeated(comptime count: u32, comptime text: []const u8) *const [count * text.len]u8 {
    const copies: [count][text.len]u8 = @splat(text[0..text.len].*);
    return @ptrCast(&copies);
}
