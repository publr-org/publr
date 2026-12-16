//! What a Publr release answers of a site it would take over (`publr site check`,
//! `update.status`): what stops it, the plugins it moves on the way, and the words that hand
//! the work to whoever builds the site.

pub const Kind = enum {
    /// The database is refused, or its migration fails.
    database,
    /// An enabled plugin does not run, and no published version of it does.
    plugin,
    /// An app does not load.
    app,
    /// A page or an island cannot be drawn.
    page,
    /// Opening the copy ended badly: a crash, or longer than a check may take.
    opening,
    /// One of the site's own tests passes on the release it runs and fails on this one.
    @"test",

    /// Whether the site's owner may move all the same: the rest of the site works.
    pub fn passable(kind: Kind) bool {
        return switch (kind) {
            .plugin, .app, .page, .@"test" => true,
            .database, .opening => false,
        };
    }
};

pub const Problem = struct {
    kind: Kind,
    /// What it is in: a plugin's name, an app's, a page as `<app>:<path>`.
    where: []const u8,
    /// The template or file to change, when it is known.
    file: []const u8 = "",
    why: []const u8,
    /// Where a visitor asks for a page or a live island, `/shop` or `/_islands/<key>`, when
    /// it is under a path: what a release with no check of its own is asked for.
    visit: []const u8 = "",
};

/// A plugin the release needs in another version: the marketplace's newest that fits.
pub const Moved = struct {
    name: []const u8,
    from: []const u8,
    to: []const u8,
    /// Its module, as the plugins folder names it.
    hash: []const u8 = "",
    /// What the new version asks that only a person may grant: waiting on its page.
    asks: []const []const u8 = &.{},
};

/// What a check answers.
pub const Report = struct {
    publr: []const u8,
    /// Nothing stops the site from moving: every problem was there before it.
    ok: bool,
    /// What the move would break.
    problems: []const Problem,
    /// Problems past those named.
    more: u32 = 0,
    /// What is broken on the release it runs now too; empty when that was not looked at.
    already: []const Problem = &.{},
    /// The release the site was compared against; empty for none.
    against: []const u8 = "",
    plugins: []const Moved = &.{},
    /// What the site uses that still works on it and a later release will not have.
    leaving: []const @import("site_fits.zig").Item = &.{},
    plugins_checked: u32 = 0,
    pages_checked: u32 = 0,
    /// Its pages on both releases, when they were looked at.
    pages: ?Pages = null,
    /// The site's own tests on both releases, when it has some and they ran.
    tests: ?Tests = null,
    /// The work to do first, as an agent takes it; empty when nothing stops the move.
    prompt: []const u8 = "",
    /// The page with what each check found and the pages when they were looked at, written
    /// with `--report`; empty otherwise.
    report: []const u8 = "",
};

/// The site's pages on the release it runs and on the one it would move to, in a browser.
pub const Pages = struct {
    same: u32,
    /// Those that look different; a person judges them.
    changed: u32,
    /// Those that do not open, lead elsewhere or have a new error: each a problem too.
    broken: u32,
    /// Pages not looked at.
    left: u32 = 0,
    /// The page with both pictures of each; empty when none was asked for.
    report: []const u8 = "",
};

/// Work a computer prepared for a newer release and sent (`publr push`): the site's apps and
/// its own plugins, taken in with the update.
pub const Prepared = struct {
    publr: []const u8,
    /// Who sent it: the device's name.
    by: []const u8,
    at_ms: i64,
};

/// The site's own tests (`publr test`) run on a copy on each release.
pub const Tests = struct {
    /// Pass on both.
    passed: u32,
    /// Pass on the release the site runs and fail on this one: each a problem too.
    failing: u32,
    /// Fail on both: broken already, each listed with `already`.
    broken: u32,
    /// Failed before, pass on this one.
    fixed: u32 = 0,
    /// Why they did not run, when they did not: no browser here.
    not_run: []const u8 = "",
};
