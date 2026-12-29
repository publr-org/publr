const std = @import("std");
const core = @import("p");

const sdk = core.sdk;
const store = core.store;
const content_types = core.operations.content_type;
const records = core.operations.record;
const taxonomies = core.operations.taxonomy;
const terms = core.operations.term;
const projects = core.operations.project;
const users = core.operations.user;
const saved_views = core.operations.view;
const conversation = core.operations.ai;
const sign_on = core.operations.sign_on;
const identities = core.operations.identity;
const sign_on_token = core.model.sign_on_token;
const SDK = core.registry.SDK;

const Ctx = sdk.Ctx;
const Error = sdk.Error;

pub const admin_email = "ada@example.com";
pub const shared_password = "correct horse battery";

/// The parity site's issuer. A sign-on token is good for a minute, so no printed one ever
/// redeems: parity signs a fresh one with this seed when it runs the example.
const issuer_seed: [32]u8 = @splat(7);

const page_definition =
    \\{"handle":"page","name":"Page","public":true,
    \\ "fields":[{"name":"title","label":"Title","kind":"string","validation":{"required":true}}]}
;
const second_document = "{\"title\":\"Hello, world\",\"body\":\"<p>Second.</p>\"}";
const edited_document = "{\"title\":\"Hello, world\",\"body\":\"<p>Edited.</p>\"}";
const referring_document = "{\"title\":\"See also\",\"related\":[\"" ++
    records.example_id ++ "\"]}";
const tags_definition =
    \\{"handle":"tags","name":"Tags","title_field":"name",
    \\ "fields":[{"name":"name","label":"Name","kind":"string","validation":{"required":true}}]}
;

/// Everything the printed examples name: Ada, the admin every `--as` points at; an editor
/// who can sign in; an invited account holding the documented token; the `post` and `page`
/// types; the issuer `sign_on` trusts; a live record that anyone may read and that has a
/// revision behind it, a second live record with edits parked in `pending`, and a draft
/// still waiting to be published, and a live record with a change scheduled on it.
pub fn fill(ctx: *Ctx, dir: []const u8) Error!void {
    std.debug.assert(ctx.caller == .system);
    std.debug.assert(ctx.db.transaction_depth == 0);

    const admin_id = try fill_site(ctx);

    try fill_users(ctx);

    ctx.caller = .{
        .user = .{
            .id = admin_id,
            .roles = &.{"admin"},
        },
    };

    try fill_types(ctx);
    try fill_records(ctx);
    try fill_taxonomies(ctx);
    try fill_media(ctx);
    try fill_views(ctx);
    try fill_sign_on(ctx);
    try fill_identities(ctx);
    try fill_plugins(ctx, dir);
    try fill_internal(ctx);
    try fill_devices(ctx, admin_id);
    try fill_conversations(ctx, admin_id);
    _ = try SDK.dispatch(ctx, core.operations.secret.Set, core.operations.secret.Set.example);
    try fill_apps(ctx, dir);

    const custom = core.operations.custom_fields;
    _ = try SDK.dispatch(ctx, custom.Update, .{
        .group = "user",
        .definition = custom.Destination.user.definition(),
    });
}

/// The modules the plugin examples and the world add, beside the database's folder:
/// `greeter-0.2.0.wasm` for `plugin add`, and the copies the world adds from.
pub fn upload_plugins(io: std.Io, dir: []const u8) !void {
    std.debug.assert(dir.len > 0);
    std.debug.assert(std.fs.path.isAbsolute(dir));

    var folder = try std.Io.Dir.cwd().openDir(io, dir, .{});
    defer folder.close(io);

    const files = [_]struct {
        name: []const u8,
        bytes: []const u8,
    }{
        .{
            .name = "greeter-0.2.0.wasm",
            .bytes = @embedFile("sandboxed_plugin_greeter_next"),
        },
        .{
            .name = "world-greeter.wasm",
            .bytes = @embedFile("sandboxed_plugin_greeter"),
        },
        .{
            .name = "world-greeter-next.wasm",
            .bytes = @embedFile("sandboxed_plugin_greeter_next"),
        },
        .{
            .name = "world-farewell.wasm",
            .bytes = @embedFile("sandboxed_plugin_farewell"),
        },
        .{
            .name = "world-shelf.wasm",
            .bytes = @embedFile("sandboxed_plugin_shelf"),
        },
    };

    for (files) |file| {
        try folder.writeFile(io, .{
            .sub_path = file.name,
            .data = file.bytes,
        });
    }

    try folder.writeFile(io, .{
        .sub_path = "harbour.png",
        .data = &tiny_png,
    });
}

