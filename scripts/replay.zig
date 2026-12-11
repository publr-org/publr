//! Recorded answers, replayed by every later release (`.agents/specs/forever-poc-lessons.md`).
//!
//!   replay [--plugin <wasm>]... record <publr> <out>
//!       A fresh site on its clock's fixed day, the fixture plugins installed (the sampler
//!       among them, which uses every part of the plugin contract), every two-mode step run.
//!       `<out>` keeps the steps, what each answered (ids and times masked), and the plugins'
//!       modules as they were built: a recording is replayed with them, never rebuilt.
//!   replay check <publr> <recording>...
//!       Each recording's steps run again on `<publr>` with the recording's own modules, every
//!       answer compared with the recorded one. A difference fails the check when the recording
//!       and `<publr>` are of one major, 1 or later; otherwise it is shown only (0.x may break,
//!       a major removes).
const std = @import("std");
const two_mode = @import("two_mode.zig");
const scenario = @import("two_mode/scenario.zig");

const plugins_max: u32 = 16;
const recording_bytes_max: u32 = 64 << 20;

/// The day every recording's site lives on: 2027-01-04 12:00 UTC. Dates a plugin writes are
/// then the same in every run; what is finer than a day is masked as ids are.
const fixed_ms: i64 = 1_799_064_000_000;

const Step = struct {
    args: []const []const u8,
    exit: u8,
    stdout: []const u8,
    stderr: []const u8,
};

const Recording = struct {
    /// The Publr that made it: `0.9.0`.
    publr: []const u8,
    setup: []const []const []const u8,
    /// The modules installed, by file name, in `plugins/`.
    plugins: []const []const u8,
    steps: []const Step,
};

pub fn main(init: std.process.Init) !u8 {
    std.debug.assert(fixed_ms > 0);

    const arena = init.arena.allocator();
    var iterator = try init.minimal.args.iterateAllocator(arena);
    var modules_storage: [plugins_max][]const u8 = undefined;
    var modules_len: u32 = 0;

    _ = iterator.next();

    var command = iterator.next() orelse return usage();

    while (std.mem.eql(u8, command, "--plugin")) {
        if (modules_len == plugins_max) {
            return error.TooManyPlugins;
        }

        modules_storage[modules_len] = try real(init, iterator.next() orelse return usage());
        modules_len += 1;
        command = iterator.next() orelse return usage();
    }

    const publr = try real(init, iterator.next() orelse return usage());

    if (std.mem.eql(u8, command, "record")) {
        const out = iterator.next() orelse return usage();

        try record(init, publr, out, modules_storage[0..modules_len]);

        return 0;
    }

    if (std.mem.eql(u8, command, "check")) {
        var failures: u32 = 0;
        var checked: u32 = 0;

        while (iterator.next()) |recording| {
            failures += try check(init, publr, recording);
            checked += 1;
        }

        std.debug.print("replay: {d} recordings, {d} blocking differences\n", .{
            checked,
            failures,
        });

        return if (failures == 0) 0 else 1;
    }

    return usage();
}

fn usage() u8 {
    std.debug.print("usage: replay [--plugin <wasm>]... record <publr> <out> | " ++
        "check <publr> <recording>...\n", .{});

    return 2;
}

fn real(init: std.process.Init, path: []const u8) ![]const u8 {
    std.debug.assert(path.len > 0);

    return std.Io.Dir.cwd().realPathFileAlloc(init.io, path, init.arena.allocator());
}

/// The site every recording starts from: two-mode's people, on the fixed day.
fn setup_steps(arena: std.mem.Allocator) ![]const []const []const u8 {
    std.debug.assert(scenario.setup.len > 0);

    var steps: std.ArrayList([]const []const u8) = .empty;

    try steps.appendSlice(arena, &scenario.setup);
    // Its words live in the arena: a list made here would not outlive the call.
    try steps.append(arena, try arena.dupe([]const u8, &.{
        "--as-admin",
        "project",
        "set_clock",
        "--at_ms",
        try std.fmt.allocPrint(arena, "{d}", .{fixed_ms}),
    }));

    return steps.items;
}

fn record(
    init: std.process.Init,
    publr: []const u8,
    out: []const u8,
    modules: []const []const u8,
) !void {
    std.debug.assert(modules.len > 0);

    const arena = init.arena.allocator();
    const cwd = std.Io.Dir.cwd();

    try cwd.deleteTree(init.io, out);
    try cwd.createDirPath(init.io, out);

    // The site runs from its own folder: every path it is handed is absolute.
    const out_absolute = try cwd.realPathFileAlloc(init.io, out, arena);
    const plugins_dir = try std.fs.path.join(arena, &.{ out_absolute, "plugins" });

    try cwd.createDirPath(init.io, plugins_dir);

    var names: std.ArrayList([]const u8) = .empty;

    for (modules) |module| {
        const name = std.fs.path.basename(module);

        const copy = try std.fs.path.join(arena, &.{ plugins_dir, name });

        try cwd.copyFile(module, cwd, copy, init.io, .{});
        try names.append(arena, name);
    }

    const setup = try setup_steps(arena);
    const kept_modules = try kept(arena, plugins_dir, names.items);
    const site = try std.fs.path.join(arena, &.{ out_absolute, "site" });
    const answers = try run(init, publr, site, setup, kept_modules, &scenario.steps);
    var steps: std.ArrayList(Step) = .empty;

    for (scenario.steps, answers) |args, answer| {
        try steps.append(arena, .{
            .args = args,
            .exit = answer.exit,
            .stdout = answer.stdout,
            .stderr = answer.stderr,
        });
    }

    const recording: Recording = .{
        .publr = try version_of(init, publr),
        .setup = setup,
        .plugins = names.items,
        .steps = steps.items,
    };
    const text = try std.json.Stringify.valueAlloc(arena, recording, .{
        .whitespace = .indent_1,
    });

    try cwd.deleteTree(init.io, site);
    try cwd.writeFile(init.io, .{
        .sub_path = try std.fs.path.join(arena, &.{ out, "recording.json" }),
        .data = text,
    });

    std.debug.print("replay: recorded {d} answers of Publr {s} in {s}\n", .{
        steps.items.len,
        recording.publr,
        out,
    });
}

