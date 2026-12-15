//! Where official plugins come from: Publr's plugin server, or the folder or address
//! `PUBLR_PLUGIN_CATALOG` names. It holds `catalog.json` and the built modules it lists, and
//! apart from them each language's translation plugins: `translations/<locale>.json`, read
//! only when a language's translations are installed.
//! From the web, it is read in queued work only: pages answer the copy the `ai_catalog` job
//! keeps, looked at again when it is an hour old.
//!
//! From the web, a module is installed only when it is the one its version's manifest names
//! (its SHA-256 and size), and that manifest carries the signature of the plugins
//! repository's Publish workflow. A folder is the administrator's own and is read as it is.

const std = @import("std");
const sdk = @import("../../sdk.zig");
const model = @import("../../model.zig");
const environment = @import("../../lib/environment.zig");
const store = @import("../../store.zig");
const jobs = @import("../job.zig");
const http = @import("../http.zig");
const lifecycle = @import("../plugin/lifecycle.zig");
const signed_module = @import("catalog/signed.zig");
const catalog_version = model.catalog_version;

const Signed = signed_module.Signed;
const verified = signed_module.verified;

const Ctx = sdk.Ctx;
const Error = sdk.Error;

pub const variable = "PUBLR_PLUGIN_CATALOG";
pub const address_default = "https://plugins.publr.app";
const catalog_bytes_max: u32 = 64 << 10;
const manifest_bytes_max: u32 = 4 << 10;
const signature_len = std.crypto.sign.Ed25519.Signature.encoded_length;
/// The public half of the key the plugins repository's Publish workflow signs each version's
/// manifest with (`PLUGINS_SIGNING_KEY`).
pub const signing_key_hex = "c06a33babbbf9b8bd472a9479867f3b5184f33afdb13366d48c5780b4cf4a487";
/// How old a kept catalog may be before it is looked at again; one not reached, a minute.
const fresh_ms: i64 = 60 * 60 * 1000;
const retry_ms: i64 = 60 * 1000;
const kept_key = "plugin.catalog";

pub const Entry = struct {
    name: []const u8,
    label: []const u8 = "",
    summary: []const u8 = "",
    /// What it is not for, in its own words.
    scope: []const u8 = "",
    kind: []const u8 = "",
    version: []const u8 = "",
    /// The built module, relative to the catalog.
    module: []const u8 = "",
    /// The plugins it needs installed first, by name.
    requires: []const []const u8 = &.{},
    /// This version's signed manifest, relative to the catalog (`Signed`); its signature is
    /// beside it, in the same name and `.sig`.
    manifest: []const u8 = "",
    /// In a language's index: the plugin the translation plugin translates (`publr` for
    /// core's words).
    translates: []const u8 = "",
    /// A model provider's key, said before it is installed: the page where one is made, and
    /// what to do there. Only shown; the key is kept under the name the installed plugin
    /// declares.
    key_url: []const u8 = "",
    key_steps: []const []const u8 = &.{},
    /// Every version ever published, each with the Publr it needs: a file of its own beside
    /// its modules (`History`), read only to install it. Empty in a catalog from before
    /// versions were kept: the fields above are then its only version.
    history: []const u8 = "",
    /// The oldest Publr that runs any of its versions; empty when not said.
    runs_from: []const u8 = "",
    /// No version runs here: the oldest Publr that runs one. Set as the catalog is read.
    needs_publr: []const u8 = "",
};

/// A plugin's `history` file: every version the marketplace ever published of it.
pub const History = struct {
    versions: []const catalog_version.Version = &.{},
};

