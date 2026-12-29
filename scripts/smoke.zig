const std = @import("std");
const large_media = @import("smoke/large_media.zig");

/// The most a command prints that smoke reads: the agents guide, the longest, with room.
const output_bytes_max: u32 = 256 << 10;
/// An admin page, sprite included.
const page_bytes_max: u32 = 1 << 20;
const startup_attempts_max: u32 = 50;
const startup_wait_ms: u32 = 100;

pub fn main(init: std.process.Init) !u8 {
    var iterator = try init.minimal.args.iterateAllocator(init.arena.allocator());

    _ = iterator.next();

    const binary_arg = iterator.next() orelse return error.MissingBinaryPath;
    const bare_arg = iterator.next() orelse return error.MissingBinaryPath;
    const work_dir = iterator.next() orelse return error.MissingWorkDir;
    const module_arg = iterator.next() orelse return error.MissingPlugin;
    const fixtures_arg = iterator.next() orelse return error.MissingPlugin;
    const native_arg = iterator.next() orelse return error.MissingBinaryPath;
    const installable_arg = iterator.next() orelse return error.MissingPlugin;
    // From build.zig.zon, which a release rewrites.
    const version = iterator.next() orelse return error.MissingVersion;
    const arena = init.arena.allocator();
    const module = try std.Io.Dir.cwd().realPathFileAlloc(init.io, module_arg, arena);
    const binary = try std.Io.Dir.cwd().realPathFileAlloc(init.io, binary_arg, arena);
    const bare = try std.Io.Dir.cwd().realPathFileAlloc(init.io, bare_arg, arena);
    const fixtures = try std.Io.Dir.cwd().realPathFileAlloc(init.io, fixtures_arg, arena);
    const native = try std.Io.Dir.cwd().realPathFileAlloc(init.io, native_arg, arena);
    const installable = try std.Io.Dir.cwd().realPathFileAlloc(init.io, installable_arg, arena);

    std.debug.assert(std.fs.path.isAbsolute(binary));
    std.debug.assert(std.fs.path.isAbsolute(work_dir));

    try std.Io.Dir.cwd().deleteTree(init.io, work_dir);
    try std.Io.Dir.cwd().createDirPath(init.io, work_dir);

    const check = [_][]const u8{ "heartbeat", "check", "--echo", "smoke" };
    const admin_check = [_][]const u8{ "--as-admin", "heartbeat", "check" };

    // A build that is no release says `+dev.<commit>` after it.
    const version_line = try std.fmt.allocPrint(arena, "publr {s}", .{version});

    try expect_contains(init, binary, work_dir, &.{"--version"}, version_line);
    try @import("smoke/no_site.zig").expect_no_site(init, binary, work_dir);
    try expect_auth(init, binary, work_dir);
    try expect_contains(init, binary, work_dir, &check, "\"echo\": \"smoke\"");
    try expect_contains(init, binary, work_dir, &admin_check, "\"caller\": \"system\"");
    try expect_contains(init, binary, work_dir, &.{"--help"}, "heartbeat check");
    try expect_namespaces(init, binary, work_dir);
    try expect_contains(init, bare, work_dir, &.{"agents"}, "publr plugin build --name");
    try expect_starter(init, bare, work_dir);
    try expect_contains(init, bare, work_dir, &.{"--help"}, "first `publr find");
    try expect_contains(init, bare, work_dir, &.{"--commands"}, "content_type get --type <text>");
    const sandboxed = @import("smoke/sandboxed_plugins.zig");

    try sandboxed.expect_sandboxed_plugins(init, binary, work_dir, module);
    try sandboxed.expect_plugin_build(init, bare, work_dir, fixtures, module);
    try expect_build(init, binary, work_dir, "smoke@example.com");
    try expect_serve(init, binary, work_dir, version);
    try expect_bare(init, bare, work_dir);
    try expect_apps_folder(init, bare, work_dir);
    const native_plugins = @import("smoke/native_plugins.zig");

    try native_plugins.expect_native_admin(init, native, work_dir, installable);
    try @import("smoke/devices.zig").expect_devices(init, binary, work_dir);
    try @import("smoke/ai.zig").expect_ai(init, binary, work_dir);
    try @import("smoke/browser.zig").expect_browser(init, binary, work_dir);
    try @import("smoke/record_form.zig").expect_form(init, binary, work_dir);
    try @import("smoke/updates.zig").expect_updates(init, binary, work_dir);
    try @import("smoke/transient.zig").expect_transient(init, binary, work_dir, module);
    try @import("smoke/memory.zig").expect_small(init, binary, work_dir, module);

    std.debug.print("smoke: ok\n", .{});

    return 0;
}

pub fn run_publr(
    init: std.process.Init,
    binary: []const u8,
    work_dir: []const u8,
    args: []const []const u8,
) !std.process.RunResult {
    std.debug.assert(args.len < 16);
    std.debug.assert(binary.len > 0);

    var argv: [17][]const u8 = undefined;
    argv[0] = binary;

    for (args, 0..) |arg, index| argv[index + 1] = arg;

    return std.process.run(init.arena.allocator(), init.io, .{
        .argv = argv[0 .. args.len + 1],
        .cwd = .{
            .path = work_dir,
        },
        .stdout_limit = .limited(output_bytes_max),
        .stderr_limit = .limited(output_bytes_max),
    });
}

