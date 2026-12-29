//! The shop's own pages (`app/`: a product page, a category listing and the newest products)
//! written into the copy's apps folder, and asked for as the person previews them: the
//! site's server, or the branch's under `/branches/<name>/`.
const std = @import("std");
const steps = @import("steps.zig");
const server = @import("server.zig");
const http = @import("http.zig");

const app_name = "sklep";
/// The server loads written apps by itself; asked again every half second this long.
const load_attempts_max: u32 = 40;

const app_files = [_]struct {
    path: []const u8,
    text: []const u8,
}{
    .{
        .path = "app.zon",
        .text = @embedFile("app/app.zon"),
    },
    .{
        .path = "layouts/base.publr",
        .text = @embedFile("app/layouts/base.publr"),
    },
    .{
        .path = "content/index.publr",
        .text = @embedFile("app/content/index.publr"),
    },
    .{
        .path = "content/produkty/[slug].dynamic.publr",
        .text = @embedFile("app/content/produkty/[slug].dynamic.publr"),
    },
    .{
        .path = "content/kategorie/[slug].dynamic.publr",
        .text = @embedFile("app/content/kategorie/[slug].dynamic.publr"),
    },
};

/// `apps/sklep/` in the copy the commands go to: the site's folder, or the branch's.
pub fn write_app(run: *steps.Run) !void {
    std.debug.assert(run.site.folder.len > 0);
    std.debug.assert(app_files.len > 0);

    const copy = if (run.site.branch) |branch|
        try std.fs.path.join(run.arena, &.{ run.site.folder, "data", "branches", branch })
    else
        run.site.folder;
    const folder = try std.fs.path.join(run.arena, &.{ copy, "apps", app_name });
    var dir = try std.Io.Dir.cwd().createDirPathOpen(run.io, folder, .{});
    defer dir.close(run.io);

    for (app_files) |file| {
        if (std.fs.path.dirname(file.path)) |parent| {
            try dir.createDirPath(run.io, parent);
        }

        try dir.writeFile(run.io, .{
            .sub_path = file.path,
            .data = file.text,
        });
    }
}

/// Where the copy's pages are asked for: its server's port, the host the person's browser
/// sends, and the path the copy's pages are under.
pub const Preview = struct {
    port: u16,
    host: []const u8,
    prefix: []const u8,

    pub fn of(run: *const steps.Run) !Preview {
        std.debug.assert(run.site.folder.len > 0);

        const serving = try server.serving(run.io, run.arena, run.database());
        const address = http.Address.parse(serving.url) orelse return error.NotServed;

        std.debug.assert(serving.port > 0);

        return .{
            .port = serving.port,
            .host = address.host,
            .prefix = if (std.mem.eql(u8, address.path, "/")) "" else address.path,
        };
    }
};

/// The product page and its category's listing answer 200, each with its list drawn (the
/// variants, the products).
pub fn show(run: *steps.Run, product: []const u8, category: []const u8) !void {
    std.debug.assert(product.len > 0);
    std.debug.assert(category.len > 0);

    const at = try Preview.of(run);
    var browser = http.Browser.init(run.io, run.arena);
    const pages = [_][2][]const u8{
        .{ try std.fmt.allocPrint(run.arena, "{s}/{s}/produkty/{s}", .{
            at.prefix,
            app_name,
            product,
        }), "data-variants" },
        .{ try std.fmt.allocPrint(run.arena, "{s}/{s}/kategorie/{s}", .{
            at.prefix,
            app_name,
            category,
        }), "data-products" },
    };

    for (pages) |page_and_mark| {
        const path = page_and_mark[0];

        var attempt: u32 = 0;

        while (true) : (attempt += 1) {
            const page = try browser.get(at.port, at.host, path);

            if (page.status == 200 and std.mem.indexOf(u8, page.body, page_and_mark[1]) != null) {
                break;
            }

            if (attempt == load_attempts_max) {
                return run.fail(try std.fmt.allocPrint(run.arena, "preview {s}: {d} {s}", .{
                    path,
                    page.status,
                    page.body[0..@min(page.body.len, 400)],
                }));
            }

            try std.Io.sleep(run.io, .fromMilliseconds(500), .awake);
        }
    }
}
