//! One step of `media sync`: the folder walked once, the files the library does not know
//! counted, and a bounded batch of them taken in, each in the scratch and given back.

const std = @import("std");
const sdk = @import("../../../sdk.zig");
const public = @import("../../../publr/operations/media/sync.zig");
const model = @import("../../../model.zig");
const files_module = @import("../../../lib/files.zig");
const library = @import("../library.zig");
const take = @import("take.zig");

const Ctx = sdk.Ctx;
const Error = sdk.Error;
const dropped = files_module.dropped;
const PathBatch = model.path_batch.PathBatch;
const Skipped = public.Skipped;

/// The most bytes of files one batch reads: large files make a batch shorter.
const batch_bytes_max: u64 = 64 << 20;
/// An SVG is cleaned in the call's own memory, kept until the call ends: at most this much
/// of them a batch.
const batch_svg_bytes_max: u64 = 1 << 20;
const walked_max: u32 = 1 << 20;

pub const Step = struct {
    /// Only files past this path, in byte order, are taken.
    after: []const u8 = "",
    /// Read and check every new file, writing nothing.
    check: bool = false,
    /// Take in a batch of the new files.
    take: bool = false,
    /// The most files the batch takes.
    limit: u32 = model.path_batch.paths_max,
};

pub const Stepped = struct {
    /// New files read and checked, added unless only checking.
    accepted: u32 = 0,
    added: u32 = 0,
    skipped: std.ArrayList(Skipped) = .empty,
    skipped_count: u32 = 0,
    /// Files of the batch taken in or skipped.
    taken: u32 = 0,
    /// New files past what the batch took, not read yet.
    left: u32 = 0,
    /// The last path the batch took.
    last: []const u8 = "",

    fn skip(stepped: *Stepped, ctx: *Ctx, path: []const u8, why: []const u8) Error!void {
        std.debug.assert(path.len > 0);
        std.debug.assert(why.len > 0);

        stepped.skipped_count += 1;

        if (stepped.skipped.items.len < public.skipped_listed_max) {
            try stepped.skipped.append(ctx.arena, .{
                .path = try ctx.arena.dupe(u8, path),
                .reason = why,
            });
        }
    }
};

pub fn step(ctx: *Ctx, disk: *files_module.Disk, stepped: *Stepped, given: Step) Error!void {
    std.debug.assert(!(given.check and given.take));
    std.debug.assert(given.limit > 0 and given.limit <= model.path_batch.paths_max);

    const batch = try ctx.arena.create(PathBatch);
    var folders: take.Folders = .{
        .kept = ctx.arena,
    };

    batch.* = .{
        .after = given.after,
        .limit = given.limit,
    };

    try walked(ctx, disk, stepped, batch, &folders, given.check);

    if (given.take) {
        try taken(ctx, disk, stepped, batch, &folders);
    }

    std.debug.assert(stepped.taken <= batch.offered);

    stepped.left = batch.offered - stepped.taken;
}

/// Every file of the folder the library does not know: one left out by its name or size
/// is skipped, the rest checked now (`check`) or offered to the batch.
fn walked(
    ctx: *Ctx,
    disk: *files_module.Disk,
    stepped: *Stepped,
    batch: *PathBatch,
    folders: *take.Folders,
    check: bool,
) Error!void {
    std.debug.assert(batch.len == 0);
    std.debug.assert(walked_max > 0);

    const areas = try take.areas_of(ctx);
    var walk = dropped.Walk.open(disk, ctx.arena) catch |err| return library.fail(err);
    defer walk.close();

    var count: u32 = 0;

    while (count < walked_max) : (count += 1) {
        const next = walk.next() catch |err| return library.fail(err);
        const found = next orelse break;

        if (take.in_area(areas, found.path) or try known(ctx, found.path)) {
            continue;
        }

        if (take.reason_of(found)) |why| {
            try stepped.skip(ctx, found.path, why);
            continue;
        }

        if (check) {
            try examine(ctx, disk, found.path, folders, stepped, true);
            continue;
        }

        batch.offer(found.path, found.size);
    }
}

/// The batch taken in, in path order, until its bytes run past a batch's.
fn taken(
    ctx: *Ctx,
    disk: *files_module.Disk,
    stepped: *Stepped,
    batch: *const PathBatch,
    folders: *take.Folders,
) Error!void {
    std.debug.assert(stepped.taken == 0);
    std.debug.assert(batch.len <= model.path_batch.paths_max);

    var bytes: u64 = 0;
    var svg_bytes: u64 = 0;
    var index: u32 = 0;

    while (index < batch.len) : (index += 1) {
        const path = batch.path_at(index);
        const size = batch.size_at(index);
        const svg = is_svg(path);
        const full = bytes + size > batch_bytes_max or
            (svg and svg_bytes + size > batch_svg_bytes_max);

        if (index > 0 and full) {
            break;
        }

        bytes += size;
        svg_bytes += if (svg) size else 0;

        try examine(ctx, disk, path, folders, stepped, false);

        stepped.taken += 1;
        stepped.last = path;
    }
}

