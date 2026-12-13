//! A plugin whose module cannot say how it lays an operation out, each cause told apart: no
//! memory on Publr's side, the plugin's own memory, its module crashing or going on too long,
//! and one that does not describe itself. The test plugin `greeter`, its module put in place
//! by one written here that only has what is asked of it.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const registry = @import("../registry.zig");
const wire = @import("../../sdk/plugin/wire.zig");
const trail = @import("../../sdk/trail.zig");
const scenarios = @import("scenarios.zig");

const Scenario = scenarios.Scenario;
const admin = scenarios.admin;
const note = "{\"note\":\"first\"}";

/// A module with one page of memory, `publr_alloc` answering 1024 each time, and
/// `publr_shape` (`named` so) doing `body`.
inline fn module_of(
    comptime named: *const [11]u8,
    comptime body: []const u8,
) []const u8 {
    comptime std.debug.assert(body.len > 0 and body.len < 64);

    const types = "\x01\x0d\x02" ++ "\x60\x01\x7f\x01\x7f" ++ "\x60\x03\x7f\x7f\x7f\x01\x7f";
    const alloc = "\x05\x00\x41\x80\x08\x0b";
    const shape = [_]u8{ body.len + 2, 0 } ++ body ++ "\x0b";

    return comptime "\x00asm\x01\x00\x00\x00" ++ types ++
        "\x03\x03\x02\x00\x01" ++
        "\x05\x03\x01\x00\x01" ++
        "\x07\x1d\x02" ++ "\x0bpublr_alloc\x00\x00" ++ "\x0b" ++ named ++ "\x00\x01" ++
        "\x0a" ++ [_]u8{ 1 + alloc.len + shape.len, 2 } ++ alloc ++ shape;
}

/// greeter's module put out of its place by `bytes`.
fn put_module(scenario: *Scenario, bytes: []const u8) !void {
    const loaded = scenario.host.find_loaded("greeter").?;
    const own = try loaded.gpa.dupe(u8, bytes);

    std.debug.assert(loaded.running == 0);

    loaded.drop_instance();

    if (loaded.module) |*module| {
        module.unload();
    }

    loaded.gpa.free(loaded.bytes);
    loaded.module = null;
    loaded.bytes = own;
    loaded.described = &.{};
}

/// `greeter.greet` called once: it ends with `expected`, and the call's own log lines say
/// `words`.
fn expect_said(scenario: *Scenario, expected: sdk.Error, words: []const u8) !void {
    var calling = scenario.ctx(admin);
    var lines: trail.Lines = .{
        .root = 1,
        .arena = calling.arena,
    };

    std.debug.assert(words.len > 0);

    calling.lines = &lines;

    try std.testing.expectError(
        expected,
        registry.SDK.call_json(&calling, "greeter.greet", note),
    );

    for (lines.kept()) |line| {
        if (std.mem.indexOf(u8, line.text, words) != null) {
            return std.testing.expectEqualStrings("greeter", line.plugin);
        }
    }

    for (lines.kept()) |line| {
        std.debug.print("said: {s}\n", .{line.text});
    }

    return error.TestExpectedLine;
}

test "a plugin that cannot say how it lays an operation out: each cause is told apart" {
    std.testing.log_level = .err;

    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    _ = try scenario.install();

    const crashes = module_of("publr_shape", "\x00");
    const endless = module_of("publr_shape", "\x03\x40\x0c\x00\x0b\x00");
    const full = module_of("publr_shape", &.{ 0x41, wire.code_of(error.OutOfMemory) });
    const empty = module_of("publr_shape", "\x41\x00");
    const without = module_of("publr_shade", "\x41\x00");

    try put_module(&scenario, crashes);
    try expect_said(&scenario, error.Unavailable, "unreachable");
    try put_module(&scenario, endless);
    try expect_said(&scenario, error.Unavailable, "instruction limit exceeded");
    try put_module(&scenario, full);
    try expect_said(&scenario, error.OutOfMemory, "greeter.greet ran out of memory");

    for ([_][]const u8{ empty, without }) |bytes| {
        try put_module(&scenario, bytes);
        try expect_said(
            &scenario,
            error.Unavailable,
            "its module does not say how it lays out greeter.greet",
        );
    }
}

test "no memory on our side while a plugin's operation is described is out of memory" {
    std.testing.log_level = .err;

    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    _ = try scenario.install();

    const loaded = scenario.host.find_loaded("greeter").?;
    const own = loaded.arena_state;
    var refused: u32 = 0;

    // Every allocation the description is kept in refused in turn, until all of them fit.
    while (refused < 64) : (refused += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
            .fail_index = refused,
        });

        loaded.arena_state = .init(failing.allocator());
        loaded.described = &.{};
        defer {
            loaded.arena_state.deinit();
            loaded.arena_state = own;
            loaded.described = &.{};
        }

        if (scenario.call(admin, "greeter.greet", note)) |_| {
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }

    // More than the list of entries alone: the description itself was refused too.
    try std.testing.expect(refused > 1 and refused < 64);
}
