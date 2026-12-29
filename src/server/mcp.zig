//! `/mcp`: this Publr for MCP clients (Streamable HTTP, JSON answers, no streams), signed in
//! as a device through OAuth (`oauth.zig`). Three tools: `guide`, how to build on Publr;
//! `setup`, how to work with the CLI on this computer when the site is on it; and `run`, a
//! command's words run here as the device, as `/api/cli` runs them.

const std = @import("std");
const http = @import("../lib/http.zig");
const sdk = @import("../sdk.zig");
const version = @import("../publr/version.zig").version;
const registry = @import("registry.zig");
const identity_module = @import("../adapters/rest/identity.zig");
const hosts = @import("hosts.zig");
const remote = @import("remote.zig");
const json_module = @import("../lib/json.zig");
const oauth = @import("oauth.zig");
const agents = @import("agents.zig");
const mcp_approve = @import("mcp_approve.zig");
const asked_again = @import("asked_again.zig");
const answer_file = @import("answer_file.zig");
const copy_run = @import("copy_run.zig");
const store = @import("../store.zig");
const Project = @import("project.zig").Project;

const Request = http.Request;
const Response = http.Response;
const Context = http.Context;
const Value = std.json.Value;

pub const route = oauth.mcp_path;
pub const protocol_version = "2025-06-18";
pub const args_max: u32 = 64;
pub const body_bytes_max: u32 = 1 << 20;

pub const instructions =
    \\This server is one Publr site, the one its person approved. Call `setup` first: it says
    \\what this device may do and how to work. If the site is on this computer, you edit its
    \\files with your own tools and run the publr CLI in its folder. Otherwise run publr
    \\commands with the `run` tool, as words: ["record", "list", "--type", "post"]. Read
    \\`guide` before building anything. Whenever you work in a branch, end your reply to your
    \\person with its merge link, the `merge` address that making it answered.
;

const preamble =
    \\# You are connected to the Publr site at {s}
    \\
    \\The guide below is written for someone running `publr` in a site's folder. Call
    \\`setup`: when this site is on this computer it says where its folder is, and you work
    \\there with your own file tools and the CLI, never `run`, in place of `--as-admin` the
    \\`--device` it gives you. When it is not, every `publr <words>` in the guide is the
    \\`run` tool with those words, without `publr` (`publr content_type list` is `run` with
    \\["content_type", "list"]); `--as` and `--as-admin` do not apply, you act as the person
    \\who connected you. Pages and other app files are then `apps files`,
    \\`apps read --path <path>` and `apps write --path <path> --content <text>`.
    \\
    \\
;

pub const run_schema =
    \\{"type":"object","properties":{"args":{"type":"array","items":{"type":"string"},
    \\"description":"The command's words, as after `publr`: [\"record\", \"list\"]"}},
    \\"required":["args"]}
;
const empty_schema =
    \\{"type":"object","properties":{}}
;

/// `POST /mcp`: one JSON-RPC message from a client signed in as a device.
pub fn handle(request: *Request, response: *Response, ctx: *Context) http.Error!void {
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
        return unauthorized(project, request, response, ctx.arena);
    }

    if (request.body.len > body_bytes_max) {
        return response.json(.payload_too_large, .{
            .@"error" = "too_large",
        });
    }

    const message = message_of(ctx.arena, request.body) orelse {
        return rpc_error(response, .null, -32700, "Parse error");
    };

    if (message != .object) {
        return rpc_error(response, .null, -32600, "Invalid request");
    }

    const method = string_of(message, "method") orelse "";
    // A notification: nothing to answer.
    const id = message.object.get("id") orelse return response.text(.accepted, "");

    if (eql(method, "initialize")) {
        return result(response, id, .{
            .protocolVersion = protocol_version,
            .capabilities = .{
                .tools = .{
                    .listChanged = false,
                },
            },
            .serverInfo = .{
                .name = "publr",
                .version = version,
            },
            .instructions = instructions,
        });
    }

    if (eql(method, "ping")) {
        return result(response, id, .{});
    }

    if (eql(method, "tools/list")) {
        return tools(response, ctx.arena, id);
    }

    if (eql(method, "tools/call") and tool_of(message, "approve")) {
        const env = argument_of(message, "env");

        const asked = try mcp_approve.ask(project, request, ctx, id, identity.caller.token, env);

        if (asked != .none) {
            return;
        }

        const text = try unasked(project, request, ctx.arena, identity.caller, env);

        return text_result(response, id, text, false);
    }

    if (eql(method, "tools/call")) {
        return call(project, request, response, ctx, .{
            .id = id,
            .message = message,
            .device = identity.caller,
        });
    }

    return rpc_error(response, id, -32601, "Method not found");
}

