const std = @import("std");
const sdk = @import("../../../sdk.zig");
const model = @import("../../../model.zig");
const store = @import("../../../store.zig");
const registry = @import("../../../server/registry.zig");
const types = @import("../../content_type.zig");
const groq = @import("../../../lib/groq.zig");
const pages = @import("pages.zig");
const cli = @import("../../../adapters/cli.zig");
const errors = @import("../../errors.zig");

const SDK = registry.SDK;

const notes: u32 = 8_000;
const body_bytes: u32 = 2_400;

const note_type: model.content_type.Def = .{
    .handle = "note",
    .name = "Note",
    .public = true,
    .fields = &.{
        .{
            .name = "title",
            .label = "Title",
            .kind = "string",
        },
        .{
            .name = "body",
            .label = "Body",
            .kind = "text",
        },
    },
};

fn cut_text(arena: std.mem.Allocator, text: []const u8) !?groq.tree.Query {
    std.debug.assert(text.len > 0);

    var problem: groq.Problem = .{};
    const parsed = try groq.parse(arena, text, &problem);

    return pages.cut(arena, &parsed, 25, 50);
}

test "query pages: a list of records is cut where the store reads, anything else is not" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const listed = [_][]const u8{
        "*",
        "*[_type == \"note\"]",
        "*[_type == \"note\"]{ title }",
        "*[_type == \"note\"].title",
        "*[_type == \"note\"] | order(title desc)",
        "*[_type == \"note\"] | order(title){ title, \"by\": author->name }",
    };

    for (listed) |text| {
        errdefer std.debug.print("not cut: {s}\n", .{text});

        try std.testing.expect(try cut_text(arena, text) != null);
    }

    const whole = [_][]const u8{
        "*[_type == \"note\"][0...10]",
        "*[_type == \"note\"][0]",
        "count(*[_type == \"note\"])",
        "*[_type == \"note\"]{ title }[title == \"a\"]",
        "*[_type == \"note\"].tags[]",
        "*[_type == \"note\"] | order(lower(title))",
        "*[_type == \"note\"][$from...$to]",
        "{ \"all\": *[_type == \"note\"] }",
    };

    for (whole) |text| {
        errdefer std.debug.print("cut: {s}\n", .{text});

        try std.testing.expect(try cut_text(arena, text) == null);
    }
}

/// A site with the `note` type and an administrator, `ada@example.com`.
fn site(harness: *sdk.testing.Harness) !void {
    std.debug.assert(note_type.fields.len == 2);

    try harness.init();
    errdefer harness.deinit();

    var system = harness.ctx(.system);

    try SDK.bootstrap(&system);
    _ = try SDK.dispatch(&system, types.Create, .{
        .definition = note_type,
    });
    _ = try @import("../../../store/users.zig").insert(
        &harness.fixture.connection,
        std.testing.io,
        harness.fixed.allocator(),
        .{
            .email = "ada@example.com",
            .display_name = "Ada",
            .password_hash = "$argon2id$x",
            .roles = &.{"admin"},
            .now_ms = 0,
        },
    );
}

/// `record query --query <text>` on the command line, in a request's memory: its exit code.
fn asked(
    harness: *sdk.testing.Harness,
    text: []const u8,
    printed: *std.Io.Writer,
    refused: *std.Io.Writer,
) !u8 {
    std.debug.assert(text.len > 0);

    const arena_bytes = try std.testing.allocator.alloc(u8, model.limits.request_arena_bytes);
    defer std.testing.allocator.free(arena_bytes);

    var fixed = std.heap.FixedBufferAllocator.init(arena_bytes);
    const args = [_][]const u8{
        "--as", "ada@example.com", "record", "query", "--query", text,
    };

    return cli.CLI(SDK).run(
        &harness.fixture.connection,
        std.testing.io,
        fixed.allocator(),
        &harness.auth,
        &args,
        printed,
        .{
            .err = refused,
            .scratch = &harness.scratch,
            .call_scratch = &harness.call_scratch,
        },
    );
}

/// How many entries the error log holds.
fn logged(harness: *sdk.testing.Harness) !u32 {
    var system = harness.ctx(.system);
    const listed = try SDK.dispatch(&system, errors.List, .{});

    std.debug.assert(listed.entries.len < 1000);

    return @intCast(listed.entries.len);
}

const Answer = struct {
    result: []const struct {
        title: []const u8,
        body: []const u8 = "",
    },
    problems: []const pages.Problem,
    failed: ?struct {
        name: []const u8,
        message: []const u8,
    } = null,
};

