//! Presets: the kinds of app a project starts with or adds later (a website, a shop, a
//! move from another site). One preset is an app, the plugins it needs, its next steps for
//! people building by hand and its first message for an agent. Desktop, the `publr`
//! command, Cloud and the admin offer the same list, from `preset.list`.
const operation = @import("../operation.zig");

pub const namespace: operation.Namespace = .{
    .name = "preset",
    .label = "Presets",
    .area = .site,
    .summary = "The kinds of app a project starts with, or adds later",
    .details =
    \\`preset list` names every preset: what people pick, the app it adds, the plugins it
    \\installs and its next steps. `preset apply` adds one to the project: its app is
    \\written to `apps/<app>/` (then the project's own) and its plugins are installed in
    \\the background. A project needs no app at all: one with none opens the admin.
    \\Administrators only.
    ,
};

/// What a preset asks before an agent starts (the admin's Build box asks it): each answer
/// goes into the agent's first message as `said` says it.
pub const Question = struct {
    /// What the answer is known by: `address`.
    name: []const u8,
    /// What people read above it: `Its address`.
    label: []const u8,
    /// `words`: the box's own text, several lines; `line`: one line; `address`: a web
    /// address.
    kind: Kind,
    required: bool = false,
    /// An example of an answer, shown while it is empty.
    placeholder: []const u8 = "",
    /// How the first message says an answer: `{answer}` is where it goes.
    said: []const u8,

    pub const Kind = enum { words, line, address };
};

/// Where an answer goes in a question's `said`.
pub const answer_mark = "{answer}";

/// A settings field a preset's words or files assume its plugins give: `pages` `home_www`.
pub const Setting = struct {
    set: []const u8,
    field: []const u8,
};

/// One preset, as `preset.list` shows it.
pub const Entry = struct {
    name: []const u8,
    label: []const u8,
    description: []const u8,
    app: []const u8,
    plugins: []const []const u8,
    steps: []const []const u8,
    /// What Build asks for it; the answers, as each `said` puts them and joined by commas,
    /// are the person's words (`ask`).
    questions: []const Question = &.{},
    /// The content types and settings fields its words and files assume its plugins give;
    /// a release fails when the marketplace's plugins lack one.
    types: []const []const u8 = &.{},
    settings: []const Setting = &.{},
};

pub const List = struct {
    pub const name = "preset.list";
    pub const description = "Every kind of app a project can start with or add";
    pub const find_words = "starter, template, blueprint, recipe, kind of site, new app, " ++
        "website, shop, store, blog, move a site, migrate from WordPress";
    pub const details =
        \\Administrators only. In the order people are offered them, the first the one
        \\picked when nobody chooses. Changes nothing.
    ;
    pub const kind: operation.Kind = .read;
    /// Asked before there is a project (Desktop's welcome, `publr new`): run in any folder.
    pub const needs_no_site = true;
    pub const In = struct {};
    pub const Out = struct {
        presets: []const Entry,
    };
    pub const example: In = .{};
    pub const example_out: Out = .{
        .presets = &.{.{
            .name = "website",
            .label = "Website",
            .description = "Pages for a business, a person or a project",
            .app = "www",
            .plugins = &.{},
            .steps = &.{"Open your site and look at the starting page"},
        }},
    };
    pub const field_docs: operation.Docs(In) = .{};
    pub const output_docs: operation.Docs(Out) = .{
        .presets = "Each preset: `name` (for `preset apply`), `label` and `description` " ++
            "(what people see), `app` (the app it adds), `plugins` (installed with it), " ++
            "`steps` (what a person building by hand does next), `questions` (what to ask " ++
            "first: `name`, `label`, `kind` `words`, `line` or `address`, `required`, " ++
            "`placeholder`, and `said`, how an answer goes into `ask`, at `{answer}`), " ++
            "`types` and `settings` (the content types and settings fields, `set` and " ++
            "`field`, its words and files assume its plugins give)",
    };
};

pub const Apply = struct {
    pub const name = "preset.apply";
    pub const description = "Add a kind of app to the project: its app, its plugins";
    pub const find_words = "start a website, make a shop, add a blog, add an app, " ++
        "set up the site, start from a template, move my site here";
    pub const details =
        \\Administrators only. Writes the preset's app into `apps/<app>/`, where `serve`
        \\loads it on its own; from then on it is the project's own to change. The first app
        \\answers at the preset's place (`/`); `app` names another (a second website: `app
        \\blog` answers at `/blog`). Refused when an app of that name is there already, or
        \\another app answers at that place. The preset's plugins are installed in the
        \\background: `asked` is for `job answer`, empty when it has none. `message` is the
        \\first message to hand an agent, with the person's words (`ask`) in it.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        preset: []const u8,
        app: []const u8 = "",
        ask: []const u8 = "",
    };
    pub const Out = struct {
        app: []const u8,
        path: []const u8,
        plugins: []const []const u8,
        asked: []const u8,
        steps: []const []const u8,
        message: []const u8,
    };
    pub const example: In = .{
        .preset = "website",
        .ask = "A site for my bakery with opening hours",
    };
    pub const example_out: Out = .{
        .app = "www",
        .path = "/",
        .plugins = &.{"pages"},
        .asked = "5f1c0a9e2b7d4c3a8e6f1b2c",
        .steps = &.{"Open your site and look at the starting page"},
        .message = "This Publr project was just set up as a website: …",
    };
    pub const field_docs: operation.Docs(In) = .{
        .preset = "The preset's name, from `preset list`",
        .app = "The app's name and folder, when not the preset's own; it answers at " ++
            "`/<app>`",
        .ask = "What the person wants, in their words, for the agent's first message",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .app = "The app added",
        .path = "Where it answers",
        .plugins = "The plugins being installed with it",
        .asked = "For `job answer`: the plugins' install; empty with none",
        .steps = "What a person building by hand does next",
        .message = "The first message for an agent",
    };
};