/// `entry` as the one of `versions` this Publr takes, or the one asked for by number
/// (`wanted`); with none it has no module, and `needs_publr` says what would run one. With no
/// versions listed, the entry is its own only version.
pub fn resolved(
    entry: Entry,
    versions: []const catalog_version.Version,
    wanted: []const u8,
) Entry {
    std.debug.assert(entry.name.len > 0);
    std.debug.assert(versions.len <= catalog_version.versions_max);

    if (versions.len == 0) {
        var only = entry;

        if (wanted.len > 0 and !std.mem.eql(u8, wanted, entry.version)) {
            only.module = "";
            only.manifest = "";
        }

        return only;
    }

    const running = @import("../../publr/version.zig").version;
    const picked = catalog_version.pick(versions, running, wanted);
    var taken = entry;

    if (picked.found) |version| {
        taken.version = version.version;
        taken.module = version.module;
        taken.manifest = version.manifest;
        taken.needs_publr = "";
    } else {
        taken.version = wanted;
        taken.module = "";
        taken.manifest = "";
        taken.needs_publr = picked.needs_publr;
    }

    return taken;
}

const history_bytes_max: u32 = 256 << 10;

/// The version of `entry` to install: read from its `history`, the newest this Publr runs or
/// the one `wanted` names. From the web, queued work only.
pub fn chosen(ctx: *Ctx, entry: Entry, wanted: []const u8) Error!Entry {
    std.debug.assert(entry.name.len > 0);
    std.debug.assert(wanted.len <= 64);

    return resolved(entry, try versions_of(ctx, entry), wanted);
}

/// Every version the marketplace ever published of `entry`, from its `history`; none in a
/// catalog from before versions were kept. From the web, queued work only.
fn versions_of(ctx: *Ctx, entry: Entry) Error![]const catalog_version.Version {
    std.debug.assert(entry.name.len > 0);

    if (entry.history.len == 0) {
        return &.{};
    }

    if (!inside(entry.history)) {
        return ctx.fail(no_module);
    }

    const from = source();
    const path = std.fs.path.join(ctx.arena, &.{ from, entry.history }) catch {
        return error.OutOfMemory;
    };
    const text = if (on_the_web(from))
        try fetched_text(ctx, .{
            .url = path,
            .what = try std.fmt.allocPrint(ctx.arena, "{s}'s list of versions", .{entry.name}),
            .bytes_max = history_bytes_max,
        })
    else
        std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(history_bytes_max)) catch {
            return ctx.fail(no_module);
        };
    // JSON at the edge: the list of versions from the plugins server or its folder.
    const history = std.json.parseFromSliceLeaky(History, ctx.arena, text, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return ctx.fail(no_module),
    };

    if (history.versions.len > catalog_version.versions_max) {
        return ctx.fail(no_module);
    }

    return history.versions;
}

/// The catalog's entry of that name; null when it has none.
pub fn entry_of(file: File, name: []const u8) ?Entry {
    std.debug.assert(name.len > 0);

    for (file.plugins) |entry| {
        if (std.mem.eql(u8, entry.name, name)) {
            return entry;
        }
    }

    return null;
}

/// Whether the module `hash` is the marketplace's own `version` of `entry`, as that version's
/// manifest names it: a plugin a site built itself may carry the same name. A folder is the
/// administrator's own, and everything in it theirs. From the web, queued work only.
pub fn published(ctx: *Ctx, entry: Entry, version: []const u8, hash: []const u8) Error!bool {
    std.debug.assert(entry.name.len > 0);
    std.debug.assert(hash.len == 64);

    const from = source();

    if (!on_the_web(from)) {
        return true;
    }

    // Dropped error: parsing allocates nothing; a version that is no number was never
    // published.
    _ = std.SemanticVersion.parse(version) catch return false;

    const url = try std.fmt.allocPrint(ctx.arena, "{s}/dist/{s}/{s}.json", .{
        from,
        entry.name,
        version,
    });
    const allocator = std.heap.page_allocator;
    const downloaded = try http.download(ctx, allocator, url, manifest_bytes_max);
    defer allocator.free(downloaded.buffer);

    if (downloaded.status == 404) {
        return false;
    }

    if (downloaded.status != 200) {
        return ctx.fail(unreachable_failure);
    }

    const text = try ctx.arena.dupe(u8, downloaded.bytes);
    // JSON at the edge: the signed manifest from the plugins server.
    const signed = std.json.parseFromSliceLeaky(Signed, ctx.arena, text, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return ctx.fail(unreachable_failure),
    };

    return std.mem.eql(u8, signed.sha256, hash);
}

