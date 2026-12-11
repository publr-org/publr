//! JSON is written or read in two places only: an answer to, or a request from, an outside
//! caller (REST, the CLI, MCP, an outside service), and a value stored as JSON. Everything
//! passed between parts of Publr is a value (`.agents/specs/json-only-at-the-edge.md`).
//! A line that writes or reads JSON says why under `// JSON at the edge:` (on the line or
//! directly above it), or lies in a file that is the edge itself. Code written before the
//! rule is counted per file in `json_calls.txt`; a file may hold at most its count, and the
//! count only goes down.
const std = @import("std");

pub const marker = "// JSON at the edge:";

pub const message = "JSON written or read inside Publr: pass the value itself, or say why " ++
    "under `" ++ marker ++ "`";

/// What writes or reads JSON text.
const calls = [_][]const u8{
    "std.json.Stringify.value",
    "Stringify.valueAlloc",
    "parseFromSlice",
    "json.parse(",
    "json_module.parse(",
    "sdk.stringify(",
    "JS_ParseJSON",
    "JS_JSONStringify",
};

/// Files that are the edge or the storage: what they write and read is JSON by design.
const edge = [_][]const u8{
    "src/adapters/rest",
    "src/adapters/cli",
    "src/server/mcp",
    "src/server/oauth",
    "src/sdk/free_json.zig",
    "src/lib/json.zig",
    "src/lib/http",
    "src/store/",
};

const baseline_text = @embedFile("json_calls.txt");

pub fn covers(path: []const u8) bool {
    std.debug.assert(path.len > 0);

    if (!std.mem.startsWith(u8, path, "src/")) {
        return false;
    }

    if (std.mem.endsWith(u8, path, "_test.zig") or std.mem.endsWith(u8, path, "tests.zig")) {
        return false;
    }

    for (edge) |prefix| {
        if (std.mem.startsWith(u8, path, prefix)) {
            return false;
        }
    }

    return true;
}

pub fn allowed(path: []const u8) u32 {
    var lines = std.mem.splitScalar(u8, baseline_text, '\n');

    std.debug.assert(path.len > 0);

    while (lines.next()) |line| {
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;

        if (std.mem.eql(u8, line[space + 1 ..], path)) {
            return std.fmt.parseInt(u32, line[0..space], 10) catch 0;
        }
    }

    return 0;
}

/// The lines of `source` that write or read JSON and say nothing of why: a line that is a
/// comment, or under the marker, is left out, and so is a `test` block: a test hands its
/// fixtures in and reads answers back as an outside caller does.
pub fn find(gpa: std.mem.Allocator, source: []const u8) ![]u32 {
    std.debug.assert(source.len < std.math.maxInt(u32));

    var found: std.ArrayList(u32) = .empty;
    errdefer found.deinit(gpa);

    var lines = std.mem.splitScalar(u8, source, '\n');
    var number: u32 = 0;
    var previous: []const u8 = "";
    var in_test = false;

    while (lines.next()) |line| {
        number += 1;
        defer previous = line;

        if (std.mem.startsWith(u8, line, "test \"")) {
            in_test = true;
        }

        if (in_test) {
            in_test = !std.mem.eql(u8, line, "}");
            continue;
        }

        const trimmed = std.mem.trim(u8, line, " ");

        const said = std.mem.indexOf(u8, line, marker) != null or
            std.mem.indexOf(u8, previous, marker) != null;

        if (std.mem.startsWith(u8, trimmed, "//") or said) {
            continue;
        }

        for (calls) |call| {
            if (std.mem.indexOf(u8, line, call) != null) {
                try found.append(gpa, number);
                break;
            }
        }
    }

    return found.toOwnedSlice(gpa);
}

test "a JSON call is found unless it says why" {
    const source =
        \\const first = std.json.Stringify.valueAlloc(arena, value, .{});
        \\// JSON at the edge: the answer a REST caller reads.
        \\const second = std.json.Stringify.valueAlloc(arena, answer, .{});
        \\// std.json.parseFromSlice in a comment
    ;
    const found = try find(std.testing.allocator, source);
    defer std.testing.allocator.free(found);

    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqual(@as(u32, 1), found[0]);
}

test "a test block hands JSON in as a caller does" {
    const source =
        \\test "reads" {
        \\    const text = std.json.Stringify.valueAlloc(arena, value, .{});
        \\}
        \\const inside = std.json.Stringify.valueAlloc(arena, value, .{});
    ;
    const found = try find(std.testing.allocator, source);
    defer std.testing.allocator.free(found);

    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqual(@as(u32, 4), found[0]);
}
