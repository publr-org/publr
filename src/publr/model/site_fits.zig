//! What a Publr release answers of a site from its files alone (`publr site fits`): whether
//! the release still has everything the site uses of Publr. Asked first, before a copy of the
//! site is made and opened (`site_check.zig`).

/// One use of something the release lacks, or is losing.
pub const Item = struct {
    /// A file of the site as `apps/shop/content/index.publr`; a plugin's name.
    where: []const u8,
    /// The line in the file; 0 for a plugin.
    line: u32 = 0,
    /// `Publr.build.getCollection`, `set:markdown`, `orders.add`; empty for a whole file.
    uses: []const u8 = "",
    why: []const u8,
    /// The day it goes, for what still works.
    removed_on: []const u8 = "",
    /// What to write in its place, when there is one.
    instead: []const u8 = "",
    migration: []const u8 = "",
};

pub const Report = struct {
    publr: []const u8,
    /// The release has everything the site's files name.
    ok: bool,
    /// What it lacks: the site would break there.
    lacking: []const Item,
    /// What it still has, and a later release will not.
    leaving: []const Item,
    /// Plugins that do not run on it as they are: a version that does is looked for next.
    plugins: []const Item,
    /// What does not work on any release: a plugin here has no such operation.
    broken: []const Item,
    /// Where a name is put together while the page runs, so it was not looked at.
    unread: []const Item,
    /// Findings past those named.
    more: u32 = 0,
    files_read: u32,
    plugins_read: u32,
};
