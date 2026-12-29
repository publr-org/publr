//! What one operation's example names beyond the world every example runs in (`world.zig`):
//! a plugin, a person's keys, a run under way. Made only for that operation's site, so no
//! other example answers differently for it. Branches and merges are made by the binary
//! itself, as a person makes them (`copies.zig`).
const std = @import("std");
const core = @import("p");
const world = @import("world.zig");

const sdk = core.sdk;
const store = core.store;
const operations = core.operations;
const model = core.model;
const SDK = core.registry.SDK;

const Ctx = sdk.Ctx;
const Error = sdk.Error;

const Need = struct {
    /// An operation's name, or the start of several.
    of: []const u8,
    fill: *const fn (ctx: *Ctx, dir: []const u8, name: []const u8) Error!void,
};

const needs = [_]Need{
    .{
        .of = "work.",
        .fill = fill_work,
    },
    .{
        .of = "notification.now",
        .fill = fill_work,
    },
    .{
        .of = "access.",
        .fill = fill_access,
    },
    .{
        .of = "access.rule_changed",
        .fill = fill_rule,
    },
    .{
        .of = "settings.",
        .fill = fill_settings,
    },
    .{
        .of = "site_script.",
        .fill = fill_site_scripts,
    },
    .{
        .of = "connection.",
        .fill = fill_connections,
    },
    .{
        .of = "approval.",
        .fill = fill_approvals,
    },
    .{
        .of = "identity.",
        .fill = fill_sign_in_links,
    },
    .{
        .of = "encryption.",
        .fill = fill_encryption,
    },
    .{
        .of = "health.large_images",
        .fill = fill_large_image,
    },
    .{
        .of = "job.run",
        .fill = fill_job,
    },
    .{
        .of = "media.take",
        .fill = fill_taken_file,
    },
    .{
        .of = "record.take_sealed",
        .fill = fill_taken_letter,
    },
    .{
        .of = "apps.load",
        .fill = fill_random_page,
    },
    .{
        .of = "plugin.translations",
        .fill = fill_polish,
    },
    .{
        .of = "preset.apply",
        .fill = fill_no_app,
    },
    .{
        .of = "vault.",
        .fill = fill_vaults,
    },
};

/// Adds to the filled world what the example of `name` needs of its own.
pub fn fill(ctx: *Ctx, dir: []const u8, name: []const u8) Error!void {
    std.debug.assert(ctx.caller == .user);
    std.debug.assert(std.mem.indexOfScalar(u8, name, '.') != null);

    for (needs) |need| {
        if (std.mem.startsWith(u8, name, need.of)) {
            try need.fill(ctx, dir, name);
        }
    }
}

/// A fixture plugin added from its module and enabled, asking granted what it asks.
fn install(ctx: *Ctx, dir: []const u8, comptime name: []const u8) Error!void {
    std.debug.assert(ctx.caller == .user);
    comptime std.debug.assert(name.len > 0);

    const file = std.fs.path.join(ctx.arena, &.{ dir, name ++ ".wasm" }) catch {
        return error.OutOfMemory;
    };

    try write_file(ctx, file, @embedFile("sandboxed_plugin_" ++ name));

    const admin = ctx.caller;

    ctx.caller = .system;
    defer ctx.caller = admin;

    _ = try SDK.dispatch(ctx, operations.plugin.Add, .{
        .file = file,
    });
    ctx.caller = admin;
    _ = try SDK.dispatch(ctx, operations.plugin.Enable, .{
        .names = &.{name},
    });
}

fn write_file(ctx: *Ctx, path: []const u8, data: []const u8) Error!void {
    std.debug.assert(std.fs.path.isAbsolute(path));
    std.debug.assert(data.len > 0);

    std.Io.Dir.cwd().writeFile(ctx.io, .{
        .sub_path = path,
        .data = data,
    }) catch |err| {
        std.debug.print("parity: {s} not written: {t}\n", .{ path, err });

        return error.Unavailable;
    };
}

/// One statement of the world's own: an id the examples print in place of the one made.
fn rename(ctx: *Ctx, comptime sql: []const u8, id: []const u8, made: []const u8) Error!void {
    std.debug.assert(id.len > 0);
    std.debug.assert(made.len > 0);

    var update = try ctx.db.prepare(sql);
    defer update.finalize();

    try update.bind_text(1, id);
    try update.bind_text(2, made);
    try update.exec();
}

/// The run the `work` examples and the bell's name, number 7, 120 pages in.
fn fill_work(ctx: *Ctx, _: []const u8, _: []const u8) Error!void {
    std.debug.assert(ctx.now_ms > 0);

    const run = try store.background_work.start(ctx.db, .{
        .label = "Rebuilding pages",
        .cause = "Template edited: content/post.publr",
        .owner = "",
        .total = 4300,
        .now_ms = ctx.now_ms - std.time.ms_per_min,
    });
    var update = try ctx.db.prepare("UPDATE background_work SET id = 7 WHERE id = ?1");
    defer update.finalize();

    std.debug.assert(run > 0);

    try update.bind_int(1, run);
    try update.exec();
    try store.background_work.step(ctx.db, 7, 120, 4300, ctx.now_ms);
}

