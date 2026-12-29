//! `shop-size serve --folder <export> --port <n>`: the export's files over HTTP, as the old
//! shop's server gave its images: `GET /zdjecia/<file>` answers the file, anything else 404.
//! One request at a time, each connection closed after it; for an agent downloading them.
const std = @import("std");

const file_bytes_max: u32 = 128 << 20;
const head_bytes_max: u32 = 16 << 10;

pub fn serve(init: std.process.Init, folder: []const u8, host: []const u8, port: u16) !u8 {
    std.debug.assert(host.len > 0);
    std.debug.assert(head_bytes_max > 0);

    if (folder.len == 0 or port == 0) {
        std.debug.print("usage: shop-size serve --folder <folder> --port <n> [--host <ip>]\n", .{});
        return 2;
    }

    var root = try std.Io.Dir.cwd().openDir(init.io, folder, .{});
    defer root.close(init.io);
    const address = try std.Io.net.IpAddress.parse(host, port);
    var listening = try address.listen(init.io, .{
        .reuse_address = true,
    });
    defer listening.deinit(init.io);

    std.debug.print("serving {s} at http://{s}:{d}/\n", .{ folder, host, port });

    while (true) {
        const stream = listening.accept(init.io) catch continue;
        defer stream.close(init.io);

        answer(init, root, stream) catch |err| std.debug.print("a request failed: {t}\n", .{err});
    }
}

fn answer(init: std.process.Init, root: std.Io.Dir, stream: std.Io.net.Stream) !void {
    std.debug.assert(file_bytes_max > 0);
    std.debug.assert(head_bytes_max > 0);

    var state = std.heap.ArenaAllocator.init(init.gpa);
    defer state.deinit();
    var in_buffer: [head_bytes_max]u8 = undefined;
    var out_buffer: [16 << 10]u8 = undefined;
    var reader = stream.reader(init.io, &in_buffer);
    var writer = stream.writer(init.io, &out_buffer);
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var request = try server.receiveHead();
    const target = request.head.target;
    const path = target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len];

    if (!servable(path)) {
        return request.respond("not found\n", .{
            .status = .not_found,
            .keep_alive = false,
        });
    }

    const bytes = root.readFileAlloc(init.io, path[1..], state.allocator(), .limited(
        file_bytes_max,
    )) catch {
        return request.respond("not found\n", .{
            .status = .not_found,
            .keep_alive = false,
        });
    };

    try request.respond(bytes, .{
        .keep_alive = false,
        .extra_headers = &.{.{
            .name = "content-type",
            .value = content_type(path),
        }},
    });
}

/// A file under the folder: no `..`, no hidden part.
fn servable(path: []const u8) bool {
    std.debug.assert(path.len < 1 << 16);
    std.debug.assert(head_bytes_max > 0);

    if (path.len < 2 or path[0] != '/') {
        return false;
    }

    return std.mem.indexOf(u8, path, "..") == null and std.mem.indexOf(u8, path, "/.") == null;
}

fn content_type(path: []const u8) []const u8 {
    std.debug.assert(path.len > 0);
    std.debug.assert(path[0] == '/');

    if (std.mem.endsWith(u8, path, ".png")) {
        return "image/png";
    }

    if (std.mem.endsWith(u8, path, ".webp")) {
        return "image/webp";
    }

    if (std.mem.endsWith(u8, path, ".csv")) {
        return "text/csv; charset=utf-8";
    }

    // .jpg and .jpeg, and the PNGs named .jpg, which the old shop served as JPEG too.
    return "image/jpeg";
}

test "only files under the folder are served" {
    try std.testing.expect(servable("/zdjecia/0100000_a.jpg"));
    try std.testing.expect(!servable("/../secret"));
    try std.testing.expect(!servable("/.hidden"));
    try std.testing.expect(!servable("/"));
    try std.testing.expectEqualStrings("image/webp", content_type("/a.webp"));
}
