//! `<mount>/_actions/app.<plugin>.<verb>` taken as it arrives: a form with files
//! (`multipart/form-data`) writes each file into the uploads area while its body comes in,
//! never held in memory, checked against the operation's limits before a byte is read and
//! again as it comes. JSON and plain forms are held whole, as before, up to `api.body_bytes_max`.
//! Once the body is in, the call is answered as any other (`action_files.zig`).
const std = @import("std");
const sealed_file = @import("../../model/sealed_file.zig");
const http = @import("../../lib/http.zig");
const files_module = @import("../../lib/files.zig");
const ids = @import("../../lib/id.zig");
const model = @import("../../model.zig");
const registry = @import("../../server/registry.zig");
const identity = @import("../rest/identity.zig");
const Project = @import("../../server/project.zig").Project;
const api = @import("api.zig");
const action_files = @import("action_files.zig");
const uploads = @import("../../sdk/uploads.zig");

const Multipart = http.Multipart;

/// Where calls arrive: at the root, under a mount, and under a language and a mount.
pub const patterns = [_][]const u8{
    "/_actions/:action",
    "/:mount/_actions/:action",
    "/:language/:mount/_actions/:action",
};

/// The largest body any call takes: its files at their largest, and its other fields.
const call_bytes_max: u64 = model.upload.bytes_max + api.body_bytes_max;
/// Most files one call carries.
pub const files_max: u32 = 8;
const head_bytes_max: u32 = 16 << 10;
const token_len: u32 = 20;

pub const stream: http.Router.Stream = .{
    .bytes_max = call_bytes_max,
    .open = &open,
    .write = &write,
    .finish = &finish,
    .abort = &abort,
};

/// A file field of the operation, as its rule says, and what came for it.
pub const File = struct {
    field_buffer: [64]u8 = undefined,
    field_len: u32 = 0,
    max_size: u64 = 0,
    token: [token_len]u8 = undefined,
    filename_buffer: [model.media.filename_len_max]u8 = undefined,
    filename_len: u32 = 0,
    received: u64 = 0,
    too_large: bool = false,
    /// A file came for it (an empty file input sends none).
    sent: bool = false,

    pub fn field(file: *const File) []const u8 {
        return file.field_buffer[0..file.field_len];
    }

    pub fn filename(file: *const File) []const u8 {
        return file.filename_buffer[0..file.filename_len];
    }
};

/// A call on its way in.
pub const Call = struct {
    project: *const Project,
    /// The operation called, `<plugin>.<verb>`.
    name_buffer: [130]u8 = undefined,
    name_len: u32 = 0,
    files_area: ?files_module.Files,
    head_buffer: [head_bytes_max]u8 = undefined,
    head_len: u32 = 0,
    peer: ?[4]u8,
    /// The body of a JSON or plain form call; the text fields of one with files.
    text: std.ArrayList(u8) = .empty,
    /// Where each text field's name and value are in `text`, in pairs of ranges.
    ranges: std.ArrayList([2]u32) = .empty,
    reader: ?Multipart = null,
    /// What the part being read is: a text field, a file, or nothing kept.
    part: enum { text, file, skipped } = .skipped,
    file_index: u32 = 0,
    files: [files_max]File = undefined,
    files_len: u32 = 0,
    /// Too large, or not a body that reads.
    broken: ?enum { too_large, malformed } = null,

    pub fn name(call: *const Call) []const u8 {
        return call.name_buffer[0..call.name_len];
    }

    pub fn head(call: *const Call) []const u8 {
        return call.head_buffer[0..call.head_len];
    }

    pub fn deinit(call: *Call) void {
        call.text.deinit(std.heap.page_allocator);
        call.ranges.deinit(std.heap.page_allocator);
    }

    pub fn begin(call: *Call, part: Multipart.Part) !void {
        std.debug.assert(part.name.len > 0);
        std.debug.assert(call.files_len <= files_max);

        call.part = .skipped;

        if (part.filename) |filename| {
            for (call.files[0..call.files_len], 0..) |*file, index| {
                if (std.mem.eql(u8, file.field(), part.name) and !file.sent) {
                    if (filename.len == 0) {
                        return;
                    }

                    file.sent = true;
                    const kept = filename[0..@min(filename.len, file.filename_buffer.len)];

                    file.filename_len = @intCast(kept.len);
                    @memcpy(file.filename_buffer[0..kept.len], kept);
                    call.file_index = @intCast(index);
                    call.part = .file;

                    return;
                }
            }

            return;
        }

        try call.append_text(part.name);
        try call.ranges.append(std.heap.page_allocator, .{
            @intCast(call.text.items.len - part.name.len),
            @intCast(call.text.items.len),
        });
        call.part = .text;
    }

    pub fn data(call: *Call, bytes: []const u8) !void {
        std.debug.assert(bytes.len > 0);

        switch (call.part) {
            .skipped => {},
            .text => try call.append_text(bytes),
            .file => {
                const file = &call.files[call.file_index];

                if (file.too_large) {
                    return;
                }

                if (file.received + bytes.len > file.max_size) {
                    file.too_large = true;
                    return;
                }

                const area = call.files_area orelse return error.Unavailable;

                file.received = try area.append(.incoming, &file.token, file.received, bytes);
            },
        }
    }

    pub fn end(call: *Call) !void {
        std.debug.assert(call.text.items.len <= api.body_bytes_max);

        if (call.part == .text) {
            try call.ranges.append(std.heap.page_allocator, .{
                call.ranges.getLast()[1],
                @intCast(call.text.items.len),
            });
        }

        call.part = .skipped;
    }

    fn append_text(call: *Call, bytes: []const u8) !void {
        std.debug.assert(call.ranges.items.len <= 2 * http.Form.pairs_max);

        if (call.text.items.len + bytes.len > api.body_bytes_max) {
            return error.TooLarge;
        }

        if (call.ranges.items.len >= 2 * http.Form.pairs_max) {
            return error.TooLarge;
        }

        try call.text.appendSlice(std.heap.page_allocator, bytes);
    }
};