/// The access row the examples name, scheduled for a role.
fn fill_access(ctx: *Ctx, _: []const u8, name: []const u8) Error!void {
    const access = operations.access;

    std.debug.assert(access.Give.example.record.len > 0);

    if (std.mem.eql(u8, name, access.Give.name)) {
        return;
    }

    const given = try SDK.dispatch(ctx, access.Give, access.Give.example);

    try rename(
        ctx,
        "UPDATE access SET id = ?1 WHERE id = ?2",
        access.Remove.example.id,
        given.access.id,
    );
}

/// `restock`, whose rule the example names.
fn fill_rule(ctx: *Ctx, dir: []const u8, _: []const u8) Error!void {
    std.debug.assert(dir.len > 0);

    try install(ctx, dir, "restock");
}

/// The settings set the examples name, with a first value saved.
fn fill_settings(ctx: *Ctx, _: []const u8, name: []const u8) Error!void {
    const settings = operations.settings;

    std.debug.assert(settings.Define.example.definition.fields.len > 0);

    // Its own example makes the set.
    if (std.mem.eql(u8, name, settings.Define.name)) {
        return;
    }

    _ = try SDK.dispatch(ctx, settings.Define, settings.Define.example);
    _ = try SDK.dispatch(ctx, settings.Save, .{
        .name = settings.Define.example.definition.name,
        .values = settings.Get.example_out.values,
    });
}

/// `sampler`, whose scripts the examples name; `site_script pages` finds its pixel on a page
/// only once it is filled in and approved.
fn fill_site_scripts(ctx: *Ctx, dir: []const u8, name: []const u8) Error!void {
    std.debug.assert(name.len > 0);

    try install(ctx, dir, "sampler");

    if (!std.mem.eql(u8, name, "site_script.pages")) {
        return;
    }

    _ = try SDK.call_json(ctx, "site_script.set", "{\"plugin\":\"sampler\",\"script\":" ++
        "\"pixel\",\"values\":[{\"name\":\"account\",\"value\":\"AC-1234\"}]}");
    _ = try SDK.call_json(ctx, "site_script.approve", "{\"plugin\":\"sampler\"," ++
        "\"script\":\"pixel\"}");
}

/// `calendar` with the owner's OAuth app set, and for `connection remove` already connecting.
fn fill_connections(ctx: *Ctx, dir: []const u8, name: []const u8) Error!void {
    std.debug.assert(name.len > 0);

    try install(ctx, dir, "calendar");

    for ([_][]const u8{ "CALENDAR_CLIENT_ID", "CALENDAR_CLIENT_SECRET" }) |secret| {
        _ = try SDK.dispatch(ctx, operations.secret.Set, .{
            .name = secret,
            .value = "parity",
        });
    }

    if (std.mem.eql(u8, name, "connection.remove")) {
        _ = try SDK.call_json(ctx, "connection.finish", "{\"plugin\":\"calendar\",\"name\":" ++
            "\"calendar\",\"code\":\"4/0AbC\",\"verifier\":\"0123456789abcdef\"," ++
            "\"return_url\":\"https://admin.example.com/auth/calendar/calendar/back\"}");
    }
}

/// What Ada's agent asked for: `courier` reaching its domain, waiting for her.
fn fill_approvals(ctx: *Ctx, dir: []const u8, _: []const u8) Error!void {
    const waiting = "0190a1b2c3d40001a1b2c3d4";

    std.debug.assert(waiting.len == store.approvals.id_len);

    try install(ctx, dir, "courier");

    const made = try store.approvals.open_for(ctx.db, ctx.io, ctx.arena, .{
        .user_id = ctx.caller.user.id,
        .device_id = operations.device.people.example_device_id,
        .device_name = "Claude Code on Ada's laptop",
    }, ctx.now_ms);

    _ = try store.approvals.add(ctx.db, made, .{
        .plugin = "courier",
        .key = "http.fetch",
        .sentence = "Send requests to api.example.com",
        .input = "{\"name\":\"courier\",\"key\":\"http.fetch\",\"on\":true," ++
            "\"domains\":[\"api.example.com\"]}",
    });
    try in_place(
        ctx,
        &.{
            "UPDATE approval_items SET approval_id = ?1 WHERE approval_id = ?2",
            "UPDATE approvals SET id = ?1 WHERE id = ?2",
        },
        waiting,
        made,
    );
}

