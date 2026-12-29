//! While `publr serve` runs, it owns the project: a command given to the CLI is sent to it
//! and run there, through the same dispatcher, so the operation's events fire where the
//! plugins and apps live and what it changes takes effect at once. `serve` leaves its port
//! and a key beside the database (`<db>.serve`, readable by its user only, as the database
//! is); the CLI finds them there. With no server, the CLI runs the command itself.
const std = @import("std");
const http = @import("../lib/http.zig");
const cli = @import("../adapters/cli.zig");
const registry = @import("registry.zig");
const server = @import("../server.zig");
const sdk = @import("../sdk.zig");
const hold = @import("../lib/hold.zig");
const report = @import("../lib/report.zig");
const Project = @import("project.zig").Project;
const apps_load = @import("apps_load.zig");
const clock = @import("../operations/clock.zig");
const waiting_note = @import("waiting_note.zig");
const spill = @import("operator/spill.zig");
const manifests = @import("operator/manifests.zig");

pub const route = "/_publr/cli";
pub const key_len: u32 = 64;
const session_bytes_max: u32 = 1024;
/// How often a command asks again while the site is held, and how many times: longer than any
/// hold lasts (`lib/hold.zig`).
pub const held_pause_ms: i64 = 250;
pub const held_tries_max: u32 = (hold.seconds_max + 60) * 4;

/// `build` stamps the binary the server runs (`build_stamp`): one started from an older
/// build of the file has another, and 0 when it is not known. `url` is where people and
/// agents reach it (`--url`, else `http://127.0.0.1:<port>`); empty when not known. `admin`
/// is the admin's origin, where its `/mcp` answers; empty when not known.
pub const Session = struct {
    port: u16,
    key: [key_len]u8,
    build: u64 = 0,
    url: []const u8 = "",
    admin: []const u8 = "",
};

const Envelope = struct {
    args: []const []const u8,
    password: ?[]const u8 = null,
    /// Whether who sent it reads a long output from the file beside the database
    /// (`Answer.out_file`); without it the output is in the answer (`agent/channel.zig`).
    reads_file: bool = false,
};
const Answer = struct {
    code: u8,
    out: []const u8,
    err: []const u8,
    /// The file beside the database the output moved to, once longer than the answer holds
    /// (`operator/spill.zig`); empty when it is `out`.
    out_file: []const u8 = "",
    /// The command is to be asked again in a moment: it answered `BeingMade` (a copy made on
    /// a thread beside the requests, `media.read`).
    again: bool = false,
};

/// How often a command whose answer is being made asks again, and how many times.
const again_pause_ms: i64 = 250;
const again_tries_max: u32 = 240;

pub fn path_of(arena: std.mem.Allocator, db_path: []const u8) ![]const u8 {
    std.debug.assert(db_path.len > 0);

    return std.fmt.allocPrint(arena, "{s}.serve", .{db_path});
}

pub const Addresses = struct {
    url: []const u8,
    admin: []const u8 = "",
};

/// `serve`, once listening: a fresh key, written with the port beside the database.
pub fn open(
    io: std.Io,
    arena: std.mem.Allocator,
    db_path: []const u8,
    port: u16,
    addresses: Addresses,
) !Session {
    std.debug.assert(port > 0);
    std.debug.assert(std.mem.indexOfAny(u8, addresses.url, " \n") == null);
    std.debug.assert(std.mem.indexOfAny(u8, addresses.admin, " \n") == null);

    var secret: [key_len / 2]u8 = undefined;
    io.random(&secret);

    const session: Session = .{
        .port = port,
        .key = std.fmt.bytesToHex(secret, .lower),
        .build = build_stamp(io, arena),
        .url = addresses.url,
        .admin = addresses.admin,
    };

    try write(io, arena, db_path, session);

    return session;
}

/// The site answers at another address now: the session written again with it, its key
/// and port the same, so a command beside it keeps reaching it and says the new address.
pub fn readdress(
    io: std.Io,
    arena: std.mem.Allocator,
    db_path: []const u8,
    session: Session,
    url: []const u8,
) !void {
    std.debug.assert(session.port > 0);
    std.debug.assert(std.mem.indexOfAny(u8, url, " \n") == null);

    var moved = session;

    moved.url = url;
    try write(io, arena, db_path, moved);
}

