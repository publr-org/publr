//! `POST /api/updates/prepared`: work prepared for a newer Publr (`publr push` from an
//! upgraded clone), one archive written to disk as it arrives (`move.zig`). Larger than one
//! request may be, it goes in parts, as a pushed branch does: `&offset=<bytes>` on each,
//! `&more=1` on every part but the last; another offset is refused, 409
//! `{ error: "Offset", bytes }`. Nothing on the site changes: its owner starts the update.

const std = @import("std");
const route = @import("../../sdk/plugin/route.zig");
const role = @import("../../model/role.zig");
const host_of = @import("../../sdk/plugin/context.zig").host_of;
const backup = @import("../gate/backup.zig");
const http = @import("../../lib/http.zig");
const Project = @import("../project.zig").Project;
const move = @import("move.zig");

const version = @import("../../publr/version.zig").version;
const write_buffer_bytes: u32 = 64 << 10;

pub const path = "/api/updates/prepared";

const Upload = struct {
    io: std.Io,
    arena_state: std.heap.ArenaAllocator,
    db_path: []const u8,
    by: []const u8,
    at_ms: i64,
    file: std.Io.File,
    writer: std.Io.File.Writer,
    buffer: [write_buffer_bytes]u8,
    received: u64,
    more: bool,
};

pub const stream: route.Stream = .{
    .bytes_max = move.bytes_max,
    .open = &open,
    .write = &write,
    .finish = &finish,
    .abort = &abort,
};

fn refuse(response: *route.Response, status: anytype, name: []const u8) !?*anyopaque {
    std.debug.assert(name.len > 0);

    try response.json(status, .{
        .@"error" = name,
    });

    return null;
}

fn open(
    request: *route.Request,
    response: *route.Response,
    ctx: *route.Context,
) anyerror!?*anyopaque {
    std.debug.assert(request.method() == .POST);

    const asking = try ctx.caller(request, response) orelse return null;
    const inner = host_of(asking).inner;
    const caller = inner.caller;

    if (!caller.holds(role.admin) or caller.scope() == .read) {
        return refuse(response, .unauthorized, "Unauthorized");
    }

    const served: *const http.Context = @ptrCast(@alignCast(ctx));
    const project = Project.of(served);

    if (project.db_path.len == 0) {
        return refuse(response, .service_unavailable, "Unavailable");
    }

    const given = request.query_param(ctx.arena(), "offset") orelse "0";
    // Dropped error: parsing allocates nothing; what is no number is refused as invalid.
    const offset = std.fmt.parseInt(u64, given, 10) catch
        return refuse(response, .unprocessable_entity, "Invalid");
    const target = try move.archive(ctx.arena(), project.db_path);
    const cwd = std.Io.Dir.cwd();

    try cwd.createDirPath(project.io, std.fs.path.dirname(target).?);

    const had = if (offset > 0) size_of(project.io, target) else 0;

    if (offset != had) {
        try response.json(.conflict, .{
            .@"error" = "Offset",
            .bytes = had,
        });
        return null;
    }

    const upload = try std.heap.page_allocator.create(Upload);
    errdefer std.heap.page_allocator.destroy(upload);

    upload.arena_state = .init(std.heap.page_allocator);
    errdefer upload.arena_state.deinit();

    const arena = upload.arena_state.allocator();

    upload.io = project.io;
    upload.db_path = try arena.dupe(u8, project.db_path);
    upload.by = try arena.dupe(u8, if (caller == .token) caller.token.name else "");
    upload.at_ms = inner.now_ms;
    upload.received = offset;
    upload.more = std.mem.eql(u8, request.query_param(ctx.arena(), "more") orelse "", "1");
    upload.file = if (offset > 0)
        try cwd.openFile(project.io, target, .{
            .mode = .write_only,
        })
    else
        try cwd.createFile(project.io, target, .{});
    upload.writer = upload.file.writer(project.io, &upload.buffer);
    try upload.writer.seekTo(offset);

    return upload;
}

/// The bytes the archive has so far; 0 when there is none.
fn size_of(io: std.Io, target: []const u8) u64 {
    std.debug.assert(target.len > 0);

    // Dropped error: one that cannot be looked at is sent again from the start.
    const stat = std.Io.Dir.cwd().statFile(io, target, .{}) catch return 0;

    return stat.size;
}

fn write(held: *anyopaque, bytes: []const u8) anyerror!void {
    const upload: *Upload = @ptrCast(@alignCast(held));

    std.debug.assert(bytes.len > 0);

    if (upload.received + bytes.len > move.bytes_max) {
        return error.TooLarge;
    }

    try upload.writer.interface.writeAll(bytes);
    upload.received += bytes.len;
}

/// A part that failed partway keeps what arrived: the client goes on from there.
fn abort(held: *anyopaque) void {
    const upload: *Upload = @ptrCast(@alignCast(held));

    std.debug.assert(upload.db_path.len > 0);

    // Dropped error: said; the client asks how far it got and goes on from there.
    upload.writer.interface.flush() catch |err| {
        std.log.warn("a sent part was not kept whole: {t}", .{err});
    };
    close(upload);
}

fn close(upload: *Upload) void {
    std.debug.assert(upload.received <= move.bytes_max);

    upload.file.close(upload.io);
    upload.arena_state.deinit();
    std.heap.page_allocator.destroy(upload);
}

fn finish(held: *anyopaque, response: *route.Response, ctx: *route.Context) anyerror!void {
    const upload: *Upload = @ptrCast(@alignCast(held));
    defer close(upload);

    std.debug.assert(upload.at_ms >= 0);

    try upload.writer.interface.flush();

    if (upload.more) {
        return response.json(.created, .{
            .bytes = upload.received,
        });
    }

    const arena = ctx.arena();
    const site = try backup.Site.of(upload.io, arena, upload.db_path, null);
    const about = move.arrived(site, arena, upload.db_path, .{
        .running = version,
        .by = upload.by,
        .at_ms = upload.at_ms,
    }) catch |err| {
        std.log.warn("prepared work refused: {t}", .{err});
        _ = try refuse(response, .unprocessable_entity, switch (err) {
            error.NotNewer => "NotNewer",
            else => "NotPreparedWork",
        });
        return;
    };

    try response.json(.created, .{
        .publr = about.publr,
        .running = version,
        .review = "/admin/settings/updates",
    });
}