/// `GET /mcp`: no stream to open; everything is answered as it is asked.
pub fn refuse_stream(request: *Request, response: *Response, ctx: *Context) http.Error!void {
    std.debug.assert(ctx.user_data != null);
    std.debug.assert(request.path().len > 0);

    try response.set_header("Allow", "POST");
    try response.text(.method_not_allowed, "Use POST\n");
}

/// Whether the call is to the tool named `name`.
fn tool_of(message: Value, name: []const u8) bool {
    std.debug.assert(message == .object);
    std.debug.assert(name.len > 0);

    const params = message.object.get("params") orelse return false;

    return params == .object and eql(string_of(params, "name") orelse "", name);
}

/// A tool call's text argument `name`, empty when it has none.
fn argument_of(message: Value, name: []const u8) []const u8 {
    std.debug.assert(message == .object);
    std.debug.assert(name.len > 0);

    const params = message.object.get("params") orelse return "";

    if (params != .object) {
        return "";
    }

    const arguments = params.object.get("arguments") orelse return "";

    return if (arguments == .object) string_of(arguments, name) orelse "" else "";
}

/// `approve` when Publr cannot ask here: nothing waits, or the client takes no stream.
fn unasked(
    project: *const Project,
    request: *const Request,
    arena: std.mem.Allocator,
    device: sdk.Caller,
    env: []const u8,
) http.Error![]const u8 {
    std.debug.assert(device == .token);
    std.debug.assert(project.base.len == 0 or project.base[0] == '/');

    if (env.len > 0) {
        return std.fmt.allocPrint(arena, "Nothing waits for your person in the branch {s}.", .{
            env,
        });
    }

    const reading = identity_module.context(project, arena, device);
    // Dropped error: said as nothing waiting; the agent asks again.
    const found = store.approvals.waiting_of_device(reading.db, arena, device.token.id) catch null;
    const waiting = found orelse return "Nothing waits for your person's approval.";
    const page = try mcp_approve.page_of(project, request, arena, waiting, "");

    return std.fmt.allocPrint(arena, "Open {s} in your person's browser (run `open` with it) " ++
        "and ask them to allow or deny each there. Call `approve` again to wait for their " ++
        "decision.", .{page});
}

fn unauthorized(
    project: *const Project,
    request: *const Request,
    response: *Response,
    arena: std.mem.Allocator,
) http.Error!void {
    std.debug.assert(request.path().len > 0);

    const base = try oauth.base_of(project, request, arena);
    const challenge = try std.fmt.allocPrint(
        arena,
        "Bearer resource_metadata=\"{s}{s}\"",
        .{ base, oauth.resource_route },
    );

    try response.set_header("WWW-Authenticate", challenge);
    try response.json(.unauthorized, .{
        .@"error" = "invalid_token",
    });
}

fn tools(response: *Response, arena: std.mem.Allocator, id: Value) http.Error!void {
    std.debug.assert(run_schema.len > 0);

    const run_input = std.json.parseFromSliceLeaky(Value, arena, run_schema, .{}) catch {
        return error.OutOfMemory;
    };
    const empty_input = std.json.parseFromSliceLeaky(Value, arena, empty_schema, .{}) catch {
        return error.OutOfMemory;
    };
    const approve_input = std.json.parseFromSliceLeaky(
        Value,
        arena,
        mcp_approve.input_schema,
        .{},
    ) catch return error.OutOfMemory;

    try result(response, id, .{
        .tools = .{
            .{
                .name = "setup",
                .description = "Whether this site is on this computer, and if so how to work " ++
                    "with its publr CLI in its folder. Call it first.",
                .inputSchema = empty_input,
            },
            .{
                .name = "guide",
                .description = "How to build on Publr: read it before anything else.",
                .inputSchema = empty_input,
            },
            .{
                .name = "approve",
                .description = mcp_approve.description,
                .inputSchema = approve_input,
            },
            .{
                .name = "run",
                .description = "Run a publr command on the site, as its words without " ++
                    "`publr`. Start with [\"--help\"]; every namespace and command takes --help.",
                .inputSchema = run_input,
            },
        },
    });
}