fn expect_output(
    init: std.process.Init,
    binary: []const u8,
    work_dir: []const u8,
    args: []const []const u8,
    expected: []const u8,
) !void {
    const result = try run_publr(init, binary, work_dir, args);

    std.debug.assert(expected.len > 0);
    std.debug.assert(args.len > 0);

    if (!std.mem.eql(u8, result.stdout, expected)) {
        std.debug.print("smoke: {s}: expected {s}, got {s}{s}\n", .{
            args[0],
            expected,
            result.stdout,
            result.stderr,
        });
        return error.SmokeFailed;
    }
}

pub fn expect_contains(
    init: std.process.Init,
    binary: []const u8,
    work_dir: []const u8,
    args: []const []const u8,
    needle: []const u8,
) !void {
    const result = try run_publr(init, binary, work_dir, args);

    std.debug.assert(needle.len > 0);
    std.debug.assert(args.len > 0);

    if (std.mem.indexOf(u8, result.stdout, needle) == null) {
        std.debug.print("smoke: {s}: missing {s} in {s}{s}\n", .{
            args[0],
            needle,
            result.stdout,
            result.stderr,
        });
        return error.SmokeFailed;
    }
}

/// `create` (`--as <admin> record|term create ...`) answering `needle`, then published by
/// its id: status changes only by transition.
fn expect_published(
    init: std.process.Init,
    binary: []const u8,
    work_dir: []const u8,
    create: []const []const u8,
    needle: []const u8,
) !void {
    std.debug.assert(create.len > 3);
    std.debug.assert(needle.len > 0);

    const result = try run_publr(init, binary, work_dir, create);
    const key = "\"id\": \"";
    const found = std.mem.indexOf(u8, result.stdout, key);

    if (std.mem.indexOf(u8, result.stdout, needle) == null or found == null) {
        std.debug.print("smoke: {s}: missing {s} in {s}{s}\n", .{
            create[2],
            needle,
            result.stdout,
            result.stderr,
        });
        return error.SmokeFailed;
    }

    const at = found.? + key.len;
    const end = std.mem.indexOfScalarPos(u8, result.stdout, at, '"') orelse {
        return error.SmokeFailed;
    };
    const publish = [_][]const u8{
        create[0], create[1], create[2], "publish", "--id", result.stdout[at..end],
    };

    try expect_contains(init, binary, work_dir, &publish, "\"status\": \"published\"");
}

fn expect_auth(init: std.process.Init, binary: []const u8, work_dir: []const u8) !void {
    std.debug.assert(binary.len > 0);
    std.debug.assert(work_dir.len > 0);

    const email = "smoke@example.com";
    const password = "smoke test pass";
    const setup = [_][]const u8{
        "project", "init", "--email", email, "--display_name", "Smoke", "--password", password,
    };
    const setup_again = [_][]const u8{
        "project",        "init", "--email",    "x@example.com",
        "--display_name", "X",    "--password", password,
    };
    const login = [_][]const u8{ "user", "sign_in", "--email", email, "--password", password };
    const wrong = [_][]const u8{
        "user", "sign_in", "--email", email, "--password", "wrong wrong wrong",
    };
    const list = [_][]const u8{ "--as", "smoke@example.com", "user", "list" };
    const denied = [_][]const u8{ "user", "list" };
    const generated = [_][]const u8{
        "--as", email, "user", "create", "--email", "gen@example.com", "--display_name", "Gen",
    };
    const invited = [_][]const u8{
        "--as",            email,
        "user",            "create",
        "--email",         "new@example.com",
        "--display_name",  "New",
        "--password_link", "true",
    };
    const relink = [_][]const u8{
        "--as", email, "user", "password_link", "--user", "new@example.com",
    };
    const forged = [_][]const u8{
        "user", "set_password", "--token", &@as([64]u8, @splat('0')), "--password", password,
    };

    try expect_contains(init, binary, work_dir, &setup, "\"roles\": [\n    \"admin\"");
    try expect_failure(init, binary, work_dir, &setup_again, "conflict");
    try expect_contains(init, binary, work_dir, &login, "\"token\": \"");
    try expect_failure(init, binary, work_dir, &wrong, "wrong email or password");
    try expect_contains(init, binary, work_dir, &list, "smoke@example.com");
    try expect_failure(init, binary, work_dir, &denied, "acts as a visitor unless");
    try expect_contains(init, binary, work_dir, &generated, "\"password\": \"");
    try expect_contains(init, binary, work_dir, &invited, "/admin/welcome?token=");
    try expect_contains(init, binary, work_dir, &relink, "/admin/welcome?token=");
    try expect_failure(init, binary, work_dir, &forged, "not found");
    try expect_content(init, binary, work_dir, email);
}

