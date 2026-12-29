//! Files kept by key beside the database: the media library's originals, the pieces of an
//! upload on its way in, and resized copies. Natively they are a folder on disk; in the
//! browser the service worker keeps them in OPFS and the module never touches them itself
//! (`files/deferred.zig`): it asks for a file it lacks and is run again with it, and what it
//! writes goes out with the response.

const std = @import("std");
const builtin = @import("builtin");
pub const kept_elsewhere = @import("files/deferred.zig");
pub const Deferred = kept_elsewhere.Deferred;
const disk = @import("files/disk.zig");
const file_key = @import("../publr/model/file_key.zig");
pub const dropped = @import("files/dropped.zig");

pub const Disk = disk.Disk;

/// The largest file kept: an upload, or an original read back. Natively a file is sent from
/// disk a piece at a time and never held whole to be served. The browser build keeps 32 MiB:
/// its worker hands a file over into the module's memory whole, and that memory never
/// shrinks, where an iPhone stops a service worker growing far past it.
pub const bytes_max: u32 = if (builtin.cpu.arch.isWasm()) 32 << 20 else 128 << 20;
/// `bytes_max` in words, for the messages that name it: "128 MiB".
pub const bytes_max_text = std.fmt.comptimePrint("{d} MiB", .{bytes_max >> 20});
/// The most a file may take where it is kept: `bytes_max` and room for it sealed in a vault
/// (a tag every 64 KiB, its head and name). Whoever takes a file in holds it to `bytes_max`.
pub const stored_bytes_max: u32 = bytes_max + (1 << 20);
pub const key_len_max = file_key.key_len_max;
pub const segments_max = file_key.segments_max;
pub const valid_key = file_key.valid_key;

/// Where a file lives: an original, an upload arriving in pieces, a resized copy that can
/// be thrown away and made again, or an original set aside in the trash until it is
/// restored or emptied (on disk only).
pub const Area = enum(u8) { files, incoming, cache, trash };

pub const Error = error{
    /// No file under that key.
    NotFound,
    /// The browser's worker has not handed the file over yet; the request runs again with it.
    Needed,
    /// A piece that does not start where the upload ends.
    OutOfOrder,
    TooLarge,
    InvalidKey,
    /// The disk refused: full, gone, no permission.
    Storage,
    OutOfMemory,
};

/// A file open for reading, and how large it is.
pub const Opened = struct {
    handle: std.Io.File.Handle,
    size: u64,
};