const Call = struct {
    id: Value,
    message: Value,
    device: sdk.Caller,
};

fn call(
    project: *const Project,
    request: *const Request,
    response: *Response,
    ctx: *Context,
    asked: Call,
) http.Error!void {
    std.debug.assert(asked.device == .token);

    const arena = ctx.arena;

    const params = asked.message.object.get("params") orelse {
        return rpc_error(response, asked.id, -32602, "No params");
    };
    const tool = if (params == .object) string_of(params, "name") orelse "" else "";

    if (eql(tool, "guide")) {
        const base = try oauth.base_of(project, request, arena);
        const text = try std.fmt.allocPrint(arena, preamble ++ "{s}", .{ base, agents.guide });

        return text_result(response, asked.id, text, false);
    }

    if (eql(tool, "setup")) {
        const text = try setup_of(project, request, arena, asked.device.token);

        return text_result(response, asked.id, text, false);
    }

    if (!eql(tool, "run")) {
        return rpc_error(response, asked.id, -32602, "Unknown tool");
    }

    const args = try args_of(arena, params) orelse {
        return text_result(response, asked.id, "`args` must be a list of words, at most 64", true);
    };
    return run(project, response, ctx, asked, args);
}

/// `run`: the command's words run as the device, its output written into the answer's file
/// as it comes (`answer_file.zig`), the JSON-RPC answer around it, so an answer of any size
/// leaves the request's memory alone; in memory where no file can be made. One in another
/// copy runs as a process the server never waits for (`copy_run.zig`): the request comes
/// back here with it once it has ended.
fn run(
    project: *const Project,
    response: *Response,
    ctx: *Context,
    asked: Call,
    args: []const []const u8,
) http.Error!void {
    std.debug.assert(asked.device == .token);
    std.debug.assert(args.len > 0);

    if (ctx.worked()) |work| {
        if (copy_run.of(work)) |ran| {
            return send_ran(ran, response, asked.id);
        }
    }

    const arena = ctx.arena;
    var file: answer_file.AnswerFile = undefined;
    // JSON at the edge: the JSON-RPC answer up to its text.
    const id = try std.json.Stringify.valueAlloc(arena, asked.id, .{});
    const head = try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{s}," ++
        "\"result\":{{\"content\":[{{\"type\":\"text\",\"text\":\"", .{id});
    const target = try remote.target_of(project, arena, asked.device, args);

    if (target == .copy) {
        switch (try copy_run.start(ctx, project, target.copy, head)) {
            .started => return,
            .busy => return rpc_error(response, asked.id, -32603, "Too many commands are " ++
                "running in copies at once; ask again"),
            .failed => return text_result(response, asked.id, "The copy could not be " ++
                "reached", true),
            .unwatched => {},
        }
    }

    const filed = project.db_path.len > 0 and
        try file.open(project.io, arena, project.db_path, head);
    const to = if (filed) file.text() else null;
    const answer = try remote.run_target_to(project, arena, asked.device, target, to);

    // Not ready yet (a copy being made): run again in a moment, the answer the real one.
    if (try asked_again.waits(ctx, answer.failure)) {
        if (filed) file.discard();
        return;
    }

    if (filed) {
        return send_filed(&file, response, asked.id, answer);
    }

    const text = try std.fmt.allocPrint(arena, "{s}{s}", .{ answer.out, answer.err });

    try text_result(response, asked.id, text, answer.code != 0);
}

/// A command in a copy ended: its errors after the output its file holds, then the end of
/// the answer.
fn send_ran(ran: *copy_run.Run, response: *Response, id: Value) http.Error!void {
    std.debug.assert(ran.code <= 255);
    std.debug.assert(response.file == null);

    const err = try ran.errors();
    const failed = ran.code != 0;

    if (!ran.filed) {
        const text = try std.fmt.allocPrint(response.arena, "{s}{s}", .{ ran.out(), err });

        return text_result(response, id, text, failed);
    }

    // Dropped error: the disk refusing is said as the answer not going out, below.
    ran.text().writeAll(err) catch {
        ran.written = false;
    };

    const tail = if (failed) "}],\"isError\":true}}" else "}],\"isError\":false}}";

    if (try ran.send(response, tail)) {
        return;
    }

    return rpc_error(response, id, -32603, "The answer could not be written out; ask again");
}