/// `greeter` enabled, updated to 0.2.0 and rolled back, with 0.2.0 offered again; `farewell`
/// added and disabled; `shelf` uninstalled with one item, its item type in the trash, for
/// `plugin erase_data` and `restore_data`. Adding from a path is the local operator's.
fn fill_plugins(ctx: *Ctx, dir: []const u8) Error!void {
    std.debug.assert(ctx.caller == .user);
    std.debug.assert(ctx.sandboxed_plugins != null);

    const plugin_operations = core.operations.plugin;
    const admin = ctx.caller;
    const greeter = try path_in(ctx, dir, "world-greeter.wasm");
    const next = try path_in(ctx, dir, "world-greeter-next.wasm");

    ctx.caller = .system;
    _ = try SDK.dispatch(ctx, plugin_operations.Add, .{
        .file = greeter,
    });
    _ = try SDK.dispatch(ctx, plugin_operations.Add, .{
        .file = try path_in(ctx, dir, "world-farewell.wasm"),
    });
    _ = try SDK.dispatch(ctx, plugin_operations.Add, .{
        .file = try path_in(ctx, dir, "world-shelf.wasm"),
    });
    ctx.caller = admin;
    _ = try SDK.dispatch(ctx, plugin_operations.Enable, .{
        .names = &.{"shelf"},
    });
    _ = try SDK.dispatch(ctx, records.Create, .{
        .type = "shelf.item",
        .document = try document_of(ctx, "{\"title\":\"Mug\"}"),
    });
    _ = try SDK.dispatch(ctx, plugin_operations.Remove, .{
        .name = "shelf",
        .trash = &.{"type:shelf.item"},
    });
    _ = try SDK.dispatch(ctx, plugin_operations.Enable, .{
        .names = &.{"greeter"},
    });
    ctx.caller = .system;
    _ = try SDK.dispatch(ctx, plugin_operations.Add, .{
        .file = next,
    });
    ctx.caller = admin;
    _ = try SDK.dispatch(ctx, plugin_operations.Update, .{
        .name = "greeter",
    });
    _ = try SDK.dispatch(ctx, plugin_operations.Rollback, .{
        .name = "greeter",
    });
    ctx.caller = .system;
    _ = try SDK.dispatch(ctx, plugin_operations.Add, .{
        .file = next,
    });
    ctx.caller = admin;

    // One greeting, for `plugin log`'s example: greeter logs the note it greeted with.
    _ = try SDK.call_json(ctx, "greeter.greet", "{\"note\":\"hi\"}");

    // One refusal for the error log's example: a plugin that is not there.
    const refused = SDK.dispatch(ctx, plugin_operations.Disable, .{
        .names = &.{"nowhere"},
    });

    std.debug.assert(std.meta.isError(refused));
}

/// A document written here as JSON, as the value an operation takes.
fn document_of(ctx: *Ctx, text: []const u8) Error!sdk.operation.Json {
    std.debug.assert(text.len > 0);
    std.debug.assert(text[0] == '{');

    return sdk.operation.Json.from_text(ctx.arena, text);
}

fn path_in(ctx: *Ctx, dir: []const u8, name: []const u8) Error![]const u8 {
    std.debug.assert(name.len > 0);

    return std.fs.path.join(ctx.arena, &.{ dir, name }) catch error.OutOfMemory;
}

