//! `apps rename`: the name people read for an app, changed in its `app.zon` and live at once.
const operation = @import("../../operation.zig");

pub const Rename = struct {
    pub const name = "apps.rename";
    pub const description = "Change the name people read for an app, live";
    pub const details =
        \\Administrators only, and not a device that may save drafts only. Writes `.label` in
        \\the app's `app.zon`, the rest of the file kept as it is, then loads the apps. The
        \\app's `.name`, its folder, its address and its content stay. Not found when no app
        \\has that `.name`; invalid when the label is empty, longer than 64 bytes or more than
        \\one line.
    ;
    pub const kind: operation.Kind = .write;
    pub const In = struct {
        app: []const u8,
        label: []const u8,
    };
    pub const Out = struct {
        app: []const u8,
        label: []const u8,
    };
    pub const example: In = .{
        .app = "www",
        .label = "Bakery",
    };
    pub const example_out: Out = .{
        .app = "www",
        .label = "Bakery",
    };
    pub const field_docs: operation.Docs(In) = .{
        .app = "The app's `.name`, as `apps list` answers it",
        .label = "What people read from now on",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .app = "The app's `.name`, unchanged",
        .label = "What people read now",
    };
};
