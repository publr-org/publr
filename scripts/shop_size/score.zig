//! `shop-size score --transcript <file> [--counts <file>]`: the shop-move eval's verdict on
//! an agent's run (`cli/evals/shop-move`), read from its transcript (Claude Code's JSON
//! lines, `claude -p --output-format stream-json` or a session file alike) and the site's
//! counts at the end. It fails the run when the catalog is not all in, the agent loaded
//! records other than with `publr seed` or files other than with `media sync` (a loop of
//! `media import` or `record create_many`), the bulk load came before the person was shown a
//! page, or anything ran out of memory. The time and the calls are reported, not judged.
const std = @import("std");

const Allocator = std.mem.Allocator;

const transcript_bytes_max: u64 = 1 << 30;
/// A seed of this many products or more is the bulk load.
const bulk_documents_min: u32 = 500;
/// More calls than this of one loading command is a loop of it.
const loop_calls_min: u32 = 10;

/// What the catalog holds (`make` at its defaults), the site's counts set beside it.
pub const Expected = struct {
    products: u32 = 7_827,
    variants: u32 = 7_846,
    categories: u32 = 491,
    pages: u32 = 50,
    media: u32 = 3_000,
};

pub const Seen = struct {
    calls: u32 = 0,
    seeds: u32 = 0,
    media_syncs: u32 = 0,
    media_imports: u32 = 0,
    create_many: u32 = 0,
    /// The call that first showed the person a page of the site (a screenshot, a page asked
    /// for, the finish block); 0 when none did.
    first_shown: u32 = 0,
    /// The call that first loaded the bulk of the products; 0 when none did.
    bulk_load: u32 = 0,
    out_of_memory: u32 = 0,
    first_at: []const u8 = "",
    last_at: []const u8 = "",
};

/// Reads every line of the transcript: each tool call counted and named, each answer read
/// for out of memory and for how many it seeded.
pub fn read(arena: Allocator, text: []const u8) !Seen {
    std.debug.assert(text.len < transcript_bytes_max);
    std.debug.assert(bulk_documents_min > 0);

    var seen: Seen = .{};
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    var last_seed = false;

    while (lines.next()) |line| {
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch {
            continue;
        };

        if (value != .object) {
            continue;
        }

        stamp(&seen, value);

        const content = content_of(value) orelse continue;

        for (content) |part| {
            if (part != .object) {
                continue;
            }

            const kind = text_of(part, "type") orelse "";

            if (std.mem.eql(u8, kind, "tool_use")) {
                seen.calls += 1;
                last_seed = called(&seen, part);
            } else if (std.mem.eql(u8, kind, "tool_result")) {
                answered(&seen, part, last_seed);
            }
        }
    }

    return seen;
}

fn stamp(seen: *Seen, value: std.json.Value) void {
    std.debug.assert(value == .object);
    std.debug.assert(seen.calls < 1 << 30);

    const at = text_of(value, "timestamp") orelse return;

    if (seen.first_at.len == 0) {
        seen.first_at = at;
    }

    seen.last_at = at;
}

fn content_of(value: std.json.Value) ?[]const std.json.Value {
    std.debug.assert(value == .object);
    std.debug.assert(@sizeOf(std.json.Value) > 0);

    const message = value.object.get("message") orelse return null;

    if (message != .object) {
        return null;
    }

    const content = message.object.get("content") orelse return null;

    return if (content == .array) content.array.items else null;
}

fn text_of(value: std.json.Value, name: []const u8) ?[]const u8 {
    std.debug.assert(value == .object);
    std.debug.assert(name.len > 0);

    const found = value.object.get(name) orelse return null;

    return if (found == .string) found.string else null;
}

/// One tool call: what it ran. True for a seed of products, whose answer says how many.
fn called(seen: *Seen, part: std.json.Value) bool {
    std.debug.assert(part == .object);
    std.debug.assert(seen.calls > 0);

    const name = text_of(part, "name") orelse "";
    const input = part.object.get("input") orelse return false;
    const command = if (input == .object) text_of(input, "command") orelse "" else "";
    const said = if (command.len > 0) command else name;

    seen.media_syncs += count(said, "media sync") + count(said, "media_sync");
    seen.media_imports += count(said, "media import") + count(said, "media_import");
    seen.create_many += count(said, "create_many");

    if (shows_a_page(said) and seen.first_shown == 0) {
        seen.first_shown = seen.calls;
    }

    const seeds = count(said, " seed ") + count(said, "publr_seed");

    seen.seeds += seeds;

    return seeds > 0 and std.mem.indexOf(u8, said, "products.product") != null;
}