fn write(io: std.Io, arena: std.mem.Allocator, db_path: []const u8, session: Session) !void {
    std.debug.assert(session.port > 0);
    std.debug.assert(db_path.len > 0);

    const text = try std.fmt.allocPrint(arena, "{d} {s} {d} {s} {s}\n", .{
        session.port,
        &session.key,
        session.build,
        session.url,
        session.admin,
    });
    var file = try std.Io.Dir.cwd().createFile(io, try path_of(arena, db_path), .{
        .permissions = .fromMode(0o600),
    });
    defer file.close(io);

    try file.writeStreamingAll(io, text);

    // Answers a command stopped before reading, under an earlier run of `serve`: gone.
    _ = spill.sweep(io, db_path, sdk.context.wall_clock_ms(io));

    std.debug.assert(text.len < session_bytes_max);
}

pub fn close(io: std.Io, arena: std.mem.Allocator, db_path: []const u8) void {
    std.debug.assert(db_path.len > 0);

    const path = path_of(arena, db_path) catch return;

    std.Io.Dir.cwd().deleteFile(io, path) catch |err| {
        std.log.warn("{s}: {t}", .{ path, err });
    };
}

/// The session a running server left, or null. One whose server no longer answers (it
/// stopped without removing it) is removed.
pub fn find(io: std.Io, arena: std.mem.Allocator, db_path: []const u8) !?Session {
    const path = try path_of(arena, db_path);
    const cwd = std.Io.Dir.cwd();
    const text = cwd.readFileAlloc(io, path, arena, .limited(session_bytes_max)) catch {
        return null;
    };
    const session = parse(text) orelse return null;

    std.debug.assert(session.port > 0);

    if (!answers(io, session.port)) {
        cwd.deleteFile(io, path) catch |err| std.log.warn("{s}: {t}", .{ path, err });
        return null;
    }

    return session;
}

fn parse(text: []const u8) ?Session {
    std.debug.assert(text.len <= session_bytes_max);

    var words = std.mem.tokenizeAny(u8, text, " \n");
    const port_text = words.next() orelse return null;
    const key = words.next() orelse return null;
    const port = std.fmt.parseInt(u16, port_text, 10) catch return null;
    const build_text = words.next() orelse "0";
    const build = std.fmt.parseInt(u64, build_text, 10) catch 0;
    const url = words.next() orelse "";
    const admin = words.next() orelse "";

    if (key.len != key_len or port == 0) {
        return null;
    }

    return .{
        .port = port,
        .key = key[0..key_len].*,
        .build = build,
        .url = url,
        .admin = admin,
    };
}

/// The binary at this process's path as it is now: its file's modification time. A rebuild
/// changes it; 0 when it cannot be read.
pub fn build_stamp(io: std.Io, arena: std.mem.Allocator) u64 {
    const path = std.process.executablePathAlloc(io, arena) catch return 0;
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return 0;
    const nanoseconds = stat.mtime.nanoseconds;

    std.debug.assert(path.len > 0);
    std.debug.assert(stat.size > 0);

    return if (nanoseconds <= 0) 0 else @truncate(@as(u96, @intCast(nanoseconds)));
}

fn answers(io: std.Io, port: u16) bool {
    std.debug.assert(port > 0);

    const address = std.Io.net.IpAddress.parse("127.0.0.1", port) catch return false;
    const stream = address.connect(io, .{
        .mode = .stream,
    }) catch return false;

    stream.close(io);

    return true;
}

/// The command run by the server when one runs for this database: its exit code, its
/// output written to `out` and its errors to stderr. Null when no server runs.
pub fn forward(
    init: std.process.Init,
    db_path: []const u8,
    args: []const []const u8,
    out: *std.Io.Writer,
) !?u8 {
    std.debug.assert(db_path.len > 0);

    const arena = init.arena.allocator();
    const session = try find(init.io, arena, db_path) orelse return null;
    const envelope: Envelope = .{
        .args = try absolute_files(init, args),
        .password = init.environ_map.get("PUBLR_PASSWORD"),
        .reads_file = true,
    };
    // JSON at the edge: the command this CLI process posts to the running server.
    const payload = try std.json.Stringify.valueAlloc(arena, envelope, .{});
    const answer = try answer_of(init.io, arena, session, payload);

    try out.writeAll(answer.out);

    if (answer.out_file.len > 0) {
        try spill.print(init.io, arena, db_path, answer.out_file, out);
    }

    std.debug.print("{s}", .{answer.err});

    return answer.code;
}