/// The taxonomies the examples name: `topics` (hierarchical, with a published root, a
/// published child of it, a published term with pending edits and a draft, under the ids
/// the examples print) and `tags`, flat and empty, for the delete example.
fn fill_taxonomies(ctx: *Ctx) Error!void {
    std.debug.assert(ctx.caller == .user);
    std.debug.assert(terms.example_parent_id.len == store.terms.id_len);

    _ = try SDK.dispatch(ctx, taxonomies.Create, .{
        .definition = taxonomies.example_definition,
    });
    _ = try SDK.dispatch(ctx, taxonomies.Create, .{
        .definition = try core.model.content_type.read(ctx.arena, tags_definition),
    });

    try term_with_id(ctx, terms.example_parent_id, "Technology", null);
    _ = try SDK.dispatch(ctx, terms.Publish, .{
        .id = terms.example_parent_id,
    });
    try term_with_id(ctx, terms.example_id, "Engineering", terms.example_parent_id);
    _ = try SDK.dispatch(ctx, terms.Publish, .{
        .id = terms.example_id,
    });
    try term_with_id(ctx, terms.example_changed_id, "Design", null);
    _ = try SDK.dispatch(ctx, terms.Publish, .{
        .id = terms.example_changed_id,
    });
    _ = try SDK.dispatch(ctx, terms.Save, .{
        .id = terms.example_changed_id,
        .document = try document_of(ctx, "{\"name\":\"Product design\"}"),
    });
    try term_with_id(ctx, terms.example_draft_id, "Drafted", null);
}

/// Create a term and give it the id the examples name.
fn term_with_id(ctx: *Ctx, id: []const u8, name: []const u8, parent: ?[]const u8) Error!void {
    std.debug.assert(ctx.caller == .user);
    std.debug.assert(id.len == store.terms.id_len);

    const document = std.fmt.allocPrint(ctx.arena, "{{\"name\":\"{s}\"}}", .{name}) catch {
        return error.OutOfMemory;
    };
    const created = try SDK.dispatch(ctx, terms.Create, .{
        .taxonomy = "topics",
        .document = try document_of(ctx, document),
        .parent = parent,
    });

    try store.terms.rename(ctx.db, created.id, id);
}

/// The library the media examples name: one published file under the example's id and
/// key, with alt text and a credit, and a folder under `media.example_folder_id`.
fn fill_media(ctx: *Ctx) Error!void {
    std.debug.assert(ctx.caller == .user);

    const media = core.operations.media;
    const item = media.library.example_item;

    std.debug.assert(item.id.len == store.records.id_len);

    const created = try SDK.dispatch(ctx, records.Create, .{
        .type = "media",
        .document = try document_of(ctx, "{\"title\":\"Harbour at dawn\"," ++
            "\"alt\":\"Fishing boats\",\"credit\":\"Ada\",\"focal_y\":40}"),
    });

    _ = try SDK.dispatch(ctx, records.Publish, .{
        .id = created.id,
    });

    try store.records.rename(ctx.db, created.id, item.id);
    try store.media.insert(ctx.db, .{
        .record = item.id,
        .filename = item.filename,
        .mime_type = item.mime_type,
        .size = @intCast(item.size),
        .width = 2400,
        .height = 1600,
        .storage_key = item.key,
        .hash = "9f2c9f2c9f2c9f2c9f2c9f2c9f2c9f2c9f2c9f2c9f2c9f2c9f2c9f2c9f2c9f2c",
        .private = false,
        .created_at = ctx.now_ms,
    });

    const folder = try terms.published(ctx, .{
        .taxonomy = "media_folders",
        .document = try document_of(ctx, "{\"name\":\"Photos\"}"),
    });

    try store.terms.rename(ctx.db, folder.id, media.serve.example_folder_id);

    // What `/media/upload` would have left for the `media upload` example.
    ctx.files.?.write(.incoming, "u7f3a9c2e1", &tiny_png) catch return error.Unavailable;
    // The library file itself, for `media read`: an image is never read larger, so one pixel
    // is enough to resize and convert.
    ctx.files.?.write(.files, item.key, &tiny_png) catch return error.Unavailable;
}

/// A one-pixel PNG: the file the media examples add.
pub const tiny_png = [_]u8{
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48,
    0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00,
    0x00, 0x90, 0x77, 0x53, 0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41, 0x54, 0x08,
    0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00, 0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D,
    0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
};

/// The view the examples name, Ada's.
fn fill_views(ctx: *Ctx) Error!void {
    std.debug.assert(ctx.caller == .user);
    std.debug.assert(saved_views.Get.example.id.len == store.views.id_len);

    const created = try SDK.dispatch(ctx, saved_views.Create, saved_views.Create.example);

    try store.views.rename(ctx.db, created.id, saved_views.Get.example.id);
}

