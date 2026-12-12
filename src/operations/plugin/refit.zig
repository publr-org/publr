//! Plugins moved to versions this Publr runs: after an update, every enabled plugin that does
//! not run any more takes the version it ran before if that one fits (a step back), or the
//! newest the marketplace has that does. Only those: a plugin that runs is left as it is. The
//! version left behind is kept as its previous one, and what a new version asks that only a
//! person may grant waits for them.

const std = @import("std");
const sdk = @import("../../sdk.zig");
const model = @import("../../model.zig");
const store = @import("../../store.zig");
const catalog = @import("../ai/catalog.zig");
const lifecycle = @import("lifecycle.zig");
const versions = @import("versions.zig");
const state = @import("state.zig");
const fit = @import("fit.zig");
const report = @import("../../lib/report.zig");
const depends_on = @import("../../sdk/plugin/depends_on.zig");
const names = @import("publr_wasm").names;

const Ctx = sdk.Ctx;
const Error = sdk.Error;
const running = @import("../../publr/version.zig").version;

/// How often a moved plugin may bring along another one it needs newer.
const rounds_max: u32 = 8;

pub const Moved = struct {
    name: []const u8,
    from: []const u8,
    to: []const u8,
    /// Its module's, as the plugins folder names it.
    hash: []const u8,
    asks: []const []const u8 = &.{},
};

/// An enabled plugin that does not run, for which nothing that does was found.
pub const Unfit = struct {
    name: []const u8,
    why: []const u8,
};

pub const Refitted = struct {
    moved: []const Moved = &.{},
    unfit: []const Unfit = &.{},
};

/// A plugin on its way to another version, its module checked and stored.
const Replacement = struct {
    row: store.sandboxed_plugins.Row,
    checked: lifecycle.Checked,
};

/// Every enabled plugin that does not run here moved to a version that does, in one write.
/// The plugins are loaded again by the caller. Reaches the marketplace, so it runs apart
/// from any request.
pub fn run(ctx: *Ctx, from: From) Error!Refitted {
    std.debug.assert(ctx.job.len > 0);
    std.debug.assert(from.marketplace);

    return refitted(ctx, from);
}

/// `run` with the modules a check prepared for this release (`<name>.wasm` in `folder`) and
/// nothing asked of the marketplace: before a site serves. Answers how many moved.
pub fn from_folder(ctx: *Ctx, folder: []const u8) Error!u32 {
    std.debug.assert(folder.len > 0);

    const found = try refitted(ctx, .{
        .folder = folder,
        .marketplace = false,
    });

    return @intCast(found.moved.len);
}

/// Where replacements come from: a folder of modules (`<name>.wasm`), each taken in place of
/// the one running, then the marketplace for what still does not run.
pub const From = struct {
    folder: []const u8 = "",
    marketplace: bool = true,
};

fn refitted(ctx: *Ctx, from: From) Error!Refitted {
    // A job runs in a write of its own, kept before anything outside is asked
    // (`sdk/job_write.zig`).
    std.debug.assert(ctx.db.transaction_depth == 0 or ctx.job_write != null);
    std.debug.assert(ctx.now_ms >= 0);

    var unfit: std.ArrayList(Unfit) = .empty;
    var taking: std.ArrayList(Replacement) = .empty;
    const rows = try store.sandboxed_plugins.list(ctx.db, ctx.arena);

    for (rows) |row| {
        const problem = problem_of(ctx, row);

        if (problem.len == 0 and !try offers(ctx, row, from)) {
            continue;
        }

        const found = replacement(ctx, row, from) catch |err| {
            try unfit.append(ctx.arena, .{
                .name = row.name,
                .why = try said(ctx, problem, err),
            });
            continue;
        };

        try taking.append(ctx.arena, found);
    }

    try bring_along(ctx, rows, &taking, from);

    return .{
        .moved = try take(ctx, taking.items),
        .unfit = unfit.items,
    };
}

/// Every enabled plugin that does not run here put back on the version it ran before, when
/// that one fits: after a step back, with nothing asked of the marketplace. Answers how many.
pub fn step_back(ctx: *Ctx) Error!u32 {
    std.debug.assert(ctx.now_ms >= 0);

    var count: u32 = 0;

    for (try store.sandboxed_plugins.list(ctx.db, ctx.arena)) |row| {
        if (problem_of(ctx, row).len == 0 or !try previous_fits(ctx, row)) {
            continue;
        }

        var transaction = try ctx.db.transaction();
        errdefer transaction.rollback();

        _ = try versions.rollback(ctx, row.name);
        try transaction.commit();
        count += 1;
    }

    return count;
}

/// Every enabled plugin built for a Publr after `to` put back on the version it ran before,
/// when that one was built for `to` or an earlier one; answers how many.
pub fn leave_for(ctx: *Ctx, to: []const u8) Error!u32 {
    std.debug.assert(to.len > 0);

    var count: u32 = 0;

    for (try store.sandboxed_plugins.list(ctx.db, ctx.arena)) |row| {
        const before = row.previous_manifest orelse continue;
        const runs = model.plugin_fit.new_enough;

        if (!row.enabled or runs(try minimum_of(ctx, row.manifest), to) or
            !runs(try minimum_of(ctx, before), to))
        {
            continue;
        }

        var transaction = try ctx.db.transaction();
        errdefer transaction.rollback();

        _ = try versions.rollback(ctx, row.name);
        try transaction.commit();
        count += 1;
    }

    return count;
}