fn open(request: *http.Request, response: *http.Response, ctx: *http.Context) anyerror!?*anyopaque {
    std.debug.assert(ctx.user_data != null);
    std.debug.assert(request.method() == .post);

    const project = Project.of(ctx);
    const content_type = request.header("content-type") orelse "";
    const boundary = Multipart.boundary_of(content_type);
    const action = request.param("action") orelse "";
    const name = if (std.mem.startsWith(u8, action, "app.")) action["app.".len..] else action;
    var sdk_ctx = identity.context(project, ctx.arena, .anonymous);
    const rules = if (name.len > 0) uploads.rules_of(registry.SDK, &sdk_ctx, name) else &.{};
    var allowed: u64 = api.body_bytes_max;

    if (boundary != null) {
        for (rules[0..@min(rules.len, files_max)]) |rule| {
            allowed += sent_max(rule.max_size);
        }
    }

    const declared = request.inner.content_length;

    if (declared > allowed) {
        try response.json(.payload_too_large, .{
            .@"error" = "TooBig",
            .message = "This is too big.",
        });
        return null;
    }

    const call = try std.heap.page_allocator.create(Call);
    errdefer std.heap.page_allocator.destroy(call);

    call.* = .{
        .project = project,
        .files_area = project.files,
        .peer = request.peer(),
    };
    try keep_head(call, request);
    call.name_len = @intCast(@min(name.len, call.name_buffer.len));
    @memcpy(call.name_buffer[0..call.name_len], name[0..call.name_len]);

    if (boundary) |given| {
        call.reader = try Multipart.init(given);

        for (rules[0..@min(rules.len, files_max)]) |rule| {
            const file = &call.files[call.files_len];

            file.* = .{
                .max_size = sent_max(rule.max_size),
            };
            file.field_len = @intCast(@min(rule.field.len, file.field_buffer.len));
            @memcpy(file.field_buffer[0..file.field_len], rule.field[0..file.field_len]);
            token_of(project, &file.token);
            call.files_len += 1;
        }
    }

    return call;
}

/// The request's head, written again for `finish`: by then the one that came is gone. Its
/// framing is left out; the body is handed over on its own.
fn keep_head(call: *Call, request: *const http.Request) !void {
    std.debug.assert(call.head_len == 0);
    std.debug.assert(request.path().len > 0);

    var writer: std.Io.Writer = .fixed(&call.head_buffer);
    const query = request.query();
    const joiner: []const u8 = if (query.len > 0) "?" else "";

    try writer.print("POST {s}{s}{s} HTTP/1.1\r\n", .{
        request.path(),
        joiner,
        query,
    });

    for (request.inner.headers[0..request.inner.headers_len]) |header| {
        const framing = std.ascii.eqlIgnoreCase(header.name, "content-length") or
            std.ascii.eqlIgnoreCase(header.name, "transfer-encoding") or
            std.ascii.eqlIgnoreCase(header.name, "connection");

        if (!framing) {
            try writer.print("{s}: {s}\r\n", .{ header.name, header.value });
        }
    }

    try writer.writeAll("\r\n");
    call.head_len = @intCast(writer.end);
}

fn token_of(project: *const Project, out: *[token_len]u8) void {
    std.debug.assert(token_len <= ids.len);

    var random: [ids.len]u8 = undefined;

    @memcpy(out, ids.random(project.io, &random)[0..token_len]);
}

fn write(context: *anyopaque, bytes: []const u8) anyerror!void {
    const call: *Call = @ptrCast(@alignCast(context));

    std.debug.assert(bytes.len > 0);

    if (call.broken != null) {
        return;
    }

    if (call.reader) |*reader| {
        reader.feed(bytes, call) catch |err| {
            call.broken = if (err == error.TooLarge) .too_large else .malformed;
        };

        return;
    }

    call.append_text(bytes) catch {
        call.broken = .too_large;
    };
}

fn finish(context: *anyopaque, response: *http.Response, ctx: *http.Context) anyerror!void {
    const call: *Call = @ptrCast(@alignCast(context));
    defer release(call);

    std.debug.assert(call.head_len > 0);

    if (call.reader) |*reader| {
        if (call.broken == null) {
            reader.finish() catch {
                call.broken = .malformed;
            };
        }
    }

    if (call.broken) |broken| {
        return switch (broken) {
            .too_large => response.json(.payload_too_large, .{
                .@"error" = "TooBig",
                .message = "This is too big.",
            }),
            .malformed => response.json(.bad_request, .{
                .@"error" = "Invalid",
                .message = "The form could not be read.",
            }),
        };
    }

    return action_files.answer(call, response, ctx);
}

fn abort(context: *anyopaque) void {
    const call: *Call = @ptrCast(@alignCast(context));

    release(call);
}

/// Gives back what the call held: files not kept, its text and itself.
fn release(call: *Call) void {
    std.debug.assert(call.files_len <= files_max);

    if (call.files_area) |area| {
        for (call.files[0..call.files_len]) |*file| {
            area.remove(.incoming, &file.token);
        }
    }

    call.deinit();
    std.heap.page_allocator.destroy(call);
}

/// The most a file of `max_size` bytes may take on its way in: sealed on its sender's device
/// it is a little larger. `media.take` holds a file in clear to `max_size` itself.
fn sent_max(max_size: u64) u64 {
    std.debug.assert(max_size > 0);
    std.debug.assert(max_size <= 1 << 32);

    return sealed_file.sealed_size(max_size, sealed_file.meta_max);
}