/// What the `ai` examples name: Ada's conversation under the documented id, its turn
/// running.
fn fill_conversations(ctx: *Ctx, admin_id: []const u8) Error!void {
    std.debug.assert(admin_id.len > 0);
    std.debug.assert(conversation.example_id.len == store.ai_conversations.id_len);

    const id = try store.ai_conversations.insert(ctx.db, ctx.io, ctx.arena, .{
        .user_id = admin_id,
        .prompt = conversation.example_prompt,
        .provider = "scripted",
        .model = "",
        .scope = "production",
    }, ctx.now_ms);

    try store.ai_conversations.rename(ctx.db, id, conversation.example_id);
}

/// What the `device` examples name: a request waiting under the documented user code, one
/// approved under the documented device code, and Ada's device under the documented id.
fn fill_devices(ctx: *Ctx, admin_id: []const u8) Error!void {
    std.debug.assert(admin_id.len > 0);

    const people = core.operations.device.people;
    const expires_at = ctx.now_ms + core.model.device.request_lifetime_ms;
    const approved_code = "BCDF-GHJK";

    _ = try store.device_requests.insert(ctx.db, .{
        .code_hash = @as([32]u8, @splat(1)),
        .user_code = people.example_code,
        .name = "An agent on Ada's laptop",
        .scope = "production",
        .expires_at = expires_at,
    }, ctx.now_ms);
    _ = try store.device_requests.insert(ctx.db, .{
        .code_hash = core.operations.device.hash_of(core.operations.device.example_device_code),
        .user_code = approved_code,
        .name = "An agent on Ada's laptop",
        .scope = "production",
        .expires_at = expires_at,
    }, ctx.now_ms);
    _ = try store.device_requests.decide(ctx.db, .{
        .user_code = approved_code,
        .state = "approved",
        .scope = "production",
        .user_id = admin_id,
    }, ctx.now_ms);

    try fill_client(ctx, admin_id);

    const created = try store.devices.create(ctx.db, ctx.io, ctx.arena, .{
        .user_id = admin_id,
        .name = "An agent on Ada's laptop",
        .scope = "production",
    }, ctx.now_ms);
    var rename = try ctx.db.prepare("UPDATE devices SET id = ?1 WHERE id = ?2");
    defer rename.finalize();

    try rename.bind_text(1, people.example_device_id);
    try rename.bind_text(2, created.device.id);
    try rename.exec();
}

/// An MCP client's request approved under the code `device exchange`'s example trades.
fn fill_client(ctx: *Ctx, admin_id: []const u8) Error!void {
    std.debug.assert(admin_id.len > 0);

    const oauth = core.operations.device.oauth;
    const user_code = "CDFG-HJKL";

    _ = try store.device_requests.insert(ctx.db, .{
        .code_hash = core.operations.device.hash_of(oauth.example_code),
        .user_code = user_code,
        .name = "Cursor",
        .scope = "production",
        .expires_at = ctx.now_ms + core.model.device.request_lifetime_ms,
        .client_id = oauth.example_client_id,
        .redirect_uri = oauth.example_redirect,
        .code_challenge = oauth.example_challenge,
    }, ctx.now_ms);
    _ = try store.device_requests.decide(ctx.db, .{
        .user_code = user_code,
        .state = "approved",
        .scope = "production",
        .user_id = admin_id,
    }, ctx.now_ms);
}

/// The app the `apps` examples name, `www`, with the page they read and the one they remove.
fn fill_apps(ctx: *Ctx, dir: []const u8) Error!void {
    std.debug.assert(dir.len > 0);

    const zon = ".{ .name = \"www\", .mount = .{ .path = \"/\" } }\n";
    const files = [_]struct {
        path: []const u8,
        data: []const u8,
    }{
        .{
            .path = "apps/www/app.zon",
            .data = zon,
        },
        .{
            .path = "apps/www/content/index.publr",
            .data = "<h1>Hi</h1>\n",
        },
        .{
            .path = "apps/www/content/old.publr",
            .data = "<h1>Old</h1>\n",
        },
        .{
            .path = "data/builds/guestbook.log",
            .data = "{\n  \"enabled\": [\"guestbook\"]\n}\n",
        },
    };
    var root = std.Io.Dir.cwd().openDir(ctx.io, dir, .{}) catch return error.Unavailable;
    defer root.close(ctx.io);

    root.createDirPath(ctx.io, "apps/www/content") catch return error.Unavailable;
    root.createDirPath(ctx.io, "data/builds") catch return error.Unavailable;

    for (files) |file| {
        root.writeFile(ctx.io, .{
            .sub_path = file.path,
            .data = file.data,
        }) catch {
            return error.Unavailable;
        };
    }
}

