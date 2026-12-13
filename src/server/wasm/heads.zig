//! How a request's head and its answer's cross between the service worker and the module
//! (`browser/publr-worker.js` is the other side). A request's head is HTTP text, read by the
//! parser `serve` reads sockets with. An answer is, every number little-endian:
//!
//!     u32 the head's length, u32 how many files follow
//!     the head, as HTTP text: the status line, a line a header, a blank line
//!     each file: u8 what to do (`Step`), u8 its area, u16 its key's length, u64 where its
//!     bytes go, then the key
//!
//! Bodies and files' bytes cross by pointer, never in here. The worker writes and reads the
//! text as UTF-8, as the browser hands a worker its requests' headers.

const std = @import("std");
const http = @import("../../lib/http.zig");
const files = @import("../../lib/files.zig");

const kept_elsewhere = files.kept_elsewhere;

/// What `http.parse` refuses a head with.
pub const ReadError = error{
    BadRequest,
    HeadTooLarge,
    UriTooLong,
    NotImplemented,
    VersionNotSupported,
};

/// Goes up with every change to the layout above, here and in the worker: a worker that
/// finds another number in the module does not start it.
pub const version: u32 = 1;

const prelude_bytes: u32 = 8;

/// What the worker does with a file. `need` stands alone: hand it over, run the request again.
pub const Step = enum(u8) { need, write, append, remove };

pub const Files = union(enum) {
    needed: *const kept_elsewhere.Wanted,
    /// Carried out in order once the answer is taken; each one's bytes by its index.
    done: []const kept_elsewhere.Effect,
};

/// A request's head, borrowing from `bytes`, which hold it and nothing after it.
pub fn read(bytes: []const u8) ReadError!http.Head {
    std.debug.assert(bytes.len > 0);

    const head = switch (try http.parse(bytes)) {
        .complete => |complete| complete,
        .incomplete => return error.BadRequest,
    };

    if (head.head_len != bytes.len) {
        return error.BadRequest;
    }

    std.debug.assert(head.path.len > 0);

    return head;
}

/// The status `serve` would refuse that head with.
pub fn refusal(err: ReadError) http.Status {
    const status: http.Status = switch (err) {
        error.BadRequest => .bad_request,
        error.HeadTooLarge => .header_fields_too_large,
        error.UriTooLong => .uri_too_long,
        error.NotImplemented => .not_implemented,
        error.VersionNotSupported => .http_version_not_supported,
    };

    std.debug.assert(status.code() >= 400);

    return status;
}

/// The answer's head and its files, from `gpa`.
pub fn write(
    gpa: std.mem.Allocator,
    response: *const http.Response,
    table: Files,
) error{OutOfMemory}![]u8 {
    std.debug.assert(response.status.code() >= 100);
    std.debug.assert(response.headers_len <= response.headers.len);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    // The only way an allocating writer fails is by running out of memory.
    write_to(&out.writer, response, table) catch return error.OutOfMemory;

    const bytes = try out.toOwnedSlice();
    const head_end = std.mem.indexOf(u8, bytes[prelude_bytes..], "\r\n\r\n").?;

    std.mem.writeInt(u32, bytes[0..4], @intCast(head_end + 4), .little);

    return bytes;
}

fn write_to(
    writer: *std.Io.Writer,
    response: *const http.Response,
    table: Files,
) std.Io.Writer.Error!void {
    const count: u32 = switch (table) {
        .needed => 1,
        .done => |done| @intCast(done.len),
    };

    std.debug.assert(count <= kept_elsewhere.effects_max);

    // The head's length, known once it is written.
    try writer.writeInt(u32, 0, .little);
    try writer.writeInt(u32, count, .little);
    try writer.print("HTTP/1.1 {d} \r\n", .{response.status.code()});

    // `set_header` refused a name or a value that could end its line.
    for (response.headers[0..response.headers_len]) |header| {
        try writer.print("{s}: {s}\r\n", .{ header.name, header.value });
    }

    try writer.writeAll("\r\n");

    switch (table) {
        .needed => |wanted| try write_file(writer, .need, wanted.area, wanted.key(), 0),
        .done => |done| for (done) |effect| {
            const step: Step = switch (effect.kind) {
                .write => .write,
                .append => .append,
                .remove => .remove,
            };

            try write_file(writer, step, effect.area, effect.key, effect.offset);
        },
    }
}

fn write_file(
    writer: *std.Io.Writer,
    step: Step,
    area: files.Area,
    key: []const u8,
    offset: u64,
) std.Io.Writer.Error!void {
    std.debug.assert(files.valid_key(key));
    std.debug.assert(step == .append or offset == 0);

    try writer.writeByte(@backingInt(step));
    try writer.writeByte(@backingInt(area));
    try writer.writeInt(u16, @intCast(key.len), .little);
    try writer.writeInt(u64, offset, .little);
    try writer.writeAll(key);
}