fn expect_content(
    init: std.process.Init,
    binary: []const u8,
    work_dir: []const u8,
    admin: []const u8,
) !void {
    std.debug.assert(binary.len > 0);
    std.debug.assert(admin.len > 0);

    const definition = "{\"handle\":\"post\",\"name\":\"Post\"," ++
        "\"public\":true,\"fields\":[" ++
        "{\"name\":\"title\",\"label\":\"Title\",\"kind\":\"string\"," ++
        "\"validation\":{\"required\":true}}," ++
        "{\"name\":\"slug\",\"label\":\"Slug\",\"kind\":\"slug\"," ++
        "\"options\":{\"source\":\"title\"}}," ++
        "{\"name\":\"body\",\"label\":\"Body\",\"kind\":\"richtext\",\"searchable\":true}]}";
    const create_type = [_][]const u8{
        "--as", admin, "content_type", "create", "--definition", definition,
    };
    const document = "{\"title\":\"Smoke\",\"body\":\"hello there\"}";
    const create_entry = [_][]const u8{
        "--as", admin, "record", "create", "--type", "post", "--document", document,
    };
    const list_anonymous = [_][]const u8{ "record", "list", "--type", "post" };
    const search = [_][]const u8{
        "--as", admin, "record", "list", "--type", "post", "--search", "hello",
    };
    const editor_types = [_][]const u8{ "--as", admin, "content_type", "list" };

    try expect_contains(init, binary, work_dir, &create_type, "\"handle\": \"post\"");
    try expect_contains(init, binary, work_dir, &create_entry, "\"slug\": \"smoke\"");
    try expect_contains(init, binary, work_dir, &list_anonymous, "\"records\": []");
    try expect_contains(init, binary, work_dir, &search, "\"title\": \"Smoke\"");
    try expect_contains(init, binary, work_dir, &editor_types, "\"handle\": \"post\"");
    try expect_seed(init, binary, work_dir, admin);
    try expect_taxonomies(init, binary, work_dir, admin);
}

/// `publr seed` from a file, one document a line, in `record create_many` calls.
fn expect_seed(
    init: std.process.Init,
    binary: []const u8,
    work_dir: []const u8,
    admin: []const u8,
) !void {
    std.debug.assert(admin.len > 0);

    const arena = init.arena.allocator();
    const path = try std.fmt.allocPrint(arena, "{s}/seed.jsonl", .{work_dir});
    const lines = "{\"title\":\"Seeded one\"}\n{\"title\":\"Seeded two\"}\n";

    try std.Io.Dir.cwd().writeFile(init.io, .{
        .sub_path = path,
        .data = lines,
    });

    const seed = [_][]const u8{ "--as", admin, "seed", "--type", "post", "--file", path };

    try expect_contains(init, binary, work_dir, &seed, "Seeded 2 of 2");
}

/// A taxonomy, a term under a term, a type filing records under the taxonomy, and the
/// record found through the parent.
fn expect_taxonomies(
    init: std.process.Init,
    binary: []const u8,
    work_dir: []const u8,
    admin: []const u8,
) !void {
    std.debug.assert(binary.len > 0);
    std.debug.assert(admin.len > 0);

    const taxonomy = "{\"handle\":\"topics\",\"name\":\"Topics\",\"public\":true," ++
        "\"hierarchical\":true,\"title_field\":\"name\",\"fields\":[" ++
        "{\"name\":\"name\",\"label\":\"Name\",\"kind\":\"string\"," ++
        "\"validation\":{\"required\":true}}," ++
        "{\"name\":\"slug\",\"label\":\"Slug\",\"kind\":\"slug\"," ++
        "\"options\":{\"source\":\"name\"}}]}";
    const create_taxonomy = [_][]const u8{
        "--as", admin, "taxonomy", "create", "--definition", taxonomy,
    };
    const create_root = [_][]const u8{
        "--as",   admin,        "term",                      "create", "--taxonomy",
        "topics", "--document", "{\"name\":\"Technology\"}",
    };

    try expect_contains(init, binary, work_dir, &create_taxonomy, "\"handle\": \"topics\"");
    try expect_published(init, binary, work_dir, &create_root, "\"slug\": \"technology\"");

    const tree = [_][]const u8{ "term", "tree", "--taxonomy", "topics" };
    const listed_taxonomies = [_][]const u8{ "--as", admin, "taxonomy", "list" };

    try expect_contains(init, binary, work_dir, &tree, "\"title\": \"Technology\"");
    try expect_contains(init, binary, work_dir, &listed_taxonomies, "\"handle\": \"topics\"");

    const shot_list = try std.fs.path.join(init.arena.allocator(), &.{ work_dir, "shot-list.txt" });

    try std.Io.Dir.cwd().writeFile(init.io, .{
        .sub_path = shot_list,
        .data = "Shot list\n",
    });

    const upload = [_][]const u8{ "--as-admin", "media", "add", "--file", shot_list };
    const listed_media = [_][]const u8{ "--as", admin, "media", "list", "--folder", "unsorted" };

    try expect_contains(init, binary, work_dir, &upload, "\"family\": \"text\"");
    try expect_contains(init, binary, work_dir, &listed_media, "\"filename\": \"shot-list.txt\"");
    try expect_media_sync(init, binary, work_dir, admin);
}

/// A file put into the media folder by hand is taken in, filed by its directory. One larger
/// than a response is served whole later (`large_media.zig`).
fn expect_media_sync(
    init: std.process.Init,
    binary: []const u8,
    work_dir: []const u8,
    admin: []const u8,
) !void {
    std.debug.assert(binary.len > 0);
    std.debug.assert(admin.len > 0);

    const arena = init.arena.allocator();
    const folder = try std.fs.path.join(arena, &.{ work_dir, "data", "media", "Notes" });
    const brief = try std.fs.path.join(arena, &.{ folder, "Brief.txt" });

    try std.Io.Dir.cwd().createDirPath(init.io, folder);
    try std.Io.Dir.cwd().writeFile(init.io, .{
        .sub_path = brief,
        .data = "Brief\n",
    });

    try large_media.put(init, work_dir);

    const check = [_][]const u8{ "--as", admin, "media", "sync", "--check", "true" };
    const sync = [_][]const u8{ "--as", admin, "media", "sync" };
    const unreviewed = [_][]const u8{ "--as", admin, "media", "list", "--folder", "unreviewed" };

    try expect_contains(init, binary, work_dir, &check, "\"new\": 2");
    try expect_contains(init, binary, work_dir, &sync, "\"added\": 2");
    try expect_contains(init, binary, work_dir, &unreviewed, "\"filename\": \"Brief.txt\"");
}

