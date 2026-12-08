//! The scripts plugins may put on the site's pages (`.site_scripts`), and the administrator's
//! approval of each.
const operation = @import("../operation.zig");

pub const namespace: operation.Namespace = .{
    .name = "site_script",
    .label = "Scripts on pages",
    .area = .system,
    .summary = "The scripts plugins may put on pages, each approved by an administrator",
    .details =
    \\A plugin declares the scripts it may put on the site's pages: loaded from an https
    \\address, or written from a file inside the plugin. Its `site.output` provider places
    \\one on a page by name, and Publr writes it before `</body>` only once an
    \\administrator approved it as it is now. A new version of the plugin that changes a
    \\script's address or file shows it as not approved again. Approving or revoking builds
    \\the pages again. Administrators only; no plugin may approve a script.
    ,
};

/// A script as the administrator reads it.
pub const Shown = struct {
    name: []const u8,
    reason: []const u8,
    /// Where it loads from; empty for a file inside the plugin
    src: []const u8,
    /// The size of the file inside the plugin; 0 for one loaded from `src`
    file_bytes: u32,
    approved: bool,
};

pub const List = struct {
    pub const name = "site_script.list";
    pub const description = "List the scripts a plugin may put on pages, each approved or not";
    pub const details =
        \\Every script the plugin declares in `.site_scripts`, compiled in or installed, with
        \\what it does, where it loads from and whether an administrator approved it as it
        \\is now. A plugin that declares none answers an empty list. Administrators only.
    ;
    pub const kind: operation.Kind = .read;
    pub const In = struct {
        plugin: []const u8,
    };
    pub const Out = struct {
        scripts: []const Shown,
    };
    pub const example: In = .{
        .plugin = "pixels",
    };
    pub const example_out: Out = .{
        .scripts = &.{.{
            .name = "pixel",
            .reason = "Counts page views for ads",
            .src = "https://connect.example.net/pixel.js",
            .file_bytes = 0,
            .approved = false,
        }},
    };
    pub const field_docs: operation.Docs(In) = .{
        .plugin = "The plugin's name",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .scripts = "Each script: its name, what it does, where it loads from (`src`, or " ++
            "`file_bytes` for a file inside the plugin) and whether it is approved",
    };
};

pub const Approve = struct {
    pub const name = "site_script.approve";
    pub const description = "Approve a plugin's script, as it is now, for the site's pages";
    pub const details =
        \\The script reaches every page its plugin places it on, until it is revoked or a new
        \\version of the plugin changes its address or file. Pages are built again. Fails
        \\NotFound when the plugin declares no such script. Administrators only.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        plugin: []const u8,
        script: []const u8,
    };
    pub const Out = struct {
        approved: bool,
    };
    pub const example: In = .{
        .plugin = "pixels",
        .script = "pixel",
    };
    pub const example_out: Out = .{
        .approved = true,
    };
    pub const field_docs: operation.Docs(In) = .{
        .plugin = "The plugin's name",
        .script = "The script's name in the plugin's `.site_scripts`",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .approved = "Whether it is approved now",
    };
};

pub const Revoke = struct {
    pub const name = "site_script.revoke";
    pub const description = "Take back the approval of a plugin's script";
    pub const details =
        \\The script is left off every page, which is built again; the plugin's other pieces
        \\stay. Nothing changes for a script that was not approved. Administrators only.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = Approve.In;
    pub const Out = Approve.Out;
    pub const example: In = .{
        .plugin = "pixels",
        .script = "pixel",
    };
    pub const example_out: Out = .{
        .approved = false,
    };
    pub const field_docs = Approve.field_docs;
    pub const output_docs = Approve.output_docs;
};
