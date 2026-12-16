//! `POST /api/branches/push?name=<branch>&part=base|site`: a clone sent up as a branch
//! (`publr push`), its two bundles one after the other, written to disk as they arrive. The
//! site arriving makes the branch from them, as if it had been made here.
//!
//! A bundle larger than one request may be goes in parts: `&offset=<bytes>` on each, the
//! bytes that part already has, and `&more=1` on every part but the last. Another offset is
//! refused, 409 `{ error: "Offset", bytes }`, so the client sends again from there; a part
//! that fails partway leaves what arrived. Only the last part of `site` makes the branch.
//!
//! `&part=tests`, once the branch is made: the folder's last `publr test` run
//! (`test-results/last.json`), kept for its review as made on the agent's computer
//! (`tests_run.zig`); never run again here.
const std = @import("std");
const route = @import("../../sdk/plugin/route.zig");
const role = @import("../../model/role.zig");
const device = @import("../../model/device.zig");
const branch = @import("../../operations/branch.zig");
const host_of = @import("../../sdk/plugin/context.zig").host_of;
const actions = @import("actions.zig");
const place = @import("place.zig");
const state = @import("state.zig");
const tests_run = @import("tests_run.zig");
const Host = @import("host.zig").Host;

const web = route;

const bundle_bytes_max: u64 = 1 << 30;
const write_buffer_bytes: u32 = 64 << 10;
const uploads_dir = "pushes";
const path_bytes_max: u32 = 512;

pub const path = "/api/branches/push";

const Upload = struct {
    host: *Host,
    file: std.Io.File,
    writer: std.Io.File.Writer,
    buffer: [write_buffer_bytes]u8,
    received: u64,
    site: bool,
    /// The folder's last test run, for the branch made already.
    tests: bool,
    /// Sent in parts (`offset` or `more` given): kept on a failure, so the client goes on.
    parted: bool,
    /// Parts follow this one: answered with the bytes so far, nothing made yet.
    more: bool,
    name_buffer: [place.name_len_max]u8,
    name_len: u32,
    made_by_buffer: [device.name_len_max]u8,
    made_by_len: u32,
    path_buffer: [path_bytes_max]u8,
    path_len: u32,

    fn name(upload: *const Upload) []const u8 {
        return upload.name_buffer[0..upload.name_len];
    }

    fn made_by(upload: *const Upload) []const u8 {
        return upload.made_by_buffer[0..upload.made_by_len];
    }

    fn file_path(upload: *const Upload) []const u8 {
        return upload.path_buffer[0..upload.path_len];
    }
};

pub const stream: route.Stream = .{
    .bytes_max = bundle_bytes_max,
    .open = &open,
    .write = &write,
    .finish = &finish,
    .abort = &abort,
};

fn part_path(
    host: *const Host,
    arena: std.mem.Allocator,
    name: []const u8,
    part: []const u8,
) ![]const u8 {
    std.debug.assert(name.len > 0);
    std.debug.assert(part.len > 0);

    return std.fmt.allocPrint(arena, "{s}/{s}/{s}-{s}{s}", .{
        host.data(),
        uploads_dir,
        name,
        part,
        if (std.mem.eql(u8, part, "tests")) ".json" else ".site.tar.gz",
    });
}

fn open(
    request: *web.Request,
    response: *web.Response,
    ctx: *web.Context,
) anyerror!?*anyopaque {
    std.debug.assert(request.method() == .POST);

    const asking = try ctx.caller(request, response) orelse return null;
    const caller = host_of(asking).inner.caller;
    const name = request.query_param(ctx.arena(), "name") orelse "";
    const part = request.query_param(ctx.arena(), "part") orelse "";
    const known = std.mem.eql(u8, part, "site") or std.mem.eql(u8, part, "base") or
        std.mem.eql(u8, part, "tests");
    const reads_only = caller.scope() == .read;

    if (!caller.holds(role.admin) or reads_only) {
        try response.json(.unauthorized, .{
            .@"error" = "Unauthorized",
        });
        return null;
    }

    if (!place.valid_name(name) or !known) {
        try response.json(.unprocessable_entity, .{
            .@"error" = "Invalid",
        });
        return null;
    }

    const offset_text = request.query_param(ctx.arena(), "offset");
    const offset = if (offset_text) |text| std.fmt.parseInt(u64, text, 10) catch {
        try response.json(.unprocessable_entity, .{
            .@"error" = "Invalid",
        });
        return null;
    } else 0;
    const more = std.mem.eql(u8, request.query_param(ctx.arena(), "more") orelse "", "1");
    const host = state.of_context(ctx) orelse {
        try response.json(.service_unavailable, .{
            .@"error" = branch.unavailable_here.name,
        });
        return null;
    };
    const target = try part_path(host, ctx.arena(), name, part);

    try std.Io.Dir.cwd().createDirPath(host.io, std.fs.path.dirname(target).?);

    // A later part goes on from exactly where the earlier ones ended.
    const had = if (offset > 0) size_of(host.io, target) else 0;

    if (offset != had) {
        try response.json(.conflict, .{
            .@"error" = "Offset",
            .bytes = had,
        });
        return null;
    }

    const upload = try std.heap.page_allocator.create(Upload);
    errdefer std.heap.page_allocator.destroy(upload);

    upload.host = host;
    upload.received = offset;
    upload.parted = offset_text != null or more;
    upload.more = more;
    upload.site = std.mem.eql(u8, part, "site");
    upload.tests = std.mem.eql(u8, part, "tests");
    upload.name_len = @intCast(name.len);
    @memcpy(upload.name_buffer[0..name.len], name);
    const maker = switch (caller) {
        .token => |token| token.name,
        else => "",
    };

    upload.made_by_len = @intCast(maker.len);
    @memcpy(upload.made_by_buffer[0..maker.len], maker);
    upload.path_len = @intCast(target.len);
    @memcpy(upload.path_buffer[0..target.len], target);
    upload.file = if (offset > 0)
        try std.Io.Dir.cwd().openFile(host.io, upload.file_path(), .{
            .mode = .write_only,
        })
    else
        try std.Io.Dir.cwd().createFile(host.io, upload.file_path(), .{});
    upload.writer = upload.file.writer(host.io, &upload.buffer);
    try upload.writer.seekTo(offset);

    return upload;
}

