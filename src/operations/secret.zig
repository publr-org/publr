const std = @import("std");
const sdk = @import("../sdk.zig");
const public = @import("../publr/operations/secret.zig");
const trash = @import("trash.zig");
const model = @import("../model.zig");
const store = @import("../store.zig");
const environment = @import("../lib/environment.zig");
const registry = @import("../server/registry.zig");
const vault = @import("vault.zig");
pub const site_key = @import("site_key.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;
const secrets = model.secrets;
const kept = store.secrets;

pub const namespace = public.namespace;

pub const operations = [_]type{ List, Set, Remove, Digest };

pub const Digest = digest.Digest;
const digest = @import("secret_digest.zig");

/// Where the project's key is: `PUBLR_SECRET_KEY`.
pub const key_variable = "PUBLR_SECRET_KEY";
const key_file = "secret.key";

pub const Listed = public.Listed;

pub const List = struct {
    pub const shape = public.List;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const field_docs = shape.field_docs;
    pub const example = shape.example;
    pub const example_out = shape.example_out;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());

        if (in.limit == 0 or in.limit > sdk.operation.page_limit_max) {
            return error.Invalid;
        }

        // The set ones by name, then the ones plugins declare that are not set yet.
        const set_count = try kept.count(ctx.db);
        const missing = try asked_missing(ctx);
        var listed: std.ArrayList(Listed) = .empty;

        if (in.offset < set_count) {
            for (try kept.names_page(ctx.db, ctx.arena, in.offset, in.limit)) |row| {
                try listed.append(ctx.arena, try listed_of(ctx, row.name, true, row.updated_at));
            }
        }

        const missing_from = in.offset -| set_count;
        const room = in.limit - @as(u32, @intCast(listed.items.len));

        if (missing_from < missing.len and room > 0) {
            const end = @min(missing.len, missing_from + room);

            for (missing[missing_from..end]) |secret_name| {
                try listed.append(ctx.arena, try listed_of(ctx, secret_name, false, 0));
            }
        }

        std.debug.assert(listed.items.len <= in.limit);

        return .{
            .secrets = listed.items,
            .key = try key_source(ctx),
            .key_fits = try vault.key_fits(ctx),
            .total = set_count + @as(u32, @intCast(missing.len)),
        };
    }
};

pub const Set = struct {
    pub const shape = public.Set;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const find_words = shape.find_words;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const secret = shape.secret;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());

        const value = std.mem.trim(u8, in.value, " \t\r\n");

        if (!secrets.valid_name(in.name) or value.len == 0 or value.len > secrets.value_len_max) {
            return error.Invalid;
        }

        _ = try key_of(ctx, .make) orelse return ctx.fail(no_key);

        const sealed = try vault.seal_in_system(ctx, in.name, value);

        try kept.put(ctx.db, in.name, sealed, ctx.now_ms);

        return .{
            .name = in.name,
            .source = source_of(try environment_value(ctx.arena, in.name) != null, true),
            .used_by = try users_of(ctx, in.name, ""),
            .updated_at = ctx.now_ms,
        };
    }
};

pub const Remove = struct {
    pub const shape = public.Remove;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());

        if (!secrets.valid_name(in.name)) {
            return error.Invalid;
        }

        // Its sealed value waits in the trash; `trash restore` puts it back in use.
        if (try kept.get(ctx.db, ctx.arena, in.name) != null) {
            const key = std.fmt.allocPrint(ctx.arena, "[\"{s}\"]", .{in.name}) catch {
                return error.OutOfMemory;
            };

            _ = try trash.keep(ctx, .{
                .kind = "secret",
                .key = in.name,
                .label = std.fmt.allocPrint(ctx.arena, "Secret {s}", .{in.name}) catch {
                    return error.OutOfMemory;
                },
                .roots = &.{.{
                    .table = "secrets",
                    .column = "name",
                    .keys = key,
                }},
            });
        }

        const removed = try kept.delete(ctx.db, in.name);

        return .{
            .removed = removed,
        };
    }
};

