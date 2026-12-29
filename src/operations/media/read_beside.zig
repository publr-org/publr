//! `media.read` on a running server: a resized copy not made yet is made on a thread of its
//! own, never in the call, which would keep every other request waiting for seconds on a
//! large picture. The call answers `BeingMade` until it is cached, and the `publr` command
//! asks again by itself. The thread reads the original and writes the cache, nothing else.
//! A command run with no server makes the copy in the call: nothing else waits there.

const std = @import("std");
const builtin = @import("builtin");
const files_module = @import("../../lib/files.zig");
const making_module = @import("../../lib/files/making.zig");
const image = @import("../../lib/image.zig");
const read = @import("read.zig");

const allocator = std.heap.page_allocator;

pub const Error = files_module.Error || image.Error || error{BeingMade};

/// The copy's bytes, in the arena, null when the file as it is answers; `BeingMade` while a
/// thread makes it.
pub fn copy_bytes(
    arena: std.mem.Allocator,
    files: files_module.Files,
    key: []const u8,
    params: image.Params,
    suffix: []const u8,
) Error!?read.Bytes {
    std.debug.assert(files_module.valid_key(key));
    std.debug.assert(suffix.len > 0);

    // The browser build has no threads: the copy is made in the call.
    if (comptime builtin.single_threaded) {
        return read.copy_bytes(arena, files, key, params, suffix);
    }

    const disk = switch (files) {
        .disk => |disk| disk,
        .deferred => return read.copy_bytes(arena, files, key, params, suffix),
    };

    if (!disk.making.threads) {
        return read.copy_bytes(arena, files, key, params, suffix);
    }

    if (try read.cached(arena, files, key, params, suffix)) |found| {
        if (found == .file) {
            files.close_file(found.file.opened);
        }

        return read.copy_bytes(arena, files, key, params, suffix);
    }

    const name = try read.cache_key(arena, key, suffix);

    switch (disk.making.claim(name)) {
        .making => return error.BeingMade,
        .failed => |failure| return narrowed(failure),
        .full => return read.copy_bytes(arena, files, key, params, suffix),
        .claimed => |slot| {
            if (!started(files, key, params, slot)) {
                disk.making.give_back(slot);
                return read.copy_bytes(arena, files, key, params, suffix);
            }

            return error.BeingMade;
        },
    }
}

/// The failure a thread kept, as this call's own.
fn narrowed(failure: anyerror) Error {
    std.debug.assert(failure != error.BeingMade);
    std.debug.assert(@intFromError(failure) != 0);

    const names = @typeInfo(files_module.Error || image.Error).error_set.error_names.?;

    inline for (names) |member| {
        if (failure == @field(anyerror, member)) {
            return @field(Error, member);
        }
    }

    return error.Storage;
}

/// Whether a thread now makes the copy.
fn started(
    files: files_module.Files,
    key: []const u8,
    params: image.Params,
    slot: *making_module.Slot,
) bool {
    std.debug.assert(files_module.valid_key(key));
    std.debug.assert(slot.name_len > 0);

    // Dropped error: no memory for the job is the call making it itself, which says so.
    const job = allocator.create(Job) catch return false;
    // Dropped error: as above.
    const owned = allocator.dupe(u8, key) catch {
        allocator.destroy(job);
        return false;
    };

    job.* = .{
        .files = files,
        .key = owned,
        .params = params,
        .slot = slot,
    };

    // Dropped error: no thread to be had is the call making it itself.
    const thread = std.Thread.spawn(.{}, Job.run, .{job}) catch {
        job.destroy();
        return false;
    };

    thread.detach();

    return true;
}

const Job = struct {
    files: files_module.Files,
    key: []u8,
    params: image.Params,
    slot: *making_module.Slot,

    fn run(job: *Job) void {
        defer job.destroy();

        std.debug.assert(job.key.len > 0);
        std.debug.assert(job.slot.name_len > 0);

        const made = read.make(allocator, job.files, job.key, job.params, job.slot.name());

        if (made) |done| {
            if (done.copy) |copy| {
                allocator.free(copy.bytes);
            }

            job.slot.finish(if (done.kept) {} else error.Storage);
        } else |err| {
            job.slot.finish(err);
        }
    }

    fn destroy(job: *Job) void {
        std.debug.assert(job.key.len > 0);

        allocator.free(job.key);
        allocator.destroy(job);
    }
};
