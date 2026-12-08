//! A `catch` keeps the error it caught. Two shapes lose it, and both have hidden real
//! failures as ordinary answers (a site served open on a setting that did not read, an
//! out-of-memory reported as invalid content):
//!
//! - it drops the error: `catch null`, `catch return false`, `catch ""`, `catch continue`,
//!   a block that ends in a value, or a captured error that is never returned;
//! - it renames the error: `catch return error.Invalid` turns out-of-memory, a database
//!   failure and bad input into one answer.
//!
//! What stays allowed without a word: `catch unreachable`, `catch @panic(...)`, and
//! `catch error.OutOfMemory` / `catch return error.OutOfMemory`. Anything else needs a
//! comment saying why losing the error is right, on the line itself or directly above it,
//! starting `// Dropped error:` ("the cookie is optional: one that does not parse reads as
//! none"). Code in `src/` written before the rule is counted per file in
//! `dropped_errors.txt`; a file may hold at most its count, and the count only goes down.
const std = @import("std");
const Ast = std.zig.Ast;

pub const marker = "// Dropped error:";

pub const Kind = enum {
    dropped,
    renamed,
};

pub const messages = std.EnumArray(Kind, []const u8).init(.{
    .dropped = "catch drops the error: return it, or say why under `" ++ marker ++ "`",
    .renamed = "catch renames the error (out-of-memory becomes something else): keep " ++
        "error.OutOfMemory, or say why under `" ++ marker ++ "`",
});

pub const Place = struct {
    line: u32,
    kind: Kind,
};

pub const places_max: u32 = 100_000;

/// The baseline: each `src/` file written before the rule and the sites it holds.
const baseline_text = @embedFile("dropped_errors.txt");

/// Every catch in `source` that loses its error and carries no `// Dropped error:` comment.
pub fn find(gpa: std.mem.Allocator, source: [:0]const u8) ![]Place {
    std.debug.assert(source.len < std.math.maxInt(u32));

    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);

    var found: std.ArrayList(Place) = .empty;
    errdefer found.deinit(gpa);

    if (tree.errors.len > 0) {
        return found.toOwnedSlice(gpa);
    }

    for (0..tree.nodes.len) |index| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index));

        if (tree.nodeTag(node) != .@"catch") {
            continue;
        }

        const kind = loses(&tree, node) orelse continue;
        const start = tree.tokenStart(tree.nodeMainToken(node));
        const line: u32 = @intCast(std.mem.count(u8, source[0..start], "\n") + 1);

        if (explained(source, start)) {
            continue;
        }

        if (found.items.len == places_max) {
            return error.TooManyPlaces;
        }

        try found.append(gpa, .{
            .line = line,
            .kind = kind,
        });
    }

    std.debug.assert(found.items.len <= places_max);

    return found.toOwnedSlice(gpa);
}

/// How many sites `path` may hold: its count in the baseline, or none.
pub fn allowed(path: []const u8) u32 {
    var lines = std.mem.splitScalar(u8, baseline_text, '\n');

    std.debug.assert(path.len > 0);

    while (lines.next()) |line| {
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;

        if (!std.mem.eql(u8, line[space + 1 ..], path)) {
            continue;
        }

        return std.fmt.parseInt(u32, line[0..space], 10) catch 0;
    }

    return 0;
}

/// Whether the rule covers `path`: core's own code, not the tools around it.
pub fn covers(path: []const u8) bool {
    std.debug.assert(path.len > 0);

    return std.mem.startsWith(u8, path, "src/");
}

fn loses(tree: *const Ast, node: Ast.Node.Index) ?Kind {
    const catch_token = tree.nodeMainToken(node);
    const lhs, const rhs = tree.nodeData(node).node_and_node;
    _ = lhs;

    std.debug.assert(tree.tokenTag(catch_token) == .keyword_catch);

    if (tree.tokenTag(catch_token + 1) == .pipe) {
        const name = tree.tokenSlice(catch_token + 2);

        return if (handles(tree, rhs, name)) null else .dropped;
    }

    return ending(tree, rhs);
}

/// What the end of a catch with no capture does with the error it never named.
fn ending(tree: *const Ast, node: Ast.Node.Index) ?Kind {
    var buffer: [2]Ast.Node.Index = undefined;

    if (tree.blockStatements(&buffer, node)) |statements| {
        if (statements.len == 0) {
            return .dropped;
        }

        return ending(tree, statements[statements.len - 1]);
    }

    const text = std.mem.trim(u8, tree.getNodeSource(node), " \t\n");

    std.debug.assert(text.len > 0);

    if (keeps(text)) {
        return null;
    }

    const value = if (std.mem.startsWith(u8, text, "return ")) text["return ".len..] else text;

    return if (std.mem.startsWith(u8, value, "error.")) .renamed else .dropped;
}

