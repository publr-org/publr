//! A command sent from another machine: the `publr` command (`publr --site <address>
//! <command>`) posts its words to `/api/cli` with a device's token, and this Publr runs them
//! as that device through the same CLI. The words are read here, not there, so a project's
//! plugins answer with their own commands whoever asks, from wherever.
const std = @import("std");
const http = @import("../lib/http.zig");
const cli = @import("../adapters/cli.zig");
const identity_module = @import("../adapters/rest/identity.zig");
const registry = @import("registry.zig");
const sdk = @import("../sdk.zig");
const Project = @import("project.zig").Project;
const branch = @import("../operations/branch.zig");
const asked_again = @import("asked_again.zig");
const answer_file = @import("answer_file.zig");
const copy_run = @import("copy_run.zig");

pub const route = "/api/cli";
const body_bytes_max: u32 = 1 << 20;

pub const Envelope = struct {
    args: []const []const u8,
};
pub const Answer = struct {
    code: u8,
    out: []const u8,
    err: []const u8,
    /// The name of the failure it ended with, empty for none.
    failure: []const u8 = "",
};
/// An answer without a failure's name, as every Publr answered before it had one.
const Plain = struct {
    code: u8,
    out: []const u8,
    err: []const u8,
};
/// `POST /api/cli`: a device's command, run as the device; answered with its exit code,
/// output and errors. Anyone else is told to sign in.
pub fn handle(
    request: *http.Request,
    response: *http.Response,
    ctx: *http.Context,
) http.Error!void {
    std.debug.assert(ctx.user_data != null);
    std.debug.assert(request.method() == .post);

    const project = Project.of(ctx);
    const identity = try identity_module.identify_or_answer(
        request,
        response,
        ctx.arena,
        project,
    ) orelse return;

    if (identity.caller != .token) {
        return response.json(.unauthorized, .{
            .@"error" = "device_required",
            .message = "Sign in with `publr login <address>` first",
        });
    }

    if (request.body.len > body_bytes_max) {
        return response.json(.payload_too_large, .{
            .@"error" = "too_large",
        });
    }

    // JSON at the edge: the command words another machine's `publr` posts to `/api/cli`.
    const envelope = std.json.parseFromSliceLeaky(Envelope, ctx.arena, request.body, .{
        .ignore_unknown_fields = true,
    }) catch {
        return response.json(.bad_request, .{
            .@"error" = "invalid_body",
        });
    };

    if (envelope.args.len == 0) {
        return response.json(.bad_request, .{
            .@"error" = "invalid_body",
        });
    }

    return answer_command(project, response, ctx, identity.caller, envelope.args);
}

/// The command run and answered: its output written into the answer's file as it comes
/// (`answer_file.zig`), so an answer of any size leaves the request's memory alone. One in
/// another copy runs as a process of its own the server never waits for (`copy_run.zig`):
/// the request comes back here with it once it has ended.
fn answer_command(
    project: *const Project,
    response: *http.Response,
    ctx: *http.Context,
    device: sdk.Caller,
    args: []const []const u8,
) http.Error!void {
    std.debug.assert(device == .token);
    std.debug.assert(args.len > 0);

    if (ctx.worked()) |work| {
        if (copy_run.of(work)) |ran| {
            return send_ran(ran, response, ctx.arena);
        }
    }

    const target = try target_of(project, ctx.arena, device, args);

    if (target == .copy) {
        switch (try copy_run.start(ctx, project, target.copy, "{\"out\":\"")) {
            .started => return,
            .busy => return busy(response),
            .failed => return send_plain(response, try refused("The copy could not be reached")),
            .unwatched => {},
        }
    }

    var file: answer_file.AnswerFile = undefined;
    const filed = project.db_path.len > 0 and
        try file.open(project.io, ctx.arena, project.db_path, "{\"out\":\"");
    const to = if (filed) file.text() else null;
    const answer = try run_target_to(project, ctx.arena, device, target, to);

    // Not ready yet (a copy being made): run again in a moment, the answer the real one.
    if (try asked_again.waits(ctx, answer.failure)) {
        if (filed) file.discard();
        return;
    }

    if (filed) {
        return send_filed(&file, response, ctx.arena, answer);
    }

    return send_plain(response, answer);
}