/// A post published, every app built from it, and the files the build promises.
fn expect_build(
    init: std.process.Init,
    binary: []const u8,
    work_dir: []const u8,
    admin: []const u8,
) !void {
    std.debug.assert(binary.len > 0);
    std.debug.assert(admin.len > 0);

    const publish = [_][]const u8{
        "--as", admin,        "record",                     "create", "--type",
        "post", "--document", "{\"title\":\"Hello site\"}",
    };
    const build = [_][]const u8{"build"};
    const files = [_][]const u8{
        "output/www/index.html",
        "output/www/posts/index.html",
        "output/www/posts/hello-site/index.html",
        "output/www/404.html",
        "output/www/sitemap.xml",
        "output/www/_app/app.css",
        "output/www/_app/islands.js",
        "output/docs/index.html",
        "output/docs/guide/index.html",
    };

    try expect_published(init, binary, work_dir, &publish, "\"slug\": \"hello-site\"");

    const result = try run_publr(init, binary, work_dir, &build);

    if (std.mem.indexOf(u8, result.stderr, "publr: built ") == null) {
        std.debug.print("smoke: build: {s}{s}\n", .{ result.stdout, result.stderr });
        return error.SmokeFailed;
    }

    var dir = try std.Io.Dir.cwd().openDir(init.io, work_dir, .{});
    defer dir.close(init.io);

    for (files) |file| {
        dir.access(init.io, file, .{}) catch {
            std.debug.print("smoke: build: {s} was not written\n", .{file});
            return error.SmokeFailed;
        };
    }

    const arena = init.arena.allocator();
    const page = try dir.readFileAlloc(init.io, files[2], arena, .limited(output_bytes_max));

    if (std.mem.indexOf(u8, page, "<code>hello-site</code>") == null) {
        std.debug.print("smoke: build: the post page is not its own: {s}\n", .{page});
        return error.SmokeFailed;
    }

    // The site's own signed-in hint, as `serve` sets it: with the plain name the toolbar's
    // script looks for a cookie nobody has, and the bar never shows.
    if (std.mem.indexOf(u8, page, "data-publr-hint=\"publr_signed_in_") == null) {
        std.debug.print("smoke: build: the page does not name the site's own hint cookie\n", .{});
        return error.SmokeFailed;
    }

    try expect_build_again(init, binary, work_dir);
}

/// A second `build` finds nothing to do; `build --full` builds everything again.
fn expect_build_again(init: std.process.Init, binary: []const u8, work_dir: []const u8) !void {
    std.debug.assert(binary.len > 0);
    std.debug.assert(work_dir.len > 0);

    const again = [_][]const u8{"build"};
    const full = [_][]const u8{ "build", "--full" };
    const current = try run_publr(init, binary, work_dir, &again);

    if (std.mem.indexOf(u8, current.stderr, "output/ is current") == null) {
        std.debug.print("smoke: build again: {s}{s}\n", .{ current.stdout, current.stderr });
        return error.SmokeFailed;
    }

    const rebuilt = try run_publr(init, binary, work_dir, &full);

    if (std.mem.indexOf(u8, rebuilt.stderr, "publr: built ") == null) {
        std.debug.print("smoke: build --full: {s}{s}\n", .{ rebuilt.stdout, rebuilt.stderr });
        return error.SmokeFailed;
    }
}

pub fn expect_failure(
    init: std.process.Init,
    binary: []const u8,
    work_dir: []const u8,
    args: []const []const u8,
    expected: []const u8,
) !void {
    const result = try run_publr(init, binary, work_dir, args);

    std.debug.assert(expected.len > 0);
    std.debug.assert(args.len > 0);

    const failed = result.term == .exited and result.term.exited != 0;

    if (!failed or std.mem.indexOf(u8, result.stderr, expected) == null) {
        std.debug.print("smoke: {s} {s}: expected failure containing {s}, got {s}{s}\n", .{
            args[0],
            args[1],
            expected,
            result.stdout,
            result.stderr,
        });

        return error.SmokeFailed;
    }
}

