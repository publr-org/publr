//! Build: the one place to build. What to start from, the agent to build with (each
//! connected one, and the model provider here), and the person's sessions from every tool.
const std = @import("std");
const admin = @import("../admin.zig");
const registry = @import("../../server/registry.zig");
const definitions = @import("definitions.zig");
const hosts = @import("../../server/hosts.zig");
const ai = @import("../../operations/ai.zig");
const role = @import("../../model/role.zig");
const presets = @import("../../server/presets.zig");
const agent_setup = @import("agent_setup.zig");
const oauth = @import("../../server/oauth.zig");
const frame_pages = @import("frame/pages.zig");
const picker = @import("build/picker.zig");
const sessions = @import("build/sessions.zig");

const Props = admin.views.Build.Props;
const Preset = admin.views.Build.PresetsItem;
const Question = admin.views.Build.QuestionsItem;
const AgentItem = admin.views.Build.AgentsItem;
const SessionItem = admin.views.Build.SessionsItem;

/// `GET /admin/build`: Build, with words handed over from a site page (`?ask=`, `?page=`) in
/// its prompt.
pub fn page(
    request: *admin.Request,
    response: *admin.Response,
    ctx: *admin.Context,
) admin.Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = try admin.require(request, response, ctx) orelse return;

    try admin.screen(&session, .ok, admin.views.Build, try props_of(&session), .{});
}

/// Everything Build shows: what to start from, the agents to build with and how each opens,
/// building here while a model provider is connected, and the person's sessions.
pub fn props_of(session: *admin.Session) admin.Error!Props {
    std.debug.assert(session.signed_in());
    std.debug.assert(session.project.folder.len == 0 or session.project.binary.len > 0);

    const found = try picker.agents(session);
    const kind = admin.query_param(session, "kind") orelse "";
    const listed = try sessions.list(session);
    const admin_here = session.ctx.caller.holds(role.admin);

    return .{
        .presets = try picker.presets_as(Preset, Question, session),
        .kind = if (presets.find(kind) != null) kind else "",
        .agents = if (admin_here) try agents_as(session, found.agents) else &.{},
        .desktop = found.desktop,
        .here = try picker.here_label(session, ai.connected(&session.ctx)),
        .site = try site_of(session),
        .sessions = try sessions.as(SessionItem, session, listed, sessions_shown_max),
        .sessions_href = frame_pages.ai_sessions_address,
        .asked = admin.query_param(session, "ask") orelse "",
        .asked_on = admin.query_param(session, "page") orelse "",
    };
}

/// The sessions Build shows; Settings › AI › Agent sessions lists them all.
const sessions_shown_max: u32 = 3;

fn agents_as(session: *admin.Session, found: []const picker.Agent) admin.Error![]AgentItem {
    std.debug.assert(session.signed_in());

    const shown = try session.arena.alloc(AgentItem, found.len);

    for (found, shown) |agent, *one| {
        one.* = .{
            .id = agent.id,
            .tool = agent.tool,
            .label = agent.label,
            .computer = agent.computer,
            .opens = agent.opens,
            .how = agent.how,
        };
    }

    std.debug.assert(shown.len == found.len);

    return shown;
}

/// The admin's address, which Build hands an agent with what to build.
fn site_of(session: *admin.Session) admin.Error![]const u8 {
    std.debug.assert(session.signed_in());

    const host_url = try definitions.host_url_of(session);

    return std.fmt.allocPrint(session.arena, "{s}{s}", .{
        host_url,
        session.project.admin_path(),
    });
}

/// `GET /admin/agents`: how an agent gets to work on this site. For a tool that opens the
/// agent's terminal itself (the Companion's side panel): the folder to open it in and the
/// commands to run there. With `?prompt=1`, Build's Connect an agent: the prompt that sets an
/// agent up anywhere, carrying a sign-in offered now (`device offer`).
pub fn agents_step(
    request: *admin.Request,
    response: *admin.Response,
    ctx: *admin.Context,
) admin.Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = admin.Session.open(request, response, ctx);

    if (!session.signed_in() or !registry.SDK.reaches_admin(&session.ctx)) {
        return response.json(.unauthorized, .{
            .@"error" = "sign_in_required",
        });
    }

    var steps: Steps = .{};

    try fill_agents(&session, &steps);

    const here = steps.folder_command.len > 0;
    const asked = std.mem.eql(u8, admin.query_param(&session, "prompt") orelse "", "1");

    if (asked and steps.agent_prompt.len == 0) {
        steps.agent_prompt = (try agent_setup.of(&session, try site_of(&session))).prompt;
    }

    try response.json(.ok, .{
        .folder = if (here) session.project.folder else null,
        .binary = if (here) session.project.binary else null,
        .folder_command = steps.folder_command,
        // The Companion runs it in the folder it opened: only the site's own folder has it.
        .install_command = if (here) steps.install_command else "",
        .login_command = steps.login_command,
        .prompt = if (asked) steps.agent_prompt else "",
    });
}

