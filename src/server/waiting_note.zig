//! What a command run with no server says about queued work: jobs wait until the site's
//! server, or the branch's, runs them, and nothing says so in `job list` (`attempts: 0`) or
//! an answer marked `pending`. Told on stderr, naming the command that starts the server.
const std = @import("std");
const db = @import("../lib/db.zig");
const job_queue = @import("../store/job_queue.zig");
const place = @import("branches/place.zig");

/// The jobs waiting, counted before the command runs.
pub fn waiting(connection: *db.Db) i64 {
    std.debug.assert(connection.transaction_depth <= 8);
    std.debug.assert(place.name_len_max > 0);

    // Dropped error: a note on the side; the command runs and answers whatever the count did.
    return job_queue.waiting_count(connection) catch 0;
}

/// Says that queued work waits when the command queued some, or asked about jobs while any
/// wait; nothing otherwise.
pub fn tell(
    io: std.Io,
    arena: std.mem.Allocator,
    connection: *db.Db,
    before: i64,
    args: []const []const u8,
) void {
    std.debug.assert(before >= 0);
    std.debug.assert(args.len > 0);

    // Dropped error: the command has answered; a count that fails leaves the note out.
    const after = job_queue.waiting_count(connection) catch return;
    const asked = asks_about_jobs(args);

    if (after == 0 or (after <= before and !asked)) {
        return;
    }

    // Dropped error: a folder that cannot be read names no branch; the site's command is said.
    const branch = branch_here(io, arena) catch null;
    var buffer: [512]u8 = undefined;
    const text = message(&buffer, after, branch) orelse return;

    std.debug.print("{s}", .{text});
}

/// The line itself: "publr: 5900 queued jobs wait, and no server runs for this branch to run
/// them: `publr branch open --name lapkop` starts it."; "1 queued job waits, ... to run it".
pub fn message(buffer: []u8, count: i64, branch: ?[]const u8) ?[]const u8 {
    std.debug.assert(count > 0);
    std.debug.assert(buffer.len >= 256);

    const noun = if (count == 1) "job waits" else "jobs wait";
    const them = if (count == 1) "it" else "them";

    const written = if (branch) |name|
        std.fmt.bufPrint(buffer, "publr: {d} queued {s}, and no server runs for this " ++
            "branch to run {s}: `publr branch open --name {s}` starts it.\n", .{
            count,
            noun,
            them,
            name,
        })
    else
        std.fmt.bufPrint(buffer, "publr: {d} queued {s}, and no server runs for this " ++
            "site to run {s}: `publr start` starts it.\n", .{
            count,
            noun,
            them,
        });

    // Dropped error: the buffer holds the longest line (a branch name is at most 63 bytes).
    return written catch null;
}

fn asks_about_jobs(args: []const []const u8) bool {
    std.debug.assert(args.len > 0);
    std.debug.assert(args.len <= 1 << 16);

    for (args, 0..) |arg, index| {
        if (std.mem.eql(u8, arg, "job") and index + 1 < args.len) {
            return true;
        }
    }

    return false;
}

/// The branch whose folder this is (`<site>/data/branches/<name>`); null for any other.
fn branch_here(io: std.Io, arena: std.mem.Allocator) !?[]const u8 {
    std.debug.assert(place.name_len_max > 0);

    const here = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", arena);
    const kept = std.fs.path.dirname(here) orelse return null;
    const data = std.fs.path.dirname(kept) orelse return null;
    const name = std.fs.path.basename(here);

    std.debug.assert(name.len > 0);

    const in_branches = place.kind_of_dir(std.fs.path.basename(kept)) == .branch;
    const in_data = std.mem.eql(u8, std.fs.path.basename(data), "data");

    if (!in_branches or !in_data or !place.valid_name(name)) {
        return null;
    }

    return name;
}

test "the line names the branch's command, or the site's" {
    var buffer: [512]u8 = undefined;

    try std.testing.expectEqualStrings(
        "publr: 5900 queued jobs wait, and no server runs for this branch to run them: " ++
            "`publr branch open --name lapkop` starts it.\n",
        message(&buffer, 5900, "lapkop").?,
    );
    try std.testing.expectEqualStrings(
        "publr: 1 queued job waits, and no server runs for this site to run it: " ++
            "`publr start` starts it.\n",
        message(&buffer, 1, null).?,
    );
}

test "a job command is told while jobs wait; another only when it queued some" {
    try std.testing.expect(asks_about_jobs(&.{ "--as-admin", "job", "list" }));
    try std.testing.expect(!asks_about_jobs(&.{ "record", "list" }));
    try std.testing.expect(!asks_about_jobs(&.{"job"}));
}
