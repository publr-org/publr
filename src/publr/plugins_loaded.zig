//! Core's own event when the installed plugins were loaded again after an administrator
//! changed them (installed, enabled, updated), emitted outside any operation:
//! `publr.on(publr.PluginsLoaded, run)`. A plugin keeping something that depends on the
//! project (a settings field per app) sets it up here, and on `publr.AppsLoaded`.

pub const PluginsLoaded = @import("plugin/hook_define.zig").event(.{
    .name = "plugins.loaded",
    .payload = struct {
        /// The operation that changed them: `plugin.enable`
        operation: []const u8,
    },
});
