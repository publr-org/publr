//! The kinds of app a project starts with, or adds later: each one an app (copied in, then
//! the project's own), the plugins it needs, its next steps for people building by hand and
//! its first message for an agent. `preset.list` lists them, `preset.apply` adds one; Desktop,
//! the `publr` command, Cloud and the admin offer the same list from there.
const std = @import("std");
const public = @import("../publr/operations/preset.zig");

pub const File = struct {
    /// Under the app's folder: `content/index.publr`.
    path: []const u8,
    data: []const u8,
};

pub const Question = public.Question;
pub const Setting = public.Setting;
pub const answer_mark = public.answer_mark;

pub const Preset = struct {
    /// What it is known by: `website`.
    name: []const u8,
    /// What people pick: `Website`.
    label: []const u8,
    /// One line under the label.
    description: []const u8,
    /// The app's name and folder, and its label in the admin.
    app: []const u8,
    app_label: []const u8,
    /// Where the app answers when it is the project's first: `/`.
    mount: []const u8,
    files: []const File,
    /// Marketplace plugins it needs, installed with it.
    plugins: []const []const u8 = &.{},
    /// The content types and settings fields its words and files assume those plugins give
    /// (`pages.page`; `pages` `home_www`): a release fails when the marketplace's lack one.
    types: []const []const u8 = &.{},
    settings: []const Setting = &.{},
    /// What a person building by hand does next, in order.
    steps: []const []const u8,
    /// The first message for an agent; `{ask}` is where the person's own words go.
    message: []const u8,
    /// The first message when the person said nothing about what they want.
    message_unasked: []const u8,
    /// What Build asks for it, in order; the answers, as each `said` puts them, joined by
    /// commas, are the person's words in `message`.
    questions: []const Question,
};

/// Where the person's words go in a first message.
pub const ask_mark = "{ask}";

/// A website's: its home page and every other page drawn from the `pages` plugin's pages,
/// the home page the one chosen for the app in Settings › System › Pages.
const website_files = [_]File{
    .{
        .path = "content/index.publr",
        .data = @embedFile("starter/website/content/index.publr"),
    },
    .{
        .path = "content/[slug].publr",
        .data = @embedFile("starter/website/content/[slug].publr"),
    },
    .{
        .path = "public/style.css",
        .data = @embedFile("starter/www/public/style.css"),
    },
};

/// What a website's files and first message assume of the `pages` plugin.
const website_types = [_][]const u8{"pages.page"};
const website_settings = [_]Setting{.{
    .set = "pages",
    .field = "home_www",
}};

/// What a website's first message says about its pages and settings.
const pages_message = " Its pages, the home page included, are records of `pages.page` " ++
    "(the `pages` plugin, installed with it): write the home page as one, publish it and " ++
    "choose it with `publr settings save --name pages --values " ++
    "'{\"home_www\":\"<id>\"}'` (`home_<app>` for each app); every other page answers " ++
    "at its slug. Never make a " ++
    "content type or a settings set for a page. Settings (`publr settings define`) are for " ++
    "what is not a page: the site's name, contact details, the footer.";

const move_message = " Its markup goes in templates and components; its words and pictures in " ++
    "fields the person edits, never a page's HTML pasted into a record (`publr find \"copy a " ++
    "static site\"` says how).";

const after_message = " For each feature, run `publr find \"<what it needs>\"` first and " ++
    "build it the way the answer says. When it works, show the person the site.";

