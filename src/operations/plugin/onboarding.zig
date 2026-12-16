//! Onboarding steps: the form pages a plugin marks `.setup`, asked in the admin's Set up
//! flow once the plugin is first enabled. Plugins enabled together wait as one flow, in the
//! order they were enabled and each plugin's pages in its order. A step stays on its page
//! too, so the flow is only a way in: a step waits until it is answered there, or skipped
//! with the whole flow, which leaves a notification leading back. Kept in core's `settings`:
//! one key per waiting step, one per plugin once asked, and whether the flow opens on the
//! next admin page.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const store = @import("../../store.zig");
const sandboxed_plugin = @import("../../model/sandboxed_plugin.zig");
const reporting = @import("../../sdk/background_work.zig");
const db = @import("../../lib/db.zig");

const Ctx = sdk.Ctx;
const Error = sdk.Error;
const Manifest = sandboxed_plugin.Manifest;

/// `onboarding.<plugin>.<path>`: a step waiting, its value a `Step` as `written` writes it.
const step_prefix = "onboarding.";
/// `onboarding_asked.<plugin>`: its steps were queued once, never again.
const asked_prefix = "onboarding_asked.";
/// Set while steps no one has seen or skipped wait: the next admin page opens the flow.
const opens_key = "onboarding_opens";

/// Steps waiting at once, at most: as many as `settings.values_under` reads.
pub const steps_max: u32 = store.settings.under_max;

/// Where the flow is, and where the notification leads.
pub const path = "/admin/plugin-setup";

pub const Step = struct {
    /// When it was queued, then its place among the plugin's pages: the flow's order.
    order: u64,
    /// Queued since the flow last closed: what the flow opening by itself shows.
    fresh: bool,
    plugin: []const u8,
    /// The form page that is the step.
    page: []const u8,
};

/// Queues the plugin's steps the first time it is enabled; enabled again, or updated, it
/// asks nothing more. A manifest with no step marks nothing, so a later version that adds
/// one asks it.
pub fn queue(ctx: *Ctx, manifest: *const Manifest) Error!void {
    std.debug.assert(manifest.name.len > 0);
    std.debug.assert(manifest.pages.len <= 64);

    const asked = try key_of(ctx.arena, asked_prefix, manifest.name, "");

    if (try store.settings.get(ctx.db, ctx.arena, asked) != null) {
        return;
    }

    var queued: u32 = 0;

    for (manifest.pages) |page| {
        if (page.setup.len == 0 or page.save.len == 0) {
            continue;
        }

        const order: u64 = @as(u64, @intCast(ctx.now_ms)) * 64 + queued;

        try store.settings.set(
            ctx.db,
            try key_of(ctx.arena, step_prefix, manifest.name, page.path),
            try written(ctx.arena, .{
                .order = order,
                .fresh = true,
                .plugin = manifest.name,
                .page = page.path,
            }),
            ctx.now_ms,
        );
        queued += 1;
    }

    if (queued > 0) {
        try store.settings.set(ctx.db, asked, "1", ctx.now_ms);
        try store.settings.set(ctx.db, opens_key, "1", ctx.now_ms);
    }
}

/// Forgets the plugin's steps when it is removed: installed again, it asks them again.
pub fn forget(ctx: *Ctx, plugin: []const u8) Error!void {
    std.debug.assert(plugin.len > 0);

    for (try waiting(ctx.db, ctx.arena)) |step| {
        if (std.mem.eql(u8, step.plugin, plugin)) {
            const key = try key_of(ctx.arena, step_prefix, plugin, step.page);

            try store.settings.delete(ctx.db, key);
        }
    }

    try store.settings.delete(ctx.db, try key_of(ctx.arena, asked_prefix, plugin, ""));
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

/// Whether the flow opens on the next admin page: steps no one has seen or skipped wait.
pub fn opens(connection: *db.Db, arena: std.mem.Allocator) Error!bool {
    return try store.settings.get(connection, arena, opens_key) != null;
}

/// The step is answered: it waits no more. The last one answered closes the flow.
pub fn answered(ctx: *Ctx, plugin: []const u8, page: []const u8) Error!void {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(page.len > 0);

    try store.settings.delete(ctx.db, try key_of(ctx.arena, step_prefix, plugin, page));

    for (try waiting(ctx.db, ctx.arena)) |step| {
        if (step.fresh) {
            return;
        }
    }

    try store.settings.delete(ctx.db, opens_key);
}

pub const Notice = struct {
    /// The account the notification is for: whoever skipped.
    person: []const u8,
    /// In their language.
    title: []const u8,
    text: []const u8,
};

/// The flow is skipped: the steps still wait, no longer opening the flow by themselves,
/// and `notice` leads back to them under the bell. Nothing waiting sends nothing.
pub fn skip(ctx: *Ctx, notice: Notice) Error!void {
    std.debug.assert(notice.person.len > 0);
    std.debug.assert(notice.title.len > 0);

    const steps = try waiting(ctx.db, ctx.arena);

    for (steps) |step| {
        if (!step.fresh) {
            continue;
        }

        var kept = step;

        kept.fresh = false;
        try store.settings.set(
            ctx.db,
            try key_of(ctx.arena, step_prefix, step.plugin, step.page),
            try written(ctx.arena, kept),
            ctx.now_ms,
        );
    }

    try store.settings.delete(ctx.db, opens_key);

    if (steps.len == 0) {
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

fn key_of(
    arena: std.mem.Allocator,
    prefix: []const u8,
    plugin: []const u8,
    page: []const u8,
) Error![]const u8 {
    std.debug.assert(plugin.len > 0 and plugin.len <= sandboxed_plugin.name_len_max);

    const key = if (page.len == 0)
        std.fmt.allocPrint(arena, "{s}{s}", .{ prefix, plugin })
    else
        std.fmt.allocPrint(arena, "{s}{s}.{s}", .{ prefix, plugin, page });
    const made = key catch return error.OutOfMemory;

    std.debug.assert(made.len <= store.settings.key_len_max);

    return made;
}

/// `<order> <fresh|seen> <plugin> <page>`.
fn written(arena: std.mem.Allocator, step: Step) Error![]const u8 {
    std.debug.assert(step.plugin.len > 0 and step.page.len > 0);

    const state = if (step.fresh) "fresh" else "seen";

    return std.fmt.allocPrint(arena, "{d} {s} {s} {s}", .{
        step.order,
        state,
        step.plugin,
        step.page,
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
    const page = parts.next() orelse return null;

    if (plugin.len == 0 or page.len == 0 or parts.next() != null) {
        return null;
    }

    return .{
        .order = order,
        .fresh = std.mem.eql(u8, state, "fresh"),
        .plugin = plugin,
        .page = page,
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
        .order = 1_790_000_000_000 * 64 + 1,
        .fresh = true,
        .plugin = "orders",
        .page = "currency",
    });
    const step = read(text).?;

    try std.testing.expectEqual(@as(u64, 1_790_000_000_000 * 64 + 1), step.order);
    try std.testing.expect(step.fresh);
    try std.testing.expectEqualStrings("orders", step.plugin);
    try std.testing.expectEqualStrings("currency", step.page);
    try std.testing.expect(read("12 seen orders") == null);
    try std.testing.expect(!read("12 seen orders currency").?.fresh);
}