/// The rows of one id moved to another, parent and children in one write.
fn in_place(
    ctx: *Ctx,
    comptime statements: []const []const u8,
    id: []const u8,
    made: []const u8,
) Error!void {
    comptime std.debug.assert(statements.len > 1);
    std.debug.assert(ctx.db.transaction_depth == 0);

    var transaction = try ctx.db.transaction();
    errdefer transaction.rollback();

    try ctx.db.exec("PRAGMA defer_foreign_keys = ON");

    inline for (statements) |statement| {
        try rename(ctx, statement, id, made);
    }

    try transaction.commit();
}

/// `doorman`, which emails sign-in links, and the link the printed code is for: only its
/// hash is kept, so the code printed is as good as one made now.
fn fill_sign_in_links(ctx: *Ctx, dir: []const u8, name: []const u8) Error!void {
    const links = operations.identity.links;
    const example = links.UseLink.example;

    std.debug.assert(example.code.len == links.code_len);

    const asks = [_][]const u8{ links.Ask.name, links.SignInLink.name, links.UseLink.name };

    for (asks) |one| {
        if (std.mem.eql(u8, one, name)) {
            break;
        }
    } else {
        return;
    }

    try install(ctx, dir, "doorman");

    var hash: [store.sign_in_codes.hash_len]u8 = undefined;

    std.crypto.hash.sha2.Sha256.hash(example.code, &hash, .{});
    try store.sign_in_codes.put(ctx.db, &hash, .{
        .provider = example.provider,
        .value = world.admin_email,
        .asked = true,
        .expires_at = ctx.now_ms + std.time.ms_per_hour,
    });
}

/// `secret.key` encrypted with the passkey the `decrypt` example names.
fn fill_encryption(ctx: *Ctx, _: []const u8, _: []const u8) Error!void {
    const secret = operations.secret;
    const key = try secret.key_of(ctx, .make) orelse return error.Unavailable;
    const key_dir = try secret.key_dir(ctx) orelse return error.Unavailable;
    const credential = "c_HS-FItshV0xxg3t--ZBC";
    const answer = "q1w2e3r4t5y6u7i8o9p0a1s2d3f4g5h6j7k8l9z0x1c";
    const prf = secret.site_key.decoded(ctx.arena, answer) orelse return error.Invalid;

    std.debug.assert(prf.len == secret.site_key.prf_len);

    // Where `serve` keeps a key decrypted; the server the example asks starts without it.
    var opened: ?model.secrets.Key = null;
    const holder = ctx.opened_key;

    ctx.opened_key = &opened;
    defer ctx.opened_key = holder;

    try secret.site_key.add(ctx, key_dir, key, credential, "c2FsdA", prf);
}

/// `courier`, whose job the example runs, and the file its request is answered from.
fn fill_job(ctx: *Ctx, dir: []const u8, _: []const u8) Error!void {
    std.debug.assert(ctx.caller == .user);

    try install(ctx, dir, "courier");

    const path = try std.fs.path.join(ctx.arena, &.{ dir, "answers.json" });

    try write_file(ctx, path, "[{\"url\":\"https://api.example.com/*\",\"body\":\"{}\"}]\n");
}

/// What the `media take` and `record take_sealed` examples name as sent.
const upload_token = "a1b2c3d4e5f6a7b8c9d0";

/// `jobs`, and the CV a visitor sent it.
fn fill_taken_file(ctx: *Ctx, dir: []const u8, _: []const u8) Error!void {
    std.debug.assert(ctx.files != null);

    try install(ctx, dir, "jobs");
    ctx.files.?.write(.incoming, upload_token, "%PDF-1.7\n") catch return error.Unavailable;
}

/// `jobs`, and the letter its sender's browser sealed.
fn fill_taken_letter(ctx: *Ctx, dir: []const u8, _: []const u8) Error!void {
    std.debug.assert(ctx.files != null);

    try install(ctx, dir, "jobs");

    const bytes = try model.sealed_record.seal(
        ctx.arena,
        @splat(5),
        @splat(2),
        "jobs.letter",
        "{\"body\":\"I would like the job.\"}",
    );

    ctx.files.?.write(.incoming, upload_token, bytes) catch return error.Unavailable;
}

const large_image_id = "0190a1b2c3d4000fa1b2c3d4";

/// An image large enough to be listed, of its own: the printed id is a small one's here.
fn fill_large_image(ctx: *Ctx, _: []const u8, _: []const u8) Error!void {
    const large_images = operations.health.large_images;
    const shown = large_images.LargeImages.example_out.images[0];

    std.debug.assert(shown.size > 10 << 20);

    try large_images.fixture.add(ctx.db, .{
        .record = large_image_id,
        .filename = shown.filename,
        .mime_type = "image/jpeg",
        .size = shown.size,
    });
}