/// One file read, checked and taken in (unless `check`) in the scratch, given back once
/// done: the call keeps only its count, or its path and why it was left out. An SVG is
/// cleaned in the call's memory, which may take more than the scratch holds.
fn examine(
    ctx: *Ctx,
    disk: *files_module.Disk,
    path: []const u8,
    folders: *take.Folders,
    stepped: *Stepped,
    check: bool,
) Error!void {
    std.debug.assert(path.len > 0);
    std.debug.assert(stepped.accepted >= stepped.added);

    const scratch = try ctx.scratch();
    const kept = ctx.arena;
    const begun = scratch.mark();

    if (!is_svg(path)) {
        ctx.arena = scratch.allocator();
    }

    // A failure keeps its scratch: its problems are there.
    const reason = take.take(ctx, disk, path, folders, check) catch |err| {
        ctx.arena = kept;
        return err;
    };

    ctx.arena = kept;
    scratch.rewind(begun);

    if (reason) |why| {
        return stepped.skip(ctx, path, why);
    }

    stepped.accepted += 1;
    stepped.added += @intFromBool(!check);
}

/// Whether the library has the file at `path`, read in the scratch.
fn known(ctx: *Ctx, path: []const u8) Error!bool {
    std.debug.assert(path.len > 0);

    const scratch = try ctx.scratch();
    const kept = ctx.arena;
    const begun = scratch.mark();

    ctx.arena = scratch.allocator();
    defer {
        ctx.arena = kept;
        scratch.rewind(begun);
    }

    return take.known(ctx, path);
}

fn is_svg(path: []const u8) bool {
    std.debug.assert(path.len > 0);

    return std.ascii.endsWithIgnoreCase(path, ".svg");
}

test "sync: a folder of more files than a batch is taken in by one call and its queued work" {
    const encode = @import("../../../lib/image/encode.zig");
    const registry = @import("../../../server/registry.zig");
    const store = @import("../../../store.zig");
    const sync = @import("../sync.zig");
    const media_operations = @import("../../media.zig");
    const io = std.testing.io;
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    const root = try temporary.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);

    var disk = try files_module.Disk.open(io, root);
    defer disk.close();

    var system = harness.ctx(.system);
    system.files = .{
        .disk = &disk,
    };
    try registry.SDK.bootstrap(&system);

    const png = try encode.sample_png(std.testing.allocator, 8, 4);
    defer std.testing.allocator.free(png);

    try disk.root.createDirPath(io, "many");

    var name_buffer: [32]u8 = undefined;

    for (0..130) |number| {
        const name = try std.fmt.bufPrint(&name_buffer, "many/f-{d:0>3}.png", .{number});
        const wrong = number == 5 or number == 120;

        try disk.root.writeFile(io, .{
            .sub_path = name,
            .data = if (wrong) "not a png" else png,
        });
    }

    const first = try registry.SDK.dispatch(&system, sync.Sync, .{});

    // The first hundred by path, one of them wrong; the rest queued.
    try std.testing.expectEqual(@as(u32, 99), first.added);
    try std.testing.expectEqual(@as(u32, 1), first.skipped_count);
    try std.testing.expectEqual(@as(u32, 30), first.queued);
    try std.testing.expectEqual(@as(u32, 129), first.new);
    try std.testing.expect(first.more);
    try std.testing.expect(try store.job_queue.waiting_for(system.db, "publr", sync.job_name));

    // Called again while they are on their way: it takes none itself.
    const meanwhile = try registry.SDK.dispatch(&system, sync.Sync, .{});

    try std.testing.expectEqual(@as(u32, 0), meanwhile.added);
    try std.testing.expectEqual(@as(u32, 31), meanwhile.queued);

    const checked = try registry.SDK.dispatch(&system, sync.Sync, .{
        .check = true,
    });

    try std.testing.expectEqual(@as(u32, 29), checked.queued);
    try std.testing.expectEqual(@as(u32, 2), checked.skipped_count);

    var worker = harness.ctx(.system);
    worker.files = system.files;
    // The queued work runs a second after the call, leaving the site's writes their turn.
    try std.testing.expectEqual(@as(u32, 0), try registry.SDK.jobs.drain(&worker, 8));
    worker.now_ms += 2000;

    try std.testing.expectEqual(@as(u32, 1), try registry.SDK.jobs.drain(&worker, 8));
    try std.testing.expect(!try store.job_queue.waiting_for(system.db, "publr", sync.job_name));

    const done = try registry.SDK.dispatch(&system, sync.Sync, .{
        .check = true,
    });

    try std.testing.expectEqual(@as(u32, 0), done.new);
    try std.testing.expectEqual(@as(u32, 0), done.queued);
    try std.testing.expectEqual(@as(u32, 2), done.skipped_count);

    const listed = try registry.SDK.dispatch(&system, media_operations.List, .{});

    try std.testing.expectEqual(@as(u32, 128), listed.total);
}
