//! A file sealed in a site vault as it is written: a run of pieces at a time, from a buffer
//! of its own outside the call's memory, so a file of any size the library takes seals in
//! a MiB, never whole.
const std = @import("std");
const files_module = @import("../../lib/files.zig");
const sealed_file = @import("../../model/sealed_file.zig");

/// Pieces sealed before they are written, one run at a time.
const pieces_per_run: u32 = 16;
const run_bytes: u32 = pieces_per_run * (sealed_file.piece_bytes + sealed_file.tag_bytes) +
    sealed_file.head_size(sealed_file.meta_max);

comptime {
    // A file the library takes, sealed, still fits where files are kept.
    const most = sealed_file.sealed_size(files_module.bytes_max, sealed_file.meta_max);

    std.debug.assert(most <= files_module.stored_bytes_max);
}

/// `bytes` and their `meta` sealed for the holder of `vault_key`, written as the file `key`
/// (any file there is replaced). On failure nothing is left there.
pub fn write(
    io: std.Io,
    files: files_module.Files,
    key: []const u8,
    vault_key: sealed_file.Key,
    meta: []const u8,
    bytes: []const u8,
) files_module.Error!void {
    std.debug.assert(meta.len <= sealed_file.meta_max);
    std.debug.assert(bytes.len > 0 and bytes.len <= files_module.bytes_max);

    const buffer = try std.heap.page_allocator.alloc(u8, run_bytes);
    defer std.heap.page_allocator.free(buffer);
    errdefer files.remove(.files, key);

    var file_key: sealed_file.Key = undefined;
    defer std.crypto.secureZero(u8, &file_key);

    const head_len = sealed_file.head_size(@intCast(meta.len));

    sealed_file.seal_head(io, vault_key, meta, buffer[0..head_len], &file_key);

    const laid: sealed_file.Head = .{
        .holder = sealed_file.holder_of(vault_key),
        .meta_len = @intCast(meta.len),
        .size = bytes.len,
        .body_at = head_len,
    };
    var filled: u32 = head_len;
    var written: u64 = 0;
    var index: u64 = 1;

    // Bounded by the pieces of `bytes`: every pass seals one, and the last one stops.
    while (true) : (index += 1) {
        const piece = sealed_file.piece_of(laid, index);
        const sealed_len = piece.len + sealed_file.tag_bytes;

        if (filled + sealed_len > buffer.len) {
            written = try files.append(.files, key, written, buffer[0..filled]);
            filled = 0;
        }

        const from = (index - 1) * sealed_file.piece_bytes;
        const plain = bytes[@intCast(from)..][0..piece.len];

        sealed_file.seal_piece(buffer[filled..][0..sealed_len], plain, file_key, index, piece.last);
        filled += sealed_len;

        if (piece.last) {
            break;
        }
    }

    written = try files.append(.files, key, written, buffer[0..filled]);

    std.debug.assert(written == sealed_file.sealed_size(bytes.len, @intCast(meta.len)));
}

test "a file sealed in runs opens as one sealed whole does" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const key: sealed_file.Key = @splat(5);
    const plain = try allocator.alloc(u8, 40 * sealed_file.piece_bytes + 7);
    defer allocator.free(plain);

    for (plain, 0..) |*byte, index| {
        byte.* = @truncate(index *% 13);
    }

    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var disk = try files_module.Disk.open(io, root);
    defer disk.close();
    const files: files_module.Files = .{
        .disk = &disk,
    };

    try write(io, files, "a/b.sealed", key, "{\"name\":\"b.pdf\"}", plain);

    const stored = try files.read(allocator, .files, "a/b.sealed", files_module.stored_bytes_max);
    defer allocator.free(stored);
    const opened = try sealed_file.open(allocator, key, stored);
    defer allocator.free(opened.meta);
    defer allocator.free(opened.bytes);

    try std.testing.expectEqualStrings("{\"name\":\"b.pdf\"}", opened.meta);
    try std.testing.expectEqualSlices(u8, plain, opened.bytes);
}