/// The commands that set an agent to work on this project, as `fill_agents` finds them.
const Steps = struct {
    /// `cd` into the project's folder; empty unless the admin is open on this machine.
    folder_command: []const u8 = "",
    /// The project's own binary installing the skill, run from its folder.
    install_command: []const u8 = "",
    /// Signing an agent in at this site's address; empty when it works in the folder.
    login_command: []const u8 = "",
    /// Away from the folder: the one command that sets the agent's computer up.
    agent_command: []const u8 = "",
    /// Away from the folder: the same for an agent to run itself, explained.
    agent_prompt: []const u8 = "",
};

/// The tool picked to connect, its setup shown; none unless `?tool=` names one.
pub fn tool_of(session: *admin.Session) []const u8 {
    std.debug.assert(session.signed_in());
    std.debug.assert(tools.len > 1);

    const asked = admin.query_param(session, "tool") orelse return "";

    return known_tool(asked) orelse "";
}

/// The tools with their own steps to connect.
const tools = [_][]const u8{
    "claude_code", "codex", "cursor", "windsurf", "claude_ai", "chatgpt", "other",
};

fn known_tool(text: []const u8) ?[]const u8 {
    std.debug.assert(text.len <= 64 << 10);
    std.debug.assert(tools.len > 1);

    for (tools) |tool| {
        if (std.mem.eql(u8, text, tool)) {
            return tool;
        }
    }

    return null;
}

/// The commands that set an agent to work on this project. Opened on this machine, with
/// the folder `serve` runs in known and no host running it (`registry.hosted`): work in
/// that folder with its own binary. Otherwise:
/// the publr command, signed in at the address the browser used, the skill in the agent's
/// own folder.
fn fill_agents(session: *admin.Session, steps: *Steps) admin.Error!void {
    std.debug.assert(session.signed_in());
    std.debug.assert(steps.login_command.len == 0);

    const arena = session.arena;
    const project = session.project;
    const host = session.request.header("host") orelse "";

    if (registry.hosted or project.folder.len == 0 or !hosts.host_on_this_machine(host)) {
        const host_url = try definitions.host_url_of(session);
        const site = try std.fmt.allocPrint(arena, "{s}{s}", .{ host_url, project.admin_path() });
        const agent = try agent_setup.of(session, site);

        steps.agent_command = agent.command;
        steps.agent_prompt = agent.prompt;
        steps.login_command = try std.fmt.allocPrint(arena, "publr login {s}", .{site});

        return;
    }

    const folder = try quoted(arena, project.folder);
    const binary = try quoted(arena, project.binary);

    steps.folder_command = try std.fmt.allocPrint(arena, "cd {s}", .{folder});
    steps.install_command = try std.fmt.allocPrint(arena, "{s} skill install", .{binary});
}

/// Whether this site's address answers from the internet: where it is on this computer, a chat
/// app's servers cannot add it.
pub fn reachable(session: *const admin.Session) bool {
    std.debug.assert(session.signed_in());

    return !hosts.host_on_this_machine(session.request.header("host") orelse "");
}

pub const Mcp = struct {
    address: []const u8 = "",
    /// What a tool calls this site (`publr-<site>`), so several sites sit side by side.
    name: []const u8 = "",
    /// The admin's address, which an agent links a folder to.
    site: []const u8 = "",
    cursor_link: []const u8 = "",
};

/// This site's MCP address, which every tool adds, and Cursor's link that adds it.
pub fn mcp_of(session: *admin.Session) admin.Error!Mcp {
    std.debug.assert(session.signed_in());
    std.debug.assert(cursor_install.len > 0);

    const arena = session.arena;
    const base = try oauth.tool_base_of(session.project, session.request, arena);
    const address = try std.fmt.allocPrint(arena, "{s}{s}", .{ base, oauth.mcp_path });
    const name = try server_name_of(session);
    const config = try std.fmt.allocPrint(arena, "{{\"url\":\"{s}\"}}", .{address});
    const encoder = std.base64.standard.Encoder;
    const encoded = try arena.alloc(u8, encoder.calcSize(config.len));
    var link: std.Io.Writer.Allocating = .init(arena);

    _ = encoder.encode(encoded, config);
    link.writer.print("{s}?name={s}&config=", .{ cursor_install, name }) catch {
        return error.OutOfMemory;
    };
    std.Uri.Component.percentEncode(&link.writer, encoded, std.ascii.isAlphanumeric) catch {
        return error.OutOfMemory;
    };

    return .{
        .address = address,
        .name = name,
        .site = base,
        .cursor_link = link.written(),
    };
}

