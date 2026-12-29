//! One `publr` command run on the shop's site, the way an agent runs it: the `publr` command
//! (`--command`) with the Publr under test (`--publr`), in the site's folder, with a config of
//! its own (`PUBLR_CONFIG`) and no browser opened. Each run is timed, with the command's own peak
//! memory.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// The most a command prints that the loader or the walk reads: a page of 200 records.
const output_bytes_max: u32 = 64 << 20;
const words_max: u32 = 32;

pub const Site = struct {
    io: std.Io,
    arena: Allocator,
    /// The `publr` command (cli's build).
    command: []const u8,
    /// The Publr the site runs (`--publr <path>` before every command).
    publr: []const u8,
    /// The site's folder, where every command runs.
    folder: []const u8,
    /// The branch commands run on (`--env <name>`), or the site itself.
    branch: ?[]const u8 = null,
    environ: *const std.process.Environ.Map,
};

pub const Answer = struct {
    code: u8,
    stdout: []const u8,
    stderr: []const u8,
    milliseconds: u64 = 0,
    /// The command's own peak memory (the work itself is the server's, `server.zig`).
    peak_bytes: u64 = 0,

    /// Out of memory, said by the command: always a failure, whatever the exit code.
    pub fn out_of_memory(answer: Answer) bool {
        std.debug.assert(answer.stdout.len < output_bytes_max + 1);
        std.debug.assert(answer.stderr.len < output_bytes_max + 1);

        // An answer that succeeded may hold the words as data (`errors list`), never as its own.
        return said_out_of_memory(answer.stderr) or
            (answer.code != 0 and said_out_of_memory(answer.stdout));
    }

    pub fn ok(answer: Answer) bool {
        std.debug.assert(answer.stdout.len < output_bytes_max + 1);
        std.debug.assert(answer.milliseconds < std.math.maxInt(u64));

        return answer.code == 0 and !answer.out_of_memory();
    }
};

fn said_out_of_memory(text: []const u8) bool {
    std.debug.assert(text.len < output_bytes_max + 1);
    std.debug.assert(output_bytes_max > 0);

    return std.mem.indexOf(u8, text, "out of memory") != null or
        std.mem.indexOf(u8, text, "OutOfMemory") != null;
}

/// The environment every command gets: this one, with the config folder, no browser, and an
/// agent's marker, so commands run as the site's agent device wherever the check runs.
pub fn environ_of(
    arena: Allocator,
    given: *const std.process.Environ.Map,
    config: []const u8,
) !std.process.Environ.Map {
    std.debug.assert(config.len > 0);
    std.debug.assert(std.fs.path.isAbsolute(config));

    var map = try given.clone(arena);

    try map.put("PUBLR_CONFIG", config);
    try map.put("PUBLR_NO_BROWSER", "1");
    try map.put("AI_AGENT", "shop-size");

    std.debug.assert(map.get("PUBLR_CONFIG") != null);

    return map;
}

/// `publr --publr <publr> [--env <branch>] <words...>` in the site's folder.
pub fn run(site: Site, words: []const []const u8) !Answer {
    std.debug.assert(words.len > 0);
    std.debug.assert(words.len + 5 <= words_max);

    var argv: [words_max][]const u8 = undefined;
    var count: u32 = 0;

    argv[0] = site.command;
    argv[1] = "--publr";
    argv[2] = site.publr;
    count = 3;

    if (site.branch) |branch| {
        argv[3] = "--env";
        argv[4] = branch;
        count = 5;
    }

    for (words) |word| {
        argv[count] = word;
        count += 1;
    }

    return run_argv(site, argv[0..count], site.folder);
}

/// Any program, in `cwd`, measured the same way (`publr new`, which has no site yet).
pub fn run_argv(site: Site, argv: []const []const u8, cwd: []const u8) !Answer {
    std.debug.assert(argv.len > 0);
    std.debug.assert(cwd.len > 0);

    const started = std.Io.Timestamp.now(site.io, .awake);
    var child = try std.process.spawn(site.io, .{
        .argv = argv,
        .cwd = .{
            .path = cwd,
        },
        .environ_map = site.environ,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .request_resource_usage_statistics = true,
    });
    defer child.kill(site.io);

    const output = try collect(site, &child);
    const term = try child.wait(site.io);
    const took = started.durationTo(std.Io.Timestamp.now(site.io, .awake));

    return .{
        .code = switch (term) {
            .exited => |code| code,
            else => 128,
        },
        .stdout = output.stdout,
        .stderr = output.stderr,
        .milliseconds = @intCast(@max(0, took.toMilliseconds())),
        .peak_bytes = child.resource_usage_statistics.getMaxRss() orelse 0,
    };
}

const Output = struct {
    stdout: []const u8,
    stderr: []const u8,
};

fn collect(site: Site, child: *std.process.Child) !Output {
    std.debug.assert(child.stdout != null);
    std.debug.assert(child.stderr != null);

    var buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var reader: std.Io.File.MultiReader = undefined;

    reader.init(site.arena, site.io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer reader.deinit();

    while (reader.fill(4096, .none)) |_| {
        if (reader.reader(0).buffered().len > output_bytes_max) {
            return error.StreamTooLong;
        }

        if (reader.reader(1).buffered().len > output_bytes_max) {
            return error.StreamTooLong;
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |other| return other,
    }

    try reader.checkAnyError();

    return .{
        .stdout = try reader.toOwnedSlice(0),
        .stderr = try reader.toOwnedSlice(1),
    };
}

test "out of memory in either stream fails the answer" {
    const quiet: Answer = .{
        .code = 0,
        .stdout = "{}",
        .stderr = "",
    };
    var said = quiet;

    said.stderr = "publr: out of memory: the command used all of the request's memory";

    try std.testing.expect(quiet.ok());
    try std.testing.expect(!said.ok());
}
