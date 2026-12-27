//! The media library's own script (`ui/components/MediaLibrary/MediaLibrary.ptsx`), as the
//! admin serves it, run without a browser: what a search or a filter does before it asks the
//! server for files.
const std = @import("std");
const engine = @import("../../../template/javascript/vm.zig");

const stores_js = @embedFile("admin_stores_js");

/// As much of PublrJS and the browser as the script reads when its address changes.
const around =
    \\const made = {};
    \\const Publr = {
    \\  ref: () => ({ current: null }),
    \\  reactive: (value) => value,
    \\  dt: (_, text) => text,
    \\  dtn: (_, text) => text,
    \\  createContextStore: (name, make) => { made[name] = make(); },
    \\};
    \\class URLSearchParams {
    \\  constructor(text = "") {
    \\    this.pairs = text.split("&").filter(Boolean).map((pair) => pair.split("="));
    \\  }
    \\  getAll(name) {
    \\    return this.pairs.filter((pair) => pair[0] === name).map((pair) => pair[1]);
    \\  }
    \\  get(name) { return this.getAll(name)[0] ?? null; }
    \\  set(name, value) { this.pairs.push([name, value]); }
    \\  append(name, value) { this.set(name, value); }
    \\  toString() { return this.pairs.map((pair) => pair.join("=")).join("&"); }
    \\}
    \\class URL {
    \\  constructor(address) { this.searchParams = new URLSearchParams(address.split("?")[1]); }
    \\}
    \\const location = { href: "" };
    \\const filters_at = (address) => {
    \\  location.href = address;
    \\  made["media-library"].actions.came_back({}, { event: {} });
    \\  return made["media-library"].state.current_pills
    \\    .map((pill) => `${pill.label}: ${pill.value}`).join(", ");
    \\};
;

/// The library's part of the admin's script, between its name and the next component's.
fn library_script() []const u8 {
    const named = "\n// MediaLibrary\n";
    const start = std.mem.indexOf(u8, stores_js, named).? + named.len;
    const end = std.mem.indexOfPos(u8, stores_js, start, "\n// ") orelse stores_js.len;

    std.debug.assert(end > start);

    return stores_js[start..end];
}

test "the media library takes a search and every filter from its address" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();

    var vm = try engine.VM.init(arena_state.allocator());
    defer vm.deinit();

    vm.free(try vm.eval(around, "around.js"));
    vm.free(try vm.eval(library_script(), "stores.js"));

    const cases = [_][2][]const u8{
        .{ "filters_at('/admin/media')", "Type: Any" },
        .{ "filters_at('/admin/media?search=boat')", "Type: Any" },
        .{ "filters_at('/admin/media?type=video')", "Type: Videos" },
        .{ "filters_at('/admin/media?size=large')", "Type: Any, Size: Over 10 MB" },
        .{
            "filters_at('/admin/media?type=pdf&visibility=private')",
            "Type: PDFs, Visibility: Private",
        },
    };

    for (cases) |case| {
        const said = vm.eval(case[0], "test.js") catch |err| {
            std.debug.print("{s}: {s}\n", .{ case[0], vm.failure });

            return err;
        };
        defer vm.free(said);

        try std.testing.expectEqualStrings(case[1], try vm.text(said));
    }
}