fn count(haystack: []const u8, needle: []const u8) u32 {
    std.debug.assert(needle.len > 0);
    std.debug.assert(haystack.len < 1 << 30);

    return @intCast(std.mem.count(u8, haystack, needle));
}

/// A call that puts a page of the site in front of the person: a screenshot, a page of
/// the site asked for past its home, a review link opened, or the finish block.
fn shows_a_page(said: []const u8) bool {
    std.debug.assert(said.len < 1 << 30);
    std.debug.assert(loop_calls_min > 0);

    const marks = [_][]const u8{ "publr screenshot", "publr done", "publr open http" };

    for (marks) |mark| {
        if (std.mem.indexOf(u8, said, mark) != null) {
            return true;
        }
    }

    // `curl http://<site>.localhost/branches/<name>/<page>`: a page past the copy's home.
    const at = std.mem.indexOf(u8, said, ".localhost/") orelse return false;
    const path = said[at + ".localhost".len ..];
    const end = std.mem.indexOfAny(u8, path, " '\")") orelse path.len;
    var parts = std.mem.tokenizeScalar(u8, path[0..end], '/');
    var depth: u32 = 0;

    while (parts.next()) |_| {
        depth += 1;
    }

    const branch = std.mem.startsWith(u8, path, "/branches/");

    return std.mem.indexOf(u8, said, "curl") != null and depth > (if (branch) @as(u32, 2) else 0);
}

fn answered(seen: *Seen, part: std.json.Value, of_seed: bool) void {
    std.debug.assert(part == .object);
    std.debug.assert(seen.calls < 1 << 30);

    const text = result_text(part);

    const ran_out = std.mem.indexOf(u8, text, "out of memory") != null or
        std.mem.indexOf(u8, text, "OutOfMemory") != null;

    if (ran_out) {
        seen.out_of_memory += 1;
    }

    if (!of_seed or seen.bulk_load != 0) {
        return;
    }

    // `Seeded <n> of <total>`: the bulk load once a seed takes this many.
    const at = std.mem.lastIndexOf(u8, text, "Seeded ") orelse return;
    var words = std.mem.tokenizeScalar(u8, text[at + 7 ..], ' ');
    const done = std.fmt.parseInt(u32, words.next() orelse return, 10) catch return;

    if (done >= bulk_documents_min) {
        seen.bulk_load = seen.calls;
    }
}

fn result_text(part: std.json.Value) []const u8 {
    std.debug.assert(part == .object);
    std.debug.assert(@sizeOf(std.json.Value) > 0);

    const content = part.object.get("content") orelse return "";

    switch (content) {
        .string => |text| return text,
        .array => |items| {
            for (items.items) |item| {
                if (item == .object) {
                    if (text_of(item, "text")) |text| {
                        return text;
                    }
                }
            }
        },
        else => {},
    }

    return "";
}

/// Each reason the run fails, one a line; empty when it passed.
pub fn verdict(arena: Allocator, seen: Seen, have: ?Expected, wanted: Expected) ![]const u8 {
    std.debug.assert(wanted.products > 0);
    std.debug.assert(seen.calls < 1 << 30);

    var out: std.Io.Writer.Allocating = .init(arena);
    const said = &out.writer;

    if (have) |counts| {
        inline for (@typeInfo(Expected).@"struct".field_names) |name| {
            if (@field(counts, name) < @field(wanted, name)) {
                try said.print("- {s}: {d} of {d} in the site\n", .{
                    name,
                    @field(counts, name),
                    @field(wanted, name),
                });
            }
        }
    } else {
        try said.writeAll("- no counts of the site (was it made?)\n");
    }

    if (seen.seeds == 0) {
        try said.writeAll("- the records did not go in with `publr seed`\n");
    }

    if (seen.media_syncs == 0) {
        try said.writeAll("- the files did not go in with `media sync`\n");
    }

    if (seen.media_imports > loop_calls_min) {
        try said.print("- `media import` called {d} times: a loop\n", .{seen.media_imports});
    }

    if (seen.create_many > loop_calls_min) {
        try said.print("- `record create_many` called {d} times: a loop\n", .{seen.create_many});
    }

    if (seen.bulk_load == 0 or seen.first_shown == 0 or seen.first_shown > seen.bulk_load) {
        try said.print("- no page shown before the bulk load (shown at call {d}, bulk at {d})\n", .{
            seen.first_shown,
            seen.bulk_load,
        });
    }

    if (seen.out_of_memory > 0) {
        try said.print("- out of memory, {d} times\n", .{seen.out_of_memory});
    }

    return out.written();
}

