//! `media sync`: the files put into the media folder by hand, taken in. One call takes a
//! bounded batch, each file in the scratch and given back once taken; queued work takes in
//! the rest a batch a run, each run queuing the next past the last path it took.

const std = @import("std");
const sdk = @import("../../sdk.zig");
const public = @import("../../publr/operations/media/sync.zig");
const store = @import("../../store.zig");
const registry = @import("../../server/registry.zig");
const files_module = @import("../../lib/files.zig");
const jobs = @import("../job.zig");
const library = @import("library.zig");
const take = @import("sync/take.zig");
const stepping = @import("sync/step.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;
const dropped = files_module.dropped;

/// The queued work that takes in what a call leaves, a batch a run.
pub const job_name = "media_sync";
/// The files a call takes in itself before it answers.
const called_batch: u32 = 100;
/// The files one run of the queued work takes in: one write, which holds the site's other
/// writes while it runs.
const queued_batch: u32 = 200;
/// Between two runs: the site's own writes, waiting on the queued work's, get their turn.
const queued_pause_ms: i64 = 1000;

pub const Skipped = public.Skipped;
pub const skipped_listed_max = public.skipped_listed_max;

pub const Sync = struct {
    pub const shape = public.Sync;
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
        std.debug.assert(ctx.db.transaction_depth >= 1);

        const disk = switch (try library.files_of(ctx)) {
            .disk => |disk| disk,
            .deferred => return ctx.fail(no_folder),
        };
        const core = store.job_queue.core;
        const on_its_way = try store.job_queue.waiting_for(ctx.db, core, job_name);
        var stepped: stepping.Stepped = .{};

        try stepping.step(ctx, disk, &stepped, .{
            .check = in.check,
            .take = !in.check and !on_its_way,
            .limit = called_batch,
        });

        if (stepped.taken > 0 and stepped.left > 0) {
            try continue_after(ctx, stepped.last);
        }

        // A check while queued work runs: what it found new is on its way.
        const queued = if (in.check and on_its_way) stepped.accepted else stepped.left;

        return .{
            .new = stepped.accepted + stepped.left,
            .added = stepped.added,
            .missing = try take.missing_of(ctx, disk, in.check),
            .skipped = stepped.skipped.items,
            .skipped_count = stepped.skipped_count,
            .queued = queued,
            .more = queued > 0,
        };
    }
};

const no_folder: sdk.operation.Failure = .{
    .name = "NoFolder",
    .status = 503,
    .message = "Only a server keeps a media folder to put files into",
};

/// What the queued work is given: where the last batch ended.
pub const Continuing = struct {
    /// The last path taken; the run takes the next batch past it.
    after: []const u8,
};

/// The `media_sync` job: the next batch past `after` taken in, and the one after queued
/// while files are left. A folder the server no longer keeps leaves nothing to do.
pub fn sync_job(ctx: *Ctx, in: Continuing) Error!void {
    std.debug.assert(ctx.job.len > 0);
    std.debug.assert(in.after.len > 0);

    const disk = switch (try library.files_of(ctx)) {
        .disk => |disk| disk,
        .deferred => return,
    };
    var stepped: stepping.Stepped = .{};

    try stepping.step(ctx, disk, &stepped, .{
        .after = in.after,
        .take = true,
        .limit = queued_batch,
    });

    if (stepped.left > 0) {
        try continue_after(ctx, stepped.last);
    }
}

fn continue_after(ctx: *Ctx, last: []const u8) Error!void {
    std.debug.assert(last.len > 0);
    std.debug.assert(ctx.db.transaction_depth >= 1);

    try jobs.enqueue_at(ctx, job_name, Continuing{
        .after = last,
    }, ctx.now_ms + queued_pause_ms);
}

test "sync: files put in by hand are checked, taken in, filed by directory, missing marked" {
    const encode = @import("../../lib/image/encode.zig");
    const media_operations = @import("../media.zig");
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    const root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);

    var disk = try files_module.Disk.open(std.testing.io, root);
    defer disk.close();

    var system = harness.ctx(.system);
    system.files = .{
        .disk = &disk,
    };
    try registry.SDK.bootstrap(&system);

    const png = try encode.sample_png(std.testing.allocator, 8, 4);
    defer std.testing.allocator.free(png);

    const io = std.testing.io;

    try disk.root.createDirPath(io, "Photos/Trips");
    try disk.root.writeFile(io, .{
        .sub_path = "Photos/Trips/Beach Day.png",
        .data = png,
    });
    try disk.root.writeFile(io, .{
        .sub_path = "cat.png",
        .data = png,
    });
    try disk.root.writeFile(io, .{
        .sub_path = "notes.docx",
        .data = "words",
    });
    try disk.root.writeFile(io, .{
        .sub_path = "fake.png",
        .data = "not a png",
    });

    const checked = try registry.SDK.dispatch(&system, Sync, .{
        .check = true,
    });

    try std.testing.expectEqual(@as(u32, 2), checked.new);
    try std.testing.expectEqual(@as(u32, 0), checked.added);
    try std.testing.expectEqual(@as(u32, 2), checked.skipped_count);
    try std.testing.expect(!dropped.exists(&disk, "photos/trips/beach-day.png"));

    const synced = try registry.SDK.dispatch(&system, Sync, .{});

    try std.testing.expectEqual(@as(u32, 2), synced.added);
    try std.testing.expectEqual(@as(u32, 2), synced.skipped_count);
    try std.testing.expect(dropped.exists(&disk, "cat.png"));

    const unreviewed = try registry.SDK.dispatch(&system, media_operations.List, .{
        .folder = "unreviewed",
    });

    try std.testing.expectEqual(@as(u32, 2), unreviewed.total);
    try std.testing.expectEqual(@as(u32, 2), unreviewed.unreviewed);
    try std.testing.expectEqual(@as(usize, 2), unreviewed.folders.len);
    try std.testing.expectEqualStrings("Trips", unreviewed.folders[1].name);
    try std.testing.expectEqual(@as(u32, 1), unreviewed.folders[1].count);

    const again = try registry.SDK.dispatch(&system, Sync, .{
        .check = true,
    });

    try std.testing.expectEqual(@as(u32, 0), again.new);

    var cat_id: []const u8 = "";

    for (unreviewed.items) |item| {
        if (std.mem.eql(u8, item.key, "cat.png")) {
            cat_id = item.id;
        }
    }

    try std.testing.expect(cat_id.len > 0);
    try disk.root.deleteFile(io, "cat.png");

    const gone = try registry.SDK.dispatch(&system, Sync, .{});

    try std.testing.expectEqual(@as(u32, 1), gone.missing);
    try std.testing.expect((try registry.SDK.dispatch(&system, media_operations.Get, .{
        .id = cat_id,
    })).media.missing);

    _ = try registry.SDK.dispatch(&system, media_operations.Update, .{
        .id = cat_id,
        .alt = "A cat",
    });

    const left = try registry.SDK.dispatch(&system, media_operations.List, .{});

    try std.testing.expectEqual(@as(u32, 1), left.unreviewed);
}