/// The modules' paths in `dir`, absolute.
fn kept(arena: std.mem.Allocator, dir: []const u8, names: []const []const u8) ![]const []const u8 {
    std.debug.assert(dir.len > 0);

    const paths = try arena.alloc([]const u8, names.len);

    for (names, paths) |name, *path| {
        path.* = try std.fs.path.join(arena, &.{ dir, name });
    }

    return paths;
}

/// A fresh site in `dir`: the setup, the modules installed, then each step's answer.
fn run(
    init: std.process.Init,
    publr: []const u8,
    dir: []const u8,
    setup: []const []const []const u8,
    modules: []const []const u8,
    steps: []const []const []const u8,
) ![]const two_mode.Answer {
    const cwd = std.Io.Dir.cwd();

    try cwd.deleteTree(init.io, dir);
    try cwd.createDirPath(init.io, dir);

    const site = try cwd.realPathFileAlloc(init.io, dir, init.arena.allocator());

    for (setup) |step| {
        _ = try two_mode.expect_ok(init, publr, site, step);
    }

    for (modules) |module| {
        try two_mode.install(init, publr, site, module);
    }

    const answers = try init.arena.allocator().alloc(two_mode.Answer, steps.len);

    for (steps, answers) |step, *answer| {
        answer.* = try two_mode.call(init, publr, site, step);
    }

    return answers;
}

/// How many differences block: each step whose answer is not the recorded one.
fn check(init: std.process.Init, publr: []const u8, dir: []const u8) !u32 {
    std.debug.assert(dir.len > 0);

    const arena = init.arena.allocator();
    const text = try std.Io.Dir.cwd().readFileAlloc(
        init.io,
        try std.fs.path.join(arena, &.{ dir, "recording.json" }),
        arena,
        .limited(recording_bytes_max),
    );
    const recording = try std.json.parseFromSliceLeaky(Recording, arena, text, .{
        .allocate = .alloc_always,
    });
    const now = try version_of(init, publr);
    const plugins_dir = try real(init, try std.fs.path.join(arena, &.{ dir, "plugins" }));
    const modules = try kept(arena, plugins_dir, recording.plugins);
    const steps = try arena.alloc([]const []const u8, recording.steps.len);

    for (recording.steps, steps) |step, *args| {
        args.* = step.args;
    }

    const site = try std.fs.path.join(arena, &.{ dir, "site" });
    const answers = try run(init, publr, site, recording.setup, modules, steps);
    const blocking = promised(recording.publr, now);
    var differences: u32 = 0;

    for (recording.steps, answers) |was, is| {
        if (was.exit == is.exit and std.mem.eql(u8, was.stdout, is.stdout) and
            std.mem.eql(u8, was.stderr, is.stderr))
        {
            continue;
        }

        differences += 1;
        std.debug.print("replay: publr {s}\n", .{try std.mem.join(arena, " ", was.args)});
        std.debug.print("  recorded by {s}, exit {d}:\n{s}{s}\n", .{
            recording.publr,
            was.exit,
            was.stdout,
            was.stderr,
        });
        std.debug.print("  now on {s}, exit {d}:\n{s}{s}\n", .{
            now,
            is.exit,
            is.stdout,
            is.stderr,
        });
    }

    try std.Io.Dir.cwd().deleteTree(init.io, site);

    std.debug.print("replay: {s}: {d} of {d} answers differ{s}\n", .{
        recording.publr,
        differences,
        recording.steps.len,
        if (differences > 0 and !blocking) " (before 1.0: shown, not blocking)" else "",
    });

    return if (blocking) differences else 0;
}

/// `publr --version`'s version: `0.9.0`.
fn version_of(init: std.process.Init, publr: []const u8) ![]const u8 {
    std.debug.assert(publr.len > 0);

    const result = try std.process.run(init.arena.allocator(), init.io, .{
        .argv = &.{ publr, "--version" },
    });
    const line = std.mem.trim(u8, result.stdout, " \n");
    const space = std.mem.lastIndexOfScalar(u8, line, ' ') orelse return line;

    return line[space + 1 ..];
}

/// Whether an answer `recorded` gave must be given by `now`: both 1.0 or later, of one major.
/// A major removes what was deprecated until its day (`release-and-support.md`): its answers
/// to plugins using those items are shown, never blocking.
fn promised(recorded: []const u8, now: []const u8) bool {
    const major = major_of(recorded) orelse return false;

    return major > 0 and major_of(now) == major;
}

fn major_of(version: []const u8) ?u32 {
    const dot = std.mem.indexOfScalar(u8, version, '.') orelse return null;

    return std.fmt.parseInt(u32, version[0..dot], 10) catch null;
}

test "an answer recorded on 1.0 or later is a promise within its major" {
    try std.testing.expect(!promised("0.9.3", "0.9.4"));
    try std.testing.expect(!promised("0.9.3", "1.0.0"));
    try std.testing.expect(promised("1.0.0", "1.4.2"));
    try std.testing.expect(!promised("1.9.0", "2.0.0"));
    try std.testing.expect(!promised("next", "1.0.0"));
}
