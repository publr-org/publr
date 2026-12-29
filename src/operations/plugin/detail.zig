//! What the plugin operations answer: a plugin as the list shows it, and with everything
//! its page shows. Their documented examples live here too, each as the parity world
//! leaves it: `greeter` enabled, rolled back from 0.2.0, with 0.2.0 offered again; `farewell`
//! added and disabled.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const model = @import("../../model.zig");
const missing = @import("missing.zig");
const state = @import("state.zig");
const store = @import("../../store.zig");
const versions = @import("versions.zig");
const contracts = @import("contracts.zig");
const public = @import("../../publr/operations/plugin/detail.zig");

const Ctx = sdk.Ctx;
const Error = sdk.Error;
const permission = model.permission;
const Request = state.Request;

pub const Mode = public.Mode;
pub const Summary = public.Summary;
pub const Detail = public.Detail;
pub const example_request = public.example_request;
pub const example_detail = public.example_detail;
pub const example_updated = public.example_updated;
pub const example_cancelled = public.example_cancelled;
pub const example_rolled_back = public.example_rolled_back;
pub const example_disabled = public.example_disabled;
pub const example_enabled = public.example_enabled;

pub fn summary_of(ctx: *Ctx, decoded: state.Decoded) Error!Summary {
    std.debug.assert(decoded.row.name.len > 0);

    const shown = try shown_requests(ctx.arena, decoded);
    var pending: u32 = 0;

    for (shown) |request| {
        pending += @intFromBool(request.state == .pending);
    }

    return .{
        .name = decoded.row.name,
        .version = decoded.row.version,
        .summary = decoded.manifest.summary,
        .mode = .sandboxed,
        .enabled = decoded.row.enabled,
        .pending = pending,
        .update = decoded.row.next_version,
        .problem = try problem_of(ctx, decoded),
        .module_missing = try module_missing(ctx, decoded),
    };
}

/// Whether an installed plugin's module is not here (`missing.zig`), enabled or not.
fn module_missing(ctx: *Ctx, decoded: state.Decoded) Error!bool {
    std.debug.assert(decoded.row.name.len > 0);

    return decoded.mode == .sandboxed and try missing.is(ctx, decoded.row.hash);
}

/// Why an enabled plugin is not running here; empty when it runs, or is not enabled. In the
/// call's own memory: an operation that changes the plugins loads them again, and what the
/// host kept goes, before its answer is written.
fn problem_of(ctx: *Ctx, decoded: state.Decoded) Error![]const u8 {
    std.debug.assert(decoded.row.name.len > 0);

    const host = ctx.sandboxed_plugins orelse return "";

    if (!decoded.row.enabled or decoded.mode != .sandboxed) {
        return "";
    }

    const gone = try missing.text(ctx.arena, decoded.row.name, decoded.row.version);

    if (try module_missing(ctx, decoded)) {
        return gone;
    }

    const kept = host.problem(decoded.row.name);

    // Missing when it was last loaded and back since: it loads again now.
    return if (std.mem.eql(u8, kept, gone)) "" else ctx.arena.dupe(u8, kept);
}

/// Its requests as they stand, or (disabled) as enabling it would leave them.
fn shown_requests(arena: std.mem.Allocator, decoded: state.Decoded) Error![]const Request {
    std.debug.assert(decoded.manifest.name.len > 0);

    var granted = decoded.granted;

    if (!decoded.row.enabled) {
        const manifest = &decoded.manifest;
        const asked = try model.sandboxed_plugin.requests(manifest, arena);

        granted = try versions.carried(arena, asked, decoded.granted, decoded.denied, false);
    }

    return state.requests_of(arena, &decoded.manifest, granted, decoded.denied, decoded.grants);
}

pub fn detail_of(ctx: *Ctx, decoded: state.Decoded) Error!Detail {
    std.debug.assert(decoded.row.name.len > 0);

    return detail_among(ctx, decoded, try contracts.providers(ctx, .{}));
}

/// `detail_of` against what is there, read once by a caller showing several plugins.
pub fn detail_among(
    ctx: *Ctx,
    decoded: state.Decoded,
    there: []const contracts.Provider,
) Error!Detail {
    std.debug.assert(decoded.row.name.len > 0);
    std.debug.assert(there.len <= 1 << 16);

    const manifest = &decoded.manifest;
    const names = try ctx.arena.alloc([]const u8, manifest.operations.len);

    for (manifest.operations, names) |operation, *name| {
        name.* = operation.name;
    }

    const remotes = try contracts.standing_among(ctx, manifest, there);

    return .{
        .name = manifest.name,
        .version = manifest.version,
        .summary = manifest.summary,
        .mode = decoded.mode,
        .hash = decoded.row.hash,
        .enabled = decoded.row.enabled,
        .requests = try shown_requests(ctx.arena, decoded),
        .operations = names,
        .update = try next_of(ctx, decoded),
        .previous = decoded.row.previous_version,
        .problem = try problem_of(ctx, decoded),
        .module_missing = try module_missing(ctx, decoded),
        .new = decoded.mode == .sandboxed and state.never_enabled(&decoded.row),
        .left_out = manifest.left_out,
        .warnings = try warnings_of(ctx, manifest),
        .blocked = remotes.blocked,
        .off = remotes.off,
        .secrets = try secrets_of(ctx, manifest),
        .approval = try approval_of(ctx, manifest.name),
    };
}

