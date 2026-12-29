//! A resized copy not made yet is made on a thread of its own while its request waits
//! (`Context.after`): a large picture takes the processor for seconds, and every other
//! request is answered meanwhile. The thread reads the original and writes the copy into
//! the cache, nothing else: the database and the request stay on the loop. Once it is
//! done the request is routed again and finds the copy cached, or, when the cache would
//! not keep it, the bytes the thread made. Where nothing can wait (the browser build, its
//! files kept by the worker) the copy is made at once, as before.

const std = @import("std");
const http = @import("../../lib/http.zig");
const files_module = @import("../../lib/files.zig");
const image = @import("../../lib/image.zig");
const media = @import("../../operations/media.zig");

const allocator = std.heap.page_allocator;
const name_len_max: u32 = 512;

pub const Error = files_module.Error || image.Error || error{Busy};

/// The copy to send, or null when the request now waits for it: the handler returns.
pub fn copy(
    ctx: *http.Context,
    files: files_module.Files,
    key: []const u8,
    params: image.Params,
    suffix: []const u8,
) Error!?media.read.Copy {
    std.debug.assert(files_module.valid_key(key));
    std.debug.assert(suffix.len > 0);

    const name = try media.read.cache_key(ctx.arena, key, suffix);

    const worked = worked_for(ctx, name);

    if (worked) |job| {
        if (try job.answer()) |made| {
            return made;
        }
    }

    if (try media.read.cached(ctx.arena, files, key, params, suffix)) |found| {
        return found;
    }

    // Made and yet not found (the cache cleared meanwhile): made here, never waited for again.
    if (worked != null or files != .disk or name.len > name_len_max or key.len > name_len_max) {
        return try media.read.copy(ctx.arena, files, key, params, suffix);
    }

    const job = try Job.create(files, key, name, params);

    if (try waited(ctx, job)) {
        return null;
    }

    return try media.read.copy(ctx.arena, files, key, params, suffix);
}

/// The job this request waited for, when it made this copy.
fn worked_for(ctx: *const http.Context, name: []const u8) ?*const Job {
    std.debug.assert(name.len > 0);
    std.debug.assert(files_module.valid_key(name));

    const work = ctx.worked() orelse return null;
    const job = Job.of(work) orelse return null;

    return if (std.mem.eql(u8, job.name(), name)) job else null;
}

/// Whether the request waits for `job`; when it does not, the job is gone.
fn waited(ctx: *http.Context, job: *Job) error{Busy}!bool {
    std.debug.assert(job.outcome == null);
    std.debug.assert(job.made == null);

    const parked = ctx.after(&job.work) catch |err| {
        job.destroy();
        return err;
    };

    if (!parked) {
        job.destroy();
    }

    return parked;
}

const Job = struct {
    work: http.Work = .{
        .run = &run,
        .release = &release,
    },
    files: files_module.Files,
    params: image.Params,
    key_buffer: [name_len_max]u8 = undefined,
    key_len: u32,
    name_buffer: [name_len_max]u8 = undefined,
    name_len: u32,
    /// Set by the thread: null until it has run, then what came of it.
    outcome: ?Error!void = null,
    /// The copy, kept here when the cache would not keep it.
    made: ?image.Processed = null,
    /// Whether no copy was made as the file as it is answers.
    original: bool = false,

    fn create(
        files: files_module.Files,
        key: []const u8,
        cached_as: []const u8,
        params: image.Params,
    ) error{OutOfMemory}!*Job {
        std.debug.assert(key.len <= name_len_max);
        std.debug.assert(cached_as.len <= name_len_max);

        const job = try allocator.create(Job);

        job.* = .{
            .files = files,
            .params = params,
            .key_len = @intCast(key.len),
            .name_len = @intCast(cached_as.len),
        };
        @memcpy(job.key_buffer[0..key.len], key);
        @memcpy(job.name_buffer[0..cached_as.len], cached_as);
        // Two requests for one copy wait for one thread making it.
        job.work.key = job.name();

        return job;
    }

    /// The job behind a work, when it is one of these.
    fn of(work: *http.Work) ?*Job {
        if (work.run != &run) {
            return null;
        }

        return @fieldParentPtr("work", work);
    }

    fn name(job: *const Job) []const u8 {
        std.debug.assert(job.name_len <= name_len_max);
        std.debug.assert(job.name_len > 0);

        return job.name_buffer[0..job.name_len];
    }

    /// What the request routed again sends: the bytes kept here; null when the cache has them.
    fn answer(job: *const Job) Error!?media.read.Copy {
        std.debug.assert(job.outcome != null);
        std.debug.assert(job.name_len > 0);

        try job.outcome.?;

        if (job.original) {
            return .original;
        }

        const made = job.made orelse return null;

        return .{
            .bytes = .{
                .bytes = made.bytes,
                .mime_type = made.format.mime_type(),
            },
        };
    }

    fn run(work: *http.Work) void {
        const job: *Job = @fieldParentPtr("work", work);

        std.debug.assert(job.outcome == null);
        std.debug.assert(job.key_len > 0);

        const key = job.key_buffer[0..job.key_len];
        const params = job.params;

        if (media.read.make(allocator, job.files, key, params, job.name())) |made| {
            job.original = made.copy == null;

            if (made.kept) {
                if (made.copy) |kept| {
                    allocator.free(kept.bytes);
                }
            } else {
                job.made = made.copy;
            }

            job.outcome = {};
        } else |err| {
            job.outcome = err;
        }
    }

    fn release(work: *http.Work) void {
        const job: *Job = @fieldParentPtr("work", work);

        std.debug.assert(job.name_len > 0);

        job.destroy();
    }

    fn destroy(job: *Job) void {
        std.debug.assert(job.key_len > 0);

        if (job.made) |made| {
            allocator.free(made.bytes);
        }

        allocator.destroy(job);
    }
};
