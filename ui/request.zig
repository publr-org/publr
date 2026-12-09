//! What an admin view reads as `Publr.request` while it renders on the server: who is
//! signed in and where the page stands. The admin fills it once per page from the
//! session; pjsx hands it down through every component call, so no page forwards it.
//! `Shape` takes the node type so the build tool can read the fields without the
//! render runtime.

pub fn Shape(comptime Node: type) type {
    return struct {
        session: struct {
            /// Empty on the pages before sign-in.
            name: []const u8,
            email: []const u8,
            csrf: []const u8,
            /// The signed-in user's picture, served from the admin's own address.
            avatar: []const u8,
        },
        admin: struct {
            /// What the project's addresses start with when it is served under a path
            /// (`/environments/dev`); empty at the root.
            base: []const u8,
            /// The address asked for, without the query.
            path: []const u8,
            /// Where the admin's own files are, with their version (`/admin/assets/<version>`):
            /// the stylesheet, the stores, the runtime and the editor, kept by browsers for a
            /// year.
            assets: []const u8,
            /// The rail section the page is in: `build`, `content`, `media`, `settings`,
            /// `design` (no rail item), or `section` (a plugin's, its sidebar heading in
            /// `sidebar_heading`).
            area: []const u8,
            /// Structure, for whoever may change a content type.
            can_structure: bool,
            /// Settings, for whoever may manage the accounts.
            can_settings: bool,
            /// View as in the account menu: `on` for an administrator, `off` (shown, not
            /// chosen) while viewing as another administrator, empty for anyone else.
            view_as: []const u8 = "",
            /// Whom the admin is viewed as; empty when it is not.
            viewing_as: []const u8 = "",
            /// Sensitive data in the account menu, for whoever may manage `secret.key` while
            /// it is encrypted: `sealed` (Reveal) or `opened` (Seal); empty otherwise.
            sealing: []const u8 = "",
            /// While `sealed`: the passkeys that may open it (JSON) and their script.
            sealing_passkeys: []const u8 = "",
            sealing_script: []const u8 = "",
            /// What plugins put in the top bar for this viewer.
            top_bar: ?Node,
            /// Inside a session (a branch): the bar over the whole admin saying whose it is,
            /// that it is not live, and the ways to its review and back to the live site.
            session_bar: ?Node = null,
            /// The pages the person pinned, after the admin's own.
            rail: ?Node = null,
            /// Whose admin it is (a plugin's `admin_brand`): its name in the title, empty for
            /// Publr, and its mark's address in the rail, empty for Publr's.
            brand: []const u8 = "",
            brand_mark: []const u8 = "",
            /// One of the pinned pages is the one shown: it is lit, not its area's.
            pinned_lit: bool = false,
            /// The approvals and removal lists waiting for the person, beside Build on the
            /// rail; empty for none.
            build_waiting: []const u8 = "",
            /// The area's sidebar, drawn only when the chrome reaches it.
            sidebar: ?Node,
            /// The sidebar's heading, for a plugin's section; the admin's own otherwise.
            sidebar_heading: ?Node = null,
            /// Plugins' own icons, their drawings sanitized, beside the set's sprite.
            plugin_icons: ?Node = null,
            /// The plugin's section the page is in, and where it opens: the crumbs' first.
            section: []const u8 = "",
            section_href: []const u8 = "",
            /// The site of the app the admin shows (the only one, or the one chosen); empty
            /// while it shows several. On phones the rail links to it.
            site_href: []const u8 = "",
            /// The sheet alone, without the rail and the sidebar: the AI workspace's preview
            /// asks for it with `?framed=1`.
            framed: bool = false,
            /// In a plugin's frame: the page is as tall as what it shows, scrolled by the
            /// admin around the frame, which grows to it; never a scroll of its own.
            grows: bool = false,
            /// A paste with nothing focused asks the agent: a provider is connected and the
            /// person may ask, on a page that is not in a frame.
            can_ask: bool = false,
            /// Administrators see background work in the top bar, outside a frame.
            can_watch_work: bool = false,
            /// The language the admin speaks to the person (`pl`): `<html lang>`, and the
            /// catalogue the page's script loads; `en` needs none.
            locale: []const u8 = "en",
            /// Where the catalogue's script is, with its version; empty for English.
            messages: []const u8 = "",
            /// The sealing script, when a vault on the site names roles: staff make their own
            /// key and serve the roles they hold on every page; empty otherwise.
            vault: []const u8 = "",
            /// The account menu's languages, while a plugin translates the admin.
            language_menu: ?Node = null,
        },
        /// What runs the views' compiled expressions for their first values
        /// (`runtime.Expressions`), set by the render; not something a view reads.
        publr_expressions: ?*const anyopaque = null,
        /// The catalogue `Publr.t` reads the person's language from (`runtime.Translator`),
        /// set by the admin; null renders the source text.
        publr_translations: ?*const anyopaque = null,
        /// The same catalogue as a script, for the expressions the script engine runs.
        publr_catalogue: []const u8 = "",
        /// The class book the page's classes are written with (`publr_jit.Book`): a site's,
        /// built when its app loaded; null writes the admin's.
        publr_classes: ?*const anyopaque = null,
        /// The templates the page has written a prototype for (`runtime.Templates`), set
        /// by the render: a prototype of fixed text goes out once per page.
        publr_templates: ?*anyopaque = null,
    };
}

pub const Request = Shape(@import("runtime").Node);