pub const File = struct {
    plugins: []const Entry = &.{},
};

/// A language's translation plugins, `translations/<locale>.json`: one for each plugin
/// translated into it.
pub const Index = struct {
    translations: []const Entry = &.{},
};

const index_bytes_max: u32 = 256 << 10;

/// The translation plugins the marketplace has in `locale`; none when it has no index for
/// it or the index cannot be read. From the web, queued work only.
pub fn read_translations(ctx: *Ctx, locale: []const u8) Error!Index {
    std.debug.assert(locale.len > 0);

    if (!@import("../../sdk/plugin/translation_plugin.zig").valid_locale(locale)) {
        return .{};
    }

    const from = source();
    const name = std.fmt.allocPrint(ctx.arena, "translations/{s}.json", .{locale}) catch {
        return error.OutOfMemory;
    };
    const path = std.fs.path.join(ctx.arena, &.{ from, name }) catch return error.OutOfMemory;

    if (on_the_web(from)) {
        const text = fetched_text(ctx, .{
            .url = path,
            .what = "the list of translations",
            .bytes_max = index_bytes_max,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                ctx.failure = null;
                return .{};
            },
        };

        return index_of(ctx, text);
    }

    const limit: std.Io.Limit = .limited(index_bytes_max);
    const text = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, limit) catch {
        return .{};
    };

    return index_of(ctx, text);
}

fn index_of(ctx: *Ctx, text: []const u8) Index {
    std.debug.assert(text.len <= index_bytes_max);

    // JSON at the edge: the translations index from the plugins server or its folder.
    return std.json.parseFromSliceLeaky(Index, ctx.arena, text, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch .{};
}

pub const unreachable_failure: sdk.operation.Failure = .{
    .name = "CatalogUnreachable",
    .status = 502,
    .message = "The list of official plugins could not be reached",
};

const no_module: sdk.operation.Failure = .{
    .name = "NoModule",
    .status = 409,
    .message = "The catalog names no built module for it",
};

const not_signed: sdk.operation.Failure = .{
    .name = "NotSigned",
    .status = 502,
    .message = "The plugin's module is not the one Publr's plugin server signed",
};

/// The folder or address the catalog is read from.
pub fn source() []const u8 {
    std.debug.assert(variable.len > 0);

    const named = environment.get(variable) orelse "";

    return if (named.len == 0) address_default else named;
}

fn on_the_web(from: []const u8) bool {
    std.debug.assert(from.len > 0);

    return std.mem.startsWith(u8, from, "https://") or std.mem.startsWith(u8, from, "http://");
}

/// The catalog as last looked at, in a page's request: read at once from a folder; from the
/// web, the kept copy (`looking` while none is), a look queued when it is old.
pub const Kept = struct {
    at: i64 = 0,
    reached: bool = false,
    plugins: []const Entry = &.{},
    /// A look is on its way and nothing was kept before it.
    looking: bool = false,
    /// The host keeps this server offline: nothing is looked at.
    offline: bool = false,
};

pub fn kept(ctx: *Ctx) Error!Kept {
    std.debug.assert(fresh_ms > retry_ms);

    if (!on_the_web(source())) {
        const file = read(ctx) catch |err| {
            if (err == error.OutOfMemory) {
                return error.OutOfMemory;
            }

            ctx.failure = null;

            return .{};
        };

        return .{
            .at = ctx.now_ms,
            .reached = true,
            .plugins = file.plugins,
        };
    }

    if (ctx.outside.egress == .off) {
        return .{
            .offline = true,
        };
    }

    const text = try store.settings.get(ctx.db, ctx.arena, kept_key);
    // JSON at the edge: the catalog as its setting stores it.
    var found: Kept = if (text) |json| std.json.parseFromSliceLeaky(Kept, ctx.arena, json, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch .{} else .{};
    const age_max = if (found.reached) fresh_ms else retry_ms;
    const waiting = try store.job_queue.waiting_for(ctx.db, jobs.core, "ai_catalog");

    if (ctx.now_ms - found.at >= age_max and !waiting) {
        try jobs.enqueue(ctx, "ai_catalog", struct {}{});
    }

    found.looking = text == null;

    return found;
}

/// The `ai_catalog` job: the catalog read from Publr's plugin server and kept; one that
/// cannot be reached is kept as not reached, and looked at again a minute later.
pub fn refresh(ctx: *Ctx, in: struct {}) Error!void {
    std.debug.assert(ctx.job.len > 0);
    std.debug.assert(fresh_ms > retry_ms);

    _ = in;

    const file = read(ctx) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => blk: {
            ctx.failure = null;
            break :blk null;
        },
    };
    // JSON at the edge: the catalog as its setting stores it.
    const text = std.json.Stringify.valueAlloc(ctx.arena, Kept{
        .at = ctx.now_ms,
        .reached = file != null,
        .plugins = if (file) |found| found.plugins else &.{},
    }, .{}) catch return error.OutOfMemory;

    if (text.len > store.settings.value_len_max) {
        return ctx.fail(unreachable_failure);
    }

    try store.settings.set(ctx.db, kept_key, text, ctx.now_ms);
}

/// The catalog's entries, each marked when no version of it runs here; fails with
/// `unreachable_failure` when it cannot be read. From the web, queued work only.
pub fn read(ctx: *Ctx) Error!File {
    std.debug.assert(catalog_bytes_max > 0);

    const from = source();
    const path = std.fs.path.join(ctx.arena, &.{ from, "catalog.json" }) catch {
        return error.OutOfMemory;
    };
    const text = if (on_the_web(from))
        try fetched_text(ctx, .{
            .url = path,
            .what = "",
            .bytes_max = catalog_bytes_max,
        })
    else
        std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(catalog_bytes_max)) catch {
            return ctx.fail(unreachable_failure);
        };

    // JSON at the edge: the catalog file from the plugins server or its folder.
    const file = std.json.parseFromSliceLeaky(File, ctx.arena, text, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return ctx.fail(unreachable_failure),
    };
    const entries = ctx.arena.alloc(Entry, file.plugins.len) catch return error.OutOfMemory;

    const running = @import("../../publr/version.zig").version;

    for (file.plugins, entries) |listed, *entry| {
        entry.* = listed;

        if (!model.plugin_fit.new_enough(listed.runs_from, running)) {
            entry.needs_publr = listed.runs_from;
        }
    }

    return .{
        .plugins = entries,
    };
}