fn send_plain(response: *http.Response, answer: Answer) http.Error!void {
    std.debug.assert(answer.code <= 255);
    std.debug.assert(response.file == null);

    // Named only when there is one: a CLI from before `failure` reads the plain answer.
    if (answer.failure.len == 0) {
        return response.json(.ok, Plain{
            .code = answer.code,
            .out = answer.out,
            .err = answer.err,
        });
    }

    try response.json(.ok, answer);
}

/// A command in a copy ended: its exit code and errors after the output its file holds.
fn send_ran(
    ran: *copy_run.Run,
    response: *http.Response,
    arena: std.mem.Allocator,
) http.Error!void {
    std.debug.assert(ran.code <= 255);
    std.debug.assert(response.file == null);

    const answer: Answer = .{
        .code = ran.code,
        .out = ran.out(),
        .err = try ran.errors(),
    };

    if (!ran.filed) {
        return send_plain(response, answer);
    }

    if (try ran.send(response, try tail_of(arena, answer))) {
        return;
    }

    return unwritten(response);
}

/// Every place for a command in a copy is taken: the caller asks again in a moment.
fn busy(response: *http.Response) http.Error!void {
    std.debug.assert(response.file == null);

    try response.set_header("Retry-After", "1");

    return response.json(.service_unavailable, .{
        .@"error" = "busy",
        .message = "Too many commands are running in copies at once; ask again",
    });
}

fn unwritten(response: *http.Response) http.Error!void {
    std.debug.assert(response.file == null);

    return response.json(.service_unavailable, .{
        .@"error" = "unwritten",
        .message = "The answer could not be written out beside the site; ask again",
    });
}

/// The rest of the answer after the output the file holds: a copy's output (which came in
/// memory), then the code, the errors and the failure's name when there is one.
fn send_filed(
    file: *answer_file.AnswerFile,
    response: *http.Response,
    arena: std.mem.Allocator,
    answer: Answer,
) http.Error!void {
    std.debug.assert(answer.code <= 255);
    std.debug.assert(response.file == null);

    const tail = tail_of(arena, answer) catch |err| {
        file.discard();
        return err;
    };

    // Dropped error: the disk refusing is said as the answer not going out, below.
    const written = if (file.text().writeAll(answer.out)) |_| true else |_| false;

    if (!written) {
        file.discard();
    } else if (try file.send(response, tail)) {
        return;
    }

    return unwritten(response);
}

fn tail_of(arena: std.mem.Allocator, answer: Answer) error{OutOfMemory}![]const u8 {
    std.debug.assert(answer.code <= 255);
    std.debug.assert(answer.failure.len <= 256);

    // JSON at the edge: the answer to another machine's `publr`, after its output.
    const err = try std.json.Stringify.valueAlloc(arena, answer.err, .{});

    if (answer.failure.len == 0) {
        return std.fmt.allocPrint(arena, ",\"code\":{d},\"err\":{s}}}", .{ answer.code, err });
    }

    // JSON at the edge: as above.
    const failure = try std.json.Stringify.valueAlloc(arena, answer.failure, .{});

    return std.fmt.allocPrint(arena, ",\"code\":{d},\"err\":{s},\"failure\":{s}}}", .{
        answer.code,
        err,
        failure,
    });
}

/// A command's words run here as `device`, through the same CLI as on this machine: its
/// exit code, output and errors. What `/api/cli` and MCP's `run` answer.
pub fn run_words(
    project: *const Project,
    arena: std.mem.Allocator,
    device: sdk.Caller,
    args: []const []const u8,
) error{OutOfMemory}!Answer {
    return run_words_to(project, arena, device, args, null);
}

/// As `run_words`, the output written to `to` when given (the answer's `out` then empty).
fn run_words_to(
    project: *const Project,
    arena: std.mem.Allocator,
    device: sdk.Caller,
    args: []const []const u8,
    to: ?*std.Io.Writer,
) error{OutOfMemory}!Answer {
    std.debug.assert(device == .token);
    std.debug.assert(args.len > 0);

    var out: std.Io.Writer.Allocating = .init(arena);
    var err: std.Io.Writer.Allocating = .init(arena);
    var failed: []const u8 = "";
    var options = options_of(project, device);

    options.err = &err.writer;
    options.failed = &failed;

    const code = cli.CLI(registry.SDK).run(
        project.connection,
        project.io,
        arena,
        project.auth,
        args,
        to orelse &out.writer,
        options,
    ) catch |failure| blk: {
        err.writer.print("publr: {s}\n", .{@errorName(failure)}) catch {
            return error.OutOfMemory;
        };
        break :blk 1;
    };

    return .{
        .code = code,
        .out = out.written(),
        .err = err.written(),
        .failure = failed,
    };
}