fn expect_serve(
    init: std.process.Init,
    binary: []const u8,
    work_dir: []const u8,
    version: []const u8,
) !void {
    std.debug.assert(binary.len > 0);
    std.debug.assert(version.len > 0);

    var child = try std.process.spawn(init.io, .{
        .argv = &.{ binary, "serve", "--port", "8090" },
        .cwd = .{
            .path = work_dir,
        },
        .stdout = .ignore,
        .stderr = .pipe,
    });
    defer child.kill(init.io);

    const port = try read_port(init, child.stderr.?);
    const body = try http_get(init, port, "/api/health");

    const expected = try std.fmt.allocPrint(init.arena.allocator(), "\"version\":\"{s}\"", .{
        version,
    });

    if (std.mem.indexOf(u8, body, expected) == null) {
        std.debug.print("smoke: serve: unexpected /api/health body: {s}\n", .{body});
        return error.SmokeFailed;
    }

    try expect_operator(init, binary, work_dir);

    const login_page = try http_get(init, port, "/admin/login");

    if (std.mem.indexOf(u8, login_page, "<title>Log in · Publr</title>") == null) {
        std.debug.print("smoke: serve: /admin/login is not the login page: {s}\n", .{login_page});
        return error.SmokeFailed;
    }

    try expect_admin_styles(init, port, login_page);

    try expect_mcp(init, port);

    const login_body = "{\"email\":\"smoke@example.com\",\"password\":\"smoke test pass\"}";
    const login = try http_post(init, port, "/api/auth/sign-in", login_body);

    if (std.mem.indexOf(u8, login, "Set-Cookie: publr_session_") == null) {
        std.debug.print("smoke: serve: login did not set a session cookie: {s}\n", .{login});
        return error.SmokeFailed;
    }

    const listed = try http_get(init, port, "/api/record.list?type=post");
    const published = std.mem.indexOf(u8, listed, "\"title\":\"Hello site\"") != null;
    const draft = std.mem.indexOf(u8, listed, "\"title\":\"Smoke\"") != null;

    // A visitor sees the published post and never the draft.
    if (!published or draft) {
        std.debug.print("smoke: serve: unexpected /api/record.list body: {s}\n", .{listed});
        return error.SmokeFailed;
    }

    const tree = try http_get(init, port, "/api/term.tree?taxonomy=topics");

    if (std.mem.indexOf(u8, tree, "\"terms\":[") == null) {
        std.debug.print("smoke: serve: unexpected /api/term.tree body: {s}\n", .{tree});
        return error.SmokeFailed;
    }

    const denied = try http_get(init, port, "/api/content_type.list");

    if (std.mem.indexOf(u8, denied, "403 Forbidden") == null) {
        std.debug.print("smoke: serve: anonymous content_type list not denied: {s}\n", .{denied});
        return error.SmokeFailed;
    }

    try expect_media_missing(init, port);
    try large_media.expect_whole(init, port);
    try expect_site(init, port);
}

/// A media address the library does not hold answers not found, resized or not.
fn expect_media_missing(init: std.process.Init, port: u16) !void {
    std.debug.assert(port > 0);

    const missing = try http_get(init, port, "/media/2026/01/missing-file.png?w=40");

    std.debug.assert(missing.len > 0);

    if (std.mem.indexOf(u8, missing, "404 Not Found") == null) {
        std.debug.print("smoke: serve: a missing media file answered: {s}\n", .{missing});
        return error.SmokeFailed;
    }
}

/// The apps: the root app's built home page, the post's page, a fragment, the stylesheet
/// and its 404 for a path nothing owns; the app under `/docs`; the app on a subdomain.
fn expect_site(init: std.process.Init, port: u16) !void {
    std.debug.assert(port > 0);
    std.debug.assert(output_bytes_max > 0);

    const checks = [_]struct {
        path: []const u8,
        needle: []const u8,
        host: []const u8 = "smoke",
    }{
        .{
            .path = "/",
            .needle = "X-Publr-Served: file",
        },
        .{
            .path = "/",
            .needle = "<title>Publr</title>",
        },
        .{
            .path = "/posts/hello-site",
            .needle = "<code>hello-site</code>",
        },
        .{
            .path = "/posts",
            .needle = "Hello site",
        },
        .{
            .path = "/_islands/signed-in",
            .needle = "<template patchfor=\"signed-in\"",
        },
        .{
            .path = "/_app/app.css",
            // Classes compile to short names; the app's own token is what must arrive.
            .needle = "var(--color-canvas)",
        },
        .{
            .path = "/sitemap.xml",
            .needle = "<urlset",
        },
        .{
            .path = "/nowhere",
            .needle = "404 Not Found",
        },
        .{
            .path = "/nowhere",
            .needle = "Nothing lives at this address.",
        },
        .{
            .path = "/docs/guide",
            .needle = "The guide",
        },
        .{
            .path = "/docs/_app/app.css",
            .needle = "var(--color-paper)",
        },
        .{
            .path = "/x",
            .needle = "\"app\":\"portal\"",
            .host = "portal.127.0.0.1",
        },
        .{
            .path = "/x?code=a%2Fb",
            .needle = "\"query\":\"code=a%2Fb\"",
            .host = "portal.127.0.0.1",
        },
    };

    for (checks) |check| {
        const body = try http_get_host(init, port, check.host, check.path);

        if (std.mem.indexOf(u8, body, check.needle) == null) {
            std.debug.print("smoke: site: {s} lacks {s}: {s}\n", .{
                check.path,
                check.needle,
                body,
            });
            return error.SmokeFailed;
        }
    }
}

/// While `serve` runs it owns the project: it leaves its session beside the database, the
/// CLI sends it its commands, and a second server for the same database is refused.
fn expect_operator(init: std.process.Init, binary: []const u8, work_dir: []const u8) !void {
    std.debug.assert(binary.len > 0);
    std.debug.assert(work_dir.len > 0);

    const session = try std.fmt.allocPrint(init.arena.allocator(), "{s}/data/publr.db.serve", .{
        work_dir,
    });
    const echo = [_][]const u8{ "heartbeat", "check", "--echo", "forwarded" };
    const second = [_][]const u8{ "serve", "--port", "8093" };
    // A sentence where a verb goes: refused by the server, which keeps running.
    const sentence = [_][]const u8{
        "report",
        "A long sentence about what went wrong, past the longest name an operation may have",
    };

    std.Io.Dir.cwd().access(init.io, session, .{}) catch {
        std.debug.print("smoke: serve: no session at {s}\n", .{session});
        return error.SmokeFailed;
    };

    try expect_failure(init, binary, work_dir, &sentence, "the `publr` command's");
    try expect_contains(init, binary, work_dir, &echo, "\"echo\": \"forwarded\"");
    try expect_failure(init, binary, work_dir, &second, "already runs");
    try expect_contains(init, binary, work_dir, &.{ "apps", "load" }, "loaded in the running");
    // As an operation, how an agent or another computer loads them.
    const load = [_][]const u8{ "--as-admin", "apps", "load" };

    try expect_contains(init, binary, work_dir, &load, "\"loaded\": true");
}

