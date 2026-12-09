//! The files that say what made an app's output folder, kept at its root where no page can
//! be served from (a dot-segment is never a page): the stamp of the build that made it
//! whole, or of the `--dev` folder made ready for pages built on their first visit, and the
//! mark that `serve` dropped pages from it since.

const std = @import("std");
const state = @import("state.zig");
const App = state.App;

/// The file a full build leaves in an app's output folder: the stamp that built it.
pub const marker_path = ".publr-build";
/// The marker of a folder prepared for pages built on their first visit (`Options.on_demand`):
/// its assets and public files current, its pages built as they are asked for.
pub const on_demand_marker_path = ".publr-on-demand";
pub const marker_len_max: u32 = state.version_len + 1;
/// Written when `serve` drops pages after a change (each built again on its first visit):
/// the folder is current for serving but no longer holds every page, so a static export
/// (`publr build`) builds it whole. A build starts from an emptied folder, which takes it
/// away.
pub const dropped_path = ".publr-dropped";

/// Whether the app's output folder was built by this app, at this address.
pub fn marker_matches(app: *const App) bool {
    return marker_matches_at(app, marker_path);
}

/// Whether the folder is current for how the app is served: built whole, or, under `--dev`,
/// prepared for pages built on their first visit. Neither takes the other's folder: a page
/// `--dev` builds is not the one production serves (islands tinted, nothing kept).
pub fn current(app: *const App) bool {
    std.debug.assert(app.output != null);

    if (app.options.on_demand) {
        return marker_matches_at(app, on_demand_marker_path);
    }

    return marker_matches(app);
}

fn marker_matches_at(app: *const App, path: []const u8) bool {
    std.debug.assert(app.output != null);
    std.debug.assert(app.program != null);

    var buffer: [marker_len_max]u8 = undefined;
    const out = app.output.?;
    // Dropped error: a marker missing or unreadable matches nothing, and the app is built.
    const read = out.readFile(app.io, path, &buffer) catch return false;
    const found = std.mem.trimEnd(u8, read, "\r\n");

    std.debug.assert(read.len <= marker_len_max);

    return std.mem.eql(u8, found, &app.build_stamp);
}

/// The folder's marker: built whole, or prepared for pages built on their first visit; the
/// other one goes, so a folder is never taken for what it is not.
pub fn write_marker(app: *const App) !void {
    std.debug.assert(app.output != null);
    std.debug.assert(app.program != null);

    const written = if (app.options.on_demand) on_demand_marker_path else marker_path;
    const other = if (app.options.on_demand) marker_path else on_demand_marker_path;

    app.output.?.deleteFile(app.io, other) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };

    var buffer: [marker_len_max]u8 = undefined;
    const line = try std.fmt.bufPrint(&buffer, "{s}\n", .{&app.build_stamp});

    std.debug.assert(line.len == marker_len_max);

    try app.output.?.writeFile(app.io, .{
        .sub_path = written,
        .data = line,
    });
}

/// Whether `serve` dropped pages from the folder since it was built whole.
pub fn dropped(app: *const App) bool {
    std.debug.assert(app.output != null);
    std.debug.assert(dropped_path[0] == '.');

    const found = app.output.?.statFile(app.io, dropped_path, .{});

    if (found) |_| {
        return true;
    } else |err| {
        // Dropped error: a mark that cannot be read is taken as set, so an export builds
        // the folder whole rather than leave a page out.
        return err != error.FileNotFound;
    }
}

/// The app's folder marked as missing pages a change dropped. Best effort: a mark that
/// cannot be written is said on stderr.
pub fn mark_dropped(app: *const App) void {
    std.debug.assert(app.output != null);
    std.debug.assert(dropped_path.len > 0);

    // Under `--dev` no page is built ahead: its folder is never exported as it is.
    if (app.options.on_demand) {
        return;
    }

    app.output.?.writeFile(app.io, .{
        .sub_path = dropped_path,
        .data = "",
    }) catch |err| {
        // Dropped error: best effort, said; the next export misses only the pages dropped.
        std.debug.print("apps: {s}: {s} not written: {s}\n", .{
            app.spec.name,
            dropped_path,
            @errorName(err),
        });
    };
}

/// The folder holds every page again: the builder beside `serve` wrote each one dropped.
pub fn clear_dropped(app: *const App) void {
    std.debug.assert(app.output != null);
    std.debug.assert(dropped_path[0] == '.');

    app.output.?.deleteFile(app.io, dropped_path) catch |err| switch (err) {
        error.FileNotFound => {},
        // Dropped error: said; an export builds the folder whole, as it would have.
        else => std.debug.print("apps: {s}: {s} not removed: {s}\n", .{
            app.spec.name,
            dropped_path,
            @errorName(err),
        }),
    };
}

test "the markers can never be served as pages" {
    // `built_page` refuses any path with a dot-segment, so the markers stay private.
    for ([_][]const u8{ marker_path, on_demand_marker_path, dropped_path }) |path| {
        try std.testing.expect(std.mem.startsWith(u8, path, "."));
        try std.testing.expect(std.mem.indexOfScalar(u8, path, '/') == null);
    }
}