/// The device's waiting approval holding this plugin's requests: where its person decides.
fn approval_of(ctx: *Ctx, plugin: []const u8) Error![]const u8 {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(ctx.now_ms >= 0);

    if (ctx.caller != .token) {
        return "";
    }

    const id = try store.approvals.waiting_for(ctx.db, ctx.arena, ctx.caller.token.id, plugin);

    return if (id) |found| @import("../approval.zig").path_of(ctx.arena, found) else "";
}

/// What its checks warned of, then each type its taxonomies wait for although the type's
/// plugin is here.
fn warnings_of(
    ctx: *Ctx,
    manifest: *const model.sandboxed_plugin.Manifest,
) Error![]const []const u8 {
    std.debug.assert(manifest.name.len > 0);
    std.debug.assert(manifest.warnings.len <= 1 << 16);

    const waiting = try @import("../taxonomy/on_type.zig").missing_types(ctx, manifest.name);
    const staff = try staff_types(ctx, manifest);

    if (waiting.len == 0 and staff.len == 0) {
        return manifest.warnings;
    }

    return std.mem.concat(ctx.arena, []const u8, &.{ manifest.warnings, waiting, staff }) catch
        error.OutOfMemory;
}

/// Each type it registers that names a role staff now, which so gives nothing.
fn staff_types(
    ctx: *Ctx,
    manifest: *const model.sandboxed_plugin.Manifest,
) Error![]const []const u8 {
    std.debug.assert(manifest.name.len > 0);
    std.debug.assert(manifest.user_types.len <= model.user_type.types_max);

    var said: std.ArrayList([]const u8) = .empty;

    for (manifest.user_types) |declared| {
        const user_types = @import("../../sdk/user_types.zig");
        const given = try user_types.staff_role_given(ctx, declared) orelse continue;
        const text = std.fmt.allocPrint(ctx.arena, "Its type {s} gives nothing: the role {s} " ++
            "reaches what staff call, and a type gives member roles only", .{
            declared.label,
            given,
        }) catch return error.OutOfMemory;

        said.append(ctx.arena, text) catch return error.OutOfMemory;
    }

    return said.items;
}

/// The secrets `manifest` declares, each with whether it is set and who else uses it.
fn secrets_of(
    ctx: *Ctx,
    manifest: *const model.sandboxed_plugin.Manifest,
) Error![]const Detail.Secret {
    std.debug.assert(manifest.name.len > 0);
    std.debug.assert(manifest.secrets.len <= model.secrets.declared_max);

    const secret = @import("../secret.zig");
    var shown: std.ArrayList(Detail.Secret) = .empty;

    // A connection fills its own: shown under Connections, never pasted.
    for (manifest.secrets) |declared| {
        if (declared.connection != null) {
            continue;
        }

        shown.append(ctx.arena, .{
            .name = declared.name,
            .label = declared.label,
            .help = declared.help,
            .set = try secret.is_set(ctx, declared.name),
            .shared_with = try secret.users_of(ctx, declared.name, manifest.name),
        }) catch return error.OutOfMemory;
    }

    return shown.items;
}

/// The next version's requests as applying it would leave them: everything it asks for
/// that something installed provides, granted.
fn next_of(ctx: *Ctx, decoded: state.Decoded) Error!?Detail.Next {
    std.debug.assert(decoded.row.name.len > 0);

    const text = decoded.row.next_manifest orelse return null;
    const next = try state.parse_manifest(ctx.arena, text);
    const asked = try model.sandboxed_plugin.requests(&next, ctx.arena);
    const granted = try versions.carried(ctx.arena, asked, decoded.granted, decoded.denied, true);
    const effects = try contracts.update_effects(ctx, &next);
    const sandboxed_plugin = model.sandboxed_plugin;
    const grants = try sandboxed_plugin.grants_after(
        ctx.arena,
        decoded.grants,
        &decoded.manifest,
        &next,
        true,
    );
    const requests = try ctx.arena.dupe(
        state.Request,
        try state.requests_of(ctx.arena, &next, granted, decoded.denied, grants),
    );

    for (requests) |*request| {
        if (permission.find(request.key)) |entry| {
            if (entry.narrowing == .domains) {
                request.new_domains = try sandboxed_plugin.added_domains(
                    ctx.arena,
                    &decoded.manifest,
                    &next,
                    request.key,
                );
            }
        }
    }

    return .{
        .version = next.version,
        .stops = effects.stops,
        .switches_off = effects.switches_off,
        .unseals = try unseals_of(ctx.arena, decoded.manifest.content_types, next.content_types),
        .requests = requests,
        .scripts = try unapproved_of(
            ctx,
            decoded.row.name,
            decoded.manifest.site_scripts,
            next.site_scripts,
        ),
    };
}

