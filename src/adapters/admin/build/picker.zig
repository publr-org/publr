//! What Build offers to build with and to start from: the agents connected to this site,
//! each with how it opens from here, and the presets with what each asks first.
const std = @import("std");
const admin = @import("../../admin.zig");
const registry = @import("../../../server/registry.zig");
const presets = @import("../../../server/presets.zig");
const people = @import("../../../operations/device/people.zig");
const tools = @import("tools.zig");
const ai = @import("../../../operations/ai.zig");
const providers = @import("../../../operations/ai/providers.zig");

const Session = admin.Session;
const Error = admin.Error;

/// The devices Build reads, the last used first: past these, older ones are left out.
const devices_read_max: u32 = 24;

/// One agent connected: a device that is a tool, not Publr Desktop.
pub const Agent = struct {
    /// The device's id.
    id: []const u8,
    /// `claude`, `codex`, `cursor`, `command` or `other` (`tools.Tool`).
    tool: []const u8,
    /// The tool's name: `Claude Code`.
    label: []const u8,
    /// Its computer: `Dawid's MacBook`; empty when its name does not say.
    computer: []const u8,
    /// How it opens from here without the extension: `desktop` (Publr Desktop on its
    /// computer opens it), `cursor` (Cursor's own link) or `copy` (the person pastes it).
    opens: []const u8,
    /// The same in the person's words: `Opens in Publr Desktop`.
    how: []const u8,
};

pub const Found = struct {
    agents: []const Agent,
    /// The person signed in has Publr Desktop connected to this site.
    desktop: bool,
};

/// The agents connected to this site, on any account, the last used first, each once.
pub fn agents(session: *Session) Error!Found {
    std.debug.assert(session.signed_in());
    std.debug.assert(devices_read_max > 0);

    const arena = session.arena;
    const devices = people.recently_used(&session.ctx, devices_read_max) catch {
        session.ctx.failure = null;

        return .{
            .agents = &.{},
            .desktop = false,
        };
    };
    var desktops: std.ArrayList([]const u8) = .empty;
    var found: std.ArrayList(Agent) = .empty;
    var mine = false;
    const person = session.ctx.caller.user_id() orelse "";

    for (devices) |device| {
        const named = tools.named(device.name);

        if (named.tool == .desktop) {
            try desktops.append(arena, named.computer);
            mine = mine or std.mem.eql(u8, device.user_id, person);
        }
    }

    for (devices, 0..) |device, index| {
        const named = tools.named(device.name);

        if (named.tool == .desktop or seen(devices[0..index], device.name)) {
            continue;
        }

        const opens = opens_of(named, desktops.items);

        try found.append(arena, .{
            .id = device.id,
            .tool = @tagName(named.tool),
            .label = named.label,
            .computer = named.computer,
            .opens = opens,
            .how = try how_of(session, opens),
        });
    }

    return .{
        .agents = found.items,
        .desktop = mine,
    };
}

fn seen(earlier: anytype, name: []const u8) bool {
    std.debug.assert(name.len > 0);
    std.debug.assert(earlier.len < devices_read_max);

    for (earlier) |device| {
        if (std.mem.eql(u8, device.name, name)) {
            return true;
        }
    }

    return false;
}

/// Desktop opens Claude Code, Codex and Cursor on its own computer; Cursor elsewhere opens
/// through its own link; anything else is pasted.
fn opens_of(named: tools.Named, desktops: []const []const u8) []const u8 {
    std.debug.assert(named.tool != .desktop);
    std.debug.assert(desktops.len <= devices_read_max);

    const desktop_opens = named.tool == .claude or named.tool == .codex or
        named.tool == .cursor;

    if (desktop_opens) {
        for (desktops) |computer| {
            if (tools.same_computer(computer, named.computer)) {
                return "desktop";
            }
        }
    }

    return if (named.tool == .cursor) "cursor" else "copy";
}

fn how_of(session: *const Session, opens: []const u8) Error![]const u8 {
    std.debug.assert(opens.len > 0);
    std.debug.assert(session.signed_in());

    if (std.mem.eql(u8, opens, "desktop")) {
        return session.translated("Opens in Publr Desktop", .{});
    }

    if (std.mem.eql(u8, opens, "cursor")) {
        return session.translated("Opens in Cursor", .{});
    }

    return session.translated("Copy to paste", .{});
}

/// The models Build's picker builds with right here, as `Item`s (`plugin`, `label`,
/// `chosen`): on Publr's hosting, Publr AI alone; elsewhere each provider that can answer,
/// named with its model (`OpenAI · GPT-5`), the one in use marked. Who may not choose the
/// provider (`ai.choose`) sees only the one in use. Empty while none can answer.
pub fn here_models(comptime Item: type, session: *Session) Error![]const Item {
    std.debug.assert(session.signed_in());

    const arena = session.arena;

    if (registry.hosted) {
        if (!ai.connected(&session.ctx)) {
            return &.{};
        }

        const one = try arena.alloc(Item, 1);

        one[0] = .{
            .plugin = "",
            .label = try session.translated("Publr AI", .{}),
            .chosen = true,
        };

        return one;
    }

    const answering = providers.answering(&session.ctx) catch |err| {
        // Build still draws, without building here: the log says why.
        if (err == error.OutOfMemory) {
            return error.OutOfMemory;
        }

        std.log.warn("build: the model providers could not be read: {t}", .{err});

        return &.{};
    };
    const may_choose = registry.SDK.may(&session.ctx, providers.Choose);
    var items: std.ArrayList(Item) = .empty;

    for (answering.providers) |provider| {
        if (!provider.chosen and !may_choose) {
            continue;
        }

        const description = provider.description;
        const wanted = if (provider.chosen and answering.model.len > 0)
            answering.model
        else
            description.default_model;

        try items.append(arena, .{
            .plugin = provider.plugin,
            .label = try std.fmt.allocPrint(arena, "{s} · {s}", .{
                description.label,
                model_label(description.models, wanted),
            }),
            .chosen = provider.chosen,
        });
    }

    return items.items;
}

/// A model's name as its provider gives it; the id when the provider does not list it.
fn model_label(models: anytype, id: []const u8) []const u8 {
    std.debug.assert(id.len <= 1 << 10);

    for (models) |model| {
        if (std.mem.eql(u8, model.id, id)) {
            return model.label;
        }
    }

    return id;
}

/// The presets, as `Shown` items with their questions as `Question` items: what Start from
/// offers.
pub fn presets_as(comptime Shown: type, comptime Question: type, session: *Session) Error![]Shown {
    std.debug.assert(presets.all.len > 0);
    std.debug.assert(session.signed_in());

    const arena = session.arena;
    const shown = try arena.alloc(Shown, presets.all.len);

    for (&presets.all, shown) |*preset, *one| {
        const questions = try arena.alloc(Question, preset.questions.len);

        for (preset.questions, questions) |question, *asked| {
            asked.* = .{
                .name = question.name,
                .label = question.label,
                .kind = @tagName(question.kind),
                .required = question.required,
                .placeholder = question.placeholder,
                .said = question.said,
            };
        }

        one.* = .{
            .name = preset.name,
            .label = preset.label,
            .questions = questions,
        };
    }

    return shown;
}
