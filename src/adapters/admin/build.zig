//! Build: the one place to build. What to start from, the agent to build with (each
//! connected one, and the model provider here), and the person's sessions from every tool.
const std = @import("std");
const admin = @import("../admin.zig");
const registry = @import("../../server/registry.zig");
const definitions = @import("definitions.zig");
const hosts = @import("../../server/hosts.zig");
const role = @import("../../model/role.zig");
const presets = @import("../../server/presets.zig");
const oauth = @import("../../server/oauth.zig");
const identity = @import("../rest/identity.zig");
const page_tabs = @import("page_tabs.zig");
const sign_on = @import("../../operations/sign_on.zig");

/// Build's own address, the first of its tabs.
const page_path = "/admin/build";
const frame_pages = @import("frame/pages.zig");
const picker = @import("build/picker.zig");
const sessions = @import("build/sessions.zig");

const Props = admin.views.Build.Props;
const Preset = admin.views.Build.PresetsItem;
const Question = admin.views.Build.QuestionsItem;
const AgentItem = admin.views.Build.AgentsItem;
const SessionItem = admin.views.Build.SessionsItem;
const PlanBlock = admin.views.Build.PlanItem;
const PlanRun = admin.views.Build.RunsItem;
const plan_markdown = @import("../../model/ai_markdown.zig");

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
        .tabs = try page_tabs.of(admin.views.Build.TabsItem, &page_tabs.build, session, page_path),
        .presets = try picker.presets_as(Preset, Question, session),
        .kind = if (presets.find(kind) != null) kind else "",
        .agents = if (admin_here) try agents_as(session, found.agents) else &.{},
        .desktop = found.desktop or try desktop_said(session),
        .helper = try helper_of(session),
        .models = try picker.here_models(admin.views.Build.ModelsItem, session),
        .site = try site_of(session),
        .sessions = try sessions.as(SessionItem, session, listed, sessions_shown_max),
        .sessions_href = @import("merge/sessions.zig").path,
        .asked = admin.query_param(session, "ask") orelse "",
        .asked_on = admin.query_param(session, "page") orelse "",
        .plan = try plan_of(session),
    };
}

/// The plan the agent keeps in the site's folder (`publr new --for` writes it), read for Build
/// to show as it stands: nothing is stored. Empty with no folder (the browser build), no file,
/// or one that cannot be read or is longer than `plan_bytes_max`.
fn plan_of(session: *admin.Session) admin.Error![]const PlanBlock {
    std.debug.assert(session.signed_in());

    const folder = session.project.folder;

    if (folder.len == 0) {
        return &.{};
    }

    const arena = session.arena;
    const path = try std.fs.path.join(arena, &.{ folder, plan_path });
    const limit: std.Io.Limit = .limited(plan_bytes_max);
    const read = std.Io.Dir.cwd().readFileAlloc(session.project.io, path, arena, limit);
    const text = read catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return &.{},
        else => {
            std.log.warn("build: {s} could not be read: {t}", .{ plan_path, err });

            return &.{};
        },
    };
    const blocks = try plan_markdown.read(arena, text);
    const shown = try arena.alloc(PlanBlock, blocks.len);

    for (blocks, shown) |block, *item| {
        const runs = try arena.alloc(PlanRun, block.runs.len);

        for (block.runs, runs) |run, *piece| {
            piece.* = .{
                .text = run.text,
                .style = run.style,
            };
        }

        item.* = .{
            .kind = block.kind,
            .number = @floatFromInt(block.number),
            .runs = runs,
        };
    }

    return shown;
}

/// The plan's file in the site's folder, as the publr command writes it.
const plan_path = ".publr/plan.md";
/// A plan longer than this is not shown: it is no plan a person reads at a glance.
const plan_bytes_max: u32 = 64 << 10;

/// The sessions Build shows; Build › Sessions lists them all.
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

