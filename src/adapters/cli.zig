const std = @import("std");
const sdk = @import("../sdk.zig");
const db = @import("../lib/db.zig");
const report = @import("../lib/report.zig");
const json_module = @import("../lib/json.zig");
const model_role = @import("../model/role.zig");

pub const args_max: u32 = 128;
/// As large as the biggest value an operation takes in one call (an app file, a piece of an
/// upload), so a command sent with `--site` can carry it.
pub const value_len_max: u32 = 1 << 20;
/// The pages one command prints of a list answered a page at a time: 20 million items.
pub const pages_max: u32 = 100_000;

pub const Error = sdk.Error || error{ UnknownOp, UnknownFlag, MissingValue, WriteFailed };

const runtime_cli = @import("cli/sandboxed_plugins.zig");
const command_words = @import("cli/words.zig");
const waiting = @import("cli/wait.zig");
const meant = @import("cli/meant.zig").meant;
/// A flag a command takes, as the refusal of an unknown one names it.
pub const Taken = @import("cli/meant.zig").Taken;
/// The block an agent reads first when it asks for help (`main.zig` prints it).
pub const agent_help = @import("cli/agent_help.zig");
pub const find = @import("cli/find.zig");
const language = @import("../operations/user/language.zig");
const query_pages = @import("../operations/record/query/pages.zig");
const HostApi = @import("../sdk/plugin/context.zig").HostApi;
const help = sdk.help;

/// Where the next page starts, kept in the command's memory while each page's own is given
/// back: one place, reused page after page.
const Held = struct {
    outer: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,

    fn put(held: *Held, next: []const u8) error{OutOfMemory}![]const u8 {
        std.debug.assert(next.len <= 1 << 20);

        held.text.clearRetainingCapacity();
        try held.text.appendSlice(held.outer, next);

        std.debug.assert(held.text.items.len == next.len);

        return held.text.items;
    }
};

pub const Options = struct {
    now_ms: i64 = 0,
    /// The site's clock may move here: a test site (`operations/clock.zig`).
    test_clock: bool = false,
    err: ?*std.Io.Writer = null,
    password_env: ?[]const u8 = null,
    /// The installed plugins installed: their operations are commands too.
    sandboxed_plugins: ?*const sdk.sandboxed_plugins.SandboxedPlugins = null,
    /// The process's working memory for loops and for nested installed calls
    /// (`sdk/scratch.zig`); without them a call that needs one takes it from its own arena.
    scratch: ?*sdk.Scratch = null,
    call_scratch: ?*sdk.Scratch = null,
    /// Compiled-in plugins' working memory (`sdk/plugin_memory.zig`); without it a
    /// plugin's work stays in its caller's memory.
    plugin_memory: ?*sdk.plugin_memory.Memory = null,
    /// Every compiled-in plugin's `State`, where a server made them.
    plugin_states: ?*anyopaque = null,
    /// The definitions read for the command (`sdk/definition_cache.zig`), begun on its
    /// arena: a type is decoded again only when a definition changed, not on every write.
    definitions: ?*sdk.DefinitionCache = null,
    /// The media library's files, where a server made them.
    files: ?@import("../lib/files.zig").Files = null,
    /// The project's apps, where a server holds them.
    apps: ?sdk.context.AppsFolder = null,
    /// Running a conversation's turn beside the server, where one runs.
    agents: ?sdk.context.AgentStarter = null,
    live: ?sdk.context.Live = null,
    /// Updating Publr, where a server runs it.
    updater: ?sdk.context.Updater = null,
    /// The key a passkey decrypted, when the running server carries the command out.
    opened_key: ?*?[32]u8 = null,
    /// The installed translations, where a server read them: `ctx.t` speaks the person's
    /// language.
    translations: ?sdk.context.Translations = null,
    /// Who runs every command, fixed: a device sending them from elsewhere (`/api/cli`).
    /// `--as` and `--as-admin` are refused then.
    device: ?sdk.Caller = null,
    /// Where the name of the failure a command ended with goes, for an adapter that answers
    /// it: `/api/cli` passes it to the device.
    failed: ?*[]const u8 = null,
};

const AuthState = @import("../lib/auth.zig").State;

/// One command line's run: what it reads and writes, and how its caller asked for it.
const Invocation = struct {
    db: *db.Db,
    io: std.Io,
    arena: std.mem.Allocator,
    auth: *AuthState,
    options: Options,
    /// `--api`: the day of the API the caller was written against; empty for today's.
    api: []const u8 = "",
};

pub const message_len_max: u32 = 512;

/// Where a command runs with no database: the one it would make, and where refusals go
/// (stderr when null).
pub const NoSiteOptions = struct {
    db_path: []const u8 = "data/publr.db",
    err: ?*std.Io.Writer = null,
};

/// A word that names no namespace may be the `publr` command's (`ls`, `start`, ...), reaching
/// a site's Publr run by itself: said for every such word, so no copy of its list is kept here.
const publr_command_hint = " If it is the `publr` command's, run it with the `publr` command " ++
    "(publr.dev/install.sh), not a site's Publr by itself.";