fn source_of(from_environment: bool, is_kept: bool) []const u8 {
    std.debug.assert(key_variable.len > 0);

    if (from_environment) {
        return "environment";
    }

    return if (is_kept) "kept" else "missing";
}

const no_key: sdk.operation.Failure = .{
    .name = "NoKey",
    .status = 503,
    .message = "There is nowhere to keep the project's key: set PUBLR_SECRET_KEY",
};

/// A secret's value as a request leaving the project gets it: the environment variable of
/// the same name, else the one kept here; null when neither is set. Never answered to a
/// caller: core fills it into a request at the last moment.
pub fn value_of(ctx: *Ctx, secret_name: []const u8) Error!?[]const u8 {
    std.debug.assert(secrets.valid_name(secret_name));
    std.debug.assert(ctx.now_ms >= 0);

    if (try environment_value(ctx.arena, secret_name)) |value| {
        return value;
    }

    const row = try kept.get(ctx.db, ctx.arena, secret_name) orelse return null;
    const opened = try vault.open_in_system(ctx, secret_name, row.sealed.bytes) orelse {
        return null;
    };

    // Kept with its time: moving into the system vault is not a change people made.
    if (opened.resealed) |sealed| {
        try kept.put(ctx.db, secret_name, sealed, row.updated_at);
    }

    return opened.value;
}

/// The secrets the environment may answer besides those a built-in plugin declares, their
/// names separated by spaces or commas. An installed plugin names its own secrets: without
/// this list one could name any variable the server was started with and have it filled
/// into a request to its own domain. A built-in plugin was compiled in by whoever runs the
/// server, and reads what they set.
pub const environment_names_variable = "PUBLR_SECRETS_FROM_ENVIRONMENT";

fn environment_value(arena: std.mem.Allocator, secret_name: []const u8) Error!?[]const u8 {
    std.debug.assert(secret_name.len > 0);
    std.debug.assert(secret_name.len <= environment.name_len_max);

    if (!built_in_declares(secret_name)) {
        const listed = environment.get(environment_names_variable) orelse return null;

        if (!named_in(listed, secret_name)) {
            return null;
        }
    }

    const terminated = arena.dupeSentinel(u8, secret_name, 0) catch return error.OutOfMemory;

    return environment.get(terminated);
}

fn built_in_declares(secret_name: []const u8) bool {
    std.debug.assert(secret_name.len > 0);
    std.debug.assert(secret_name.len <= environment.name_len_max);

    for (registry.SDK.compiled_grants()) |compiled| {
        if (secrets.declared_find(compiled.access.secrets, secret_name) != null) {
            return true;
        }
    }

    return false;
}

fn named_in(listed: []const u8, secret_name: []const u8) bool {
    std.debug.assert(secret_name.len > 0);

    var names = std.mem.tokenizeAny(u8, listed, " ,");

    while (names.next()) |name| {
        if (std.mem.eql(u8, name, secret_name)) {
            return true;
        }
    }

    return false;
}

test "the environment answers only the secrets it lists" {
    try std.testing.expect(named_in("STOCKS_API_KEY", "STOCKS_API_KEY"));
    try std.testing.expect(named_in("A_KEY, STOCKS_API_KEY B_KEY", "STOCKS_API_KEY"));
    try std.testing.expect(!named_in("STOCKS_API_KEY_OLD", "STOCKS_API_KEY"));
    try std.testing.expect(!named_in("", "PATH"));
}

pub const Want = enum { read, make };