/// Greeter's visit the internal examples name.
fn fill_internal(ctx: *Ctx) Error!void {
    const internal = core.operations.internal;
    const scope: store.internal_records.Scope = .{
        .plugin = "greeter",
        .app = "",
        .kind = "visit",
    };

    std.debug.assert(internal.Get.example.id.len == store.internal_records.id_len);
    std.debug.assert(ctx.db.transaction_depth == 0);

    try store.internal_records.insert_as(
        ctx.db,
        scope,
        internal.Get.example.id,
        try internal.Get.example_out.document.to_text(ctx.arena),
        ctx.now_ms,
    );
    try store.internal_record_values.replace(ctx.db, internal.Get.example.id, &.{
        .{
            .field = "name",
            .value = "Ada",
        },
    });
}

fn fill_site(ctx: *Ctx) Error![]const u8 {
    std.debug.assert(ctx.caller == .system);
    std.debug.assert(admin_email.len > 0);

    const created = try SDK.dispatch(ctx, projects.Init, .{
        .email = admin_email,
        .display_name = "Ada",
        .password = shared_password,
    });

    std.debug.assert(created.user_id.len > 0);

    return created.user_id;
}

fn fill_users(ctx: *Ctx) Error!void {
    std.debug.assert(ctx.caller == .system);
    std.debug.assert(users.SetPassword.example.token.len == users.password_token_len);

    _ = try SDK.dispatch(ctx, users.Create, .{
        .email = "editor@example.com",
        .display_name = "Editor",
        .password = shared_password,
        .roles = &.{"editor"},
    });

    const invited = try SDK.dispatch(ctx, users.Create, .{
        .email = "invited@example.com",
        .display_name = "Invited",
        .password_link = true,
    });

    const token_hash = users.hash_token(users.SetPassword.example.token) orelse unreachable;
    const expires_at = ctx.now_ms + users.password_link_lifetime_ms;

    try store.users.set_password_token(ctx.db, invited.user_id, token_hash, expires_at);
}

fn fill_types(ctx: *Ctx) Error!void {
    std.debug.assert(ctx.caller == .user);
    std.debug.assert(content_types.example_definition.fields.len > 0);

    _ = try SDK.dispatch(ctx, content_types.Create, .{
        .definition = content_types.example_definition,
    });
    _ = try SDK.dispatch(ctx, content_types.Create, .{
        .definition = try core.model.content_type.read(ctx.arena, page_definition),
    });

    // The page's own status and transition the `flow` examples remove.
    const flow = core.operations.flow;

    _ = try SDK.dispatch(ctx, flow.AddStatus, .{
        .type = "page",
        .label = "In review",
    });
    _ = try SDK.dispatch(ctx, flow.Add, .{
        .type = "page",
        .label = "Send back",
        .from = &.{"published"},
        .to = "draft",
    });
}