pub fn CLI(comptime SDK: type) type {
    return struct {
        pub fn run(
            database: *db.Db,
            io: std.Io,
            arena: std.mem.Allocator,
            auth: *AuthState,
            args: []const []const u8,
            out: *std.Io.Writer,
            options: Options,
        ) Error!u8 {
            std.debug.assert(database.transaction_depth == 0);

            const invocation: Invocation = .{
                .db = database,
                .io = io,
                .arena = arena,
                .auth = auth,
                .options = options,
            };

            return run_invocation(invocation, args, out);
        }

        fn run_invocation(
            invocation: Invocation,
            args: []const []const u8,
            out: *std.Io.Writer,
        ) Error!u8 {
            @setEvalBranchQuota(100_000);

            if (args.len > args_max) {
                return fail(invocation, "too many arguments");
            }

            for (args) |arg| {
                if (arg.len > value_len_max) return fail(invocation, "argument is too long");
            }

            std.debug.assert(invocation.db.transaction_depth == 0);

            var caller: sdk.Caller = invocation.options.device orelse .anonymous;
            var dated = invocation;
            var index: u32 = 0;

            while (index < args.len and std.mem.startsWith(u8, args[index], "-")) : (index += 1) {
                const flag = args[index];
                const acting_as = std.mem.eql(u8, flag, "--as-admin") or
                    std.mem.eql(u8, flag, "--as") or std.mem.eql(u8, flag, "--device");

                if (acting_as and invocation.options.device != null) {
                    return fail(invocation, "a device acts as its own account; drop \"--as\"");
                }

                if (std.mem.eql(u8, flag, "--as-admin")) {
                    caller = .system;
                } else if (std.mem.eql(u8, flag, "--as")) {
                    index += 1;
                    if (index == args.len) {
                        return fail(invocation, "flag \"--as\" needs a user id or email");
                    }
                    caller = try resolve_user(invocation, args[index]) orelse return failf(
                        invocation,
                        "unknown user \"{s}\"; --as takes a user id or email",
                        .{args[index]},
                    );
                } else if (std.mem.eql(u8, flag, "--api")) {
                    index += 1;
                    if (index == args.len or !sdk.api_date.valid_day(args[index])) {
                        return fail(invocation, "flag \"--api\" needs a day, YYYY-MM-DD");
                    }
                    dated.api = args[index];
                } else if (std.mem.eql(u8, flag, "--device")) {
                    index += 1;
                    if (index == args.len) {
                        return fail(invocation, "flag \"--device\" needs a device's id");
                    }
                    caller = switch (try resolve_device(invocation, args[index])) {
                        .working => |device| device,
                        else => |why| return failf(invocation, "{s} \"{s}\": {s}", .{
                            no_device_prefix,
                            args[index],
                            no_device_reason(why),
                        }),
                    };
                } else if (is_help_flag(flag)) {
                    try print_help(out);
                    return 0;
                } else if (std.mem.eql(u8, flag, "--commands")) {
                    const sandboxed = invocation.options.sandboxed_plugins;
                    @import("cli/commands.zig").print(SDK, sandboxed, out) catch
                        return error.WriteFailed;

                    return 0;
                } else {
                    if (std.mem.eql(u8, flag, "--env") and index + 1 < args.len) {
                        return failf(invocation, "no branch or environment \"{s}\" here (merged " ++
                            "or deleted?); \"publr branch list\" names them", .{args[index + 1]});
                    }

                    return failf(invocation, "unknown flag \"{s}\"; run \"publr --help\"", .{flag});
                }
            }

            if (index == args.len) {
                try print_help(out);
                return 2;
            }

            return dispatch_command(dated, caller, args[index..], out);
        }

        fn dispatch_command(
            invocation: Invocation,
            caller: sdk.Caller,
            args: []const []const u8,
            out: *std.Io.Writer,
        ) Error!u8 {
            @setEvalBranchQuota(100_000);

            std.debug.assert(args.len > 0);
            std.debug.assert(args.len <= args_max);

            if (args[0].len == 0) {
                return fail(invocation, "command must not be empty");
            }

            if (std.mem.eql(u8, args[0], "find")) {
                const installed = if (invocation.options.sandboxed_plugins) |sandboxed|
                    sandboxed.manifests()
                else
                    &.{};

                return find_command(invocation.arena, installed, args[1..], out);
            }

            const index: u32 = 0;
            const bare_namespace = std.mem.indexOfScalar(u8, args[index], '.') == null and
                (index + 1 == args.len or is_help_flag(args[index + 1]));

            if (bare_namespace) {
                if (!namespace_known(args[index])) {
                    if (invocation.options.sandboxed_plugins) |sandboxed| {
                        if (try runtime_cli.print_namespace_help(sandboxed, args[index], out)) {
                            return if (index + 1 == args.len) 2 else 0;
                        }
                    }

                    return unknown_command(invocation, args[index]);
                }

                try print_namespace_help(args[index], out);

                return if (index + 1 == args.len) 2 else 0;
            }

            const asked = operation_name(invocation.arena, args[index..]) catch |err| switch (err) {
                error.UnknownOp => return unknown_command(invocation, args[index]),
                else => return err,
            };

            // The caller's words: one that cannot name an operation is refused here.
            if (!command_words.operation_name_valid(asked)) {
                return unknown_command(invocation, args[index]);
            }

            const rest = args[index + operation_name_args(args[index..]) ..];
            // A caller written before an operation changed gets it as it was then.
            const name = sdk.call_json.routed_by(
                SDK,
                invocation.api,
                invocation.options.sandboxed_plugins,
                asked,
            );

            var ctx = try context_of(
                invocation.db,
                invocation.io,
                invocation.arena,
                invocation.auth,
                caller,
                invocation.options,
            );

            ctx.api = invocation.api;
            ctx.language.locale = language.speaks(&ctx) catch "";

            inline for (SDK.operations) |Operation| {
                if (std.mem.eql(u8, Operation.name, name)) {
                    if (rest.len == 1 and is_help_flag(rest[0])) {
                        try help.command(Operation, out);
                        return 0;
                    }
                    return invoke(&ctx, Operation, rest, out, invocation);
                }
            }

            if (invocation.options.sandboxed_plugins) |sandboxed| {
                if (sandboxed.find(name)) |found| {
                    return invoke_runtime(&ctx, found, rest, out, invocation);
                }
            }

            const namespace = sdk.operation.namespace(name);

            if (namespace_known(namespace)) {
                return failf(invocation, "unknown command \"{s} {s}\"; run \"publr {s} --help\"", .{
                    namespace,
                    sdk.operation.verb(name),
                    namespace,
                });
            }

            return failf(invocation, "unknown command \"{s}\"; run \"publr --help\"", .{name});
        }

        /// A command this Publr does not have, saying so when it is the `publr` command's.
        fn unknown_command(invocation: Invocation, word: []const u8) u8 {
            std.debug.assert(word.len > 0);
            std.debug.assert(word.len <= value_len_max);

            return failf(
                invocation,
                "unknown command \"{s}\"; commands are <namespace> <verb>, " ++
                    "run \"publr --help\"." ++ publr_command_hint,
                .{word},
            );
        }

        /// `publr find <words>`: the commands and guide entries that fit a task best, those of
        /// the plugins `installed` included. Like `--help`, it needs no sign-in: it names
        /// commands, never data.
        pub fn find_command(
            arena: std.mem.Allocator,
            installed: []const sdk.sandboxed_plugins.Manifest,
            words: []const []const u8,
            out: *std.Io.Writer,
        ) Error!u8 {
            const asked_help = words.len == 1 and is_help_flag(words[0]);

            if (words.len == 0 or asked_help) {
                write(out, find.usage) catch return error.WriteFailed;

                return if (asked_help) 0 else 2;
            }

            const query = try std.mem.join(arena, " ", words);
            const all = try find.documents(SDK, arena, installed, find.guide);
            const found = try find.rank(arena, all, query);

            try find.print(found, out);

            // The answer stays JSON; what to do next goes beside it.
            if (found.len == 0) {
                std.debug.print("{s}", .{find.nothing_found});
            }

            return 0;
        }

        /// The words after `find` when that is the command, whoever it is asked as; null for
        /// any other. It is answered without opening the site (`find_command`): opening may back
        /// the site up and move it to this release.
        pub fn asked_to_find(args: []const []const u8) ?[]const []const u8 {
            std.debug.assert(args.len > 0);

            const command = switch (command_words.front(args)) {
                .command => |found| found,
                else => return null,
            };
            const asked = args[command.at..];

            if (asked.len == 0 or !std.mem.eql(u8, asked[0], "find")) {
                return null;
            }

            return asked[1..];
        }

        /// The binary's own help, answered without the site: `--help`, `--commands`, a
        /// namespace's or a core command's `--help`. Opening a site may back it up and move it
        /// to this release, which reading help must never do. Null for anything else (an
        /// installed plugin's command, whose help only its site knows).
        pub fn own_help(args: []const []const u8, out: *std.Io.Writer) Error!?u8 {
            @setEvalBranchQuota(100_000);

            std.debug.assert(args.len > 0);

            const command = switch (command_words.front(args)) {
                .help => {
                    try print_help(out);
                    return 0;
                },
                .commands => {
                    @import("cli/commands.zig").print(SDK, null, out) catch
                        return error.WriteFailed;
                    return 0;
                },
                .unknown_flag => return null,
                .command => |found| found,
            };
            const asked = args[command.at..];

            if (asked.len < 2 or !is_help_flag(asked[asked.len - 1])) {
                return null;
            }

            const dotless = std.mem.indexOfScalar(u8, asked[0], '.') == null;

            if (dotless and asked.len == 2 and namespace_known(asked[0])) {
                try print_namespace_help(asked[0], out);
                return 0;
            }

            var buffer: [256]u8 = undefined;
            var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
            // Dropped error: a name too long to be one is no core command's.
            const name = operation_name(fixed.allocator(), asked) catch return null;
            const rest = asked[@min(asked.len, operation_name_args(asked))..];

            if (rest.len != 1 or !command_words.operation_name_valid(name)) {
                return null;
            }

            inline for (SDK.operations) |Operation| {
                if (std.mem.eql(u8, Operation.name, name)) {
                    try help.command(Operation, out);
                    return 0;
                }
            }

            return null;
        }

        /// A command where there is no database: the binary's own docs answer as they do on
        /// a site (`--help`, `--commands`, a namespace's or a command's `--help`, its
        /// plugins' aside), and null for a write, which makes the site. Anything else makes no
        /// database and is refused: there is no site here to run it on.
        pub fn without_site(
            arena: std.mem.Allocator,
            args: []const []const u8,
            out: *std.Io.Writer,
            options: NoSiteOptions,
        ) Error!?u8 {
            @setEvalBranchQuota(100_000);

            std.debug.assert(args.len > 0);
            std.debug.assert(options.db_path.len > 0);

            const command = switch (command_words.front(args)) {
                .help => {
                    try print_help(out);
                    return 0;
                },
                .commands => {
                    @import("cli/commands.zig").print(SDK, null, out) catch
                        return error.WriteFailed;
                    return 0;
                },
                .unknown_flag => return no_site("", .anonymous, options),
                .command => |found| found,
            };
            const asked = args[command.at..];

            if (asked.len == 0) {
                try print_help(out);
                return 2;
            }

            const dotless = std.mem.indexOfScalar(u8, asked[0], '.') == null;
            const help_only = asked.len == 1 or (asked.len == 2 and is_help_flag(asked[1]));

            if (dotless and help_only and namespace_known(asked[0])) {
                try print_namespace_help(asked[0], out);
                return if (asked.len == 1) 2 else 0;
            }

            const name = operation_name(arena, asked) catch "";
            const rest = asked[@min(asked.len, operation_name_args(asked))..];

            if (command_words.operation_name_valid(name)) {
                inline for (SDK.operations) |Operation| {
                    if (std.mem.eql(u8, Operation.name, name)) {
                        if (rest.len == 1 and is_help_flag(rest[0])) {
                            try help.command(Operation, out);
                            return 0;
                        }

                        // A new site has no account and no device to act as yet.
                        const nobody_named = command.acting == .anonymous or
                            command.acting == .admin;

                        // One that answers the same in any folder (`preset.list`, asked
                        // before there is a project) reads in a site made for it.
                        const anywhere = @hasDecl(Operation, "needs_no_site") and
                            Operation.needs_no_site;

                        if ((Operation.kind == .write or anywhere) and nobody_named) {
                            return null;
                        }
                    }
                }
            }

            return no_site(asked[0], command.acting, options);
        }

        fn no_site(
            word: []const u8,
            acting: command_words.Acting,
            options: NoSiteOptions,
        ) u8 {
            std.debug.assert(options.db_path.len > 0);
            std.debug.assert(word.len <= value_len_max);

            const outside = word.len > 0 and !namespace_known(word) and
                std.mem.indexOfScalar(u8, word, '.') == null;

            if (outside) {
                return failf_to(options.err, "unknown command \"{s}\"; commands are " ++
                    "<namespace> <verb>, run \"publr --help\"." ++ publr_command_hint, .{word});
            }

            const why: []const u8 = switch (acting) {
                .device => " A device works only on the site that approved it: run the " ++
                    "command in that site's folder, or reach the site with " ++
                    "`publr --site <address>`.",
                .account => " Its accounts are on the site: run the command in its folder.",
                .anonymous, .admin => "",
            };

            _ = failf_to(options.err, "no Publr site here: {s} does not exist, and a command " ++
                "that changes nothing makes none. `publr serve` or `publr project init` makes " ++
                "a site in this folder; `--db <path>` names another's database.{s}", .{
                options.db_path,
                why,
            });

            return 1;
        }

        fn namespace_known(namespace: []const u8) bool {
            @setEvalBranchQuota(100_000);

            std.debug.assert(namespace.len > 0);
            std.debug.assert(SDK.operations.len > 0);

            inline for (SDK.operations) |Operation| {
                if (std.mem.eql(u8, comptime sdk.operation.namespace(Operation.name), namespace)) {
                    return true;
                }
            }

            return false;
        }

        fn print_namespace_help(namespace: []const u8, out: *std.Io.Writer) Error!void {
            @setEvalBranchQuota(100_000);

            std.debug.assert(namespace.len > 0);
            std.debug.assert(SDK.operations.len > 0);

            out.print("Usage: publr {s} <verb> [--field value ...]\n", .{namespace}) catch
                return error.WriteFailed;

            inline for (SDK.namespaces) |documented| {
                if (std.mem.eql(u8, documented.name, namespace)) {
                    out.print("\n{s}\n\n{s}\n", .{ documented.summary, documented.details }) catch
                        return error.WriteFailed;
                }
            }

            write(out, "\nCommands:\n\n") catch return error.WriteFailed;

            inline for (SDK.operations) |Operation| {
                if (std.mem.eql(u8, comptime sdk.operation.namespace(Operation.name), namespace)) {
                    out.print("  {s} {s:<20} {s}\n", .{
                        namespace,
                        comptime sdk.operation.verb(Operation.name),
                        Operation.description,
                    }) catch return error.WriteFailed;
                }
            }

            const footer = "\nRun `publr {s} <verb> --help` for the fields of a command.\n";
            out.print(footer, .{namespace}) catch return error.WriteFailed;
        }

        fn invoke(
            ctx: *sdk.Ctx,
            comptime Operation: type,
            args: []const []const u8,
            out: *std.Io.Writer,
            invocation: Invocation,
        ) Error!u8 {
            if (comptime @hasDecl(Operation, "waited")) {
                const taken = waiting.take(ctx.arena, args) catch {
                    return fail(invocation, "--wait takes seconds, from 1 to 3600");
                };

                if (taken) |wait| {
                    return invoke_waiting(ctx, Operation, wait, out, invocation);
                }
            }

            var problem: Problem = .{};
            const parse_options: ParseOptions = .{
                .password_env = invocation.options.password_env,
            };
            const in = parse_in(Operation.In, ctx.arena, args, &problem, parse_options) catch {
                return failf(invocation, "{s} {s}: {s}; run \"publr {s} {s} --help\"", .{
                    comptime sdk.operation.namespace(Operation.name),
                    comptime sdk.operation.verb(Operation.name),
                    problem.text(),
                    comptime sdk.operation.namespace(Operation.name),
                    comptime sdk.operation.verb(Operation.name),
                });
            };

            if (comptime sdk.operation.deprecation(Operation) != null) {
                const text = comptime sdk.operation.deprecation_text(Operation);

                std.debug.print("publr: {s}\n", .{text});
            }

            // A query whose answer is a list of records: read a page at a time, however
            // many it matches, and written out as one answer.
            if (comptime std.mem.eql(u8, Operation.name, query_pages.Query.name)) {
                const paged = query_pages.print(ctx, in, out) catch |err| switch (err) {
                    error.WriteFailed => return error.WriteFailed,
                    else => |failed| return refused(invocation, ctx, Operation.name, failed),
                };

                if (paged) {
                    return 0;
                }
            }

            const result = SDK.dispatch(ctx, Operation, in) catch |err| {
                return refused(invocation, ctx, Operation.name, err);
            };

            try print_out(Operation.Out, result, out);

            // A list answered a page at a time: every page, one JSON value each, unless
            // the caller asked for one page with `--after`.
            if (comptime sdk.operation.lists.paged(Operation)) {
                if (in.after.len > 0) {
                    return 0;
                }

                var held: Held = .{
                    .outer = ctx.arena,
                };
                var next = try held.put(result.next);
                var pages: u32 = 1;

                while (next.len > 0 and pages < pages_max) : (pages += 1) {
                    // Each page in memory of its own, given back once it is written out.
                    var api: HostApi = .{
                        .inner = ctx,
                    };
                    var step = api.scope();
                    defer step.end();

                    var again = in;

                    again.after = next;

                    const page = SDK.dispatch(ctx, Operation, again) catch |err| {
                        return refused(invocation, ctx, Operation.name, err);
                    };

                    try print_out(Operation.Out, page, out);
                    next = try held.put(page.next);
                }
            }

            return 0;
        }

        /// `cli/wait.zig`: asked again until the answer is new, or the time is up.
        fn invoke_waiting(
            ctx: *sdk.Ctx,
            comptime Operation: type,
            wait: waiting.Taken,
            out: *std.Io.Writer,
            invocation: Invocation,
        ) Error!u8 {
            std.debug.assert(wait.seconds > 0 and wait.seconds <= waiting.seconds_max);

            var problem: Problem = .{};
            const in = parse_in(Operation.In, ctx.arena, wait.rest, &problem, .{}) catch {
                return failf(invocation, "{s}; run \"publr {s} {s} --help\"", .{
                    problem.text(),
                    comptime sdk.operation.namespace(Operation.name),
                    comptime sdk.operation.verb(Operation.name),
                });
            };
            const before = SDK.dispatch(ctx, Operation, in) catch |err| {
                return refused(invocation, ctx, Operation.name, err);
            };
            var waited_ms: u64 = 0;

            while (waited_ms < @as(u64, wait.seconds) * 1000) : (waited_ms += waiting.poll_ms) {
                invocation.io.sleep(.fromMilliseconds(waiting.poll_ms), .awake) catch break;

                const now = SDK.dispatch(ctx, Operation, in) catch |err| {
                    return refused(invocation, ctx, Operation.name, err);
                };

                if (Operation.waited(before, now)) {
                    try print_out(Operation.Out, now, out);
                    return 0;
                }
            }

            std.debug.print("publr: nothing new in {d} seconds\n", .{wait.seconds});
            try print_out(Operation.Out, before, out);

            return 0;
        }

        fn print_out(comptime Out: type, result: Out, out: *std.Io.Writer) Error!void {
            comptime std.debug.assert(@typeInfo(Out) == .@"struct");

            std.json.Stringify.value(result, .{
                .whitespace = .indent_2,
            }, out) catch
                return error.WriteFailed;
            out.writeByte('\n') catch return error.WriteFailed;
        }

        /// An operation an installed plugin brings: flags read by its manifest's field shapes.
        fn invoke_runtime(
            ctx: *sdk.Ctx,
            found: sdk.sandboxed_plugins.Operation,
            args: []const []const u8,
            out: *std.Io.Writer,
            invocation: Invocation,
        ) Error!u8 {
            const namespace = sdk.operation.namespace(found.name);
            const verb = sdk.operation.verb(found.name);

            std.debug.assert(found.name.len > 0);

            if (args.len == 1 and is_help_flag(args[0])) {
                try runtime_cli.print_help(found, out);
                return 0;
            }

            var problem: Problem = .{};
            const input = runtime_cli.parse(ctx.arena, found, args, .command, &problem) catch {
                return failf(invocation, "{s} {s}: {s}; run \"publr {s} {s} --help\"", .{
                    namespace, verb, problem.text(), namespace, verb,
                });
            };

            if (found.deprecated.len > 0) {
                std.debug.print("publr: {s}\n", .{found.deprecated});
            }

            const result = SDK.call_json(ctx, found.name, input) catch |err| {
                return refused(invocation, ctx, found.name, err);
            };

            try runtime_cli.print_json(ctx.arena, result, out);

            // A list answered a page at a time: every page, unless the caller named one.
            var held: Held = .{
                .outer = ctx.arena,
            };
            var next: ?[]const u8 = if (runtime_cli.next_of(ctx.arena, result)) |first|
                try held.put(first)
            else
                null;
            var pages: u32 = 1;

            while (next) |after| : (pages += 1) {
                if (pages == pages_max) {
                    break;
                }

                // Each page in memory of its own, given back once it is written out.
                var api: HostApi = .{
                    .inner = ctx,
                };
                var step = api.scope();
                defer step.end();

                const again = try runtime_cli.input_after(ctx.arena, input, after) orelse break;
                const page = SDK.call_json(ctx, found.name, again) catch |err| {
                    return refused(invocation, ctx, found.name, err);
                };

                try runtime_cli.print_json(ctx.arena, page, out);

                const more = runtime_cli.next_of(ctx.arena, page);

                next = if (more) |text| try held.put(text) else null;
            }

            return 0;
        }

        pub fn print_help(out: *std.Io.Writer) Error!void {
            @setEvalBranchQuota(100_000);

            comptime std.debug.assert(SDK.operations.len > 0);
            comptime std.debug.assert(help_header.len > 0);

            write(out, help_header) catch return error.WriteFailed;

            var previous_namespace: []const u8 = "";

            inline for (SDK.operations) |Operation| {
                const namespace = comptime sdk.operation.namespace(Operation.name);
                const verb = comptime sdk.operation.verb(Operation.name);

                if (!std.mem.eql(u8, namespace, previous_namespace)) {
                    if (previous_namespace.len != 0) {
                        write(out, "\n") catch return error.WriteFailed;
                    }

                    if (comptime SDK.namespace_of(namespace)) |documented| {
                        out.print("{s}: {s}\n\n", .{ namespace, documented.summary }) catch
                            return error.WriteFailed;
                    }

                    previous_namespace = namespace;
                }

                out.print("  {s} {s:<24} {s}\n", .{ namespace, verb, Operation.description }) catch
                    return error.WriteFailed;
            }

            write(out, help_footer) catch return error.WriteFailed;
        }
    };
}

