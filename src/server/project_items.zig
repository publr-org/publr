//! What a project's folder holds that is the project: what goes with it to another computer,
//! into a branch and back in a merge. The rest beside it (`data/`, built pages, test results,
//! a clone's link) belongs to the computer.
const std = @import("std");

pub const manifest = "publr.zon";
pub const apps = "apps";
pub const plugins = "plugins";
/// The project's own browser tests: source, read only by `publr test`, never served.
pub const tests = "tests";
pub const all = [_][]const u8{ manifest, apps, plugins, tests };

/// Whether a file or folder inside the project's `item` stays behind: hidden names, what a
/// build leaves (`zig-out`), and the packages installed for the tests' editor.
pub fn left_behind(item: []const u8, basename: []const u8) bool {
    std.debug.assert(item.len > 0);
    std.debug.assert(basename.len > 0);

    if (basename[0] == '.' or std.mem.eql(u8, basename, "zig-out")) {
        return true;
    }

    return std.mem.eql(u8, item, tests) and std.mem.eql(u8, basename, "node_modules");
}

test "installed packages stay behind among the tests alone" {
    try std.testing.expect(left_behind(tests, "node_modules"));
    try std.testing.expect(!left_behind("apps/www", "node_modules"));
    try std.testing.expect(!left_behind(tests, "buy.spec.ts"));
    try std.testing.expect(left_behind("plugins/shop", "zig-out"));
    try std.testing.expect(left_behind(apps, ".DS_Store"));
}