/// The Publr the plugin was built with, from its manifest; empty when it names none.
fn minimum_of(ctx: *Ctx, manifest: []const u8) Error![]const u8 {
    std.debug.assert(manifest.len > 0);

    // JSON at the edge: an installed plugin's manifest as its row stores it.
    const needs = std.json.parseFromSliceLeaky(fit.Needs, ctx.arena, manifest, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Invalid,
    };

    return needs.minimum_publr;
}

fn problem_of(ctx: *Ctx, row: store.sandboxed_plugins.Row) []const u8 {
    std.debug.assert(row.name.len > 0);

    const sandboxed = ctx.sandboxed_plugins orelse return "";

    return if (row.enabled) sandboxed.problem(row.name) else "";
}

fn previous_fits(ctx: *Ctx, row: store.sandboxed_plugins.Row) Error!bool {
    std.debug.assert(row.name.len > 0);

    const hash = row.previous_hash orelse return false;
    const manifest = row.previous_manifest orelse return false;
    const module = (try lifecycle.sandboxed(ctx)).module(ctx.arena, hash) catch |err| {
        return if (err == error.NotFound) false else err;
    };
    const imported = names.imported_functions(ctx.arena, module, "env") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    // JSON at the edge: an installed plugin's manifest as its row stores it.
    const needs = std.json.parseFromSliceLeaky(fit.Needs, ctx.arena, manifest, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    const whole = try fit.with_imports(ctx.arena, needs, imported);

    return try fit.refusal(ctx.arena, whole) == null;
}

/// The module `row`'s plugin moves to: the one prepared, or the marketplace's newest this
/// Publr runs, when the plugin installed is the marketplace's too.
fn replacement(
    ctx: *Ctx,
    row: store.sandboxed_plugins.Row,
    from: From,
) Error!Replacement {
    std.debug.assert(row.name.len > 0);

    if (try offers(ctx, row, from)) {
        return .{
            .row = row,
            .checked = try lifecycle.stage(ctx, try offered_path(ctx, from, row.name), true),
        };
    }

    if (!from.marketplace) {
        return ctx.fail(none_yet);
    }

    const entry = catalog.entry_of(try catalog.read(ctx), row.name) orelse
        return ctx.fail(own_build);

    if (!try catalog.published(ctx, entry, row.version, row.hash)) {
        return ctx.fail(own_build);
    }

    const newest = try catalog.chosen(ctx, entry, "");
    const runs = newest.needs_publr.len == 0 and newest.module.len > 0;

    if (!runs or std.mem.eql(u8, newest.version, row.version)) {
        return ctx.fail(none_yet);
    }

    return .{
        .row = row,
        .checked = try catalog.stage(ctx, newest),
    };
}

fn offered_path(ctx: *Ctx, from: From, name: []const u8) Error![]const u8 {
    std.debug.assert(from.folder.len > 0);
    std.debug.assert(name.len > 0);

    return std.fmt.allocPrint(ctx.arena, "{s}/{s}.wasm", .{ from.folder, name });
}

/// Whether the folder holds another module of an enabled plugin than the one it runs.
fn offers(ctx: *Ctx, row: store.sandboxed_plugins.Row, from: From) Error!bool {
    std.debug.assert(row.name.len > 0);

    if (from.folder.len == 0 or !row.enabled) {
        return false;
    }

    const allocator = std.heap.page_allocator;
    const path = try offered_path(ctx, from, row.name);
    const limit: std.Io.Limit = .limited(model.sandboxed_plugin.bytes_max);
    const bytes = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, allocator, limit) catch |err| {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.FileNotFound => false,
            else => error.Unavailable,
        };
    };
    defer allocator.free(bytes);
    var digest: [32]u8 = undefined;

    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});

    return !std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), row.hash);
}

/// The site builds it itself: only whoever has its source can build it again.
const own_build: sdk.operation.Failure = .{
    .name = "OwnBuild",
    .status = 409,
    .message = "It is the site's own plugin, not one from Publr's marketplace: build it " ++
        "again for Publr " ++ running ++ ".",
};

const none_yet: sdk.operation.Failure = .{
    .name = "NoVersionYet",
    .status = 409,
    .message = "Publr's marketplace has no version of it for Publr " ++ running ++ " yet.",
};