/// The worker itself, run by the engine the templates run in: what it writes is read here
/// and what is written here it reads, so the two sides cannot drift apart unseen.
const Worker = struct {
    const VM = @import("../../template/javascript/vm.zig").VM;

    /// What the worker's file asks of a browser before its first request, and the way in and
    /// out for a test: bytes as hex, an answer as its lines.
    const around =
        \\globalThis.self = { location: { href: "https://publr.test/w.js" },
        \\  registration: { scope: "https://publr.test/" }, addEventListener() {} };
        \\globalThis.URL = class { pathname = "/"; searchParams = { get: () => null }; };
        \\globalThis.BroadcastChannel = class {};
        \\globalThis.importScripts = () => {};
    ;
    const hands =
        \\const utf8 = (text) =>
        \\  unescape(encodeURIComponent(text)).split("").map((each) => each.charCodeAt(0));
        \\globalThis.TextEncoder = class { encode(text) { return new Uint8Array(utf8(text)); } };
        \\globalThis.TextDecoder = class { decode(bytes) {
        \\  return decodeURIComponent(escape(String.fromCharCode(...bytes))); } };
        \\const hex_of = (bytes) =>
        \\  [...bytes].map((byte) => byte.toString(16).padStart(2, "0")).join("");
        \\const bytes_of = (hex) =>
        \\  new Uint8Array((hex.match(/../g) ?? []).map((pair) => parseInt(pair, 16)));
        \\const shown = (hex) => {
        \\  const { status, headers, files } = read_answer(bytes_of(hex));
        \\  return [status, ...headers.map(([name, value]) => `${name}=${hex_of(
        \\    utf8(value))}`),
        \\    ...files.map((file) => `${file.step} ${file.area} ${file.key} ${file.offset}`)]
        \\    .join("\n");
        \\};
    ;

    arena: std.heap.ArenaAllocator,
    vm: VM,

    fn init(worker: *Worker) !void {
        worker.arena = .init(std.testing.allocator);
        errdefer worker.arena.deinit();

        worker.vm = try .init(worker.arena.allocator());
        errdefer worker.vm.deinit();

        for ([_][]const u8{ around, @embedFile("publr_worker"), hands }) |source| {
            std.debug.assert(source.len > 0);
            worker.vm.free(try worker.vm.eval(source, "publr-worker.js"));
        }
    }

    fn deinit(worker: *Worker) void {
        worker.vm.deinit();
        worker.arena.deinit();
    }

    fn ask(worker: *Worker, source: []const u8) ![]const u8 {
        const value = try worker.vm.eval(source, "test.js");
        defer worker.vm.free(value);

        return worker.vm.text(value);
    }

    /// The head `request_head` writes for `arguments`, as the module gets it.
    fn head(worker: *Worker, arguments: []const u8) ![]u8 {
        std.debug.assert(arguments.len > 0);

        const arena = worker.arena.allocator();
        const hex = try worker.ask(
            try std.fmt.allocPrint(arena, "hex_of(request_head({s}))", .{arguments}),
        );

        return std.fmt.hexToBytes(try arena.alloc(u8, hex.len / 2), hex);
    }

    fn answer(worker: *Worker, bytes: []const u8) ![]const u8 {
        const arena = worker.arena.allocator();

        return worker.ask(try std.fmt.allocPrint(arena, "shown(\"{x}\")", .{bytes}));
    }
};

fn answer_of(arena: std.mem.Allocator) http.Response {
    return .{
        .arena = arena,
    };
}

test "heads: the worker and the module name the same version" {
    var worker: Worker = undefined;
    try worker.init();
    defer worker.deinit();

    const named = try std.fmt.parseInt(u32, try worker.ask("heads_version"), 10);

    try std.testing.expectEqual(version, named);
}

test "heads: a request's head crosses with its query, repeated headers and bytes" {
    var worker: Worker = undefined;
    try worker.init();
    defer worker.deinit();

    const head = try read(try worker.head(
        \\"patch", "/admin/caf%C3%A9?a=1&b=%20?c", [["host", "publr.test"],
        \\["x-name", "ł a: b"], ["accept", "a"], ["accept", "b"], ["empty", ""]]
    ));

    try std.testing.expectEqual(http.Method.patch, head.method);
    try std.testing.expectEqualStrings("/admin/caf%C3%A9", head.path);
    try std.testing.expectEqualStrings("a=1&b=%20?c", head.query);
    try std.testing.expectEqual(@as(u32, 5), head.headers_len);
    try std.testing.expectEqualStrings("publr.test", head.header("Host").?);
    try std.testing.expectEqualStrings("ł a: b", head.header("x-name").?);
    try std.testing.expectEqualStrings("a", head.headers[2].value);
    try std.testing.expectEqualStrings("b", head.headers[3].value);
    try std.testing.expectEqualStrings("", head.header("empty").?);
}

test "heads: the worker sends no header that would end its line" {
    var worker: Worker = undefined;
    try worker.init();
    defer worker.deinit();

    for ([_][]const u8{ "a\\r\\nx: y", "a\\nb", "a\\0b" }) |value| {
        const arguments = try std.fmt.allocPrint(
            worker.arena.allocator(),
            "\"GET\", \"/\", [[\"host\", \"{s}\"]]",
            .{value},
        );

        try std.testing.expectError(error.JavaScript, worker.head(arguments));
        try std.testing.expect(std.mem.indexOf(u8, worker.vm.failure, "cannot be sent") != null);
    }
}