/// The running server's answer to the command, asked again while what it reads is being
/// made (`Answer.again`).
fn answer_of(io: std.Io, arena: std.mem.Allocator, session: Session, payload: []const u8) !Answer {
    std.debug.assert(payload.len > 0);
    std.debug.assert(session.port > 0);

    var tries: u32 = 0;

    while (true) : (tries += 1) {
        const body = try post_waiting(io, arena, session, route, payload);
        // JSON at the edge: the running server's answer to this CLI process, over HTTP.
        const answer = try std.json.parseFromSliceLeaky(Answer, arena, body, .{
            .ignore_unknown_fields = true,
        });

        if (!answer.again or tries == again_tries_max) {
            return answer;
        }

        try io.sleep(.fromMilliseconds(again_pause_ms), .awake);
    }
}

/// `payload` posted to the running server at `path` with its key; the answer's body.
pub fn post(
    io: std.Io,
    arena: std.mem.Allocator,
    session: Session,
    path: []const u8,
    payload: []const u8,
) ![]const u8 {
    std.debug.assert(path.len > 0);
    std.debug.assert(session.port > 0);

    const url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}{s}", .{ session.port, path });
    var body: std.Io.Writer.Allocating = .init(arena);
    var client: std.http.Client = .{
        .allocator = arena,
        .io = io,
    };
    defer client.deinit();

    const result = try client.fetch(.{
        .location = .{
            .url = url,
        },
        .method = .POST,
        .payload = payload,
        .keep_alive = false,
        .extra_headers = &.{.{
            .name = "X-Publr-Operator",
            .value = &session.key,
        }},
        .response_writer = &body.writer,
    });

    // Only a held site answers the key's holder so (`held.zig`), and did nothing of it.
    if (result.status == .service_unavailable) {
        return error.Held;
    }

    if (result.status != .ok) {
        return error.ServerRefused;
    }

    return body.written();
}

/// As `post`, never waiting for the server's answer: for a server that answers requests
/// itself, telling another on this machine something (stop, sign someone out). The connection
/// is made by the kernel whatever the other server is doing, and the request, a few hundred
/// bytes, is written whole into the socket's buffer and the socket closed; the other server
/// reads it on its next turn. What it answers is not read.
pub fn send(
    io: std.Io,
    arena: std.mem.Allocator,
    session: Session,
    path: []const u8,
    payload: []const u8,
) !void {
    std.debug.assert(path.len > 0);
    std.debug.assert(session.port > 0);

    const address = try std.Io.net.IpAddress.parse("127.0.0.1", session.port);
    const stream = try address.connect(io, .{
        .mode = .stream,
    });
    defer stream.close(io);

    const head = try std.fmt.allocPrint(arena, "POST {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n" ++
        "X-Publr-Operator: {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n" ++
        "Connection: close\r\n\r\n", .{ path, session.port, &session.key, payload.len });
    var buffer: [1024]u8 = undefined;
    var writer = stream.writer(io, &buffer);

    try writer.interface.writeAll(head);
    try writer.interface.writeAll(payload);
    try writer.interface.flush();
}

/// `post` from a command, which nobody waits on as they do on a server: sent again while the
/// site is held.
pub fn post_waiting(
    io: std.Io,
    arena: std.mem.Allocator,
    session: Session,
    path: []const u8,
    payload: []const u8,
) ![]const u8 {
    var tries: u32 = 0;

    while (true) : (tries += 1) {
        return post(io, arena, session, path, payload) catch |err| {
            if (err != error.Held or tries >= held_tries_max) {
                return err;
            }

            if (tries == 0) {
                report.info("publr: the site is being moved; waiting until it goes on\n", .{});
            }

            try io.sleep(.fromMilliseconds(held_pause_ms), .awake);
            continue;
        };
    }
}

/// Whether a request carries this run's key: only the CLI next to it has it.
pub fn authorized(request: *const http.Request, project: *const Project) bool {
    const key = project.operator_key orelse return false;
    const given = request.header("X-Publr-Operator") orelse "";

    std.debug.assert(key.len == key_len);

    return same_key(key, given);
}