/// Plugins that run as they are, but not with the versions the others move to: each moved
/// with them.
fn bring_along(
    ctx: *Ctx,
    rows: []const store.sandboxed_plugins.Row,
    taking: *std.ArrayList(Replacement),
    from: From,
) Error!void {
    std.debug.assert(taking.items.len <= rows.len);

    var round: u32 = 0;

    while (round < rounds_max) : (round += 1) {
        const before = taking.items.len;

        for (0..before) |index| {
            for (taking.items[index].checked.manifest.depends_on) |text| {
                const wanted = depends_on.parse(text);
                const row = row_of(rows, wanted.name) orelse continue;
                const enough = depends_on.satisfies(row.version, wanted.range);

                if (enough or taken(taking.items, wanted.name)) {
                    continue;
                }

                // Dropped error: left as it is; the check then says what does not fit.
                const found = replacement(ctx, row, from) catch |err| {
                    if (err == error.OutOfMemory) {
                        return err;
                    }

                    ctx.failure = null;
                    continue;
                };

                try taking.append(ctx.arena, found);
            }
        }

        if (taking.items.len == before) {
            return;
        }
    }
}

/// All of them taking over together: a plugin and the one it needs never pass each other.
fn take(ctx: *Ctx, taking: []const Replacement) Error![]const Moved {
    std.debug.assert(taking.len <= model.sandboxed_plugin.sandboxed_plugins_max);

    if (taking.len == 0) {
        return &.{};
    }

    const moved = try ctx.arena.alloc(Moved, taking.len);
    var transaction = try ctx.db.transaction();
    errdefer transaction.rollback();

    for (taking, moved) |one, *shown| {
        _ = try lifecycle.add(ctx, one.checked);

        const before = try state.decode(ctx.arena, one.row);
        const decoded = try versions.move(ctx, one.row.name);

        shown.* = .{
            .name = one.row.name,
            .from = one.row.version,
            .to = decoded.row.version,
            .hash = decoded.row.hash,
            .asks = try waiting(ctx, &before, &decoded),
        };
    }

    try transaction.commit();

    for (moved) |one| {
        report.info("publr: plugin {s} moved from {s} to {s}, the version for this Publr\n", .{
            one.name,
            one.from,
            one.to,
        });
    }

    return moved;
}

/// What the version asks that waits for a person and the one before never asked.
fn waiting(
    ctx: *Ctx,
    before: *const state.Decoded,
    decoded: *const state.Decoded,
) Error![]const []const u8 {
    std.debug.assert(decoded.row.name.len > 0);

    const asked_before = try lifecycle.requests(ctx, &before.manifest);

    var asks: std.ArrayList([]const u8) = .empty;
    const requests = try state.requests_of(
        ctx.arena,
        &decoded.manifest,
        decoded.granted,
        decoded.denied,
        decoded.grants,
    );

    for (requests) |request| {
        if (request.state == .pending and !asks_for(asked_before, request.key)) {
            try asks.append(ctx.arena, request.sentence);
        }
    }

    return asks.items;
}

fn asks_for(requests: []const model.sandboxed_plugin.Request, key: []const u8) bool {
    std.debug.assert(key.len > 0);

    for (requests) |request| {
        if (std.mem.eql(u8, request.key, key)) {
            return true;
        }
    }

    return false;
}

fn row_of(
    rows: []const store.sandboxed_plugins.Row,
    name: []const u8,
) ?store.sandboxed_plugins.Row {
    std.debug.assert(name.len > 0);

    for (rows) |row| {
        if (row.enabled and std.mem.eql(u8, row.name, name)) {
            return row;
        }
    }

    return null;
}

fn taken(taking: []const Replacement, name: []const u8) bool {
    std.debug.assert(name.len > 0);

    for (taking) |one| {
        if (std.mem.eql(u8, one.row.name, name)) {
            return true;
        }
    }

    return false;
}

/// What stops the plugin, then why nothing replaces it.
fn said(ctx: *Ctx, problem: []const u8, err: Error) Error![]const u8 {
    std.debug.assert(problem.len <= 1 << 16);

    if (err == error.OutOfMemory) {
        return error.OutOfMemory;
    }

    const why = if (ctx.failure) |failure| failure.message else @errorName(err);

    ctx.failure = null;

    return std.fmt.allocPrint(ctx.arena, "{s} {s}", .{ problem, why });
}

/// The `plugin_refit` job, queued as a release takes a site over with nothing prepared.
pub fn refit_job(ctx: *Ctx, in: struct {}) Error!void {
    std.debug.assert(ctx.job.len > 0);

    _ = in;

    const found = try run(ctx, .{});

    for (found.unfit) |one| {
        std.log.warn("plugin {s} stays off: {s}", .{ one.name, one.why });
    }
}

test "the job runs in the write the worker opens around it" {
    const SDK = @import("../../server/registry.zig").SDK;
    const JobWrite = @import("../../sdk/job_write.zig").JobWrite;
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var ctx = harness.ctx(.system);
    try SDK.bootstrap(&ctx);

    ctx.job = "core.plugin_refit";

    var write = try JobWrite.open(&ctx, &SDK.emit_event);

    ctx.job_write = &write;
    defer ctx.job_write = null;

    try std.testing.expectEqual(1, ctx.db.transaction_depth);
    try refit_job(&ctx, .{});
    try std.testing.expectEqual(null, write.close(&ctx, true));
}