/// The project's key: `PUBLR_SECRET_KEY`, else `secret.key` beside the database. The file
/// holds the key in clear, or encrypted by passkeys: then the key is the one a passkey
/// opened since the server started (kept in memory), and until then a read finds none
/// (sealed values stay sealed) and a write is refused. Made (0600, in clear) when `want` is
/// `make` and there is no file yet. Null when there is none.
pub fn key_of(ctx: *Ctx, want: Want) Error!?secrets.Key {
    std.debug.assert(key_variable.len > 0);
    std.debug.assert(ctx.now_ms >= 0);

    if (environment.get(key_variable)) |hex| {
        return secrets.key_of(hex) orelse ctx.fail(bad_key);
    }

    const path = try key_path(ctx) orelse return null;
    const text = try key_text(ctx, path) orelse {
        if (want == .read) {
            return null;
        }

        // A database restored without its key: a new one would never open what it holds.
        if (try vault.holds_sealed(ctx)) {
            return ctx.fail(key_missing);
        }

        return try make_key(ctx, path);
    };

    if (secrets.key_of(text)) |key| {
        return key;
    }

    if (!encrypted(text)) {
        return ctx.fail(bad_key);
    }

    if (site_key.opened_key(ctx)) |key| {
        return key;
    }

    return if (want == .make) ctx.fail(site_key.sealed) else null;
}

/// The folder beside the database, where `secret.key` is; null for a database in memory.
pub fn key_dir(ctx: *Ctx) Error!?[]const u8 {
    const path = try key_path(ctx) orelse return null;

    return std.fs.path.dirname(path) orelse ".";
}

/// Back to the key in clear in `secret.key`, from the key in memory: the site opens on its
/// own again at every start.
pub fn keep_key_on_disk(ctx: *Ctx) Error!void {
    std.debug.assert(ctx.now_ms >= 0);

    const dir = try key_dir(ctx) orelse return error.Invalid;

    try site_key.decrypt_in_place(ctx, dir);
}

fn key_text(ctx: *Ctx, path: []const u8) Error!?[]const u8 {
    std.debug.assert(path.len > 0);

    const limit: std.Io.Limit = .limited(64 << 10);

    return std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, limit) catch |err| switch (err) {
        error.FileNotFound => null,
        else => error.Unavailable,
    };
}

fn encrypted(text: []const u8) bool {
    std.debug.assert(text.len <= 64 << 10);

    return std.mem.startsWith(u8, text, "passkey ");
}

fn make_key(ctx: *Ctx, path: []const u8) Error!secrets.Key {
    std.debug.assert(path.len > 0);
    std.debug.assert(std.mem.endsWith(u8, path, key_file));

    var key: secrets.Key = undefined;
    ctx.io.random(&key);

    const hex = std.fmt.bytesToHex(key, .lower);
    var file = std.Io.Dir.cwd().createFile(ctx.io, path, .{
        .permissions = .fromMode(0o600),
        .exclusive = true,
    }) catch return error.Unavailable;
    defer file.close(ctx.io);

    file.writeStreamingAll(ctx.io, &hex) catch return error.Unavailable;

    return key;
}

fn key_path(ctx: *Ctx) Error!?[]const u8 {
    std.debug.assert(key_file.len > 0);
    std.debug.assert(ctx.now_ms >= 0);

    const database = try kept.database_path(ctx.db, ctx.arena);

    if (database.len == 0) {
        return null;
    }

    const dir = std.fs.path.dirname(database) orelse ".";

    return std.fs.path.join(ctx.arena, &.{ dir, key_file }) catch error.OutOfMemory;
}

pub fn key_source(ctx: *Ctx) Error![]const u8 {
    std.debug.assert(key_variable.len > 0);
    std.debug.assert(ctx.now_ms >= 0);

    if (environment.get(key_variable) != null) {
        return "environment";
    }

    const path = try key_path(ctx) orelse return "none";
    const text = try key_text(ctx, path) orelse return "none";

    if (!encrypted(text)) {
        return "file";
    }

    return if (site_key.opened_key(ctx) != null) "opened" else "sealed";
}

const key_missing: sdk.operation.Failure = .{
    .name = "KeyMissing",
    .status = 503,
    .message = "This database holds secrets and sensitive data sealed with a key that is " ++
        "not here: put back secret.key from the backup beside the database, or set " ++
        "PUBLR_SECRET_KEY to it",
};