/// The bytes the part's file has so far; 0 when there is none.
fn size_of(io: std.Io, target: []const u8) u64 {
    const stat = std.Io.Dir.cwd().statFile(io, target, .{}) catch return 0;

    return stat.size;
}

fn write(held: *anyopaque, bytes: []const u8) anyerror!void {
    const upload: *Upload = @ptrCast(@alignCast(held));

    std.debug.assert(bytes.len > 0);

    const max: u64 = if (upload.tests) tests_run.sent_bytes_max else bundle_bytes_max;

    if (upload.received + bytes.len > max) {
        return error.TooLarge;
    }

    try upload.writer.interface.writeAll(bytes);
    upload.received += bytes.len;
}

fn abort(held: *anyopaque) void {
    const upload: *Upload = @ptrCast(@alignCast(held));
    defer std.heap.page_allocator.destroy(upload);

    std.debug.assert(upload.host.root_len > 0);

    // A part keeps what arrived of it: the client goes on from there.
    if (upload.parted) {
        upload.writer.interface.flush() catch |err| {
            std.log.warn("a pushed part was not kept whole: {t}", .{err});
        };
        upload.file.close(upload.host.io);
        return;
    }

    upload.file.close(upload.host.io);
    forget(upload.host, upload.file_path());
}

fn forget(host: *const Host, target: []const u8) void {
    std.debug.assert(target.len > 0);

    std.Io.Dir.cwd().deleteFile(host.io, target) catch |err| {
        std.log.warn("removing {s}: {t}", .{ target, err });
    };
}

fn finish(held: *anyopaque, response: *web.Response, ctx: *web.Context) anyerror!void {
    const upload: *Upload = @ptrCast(@alignCast(held));
    defer std.heap.page_allocator.destroy(upload);

    std.debug.assert(upload.path_len > 0);

    const flushed = if (upload.writer.interface.flush()) |_| true else |_| false;

    upload.file.close(upload.host.io);

    if (upload.received == 0 or !flushed) {
        forget(upload.host, upload.file_path());
        return response.json(.unprocessable_entity, .{
            .@"error" = "Empty",
        });
    }

    if (upload.tests and !upload.more) {
        return keep_tests(upload, response, ctx.arena());
    }

    if (upload.more or !upload.site) {
        return response.json(.created, .{
            .part = if (upload.site) "site" else if (upload.tests) "tests" else "base",
            .bytes = upload.received,
        });
    }

    const arena = ctx.arena();
    const base = try part_path(upload.host, arena, upload.name(), "base");

    defer forget(upload.host, upload.file_path());
    defer forget(upload.host, base);

    const system = host_of(try ctx.system()).inner;
    const live = try branch.live_of(system);
    const sent: actions.Sent = .{
        .name = upload.name(),
        .site = upload.file_path(),
        .base = base,
        .made_by = upload.made_by(),
    };
    const received = actions.receive(upload.host, arena, sent, live) catch |err| {
        std.log.warn("branches push: {t}", .{err});
        return response.json(.unprocessable_entity, .{
            .@"error" = @errorName(err),
        });
    };
    // Where a person reviews it, as the plugin that reviews branches says (`branch.entries`).
    const entry = try branch.shown_one(system, received);

    try response.json(.created, .{
        .name = entry.name,
        .address = entry.address,
        .review = entry.review,
    });
}

/// The folder's last test run kept in the branch it was pushed with; the branch is made by
/// then (`site` comes first), so a run for no branch is refused.
fn keep_tests(upload: *Upload, response: *web.Response, arena: std.mem.Allocator) !void {
    std.debug.assert(upload.tests and !upload.more);

    defer forget(upload.host, upload.file_path());

    const found = try upload.host.locate(arena, upload.name()) orelse {
        return response.json(.not_found, .{
            .@"error" = "NotFound",
        });
    };

    if (found.kind != .branch or found.production) {
        return response.json(.conflict, .{
            .@"error" = "Conflict",
        });
    }

    tests_run.keep(upload.host.io, found.folder, upload.file_path()) catch |err| {
        if (err == error.OutOfMemory) {
            return err;
        }

        std.log.warn("branches push: tests {t}", .{err});

        return response.json(.unprocessable_entity, .{
            .@"error" = @errorName(err),
        });
    };

    try response.json(.created, .{
        .part = "tests",
        .bytes = upload.received,
    });
}