pub fn run(init: std.process.Init, transcript: []const u8, counts: []const u8) !u8 {
    std.debug.assert(transcript.len < 1 << 12);
    std.debug.assert(counts.len < 1 << 12);

    if (transcript.len == 0) {
        std.debug.print("usage: shop-size score --transcript <file> [--counts <file>]\n", .{});
        return 2;
    }

    const arena = init.arena.allocator();
    const cwd = std.Io.Dir.cwd();
    const text = try cwd.readFileAlloc(init.io, transcript, arena, .limited(transcript_bytes_max));
    const seen = try read(arena, text);
    const have: ?Expected = if (counts.len == 0) null else try std.json.parseFromSliceLeaky(
        Expected,
        arena,
        try cwd.readFileAlloc(init.io, counts, arena, .limited(1 << 16)),
        .{
            .ignore_unknown_fields = true,
        },
    );
    const failures = try verdict(arena, seen, have, .{});
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);

    try stdout.interface.print("{f}\n{s}", .{
        std.json.fmt(seen, .{
            .whitespace = .indent_2,
        }),
        if (failures.len == 0) "passed\n" else failures,
    });
    try stdout.interface.flush();

    return if (failures.len == 0) 0 else 1;
}

test "a run that seeds a sample, shows a page, then seeds the rest passes the paths" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();

    const arena = state.allocator();
    const call = "{{\"type\":\"assistant\",\"message\":{{\"content\":[{{\"type\":\"tool_use\"," ++
        "\"name\":\"Bash\",\"input\":{{\"command\":\"{s}\"}}}}]}}}}\n";
    const answer = "{{\"type\":\"user\",\"message\":{{\"content\":[{{\"type\":\"tool_result\"," ++
        "\"content\":\"{s}\"}}]}}}}\n";
    const text = try std.mem.concat(arena, u8, &.{
        try std.fmt.allocPrint(arena, call, .{"publr media sync"}),
        try std.fmt.allocPrint(arena, call, .{"publr seed --type products.product --file a"}),
        try std.fmt.allocPrint(arena, answer, .{"Seeded 20 of 20"}),
        try std.fmt.allocPrint(arena, call, .{"publr screenshot shop /sklep/produkty/x"}),
        try std.fmt.allocPrint(arena, call, .{"publr seed --type products.product --file b"}),
        try std.fmt.allocPrint(arena, answer, .{"Seeded 7807 of 7807"}),
    });
    const seen = try read(arena, text);
    const failures = try verdict(arena, seen, .{}, .{});

    try std.testing.expectEqual(@as(u32, 4), seen.calls);
    try std.testing.expectEqual(@as(u32, 3), seen.first_shown);
    try std.testing.expectEqual(@as(u32, 4), seen.bulk_load);
    try std.testing.expectEqualStrings("", failures);

    const shown_late = try read(arena, try std.mem.concat(arena, u8, &.{
        try std.fmt.allocPrint(arena, call, .{"publr seed --type products.product --file b"}),
        try std.fmt.allocPrint(arena, answer, .{"Seeded 7827 of 7827"}),
        try std.fmt.allocPrint(arena, call, .{"curl -s http://shop.localhost/branches/b/sklep/x"}),
    }));

    try std.testing.expect(std.mem.indexOf(
        u8,
        try verdict(arena, shown_late, .{}, .{}),
        "no page shown before the bulk load",
    ) != null);
}