/// What a command run here as `device` runs with: this server's parts.
fn options_of(project: *const Project, device: sdk.Caller) cli.Options {
    std.debug.assert(device == .token);

    return .{
        .now_ms = project.now_ms(),
        .test_clock = project.test_clock(),
        .sandboxed_plugins = project.sandboxed_plugins,
        .scratch = project.scratch,
        .call_scratch = project.call_scratch,
        .plugin_memory = project.plugin_memory,
        .plugin_states = project.plugin_states,
        .definitions = project.definitions,
        .files = project.files,
        .apps = project.apps_folder(),
        .agents = project.agents,
        .live = project.live,
        .updater = project.updater,
        .opened_key = project.opened_key,
        .translations = if (project.languages) |languages| languages.view() else null,
        .device = device,
    };
}

/// A command's words as `run_words`, in the copy of this site they name first (`--env <name>`,
/// or `--branch <name>`, the same), if they do. That copy is another process with its own
/// database: run through this binary, in this folder, as the device.
pub fn run_in(
    project: *const Project,
    arena: std.mem.Allocator,
    device: sdk.Caller,
    args: []const []const u8,
) error{OutOfMemory}!Answer {
    return run_in_to(project, arena, device, args, null);
}

/// As `run_in`, the output written to `to` when given; a copy's comes in the answer's `out`.
pub fn run_in_to(
    project: *const Project,
    arena: std.mem.Allocator,
    device: sdk.Caller,
    args: []const []const u8,
    to: ?*std.Io.Writer,
) error{OutOfMemory}!Answer {
    std.debug.assert(device == .token);
    std.debug.assert(args.len > 0);

    const target = try target_of(project, arena, device, args);

    return run_target_to(project, arena, device, target, to);
}

/// Where a command's words run: here (the words left once the copy named is this one), in
/// another copy (the process's words), or nowhere, and why.
pub const Target = union(enum) {
    here: []const []const u8,
    copy: []const []const u8,
    refused: Answer,
};

/// Where `args` run, from the copy they name first (`--env <name>` or `--branch <name>`).
pub fn target_of(
    project: *const Project,
    arena: std.mem.Allocator,
    device: sdk.Caller,
    args: []const []const u8,
) error{OutOfMemory}!Target {
    std.debug.assert(device == .token);
    std.debug.assert(args.len > 0);

    const named = std.mem.eql(u8, args[0], "--env") or std.mem.eql(u8, args[0], "--branch");

    if (args.len < 3 or !named) {
        return .{
            .here = args,
        };
    }

    const copy = switch (try copy_of(project, arena, device, args[1])) {
        .copy => |found| found,
        .refused => |answer| return .{
            .refused = answer,
        },
    };

    const rest = args[2..];

    if (copy.current) {
        return .{
            .here = rest,
        };
    }

    return .{
        .copy = try copy_argv(project, arena, &.{ "--device", device.token.id }, copy.name, rest),
    };
}

/// The command run where `target` says, waited for.
pub fn run_target_to(
    project: *const Project,
    arena: std.mem.Allocator,
    device: sdk.Caller,
    target: Target,
    to: ?*std.Io.Writer,
) error{OutOfMemory}!Answer {
    std.debug.assert(device == .token);
    std.debug.assert(target != .copy or project.folder.len > 0);

    return switch (target) {
        .here => |words| run_words_to(project, arena, device, words, to),
        .copy => |argv| run_argv(project, arena, argv),
        .refused => |answer| answer,
    };
}

/// A command's words run in the copy called `env` as the person whose account `email` is,
/// never here: what the device's person decided there, applied there. The device names the
/// copy, as its own commands would.
pub fn run_as_person_in(
    project: *const Project,
    arena: std.mem.Allocator,
    device: sdk.Caller,
    email: []const u8,
    env: []const u8,
    args: []const []const u8,
) error{OutOfMemory}!Answer {
    std.debug.assert(device == .token);
    std.debug.assert(email.len > 0);

    const copy = switch (try copy_of(project, arena, device, env)) {
        .copy => |found| found,
        .refused => |answer| return answer,
    };

    if (copy.current) {
        return refused("That is this copy, not a branch");
    }

    return run_copy(project, arena, &.{ "--as", email }, copy.name, args);
}

