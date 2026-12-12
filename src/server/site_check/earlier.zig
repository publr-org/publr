//! What a release from before `site check` (0.11) says of a copy: the plugins it could not
//! load, from the lines its `build` writes. Its pages are not looked at: a page it cannot
//! draw ends its build, naming no other, so every page the new release cannot draw counts.

const std = @import("std");
const model = @import("../../model.zig");

const check = model.site_check;

const prefix = "error: plugin ";
const marker = " did not load: ";

/// `said`: the stderr of `<publr> build`; `release`: what `<publr> --version` answered.
pub fn found(arena: std.mem.Allocator, release: []const u8, said: []const u8) !check.Found {
    std.debug.assert(release.len > 0);

    var problems: std.ArrayList(check.Problem) = .empty;
    var lines = std.mem.tokenizeAny(u8, said, "\r\n");

    while (lines.next()) |line| {
        const at = std.mem.indexOf(u8, line, prefix) orelse continue;
        const rest = line[at + prefix.len ..];
        const end = std.mem.indexOf(u8, rest, marker) orelse continue;

        if (end == 0 or problems.items.len == check.problems_max) {
            continue;
        }

        try problems.append(arena, .{
            .kind = .plugin,
            .where = rest[0..end],
            .why = rest[end + marker.len ..],
        });
    }

    return .{
        .publr = release,
        .problems = problems.items,
    };
}

/// The number in `publr 0.10.1`; null when it is not a release's answer.
pub fn release_of(answer: []const u8) ?[]const u8 {
    std.debug.assert(answer.len <= 1 << 22);

    const named = std.mem.trim(u8, answer, " \n");
    const number = named[(std.mem.lastIndexOfScalar(u8, named, ' ') orelse return null) + 1 ..];

    // Dropped error: parsing allocates nothing; what is no number names no release.
    _ = std.SemanticVersion.parse(number) catch return null;

    return number;
}

test "an earlier release's broken plugins are read from what its build says" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const said = "publr: building / (1/1)\nerror: plugin orders did not load: FileNotFound\n" ++
        "warning: something else\n";
    const answer = try found(arena_state.allocator(), "0.9.1", said);

    try std.testing.expectEqual(1, answer.problems.len);
    try std.testing.expectEqualStrings("orders", answer.problems[0].where);
    try std.testing.expectEqualStrings("0.9.1", release_of("publr 0.9.1\n").?);
    try std.testing.expect(release_of("nonsense") == null);
}