const help_header =
    \\Usage: publr [--db <path>] [options] <namespace> <verb> [--field value ...]
    \\       publr project init --email <email> --display_name <name>   first run: the admin
    \\       publr serve [--port <n>]                            start the server
    \\       publr apps load                                     load the apps' changes
    \\       publr plugin prepare | check --file | sdk           a plugin built elsewhere
    \\       publr site export --to <dir> | import --from <dir>  the site's data, moved
    \\       publr db check                                      what an update would find
    \\       publr backups | restore <name>                      the backups before each update
    \\       publr relay --config <file>                         a relay for your OAuth apps
    \\
    \\Making, cloning, packing, deploying sites and building plugins is the `publr` command's:
    \\`brew install publr-org/tap/publr` or `curl -fsSL https://publr.dev/install.sh | sh`.
    \\
    \\An agent building on Publr: first `publr find "<what you want to do, in English>"`,
    \\the commands and guide entries for the task. The guide: `publr agents`.
    \\Every command with its flags, on one line each: `publr --commands`.
    \\
    \\Options:
    \\
    \\  --db <path>        Database file (default: data/publr.db); must come first
    \\  --as <user>        Run as this user (id or email)
    \\  --as-admin         Run as the local operator, unrestricted
    \\  --api <day>        Call each operation as it was on that day (YYYY-MM-DD)
    \\  --device <id>      Run as a device approved here, with its access and its name
    \\  --version          Print version and exit
    \\  -h, --help         Print this help; after a command, print its fields
    \\
    \\Commands:
    \\
    \\