/// A file named on the command line is read by the server, which may run elsewhere: it goes
/// as an absolute path.
fn absolute_files(init: std.process.Init, args: []const []const u8) ![]const []const u8 {
    const arena = init.arena.allocator();
    const copy = try arena.dupe([]const u8, args);

    std.debug.assert(copy.len == args.len);

    for (copy[0..copy.len -| 1], 0..) |arg, index| {
        if (std.mem.eql(u8, arg, "--file") and !std.fs.path.isAbsolute(copy[index + 1])) {
            const cwd = try std.Io.Dir.cwd().realPathFileAlloc(init.io, ".", arena);

            copy[index + 1] = try std.fs.path.join(arena, &.{ cwd, copy[index + 1] });
        }
    }

    return copy;
}

/// `POST /_publr/cli`: a command from the CLI next to this server, run as the CLI would run
/// it; answered with its exit code, output and errors. Only with this run's key.
pub fn handle(
    request: *http.Request,
    response: *http.Response,
    ctx: *http.Context,
) http.Error!void {
    const project = Project.of(ctx);

    if (!authorized(request, project)) {
        return response.text(.forbidden, "Forbidden");
    }

    // JSON at the edge: the command a CLI process beside this server posts to `/_publr/cli`.
    const envelope = std.json.parseFromSliceLeaky(Envelope, ctx.arena, request.body, .{
        .ignore_unknown_fields = true,
    }) catch {
        return response.text(.bad_request, "Bad Request");
    };
    // Set aside before the command runs: what its answer needs when the run takes the
    // rest of the request's memory.
    const reserved = try ctx.arena.alloc(u8, answer_reserved_bytes);
    var out: spill.Out = .init(project.io, ctx.arena);

    if (envelope.reads_file and project.db_path.len > 0) {
        try out.open(ctx.arena, project.db_path);
    }

    var err: std.Io.Writer.Allocating = .init(ctx.arena);
    var failed: []const u8 = "";
    const code = cli.CLI(registry.SDK).run(
        project.connection,
        project.io,
        ctx.arena,
        project.auth,
        envelope.args,
        out.writer(),
        .{
            .now_ms = project.now_ms(),
            .test_clock = project.test_clock(),
            .err = &err.writer,
            .password_env = envelope.password,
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
            .failed = &failed,
        },
    ) catch |failure| blk: {
        // `out` fails when its file cannot be written, or, kept in memory, when the request's
        // memory runs out: said so, not as WriteFailed.
        const in_memory = out.file == null;
        const named = if (failure != error.WriteFailed)
            @errorName(failure)
        else if (in_memory)
            "OutOfMemory: the answer did not fit in the request's memory"
        else
            "the output could not be written to its file beside the database";

        // Dropped error: `err` fails only when the request's memory is gone, which the
        // answer says in the room set aside.
        err.writer.print("publr: {s}\n", .{named}) catch {
            return out_of_memory(response, reserved, err.written());
        };
        break :blk 1;
    };

    const again = std.mem.eql(u8, failed, "BeingMade");

    return answered(response, reserved, code, again, &out, &err);
}

/// The command's answer: its output in the file beside the database, or in it where no
/// file could be made.
fn answered(
    response: *http.Response,
    reserved: []u8,
    code: u8,
    again: bool,
    out: *spill.Out,
    err: *std.Io.Writer.Allocating,
) http.Error!void {
    std.debug.assert(reserved.len == answer_reserved_bytes);
    std.debug.assert(out.file != null or out.path.len == 0);

    errdefer out.discard();

    // Dropped error: output that could not be written out is said on its errors.
    const file = out.finish() catch "";
    const written = out.file == null;

    if (!written) {
        out.discard();
        // Dropped error: only the request's memory running out fails it, said in the room
        // set aside.
        err.writer.writeAll("publr: its output could not be written out\n") catch {
            return out_of_memory(response, reserved, err.written());
        };
    }

    response.json(.ok, Answer{
        .code = if (written) code else 1,
        .out = if (file.len > 0 or !written) "" else out.memory.written(),
        .err = err.written(),
        .out_file = file,
        .again = again,
    }) catch |failed| {
        if (failed != error.OutOfMemory) {
            return failed;
        }

        out.discard();

        return out_of_memory(response, reserved, err.written());
    };
}

