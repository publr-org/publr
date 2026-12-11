//! A folder with no site: Publr's own docs answer, a read, an unknown command, the `publr`
//! command's own word and a device each say why they cannot run, and none of them makes a
//! database there; the kinds of app a project starts with answer anywhere.
const std = @import("std");
const smoke = @import("../smoke.zig");

pub fn expect_no_site(init: std.process.Init, binary: []const u8, work_dir: []const u8) !void {
    std.debug.assert(binary.len > 0);
    std.debug.assert(work_dir.len > 0);

    const arena = init.arena.allocator();
    const dir = try std.fmt.allocPrint(arena, "{s}/no-site", .{work_dir});
    const sentence = "A long sentence a person wrote about what went wrong, " ++
        "well past the longest name an operation may have, with spaces and a comma";
    const report = [_][]const u8{ "report", sentence, "--notes", "notes.txt" };
    const read = [_][]const u8{ "heartbeat", "check" };
    const device = [_][]const u8{ "--device", "d1", "user", "list" };

    try std.Io.Dir.cwd().createDirPath(init.io, dir);
    try smoke.expect_contains(init, binary, dir, &.{"--commands"}, "heartbeat check");
    try smoke.expect_contains(init, binary, dir, &.{ "user", "--help" }, "user list");
    try smoke.expect_failure(init, binary, dir, &read, "no Publr site here");
    try smoke.expect_failure(init, binary, dir, &.{ "nope", "verb" }, "unknown command \"nope\"");
    try smoke.expect_failure(init, binary, dir, &report, "the `publr` command's");
    try smoke.expect_failure(init, binary, dir, &device, "the site that approved it");

    // What is asked before there is a project answers anywhere (Desktop's welcome lists the
    // kinds of app from a folder of its own): in a folder apart, as it makes a site there.
    const presets_dir = try std.fmt.allocPrint(arena, "{s}/no-site-presets", .{work_dir});

    try std.Io.Dir.cwd().createDirPath(init.io, presets_dir);
    const presets = [_][]const u8{ "--as-admin", "preset", "list" };

    try smoke.expect_contains(init, binary, presets_dir, &presets, "\"website\"");

    const data = try std.fs.path.join(arena, &.{ dir, "data" });

    if (std.Io.Dir.cwd().access(init.io, data, .{})) {
        std.debug.print("smoke: no site: a command made {s}\n", .{data});
        return error.SmokeFailed;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
}