/// The text's rest (a copy's output, which came in memory, then the errors) and the end of
/// the answer after it.
fn send_filed(
    file: *answer_file.AnswerFile,
    response: *Response,
    id: Value,
    answer: remote.Answer,
) http.Error!void {
    std.debug.assert(response.file == null);
    std.debug.assert(answer.code <= 255);

    const text = file.text();
    const tail = if (answer.code != 0) "}],\"isError\":true}}" else "}],\"isError\":false}}";
    // Dropped error: the disk refusing is said as the answer not going out, below.
    const written = if (text.writeAll(answer.out)) |_| true else |_| false;
    const all = written and if (text.writeAll(answer.err)) |_| true else |_| false;

    if (!all) {
        file.discard();
    } else if (try file.send(response, tail)) {
        return;
    }

    return rpc_error(response, id, -32603, "The answer could not be written out; ask again");
}

/// What this device may do here and how to work: on this computer, with the folder `serve`
/// runs in and no host running it, in that folder with its binary as the device; anywhere
/// else with `run`.
fn setup_of(
    project: *const Project,
    request: *const Request,
    arena: std.mem.Allocator,
    device: sdk.Caller.Token,
) http.Error![]const u8 {
    std.debug.assert(project.folder.len == 0 or project.binary.len > 0);
    std.debug.assert(device.id.len > 0);

    const host = request.header("host") orelse "";
    const here = !registry.hosted and project.folder.len > 0 and
        hosts.host_on_this_machine(host);
    const on_copies = device.scope == .write and registry.copies_list != null;

    if (!here) {
        return setup_elsewhere(device.scope, on_copies);
    }

    const site = if (project.site_origin.len > 0)
        project.site_origin
    else
        try oauth.base_of(project, request, arena);
    const as_device = try std.fmt.allocPrint(arena, "{s} --device {s}", .{
        project.binary,
        device.id,
    });

    if (device.scope == .read) {
        return std.fmt.allocPrint(arena,
            \\This site is on this computer, in {s}. This device may only read: change nothing.
            \\
            \\- Read its files with your own file tools: apps/<app>/ and plugins/<name>/.
            \\- Content and settings are in the database: `{s} <command>` in that folder
            \\  (`{s} --help` lists them). Never `--as-admin`.
            \\- The site is at {s}.
        , .{ project.folder, as_device, as_device, site }) catch error.OutOfMemory;
    }

    if (on_copies) {
        return std.fmt.allocPrint(arena,
            \\This site is on this computer, in {s}. This device works on copies of it: never
            \\change the files in that folder, and never use `--as-admin`. For each task, there:
            \\
            \\1. `{s} branch create --name "<the task>"`. It answers the branch's `name`,
            \\   `address` and `review`.
            \\2. `{s} branch locate --name <name>` answers its `folder`. Read and edit
            \\   the files there as in any codebase, with your own file tools: apps/<app>/
            \\   (pages, layouts, components, public/) and plugins/<name>/. Its server watches
            \\   apps/: a saved file is live on the branch within half a second.
            \\3. Content, content types and settings: `{s} --env <name> --device {s} <command>`
            \\   from this site's folder. `{s} --help` lists the commands.
            \\4. Always end your reply with the `review` address it answered: your person reviews
            \\   the branch there and merges it into the live site.
        , .{
            project.folder,
            as_device,
            as_device,
            project.binary,
            device.id,
            as_device,
        }) catch error.OutOfMemory;
    }

    const drafts: []const u8 = if (device.scope == .publish)
        ""
    else
        "\n- Content you change waits as drafts: your person publishes it.";

    return std.fmt.allocPrint(arena,
        \\This site is on this computer, in {s}. Work there as in any codebase:
        \\
        \\- Read and edit its files with your own file tools: apps/<app>/ (pages, layouts,
        \\  components, public/) and plugins/<name>/. Never use `apps read`, `apps write` or
        \\  the `run` tool for files: those are for a site on another computer.
        \\- The running server watches apps/: a saved file is live within half a second.
        \\  `{s} apps load` in that folder says why a change did not load.
        \\- Content, content types and settings live in the database, not in files: change
        \\  them with `{s} <command>` in that folder (`{s} --help` lists them). That is how
        \\  your work carries this device's name: never `--as-admin`.{s}
        \\- The site is at {s}.
    , .{
        project.folder,
        as_device,
        as_device,
        as_device,
        drafts,
        site,
    }) catch error.OutOfMemory;
}

