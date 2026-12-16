//! Onboarding steps: `.onboarding = &.{ .{ .title, .description, .read, .save } }` in
//! `define`. When the plugin is first enabled, the admin asks each step in its Set up flow,
//! merged with the steps of the plugins enabled with it: the step's question, a line under
//! it, and the fields of `save`'s input (or only those `.fields` names) filled from what
//! `read` answers, drawn as the settings form draws them, calmer. A step is never required:
//! the plugin works with none answered, and every step's option lives on one of the
//! plugin's own `.form` pages too, the one saving through the same `save`.
const std = @import("std");
const plugin_define = @import("../../sdk/plugin/bound.zig");
const admin_slots = @import("admin_slots.zig");

pub const steps_max: u32 = 8;
pub const title_len_max: u32 = 120;
pub const description_len_max: u32 = 300;

pub const Step = struct {
    /// The question the step asks, as people read it:
    /// `publr.t("Which currency does the shop charge in?")`.
    title: []const u8,
    /// One line under it: why it matters, what happens without an answer.
    description: []const u8 = "",
    /// A read of the plugin's own, no input, answering the fields' values: the form page's.
    read: type,
    /// A write of the plugin's own taking the fields: the one a `.form` page of the plugin
    /// saves through, so the option stays there.
    save: type,
    /// The fields of `save`'s input the step asks, by name; every one when empty.
    fields: []const []const u8 = &.{},
};

/// The plugin's steps, checked: each saves through a `.form` page's `save`.
pub fn steps_of(comptime Plugin: type) []const Step {
    comptime {
        const name = Plugin.manifest.name;

        if (!plugin_define.has(Plugin, "onboarding")) {
            return &.{};
        }

        const steps: []const Step = plugin_define.get(Plugin, "onboarding");

        if (steps.len == 0 or steps.len > steps_max) {
            @compileError("plugin " ++ name ++ ": `onboarding` holds 1 to 8 steps");
        }

        for (steps, 0..) |step, index| {
            check(name, step, admin_slots.pages_of(Plugin));

            for (steps[0..index]) |earlier| {
                asked_once(name, earlier, step);
            }
        }

        return steps;
    }
}

fn check(comptime name: []const u8, comptime step: Step, comptime pages: anytype) void {
    comptime {
        const said = "plugin " ++ name ++ ": onboarding step \"" ++ step.title ++ "\" ";

        if (step.title.len == 0 or step.title.len > title_len_max) {
            @compileError("plugin " ++ name ++ ": an onboarding step's `title` asks its " ++
                "question in 1 to 120 characters");
        }

        if (step.description.len > description_len_max) {
            @compileError(said ++ "says its `description` in up to 300 characters");
        }

        if (step.read.kind != .read) {
            @compileError(said ++ "reads its values with a read: `.read = " ++
                step.read.name ++ "` is not one");
        }

        if (step.save.kind != .write) {
            @compileError(said ++ "saves with a write: `.save = " ++ step.save.name ++
                "` is not one");
        }

        const on_page = for (pages) |page| {
            if (page.form) |form| {
                if (std.mem.eql(u8, form.save.name, step.save.name)) {
                    break true;
                }
            }
        } else false;

        if (!on_page) {
            @compileError(said ++ "saves through " ++ step.save.name ++ ", which no `.form` " ++
                "page of the plugin saves through: the option must stay in its settings " ++
                "too. Add a page with `.form = .{ .read = ..., .save = ... }` naming it");
        }

        for (step.fields) |field| {
            if (!@hasField(step.save.In, field)) {
                @compileError(said ++ "asks `" ++ field ++ "`, which " ++ step.save.name ++
                    " does not take");
            }
        }
    }
}

/// Refuses a field two steps both ask: a person answers each question once. Steps saving
/// through different writes never share a field.
fn asked_once(comptime name: []const u8, comptime earlier: Step, comptime later: Step) void {
    comptime {
        if (!std.mem.eql(u8, earlier.save.name, later.save.name)) {
            return;
        }

        for (asked_of(later)) |field| {
            for (asked_of(earlier)) |before| {
                if (std.mem.eql(u8, field, before)) {
                    @compileError("plugin " ++ name ++ ": onboarding steps \"" ++
                        earlier.title ++ "\" and \"" ++ later.title ++ "\" both ask `" ++
                        field ++ "`: a question is asked once. Name each step's own " ++
                        "fields with `.fields = &.{\"...\"}`");
                }
            }
        }
    }
}

/// The fields a step asks: those `.fields` names, else every field of its save's input.
fn asked_of(comptime step: Step) []const []const u8 {
    comptime {
        std.debug.assert(step.title.len > 0);

        if (step.fields.len > 0) {
            return step.fields;
        }

        return std.meta.fieldNames(step.save.In);
    }
}

/// A step as written in `define` (`.{ .title = ..., .read = ..., .save = ... }`, a literal
/// of its own type once in a list) as a `Step`; a field a step has not is refused by name.
pub fn written(comptime plugin: []const u8, comptime one: anytype) Step {
    comptime {
        const Given = @TypeOf(one);

        if (Given == Step) {
            return one;
        }

        if (@typeInfo(Given) != .@"struct") {
            @compileError("plugin " ++ plugin ++ ": an onboarding step is " ++
                "`.{ .title = publr.t(\"...\"), .read = Read, .save = Save }`");
        }

        for (std.meta.fieldNames(Given)) |name| {
            if (!@hasField(Step, name)) {
                @compileError("plugin " ++ plugin ++ ": an onboarding step has no `." ++ name ++
                    "`: it takes `.title`, `.description`, `.read`, `.save` and `.fields`");
            }
        }

        if (!@hasField(Given, "title") or !@hasField(Given, "read") or !@hasField(Given, "save")) {
            @compileError("plugin " ++ plugin ++ ": an onboarding step needs `.title`, " ++
                "`.read` and `.save`");
        }

        var step: Step = .{
            .title = one.title,
            .read = one.read,
            .save = one.save,
        };

        if (@hasField(Given, "description")) {
            step.description = one.description;
        }

        if (@hasField(Given, "fields")) {
            var names: []const []const u8 = &.{};

            for (one.fields) |name| {
                names = names ++ &[_][]const u8{name};
            }

            step.fields = names;
        }

        return step;
    }
}
