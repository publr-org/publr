//! `publr agents`: the guide for an agent building on Publr (`docs/agents.md`, built into
//! the binary so it always describes this Publr), then what only this machine and this
//! build know: where the SDK's source is, and every permission a plugin may ask for.
const std = @import("std");
const permission = @import("../model/permission.zig");
const operator = @import("operator.zig");
const topics = @import("agents/topics.zig");

pub const guide = @embedFile("agents_guide");

/// The oldest `publr` command the guide expects (it names `done`, `screenshot` and `logs
/// --env`, which came in command 0.4.0), stated by `publr --version --json` so an older
/// command asks to be updated. Raise it when the guide names a newer command's feature.
pub const command_expected = "0.4.0";

/// `publr agents`: the whole guide; `publr agents <topic>` one of its topics; `publr agents
/// topics` the list of them.
pub fn run(
    init: std.process.Init,
    out: *std.Io.Writer,
    db_path: []const u8,
    words: []const []const u8,
) !u8 {
    std.debug.assert(guide.len > 0);
    std.debug.assert(permission.core.len > 0);

    if (words.len > 0) {
        return topic(out, words);
    }

    try out.writeAll(guide);
    try out.writeAll("\n## On this machine\n\n");

    // What `serve` left beside the database, while it answers.
    if (try operator.find(init.io, init.arena.allocator(), db_path)) |session| {
        const url = if (session.url.len > 0) session.url else "http://127.0.0.1";

        try out.print("This project's server runs at {s} (port {d}); every command run " ++
            "from this folder goes to it.\n\n", .{ url, session.port });
    } else {
        try out.writeAll("No server runs for this project: `publr start` (the `publr` " ++
            "command) starts it in the background, and `publr ls` says where it answers.\n\n");
    }

    try out.writeAll("The SDK's source: `publr plugin sdk --out <folder>` writes it out.\n");

    try out.writeAll("\n## Permissions\n\n| Key | Tier | What the administrator reads |" ++
        " Operations |\n|---|---|---|---|\n");

    for (permission.core) |item| {
        try out.print("| `{s}` | {t} | {s} | ", .{ item.key, item.tier, item.sentence });

        for (item.operations, 0..) |operation, index| {
            try out.print("{s}`{s}`", .{ if (index == 0) "" else ", ", operation });
        }

        try out.writeAll(" |\n");
    }

    return 0;
}

const usage =
    \\Usage: publr agents [<topic>]
    \\
    \\The guide for an agent building on Publr. Alone, the whole guide; `publr agents topics`
    \\lists its topics; `publr agents <topic>` prints one, by its name or a word of it
    \\(`publr agents start`, `publr agents selling`).
    \\
;

/// One topic of the guide, the list of them, or what to do when `words` name none.
fn topic(out: *std.Io.Writer, words: []const []const u8) !u8 {
    std.debug.assert(words.len > 0);

    const wanted = words[0];
    const all = topics.all(guide);

    std.debug.assert(all.count > 0);

    if (std.mem.eql(u8, wanted, "--help") or std.mem.eql(u8, wanted, "-h")) {
        try out.writeAll(usage);
        return 0;
    }

    if (words.len > 1) {
        std.debug.print("publr agents: one topic at a time; quote one of several words: " ++
            "publr agents \"{s} {s}\"\n", .{ words[0], words[1] });
        return 2;
    }

    if (std.mem.eql(u8, wanted, "topics") or std.mem.eql(u8, wanted, "index")) {
        try topics.list(out, &all);
        return 0;
    }

    var found_buffer: [topics.topics_max]u32 = undefined;
    const found = topics.find(&all, wanted, &found_buffer);

    if (found.len == 1) {
        try out.print("{s}\n\nOther topics: `publr agents topics`; the whole guide: " ++
            "`publr agents`.\n", .{all.items[found[0]].text});
        return 0;
    }

    if (found.len > 1) {
        std.debug.print("publr agents: \"{s}\" fits {d} topics; name one:\n", .{
            wanted,
            found.len,
        });

        for (found) |index| {
            var buffer: [topics.name_len_max]u8 = undefined;

            const name = topics.name_of(all.items[index].heading, &buffer);

            std.debug.print("  publr agents {s}\n", .{name});
        }

        return 1;
    }

    std.debug.print("publr agents: no topic \"{s}\". The topics:\n\n", .{wanted});
    try topics.list(out, &all);

    return 1;
}

test {
    _ = topics;
}