/// The room the answer to a command is written in when the command took all the
/// request's memory: its errors so far, cut short, and that it ran out of memory.
const answer_reserved_bytes: u32 = 8 * 1024;
const said_kept_max: u32 = 448;

/// The command's answer when its own did not fit: out of memory, said in `reserved`, set
/// aside before it ran. Never an error status: the command did answer.
fn out_of_memory(response: *http.Response, reserved: []u8, said: []const u8) http.Error!void {
    std.debug.assert(reserved.len == answer_reserved_bytes);
    std.debug.assert(said_kept_max * 8 < answer_reserved_bytes);

    const half = reserved.len / 2;
    var text: std.Io.Writer = .fixed(reserved[0..half]);
    var json: std.Io.Writer = .fixed(reserved[half..]);
    const kept = said[0..@min(said.len, said_kept_max)];

    // Each fits its half: the text at most 640 bytes, six times that once escaped.
    text.print("{s}publr: out of memory: the command used all of the request's memory; " ++
        "`publr errors list` has its entry. Not yours to fix: report it with `publr report` " ++
        "(`publr report --help`)\n", .{kept}) catch unreachable;
    // Dropped error: it fits its half (above); a status says what it would have.
    // JSON at the edge: the answer to the CLI process beside this server.
    std.json.Stringify.value(Answer{
        .code = 1,
        .out = "",
        .err = text.buffered(),
    }, .{}, &json) catch return response.text(.internal_server_error, "OutOfMemory");

    return response.set_body(.ok, "application/json", json.buffered());
}

fn same_key(key: []const u8, given: []const u8) bool {
    std.debug.assert(key.len == key_len);

    if (given.len != key_len) {
        return false;
    }

    return std.crypto.timing_safe.eql([key_len]u8, key[0..key_len].*, given[0..key_len].*);
}

/// Runs commands: in the server when one runs for this database, else in this process,
/// which opens the database once, on its first command.
pub const Commands = struct {
    init: std.process.Init,
    db_path: [:0]const u8,
    local: ?*server.Server = null,
    arena_bytes: []u8 = &.{},
    /// What the `apps` operations reach with no server running.
    checker: apps_load.Checker = undefined,

    pub fn run(commands: *Commands, args: []const []const u8, out: *std.Io.Writer) !u8 {
        std.debug.assert(args.len > 0);

        if (try forward(commands.init, commands.db_path, args, out)) |code| {
            return code;
        }

        if (commands.local == null) {
            if (try commands.answered_unopened(args, out)) |code| {
                return code;
            }
        }

        const application = try commands.open_local();
        var fixed = std.heap.FixedBufferAllocator.init(commands.arena_bytes);

        commands.checker = .{
            .init = commands.init,
            .sandboxed = application.sandboxed(),
        };

        std.debug.assert(commands.arena_bytes.len == server.request_arena_bytes);

        // No server: this computer's own run, a test site unless hosted or a copy.
        const test_clock = !registry.hosted and !@import("project.zig").copy_of_environment();
        const wall_ms = sdk.context.wall_clock_ms(commands.init.io);
        const now_ms = if (test_clock) clock.site_ms(&application.connection, wall_ms) else wall_ms;
        const arena = fixed.allocator();

        // The command's definitions, kept for it as a server keeps a request's.
        application.definitions.begin(arena);
        defer application.definitions.end();

        // No server runs what this command queues: said after it, naming what starts one.
        const waiting = waiting_note.waiting(&application.connection);
        defer waiting_note.tell(
            commands.init.io,
            commands.init.arena.allocator(),
            &application.connection,
            waiting,
            args,
        );

        return cli.CLI(registry.SDK).run(
            &application.connection,
            commands.init.io,
            arena,
            &application.auth,
            args,
            out,
            .{
                .now_ms = now_ms,
                .test_clock = test_clock,
                .password_env = commands.init.environ_map.get("PUBLR_PASSWORD"),
                .sandboxed_plugins = application.sandboxed(),
                .scratch = &application.scratch,
                .call_scratch = &application.call_scratch,
                .plugin_memory = &application.plugin_memory,
                .plugin_states = &application.plugin_states,
                .definitions = &application.definitions,
                .files = application.files_of(),
                .apps = commands.checker.folder(),
                .translations = application.languages.view(),
            },
        );
    }

    /// What is answered without opening the site, which may back it up and move it to this
    /// release: help, `find`, and, where there is no site, all but what makes one. Null for
    /// anything else.
    fn answered_unopened(
        commands: *Commands,
        args: []const []const u8,
        out: *std.Io.Writer,
    ) !?u8 {
        std.debug.assert(commands.local == null);
        std.debug.assert(commands.db_path.len > 0);

        const SiteCLI = cli.CLI(registry.SDK);
        const arena = commands.init.arena.allocator();

        if (try SiteCLI.own_help(args, out)) |code| {
            return code;
        }

        const is_site = server.exists(commands.init.io, commands.db_path);

        // It names commands, never data: of the site it needs only what its plugins add.
        if (SiteCLI.asked_to_find(args)) |words| {
            const installed = if (is_site) try manifests.of(arena, commands.db_path) else &.{};

            return try SiteCLI.find_command(arena, installed, words, out);
        }

        if (is_site) {
            return null;
        }

        // Only a command that changes something makes a site where there is none.
        return SiteCLI.without_site(arena, args, out, .{
            .db_path = commands.db_path,
        });
    }

    fn open_local(commands: *Commands) !*server.Server {
        if (commands.local) |application| {
            return application;
        }

        const gpa = commands.init.gpa;
        const application = try gpa.create(server.Server);
        errdefer gpa.destroy(application);

        try application.init(commands.init, commands.db_path);
        errdefer application.deinit();

        commands.arena_bytes = try gpa.alloc(u8, server.request_arena_bytes);
        commands.local = application;

        std.debug.assert(commands.local != null);

        return application;
    }

    pub fn deinit(commands: *Commands) void {
        const gpa = commands.init.gpa;

        std.debug.assert(commands.local == null or commands.arena_bytes.len > 0);

        if (commands.local) |application| {
            application.deinit();
            gpa.destroy(application);
            gpa.free(commands.arena_bytes);
        }

        commands.* = undefined;
    }
};

