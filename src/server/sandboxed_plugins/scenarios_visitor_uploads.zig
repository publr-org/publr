//! Files visitors send with an operation's input, on the test plugin `jobs`: a CV checked
//! against its field's rule and kept as a private file of the plugin's media type, handed to
//! `apply` by reference; a file of the wrong kind or too large refused beside its field; a
//! file the caller names itself never taken.
const std = @import("std");
const registry = @import("../registry.zig");
const scenarios = @import("scenarios.zig");
const scenarios_remotes = @import("scenarios_remotes.zig");
const files_module = @import("../../lib/files.zig");
const media = @import("../../operations/media.zig");
const store = @import("../../store.zig");

const Scenario = scenarios.Scenario;
const jobs = @embedFile("sandboxed_plugin_jobs");
const Take = media.taken.Take;

const pdf = "%PDF-1.4\n% Ann's CV\n%%EOF\n";

const Sending = struct {
    token: []const u8,
    name: []const u8,
    bytes: []const u8,
};

fn taken(scenario: *Scenario, files: files_module.Files, sending: Sending) !Take.Out {
    std.debug.assert(sending.token.len > 0);
    std.debug.assert(sending.name.len > 0);

    try files.write(.incoming, sending.token, sending.bytes);

    var system = scenario.ctx(.system);

    system.files = files;

    return registry.SDK.dispatch(&system, Take, .{
        .operation = "jobs.apply",
        .field = "cv",
        .upload = sending.token,
        .filename = sending.name,
    });
}

fn problem_of(scenario: *Scenario, files: files_module.Files, sending: Sending) ![]const u8 {
    std.debug.assert(sending.token.len > 0);
    std.debug.assert(sending.name.len > 0);

    try files.write(.incoming, sending.token, sending.bytes);

    var system = scenario.ctx(.system);

    system.files = files;

    const refused = registry.SDK.dispatch(&system, Take, .{
        .operation = "jobs.apply",
        .field = "cv",
        .upload = sending.token,
        .filename = sending.name,
    });

    try std.testing.expectError(error.Invalid, refused);
    try std.testing.expectEqualStrings("cv", system.problems[0].field);

    return system.problems[0].message;
}

test "a visitor's CV: kept private as the plugin's file, handed to the operation by reference" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    const root = try scenario.temporary.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(root);

    var disk = try files_module.Disk.open(std.testing.io, root);
    defer disk.close();

    const files: files_module.Files = .{
        .disk = &disk,
    };

    _ = try scenarios_remotes.put(&scenario, "jobs.wasm", jobs);
    try scenarios_remotes.enable(&scenario, "jobs");

    const arena = scenario.harness.fixed.allocator();
    const cv = try taken(&scenario, files, .{
        .token = "aaaaaaaaaaaaaaaaaaaa",
        .name = "cv.pdf",
        .bytes = pdf,
    });
    const system = scenario.ctx(.system);
    const row = (try store.media.get(system.db, arena, cv.id)).?;

    try std.testing.expect(row.private);
    try std.testing.expectEqualStrings("application/pdf", cv.mime_type);
    try std.testing.expectEqual(@as(u64, pdf.len), cv.size);

    // The visitor's call names the kept file: the application holds it.
    var visitor = scenario.ctx(.anonymous);

    visitor.uploads = &.{cv.id};

    const input = try std.fmt.allocPrint(
        arena,
        "{{\"name\":\"Ann\",\"cv\":{{\"id\":\"{s}\",\"filename\":\"cv.pdf\"," ++
            "\"mime_type\":\"application/pdf\",\"size\":{d}}}}}",
        .{ cv.id, cv.size },
    );
    const answer = try registry.SDK.call_json(&visitor, "jobs.apply", input);

    try std.testing.expect(std.mem.indexOf(u8, answer, "\"size\":") != null);

    const pointing = try store.values.referrers(system.db, arena, cv.id, .editing);

    try std.testing.expectEqual(@as(usize, 1), pointing.len);

    // A caller naming a file itself, even a kept one, is refused beside the field.
    var forging = scenario.ctx(.anonymous);
    const forged = registry.SDK.call_json(&forging, "jobs.apply", input);

    try std.testing.expectError(error.Invalid, forged);
    try std.testing.expectEqualStrings("cv", forging.problems[0].field);

    // Anything but a PDF, or one past 1 MiB, is refused beside the field.
    const large: [(1 << 20) + 1]u8 = @splat('%');
    const exe = try problem_of(&scenario, files, .{
        .token = "bbbbbbbbbbbbbbbbbbbb",
        .name = "cv.exe",
        .bytes = "MZ\x90\x00",
    });
    const zip = try problem_of(&scenario, files, .{
        .token = "cccccccccccccccccccc",
        .name = "cv.zip",
        .bytes = "PK\x03\x04",
    });
    const big = try problem_of(&scenario, files, .{
        .token = "dddddddddddddddddddd",
        .name = "cv.pdf",
        .bytes = &large,
    });
    const lying = try problem_of(&scenario, files, .{
        .token = "eeeeeeeeeeeeeeeeeeee",
        .name = "cv.pdf",
        .bytes = "MZ\x90\x00",
    });

    try std.testing.expect(std.mem.indexOf(u8, exe, "not taken") != null);
    try std.testing.expect(std.mem.indexOf(u8, zip, "not taken") != null);
    try std.testing.expect(std.mem.indexOf(u8, big, "1 MB") != null);
    try std.testing.expect(std.mem.indexOf(u8, lying, "not what its name says") != null);

    // Only core keeps a visitor's file.
    try files.write(.incoming, "ffffffffffffffffffff", pdf);

    var someone = scenario.ctx(.anonymous);

    someone.files = files;
    try std.testing.expectError(error.Denied, registry.SDK.dispatch(&someone, Take, .{
        .operation = "jobs.apply",
        .field = "cv",
        .upload = "ffffffffffffffffffff",
        .filename = "cv.pdf",
    }));
}
