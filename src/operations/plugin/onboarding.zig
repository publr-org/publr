//! Onboarding steps (`.onboarding` in a plugin's `define`, carried by its manifest), asked
//! in the admin's Set up flow once the plugin is first enabled. Plugins enabled together
//! wait as one flow, in the order they were enabled, each plugin's steps in its order.
//!
//! When it opens depends on who enabled them. A person in the admin: on their next admin
//! page, once their install is done. An agent or a command (a device, `publr plugin build`):
//! the steps wait however many plugins the session enables, until the session says its
//! work is done (`ready`, which `publr done` calls); never one flow per install while it
//! works. A step's option lives on the plugin's settings page too, so the flow is only a
//! way in: a step waits until it is answered in the flow, or left for later (skipped, or
//! the flow closed), which leaves a notification leading back. Kept in core's `settings`:
//! one key per waiting step, one per plugin once asked, and whether the flow opens.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const store = @import("../../store.zig");
const sandboxed_plugin = @import("../../model/sandboxed_plugin.zig");
const reporting = @import("../../sdk/background_work.zig");
const db = @import("../../lib/db.zig");

const Ctx = sdk.Ctx;
const Error = sdk.Error;
const Manifest = sandboxed_plugin.Manifest;

/// `onboarding.<plugin>.<at>`: a step waiting, its value a `Step` as `written` writes it.
const step_prefix = "onboarding.";
/// `onboarding_asked.<plugin>`: its steps were queued once, never again.
const asked_prefix = "onboarding_asked.";
/// Set while steps no one has seen wait and their work is done: the next admin page opens
/// the flow.
const opens_key = "onboarding_opens";

/// Steps waiting at once, at most: as many as `settings.values_under` reads.
pub const steps_max: u32 = store.settings.under_max;
/// A plugin's steps, at most (`publr.plugin.Step`).
pub const plugin_steps_max: u32 = 8;

/// Where the flow is, and where the notification leads.
pub const path = "/admin/plugin-setup";

pub const Step = struct {
    /// When it was queued, then its place among the plugin's steps: the flow's order.
    order: u64,
    /// Not seen in a flow yet: what the flow opening by itself shows.
    fresh: bool,
    plugin: []const u8,
    /// Its place among the plugin's steps, from 1.
    at: u8,
};

/// Queues the plugin's steps the first time it is enabled; enabled again, or updated, it
/// asks nothing more. A manifest with no step marks nothing, so a later version that adds
/// one asks it. Enabled by a person in the admin, the flow opens on their next page; by an
/// agent or a command, it waits for `ready`.
pub fn queue(ctx: *Ctx, manifest: *const Manifest) Error!void {
    std.debug.assert(manifest.name.len > 0);

    const steps = manifest.onboarding;
    const asked = try key_of(ctx.arena, asked_prefix, manifest.name, 0);

    if (steps.len == 0 or steps.len > plugin_steps_max) {
        return;
    }

    if (try store.settings.get(ctx.db, ctx.arena, asked) != null) {
        return;
    }

    for (steps, 1..) |_, at| {
        const order: u64 = @as(u64, @intCast(ctx.now_ms)) * 16 + at;
        const step: Step = .{
            .order = order,
            .fresh = true,
            .plugin = manifest.name,
            .at = @intCast(at),
        };

        const key = try key_of(ctx.arena, step_prefix, step.plugin, step.at);

        try store.settings.set(ctx.db, key, try written(ctx.arena, step), ctx.now_ms);
    }

    try store.settings.set(ctx.db, asked, "1", ctx.now_ms);

    if (ctx.caller.person() != null) {
        try store.settings.set(ctx.db, opens_key, "1", ctx.now_ms);
    }
}

/// The work that enabled plugins is done (`publr done`): steps no one has seen open the
/// flow on the next admin page. Whether any wait.
pub fn ready(ctx: *Ctx) Error!bool {
    std.debug.assert(ctx.now_ms >= 0);

    for (try waiting(ctx.db, ctx.arena)) |step| {
        if (step.fresh) {
            try store.settings.set(ctx.db, opens_key, "1", ctx.now_ms);
            return true;
        }
    }

    return false;
}

/// Forgets the plugin's steps when it is removed: installed again, it asks them again.
pub fn forget(ctx: *Ctx, plugin: []const u8) Error!void {
    std.debug.assert(plugin.len > 0);

    for (try waiting(ctx.db, ctx.arena)) |step| {
        if (std.mem.eql(u8, step.plugin, plugin)) {
            try store.settings.delete(ctx.db, try key_of(ctx.arena, step_prefix, plugin, step.at));
        }
    }

    try store.settings.delete(ctx.db, try key_of(ctx.arena, asked_prefix, plugin, 0));
}

/// Every step waiting, in the flow's order.
pub fn waiting(connection: *db.Db, arena: std.mem.Allocator) Error![]const Step {
    const values = try store.settings.values_under(connection, arena, step_prefix);
    var steps: std.ArrayList(Step) = .empty;

    std.debug.assert(values.len <= steps_max);

    for (values) |value| {
        const step = read(value) orelse continue;

        steps.append(arena, step) catch return error.OutOfMemory;
    }

    std.mem.sort(Step, steps.items, {}, earlier);

    return steps.items;
}

/// Whether the flow opens on the next admin page.
pub fn opens(connection: *db.Db, arena: std.mem.Allocator) Error!bool {
    return try store.settings.get(connection, arena, opens_key) != null;
}