/// A captured error is handled when the code after the capture returns it, switches on it,
/// keeps out-of-memory, or stops the program.
fn handles(tree: *const Ast, node: Ast.Node.Index, name: []const u8) bool {
    const text = tree.getNodeSource(node);
    var returned: [128]u8 = undefined;
    const return_name = std.fmt.bufPrint(&returned, "return {s}", .{name}) catch return true;

    std.debug.assert(name.len > 0);

    if (std.mem.eql(u8, name, "_")) {
        return keeps(std.mem.trim(u8, text, " \t\n"));
    }

    const kept = std.mem.indexOf(u8, text, return_name) != null or
        std.mem.indexOf(u8, text, "error.OutOfMemory") != null or
        std.mem.indexOf(u8, text, "unreachable") != null or
        std.mem.indexOf(u8, text, "@panic(") != null;

    return kept or passed_on(text, name);
}

/// The error goes on to code that answers it (`admin.fail(session, err, back)`, `switch (err)`):
/// named anywhere but in a log line.
fn passed_on(text: []const u8, name: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');

    std.debug.assert(name.len > 0);

    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "log.") != null) {
            continue;
        }

        if (names(line, name)) {
            return true;
        }
    }

    return false;
}

fn names(line: []const u8, name: []const u8) bool {
    var from: usize = 0;

    std.debug.assert(name.len > 0);

    while (std.mem.indexOfPos(u8, line, from, name)) |at| {
        const end = at + name.len;
        const open_before = at == 0 or !word_byte(line[at - 1]);
        const open_after = end == line.len or !word_byte(line[end]);

        if (open_before and open_after) {
            return true;
        }

        from = end;
    }

    return false;
}

fn word_byte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '.';
}

fn keeps(text: []const u8) bool {
    const kept = [_][]const u8{
        "unreachable",
        "@panic(",
        "error.OutOfMemory",
        "return error.OutOfMemory",
        // A writer fails only with WriteFailed: naming it again changes nothing.
        "error.WriteFailed",
        "return error.WriteFailed",
    };

    std.debug.assert(text.len > 0);

    for (kept) |start| {
        if (std.mem.startsWith(u8, text, start)) {
            return true;
        }
    }

    return false;
}

/// A `// Dropped error:` comment on the catch's line or in the comment lines right above it.
fn explained(source: []const u8, offset: u32) bool {
    const newline = std.mem.lastIndexOfScalar(u8, source[0..offset], '\n');
    const line_start = if (newline) |at| at + 1 else 0;
    const line_end = std.mem.indexOfScalarPos(u8, source, offset, '\n') orelse source.len;

    std.debug.assert(line_start <= offset);

    if (std.mem.indexOf(u8, source[line_start..line_end], marker) != null) {
        return true;
    }

    var end = line_start;

    while (end > 0) {
        const above_end = end - 1;
        const above_start = if (std.mem.lastIndexOfScalar(u8, source[0..above_end], '\n')) |at|
            at + 1
        else
            0;
        const above = std.mem.trim(u8, source[above_start..above_end], " \t");

        if (!std.mem.startsWith(u8, above, "//")) {
            return false;
        }

        if (std.mem.indexOf(u8, above, marker) != null) {
            return true;
        }

        end = above_start;
    }

    return false;
}

fn find_in(source: [:0]const u8) ![]Place {
    return find(std.testing.allocator, source);
}

test "a catch that drops or renames the error is found" {
    const source =
        \\fn reads() ?u8 {
        \\    const first = read() catch null;
        \\    const second = read() catch return error.Invalid;
        \\    const third = read() catch |err| {
        \\        std.log.err("{t}", .{err});
        \\        return null;
        \\    };
        \\    const fifth = read() catch |err| {
        \\        std.log.warn("{t}", .{err});
        \\        return null;
        \\    };
        \\    _ = .{ fifth, first, second, third };
        \\}
    ;
    const found = try find_in(source);
    defer std.testing.allocator.free(found);

    try std.testing.expectEqual(@as(usize, 4), found.len);
    try std.testing.expectEqual(Kind.dropped, found[0].kind);
    try std.testing.expectEqual(Kind.renamed, found[1].kind);
    try std.testing.expectEqual(Kind.dropped, found[2].kind);
}

test "a catch that keeps the error, or says why it drops it, passes" {
    const source =
        \\fn reads() !u8 {
        \\    const fourth = read() catch unreachable;
        \\    const first = read() catch return error.OutOfMemory;
        \\    const second = read() catch |err| return err;
        \\    const third = read() catch |err| switch (err) {
        \\        error.OutOfMemory => return err,
        \\        else => return error.Invalid,
        \\    };
        \\    // Dropped error: the cookie is optional; one that does not parse reads as none.
        \\    const fifth = read() catch null;
        \\    const sixth = read() catch |err| return fail(session, err);
        \\    _ = .{ sixth, fifth, fourth, first, second, third };
        \\}
    ;
    const found = try find_in(source);
    defer std.testing.allocator.free(found);

    try std.testing.expectEqual(@as(usize, 0), found.len);
}