/// A site elsewhere: everything through `run`, on a copy where the device works on copies.
/// Never a clone: an agent works where its person sees the work.
fn setup_elsewhere(scope: @import("../model/device.zig").Scope, on_copies: bool) []const u8 {
    std.debug.assert(!on_copies or scope == .write);

    if (scope == .read) {
        return "This site runs on another computer, and this device may only read. Run " ++
            "publr commands with the `run` tool; change nothing.";
    }

    if (on_copies) {
        return "This site runs on another computer, and this device works on copies of it. " ++
            "With the `run` tool: make one for each task, [\"branch\", \"create\", " ++
            "\"--name\", \"<the task>\"], then put \"--env\" " ++
            "and its name first in every command: [\"--env\", \"<name>\", \"record\", " ++
            "\"list\"]. Always end your reply with the `review` address making it answered: " ++
            "your person reviews it there and merges it.";
    }

    return "This site runs on another computer. Run every publr command with the `run` tool. " ++
        "Where the site has branches, put \"--env\" and a name first to " ++
        "run a command in one.";
}

fn args_of(arena: std.mem.Allocator, params: Value) error{OutOfMemory}!?[]const []const u8 {
    std.debug.assert(args_max > 0);

    const arguments = if (params == .object) params.object.get("arguments") else null;
    const holder = arguments orelse return null;
    const list = if (holder == .object) holder.object.get("args") orelse return null else {
        return null;
    };

    if (list != .array or list.array.items.len == 0 or list.array.items.len > args_max) {
        return null;
    }

    const words = try arena.alloc([]const u8, list.array.items.len);

    for (list.array.items, words) |item, *word| {
        if (item != .string) {
            return null;
        }

        word.* = item.string;
    }

    return words;
}

fn text_result(response: *Response, id: Value, text: []const u8, failed: bool) http.Error!void {
    std.debug.assert(text.len <= 64 << 20);

    try result(response, id, .{
        .content = .{.{
            .type = "text",
            .text = text,
        }},
        .isError = failed,
    });
}

/// One JSON-RPC message read, nested no deeper than JSON is read at (`lib/json.zig`): what it
/// carries is written back (its `id`) or passed on (a tool's arguments). Null for anything
/// else.
fn message_of(arena: std.mem.Allocator, body: []const u8) ?Value {
    std.debug.assert(body.len <= body_bytes_max);

    const message = json_module.parse(Value, arena, body, .{}) catch return null;

    std.debug.assert(body.len > 0);

    return message;
}

test "a message nested past what JSON is read at is not read" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const depth = json_module.depth_max + 1;
    const deep_id = "{\"jsonrpc\":\"2.0\",\"method\":\"ping\",\"id\":" ++
        @as([depth]u8, @splat('[')) ++ @as([depth]u8, @splat(']')) ++ "}";

    try std.testing.expect(message_of(arena, deep_id) == null);
    try std.testing.expect(message_of(arena, "{\"id\":[[1]]}") != null);
}

fn result(response: *Response, id: Value, value: anytype) http.Error!void {
    try response.json(.ok, .{
        .jsonrpc = "2.0",
        .id = id,
        .result = value,
    });
}

fn rpc_error(response: *Response, id: Value, code: i32, text: []const u8) http.Error!void {
    std.debug.assert(text.len > 0);

    try response.json(.ok, .{
        .jsonrpc = "2.0",
        .id = id,
        .@"error" = .{
            .code = code,
            .message = text,
        },
    });
}

fn string_of(value: Value, key: []const u8) ?[]const u8 {
    const found = value.object.get(key) orelse return null;

    return if (found == .string) found.string else null;
}

fn eql(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}