const Found = union(enum) {
    copy: Copy,
    refused: Answer,
};

/// The copy called `name` among those the device sees, or why it cannot be reached.
fn copy_of(
    project: *const Project,
    arena: std.mem.Allocator,
    device: sdk.Caller,
    name: []const u8,
) error{OutOfMemory}!Found {
    std.debug.assert(device == .token);

    if (registry.copies_list == null) {
        return .{
            .refused = try refused("Branches are unavailable here"),
        };
    }

    const listed = copies_seen(project, arena, device) catch |err| {
        if (err == error.OutOfMemory) {
            return error.OutOfMemory;
        }

        // Dropped error: the device is told the copies could not be read, as before.
        return .{
            .refused = try refused("The copies could not be read"),
        };
    };
    const copy = copy_named(listed.copies, name) orelse return .{
        .refused = try refused("No environment, branch or alias of that name"),
    };

    if (!copy.current and (project.binary.len == 0 or project.db_path.len == 0)) {
        return .{
            .refused = try refused("Copies cannot be reached from here"),
        };
    }

    return .{
        .copy = copy,
    };
}

/// The copies the device sees: `branch.list` run here as the device, its answer as it is.
fn copies_seen(
    project: *const Project,
    arena: std.mem.Allocator,
    device: sdk.Caller,
) cli.Error!branch.List.Out {
    std.debug.assert(device == .token);

    var ctx = try cli.context_of(
        project.connection,
        project.io,
        arena,
        project.auth,
        device,
        options_of(project, device),
    );

    return registry.SDK.dispatch(&ctx, branch.List, .{});
}

fn refused(text: []const u8) error{OutOfMemory}!Answer {
    std.debug.assert(text.len > 0);

    return .{
        .code = 1,
        .out = "",
        .err = text,
    };
}

const copy_output_bytes_max: u32 = 16 << 20;

/// `acting`: `--device <id>` or `--as <email>`, who the command runs as there.
fn run_copy(
    project: *const Project,
    arena: std.mem.Allocator,
    acting: *const [2][]const u8,
    copy: []const u8,
    args: []const []const u8,
) error{OutOfMemory}!Answer {
    std.debug.assert(acting[1].len > 0);
    std.debug.assert(copy.len > 0);

    return run_argv(project, arena, try copy_argv(project, arena, acting, copy, args));
}

/// The words of the process running `args` in `copy` as `acting`: this binary, in this
/// folder, on this site's database with `--env`.
fn copy_argv(
    project: *const Project,
    arena: std.mem.Allocator,
    acting: *const [2][]const u8,
    copy: []const u8,
    args: []const []const u8,
) error{OutOfMemory}![]const []const u8 {
    std.debug.assert(acting[1].len > 0);
    std.debug.assert(copy.len > 0);

    const head = [_][]const u8{ project.binary, "--db", project.db_path, "--env", copy };

    return std.mem.concat(arena, []const u8, &.{ &head, acting, args });
}

/// The process run and waited for, where nothing can watch it (`copy_run.zig`): an app made
/// by `offline`, or the person's own decision applied in a copy.
fn run_argv(
    project: *const Project,
    arena: std.mem.Allocator,
    argv: []const []const u8,
) error{OutOfMemory}!Answer {
    std.debug.assert(argv.len > 5);
    std.debug.assert(project.folder.len > 0);

    const ran = std.process.run(arena, project.io, .{
        .argv = argv,
        .cwd = .{
            .path = project.folder,
        },
        .stdout_limit = .limited(copy_output_bytes_max),
        .stderr_limit = .limited(copy_output_bytes_max),
    }) catch return refused("The copy could not be reached");
    const code: u8 = switch (ran.term) {
        .exited => |exited| exited,
        else => 1,
    };

    return .{
        .code = code,
        .out = ran.stdout,
        .err = ran.stderr,
    };
}

/// One copy as `branch list` and `open` answer it: what `--env` needs.
pub const Copy = branch.Entry;

/// The copy called `name`, by its slug or an alias; null when none is.
pub fn copy_named(copies: []const Copy, name: []const u8) ?Copy {
    std.debug.assert(name.len > 0);

    for (copies) |copy| {
        if (std.mem.eql(u8, copy.name, name)) {
            return copy;
        }

        for (copy.aliases) |alias| {
            if (std.mem.eql(u8, alias, name)) {
                return copy;
            }
        }
    }

    return null;
}
