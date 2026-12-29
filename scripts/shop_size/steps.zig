//! The steps of a load or a walk, each timed and measured, written as a results file and set
//! beside the last run's: `<step> <ms> (<last> ms) ...`, one line a step. A step that fails
//! (refused, out of memory, a 500, over its budget) stops the run, naming it.
const std = @import("std");
const command = @import("command.zig");
const server = @import("server.zig");

const Allocator = std.mem.Allocator;

pub const Step = struct {
    name: []const u8,
    milliseconds: u64 = 0,
    calls: u32 = 0,
    /// The largest peak memory of the commands it ran.
    command_peak_bytes: u64 = 0,
    server: server.Cost = .{},
    /// Why it failed; empty when it did not.
    failed: []const u8 = "",
};

pub const Results = struct {
    publr: []const u8 = "",
    steps: []const Step = &.{},
};

/// The steps run so far, and how to measure the next.
pub const Run = struct {
    io: std.Io,
    arena: Allocator,
    site: command.Site,
    list: std.ArrayList(Step) = .empty,
    open: ?Open = null,

    const Open = struct {
        step: Step,
        started: std.Io.Timestamp,
        before: server.Sample,
        log: []const u8,
        log_from: u64,
    };

    pub fn begin(run: *Run, name: []const u8) void {
        std.debug.assert(run.open == null);
        std.debug.assert(name.len > 0);

        run.open = .{
            .step = .{
                .name = name,
            },
            .started = std.Io.Timestamp.now(run.io, .awake),
            .before = server.sample(run.io, run.arena, run.database()),
            .log = server.log_path(run.arena, run.site.folder, run.site.branch) catch "",
            .log_from = 0,
        };

        if (run.open.?.log.len > 0) {
            run.open.?.log_from = server.log_size(run.io, run.open.?.log);
        }
    }

    /// One command of the open step: counted and measured, and an answer that is not ok
    /// fails the step (the caller stops).
    pub fn call(run: *Run, words: []const []const u8) !command.Answer {
        std.debug.assert(run.open != null);
        std.debug.assert(words.len > 0);

        const answer = try run.call_as_is(words);

        if (!answer.ok()) {
            return run.refused(words, answer);
        }

        return answer;
    }

    /// The open step failed on `answer`, named with its command and what it said.
    pub fn refused(run: *Run, words: []const []const u8, answer: command.Answer) anyerror {
        std.debug.assert(run.open != null);
        std.debug.assert(!answer.ok());

        const said = if (answer.out_of_memory()) "out of memory" else "refused";

        run.open.?.step.failed = try std.fmt.allocPrint(run.arena, "{s}: publr {s}: {s}{s}", .{
            said,
            try std.mem.join(run.arena, " ", words[0..@min(words.len, 4)]),
            first_lines(answer.stdout),
            first_lines(answer.stderr),
        });

        return error.StepFailed;
    }

    /// One command of the open step, counted and measured, its answer the caller's to judge.
    pub fn call_as_is(run: *Run, words: []const []const u8) !command.Answer {
        std.debug.assert(run.open != null);
        std.debug.assert(words.len > 0);

        const answer = try command.run(run.site, words);
        const open = &run.open.?;

        open.step.calls += 1;
        open.step.command_peak_bytes = @max(open.step.command_peak_bytes, answer.peak_bytes);

        return answer;
    }

    /// The open step failed for a reason of the caller's (a 500, over budget).
    pub fn fail(run: *Run, why: []const u8) error{StepFailed} {
        std.debug.assert(run.open != null);
        std.debug.assert(why.len > 0);

        run.open.?.step.failed = why;

        return error.StepFailed;
    }

    /// The open step recorded and said; failed too when the server logged that a request
    /// ran out of memory meanwhile (an admin page may still answer 200).
    pub fn end(run: *Run) !Step {
        std.debug.assert(run.open != null);

        const open = run.open.?;
        var step = open.step;
        const took = open.started.durationTo(std.Io.Timestamp.now(run.io, .awake));

        step.milliseconds = @intCast(@max(0, took.toMilliseconds()));
        step.server = server.between(open.before, server.sample(
            run.io,
            run.arena,
            run.database(),
        ));

        if (step.failed.len == 0 and open.log.len > 0) {
            if (server.memory_line(run.io, run.arena, open.log, open.log_from)) |line| {
                const said = "out of memory in the server: {s}";

                step.failed = try std.fmt.allocPrint(run.arena, said, .{line});
            }
        }

        run.open = null;
        try run.list.append(run.arena, step);

        std.debug.assert(run.list.items.len > 0);

        say(step);

        return step;
    }

    /// `end`, and a failed step stops the caller.
    pub fn finish(run: *Run) !void {
        std.debug.assert(run.open != null);
        std.debug.assert(run.list.items.len < 1 << 20);

        const step = try run.end();

        if (step.failed.len > 0) {
            return error.StepFailed;
        }
    }

    /// The database whose server does the work: the branch's when commands go to one.
    pub fn database(run: *const Run) []const u8 {
        std.debug.assert(run.site.folder.len > 0);
        std.debug.assert(std.fs.path.isAbsolute(run.site.folder));

        const branch = run.site.branch orelse return std.fs.path.join(run.arena, &.{
            run.site.folder, "data", "publr.db",
        }) catch "/";

        return std.fs.path.join(run.arena, &.{
            run.site.folder, "data", "branches", branch, "data", "publr.db",
        }) catch "/";
    }
};