;

const help_footer =
    \\
    \\Run `publr <namespace> --help` to list a namespace, `publr <namespace> <verb> --help`
    \\for the fields of a command. Installed plugins bring namespaces of their own, not listed
    \\here: `publr --as-admin plugin list` names them, then `publr <namespace> --help`.
    \\
;

pub const Problem = struct {
    buffer: [message_len_max]u8 = undefined,
    len: u32 = 0,

    pub fn set(problem: *Problem, comptime format: []const u8, args: anytype) void {
        const written = report.format_bounded(&problem.buffer, format, args);
        problem.len = @intCast(written.len);

        std.debug.assert(problem.len <= message_len_max);
        std.debug.assert(problem.len > 0);
    }

    /// A flag the command does not take, with the one meant (`cli/meant.zig`) and the ones
    /// it takes (`takes`, its input's fields); `--env` named where it goes, before the
    /// command. `args` is the command line, whose given flags are never the one meant.
    pub fn unknown_flag(
        problem: *Problem,
        flag: []const u8,
        takes: []const Taken,
        args: []const []const u8,
    ) void {
        std.debug.assert(std.mem.startsWith(u8, flag, "--"));
        std.debug.assert(takes.len <= sdk.operation.fields_max);

        if (std.mem.eql(u8, flag, "--env")) {
            problem.set("unknown flag \"--env\"; it goes before the command: " ++
                "publr --env <branch> <command>", .{});
            return;
        }

        if (takes.len == 0) {
            problem.set("unknown flag \"{s}\"; this command takes none", .{flag});
            return;
        }

        var list_buffer: [message_len_max]u8 = undefined;
        var list: std.Io.Writer = .fixed(&list_buffer);

        for (takes, 0..) |taken, index| {
            const separator = if (index == 0) "" else ", ";

            // Dropped error: a full buffer only cuts the list short; the message stands.
            list.print("{s}--{s}", .{ separator, taken.name }) catch break;
        }

        if (meant(flag[2..], takes, args)) |name| {
            problem.set("unknown flag \"{s}\"; use \"--{s}\" (this command takes {s})", .{
                flag,
                name,
                list.buffered(),
            });
            return;
        }

        problem.set("unknown flag \"{s}\"; this command takes {s}", .{ flag, list.buffered() });
    }

    /// A value a field does not take, with what it takes (`label`): the same words for a
    /// compiled-in operation and an installed plugin's.
    pub fn invalid_value(
        problem: *Problem,
        value: []const u8,
        field: []const u8,
        label: []const u8,
    ) void {
        std.debug.assert(field.len > 0);
        std.debug.assert(label.len > 0);

        problem.set("invalid value \"{s}\" for --{s} (expected {s})", .{ value, field, label });
    }

    pub fn text(problem: *const Problem) []const u8 {
        std.debug.assert(problem.len <= message_len_max);
        return problem.buffer[0..problem.len];
    }
};

/// The context a command's operation runs in, as `caller`, with what `options` carries:
/// what code that runs an operation as a device, without a command's words, starts from
/// (`server/remote.zig`).
pub fn context_of(
    database: *db.Db,
    io: std.Io,
    arena: std.mem.Allocator,
    auth: *AuthState,
    caller: sdk.Caller,
    options: Options,
) Error!sdk.Ctx {
    std.debug.assert(database.transaction_depth == 0);

    var ctx = sdk.Ctx.init(database, io, arena, auth, caller, .{
        .now_ms = options.now_ms,
    });

    if (caller == .system) {
        const holder = @import("../store/user_roles.zig").first_holder;

        ctx.operator = try holder(database, arena, model_role.admin) orelse "";
    }

    ctx.sandboxed_plugins = options.sandboxed_plugins;
    ctx.scratch_set_aside = options.scratch;
    ctx.calls_set_aside = options.call_scratch;
    ctx.plugins_set_aside = options.plugin_memory;
    ctx.plugin_states = options.plugin_states;
    ctx.definitions = options.definitions;
    ctx.files = options.files;
    ctx.apps = options.apps;
    ctx.agents = options.agents;
    ctx.live = options.live;
    ctx.updater = options.updater;
    ctx.opened_key = options.opened_key;
    ctx.translations = options.translations;
    ctx.test_clock = options.test_clock;

    return ctx;
}

fn fail(invocation: Invocation, message: []const u8) u8 {
    return fail_to(invocation.options.err, message);
}

/// `message` on `errors`, else on stderr; 2, the exit code of a command that could not run.
fn fail_to(errors: ?*std.Io.Writer, message: []const u8) u8 {
    std.debug.assert(message.len > 0);
    std.debug.assert(message.len <= message_len_max);

    if (errors) |err| {
        err.print("publr: {s}\n", .{message}) catch |print_err| {
            std.debug.print("publr: {t}\n", .{print_err});
        };
    } else {
        report.err("publr: {s}", .{message});
    }

    return 2;
}

fn failf(invocation: Invocation, comptime format: []const u8, args: anytype) u8 {
    return failf_to(invocation.options.err, format, args);
}

fn failf_to(errors: ?*std.Io.Writer, comptime format: []const u8, args: anytype) u8 {
    var buffer: [message_len_max]u8 = undefined;
    const message = report.format_bounded(&buffer, format, args);

    std.debug.assert(message.len > 0);
    std.debug.assert(message.len <= message_len_max);

    return fail_to(errors, message);
}

