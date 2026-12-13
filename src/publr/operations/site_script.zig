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
    \\address, or written from a file inside the plugin, with the settings the owner fills
    \\in (a container ID), each required or not. Its `site.output` provider places one on a
    \\page by name, and Publr writes it before `</body>` only once an administrator approved
    \\it as it is now and every required setting is filled in. A new version of the plugin
    \\that changes a script's address or file shows it as not approved again. Approving,
    \\revoking or changing a setting builds the pages again. Administrators only; no plugin
    \\may approve a script or fill in its settings.
    ,
};

/// A setting of a script as the administrator reads it.
pub const SettingShown = struct {
    name: []const u8,
    label: []const u8,
    /// Where to find it, in the plugin's words
    help: []const u8,
    /// The script stays off the pages until it is filled in
    required: bool,
    /// What the owner filled in; empty for nothing yet
    value: []const u8,
};

/// A script as the administrator reads it.
pub const Shown = struct {
    name: []const u8,
    reason: []const u8,
    /// Where it loads from as declared, `{name}` for each setting; empty for a file inside
    /// the plugin
    src: []const u8,
    /// `src` with the settings filled in: where it loads from on the pages
    address: []const u8 = "",
    /// The size of the file inside the plugin; 0 for one loaded from `src`
    file_bytes: u32,
    approved: bool,
    /// Every required setting is filled in
    ready: bool = true,
    settings: []const SettingShown = &.{},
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
        .plugin = "sampler",
    };
    pub const example_out: Out = .{
        .scripts = &.{.{
            .name = "pixel",
            .reason = "Counts page views for ads",
            .src = "https://cdn.sampler.example/pixel.js?account={account}",
            .file_bytes = 0,
            .approved = false,
            .ready = false,
            .settings = &.{.{
                .name = "account",
                .label = "Account ID",
                .help = "",
                .required = true,
                .value = "",
            }},
        }},
    };
    pub const field_docs: operation.Docs(In) = .{
        .plugin = "The plugin's name",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .scripts = "Each script: its name, what it does, where it loads from (`src` as " ++
            "declared and `address` filled in, or `file_bytes` for a file inside the " ++
            "plugin), whether it is approved, its settings and whether they are filled in",
    };
};

/// A setting's value, as `site_script.set` takes it.
pub const Value = struct {
    name: []const u8,
    /// Empty clears it
    value: []const u8,
};

pub const Set = struct {
    pub const name = "site_script.set";
    pub const description = "Fill in a plugin's script settings (a container ID)";
    pub const details =
        \\Each value is kept for the script's setting of that name; an empty value clears it.
        \\Only the settings the script declares, each at most 200 characters with no control
        \\characters. A script with a required setting left empty stays off the pages. Pages
        \\are built again. Administrators only; no plugin may fill in a setting.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        plugin: []const u8,
        script: []const u8,
        values: []const Value,
    };
    pub const Out = struct {
        ready: bool,
    };
    pub const example: In = .{
        .plugin = "sampler",
        .script = "pixel",
        .values = &.{.{
            .name = "account",
            .value = "AC-1234",
        }},
    };
    pub const example_out: Out = .{
        .ready = true,
    };
    pub const field_docs: operation.Docs(In) = .{
        .plugin = "The plugin's name",
        .script = "The script's name in the plugin's `.site_scripts`",
        .values = "Each `{ name, value }`: a setting the script declares and what goes in it",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .ready = "Whether every required setting is filled in now",
    };
};

/// A built page a script is on.
pub const Placed = struct {
    app: []const u8,
    path: []const u8,
};

pub const Pages = struct {
    pub const name = "site_script.pages";
    pub const description = "List the pages a plugin's script goes on";
    pub const details =
        \\Every page of the site its plugin places the script on and the mod `site.pieces`
        \\leaves it on, built yet or not, by app and address, a page at a time in the
        \\sitemap's order. Approving it or filling in its settings decides whether it goes
        \\out: one not approved, or missing a required setting, is on none. A call asks up
        \\to 500 of the site's pages, so a page may hold fewer than `limit` with a `next`
        \\still to follow. Administrators only.
    ;
    pub const kind: operation.Kind = .read;
    pub const In = struct {
        plugin: []const u8,
        script: []const u8,
        after: []const u8 = "",
        limit: u32 = 50,
    };
    pub const Out = struct {
        pages: []const Placed,
        next: []const u8,
    };
    pub const example: In = .{
        .plugin = "sampler",
        .script = "pixel",
    };
    pub const example_out: Out = .{
        .pages = &.{.{
            .app = "www",
            .path = "/",
        }},
        .next = "",
    };
    pub const field_docs: operation.Docs(In) = .{
        .plugin = "The plugin's name",
        .script = "The script's name in the plugin's `.site_scripts`",
        .after = "The last page of the page before (its `next`); empty for the first",
        .limit = "How many at most; 50 when omitted, up to 200",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .pages = "Each page it goes on: the app and its address",
        .next = "Where the next page starts; empty on the last",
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
        .plugin = "sampler",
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
        .plugin = "sampler",
        .script = "pixel",
    };
    pub const example_out: Out = .{
        .approved = false,
    };
    pub const field_docs = Approve.field_docs;
    pub const output_docs = Approve.output_docs;
};