/// The scripts the next version adds or changes (its address or file) that are not
/// approved as they are in it: what applying it would leave off the pages unless approved
/// with it. One it keeps as the running version has it is the owner's decision already
/// (on the pages, or removed), and is not asked again.
fn unapproved_of(
    ctx: *Ctx,
    plugin: []const u8,
    running: []const model.sandboxed_plugin.SiteScript,
    declared: []const model.sandboxed_plugin.SiteScript,
) Error![]const Detail.Script {
    std.debug.assert(plugin.len > 0);

    const site_scripts = @import("../../sdk/site_scripts.zig");
    const site_script = @import("../../model/site_script.zig");
    var unapproved: std.ArrayList(Detail.Script) = .empty;

    for (declared) |script| {
        if (site_script.problem(script) != null) {
            continue;
        }

        const kept = for (running) |before| {
            const same_name = std.mem.eql(u8, before.name, script.name);

            if (same_name and site_script.problem(before) == null) {
                const was = site_script.fingerprint(before);
                const now = site_script.fingerprint(script);

                break std.mem.eql(u8, &was, &now);
            }
        } else false;

        if (kept) {
            continue;
        }

        if (!try site_scripts.is_approved(ctx, plugin, script)) {
            try unapproved.append(ctx.arena, .{
                .name = script.name,
                .reason = script.reason,
                .src = script.src,
                .file_bytes = @intCast(@min(script.body.len, std.math.maxInt(u32))),
            });
        }
    }

    return unapproved.items;
}

/// What the next version stops keeping sealed: a type of the running one in a vault (or
/// sealed record by record) that the next keeps in clear, and a sealed field it keeps in
/// clear. A type the next version drops is not here: its records stay as they are.
fn unseals_of(
    arena: std.mem.Allocator,
    now: []const model.content_type.Def,
    next: []const model.content_type.Def,
) error{OutOfMemory}![]const []const u8 {
    std.debug.assert(now.len <= std.math.maxInt(u16));
    std.debug.assert(next.len <= std.math.maxInt(u16));

    var said: std.ArrayList([]const u8) = .empty;

    for (now) |was| {
        const will = for (next) |each| {
            if (std.mem.eql(u8, each.handle, was.handle)) break each;
        } else continue;
        const whole_was = was.vault != null or was.vault_rule.len > 0;
        const whole_will = will.vault != null or will.vault_rule.len > 0;

        if (whole_was and !whole_will) {
            try said.append(arena, try std.fmt.allocPrint(
                arena,
                "{s}: its records will be kept in clear",
                .{was.name},
            ));

            continue;
        }

        for (was.fields) |field| {
            if (!field.encrypted) continue;

            const kept = for (will.fields) |each| {
                if (std.mem.eql(u8, each.name, field.name)) break each;
            } else continue;

            if (!kept.encrypted and !whole_will) {
                try said.append(arena, try std.fmt.allocPrint(
                    arena,
                    "{s}, {s}: its values will be kept in clear",
                    .{ was.name, field.label },
                ));
            }
        }
    }

    // The review lists up to 64 lines.
    return said.items[0..@min(said.items.len, 64)];
}

test "an update that stops sealing a type or a field says so" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const vault = @import("../../publr/model/vault.zig");
    const pesel: model.field.Def = .{
        .name = "pesel",
        .label = "PESEL",
        .kind = "string",
        .encrypted = true,
    };
    const pesel_clear: model.field.Def = .{
        .name = "pesel",
        .label = "PESEL",
        .kind = "string",
    };
    const now = [_]model.content_type.Def{
        .{
            .handle = "jobs.note",
            .name = "Case note",
            .vault = vault.system,
            .fields = &.{},
        },
        .{
            .handle = "jobs.candidate",
            .name = "Candidate",
            .fields = &.{pesel},
        },
        .{
            .handle = "jobs.gone",
            .name = "Gone",
            .vault = vault.system,
            .fields = &.{},
        },
    };
    const next = [_]model.content_type.Def{
        .{
            .handle = "jobs.note",
            .name = "Case note",
            .fields = &.{},
        },
        .{
            .handle = "jobs.candidate",
            .name = "Candidate",
            .fields = &.{pesel_clear},
        },
    };
    const said = try unseals_of(arena, &now, &next);

    try std.testing.expectEqual(@as(usize, 2), said.len);
    try std.testing.expectEqualStrings("Case note: its records will be kept in clear", said[0]);
    const field_said = "Candidate, PESEL: its values will be kept in clear";

    try std.testing.expectEqualStrings(field_said, said[1]);
    try std.testing.expectEqual(@as(usize, 0), (try unseals_of(arena, &next, &now)).len);
}
