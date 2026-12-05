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

const starter_files = [_]File{
    .{
        .path = "content/index.publr",
        .data = @embedFile("starter/www/content/index.publr"),
    },
    .{
        .path = "public/style.css",
        .data = @embedFile("starter/www/public/style.css"),
    },
};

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
        .files = &starter_files,
        .steps = &.{
            "Open your site and look at the starting page",
            "Replace it with your own home page",
            "Add the pages you need, like About and Contact",
        },
        .message = "This Publr project was just set up as a website: one app, `www`, " ++
            "answering at `/`, with a starting page to replace. The person wants: " ++
            ask_mark ++ "." ++ after_message,
        .message_unasked = "This Publr project was just set up as a website: one app, " ++
            "`www`, answering at `/`, with a starting page to replace. Ask the person what " ++
            "the site is for, then build it." ++ after_message,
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
        .files = &starter_files,
        .steps = &.{
            "Hand the move to your AI tool: it brings the pages, posts and pictures over",
            "Compare the two sites page by page",
        },
        .message = "This Publr project was just set up to take over an existing site: one " ++
            "app, `www`, answering at `/`, with a starting page to replace. Move the " ++
            "person's site here: its pages, posts, pictures and look. What they said: " ++
            ask_mark ++ ". Ask for the old site's address or an export if you do not have " ++
            "it." ++ after_message,
        .message_unasked = "This Publr project was just set up to take over an existing " ++
            "site: one app, `www`, answering at `/`, with a starting page to replace. Ask " ++
            "the person for the old site's address or an export, then move its pages, " ++
            "posts, pictures and look here." ++ after_message,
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

test "every preset is complete, its name unique and its app one Publr can load" {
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

        for (all[index + 1 ..]) |other| {
            try std.testing.expect(!std.mem.eql(u8, preset.name, other.name));
        }
    }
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