/// Cursor's link that adds an MCP server, its name in `name` and its config base64 in
/// `config`.
const cursor_install = "cursor://anysphere.cursor-deeplink/mcp/install";

/// What a tool calls this site: `publr-` and, on this computer, the folder `serve` runs in;
/// elsewhere the address without its admin part (`test-m964yr--admin.publr.app` is
/// `publr-test-m964yr`, `admin.example.com` is `publr-example-com`).
fn server_name_of(session: *const admin.Session) admin.Error![]const u8 {
    std.debug.assert(session.signed_in());

    const host = session.request.header("host") orelse "";
    const folder = std.fs.path.basename(session.project.folder);
    const local = hosts.host_on_this_machine(host) and folder.len > 0;

    return server_name(session.arena, if (local) folder else site_of_host(host));
}

/// A host without its port, its admin part, and Publr Cloud's own domain.
fn site_of_host(host: []const u8) []const u8 {
    std.debug.assert(host.len <= 64 << 10);

    var site = host[0 .. std.mem.indexOfScalar(u8, host, ':') orelse host.len];

    if (std.mem.startsWith(u8, site, "admin.")) {
        site = site["admin.".len..];
    }

    if (std.mem.indexOf(u8, site, "--admin.")) |at| {
        site = site[0..at];
    } else if (std.mem.endsWith(u8, site, ".publr.app")) {
        site = site[0 .. site.len - ".publr.app".len];
    }

    return site;
}

/// `publr-` and `site` in lowercase letters, digits and single dashes, at most 48 long.
fn server_name(arena: std.mem.Allocator, site: []const u8) admin.Error![]const u8 {
    std.debug.assert(site.len <= 64 << 10);

    const prefix = "publr-";
    const length_max: u32 = 48;
    var name: std.ArrayList(u8) = .empty;

    try name.appendSlice(arena, prefix);

    for (site) |char| {
        if (name.items.len >= length_max) {
            break;
        }

        if (std.ascii.isAlphanumeric(char)) {
            try name.append(arena, std.ascii.toLower(char));
        } else if (name.items[name.items.len - 1] != '-') {
            try name.append(arena, '-');
        }
    }

    while (name.items[name.items.len - 1] == '-') {
        _ = name.pop();
    }

    if (name.items.len == prefix.len - 1) {
        return "publr";
    }

    return name.items;
}

test "a tool names each site after its folder or its address" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();

    const arena = state.allocator();
    const cases = [_]struct {
        site: []const u8,
        name: []const u8,
    }{
        .{
            .site = site_of_host("test-m964yr--admin.publr.app"),
            .name = "publr-test-m964yr",
        },
        .{
            .site = site_of_host("admin.example.com:8443"),
            .name = "publr-example-com",
        },
        .{
            .site = site_of_host("shop.publr.app"),
            .name = "publr-shop",
        },
        .{
            .site = "Quickstart site",
            .name = "publr-quickstart-site",
        },
        .{
            .site = "--",
            .name = "publr",
        },
    };

    for (cases) |case| {
        try std.testing.expectEqualStrings(case.name, try server_name(arena, case.site));
    }
}

/// A path as a shell word: as it is when nothing in it needs quoting, else in single quotes.
fn quoted(arena: std.mem.Allocator, path: []const u8) admin.Error![]const u8 {
    std.debug.assert(path.len > 0);
    std.debug.assert(path.len <= std.fs.max_path_bytes);

    for (path) |byte| {
        const plain = std.ascii.isAlphanumeric(byte) or
            std.mem.indexOfScalar(u8, "/._-+", byte) != null;

        if (!plain) {
            const escaped = try std.mem.replaceOwned(u8, arena, path, "'", "'\\''");

            return std.fmt.allocPrint(arena, "'{s}'", .{escaped});
        }
    }

    return path;
}

test "a path becomes one shell word" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("/sites/blog", try quoted(arena, "/sites/blog"));
    try std.testing.expectEqualStrings("'/my sites/blog'", try quoted(arena, "/my sites/blog"));
    try std.testing.expectEqualStrings("'/Dawid'\\''s'", try quoted(arena, "/Dawid's"));
}

test "only the tools offered are remembered" {
    try std.testing.expectEqualStrings("cursor", known_tool("cursor").?);
    try std.testing.expect(known_tool("here") == null);
    try std.testing.expect(known_tool("keys") == null);
    try std.testing.expect(known_tool("") == null);
}