/// The call's refusal, then each problem with the input on a line of its own under it:
/// `  --name: A name is 1 to 80 characters.`
fn refused(invocation: Invocation, ctx: *const sdk.Ctx, name: []const u8, err: sdk.Error) u8 {
    std.debug.assert(name.len > 0);
    std.debug.assert(ctx.problems.len <= sdk.operation.problems_max);

    const namespace = sdk.operation.namespace(name);
    const verb = sdk.operation.verb(name);
    var buffer: [message_len_max]u8 = undefined;
    var message: std.Io.Writer = .fixed(&buffer);

    note_failure(invocation, ctx);

    message.print("{s} {s}: {s}", .{ namespace, verb, describe(err, ctx) }) catch {
        return failf(invocation, "{s} {s}: {s}", .{ namespace, verb, describe(err, ctx) });
    };

    if (err == error.Invalid) {
        for (ctx.problems) |problem| {
            message.print("\n  --{s}: {s}", .{ problem.field, problem.message }) catch break;
        }
    }

    return fail(invocation, message.buffered());
}

fn note_failure(invocation: Invocation, ctx: *const sdk.Ctx) void {
    std.debug.assert(ctx.now_ms >= 0);

    const failure = ctx.failure orelse return;
    const failed = invocation.options.failed orelse return;

    std.debug.assert(failure.name.len > 0);

    failed.* = failure.name;
}

fn describe(err: sdk.Error, ctx: *const sdk.Ctx) []const u8 {
    std.debug.assert(@errorName(err).len > 0);

    const caller = ctx.caller;

    const text: []const u8 = switch (err) {
        error.Denied => if (caller == .anonymous)
            "denied: a command run here acts as a visitor unless it says who it acts as; " ++
                "put --as-admin first to act as the site's operator " ++
                "(publr --as-admin <namespace> <verb>), or --as <email> for that account"
        else
            "denied for this caller",
        error.Invalid => "invalid input",
        error.NotFound => "not found",
        error.Conflict => "conflict: it already exists or was already done",
        error.Throttled => "too many calls or failed attempts; wait before trying again",
        error.Failed => if (ctx.failure) |failure| failure.message else "failed",
        error.Unavailable => "a service it needs is unavailable; nothing changed, try again",
        error.BadCredentials => "wrong email or password",
        error.InvalidationFailed => "dependency invalidation failed; write rolled back",
        error.OutOfMemory => "out of memory: Publr could not finish this call, and it is not " ++
            "yours to fix; report it with `publr report` (`publr report --help` says how)",
        error.Busy => "database is busy, try again",
        error.Constraint => "database constraint violated",
        error.ReadOnly => "database is read-only",
        error.Sqlite => "database error",
        error.Interrupted => "it asked for more work than a call may do; ask for less",
        error.TooBig => "the answer is too large; ask for less",
        error.NotYet => "internal error: a modifier's read escaped its batch",
    };

    std.debug.assert(text.len > 0);

    return text;
}

fn is_help_flag(flag: []const u8) bool {
    return std.mem.eql(u8, flag, "--help") or std.mem.eql(u8, flag, "-h");
}

fn write(out: *std.Io.Writer, text: []const u8) !void {
    try out.writeAll(text);
}

fn operation_name_args(args: []const []const u8) u32 {
    std.debug.assert(args.len > 0);
    std.debug.assert(args.len <= args_max);

    if (std.mem.indexOfScalar(u8, args[0], '.') != null) {
        return 1;
    }

    return 2;
}

fn operation_name(arena: std.mem.Allocator, args: []const []const u8) Error![]const u8 {
    std.debug.assert(args.len > 0);

    if (args[0].len == 0) {
        return error.UnknownOp;
    }

    if (operation_name_args(args) == 1) {
        return args[0];
    }

    if (args.len < 2) {
        return error.UnknownOp;
    }

    return std.fmt.allocPrint(arena, "{s}.{s}", .{ args[0], args[1] }) catch
        return error.OutOfMemory;
}

pub const ParseOptions = struct {
    /// A password read from the environment, used when no `--password` flag is given.
    password_env: ?[]const u8 = null,
};

/// A flag that is none of `In`'s own, taken as a dimension (`--language pl`) when `In` reads in
/// a combination: false when it does not, or the flag cannot name one. The operation checks
/// the name against the site's dimensions.
fn gathered(
    comptime In: type,
    arena: std.mem.Allocator,
    in: *In,
    seen: []bool,
    flag: []const u8,
    value: []const u8,
) Error!bool {
    std.debug.assert(seen.len == std.meta.fieldNames(In).len);

    const found = comptime sdk.dimension_input.field_of(In);

    if (found == null) {
        return false;
    }

    const target = comptime found.?;
    const name = arena.dupe(u8, flag) catch return error.OutOfMemory;

    std.mem.replaceScalar(u8, name, '-', '_');

    if (!@import("../model/dimension.zig").valid_name(name)) {
        return false;
    }

    inline for (comptime std.meta.fieldNames(In), 0..) |field_name, index| {
        if (comptime std.mem.eql(u8, field_name, target)) {
            const before: []const sdk.dimension_input.Pair = if (seen[index])
                @field(in.*, target).pairs
            else
                &.{};
            const pair: sdk.dimension_input.Pair = .{
                .dimension = name,
                .code = value,
            };
            const pairs = std.mem.concat(arena, sdk.dimension_input.Pair, &.{ before, &.{pair} });

            @field(in.*, target) = .{
                .pairs = pairs catch return error.OutOfMemory,
            };
            seen[index] = true;
        }
    }

    return true;
}

pub fn parse_in(
    comptime In: type,
    arena: std.mem.Allocator,
    args: []const []const u8,
    problem: *Problem,
    options: ParseOptions,
) Error!In {
    comptime std.debug.assert(std.meta.fieldNames(In).len <= sdk.operation.fields_max);

    if (args.len > args_max) {
        return error.Invalid;
    }

    var in: In = undefined;
    var seen: [std.meta.fieldNames(In).len]bool = @splat(false);
    var index: u32 = 0;

    while (index < args.len) {
        const flag = args[index];

        if (!std.mem.startsWith(u8, flag, "--")) {
            problem.set("unexpected argument \"{s}\"", .{flag});
            return error.UnknownFlag;
        }

        // A yes-or-no flag alone says yes: `--default`.
        const last = index + 1 == args.len;
        const alone = flag_is_bool(In, flag[2..]) and
            (last or std.mem.startsWith(u8, args[index + 1], "--"));

        if (last and !alone) {
            problem.set("flag \"{s}\" needs a value", .{flag});
            return error.MissingValue;
        }

        const value = if (alone) "true" else args[index + 1];
        var matched = false;

        index += if (alone) 1 else 2;

        inline for (
            comptime std.meta.fieldNames(In),
            comptime std.meta.fieldTypes(In),
            0..,
        ) |field_name, FieldType, field_index| {
            if (flag_names(flag[2..], field_name)) {
                const parsed = parse_value(FieldType, arena, value) catch {
                    if (misfit_of(FieldType, arena, value)) |why| {
                        problem.set("invalid --{s}: {s}", .{ field_name, why });
                        return error.Invalid;
                    }

                    problem.invalid_value(value, field_name, help.type_label(FieldType));
                    return error.Invalid;
                };

                // A list flag given again adds to the list (`--tags a --tags b`, and a
                // query's `tags=a&tags=b`), as a comma inside one value does.
                @field(in, field_name) = if (comptime !is_word_list(FieldType))
                    parsed
                else if (seen[field_index])
                    std.mem.concat(arena, std.meta.Child(FieldType), &.{
                        @field(in, field_name),
                        parsed,
                    }) catch return error.OutOfMemory
                else
                    parsed;
                seen[field_index] = true;
                matched = true;
            }
        }

        if (!matched and !try gathered(In, arena, &in, &seen, flag[2..], value)) {
            problem.unknown_flag(flag, comptime taken_by(In), args);
            return error.UnknownFlag;
        }
    }

    inline for (
        comptime std.meta.fieldNames(In),
        comptime std.meta.fieldTypes(In),
        @typeInfo(In).@"struct".field_attrs,
        0..,
    ) |field_name, FieldType, field_attrs, field_index| {
        if (!seen[field_index]) {
            const is_password = comptime std.mem.eql(u8, field_name, "password");
            const is_text = FieldType == []const u8 or FieldType == ?[]const u8;
            const from_env = is_password and is_text;
            if (from_env and options.password_env != null) {
                @field(in, field_name) = options.password_env.?;
            } else {
                const default = field_attrs.defaultValue(FieldType) orelse {
                    problem.set("missing required --{s} ({s}){s}", .{
                        field_name,
                        help.type_label(FieldType),
                        if (from_env) "; or set PUBLR_PASSWORD" else "",
                    });

                    return error.Invalid;
                };
                @field(in, field_name) = default;
            }
        }
    }

    return in;
}