pub const all = [_]Preset{
    .{
        .name = "website",
        .label = "Website",
        .description = "Pages for a business, a person or a project",
        .app = "www",
        .app_label = "Website",
        .mount = "/",
        .files = &website_files,
        .plugins = &.{"pages"},
        .types = &website_types,
        .settings = &website_settings,
        .steps = &.{
            "Write your home page in Content › Pages",
            "Choose it as the home page in Settings › System › Pages",
            "Add the pages you need, like About and Contact",
        },
        .message = "This Publr project was just set up as a website: one app, `www`, " ++
            "answering at `/`." ++ pages_message ++ " The person wants: " ++ ask_mark ++
            "." ++ after_message,
        .message_unasked = "This Publr project was just set up as a website: one app, " ++
            "`www`, answering at `/`." ++ pages_message ++ " Ask the person what the site " ++
            "is for, then build it." ++ after_message,
        .questions = &.{.{
            .name = "describe",
            .label = "Describe it",
            .kind = .words,
            .placeholder = "A bakery site with the daily menu and opening hours",
            .said = answer_mark,
        }},
    },
    .{
        .name = "move",
        .label = "Move my site",
        .description = "From WordPress or another site",
        .app = "www",
        .app_label = "Website",
        .mount = "/",
        .files = &website_files,
        .plugins = &.{"pages"},
        .types = &website_types,
        .settings = &website_settings,
        .steps = &.{
            "Hand the move to your AI tool: it brings the pages, posts and pictures over",
            "Compare the two sites page by page",
        },
        .message = "This Publr project was just set up to take over an existing site: one " ++
            "app, `www`, answering at `/`." ++ pages_message ++ " Move the " ++
            "person's site here: its pages, posts, pictures and look. What they said: " ++
            ask_mark ++ ". Ask for the old site's address or an export if you do not have " ++
            "it." ++ move_message ++ after_message,
        .message_unasked = "This Publr project was just set up to take over an existing " ++
            "site: one app, `www`, answering at `/`." ++ pages_message ++ " Ask " ++
            "the person for the old site's address or an export, then move its pages, " ++
            "posts, pictures and look here." ++ move_message ++ after_message,
        .questions = &.{
            .{
                .name = "address",
                .label = "Its address",
                .kind = .address,
                .required = true,
                .placeholder = "https://example.com",
                .said = "the old site is at " ++ answer_mark,
            },
            .{
                .name = "built_with",
                .label = "What it's built with",
                .kind = .line,
                .placeholder = "WordPress, Wix, Squarespace",
                .said = "it is built with " ++ answer_mark,
            },
        },
    },
};

/// The preset named `name`, or null.
pub fn find(name: []const u8) ?*const Preset {
    std.debug.assert(all.len > 0);

    for (&all) |*preset| {
        if (std.mem.eql(u8, preset.name, name)) {
            return preset;
        }
    }

    return null;
}

/// The first message for an agent, with the person's words in it.
pub fn message_of(arena: std.mem.Allocator, preset: *const Preset, ask: []const u8) ![]const u8 {
    std.debug.assert(preset.message.len > 0);

    const words = std.mem.trim(u8, ask, " \t\r\n.");

    if (words.len == 0) {
        return preset.message_unasked;
    }

    return std.mem.replaceOwned(u8, arena, preset.message, ask_mark, words);
}

test "every preset is complete and unique; what it assumes comes from its plugins" {
    const valid_name = @import("../publr/model/app.zig").valid_name;

    for (all, 0..) |preset, index| {
        try std.testing.expect(valid_name(preset.name));
        try std.testing.expect(valid_name(preset.app));
        try std.testing.expect(preset.label.len > 0 and preset.description.len > 0);
        try std.testing.expect(preset.files.len > 0 and preset.steps.len > 0);
        try std.testing.expect(std.mem.indexOf(u8, preset.message, ask_mark) != null);
        try std.testing.expect(std.mem.indexOf(u8, preset.message_unasked, ask_mark) == null);
        try std.testing.expect(preset.questions.len > 0);

        for (preset.questions, 0..) |question, at| {
            try std.testing.expect(valid_name(question.name) and question.label.len > 0);
            try std.testing.expect(std.mem.indexOf(u8, question.said, answer_mark) != null);

            for (preset.questions[at + 1 ..]) |other| {
                try std.testing.expect(!std.mem.eql(u8, question.name, other.name));
            }
        }

        for (preset.types) |name| {
            const dot = std.mem.indexOfScalar(u8, name, '.') orelse return error.TestBadType;

            try std.testing.expect(installed(preset, name[0..dot]));
            try std.testing.expect(std.mem.indexOf(u8, preset.message, name) != null);
        }

        for (preset.settings) |setting| {
            try std.testing.expect(installed(preset, setting.set));
            try std.testing.expect(std.mem.indexOf(u8, preset.message, setting.field) != null);
        }

        for (all[index + 1 ..]) |other| {
            try std.testing.expect(!std.mem.eql(u8, preset.name, other.name));
        }
    }
}

/// Whether `plugin` is one the preset installs.
fn installed(preset: Preset, plugin: []const u8) bool {
    std.debug.assert(plugin.len > 0);

    for (preset.plugins) |name| {
        if (std.mem.eql(u8, name, plugin)) {
            return true;
        }
    }

    return false;
}

test "the first message carries the person's words, or asks for them" {
    const arena = std.testing.allocator;
    const website = find("website").?;
    const asked = try message_of(arena, website, "A site for my bakery.");
    defer arena.free(asked);

    try std.testing.expect(std.mem.indexOf(u8, asked, "A site for my bakery.") != null);
    try std.testing.expect(std.mem.indexOf(u8, asked, ask_mark) == null);
    const unasked = try message_of(arena, website, " ");

    try std.testing.expectEqualStrings(website.message_unasked, unasked);
}
