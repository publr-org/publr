//! Stubbed outside answers for one queued run (`job.run --fetched`): what each `http.fetch`
//! the run sends is answered with, matched by its address, so a job is tried on a test site
//! before its `http.fetch` grant is approved. Nothing here reaches the network.
const std = @import("std");

/// How many answers one run carries.
pub const stubs_max: u32 = 32;
pub const url_len_max: u32 = 2048;
/// One answer's body, as much as a real `http.fetch` answers.
pub const body_bytes_max: u32 = 1 << 20;
/// The whole list as the queue keeps it.
pub const bytes_max: u32 = 4 << 20;

/// One answer: `url` is an address, or ends in `*` to answer every address it starts.
pub const Stub = struct {
    url: []const u8,
    status: u16 = 200,
    body: []const u8 = "",
};

pub const Error = error{ Invalid, OutOfMemory };

/// Whether `plugin` is the one whose queued run `job` (`<plugin>.<name>`) is: only its own
/// `http.fetch` answers from the run's stubs, never another plugin the run calls.
pub fn sent_by_runner(job: []const u8, plugin: []const u8) bool {
    std.debug.assert(job.len <= 512);

    const dot = std.mem.indexOfScalar(u8, job, '.') orelse return false;

    return plugin.len > 0 and std.mem.eql(u8, job[0..dot], plugin);
}

/// The answers in `text` (a JSON list of `Stub`), checked: refused when it is not a list of
/// up to `stubs_max` answers, each with an http(s) address and a status from 100 to 599.
pub fn parse(arena: std.mem.Allocator, text: []const u8) Error![]const Stub {
    std.debug.assert(stubs_max > 0);

    if (text.len == 0 or text.len > bytes_max) {
        return error.Invalid;
    }

    // JSON at the edge: the answers file the person gives `job run --fetched`.
    const stubs = std.json.parseFromSliceLeaky([]const Stub, arena, text, .{
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Invalid,
    };

    if (stubs.len == 0 or stubs.len > stubs_max) {
        return error.Invalid;
    }

    for (stubs) |stub| {
        if (!valid(stub)) {
            return error.Invalid;
        }
    }

    std.debug.assert(stubs.len <= stubs_max);

    return stubs;
}

fn valid(stub: Stub) bool {
    std.debug.assert(url_len_max > 0);

    const web = std.mem.startsWith(u8, stub.url, "https://") or
        std.mem.startsWith(u8, stub.url, "http://");

    return web and stub.url.len <= url_len_max and stub.body.len <= body_bytes_max and
        stub.status >= 100 and stub.status <= 599;
}

/// The answer for `url`: the stub naming it exactly, else the one whose `*` prefix starts it,
/// the longest prefix first; null when none does.
pub fn answer_of(stubs: []const Stub, url: []const u8) ?Stub {
    std.debug.assert(stubs.len <= stubs_max);
    std.debug.assert(url.len > 0);

    var best: ?Stub = null;
    var best_len: u32 = 0;

    for (stubs) |stub| {
        if (std.mem.eql(u8, stub.url, url)) {
            return stub;
        }

        if (!std.mem.endsWith(u8, stub.url, "*")) {
            continue;
        }

        const prefix = stub.url[0 .. stub.url.len - 1];

        if (std.mem.startsWith(u8, url, prefix) and prefix.len >= best_len) {
            best = stub;
            best_len = @intCast(prefix.len);
        }
    }

    return best;
}

test "an address is answered by its exact stub, else the longest prefix" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const stubs = try parse(arena.allocator(),
        \\[{"url": "https://api.example.com/*", "status": 404},
        \\ {"url": "https://api.example.com/v1/forecast*", "body": "{\"temp\":21}"},
        \\ {"url": "https://api.example.com/v1/forecast?city=Gdansk", "body": "{\"temp\":9}"}]
    );

    try std.testing.expectEqual(3, stubs.len);

    const exact = answer_of(stubs, "https://api.example.com/v1/forecast?city=Gdansk").?;

    try std.testing.expectEqualStrings("{\"temp\":9}", exact.body);

    const longest = answer_of(stubs, "https://api.example.com/v1/forecast?city=Lodz").?;

    try std.testing.expectEqual(200, longest.status);
    try std.testing.expectEqualStrings("{\"temp\":21}", longest.body);
    try std.testing.expectEqual(404, answer_of(stubs, "https://api.example.com/other").?.status);
    try std.testing.expectEqual(null, answer_of(stubs, "https://elsewhere.example.com/"));
}

test "only the plugin running the job sends from its stubs" {
    try std.testing.expect(sent_by_runner("weather.refresh", "weather"));
    try std.testing.expect(!sent_by_runner("weather.refresh", "payments"));
    try std.testing.expect(!sent_by_runner("weather.refresh", "weath"));
    try std.testing.expect(!sent_by_runner("weather.refresh", ""));
    try std.testing.expect(!sent_by_runner("", "weather"));
}

test "a list that is not answers is refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const allocator = arena.allocator();

    try std.testing.expectError(error.Invalid, parse(allocator, ""));
    try std.testing.expectError(error.Invalid, parse(allocator, "[]"));
    try std.testing.expectError(error.Invalid, parse(allocator, "{\"url\":\"https://a.b\"}"));
    try std.testing.expectError(error.Invalid, parse(allocator, "[{\"url\":\"file:///etc\"}]"));
    try std.testing.expectError(
        error.Invalid,
        parse(allocator, "[{\"url\":\"https://a.b\",\"status\":42}]"),
    );
    try std.testing.expectError(error.Invalid, parse(allocator, "[{\"body\":\"no address\"}]"));
}

test "out of memory while reading the answers stays out of memory" {
    var buffer: [16]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);

    try std.testing.expectError(
        error.OutOfMemory,
        parse(fixed.allocator(), "[{\"url\":\"https://api.example.com/a\",\"body\":\"long\"}]"),
    );
}