fn first_lines(text: []const u8) []const u8 {
    std.debug.assert(text.len < std.math.maxInt(u32));
    std.debug.assert(text.len == 0 or text[0] != 0);

    return text[0..@min(text.len, 600)];
}

fn say(step: Step) void {
    std.debug.assert(step.name.len > 0);
    std.debug.assert(step.milliseconds < std.math.maxInt(u63));

    const failed_head = if (step.failed.len > 0) "\n  FAILED: " else "";

    std.debug.print("{s}: {d} ms, {d} calls, server {d} ms CPU, {d} M instructions, " ++
        "peak {d} MB (command {d} MB){s}{s}\n", .{
        step.name,
        step.milliseconds,
        step.calls,
        step.server.cpu_milliseconds,
        step.server.instructions / 1_000_000,
        step.server.peak_bytes >> 20,
        step.command_peak_bytes >> 20,
        failed_head,
        step.failed,
    });
}

/// The results as `results` writes them, then each step against the last run's of the
/// same name (`previous`, when there is one).
pub fn write(
    io: std.Io,
    arena: Allocator,
    path: []const u8,
    results: Results,
    previous_path: ?[]const u8,
) !void {
    std.debug.assert(path.len > 0);
    std.debug.assert(results.steps.len > 0);

    var text: std.Io.Writer.Allocating = .init(arena);

    try std.json.Stringify.value(results, .{
        .whitespace = .indent_2,
    }, &text.writer);
    try text.writer.writeByte('\n');
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = path,
        .data = text.written(),
    });

    const last = if (previous_path) |previous| read(io, arena, previous) else null;

    if (last) |earlier| {
        compare(results, earlier);
    }
}

fn read(io: std.Io, arena: Allocator, path: []const u8) ?Results {
    std.debug.assert(path.len > 0);
    std.debug.assert(std.mem.endsWith(u8, path, ".json"));

    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 << 20)) catch {
        std.debug.print("no last run to compare with ({s})\n", .{path});
        return null;
    };

    return std.json.parseFromSliceLeaky(Results, arena, text, .{
        .ignore_unknown_fields = true,
    }) catch {
        std.debug.print("the last run's results ({s}) are not readable\n", .{path});
        return null;
    };
}

fn compare(now: Results, last: Results) void {
    std.debug.assert(now.steps.len > 0);
    std.debug.assert(last.steps.len < 1 << 20);

    std.debug.print("\nAgainst the last run (Publr {s}):\n", .{last.publr});

    for (now.steps) |step| {
        const earlier = for (last.steps) |one| {
            if (std.mem.eql(u8, one.name, step.name)) {
                break one;
            }
        } else {
            std.debug.print("  {s}: new\n", .{step.name});
            continue;
        };

        std.debug.print("  {s}: {d} ms (was {d}), {d} M instructions (was {d}), " ++
            "peak {d} MB (was {d})\n", .{
            step.name,
            step.milliseconds,
            earlier.milliseconds,
            step.server.instructions / 1_000_000,
            earlier.server.instructions / 1_000_000,
            step.server.peak_bytes >> 20,
            earlier.server.peak_bytes >> 20,
        });
    }
}