/// The page whose random number `apps load` warns of.
fn fill_random_page(ctx: *Ctx, dir: []const u8, _: []const u8) Error!void {
    std.debug.assert(dir.len > 0);

    const path = try std.fs.path.join(ctx.arena, &.{ dir, "apps/www/content/index.publr" });

    try write_file(ctx, path, "<h1>{Math.random()}</h1>\n");
}

/// Publr itself in Polish: a site with a language.
fn fill_polish(ctx: *Ctx, dir: []const u8, _: []const u8) Error!void {
    std.debug.assert(dir.len > 0);

    try install(ctx, dir, "language_publr_pl");
}

/// A site with no app yet: a preset brings its own, and refuses one of its name.
fn fill_no_app(ctx: *Ctx, dir: []const u8, _: []const u8) Error!void {
    std.debug.assert(std.fs.path.isAbsolute(dir));

    const app = try std.fs.path.join(ctx.arena, &.{ dir, "apps/www" });

    std.Io.Dir.cwd().deleteTree(ctx.io, app) catch return error.Unavailable;
}

/// The key every `vault` example names, one browser's.
const person_key = "5f1c0a9e2b7d4c3a8e6f1b2c3d4e5f60";
const chat_vault = "chat.conversations";
const chat_id = "0190a1b2c3d40002a1b2c3d4";
const ann_id = "0190a1b2c3d40001a1b2c3d4";
const recruiter = "recruiting_recruiter";

/// Ada and Ann, each with a browser's key, in one chat's vault (`chat`), and both holding the
/// key of a role that opens an application's (`recruiting`).
fn fill_vaults(ctx: *Ctx, dir: []const u8, name: []const u8) Error!void {
    std.debug.assert(ann_id.len == chat_id.len);

    const role_key = !std.mem.eql(u8, name, "vault.set_role_key");
    const ada = ctx.caller.user.id;

    try install(ctx, dir, "chat");
    try install(ctx, dir, "recruiting");

    const ann = try SDK.dispatch(ctx, operations.user.Create, .{
        .email = "ann@example.com",
        .display_name = "Ann",
        .password = world.shared_password,
        .roles = &.{recruiter},
    });

    try in_place(
        ctx,
        &.{
            "UPDATE user_roles SET user_id = ?1 WHERE user_id = ?2",
            "UPDATE users SET id = ?1 WHERE id = ?2",
        },
        ann_id,
        ann.user_id,
    );

    const chat = try std.fmt.allocPrint(
        ctx.arena,
        "{{\"title\":\"Ann and Ada\",\"first\":\"{s}\",\"second\":\"{s}\"}}",
        .{ ann_id, ada },
    );
    const opened = try SDK.dispatch(ctx, operations.record.Create, .{
        .type = "chat.chat",
        .document = try sdk.operation.Json.from_text(ctx.arena, chat),
    });

    try store.records.rename(ctx.db, opened.id, chat_id);

    if (role_key) {
        _ = try store.role_keys.make(ctx.db, .{
            .role = recruiter,
            .public_key = "BEx3…",
            .made_by = ada,
            .made_at = ctx.now_ms,
        });
        try store.role_keys.put_vault_role(ctx.db, .{
            .vault = "recruiting.applications",
            .instance = chat_id,
            .role = recruiter,
            .wrapped = "BBq9…",
            .holder = person_key,
            .added_by = ada,
            .added_at = ctx.now_ms,
        });
    }

    for ([_][]const u8{ ada, ann_id }) |person| {
        try fill_holder(ctx, person, role_key);
    }
}

/// A person's browser key, the chat's key wrapped for it and, with `role_key`, the role's.
fn fill_holder(ctx: *Ctx, person: []const u8, role_key: bool) Error!void {
    std.debug.assert(person.len > 0);
    std.debug.assert(person_key.len == 32);

    try store.person_keys.put(ctx.db, .{
        .user_id = person,
        .key_id = person_key,
        .public_key = "BEx3…",
        .locked = "parity",
        .credential = "parity",
        .salt = "parity",
        .created_at = ctx.now_ms,
    });
    try store.vault_members.put(ctx.db, chat_vault, chat_id, .{
        .user_id = person,
        .key_id = person_key,
        .wrapped = "BBq9…",
        .added_by = person,
        .added_at = ctx.now_ms,
    });

    if (role_key) {
        try store.role_keys.hold(ctx.db, .{
            .role = recruiter,
            .user_id = person,
            .key_id = person_key,
            .wrapped = "BBq9…",
            .by = person,
            .at = ctx.now_ms,
        });
    }
}

/// A merge state kept under the hash an example prints.
pub fn rename_state(ctx: *Ctx, printed: []const u8, made: []const u8) Error!void {
    std.debug.assert(!std.mem.eql(u8, printed, made));

    try rename(ctx, "UPDATE merge_states SET hash = ?1 WHERE hash = ?2", printed, made);
}