/// Apps read from a folder, with no server: one that loads is counted, a template the engine
/// refuses is named.
fn expect_apps_folder(init: std.process.Init, binary: []const u8, work_dir: []const u8) !void {
    std.debug.assert(binary.len > 0);
    std.debug.assert(work_dir.len > 0);

    const arena = init.arena.allocator();
    const dir = try std.fmt.allocPrint(arena, "{s}/apps-folder", .{work_dir});
    const cwd = std.Io.Dir.cwd();
    const content = try std.fmt.allocPrint(arena, "{s}/apps/site/content", .{dir});
    const zon = try std.fmt.allocPrint(arena, "{s}/apps/site/app.zon", .{dir});
    const page = try std.fmt.allocPrint(arena, "{s}/index.publr", .{content});
    const broken = try std.fmt.allocPrint(arena, "{s}/broken.publr", .{content});
    const load = [_][]const u8{ "apps", "load", "--apps", "apps" };
    const site = ".{ .name = \"site\", .mount = .{ .path = \"/\" } }\n";

    try cwd.createDirPath(init.io, content);
    try cwd.writeFile(init.io, .{
        .sub_path = zon,
        .data = site,
    });
    try cwd.writeFile(init.io, .{
        .sub_path = page,
        .data = "<html><body>Hi</body></html>\n",
    });
    try expect_contains(init, binary, dir, &load, "1 apps load from apps");
    try cwd.writeFile(init.io, .{
        .sub_path = broken,
        .data = "<p>{oops(</p>\n",
    });
    try expect_failure(init, binary, dir, &load, "content/broken.publr");
}

/// A named project gets the starter app when Publr first sets it up; one whose `apps`
/// folder is there and empty (admin-only) stays without it.
fn expect_starter(init: std.process.Init, binary: []const u8, work_dir: []const u8) !void {
    std.debug.assert(binary.len > 0);
    std.debug.assert(work_dir.len > 0);

    const arena = init.arena.allocator();
    const cwd = std.Io.Dir.cwd();
    const site = try std.fmt.allocPrint(arena, "{s}/smoke-site", .{work_dir});
    const admin_only = try std.fmt.allocPrint(arena, "{s}/smoke-admin", .{work_dir});
    const setup = [_][]const u8{
        "project",
        "init",
        "--email",
        "starter@example.com",
        "--display_name",
        "Starter",
        "--password",
        "starter smoke pass",
    };
    const names = [_][]const u8{ "smoke-site", "smoke-admin" };
    const www = try std.fs.path.join(arena, &.{ site, "apps", "www", "app.zon" });

    for ([_][]const u8{ site, admin_only }, names) |dir, name| {
        try cwd.createDirPath(init.io, dir);
        try cwd.writeFile(init.io, .{
            .sub_path = try std.fs.path.join(arena, &.{ dir, "publr.zon" }),
            .data = try std.fmt.allocPrint(arena, ".{{\n    .name = \"{s}\",\n}}\n", .{name}),
        });
    }

    try cwd.createDirPath(init.io, try std.fs.path.join(arena, &.{ admin_only, "apps" }));
    try expect_contains(init, binary, site, &setup, "\"roles\": [");
    try expect_contains(init, binary, admin_only, &setup, "\"roles\": [");

    cwd.access(init.io, www, .{}) catch {
        std.debug.print("smoke: starter: {s} has no apps/www\n", .{site});
        return error.SmokeFailed;
    };

    var apps = try cwd.openDir(init.io, try std.fs.path.join(arena, &.{ admin_only, "apps" }), .{
        .iterate = true,
    });
    defer apps.close(init.io);

    var entries = apps.iterate();

    if (try entries.next(init.io)) |entry| {
        std.debug.print("smoke: starter: admin-only apps holds {s}\n", .{entry.name});
        return error.SmokeFailed;
    }

    try expect_preset(init, binary, admin_only);
}

/// A project with no app is given one by a preset, refused a second at the same place,
/// and loads it.
fn expect_preset(init: std.process.Init, binary: []const u8, dir: []const u8) !void {
    std.debug.assert(binary.len > 0);
    std.debug.assert(dir.len > 0);

    const list = [_][]const u8{ "--as-admin", "preset", "list" };
    const apply = [_][]const u8{ "--as-admin", "preset", "apply", "--preset", "website" };
    const other = [_][]const u8{
        "--as-admin",
        "preset",
        "apply",
        "--preset",
        "move",
        "--app",
        "old",
    };

    try expect_contains(init, binary, dir, &list, "\"name\": \"move\"");
    try expect_contains(init, binary, dir, &apply, "\"path\": \"/\"");
    try expect_failure(init, binary, dir, &apply, "already");
    try expect_contains(init, binary, dir, &other, "\"path\": \"/old\"");
    try expect_contains(init, binary, dir, &.{ "--as-admin", "apps", "load" }, "true");
}