/// The flags a command with that input takes: `In`'s fields.
fn taken_by(comptime In: type) []const Taken {
    comptime {
        const fields = @typeInfo(In).@"struct";
        const names = std.meta.fieldNames(In);
        const types = std.meta.fieldTypes(In);

        std.debug.assert(names.len <= sdk.operation.fields_max);

        var takes: [names.len]Taken = undefined;

        for (names, types, fields.field_attrs, 0..) |name, FieldType, field_attrs, index| {
            takes[index] = .{
                .name = name,
                .names_one = FieldType == []const u8 and
                    field_attrs.defaultValue(FieldType) == null,
            };
        }

        const done = takes;

        return &done;
    }
}

/// Whether `--flag` names the field: as written, or with `-` for each `_`
/// (`--user-has-role` for `user_has_role`).
pub fn flag_names(flag: []const u8, field: []const u8) bool {
    std.debug.assert(field.len > 0);

    if (flag.len != field.len) {
        return false;
    }

    for (flag, field) |given, wanted| {
        const same = given == wanted or (given == '-' and wanted == '_');

        if (!same) {
            return false;
        }
    }

    return true;
}

/// A list of texts or of a set's names, which one flag may give with commas between.
fn is_word_list(comptime Value: type) bool {
    comptime {
        std.debug.assert(@typeInfo(Value) != .@"fn");

        return switch (@typeInfo(Value)) {
            .pointer => |pointer| pointer.size == .slice and pointer.child != u8 and
                help.listable(pointer.child),
            else => false,
        };
    }
}

fn flag_is_bool(comptime In: type, flag: []const u8) bool {
    std.debug.assert(flag.len <= value_len_max);

    inline for (
        comptime std.meta.fieldNames(In),
        comptime std.meta.fieldTypes(In),
    ) |field_name, FieldType| {
        if (FieldType == bool and flag_names(flag, field_name)) {
            return true;
        }
    }

    return false;
}

/// A device approved here, as the caller: on this computer its id is enough, as `--as` is
/// for an account. What it is for is limits and a name in the log, not secrecy.
/// A `--device` as this site knows it: working, or why not.
const Device = union(enum) {
    working: sdk.Caller,
    /// None by that id on this site: devices are each site's own.
    missing,
    revoked,
    /// Its account is gone or deactivated.
    inactive,
    /// Its scope is not one this release reads.
    unreadable,
};

const no_device_prefix = "no working device";

fn no_device_reason(device: Device) []const u8 {
    std.debug.assert(device != .working);
    std.debug.assert(no_device_prefix.len > 0);

    return switch (device) {
        .missing => "this site has none by that id. A device belongs to the site that " ++
            "approved it: run the command in that site's folder (or with --db naming its " ++
            "database); `publr --as <you> device list` names this site's",
        .revoked => "it was revoked; sign in again for a new one (`publr login`)",
        .inactive => "the account it acts for is deactivated or gone",
        .unreadable => "its scope is not one this Publr knows",
        .working => unreachable,
    };
}

fn resolve_device(invocation: Invocation, id: []const u8) Error!Device {
    std.debug.assert(id.len <= value_len_max);
    std.debug.assert(invocation.db.transaction_depth == 0);

    if (id.len == 0) {
        return .missing;
    }

    const device_store = @import("../store/devices.zig");
    const user_store = @import("../store/users.zig");
    const device_model = @import("../model/device.zig");
    const device = try device_store.find(invocation.db, invocation.arena, id) orelse
        return .missing;
    const found = try user_store.find_by_id(invocation.db, invocation.arena, device.user_id);
    const credentials = found orelse return .inactive;

    if (device.revoked_at != null) {
        return .revoked;
    }

    if (!credentials.user.active) {
        return .inactive;
    }

    return .{
        .working = .{
            .token = .{
                .id = device.id,
                .user_id = device.user_id,
                .roles = credentials.user.roles,
                .scope = device_model.Scope.parse(device.scope) orelse return .unreadable,
                .name = device.name,
            },
        },
    };
}

fn resolve_user(invocation: Invocation, id_or_email: []const u8) Error!?sdk.Caller {
    std.debug.assert(id_or_email.len <= value_len_max);
    std.debug.assert(invocation.db.transaction_depth == 0);

    if (id_or_email.len == 0) {
        return null;
    }

    const user_module = @import("../store/users.zig");
    const id_len_max = @import("../model/account.zig").id_len_max;
    const emailed = std.mem.indexOfScalar(u8, id_or_email, '@') != null;
    const len_max = if (emailed) user_module.email_len_max else id_len_max;

    // No account is named by more than an email or an id holds.
    if (id_or_email.len > len_max) {
        return null;
    }

    const found = if (emailed) blk: {
        const email = user_module.normalize_email(invocation.arena, id_or_email) catch return null;

        if (email.len == 0 or email.len > user_module.email_len_max) {
            return null;
        }

        break :blk try user_module.find_by_email(invocation.db, invocation.arena, email);
    } else blk: {
        break :blk try user_module.find_by_id(invocation.db, invocation.arena, id_or_email);
    };

    const credentials = found orelse return null;

    return .{
        .user = .{
            .id = credentials.user.id,
            .roles = credentials.user.roles,
        },
    };
}

fn parse_value(comptime Value: type, arena: std.mem.Allocator, text: []const u8) Error!Value {
    if (text.len > value_len_max) {
        return error.Invalid;
    }

    return switch (@typeInfo(Value)) {
        .bool => if (std.mem.eql(
            u8,
            text,
            "true",
        )) true else if (std.mem.eql(
            u8,
            text,
            "false",
        )) false else error.Invalid,
        .int => std.fmt.parseInt(Value, text, 10) catch return error.Invalid,
        .float => blk: {
            const number = std.fmt.parseFloat(Value, text) catch return error.Invalid;
            break :blk if (std.math.isFinite(number)) number else error.Invalid;
        },
        .@"enum" => std.meta.stringToEnum(Value, text) orelse return error.Invalid,
        .optional => |optional| blk: {
            if (std.mem.eql(u8, text, "null")) {
                break :blk null;
            }

            break :blk try parse_value(optional.child, arena, text);
        },
        .pointer => |pointer| blk: {
            if (pointer.child == u8) {
                break :blk text;
            }

            if (comptime help.listable(pointer.child)) {
                break :blk try parse_list(pointer.child, arena, text);
            }

            break :blk try parse_json(Value, arena, text);
        },
        .@"struct" => blk: {
            if (comptime @hasDecl(Value, "reference")) {
                if (bare_id(text)) {
                    break :blk .{
                        .id = text,
                    };
                }
            }

            break :blk try parse_json(Value, arena, text);
        },
        .@"union" => try parse_json(Value, arena, text),
        else => @compileError("CLI cannot parse " ++ @typeName(Value)),
    };
}

/// A record named by its id as it is (`--variant 01a1…`, a form's field), not as JSON.
fn bare_id(text: []const u8) bool {
    std.debug.assert(text.len <= value_len_max);

    return text.len > 0 and text[0] != '"' and text[0] != '{';
}

fn parse_json(comptime Value: type, arena: std.mem.Allocator, text: []const u8) Error!Value {
    std.debug.assert(text.len <= value_len_max);

    // Bounded nesting: a value nested past what JSON is read at is refused, never written.
    return json_module.parse(Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Invalid,
    };
}

/// Where and why a JSON value given for a flag does not fit its type
/// (`fields[1].kind: not one of the values it takes`); null for a value that is not JSON.
fn misfit_of(comptime Value: type, arena: std.mem.Allocator, text: []const u8) ?[]const u8 {
    const Unwrapped = switch (@typeInfo(Value)) {
        .optional => |optional| optional.child,
        else => Value,
    };
    const json = text.len > 0 and text.len <= value_len_max and
        (text[0] == '{' or text[0] == '[');

    if (!json) {
        return null;
    }

    const read_as_json = switch (@typeInfo(Unwrapped)) {
        .@"struct", .@"union" => true,
        .pointer => |pointer| pointer.child != u8,
        else => false,
    };

    std.debug.assert(text.len <= value_len_max);

    return if (read_as_json) json_module.misfit(Unwrapped, arena, text, .{}) else null;
}