test "heads: a malformed request head is refused with the server's status" {
    const whole = "GET /a HTTP/1.1\r\nhost: h\r\n\r\n";

    for (1..whole.len) |len| {
        try std.testing.expectError(error.BadRequest, read(whole[0..len]));
    }

    const long = "GET /" ++ @as([9 << 10]u8, @splat('a')) ++ " HTTP/1.1\r\nhost: h\r\n\r\n";
    const lines: [64]["x: y\r\n".len]u8 = @splat("x: y\r\n".*);
    const many = @as(*const [@sizeOf(@TypeOf(lines))]u8, @ptrCast(&lines));
    const cases = [_]struct {
        []const u8,
        u16,
    }{
        .{ whole ++ "x", 400 },
        .{ "{\"method\":\"GET\",\"path\":\"/\"}", 400 },
        .{ "GET a HTTP/1.1\r\nhost: h\r\n\r\n", 400 },
        .{ "GET /a HTTP/1.1\r\nhost h\r\n\r\n", 400 },
        .{ "BREW /a HTTP/1.1\r\nhost: h\r\n\r\n", 501 },
        .{ long, 414 },
        .{ "GET /a HTTP/1.1\r\nhost: h\r\n" ++ many ++ "\r\n", 431 },
    };

    for (cases) |case| {
        if (read(case[0])) |_| {
            return error.TestUnexpectedResult;
        } else |err| {
            try std.testing.expectEqual(case[1], refusal(err).code());
        }
    }
}

test "heads: an answer crosses with every Set-Cookie, its bytes and its files" {
    const gpa = std.testing.allocator;
    var worker: Worker = undefined;
    try worker.init();
    defer worker.deinit();

    var response = answer_of(worker.arena.allocator());
    try response.redirect(.see_other, "/ł");
    try response.add_header("Set-Cookie", "a=1; Path=/");
    try response.add_header("Set-Cookie", "b=é");

    const bytes = try write(gpa, &response, .{
        .done = &.{
            .{
                .kind = .write,
                .area = .files,
                .key = @constCast("2026/12/cat.jpg"),
            },
            .{
                .kind = .append,
                .area = .incoming,
                .key = @constCast("up1"),
                .offset = 5 << 30,
            },
            .{
                .kind = .remove,
                .area = .trash,
                .key = @constCast("old"),
            },
            .{
                .kind = .write,
                .area = .cache,
                .key = @constCast("small"),
            },
        },
    });
    defer gpa.free(bytes);

    try std.testing.expectEqualStrings("303\n" ++
        "Location=2fc582\n" ++
        "Content-Type=746578742f706c61696e3b20636861727365743d7574662d38\n" ++
        "Set-Cookie=613d313b20506174683d2f\n" ++
        "Set-Cookie=623dc3a9\n" ++
        "write files 2026/12/cat.jpg 0\n" ++
        "append incoming up1 5368709120\n" ++
        "remove trash old 0\n" ++
        "write cache small 0", try worker.answer(bytes));

    // Cut anywhere, or with more after it, it is refused, never read past its end.
    for (0..bytes.len) |len| {
        try std.testing.expectError(error.JavaScript, worker.answer(bytes[0..len]));
        try std.testing.expect(std.mem.indexOf(u8, worker.vm.failure, "malformed") != null);
    }

    const longer = try std.mem.concat(gpa, u8, &.{ bytes, "x" });
    defer gpa.free(longer);

    try std.testing.expectError(error.JavaScript, worker.answer(longer));

    // Lengths and counts that lie, in every place one stands.
    for ([_]usize{ 0, 3, 4, 7 }) |at| {
        const lying = try gpa.dupe(u8, bytes);
        defer gpa.free(lying);

        lying[at] = 0xff;
        try std.testing.expectError(error.JavaScript, worker.answer(lying));
    }
}

test "heads: an answer that needs a file names it alone" {
    const gpa = std.testing.allocator;
    var worker: Worker = undefined;
    try worker.init();
    defer worker.deinit();

    var response = answer_of(worker.arena.allocator());
    try response.text(.internal_server_error, "");

    var wanted: kept_elsewhere.Wanted = .{
        .area = .incoming,
        .key_len = 3,
    };
    @memcpy(wanted.key_buffer[0..3], "up1");

    const bytes = try write(gpa, &response, .{
        .needed = &wanted,
    });
    defer gpa.free(bytes);

    try std.testing.expect(std.mem.endsWith(
        u8,
        try worker.answer(bytes),
        "\nneed incoming up1 0",
    ));
}

test "heads: out of memory is its own error" {
    var response = answer_of(std.testing.allocator);
    try response.set_header("X-Test", "1");

    for (0..2) |fails_at| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
            .fail_index = fails_at,
            .resize_fail_index = 0,
        });

        if (write(failing.allocator(), &response, .{
            .done = &.{},
        })) |bytes| {
            failing.allocator().free(bytes);
            try std.testing.expect(fails_at > 0);
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }
}