test "a session reads its port, key and build; one written before builds were kept has 0" {
    const key = &@as([key_len]u8, @splat('a'));
    const addressed = parse("8080 " ++ key ++ " 7 https://publr.local\n").?;

    try std.testing.expectEqualStrings("https://publr.local", addressed.url);
    try std.testing.expectEqualStrings("", addressed.admin);

    const both = " 7 http://localhost:8080 http://admin.localhost:8080\n";
    const split = parse("8080 " ++ key ++ both).?;

    try std.testing.expectEqualStrings("http://admin.localhost:8080", split.admin);

    const stamped = parse("8080 " ++ key ++ " 1759740000123456789\n").?;
    const unstamped = parse("8080 " ++ key ++ "\n").?;

    try std.testing.expectEqual(@as(u64, 1759740000123456789), stamped.build);
    try std.testing.expectEqual(@as(u64, 0), unstamped.build);
    try std.testing.expect(parse("0 " ++ key ++ "\n") == null);
}

test "a session written again for a moved site keeps its key and port" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const io = std.testing.io;
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();

    const root = try scratch.dir.realPathFileAlloc(io, ".", arena);
    const db_path = try std.fs.path.join(arena, &.{ root, "publr.db" });
    const session: Session = .{
        .port = 8080,
        .key = @splat('a'),
        .url = "https://kiosk.publr.app",
        .admin = "https://kiosk--admin.publr.app",
    };

    try write(io, arena, db_path, session);
    try readdress(io, arena, db_path, session, "https://mykiosk.com");

    const text = try scratch.dir.readFileAlloc(io, "publr.db.serve", arena, .limited(1024));
    const read = parse(text).?;

    try std.testing.expectEqualStrings("https://mykiosk.com", read.url);
    try std.testing.expectEqualStrings(session.admin, read.admin);
    try std.testing.expectEqualSlices(u8, &session.key, &read.key);
    try std.testing.expectEqual(session.port, read.port);
}

test {
    _ = waiting_note;
    _ = spill;
    _ = manifests;
}