/// The entry's module, checked and staged as an upload is. From the web, only the module its
/// version's signed manifest names.
pub fn stage(ctx: *Ctx, entry: Entry) Error!lifecycle.Checked {
    std.debug.assert(entry.name.len > 0);

    if (entry.needs_publr.len > 0) {
        return ctx.fail(.{
            .name = "NeedsNewerPublr",
            .status = 409,
            .message = try std.fmt.allocPrint(
                ctx.arena,
                "{s}{s}{s} needs Publr {s} or later; this site runs {s}. Update Publr first.",
                .{
                    entry.name,
                    if (entry.version.len > 0) " " else "",
                    entry.version,
                    entry.needs_publr,
                    @import("../../publr/version.zig").version,
                },
            ),
        });
    }

    if (!inside(entry.module)) {
        return ctx.fail(no_module);
    }

    const from = source();
    const path = std.fs.path.join(ctx.arena, &.{ from, entry.module }) catch {
        return error.OutOfMemory;
    };

    if (!on_the_web(from)) {
        return lifecycle.stage(ctx, path, true);
    }

    if (!inside(entry.manifest)) {
        return ctx.fail(not_signed);
    }

    const manifest_url = std.fs.path.join(ctx.arena, &.{ from, entry.manifest }) catch {
        return error.OutOfMemory;
    };
    const signature_url = std.fmt.allocPrint(ctx.arena, "{s}.sig", .{manifest_url}) catch {
        return error.OutOfMemory;
    };
    const manifest = try fetched_text(ctx, .{
        .url = manifest_url,
        .what = try piece(ctx, entry, "signed manifest"),
        .bytes_max = manifest_bytes_max,
    });
    const signature = try fetched_text(ctx, .{
        .url = signature_url,
        .what = try piece(ctx, entry, "signature"),
        .bytes_max = signature_len,
    });
    const allocator = std.heap.page_allocator;
    const downloaded = try fetched(ctx, allocator, .{
        .url = path,
        .what = try piece(ctx, entry, "module"),
        .bytes_max = model.sandboxed_plugin.bytes_max,
    });
    defer allocator.free(downloaded.buffer);

    const proven = verified(ctx.arena, .{
        .entry = entry,
        .manifest = manifest,
        .signature = signature,
        .key_hex = signing_key_hex,
        .module = downloaded.bytes,
    }) catch return error.OutOfMemory;

    if (!proven) {
        return ctx.fail(not_signed);
    }

    const file = std.fmt.allocPrint(ctx.arena, "catalog-{s}.wasm", .{entry.name}) catch {
        return error.OutOfMemory;
    };
    const sandboxed = try lifecycle.sandboxed(ctx);

    _ = try sandboxed.receive(file, 0, downloaded.bytes, true);
    defer sandboxed.consume(file);

    const checked = try lifecycle.stage(ctx, file, false);

    // A module naming the Publr it was built with was judged by it as it was staged
    // (`plugin/fit.zig`); an older one only by the line it was built for.
    if (checked.manifest.minimum_publr.len == 0) {
        try built_for_here(ctx, entry, manifest);
    }

    return checked;
}