/// On a site the `publr` command on this computer started (its sign-on trusts the
/// command's helper): the helper's address, which the page asks whether Publr Desktop is on
/// this computer. Empty on any other site, and on one whose setting cannot be read, which
/// then offers today's way, the prompt to paste.
fn helper_of(session: *admin.Session) admin.Error![]const u8 {
    std.debug.assert(session.signed_in());

    const issuer = sign_on.trusted_issuer(&session.ctx) catch |err| {
        if (err == error.OutOfMemory) {
            return error.OutOfMemory;
        }

        std.log.warn("build: the sign-on issuer could not be read: {t}", .{err});

        return "";
    };

    return if (sign_on.issued_locally(issuer)) issuer else "";
}

/// Whether this site's issuer (Publr Cloud) said the person has Publr Desktop when they last
/// signed on. A setting that cannot be read says no.
fn desktop_said(session: *admin.Session) admin.Error!bool {
    std.debug.assert(session.signed_in());

    const person = session.ctx.caller.user_id() orelse return false;

    return sign_on.desktop(&session.ctx, person) catch |err| {
        if (err == error.OutOfMemory) {
            return error.OutOfMemory;
        }

        std.log.warn("build: what the issuer said of Publr Desktop could not be read: {t}", .{err});

        return false;
    };
}

/// `GET /admin/agents`: how an agent gets to work on this site. For a tool that opens the
/// agent's terminal itself (the Companion's side panel): the folder to open it in and the
/// commands to run there.
pub fn agents_step(
    request: *admin.Request,
    response: *admin.Response,
    ctx: *admin.Context,
) admin.Error!void {
    std.debug.assert(request.method() == .get or request.method() == .head);
    std.debug.assert(ctx.user_data != null);

    var session = (try admin.Session.open(request, response, ctx)) orelse return;

    if (!session.signed_in() or !registry.SDK.reaches_admin(&session.ctx)) {
        return response.json(.unauthorized, .{
            .@"error" = "sign_in_required",
        });
    }

    var steps: Steps = .{};

    try fill_agents(&session, &steps);

    const here = steps.folder_command.len > 0;

    try response.json(.ok, .{
        .folder = if (here) session.project.folder else null,
        .binary = if (here) session.project.binary else null,
        .folder_command = steps.folder_command,
        // The Companion runs it in the folder it opened: only the site's own folder has it.
        .install_command = if (here) steps.install_command else "",
        .login_command = steps.login_command,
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
};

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
        steps.login_command = try std.fmt.allocPrint(arena, "publr login {s}", .{site});

        return;
    }

    const folder = try quoted(arena, project.folder);
    const binary = try quoted(arena, project.binary);

    steps.folder_command = try std.fmt.allocPrint(arena, "cd {s}", .{folder});
    steps.install_command = try std.fmt.allocPrint(arena, "{s} skill install", .{binary});
}

/// Whether an identity-aware proxy stands in front of the admin: it lets only its own people
/// through, so a tool given the address goes through the publr command or not at all.
pub fn proxied(session: *const admin.Session) bool {
    std.debug.assert(session.signed_in());

    // Unread, it counts as there: the tool goes through the publr command.
    const found = identity.proxy_for(session.request, session.arena, session.project) catch {
        return true;
    };

    return found != null;
}

/// Whether a chat app's servers can add this site: its address answers from the internet,
/// and no sign-in stands in front of it.
pub fn reachable(session: *const admin.Session) bool {
    std.debug.assert(session.signed_in());

    const host = session.request.header("host") orelse "";

    return !hosts.host_on_this_machine(host) and !proxied(session);
}

pub const Mcp = struct {
    /// This site's MCP address, `<admin address>/mcp`, which an app adds.
    address: []const u8 = "",
    /// What an app calls this site (`publr-<site>`), so several sites sit side by side.
    name: []const u8 = "",
    /// The admin's address, which an agent signs in to.
    site: []const u8 = "",
    /// Cursor's link that adds this site's MCP server.
    cursor_link: []const u8 = "",
};

/// This site's MCP address, what an app calls it, and Cursor's link that adds it.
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