/// A Publr with no apps: its `serve` opens the admin at `/`.
/// Namespaces' commands listed, and an operation described as declared and in effect.
fn expect_namespaces(init: std.process.Init, binary: []const u8, work_dir: []const u8) !void {
    std.debug.assert(binary.len > 0);
    std.debug.assert(work_dir.len > 0);

    const get = [_][]const u8{ "--as-admin", "operation", "get", "--name", "operation.list" };

    try expect_contains(init, binary, work_dir, &.{ "user", "--help" }, "user password_link");
    try expect_contains(init, binary, work_dir, &.{ "operation", "--help" }, "operation limit");
    try expect_contains(init, binary, work_dir, &get, "\"in_effect\": \"default\"");
}

fn expect_bare(init: std.process.Init, binary: []const u8, work_dir: []const u8) !void {
    std.debug.assert(binary.len > 0);
    std.debug.assert(work_dir.len > 0);

    const bare_dir = try std.fmt.allocPrint(init.arena.allocator(), "{s}/bare", .{work_dir});

    try std.Io.Dir.cwd().createDirPath(init.io, bare_dir);

    var child = try std.process.spawn(init.io, .{
        .argv = &.{ binary, "serve", "--port", "8090" },
        .cwd = .{
            .path = bare_dir,
        },
        .stdout = .ignore,
        .stderr = .pipe,
    });
    defer child.kill(init.io);

    const port = try read_port(init, child.stderr.?);
    const root = try http_get(init, port, "/");

    if (std.mem.indexOf(u8, root, "Location: /admin") == null) {
        std.debug.print("smoke: bare: / does not open the admin: {s}\n", .{root});
        return error.SmokeFailed;
    }

    const apps = try run_publr(init, binary, bare_dir, &.{"check-apps"});

    if (std.mem.indexOf(u8, apps.stdout, "0 apps: compile") == null) {
        std.debug.print("smoke: bare: check-apps: {s}{s}\n", .{ apps.stdout, apps.stderr });
        return error.SmokeFailed;
    }
}

/// Lines `serve` may print before its port, at most.
const announce_lines_max: u32 = 4096;

/// The port `serve` announces, past the notices it may print first: one line per page it
/// builds ahead, so as many as the site has pages.
pub fn read_port(init: std.process.Init, stderr: std.Io.File) !u16 {
    var buffer: [256]u8 = undefined;
    var reader = stderr.reader(init.io, &buffer);
    var lines: u32 = 0;

    std.debug.assert(buffer.len == 256);

    while (lines < announce_lines_max) : (lines += 1) {
        const line = try reader.interface.takeDelimiterInclusive('\n');

        std.debug.assert(line.len <= buffer.len);

        return parse_announced_port(std.mem.trimEnd(u8, line, "\n")) catch |err| switch (err) {
            error.NoPortAnnounced => continue,
            else => err,
        };
    }

    return error.NoPortAnnounced;
}

fn parse_announced_port(line: []const u8) !u16 {
    const marker = "127.0.0.1:";
    const marker_at = std.mem.indexOf(u8, line, marker) orelse return error.NoPortAnnounced;
    const digits = std.mem.trimEnd(u8, line[marker_at + marker.len ..], "/ \r");
    const port = try std.fmt.parseInt(u16, digits, 10);

    std.debug.assert(port > 0);
    std.debug.assert(line.len > marker.len);

    return port;
}

test "the announced port is parsed from the serve banner" {
    const plain = try parse_announced_port("publr serving on http://127.0.0.1:8090");
    const slashed = try parse_announced_port("... on http://127.0.0.1:8091/\r");
    try std.testing.expectEqual(@as(u16, 8090), plain);
    try std.testing.expectEqual(@as(u16, 8091), slashed);
    try std.testing.expectError(error.NoPortAnnounced, parse_announced_port("nothing here"));
    const garbage = parse_announced_port("http://127.0.0.1:abc");
    try std.testing.expectError(error.InvalidCharacter, garbage);
}

/// A tool adding this Publr by its address finds how to sign in, and `/mcp` asks it to.
fn expect_mcp(init: std.process.Init, port: u16) !void {
    std.debug.assert(port > 0);

    const discovery = try http_get(init, port, "/.well-known/oauth-authorization-server");

    if (std.mem.indexOf(u8, discovery, "\"code_challenge_methods_supported\":[\"S256\"]") == null) {
        std.debug.print("smoke: serve: unexpected OAuth metadata: {s}\n", .{discovery});
        return error.SmokeFailed;
    }

    const ping = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}";
    const refused = try http_post(init, port, "/mcp", ping);

    if (std.mem.indexOf(u8, refused, "WWW-Authenticate: Bearer resource_metadata=") == null) {
        std.debug.print("smoke: serve: /mcp without a token: {s}\n", .{refused});
        return error.SmokeFailed;
    }

    const clone = try http_post(init, port, "/api/sites/pack", "{}");

    if (std.mem.indexOf(u8, clone, "administrator_required") == null) {
        std.debug.print("smoke: serve: clone without an administrator: {s}\n", .{clone});
        return error.SmokeFailed;
    }

    const size = try http_get(init, port, "/api/sites/size");

    if (std.mem.indexOf(u8, size, "administrator_required") == null) {
        std.debug.print("smoke: serve: a clone's size without an administrator: {s}\n", .{size});
        return error.SmokeFailed;
    }
}