/// Refuses a module built for another Publr line: installed, it would call what this Publr
/// does not have, and only fail once called.
fn built_for_here(ctx: *Ctx, entry: Entry, manifest: []const u8) Error!void {
    std.debug.assert(entry.name.len > 0);
    std.debug.assert(manifest.len > 0);

    const running = @import("../../publr/version.zig").version;
    // JSON at the edge: the signed manifest downloaded with the module.
    const signed = std.json.parseFromSliceLeaky(Signed, ctx.arena, manifest, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return ctx.fail(not_signed),
    };

    if (model.release.same_line(signed.publr, running)) {
        return;
    }

    const built_for = if (signed.publr.len > 0) signed.publr else "an unnamed release";

    return ctx.fail(.{
        .name = "BuiltForOtherPublr",
        .status = 409,
        .message = try std.fmt.allocPrint(
            ctx.arena,
            "{s} {s} was built for Publr {s} and would not work on this site's Publr {s}. " ++
                "Publr's plugin server has no version of it for this release yet.",
            .{ entry.name, entry.version, built_for, running },
        ),
    });
}

/// A path in the catalog: relative, and never above it.
fn inside(path: []const u8) bool {
    return path.len > 0 and path.len <= 256 and !std.fs.path.isAbsolute(path) and
        std.mem.indexOf(u8, path, "..") == null;
}

/// One file of the plugin server's: its address, what it is for a person reading why an
/// install failed (`orders 0.3.2's module`; empty for the catalog itself), its size at most.
const Download = struct {
    url: []const u8,
    what: []const u8,
    bytes_max: u32,
};

fn piece(ctx: *Ctx, entry: Entry, part: []const u8) Error![]const u8 {
    std.debug.assert(entry.name.len > 0);
    std.debug.assert(part.len > 0);

    return std.fmt.allocPrint(ctx.arena, "{s} {s}'s {s}", .{
        entry.name,
        entry.version,
        part,
    }) catch error.OutOfMemory;
}

fn fetched_text(ctx: *Ctx, download: Download) Error![]const u8 {
    std.debug.assert(download.url.len > 0);
    std.debug.assert(download.bytes_max > 0);

    const allocator = std.heap.page_allocator;
    const downloaded = try fetched(ctx, allocator, download);
    defer allocator.free(downloaded.buffer);

    return ctx.arena.dupe(u8, downloaded.bytes) catch error.OutOfMemory;
}