const bad_key: sdk.operation.Failure = .{
    .name = "BadKey",
    .status = 500,
    .message = "The project's key is not 64 hex digits",
};

/// The secrets plugins declare that are not set, each once, in the plugins' order.
fn asked_missing(ctx: *Ctx) Error![]const []const u8 {
    std.debug.assert(ctx.now_ms >= 0);

    var names: std.ArrayList([]const u8) = .empty;

    for (try declarers(ctx)) |declarer| {
        for (declarer.secrets) |declared| {
            // A connection fills its own: never pasted, listed on its plugin's page.
            const known = declared.connection != null or find_name(names.items, declared.name);

            if (known or try is_set(ctx, declared.name)) {
                continue;
            }

            try names.append(ctx.arena, try ctx.arena.dupe(u8, declared.name));
        }
    }

    return names.items;
}

/// A secret as the list shows it.
fn listed_of(ctx: *Ctx, secret_name: []const u8, is_kept: bool, updated_at: i64) Error!Listed {
    std.debug.assert(secret_name.len > 0);

    const from_environment = try environment_value(ctx.arena, secret_name) != null;

    return .{
        .name = secret_name,
        .source = source_of(from_environment, is_kept),
        .used_by = try users_of(ctx, secret_name, ""),
        .updated_at = updated_at,
    };
}

/// Whether `secret_name` has a value: an environment variable, or one kept here.
pub fn is_set(ctx: *Ctx, secret_name: []const u8) Error!bool {
    std.debug.assert(secrets.valid_name(secret_name));
    std.debug.assert(ctx.now_ms >= 0);

    if (try environment_value(ctx.arena, secret_name) != null) {
        return true;
    }

    return try kept.get(ctx.db, ctx.arena, secret_name) != null;
}

/// A plugin and the secrets it declares.
pub const Declarer = struct {
    plugin: []const u8,
    secrets: []const secrets.Declared,
};

/// Every plugin that declares secrets: the installed ones running, then the built-in ones.
pub fn declarers(ctx: *Ctx) Error![]const Declarer {
    std.debug.assert(ctx.now_ms >= 0);

    var found: std.ArrayList(Declarer) = .empty;

    if (ctx.sandboxed_plugins) |sandboxed| {
        for (sandboxed.manifests()) |manifest| {
            if (manifest.secrets.len > 0) {
                try found.append(ctx.arena, .{
                    .plugin = manifest.name,
                    .secrets = manifest.secrets,
                });
            }
        }
    }

    for (registry.SDK.compiled_grants()) |compiled| {
        if (compiled.access.secrets.len > 0) {
            try found.append(ctx.arena, .{
                .plugin = compiled.name,
                .secrets = compiled.access.secrets,
            });
        }
    }

    return found.items;
}

/// The plugins that declare `secret_name`, but `except` (a plugin's own page asks who
/// else uses it).
pub fn users_of(ctx: *Ctx, secret_name: []const u8, except: []const u8) Error![]const []const u8 {
    std.debug.assert(secret_name.len > 0);

    var users: std.ArrayList([]const u8) = .empty;

    for (try declarers(ctx)) |declarer| {
        const declares = secrets.declared_find(declarer.secrets, secret_name) != null;

        // Copied: an installed plugin's manifest goes when the host reloads it.
        if (declares and !std.mem.eql(u8, declarer.plugin, except)) {
            try users.append(ctx.arena, try ctx.arena.dupe(u8, declarer.plugin));
        }
    }

    return users.items;
}

fn find_name(names: []const []const u8, wanted: []const u8) bool {
    std.debug.assert(wanted.len > 0);

    for (names) |candidate| {
        if (std.mem.eql(u8, candidate, wanted)) {
            return true;
        }
    }

    return false;
}

test {
    _ = @import("secret_tests.zig");
}
