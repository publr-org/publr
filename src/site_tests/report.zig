//! What `publr test --report` leaves: one page with every test's steps in plain words and the
//! picture of the page at each, opened in the person's browser. It asks nothing of a server:
//! what happened is in the page, the pictures lie beside it.

const std = @import("std");
const builtin = @import("builtin");

/// Inside the results folder; a new run starts it again.
pub const folder = "report";

const slot = "/*RUN*/";
const page_source = @embedFile("report.html");
/// Where what reads two looks at a page goes, which the runner reads them with too.
const shared_slot = "/*DIFFERENCES*/";
const shared_source = @embedFile("differences.js");
const source_bytes_max: u32 = 4 << 20;

/// What was compared, when the run is two sites and not tests: what people call each side.
pub const Sides = struct {
    before: []const u8,
    after: []const u8,
    /// Pages not looked at.
    left: u32 = 0,
};

/// The page written into `dir`; answers its whole path.
pub fn write(
    init: std.process.Init,
    dir: []const u8,
    site: []const u8,
    reports: []const []const u8,
    files: []const []const u8,
    sides: ?Sides,
    /// What the checks before an update found, as JSON; empty for none.
    checks: []const u8,
) ![]const u8 {
    std.debug.assert(reports.len > 0 or checks.len > 0);
    std.debug.assert(dir.len > 0);

    const arena = init.arena.allocator();
    const cwd = std.Io.Dir.cwd();
    var said: std.Io.Writer.Allocating = .init(arena);

    try write_json(&said.writer, site, reports, files, sides, checks, init.io);

    const at = std.mem.indexOf(u8, page_source, slot).?;
    const shared = std.mem.indexOfPos(u8, page_source, at, shared_slot).?;
    // Nothing a test or a page said may end the element it sits in.
    const data = try std.mem.replaceOwned(u8, arena, said.written(), "<", "\\u003c");
    const path = try std.fs.path.join(arena, &.{ dir, "index.html" });

    try cwd.createDirPath(init.io, dir);
    try cwd.writeFile(init.io, .{
        .sub_path = path,
        .data = try std.mem.concat(arena, u8, &.{
            page_source[0..at],
            data,
            page_source[at + slot.len .. shared],
            shared_source,
            page_source[shared + shared_slot.len ..],
        }),
    });

    return cwd.realPathFileAlloc(init.io, path, arena);
}

/// A test's report without the list of what was on each picture: only the page compares those,
/// and `--json` is read by people's agents.
pub fn without_pieces(arena: std.mem.Allocator, report: []const u8) ![]const u8 {
    std.debug.assert(report.len > 0);

    // JSON at the edge: a test's report as the script wrote it.
    var parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, report, .{});

    if (parsed == .object) {
        _ = parsed.object.orderedRemove("pieces");
    }

    // JSON at the edge: what `--json` prints.
    return std.json.Stringify.valueAlloc(arena, parsed, .{});
}

/// `{ site, at, compare, checks, tests, files }`: `reports` as the script wrote them, `checks`
/// as given, and the source of each of `files`, to show the line a step came from.
pub fn write_json(
    out: *std.Io.Writer,
    site: []const u8,
    reports: []const []const u8,
    files: []const []const u8,
    sides: ?Sides,
    checks: []const u8,
    io: std.Io,
) !void {
    std.debug.assert(site.len > 0);

    // JSON at the edge: what `--json` prints and the report's page reads.
    var json: std.json.Stringify = .{
        .writer = out,
    };

    try json.beginObject();
    try json.objectField("site");
    try json.write(site);
    try json.objectField("at");
    try json.write(std.Io.Timestamp.now(io, .real).toMilliseconds());
    try json.objectField("compare");
    try json.write(sides);

    if (checks.len > 0) {
        try json.objectField("checks");
        try json.print("{s}", .{checks});
    }

    try json.objectField("tests");
    try json.beginArray();

    for (reports) |report| {
        try json.print("{s}", .{report});
    }

    try json.endArray();
    try json.objectField("files");
    try json.beginObject();

    for (files) |file| {
        const source = try std.Io.Dir.cwd().readFileAlloc(
            io,
            file,
            std.heap.page_allocator,
            .limited(source_bytes_max),
        );
        defer std.heap.page_allocator.free(source);

        try json.objectField(file);
        try json.write(source);
    }

    try json.endObject();
    try json.endObject();
}

/// The page in the person's browser; nothing where there is no screen, or with
/// `PUBLR_NO_BROWSER`.
pub fn open(init: std.process.Init, page: []const u8) void {
    std.debug.assert(std.fs.path.isAbsolute(page));

    const environment = init.environ_map;

    if (environment.get("PUBLR_NO_BROWSER") != null) {
        return;
    }

    const screen = environment.get("DISPLAY") != null or
        environment.get("WAYLAND_DISPLAY") != null;
    const opener = switch (builtin.os.tag) {
        .macos => "open",
        .linux => if (screen) "xdg-open" else return,
        else => return,
    };
    var child = std.process.spawn(init.io, .{
        .argv = &.{ opener, page },
        .stdout = .ignore,
        .stderr = .ignore,
        // Dropped error: the page's path was printed; opening it is a convenience.
    }) catch return;

    // Dropped error: the same.
    _ = child.wait(init.io) catch return;
}

test "what is printed leaves out the pieces" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    try std.testing.expectEqualStrings(
        \\{"title":"buys","ms":2.5}
    , try without_pieces(arena_state.allocator(),
        \\{"title":"buys","ms":2.5,"pieces":{"1-1.jpg":[["text","Tea",1,2,3,4,"red"]]}}
    ));
}

test "the page has one place for what happened" {
    try std.testing.expectEqual(1, std.mem.count(u8, page_source, slot));
    try std.testing.expectEqual(1, std.mem.count(u8, page_source, shared_slot));
}