fn parse_list(
    comptime Value: type,
    arena: std.mem.Allocator,
    text: []const u8,
) Error![]const Value {
    if (text.len == 0) {
        return &.{};
    }

    // A JSON array, as `--commands` says lists are, and the only way to give a value with a
    // comma in it (an address); else values split at commas.
    if (text[0] == '[') {
        return parse_json([]const Value, arena, text);
    }

    const count = std.mem.count(u8, text, ",") + 1;
    var list = arena.alloc(Value, count) catch return error.OutOfMemory;
    var iterator = std.mem.splitScalar(u8, text, ',');
    var index: u32 = 0;

    while (iterator.next()) |part| : (index += 1) list[index] = try parse_value(Value, arena, part);

    std.debug.assert(index == count);

    return list;
}

test "parse_in takes a record by its bare id, or as JSON" {
    const Named = struct {
        title: []const u8,
    };
    const In = struct {
        variant: @import("../operations/record/typed.zig").Ref(Named, "variant"),
    };
    var problem: Problem = .{};
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bare = try parse_in(In, arena, &.{ "--variant", "01a1b2" }, &problem, .{});
    const quoted = try parse_in(In, arena, &.{ "--variant", "\"01a1b2\"" }, &problem, .{});

    try std.testing.expectEqualStrings("01a1b2", bare.variant.id);
    try std.testing.expectEqualStrings("01a1b2", quoted.variant.id);
    const empty = parse_in(In, arena, &.{ "--variant", "" }, &problem, .{});

    try std.testing.expectError(error.Invalid, empty);
}

test "parse_in keeps every value of a list flag given again" {
    const In = struct {
        tags: []const []const u8 = &.{},
        moods: []const enum { calm, loud } = &.{},
        note: []const u8 = "",
    };
    var problem: Problem = .{};
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const args = [_][]const u8{
        "--moods", "calm", "--tags", "a",  "--moods", "loud,calm",
        "--tags",  "b",    "--note", "no", "--note",  "yes",
    };

    const in = try parse_in(In, arena_state.allocator(), &args, &problem, .{});

    try std.testing.expectEqual(@as(usize, 2), in.tags.len);
    try std.testing.expectEqual(@as(usize, 3), in.moods.len);
    try std.testing.expectEqual(.calm, in.moods[0]);
    try std.testing.expectEqual(.loud, in.moods[1]);
    try std.testing.expectEqualStrings("yes", in.note);
}

test "parse_in fills fields from flags and applies defaults" {
    const In = struct {
        name: []const u8,
        times: u32 = 1,
        tags: []const []const u8 = &.{},
        loud: bool = false,
    };
    var buffer: [4096]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);

    const arena = fixed.allocator();
    var problem: Problem = .{};
    const args = [_][]const u8{ "--name", "zig", "--tags", "a,b", "--loud", "true" };
    const in = try parse_in(In, arena, &args, &problem, .{});

    try std.testing.expectEqualStrings("zig", in.name);
    try std.testing.expectEqual(@as(u32, 1), in.times);
    try std.testing.expectEqual(@as(u32, 2), @as(u32, @intCast(in.tags.len)));
    try std.testing.expect(in.loud);

    const repeated = [_][]const u8{ "--name", "zig", "--tags", "a", "--tags", "b,c" };
    const again = try parse_in(In, arena, &repeated, &problem, .{});

    try std.testing.expectEqual(@as(u32, 3), @as(u32, @intCast(again.tags.len)));
    try std.testing.expectEqualStrings("c", again.tags[2]);

    // A yes-or-no flag alone says yes; a name's `_` may be written `-`.
    const alone = [_][]const u8{ "--loud", "--name", "zig" };

    try std.testing.expect((try parse_in(In, arena, &alone, &problem, .{})).loud);
    const last = [_][]const u8{ "--name", "zig", "--loud" };

    try std.testing.expect((try parse_in(In, arena, &last, &problem, .{})).loud);

    const Hyphened = struct {
        user_has_role: []const []const u8 = &.{},
    };
    const roles = try parse_in(Hyphened, arena, &.{ "--user-has-role", "a,b" }, &problem, .{});

    try std.testing.expectEqual(2, roles.user_has_role.len);

    // A JSON array keeps a comma inside a value.
    const as_json = [_][]const u8{ "--name", "zig", "--tags", "[\"a,b\",\"c\"]" };
    const listed = try parse_in(In, arena, &as_json, &problem, .{});

    try std.testing.expectEqual(@as(u32, 2), @as(u32, @intCast(listed.tags.len)));
    try std.testing.expectEqualStrings("a,b", listed.tags[0]);

    try std.testing.expectError(error.Invalid, parse_in(In, arena, &.{}, &problem, .{}));
    try std.testing.expectEqualStrings("missing required --name (text)", problem.text());
    const nope = [_][]const u8{ "--nope", "1" };
    try std.testing.expectError(error.UnknownFlag, parse_in(In, arena, &nope, &problem, .{}));
    try std.testing.expectEqualStrings("unknown flag \"--nope\"; this command takes " ++
        "--name, --times, --tags, --loud", problem.text());

    // A flag close to one it takes is told which, and nothing runs.
    const near = [_][]const u8{ "--name", "zig", "--tag", "a" };
    try std.testing.expectError(error.UnknownFlag, parse_in(In, arena, &near, &problem, .{}));
    try std.testing.expectEqualStrings("unknown flag \"--tag\"; use \"--tags\" (this command " ++
        "takes --name, --times, --tags, --loud)", problem.text());
    const missing_value = parse_in(In, arena, &.{"--name"}, &problem, .{});
    const bad_int = parse_in(In, arena, &.{ "--times", "x" }, &problem, .{});
    try std.testing.expectError(error.MissingValue, missing_value);
    try std.testing.expectError(error.Invalid, bad_int);
    const invalid = "invalid value \"x\" for --times (expected integer)";
    try std.testing.expectEqualStrings(invalid, problem.text());
}

test "an unknown flag of a real command names the one meant" {
    const content_type = @import("../operations/content_type.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: Problem = .{};
    const args = [_][]const u8{ "--name", "post" };
    const get = parse_in(content_type.Get.In, arena, &args, &problem, .{});

    try std.testing.expectError(error.UnknownFlag, get);
    try std.testing.expectEqualStrings("unknown flag \"--name\"; use \"--type\" (this command " ++
        "takes --type)", problem.text());

    const add = parse_in(content_type.AddField.In, arena, &args, &problem, .{});

    try std.testing.expectError(error.UnknownFlag, add);
    try std.testing.expect(std.mem.indexOf(u8, problem.text(), "; use \"--type\" (") != null);
}

test "parse_in says where a JSON value does not fit, and why" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Field = struct {
        name: []const u8,
        kind: enum { string, money },
    };
    const In = struct {
        definition: struct {
            handle: []const u8,
            fields: []const Field,
        },
    };
    var problem: Problem = .{};
    const text = "{\"handle\":\"a\",\"fields\":[{\"name\":\"t\",\"kind\":\"strin\"}]}";
    const misfit = parse_in(In, arena, &.{ "--definition", text }, &problem, .{});

    try std.testing.expectError(error.Invalid, misfit);
    try std.testing.expectEqualStrings(
        "invalid --definition: fields[0].kind: not one of the values it takes",
        problem.text(),
    );
}

test "a JSON flag nested past what JSON is read at is refused, never written" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: Problem = .{};
    const In = struct {
        document: sdk.operation.Json = .example_of("{}"),
        tags: []const []const u8 = &.{},
    };
    const depth = json_module.depth_max + 1;
    const deep = &@as([depth]u8, @splat('[')) ++ &@as([depth]u8, @splat(']'));
    const shallow = "[[[]]]";

    for ([_][]const u8{ "--document", "--tags" }) |flag| {
        const given = [_][]const u8{ flag, deep };

        try std.testing.expectError(error.Invalid, parse_in(In, arena, &given, &problem, .{}));
    }

    const kept = try parse_in(In, arena, &.{ "--document", shallow }, &problem, .{});

    try std.testing.expectEqualStrings(shallow, (try kept.document.to_text(arena)));
}