pub const Files = union(enum) {
    disk: *Disk,
    deferred: *Deferred,

    /// The whole file, from `allocator`, up to `limit` bytes.
    pub fn read(
        files: Files,
        allocator: std.mem.Allocator,
        area: Area,
        key: []const u8,
        limit: u32,
    ) Error![]u8 {
        std.debug.assert(limit > 0 and limit <= stored_bytes_max);

        if (!valid_key(key)) {
            return error.InvalidKey;
        }

        return switch (files) {
            .disk => |stored| stored.read(allocator, area, key, limit),
            .deferred => |deferred| deferred.read(allocator, area, key, limit),
        };
    }

    /// `len` bytes of the file from `offset`, into the caller's `buffer`.
    pub fn read_range(
        files: Files,
        area: Area,
        key: []const u8,
        offset: u64,
        buffer: []u8,
    ) Error![]u8 {
        std.debug.assert(buffer.len > 0 and buffer.len <= bytes_max);

        if (!valid_key(key)) {
            return error.InvalidKey;
        }

        return switch (files) {
            .disk => |stored| stored.read_range(area, key, offset, buffer),
            .deferred => |deferred| deferred.read_range(area, key, offset, buffer),
        };
    }

    /// The file, open for reading where it is kept, to be sent from there a piece at a time:
    /// on disk only, null where the browser's worker keeps it. The caller owns the handle
    /// (a response sending it closes it).
    pub fn open_file(files: Files, area: Area, key: []const u8) Error!?Opened {
        std.debug.assert(key.len > 0);

        if (!valid_key(key)) {
            return error.InvalidKey;
        }

        return switch (files) {
            .disk => |stored| try stored.open_file(area, key),
            .deferred => null,
        };
    }

    /// Closes a file `open_file` opened that is not sent after all.
    pub fn close_file(files: Files, opened: Opened) void {
        std.debug.assert(files == .disk);
        std.debug.assert(opened.size <= std.math.maxInt(i64));

        const file: std.Io.File = .{
            .handle = opened.handle,
            .flags = .{
                .nonblocking = false,
            },
        };

        file.close(files.disk.io);
    }

    /// Creates or replaces the file.
    pub fn write(files: Files, area: Area, key: []const u8, bytes: []const u8) Error!void {
        std.debug.assert(bytes.len <= stored_bytes_max);

        if (!valid_key(key)) {
            return error.InvalidKey;
        }

        return switch (files) {
            .disk => |stored| stored.write(area, key, bytes),
            .deferred => |deferred| deferred.write(area, key, bytes),
        };
    }

    /// Adds a piece at `offset`: 0 starts the file afresh, any other must be where it ends.
    /// Answers the file's size after it.
    pub fn append(
        files: Files,
        area: Area,
        key: []const u8,
        offset: u64,
        bytes: []const u8,
    ) Error!u64 {
        std.debug.assert(bytes.len <= stored_bytes_max);

        if (!valid_key(key)) {
            return error.InvalidKey;
        }

        if (offset + bytes.len > stored_bytes_max) {
            return error.TooLarge;
        }

        const size = switch (files) {
            .disk => |stored| try stored.append(area, key, offset, bytes),
            .deferred => |deferred| try deferred.append(area, key, offset, bytes),
        };

        std.debug.assert(size == offset + bytes.len);

        return size;
    }

    /// Moves the file between areas without reading it (on disk only: the browser's files
    /// stay where they are and are named instead).
    pub fn move(files: Files, from: Area, to: Area, key: []const u8) Error!void {
        std.debug.assert(key.len > 0);
        std.debug.assert(from != to);

        if (!valid_key(key)) {
            return error.InvalidKey;
        }

        switch (files) {
            .disk => |stored| try stored.move(from, to, key),
            .deferred => {},
        }
    }

    /// Removes the file; one already gone is fine.
    pub fn remove(files: Files, area: Area, key: []const u8) void {
        std.debug.assert(key.len > 0);

        if (!valid_key(key)) {
            return;
        }

        switch (files) {
            .disk => |stored| stored.remove(area, key),
            .deferred => |deferred| deferred.remove(area, key),
        }
    }

    /// Removes every resized copy made from `key`: the cache's files named after its stem.
    pub fn clear_copies(files: Files, key: []const u8) void {
        std.debug.assert(key.len > 0);

        if (!valid_key(key)) {
            return;
        }

        switch (files) {
            .disk => |stored| stored.clear_copies(key),
            .deferred => {},
        }
    }

    /// Whether resized copies are kept: on disk, never in the browser.
    pub fn caches(files: Files) bool {
        const kept = files == .disk;

        std.debug.assert(kept or files == .deferred);

        return kept;
    }
};

/// The part of a key's last segment before its extension: `2026/10/cat-a1b2c3.jpg` is
/// `cat-a1b2c3`.
pub fn stem_of(key: []const u8) []const u8 {
    std.debug.assert(key.len > 0);

    const slash = std.mem.lastIndexOfScalar(u8, key, '/');
    const name = if (slash) |index| key[index + 1 ..] else key;
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse name.len;

    std.debug.assert(dot <= name.len);

    return name[0..dot];
}

test "valid_key: dated names in, anything that escapes out" {
    try std.testing.expect(valid_key("2026/10/cat-a1b2c3.jpg"));
    try std.testing.expect(valid_key("upload_1"));
    try std.testing.expect(!valid_key(""));
    try std.testing.expect(!valid_key("../secret"));
    try std.testing.expect(!valid_key("2026/.hidden"));
    try std.testing.expect(!valid_key("2026//cat.jpg"));
    try std.testing.expect(!valid_key("/cat.jpg"));
    try std.testing.expect(!valid_key("Cat.jpg"));
    try std.testing.expect(!valid_key("a/b/c/d/e"));
    try std.testing.expect(!valid_key("cat\x00.jpg"));
}

test "stem_of: the last segment without its extension" {
    try std.testing.expectEqualStrings("cat-a1b2c3", stem_of("2026/10/cat-a1b2c3.jpg"));
    try std.testing.expectEqualStrings("notes", stem_of("notes"));
    try std.testing.expectEqualStrings("archive.tar", stem_of("archive.tar.gz"));
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("files/making.zig");
}