pub const Notice = struct {
    /// The account the notification is for: whoever left steps for later.
    person: []const u8,
    /// In their language.
    title: []const u8,
    text: []const u8,
};

/// The flow closed, finished or skipped: each step in `answered` (`<plugin>.<at>`) waits no
/// more; the rest of `shown` still wait, no longer opening the flow by themselves, and
/// `notice` leads back to them under the bell. The flow opens again only for steps queued
/// since.
pub fn closed(
    ctx: *Ctx,
    shown: []const Step,
    answered: []const []const u8,
    notice: Notice,
) Error!void {
    std.debug.assert(notice.person.len > 0);
    std.debug.assert(shown.len <= steps_max);

    var left: u32 = 0;

    for (shown) |step| {
        const key = try key_of(ctx.arena, step_prefix, step.plugin, step.at);
        const done = for (answered) |one| {
            if (std.mem.eql(u8, key[step_prefix.len..], one)) {
                break true;
            }
        } else false;

        if (done) {
            try store.settings.delete(ctx.db, key);
            continue;
        }

        var kept = step;

        kept.fresh = false;
        left += 1;
        try store.settings.set(ctx.db, key, try written(ctx.arena, kept), ctx.now_ms);
    }

    try closed_flow(ctx, left, notice);
}

/// Stops the flow opening by itself unless steps no one has seen still wait (queued while it
/// was open), and tells `notice` when steps were left.
fn closed_flow(ctx: *Ctx, left: u32, notice: Notice) Error!void {
    std.debug.assert(notice.title.len > 0);

    const fresh = for (try waiting(ctx.db, ctx.arena)) |step| {
        if (step.fresh) {
            break true;
        }
    } else false;

    if (!fresh) {
        try store.settings.delete(ctx.db, opens_key);
    }

    if (left == 0) {
        return;
    }

    _ = try store.notifications.add(ctx.db, .{
        .owner = "",
        .title = notice.title[0..@min(notice.title.len, store.notifications.title_len_max)],
        .text = notice.text[0..@min(notice.text.len, store.notifications.text_len_max)],
        .link = path,
        .for_person = notice.person,
        .now_ms = ctx.now_ms,
    });
    reporting.changed(ctx);
}

/// `<prefix><plugin>`, with `at` past 0 `<prefix><plugin>.<at>`.
fn key_of(
    arena: std.mem.Allocator,
    prefix: []const u8,
    plugin: []const u8,
    at: u8,
) Error![]const u8 {
    std.debug.assert(plugin.len > 0 and plugin.len <= sandboxed_plugin.name_len_max);

    const key = if (at == 0)
        std.fmt.allocPrint(arena, "{s}{s}", .{ prefix, plugin })
    else
        std.fmt.allocPrint(arena, "{s}{s}.{d}", .{ prefix, plugin, at });
    const made = key catch return error.OutOfMemory;

    std.debug.assert(made.len <= store.settings.key_len_max);

    return made;
}

/// `<plugin>.<at>`: how the flow names a step it answered.
pub fn name_of(arena: std.mem.Allocator, step: Step) error{OutOfMemory}![]const u8 {
    std.debug.assert(step.at > 0);

    return std.fmt.allocPrint(arena, "{s}.{d}", .{ step.plugin, step.at });
}

/// `<order> <fresh|seen> <plugin> <at>`.
fn written(arena: std.mem.Allocator, step: Step) Error![]const u8 {
    std.debug.assert(step.plugin.len > 0 and step.at > 0);

    const state = if (step.fresh) "fresh" else "seen";

    return std.fmt.allocPrint(arena, "{d} {s} {s} {d}", .{
        step.order,
        state,
        step.plugin,
        step.at,
    }) catch error.OutOfMemory;
}

/// A kept value as a step; null for one no version of `written` wrote.
fn read(value: []const u8) ?Step {
    std.debug.assert(value.len <= store.settings.value_len_max);

    var parts = std.mem.splitScalar(u8, value, ' ');
    const first = parts.next() orelse return null;
    // Dropped error: a value whose order is not a number is no step; it is passed over.
    const order = std.fmt.parseInt(u64, first, 10) catch return null;
    const state = parts.next() orelse return null;
    const plugin = parts.next() orelse return null;
    const place = parts.next() orelse return null;
    // Dropped error: as with the order, a place that is not a number is no step.
    const at = std.fmt.parseInt(u8, place, 10) catch return null;

    if (plugin.len == 0 or at == 0 or at > plugin_steps_max or parts.next() != null) {
        return null;
    }

    return .{
        .order = order,
        .fresh = std.mem.eql(u8, state, "fresh"),
        .plugin = plugin,
        .at = at,
    };
}

fn earlier(_: void, left: Step, right: Step) bool {
    return left.order < right.order;
}

test "a step reads back as it was written" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const text = try written(arena, .{
        .order = 1_790_000_000_000 * 16 + 1,
        .fresh = true,
        .plugin = "orders",
        .at = 1,
    });
    const step = read(text).?;

    try std.testing.expectEqual(@as(u64, 1_790_000_000_000 * 16 + 1), step.order);
    try std.testing.expect(step.fresh);
    try std.testing.expectEqualStrings("orders", step.plugin);
    try std.testing.expectEqual(@as(u8, 1), step.at);
    try std.testing.expectEqualStrings("orders.1", try name_of(arena, step));
    try std.testing.expect(read("12 seen orders") == null);
    try std.testing.expect(read("12 seen orders currency") == null);
    try std.testing.expect(!read("12 seen orders 2").?.fresh);
}