fn fill_records(ctx: *Ctx) Error!void {
    std.debug.assert(ctx.caller == .user);
    std.debug.assert(records.example_changed_id.len == store.records.id_len);

    try record_with_id(ctx, records.example_id);
    _ = try SDK.dispatch(ctx, records.Publish, .{
        .id = records.example_id,
    });
    _ = try SDK.dispatch(ctx, records.Save, .{
        .id = records.example_id,
        .document = try document_of(ctx, second_document),
    });
    _ = try SDK.dispatch(ctx, records.Publish, .{
        .id = records.example_id,
    });

    try record_with_id(ctx, records.example_changed_id);
    _ = try SDK.dispatch(ctx, records.Publish, .{
        .id = records.example_changed_id,
    });
    _ = try SDK.dispatch(ctx, records.Save, .{
        .id = records.example_changed_id,
        .document = try document_of(ctx, edited_document),
    });

    try record_with_id(ctx, records.example_draft_id);
    // A contributor's publish waiting on the draft, for `record decline_request`.
    try store.records.ask(ctx.db, records.example_draft_id, "publish", null);

    // Live with edits, their publish scheduled (entry 1) and a draft kept on that change: for
    // `record unschedule`, `run_scheduled`, `reschedule`, `save_version`,
    // `save_into_scheduled` and `publish_version`.
    try record_with_id(ctx, records.example_scheduled_id);
    _ = try SDK.dispatch(ctx, records.Publish, .{
        .id = records.example_scheduled_id,
    });
    _ = try SDK.dispatch(ctx, records.Save, .{
        .id = records.example_scheduled_id,
        .document = try document_of(ctx, edited_document),
    });

    const scheduled = try SDK.dispatch(ctx, records.TransitionAt, .{
        .id = records.example_scheduled_id,
        .transition = "publish",
        .at = scheduled_at,
    });

    _ = try SDK.dispatch(ctx, records.SaveVersion, .{
        .id = records.example_scheduled_id,
        .version = scheduled.entry,
        .document = try document_of(ctx, scheduled_draft),
    });

    const referring = try SDK.dispatch(ctx, records.Create, .{
        .type = "post",
        .document = try document_of(ctx, referring_document),
    });

    _ = try SDK.dispatch(ctx, records.Publish, .{
        .id = referring.id,
    });
}

/// When the scheduled record's change goes live: far enough ahead that the queue never runs it.
const scheduled_at: i64 = 4_102_444_800_000;
/// The draft kept on that change.
const scheduled_draft = "{\"title\":\"Hello, later\",\"body\":\"<p>Edited again.</p>\"}";

/// Create a post and give it the id the examples name, so `--id a1b2...` resolves.
fn record_with_id(ctx: *Ctx, id: []const u8) Error!void {
    std.debug.assert(ctx.caller == .user);
    std.debug.assert(id.len == store.records.id_len);

    const created = try SDK.dispatch(ctx, records.Create, .{
        .type = "post",
        .document = try document_of(ctx, records.example_document),
    });

    try store.records.rename(ctx.db, created.id, id);
}

/// The issuer the `sign_on` examples name, holding the parity key instead of the printed one.
fn fill_sign_on(ctx: *Ctx) Error!void {
    std.debug.assert(ctx.caller == .user);
    std.debug.assert(sign_on.Configure.example.audience.len > 0);

    const public_hex = sign_on_token.public_key_hex(issuer_seed) catch return error.Invalid;

    _ = try SDK.dispatch(ctx, sign_on.Configure, .{
        .issuer = sign_on.Configure.example.issuer,
        .public_key = &public_hex,
        .audience = sign_on.Configure.example.audience,
    });
}

/// The identity the `identity` examples name, linked to Ada; `identity link` names another.
fn fill_identities(ctx: *Ctx) Error!void {
    std.debug.assert(ctx.caller == .user);
    std.debug.assert(identities.example_in.verified);

    const example = identities.example_in;

    _ = try SDK.dispatch(ctx, identities.Link, .{
        .user = admin_email,
        .provider = example.provider,
        .id = example.id,
        .email = example.email,
        .verified = example.verified,
    });
}

/// The printed `sign_on redeem` command with its token replaced by one the parity issuer
/// signed just now for Ada.
pub fn fresh_sign_on(
    arena: std.mem.Allocator,
    printed: []const []const u8,
    now_ms: i64,
) ![]const []const u8 {
    std.debug.assert(printed.len > 1);
    std.debug.assert(now_ms > 0);

    const arguments = try arena.dupe([]const u8, printed);
    const token = try sign_on_token.sign(arena, issuer_seed, .{
        .aud = sign_on.Configure.example.audience,
        .sub = admin_email,
        .exp = now_ms + @divTrunc(sign_on_token.lifetime_ms, 2),
        .jti = "parity",
    });

    for (arguments[0 .. arguments.len - 1], 0..) |argument, index| {
        if (std.mem.eql(u8, argument, "--token")) {
            arguments[index + 1] = token;

            return arguments;
        }
    }

    return error.MissingToken;
}