test "query pages: every record of a type larger than a request's memory, answered whole" {
    var harness: sdk.testing.Harness = undefined;
    try site(&harness);
    defer harness.deinit();

    try store.filled_site.fill_notes(&harness.fixture.connection, 1, notes, body_bytes);

    const gpa = std.testing.allocator;
    var printed: std.Io.Writer.Allocating = .init(gpa);
    defer printed.deinit();

    var refused_buffer: [1024]u8 = undefined;
    var refused: std.Io.Writer = .fixed(&refused_buffer);
    const text = "*[_type == \"note\"]{ title, body }";
    const code = try asked(&harness, text, &printed.writer, &refused);

    errdefer std.debug.print("{s}\n", .{refused.buffered()});

    try std.testing.expectEqual(@as(u8, 0), code);

    // More than the request's memory, every note once, in the store's order.
    const answer = printed.written();

    try std.testing.expect(answer.len > model.limits.request_arena_bytes);

    const parsed = try std.json.parseFromSlice(Answer, gpa, answer, .{});
    defer parsed.deinit();

    try std.testing.expectEqual(@as(usize, notes), parsed.value.result.len);
    try std.testing.expectEqual(@as(usize, body_bytes), parsed.value.result[notes - 1].body.len);
    try std.testing.expect(parsed.value.failed == null);

    var seen = try std.DynamicBitSet.initEmpty(gpa, notes + 1);
    defer seen.deinit();

    for (parsed.value.result) |note| {
        const number = try std.fmt.parseInt(u32, note.title["Note ".len..], 16);

        try std.testing.expect(!seen.isSet(number));
        seen.set(number);
    }
}

test "query pages: a page whose answer is too large is read again, smaller" {
    var harness: sdk.testing.Harness = undefined;
    try site(&harness);
    defer harness.deinit();

    // 25 of them answer 2.2 MB, more than one answer holds; 12 fit.
    try store.filled_site.fill_notes(&harness.fixture.connection, 1, 40, 88_000);

    const gpa = std.testing.allocator;
    var printed: std.Io.Writer.Allocating = .init(gpa);
    defer printed.deinit();

    var refused_buffer: [1024]u8 = undefined;
    var refused: std.Io.Writer = .fixed(&refused_buffer);
    const text = "*[_type == \"note\"] | order(title){ title, body }";
    const code = try asked(&harness, text, &printed.writer, &refused);

    errdefer std.debug.print("{s}\n", .{refused.buffered()});

    try std.testing.expectEqual(@as(u8, 0), code);

    const parsed = try std.json.parseFromSlice(Answer, gpa, printed.written(), .{});
    defer parsed.deinit();

    try std.testing.expectEqual(@as(usize, 40), parsed.value.result.len);
    try std.testing.expectEqualStrings("Note 0000028", parsed.value.result[39].title);

    // A page read again smaller is no failure: nothing in the error log.
    try std.testing.expectEqual(@as(u32, 0), try logged(&harness));
}

test "query pages: a record too large alone ends the answer as JSON, naming it" {
    var harness: sdk.testing.Harness = undefined;
    try site(&harness);
    defer harness.deinit();

    // Thirty small notes, then one whose answer below is 2.4 MB, then five more.
    try store.filled_site.fill_notes(&harness.fixture.connection, 1, 30, 200);
    try store.filled_site.fill_notes(&harness.fixture.connection, 31, 1, 400_000);
    try store.filled_site.fill_notes(&harness.fixture.connection, 32, 5, 200);

    const gpa = std.testing.allocator;
    var printed: std.Io.Writer.Allocating = .init(gpa);
    defer printed.deinit();

    var refused_buffer: [1024]u8 = undefined;
    var refused: std.Io.Writer = .fixed(&refused_buffer);
    const text = "*[_type == \"note\"] | order(title)" ++
        "{ title, \"a\": body, \"b\": body, \"c\": body, \"d\": body, \"e\": body, \"f\": body }";
    const code = try asked(&harness, text, &printed.writer, &refused);
    const big = "n0000000000000000000001f";

    // Refused, as any command is: exit code 2.
    try std.testing.expectEqual(@as(u8, 2), code);
    try std.testing.expect(std.mem.indexOf(u8, refused.buffered(), big) != null);

    // What was read before it, and why it stopped, as JSON.
    const parsed = try std.json.parseFromSlice(Answer, gpa, printed.written(), .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    const failed = parsed.value.failed.?;

    try std.testing.expectEqual(@as(usize, 30), parsed.value.result.len);
    try std.testing.expectEqualStrings("TooLarge", failed.name);
    try std.testing.expect(std.mem.indexOf(u8, failed.message, big) != null);
    try std.testing.expect(std.mem.indexOf(u8, failed.message, "2 MiB") != null);

    // The pages read again smaller are not in the error log; the refusal is, once.
    try std.testing.expectEqual(@as(u32, 1), try logged(&harness));
}
