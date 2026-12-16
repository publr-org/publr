//! A plugin's versions: a newer module waits as its next version until an administrator
//! applies it; applying keeps the version it replaces as the previous one, to roll back to.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const model = @import("../../model.zig");
const state = @import("state.zig");
const lifecycle = @import("lifecycle.zig");

const Ctx = sdk.Ctx;
const Error = sdk.Error;
const sandboxed_plugin = model.sandboxed_plugin;

/// What a version is granted when it takes over: what the plugin held, what enabling
/// grants (low and medium, available, not denied), and (approving) everything it asks for.
pub fn carried(
    arena: std.mem.Allocator,
    asked: []const sandboxed_plugin.Request,
    held: []const []const u8,
    denied: []const []const u8,
    approve_all: bool,
) Error![]const []const u8 {
    std.debug.assert(asked.len <= sandboxed_plugin.requests_max);
    std.debug.assert(held.len <= sandboxed_plugin.requests_max);

    var granted: std.ArrayList([]const u8) = .empty;

    for (asked) |request| {
        const kept = model.permission.contains(held, request.key);
        const refused = model.permission.contains(denied, request.key);
        const fresh = request.available and request.tier != .high and !refused;
        const approved = approve_all and request.available;

        if (kept or fresh or approved) {
            granted.append(arena, request.key) catch return error.OutOfMemory;
        }
    }

    return granted.items;
}

/// Applies the next version: it runs from now, granted everything it asks for (the
/// administrator reviewed it); the version it replaces becomes the previous one. Applied by
/// a device (an agent), what is new and only a person may grant waits for its person on the
/// device's approval instead, as switching it on would.
pub fn update(ctx: *Ctx, name: []const u8) Error!state.Decoded {
    std.debug.assert(name.len > 0);

    const decoded = try state.load_moving(ctx, name);
    const row = decoded.row;
    const hash = row.next_hash orelse return error.NotFound;
    const text = row.next_manifest orelse return error.NotFound;
    const by_device = ctx.caller == .token;
    var swapped = try take_over(ctx, decoded, .{
        .hash = hash,
        .manifest = text,
        .approve_all = !by_device,
    });

    swapped.row.previous_version = row.version;
    swapped.row.previous_hash = row.hash;
    swapped.row.previous_manifest = row.manifest;
    swapped.row.next_version = null;
    swapped.row.next_hash = null;
    swapped.row.next_manifest = null;
    try state.save(ctx, swapped);

    if (by_device) {
        try ask_person(ctx, &swapped, decoded.denied);
    }

    return swapped;
}

/// Every high request the new version asks for that it was not granted (and nobody refused)
/// put on the device's approval for its person.
fn ask_person(ctx: *Ctx, updated: *const state.Decoded, refused: []const []const u8) Error!void {
    std.debug.assert(ctx.caller == .token);
    std.debug.assert(updated.row.name.len > 0);

    const approval = @import("../approval.zig");

    for (try lifecycle.requests(ctx, &updated.manifest)) |request| {
        const waiting = request.tier == .high and request.available and
            !model.permission.contains(updated.granted, request.key) and
            !model.permission.contains(refused, request.key);

        if (waiting) {
            _ = try approval.divert(ctx, updated.row.name, request, .{
                .key = request.key,
                .on = true,
            });
        }
    }
}

/// Applies the next version as part of an update of Publr (`refit.zig`): nobody reviewed it,
/// so what it asks at high risk and was not granted waits for a person.
pub fn move(ctx: *Ctx, name: []const u8) Error!state.Decoded {
    std.debug.assert(name.len > 0);
    std.debug.assert(ctx.db.transaction_depth >= 1);

    const decoded = try state.load_moving(ctx, name);
    const row = decoded.row;
    var swapped = try take_over(ctx, decoded, .{
        .hash = row.next_hash orelse return error.NotFound,
        .manifest = row.next_manifest orelse return error.NotFound,
        .among_others = true,
    });

    swapped.row.previous_version = row.version;
    swapped.row.previous_hash = row.hash;
    swapped.row.previous_manifest = row.manifest;
    swapped.row.next_version = null;
    swapped.row.next_hash = null;
    swapped.row.next_manifest = null;
    try state.save(ctx, swapped);

    return swapped;
}

/// Goes back to the previous version; the one it leaves becomes the previous in turn, so a
/// roll back can itself be undone.
pub fn rollback(ctx: *Ctx, name: []const u8) Error!state.Decoded {
    std.debug.assert(ctx.now_ms >= 0);

    const decoded = try state.load(ctx, name);
    const row = decoded.row;
    const hash = row.previous_hash orelse return error.NotFound;
    const text = row.previous_manifest orelse return error.NotFound;
    var swapped = try take_over(ctx, decoded, .{
        .hash = hash,
        .manifest = text,
    });

    swapped.row.previous_version = row.version;
    swapped.row.previous_hash = row.hash;
    swapped.row.previous_manifest = row.manifest;
    try state.save(ctx, swapped);

    return swapped;
}

/// Drops the next version; the current one stays.
pub fn cancel_update(ctx: *Ctx, name: []const u8) Error!state.Decoded {
    std.debug.assert(ctx.now_ms >= 0);

    var decoded = try state.load(ctx, name);

    if (decoded.row.next_hash == null) {
        return error.NotFound;
    }

    decoded.row.next_version = null;
    decoded.row.next_hash = null;
    decoded.row.next_manifest = null;
    try state.save(ctx, decoded);

    return decoded;
}

/// The version a plugin takes over with.
const Taking = struct {
    hash: []const u8,
    manifest: []const u8,
    /// Whoever applies it reviewed everything it asks for.
    approve_all: bool = false,
    /// Several plugins move in one write (`refit.zig`): what each needs of the others is
    /// judged once all have moved.
    among_others: bool = false,
};

/// The plugin running `hash` from now: its manifest, its grants carried over, its content
/// types brought up to date when it is enabled. The caller moves the versions around.
fn take_over(ctx: *Ctx, old: state.Decoded, taking: Taking) Error!state.Decoded {
    std.debug.assert(taking.hash.len > 0);
    std.debug.assert(taking.manifest.len > 0);

    const hash = taking.hash;
    const text = taking.manifest;
    const approve_all = taking.approve_all;

    const manifest = try state.parse_manifest(ctx.arena, text);

    if (!std.mem.eql(u8, manifest.name, old.row.name)) {
        return error.Invalid;
    }

    const asked = try lifecycle.requests(ctx, &manifest);
    var decoded = old;

    if (old.row.enabled) {
        if (!taking.among_others) {
            try @import("contracts.zig").check_update(ctx, &manifest);
        }

        try lifecycle.apply_types(ctx, &manifest);
        try lifecycle.reapply_naming(ctx, &manifest);
    }

    decoded.granted = try carried(ctx.arena, asked, old.granted, old.denied, approve_all);
    decoded.grants = try sandboxed_plugin.grants_after(
        ctx.arena,
        old.grants,
        &old.manifest,
        &manifest,
        approve_all,
    );
    decoded.manifest = manifest;
    decoded.row.version = manifest.version;
    decoded.row.hash = hash;
    decoded.row.manifest = text;
    try @import("statuses.zig").leave(ctx, old.row.name, &decoded);

    return decoded;
}