/// The stylesheet the login page links, at its versioned address: the palette in it, and
/// kept by browsers for a year.
fn expect_admin_styles(init: std.process.Init, port: u16, login_page: []const u8) !void {
    std.debug.assert(port > 0);
    std.debug.assert(login_page.len > 0);

    const marker = "<link rel=\"stylesheet\" href=\"";
    const start = (std.mem.indexOf(u8, login_page, marker) orelse {
        std.debug.print("smoke: serve: /admin/login links no stylesheet\n", .{});
        return error.SmokeFailed;
    }) + marker.len;
    const end = std.mem.indexOfScalarPos(u8, login_page, start, '"') orelse start;
    const href = login_page[start..end];

    if (!std.mem.startsWith(u8, href, "/admin/assets/")) {
        std.debug.print("smoke: serve: the stylesheet is not versioned: {s}\n", .{href});
        return error.SmokeFailed;
    }

    const styles = try http_get(init, port, href);

    if (std.mem.indexOf(u8, styles, "--background:") == null) {
        std.debug.print("smoke: serve: {s} carries no palette\n", .{href});
        return error.SmokeFailed;
    }

    if (std.mem.indexOf(u8, styles, "max-age=31536000, immutable") == null) {
        std.debug.print("smoke: serve: {s} is not kept for a year\n", .{href});
        return error.SmokeFailed;
    }
}

pub fn http_get(init: std.process.Init, port: u16, path: []const u8) ![]const u8 {
    std.debug.assert(port > 0);
    std.debug.assert(path.len > 0);

    return http_get_host(init, port, try host_for(init, port, path), path);
}

/// The admin is on an origin of its own (`serve`'s default, `admin.localhost:<port>`): its
/// pages are asked for there, everything else on the site's host.
fn host_for(init: std.process.Init, port: u16, path: []const u8) ![]const u8 {
    std.debug.assert(port > 0);
    std.debug.assert(path.len > 0);

    const admin = std.mem.eql(u8, path, "/admin") or std.mem.startsWith(u8, path, "/admin/") or
        std.mem.startsWith(u8, path, "/api/") or std.mem.startsWith(u8, path, "/auth/");

    if (!admin) {
        return "smoke";
    }

    return std.fmt.allocPrint(init.arena.allocator(), "admin.localhost:{d}", .{port});
}

fn http_get_host(
    init: std.process.Init,
    port: u16,
    host: []const u8,
    path: []const u8,
) ![]const u8 {
    std.debug.assert(port > 0);
    std.debug.assert(host.len > 0);

    const request = try std.fmt.allocPrint(
        init.arena.allocator(),
        "GET {s} HTTP/1.1\r\nHost: {s}\r\nConnection: close\r\n\r\n",
        .{ path, host },
    );

    return http_exchange(init, port, request);
}

pub fn http_post(
    init: std.process.Init,
    port: u16,
    path: []const u8,
    body: []const u8,
) ![]const u8 {
    std.debug.assert(port > 0);
    std.debug.assert(path.len > 0);

    const host = try host_for(init, port, path);
    const request = try std.fmt.allocPrint(
        init.arena.allocator(),
        "POST {s} HTTP/1.1\r\nHost: {s}\r\nOrigin: http://{s}\r\n" ++
            "Content-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ path, host, host, body.len, body },
    );

    return http_exchange(init, port, request);
}

/// A POST with extra header lines (`Name: value\r\n` each).
pub fn http_post_headers(
    init: std.process.Init,
    port: u16,
    path: []const u8,
    headers: []const u8,
    body: []const u8,
) ![]const u8 {
    std.debug.assert(port > 0);
    std.debug.assert(path.len > 0);

    const request = try std.fmt.allocPrint(
        init.arena.allocator(),
        "POST {s} HTTP/1.1\r\nHost: {s}\r\n{s}Content-Type: application/json\r\n" ++
            "Content-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ path, try host_for(init, port, path), headers, body.len, body },
    );

    return http_exchange(init, port, request);
}

/// A page as a signed-in browser asks for it: `cookie` is the session pair.
pub fn http_get_cookie(
    init: std.process.Init,
    port: u16,
    path: []const u8,
    cookie: []const u8,
) ![]const u8 {
    std.debug.assert(port > 0);
    std.debug.assert(cookie.len > 0);

    const request = try std.fmt.allocPrint(
        init.arena.allocator(),
        "GET {s} HTTP/1.1\r\nHost: {s}\r\nCookie: {s}\r\nConnection: close\r\n\r\n",
        .{ path, try host_for(init, port, path), cookie },
    );

    return http_exchange(init, port, request);
}

fn http_exchange(init: std.process.Init, port: u16, request: []const u8) ![]const u8 {
    std.debug.assert(port > 0);

    const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
    const stream = try address.connect(init.io, .{
        .mode = .stream,
        .protocol = .tcp,
    });
    defer stream.close(init.io);

    var write_buffer: [1024]u8 = undefined;
    var writer = stream.writer(init.io, &write_buffer);
    try writer.interface.writeAll(request);
    try writer.interface.flush();

    // The server closes the connection after the response, so a short read is the whole
    // of it; a page carries its stylesheet inline, so the room is generous.
    var read_buffer: [4096]u8 = undefined;
    var reader = stream.reader(init.io, &read_buffer);
    const response = try init.arena.allocator().alloc(u8, page_bytes_max);
    const len = try reader.interface.readSliceShort(response);

    std.debug.assert(len <= response.len);

    return response[0..len];
}

/// The first object a command printed: one answering a page at a time prints each page it
/// walked as its own.
pub fn first_page(text: []const u8) []const u8 {
    std.debug.assert(text.len <= output_bytes_max);

    const end = std.mem.indexOf(u8, text, "\n}\n{") orelse return text;

    std.debug.assert(end + 2 <= text.len);

    return text[0 .. end + 2];
}

test {
    _ = @import("smoke/memory.zig");
}