/// What the download's address answered with 200, in `allocator`'s memory. Anything else
/// fails saying which file and what happened: the catalog as `CatalogUnreachable`, any other
/// file as `DownloadFailed`.
fn fetched(
    ctx: *Ctx,
    allocator: std.mem.Allocator,
    download: Download,
) Error!http.Downloaded {
    std.debug.assert(download.url.len > 0);
    std.debug.assert(download.bytes_max > 0);

    const url = download.url;
    const downloaded = http.download(ctx, allocator, url, download.bytes_max) catch |err| {
        if (err == error.OutOfMemory) {
            return error.OutOfMemory;
        }

        const said = if (ctx.failure) |failure| failure.message else @errorName(err);

        ctx.failure = null;

        return failed(ctx, download, said);
    };

    if (downloaded.status != 200 or downloaded.bytes.len == 0) {
        allocator.free(downloaded.buffer);

        const said = std.fmt.allocPrint(ctx.arena, "{s} answered {d}{s}", .{
            download.url,
            downloaded.status,
            if (downloaded.status == 200) " with nothing" else "",
        }) catch return error.OutOfMemory;

        return failed(ctx, download, said);
    }

    return downloaded;
}

fn failed(ctx: *Ctx, download: Download, said: []const u8) Error {
    std.debug.assert(download.url.len > 0);
    std.debug.assert(said.len > 0);

    if (download.what.len == 0) {
        return ctx.fail(.{
            .name = unreachable_failure.name,
            .status = unreachable_failure.status,
            .message = std.fmt.allocPrint(ctx.arena, "{s}: {s}", .{
                unreachable_failure.message,
                said,
            }) catch return error.OutOfMemory,
        });
    }

    return ctx.fail(.{
        .name = "DownloadFailed",
        .status = 502,
        .message = std.fmt.allocPrint(ctx.arena, "The list of official plugins was read, " ++
            "but {s} could not be downloaded from Publr's plugin server: {s}", .{
            download.what,
            said,
        }) catch return error.OutOfMemory,
    });
}

test "the catalog defaults to Publr's plugin server" {
    try std.testing.expect(on_the_web(address_default));
    try std.testing.expect(!on_the_web("/srv/plugins"));
    try std.testing.expect(!on_the_web("plugins"));
}

test "an entry is installed as the newest version this Publr runs, or one asked for" {
    const entry: Entry = .{
        .name = "blog",
        .version = "0.2.3",
        .module = "dist/blog/0.2.3.wasm",
        .history = "dist/blog/versions.json",
    };
    const versions = [_]catalog_version.Version{
        .{
            .version = "0.2.3",
            .module = "dist/blog/0.2.3.wasm",
            .manifest = "dist/blog/0.2.3.json",
            .minimum_publr = "0.1.0",
        },
        .{
            .version = "0.2.4",
            .module = "dist/blog/0.2.4.wasm",
            .manifest = "dist/blog/0.2.4.json",
            .minimum_publr = "99.0.0",
        },
    };
    const taken = resolved(entry, &versions, "");

    try std.testing.expectEqualStrings("0.2.3", taken.version);
    try std.testing.expectEqualStrings("dist/blog/0.2.3.json", taken.manifest);
    try std.testing.expectEqualStrings("", taken.needs_publr);

    const too_new = resolved(entry, &versions, "0.2.4");

    try std.testing.expectEqualStrings("", too_new.module);
    try std.testing.expectEqualStrings("99.0.0", too_new.needs_publr);

    const never = resolved(entry, &versions, "7.0.0");

    try std.testing.expectEqualStrings("", never.module);
    try std.testing.expectEqualStrings("", never.needs_publr);
}

test "an entry from before versions were kept is its own only version" {
    const old: Entry = .{
        .name = "pages",
        .version = "0.1.3",
        .module = "dist/pages/0.1.3.wasm",
    };

    try std.testing.expectEqualStrings("dist/pages/0.1.3.wasm", resolved(old, &.{}, "").module);
    const asked = resolved(old, &.{}, "0.1.3");

    try std.testing.expectEqualStrings("dist/pages/0.1.3.wasm", asked.module);
    try std.testing.expectEqualStrings("", resolved(old, &.{}, "0.1.2").module);
}

test {
    _ = signed_module;
}