test "run: --help lists operations, unknown operation, --as sets the caller, output is JSON" {
    const heartbeat = @import("../operations/heartbeat.zig");
    const SDK = sdk.SDK(.{
        .operations = &heartbeat.operations,
    });
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var out_buffer: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buffer);
    const connection = &harness.fixture.connection;
    const io = std.testing.io;
    const fixed = harness.fixed.allocator();
    const Command = CLI(SDK);

    var err_buffer: [512]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buffer);
    const with_err: Options = .{
        .err = &err,
    };
    const nope = [_][]const u8{ "nope", "verb" };
    const unknown = try Command.run(connection, io, fixed, &harness.auth, &nope, &out, with_err);
    try std.testing.expectEqual(@as(u8, 2), unknown);
    const message = err.buffered();
    try std.testing.expect(std.mem.indexOf(u8, message, "unknown command \"nope.verb\"") != null);

    const user_module = @import("../store/users.zig");
    const arena = harness.fixed.allocator();
    const user_id = try user_module.insert(&harness.fixture.connection, std.testing.io, arena, .{
        .email = "ed@example.com",
        .display_name = "Ed",
        .password_hash = "$argon2id$x",
        .roles = &.{"editor"},
        .now_ms = 0,
    });
    const args = [_][]const u8{ "--as", "ed@example.com", "heartbeat", "check", "--echo", "x" };
    const status = try Command.run(connection, io, fixed, &harness.auth, &args, &out, .{});
    try std.testing.expectEqual(@as(u8, 0), status);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), user_id) != null);

    err = .fixed(&err_buffer);
    const ghost = [_][]const u8{ "--as", "ghost", "heartbeat", "check" };
    const auth = &harness.auth;
    const unknown_user = try Command.run(connection, io, fixed, auth, &ghost, &out, with_err);
    try std.testing.expectEqual(@as(u8, 2), unknown_user);
    try std.testing.expect(std.mem.indexOf(u8, err.buffered(), "unknown user \"ghost\"") != null);

    out = .fixed(&out_buffer);
    const listed = try Command.run(connection, io, fixed, &harness.auth, &.{"--help"}, &out, .{});
    try std.testing.expectEqual(@as(u8, 0), listed);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "Usage: publr") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "heartbeat check") != null);

    out = .fixed(&out_buffer);
    const asked = [_][]const u8{ "heartbeat", "check", "--help" };
    const command_help = try Command.run(connection, io, fixed, &harness.auth, &asked, &out, .{});
    try std.testing.expectEqual(@as(u8, 0), command_help);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "--echo") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "optional") != null);
}

test "malformed CLI scalars and oversized input are validation errors" {
    const arena = std.testing.allocator;
    var problem: Problem = .{};
    const In = struct {
        flag: bool = false,
        number: f64 = 0,
        text: []const u8 = "",
    };

    for ([_][]const u8{ "yes", "1", "FALSE", "" }) |value| {
        try std.testing.expectError(
            error.Invalid,
            parse_in(
                In,
                arena,
                &.{
                    "--flag",
                    value,
                },
                &problem,
                .{},
            ),
        );
    }

    for ([_][]const u8{ "nan", "inf", "-inf", "1e999" }) |value| {
        try std.testing.expectError(
            error.Invalid,
            parse_in(
                In,
                arena,
                &.{
                    "--number",
                    value,
                },
                &problem,
                .{},
            ),
        );
    }

    const long = &@as([value_len_max + 1]u8, @splat('x'));
    try std.testing.expectError(
        error.Invalid,
        parse_in(
            In,
            arena,
            &.{
                "--text",
                long,
            },
            &problem,
            .{},
        ),
    );
    const many = @as([args_max + 1][]const u8, @splat("--flag"));
    try std.testing.expectError(error.Invalid, parse_in(In, arena, &many, &problem, .{}));
    const valid = try parse_in(
        In,
        arena,
        &.{
            "--flag",
            "false",
            "--number",
            "1.5",
        },
        &problem,
        .{},
    );
    try std.testing.expect(!valid.flag);
    try std.testing.expectEqual(@as(f64, 1.5), valid.number);
}

test "empty commands, oversized caller names and a full init alias fail gracefully" {
    const heartbeat = @import("../operations/heartbeat.zig");
    const Command = CLI(sdk.SDK(.{
        .operations = &heartbeat.operations,
    }));
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();
    var output_buffer: [4096]u8 = undefined;
    var error_buffer: [4096]u8 = undefined;
    var output: std.Io.Writer = .fixed(&output_buffer);
    var errors: std.Io.Writer = .fixed(&error_buffer);
    const connection = &harness.fixture.connection;
    const io = std.testing.io;
    const fixed = harness.fixed.allocator();
    const options: Options = .{
        .err = &errors,
    };
    const empty = try Command.run(connection, io, fixed, &harness.auth, &.{""}, &output, options);
    try std.testing.expectEqual(@as(u8, 2), empty);
    const long = &@as([value_len_max + 1]u8, @splat('x'));
    const too_long = [_][]const u8{ "--as", long };
    const auth = &harness.auth;
    const long_as = try Command.run(connection, io, fixed, auth, &too_long, &output, options);
    try std.testing.expectEqual(@as(u8, 2), long_as);
}

test "words that cannot name an operation are unknown commands, never a crash" {
    const heartbeat = @import("../operations/heartbeat.zig");
    const Command = CLI(sdk.SDK(.{
        .operations = &heartbeat.operations,
    }));
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();
    var output_buffer: [4096]u8 = undefined;
    var error_buffer: [4096]u8 = undefined;
    var output: std.Io.Writer = .fixed(&output_buffer);
    var errors: std.Io.Writer = .fixed(&error_buffer);
    const options: Options = .{
        .err = &errors,
    };
    const sentence = "A sentence where a verb goes, longer than any operation's name may be, " ++
        "with spaces and commas in it";
    const asked = [_][]const []const u8{
        &.{ "report", sentence },
        &.{".x"},
        &.{"heartbeat."},
        &.{ "heartbeat", "" },
        &.{"a..b"},
        &.{ "--api", "2026-01-01", "nope", sentence },
    };

    for (asked) |args| {
        errors.end = 0;

        const code = try Command.run(
            &harness.fixture.connection,
            std.testing.io,
            harness.fixed.allocator(),
            &harness.auth,
            args,
            &output,
            options,
        );

        try std.testing.expectEqual(@as(u8, 2), code);
        try std.testing.expect(std.mem.indexOf(u8, errors.buffered(), "unknown command") != null);
    }

    try std.testing.expect(std.mem.indexOf(u8, error_buffer[0..], "publr") != null);
}

test "the binary's own help answers without the site; anything else needs it" {
    const heartbeat = @import("../operations/heartbeat.zig");
    const Command = CLI(sdk.SDK(.{
        .operations = &heartbeat.operations,
    }));
    var output_buffer: [16 << 10]u8 = undefined;
    var output: std.Io.Writer = .fixed(&output_buffer);

    try std.testing.expectEqual(
        @as(?u8, 0),
        try Command.own_help(&.{ "--as-admin", "heartbeat", "check", "--help" }, &output),
    );
    try std.testing.expect(std.mem.indexOf(u8, output.buffered(), "Usage:") != null);
    try std.testing.expectEqual(@as(?u8, 0), try Command.own_help(&.{"--help"}, &output));
    try std.testing.expectEqual(null, try Command.own_help(&.{ "heartbeat", "check" }, &output));
    // An installed plugin's command: only its site knows it.
    try std.testing.expectEqual(null, try Command.own_help(&.{ "shelf", "stock", "-h" }, &output));
}

test "find is known in any words in front, and no other command is it" {
    const heartbeat = @import("../operations/heartbeat.zig");
    const Command = CLI(sdk.SDK(.{
        .operations = &heartbeat.operations,
    }));
    const asked = Command.asked_to_find(&.{ "--device", "d1", "find", "keep a key" }).?;

    try std.testing.expectEqual(@as(usize, 1), asked.len);
    try std.testing.expectEqualStrings("keep a key", asked[0]);
    try std.testing.expectEqual(@as(usize, 0), Command.asked_to_find(&.{"find"}).?.len);
    try std.testing.expect(Command.asked_to_find(&.{ "record", "find" }) == null);
    try std.testing.expect(Command.asked_to_find(&.{"--as-admin"}) == null);
}

test "without a site: docs answer, a write makes one, anything else is refused" {
    const heartbeat = @import("../operations/heartbeat.zig");
    const Command = CLI(sdk.SDK(.{
        .operations = &heartbeat.operations,
    }));
    var output_buffer: [16 << 10]u8 = undefined;
    var output: std.Io.Writer = .fixed(&output_buffer);
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var error_buffer: [4096]u8 = undefined;
    var errors: std.Io.Writer = .fixed(&error_buffer);
    const refusals: NoSiteOptions = .{
        .err = &errors,
    };

    try std.testing.expectEqual(
        @as(?u8, 0),
        try Command.without_site(arena, &.{ "heartbeat", "check", "--help" }, &output, refusals),
    );
    try std.testing.expectEqual(
        @as(?u8, 0),
        try Command.without_site(arena, &.{"--commands"}, &output, refusals),
    );
    try std.testing.expectEqual(
        @as(?u8, 1),
        try Command.without_site(arena, &.{ "heartbeat", "check" }, &output, refusals),
    );
    try std.testing.expectEqual(
        @as(?u8, 2),
        try Command.without_site(arena, &.{ "nope", "verb" }, &output, refusals),
    );
    try std.testing.expectEqual(
        @as(?u8, 2),
        try Command.without_site(arena, &.{ "report", "a sentence" }, &output, refusals),
    );
}

test {
    _ = waiting;
    _ = agent_help;
    _ = find;
    _ = command_words;
    _ = @import("cli/meant.zig");
    _ = @import("../publr/hint.zig");
}
