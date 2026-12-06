//! Settings: what a site or a plugin keeps one set of values for (the site's name and phone,
//! the footer, which page each app opens on), read by pages and plugins. Never content:
//! saved values are live at once, with no drafts or versions, and content reads
//! (`record`, `getEntry`, `getCollection`, GROQ) never answer them.
const operation = @import("../operation.zig");
const field = @import("../model/field.zig");

pub const namespace: operation.Namespace = .{
    .name = "settings",
    .label = "Settings",
    .area = .site,
    .summary = "Settings: one set of values each, live once saved",
    .details =
    \\A settings set has a name, a label and fields of the kinds content types use
    \\(text, media, reference, money, repeater, ...). `settings define` makes or changes
    \\one; `settings save` writes values, live at once; pages read a set with
    \\`Publr.build.settings('<name>')` and plugins with `ctx.call`. Settings are never
    \\content: a page of the site (the home page included) is a record of a page type,
    \\never a settings set. Administrators define, save and remove; pages read sets that
    \\are public.
    ,
};

/// A field of a set: as a content type's (`name`, `label`, `kind`, `options`, ...).
pub const Field = field.Def;

/// A settings set as `settings.define` takes it.
pub const Def = struct {
    /// What it is known by: `[a-z][a-z0-9_]*`, a plugin's under its own name
    /// (`pages`, `pages.theme`).
    name: []const u8,
    /// What people read: `Site`.
    label: []const u8,
    /// One line under the label.
    description: []const u8 = "",
    /// Pages may read it.
    public: bool = true,
    fields: []const Field = &.{},
};

/// A settings set as `settings.list` shows it.
pub const Summary = struct {
    name: []const u8,
    label: []const u8,
    public: bool,
    /// The plugin that keeps it; empty for the site's own.
    owner: []const u8,
    fields: u32,
};

const example_def: Def = .{
    .name = "site",
    .label = "Site",
    .fields = &.{
        .{
            .name = "site_name",
            .label = "Site name",
            .kind = "string",
        },
        .{
            .name = "phone",
            .label = "Phone",
            .kind = "string",
        },
    },
};

const example_values = "{\"site_name\":\"Bakery on Main\",\"phone\":\"+48 600 000 000\"}";

pub const Define = struct {
    pub const name = "settings.define";
    pub const description = "Make a settings set, or change its fields";
    pub const details =
        \\Admins and plugins. Takes the whole definition: `name`, `label`, optional
        \\`description`, `public` (default true: pages may read it) and `fields`, each as
        \\in `content_type create` (`name`, `label`, `kind`, `validation`, `options`, ...).
        \\Defining a set again with other fields changes it: a field left out is removed
        \\with its value. A plugin defines its sets from its code, as often as what they
        \\depend on changes (a field per app: loop over `apps.list`).
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        definition: Def,
    };
    pub const Out = struct {
        name: []const u8,
        created: bool,
    };
    pub const example: In = .{
        .definition = example_def,
    };
    pub const example_out: Out = .{
        .name = "site",
        .created = true,
    };
    pub const field_docs: operation.Docs(In) = .{
        .definition = "The set's definition",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .name = "Its name",
        .created = "Made now; false when an existing set changed",
    };
};

pub const Get = struct {
    pub const name = "settings.get";
    pub const description = "Read a settings set's values";
    pub const details =
        \\Answers every field's value, as a JSON object; a field never saved is left out.
        \\Anyone may read a public set; others need to be signed in.
    ;
    pub const kind: operation.Kind = .read;
    pub const In = struct {
        name: []const u8,
    };
    pub const Out = struct {
        name: []const u8,
        values: operation.Json,
    };
    pub const example: In = .{
        .name = "site",
    };
    pub const example_out: Out = .{
        .name = "site",
        .values = .{
            .text = example_values,
        },
    };
    pub const field_docs: operation.Docs(In) = .{
        .name = "The set's name",
    };
};

pub const Save = struct {
    pub const name = "settings.save";
    pub const description = "Write values of a settings set; live at once";
    pub const details =
        \\Writes the fields `values` gives; the others keep theirs. Checked against the
        \\fields' validation. Live at once: pages that read the set are built again.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        name: []const u8,
        values: operation.Json,
    };
    pub const Out = struct {
        name: []const u8,
        version: i64,
    };
    pub const example: In = .{
        .name = "site",
        .values = .{
            .text = "{\"phone\":\"+48 600 000 000\"}",
        },
    };
    pub const example_out: Out = .{
        .name = "site",
        .version = 2,
    };
    pub const field_docs: operation.Docs(In) = .{
        .name = "The set's name",
        .values = "The fields to write, as a JSON object",
    };
};

pub const List = struct {
    pub const name = "settings.list";
    pub const description = "List settings sets";
    pub const kind: operation.Kind = .read;
    pub const In = struct {};
    pub const Out = struct {
        sets: []const Summary,
    };
    pub const example: In = .{};
    pub const example_out: Out = .{
        .sets = &.{.{
            .name = "site",
            .label = "Site",
            .public = true,
            .owner = "",
            .fields = 2,
        }},
    };
};

pub const Remove = struct {
    pub const name = "settings.remove";
    pub const description = "Remove a settings set and its values";
    pub const details =
        \\Admins only. The set and its values go to the trash: `trash restore --id` brings
        \\them back.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        name: []const u8,
    };
    pub const Out = struct {
        name: []const u8,
        trash: []const u8 = "",
    };
    pub const example: In = .{
        .name = "site",
    };
    pub const example_out: Out = .{
        .name = "site",
        .trash = "0190a1b2c3d40001a1b2c3d4",
    };
    pub const field_docs: operation.Docs(In) = .{
        .name = "The set's name",
    };
};
