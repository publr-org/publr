//! The record form in a real browser, on a site of its own: a type laid out in tabs with a
//! section in one, whose edits must each say they are saved. `publr test` runs it on a copy of
//! the site; skipped, and said, where there is no browser.
const std = @import("std");
const smoke = @import("../smoke.zig");

const email = "form@example.com";
const spec = @embedFile("record_form.spec.ts");
const bean =
    \\{"handle":"bean","name":"Bean","plural_name":"Beans","public":true,"title_field":"title",
    \\ "fields":[
    \\  {"name":"title","label":"Title","kind":"string"},
    \\  {"name":"basics","label":"Basics","kind":"tab"},
    \\  {"name":"farm","label":"Farm","kind":"string"},
    \\  {"name":"more","label":"More","kind":"tab"},
    \\  {"name":"origin","label":"Origin","kind":"accordion"},
    \\  {"name":"region","label":"Region","kind":"string"}]}
;

pub fn expect_form(init: std.process.Init, binary: []const u8, work_dir: []const u8) !void {
    std.debug.assert(binary.len > 0);
    std.debug.assert(work_dir.len > 0);

    const arena = init.arena.allocator();
    const cwd = std.Io.Dir.cwd();
    const dir = try std.fmt.allocPrint(arena, "{s}/record_form", .{work_dir});
    const setup = [_][]const u8{
        "project",
        "init",
        "--email",
        email,
        "--display_name",
        "Form",
        "--password",
        "form smoke pass",
    };
    const create_type = [_][]const u8{
        "--as", email, "content_type", "create", "--definition", bean,
    };
    const create_record = [_][]const u8{
        "--as",   email,  "record",     "create",
        "--type", "bean", "--document", "{\"title\":\"One\"}",
    };

    try cwd.createDirPath(init.io, dir);
    try cwd.writeFile(init.io, .{
        .sub_path = try std.fmt.allocPrint(arena, "{s}/record_form.spec.ts", .{dir}),
        .data = spec,
    });
    try smoke.expect_contains(init, binary, dir, &setup, "\"roles\": [");
    try smoke.expect_contains(init, binary, dir, &create_type, "\"handle\": \"bean\"");
    try smoke.expect_contains(init, binary, dir, &create_record, "\"status\": \"draft\"");

    const result = try smoke.run_publr(init, binary, dir, &.{ "test", "record_form.spec.ts" });

    if (std.mem.indexOf(u8, result.stderr, "no browser here") != null) {
        std.debug.print("smoke: record form: skipped, there is no browser here\n", .{});
        return;
    }

    if (std.mem.indexOf(u8, result.stdout, "1 passed, 0 failed") == null) {
        std.debug.print("smoke: record form: {s}{s}\n", .{ result.stdout, result.stderr });
        return error.SmokeFailed;
    }
}
