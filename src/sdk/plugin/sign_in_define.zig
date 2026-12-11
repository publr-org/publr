//! `.sign_in_providers` on `publr.plugin.define`: each provider's steps checked against the
//! shapes in `publr.sign_in` and the plugin's own `.operations`, and kept as data
//! (`model/sign_in.zig`): what the registry merges for built-in plugins and the manifest
//! carries for installed ones.
const std = @import("std");
const model = @import("../../model/sign_in.zig");
const public = @import("../../publr/sign_in.zig");
const plugin_define = @import("bound.zig");

pub fn declared_of(comptime Plugin: type) []const model.Declared {
    comptime {
        const plugin = Plugin.manifest.name;
        var list: []const model.Declared = &.{};

        std.debug.assert(plugin.len > 0);

        if (!plugin_define.has(Plugin, "sign_in_providers")) {
            return &.{};
        }

        for (Plugin.options.sign_in_providers) |written| {
            const given = typed(written);
            const made = declared_one(Plugin, given);

            if (model.problem(made)) |message| {
                @compileError("plugin " ++ plugin ++ ": sign-in provider `" ++ given.name ++
                    "`: " ++ message);
            }

            list = list ++ &[_]model.Declared{made};
        }

        if (list.len > model.providers_max) {
            @compileError("plugin " ++ plugin ++
                ": more sign-in providers than a login page holds");
        }

        const done = list;

        return done;
    }
}

/// `written` as `define` was given it (an anonymous literal, or the type itself) as the
/// public type.
fn typed(comptime written: anytype) public.SignInProvider {
    comptime {
        const Written = @TypeOf(written);

        std.debug.assert(written.name.len > 0);

        if (Written == public.SignInProvider) {
            return written;
        }

        var made: public.SignInProvider = .{
            .name = written.name,
            .label = written.label,
            .icon = written.icon,
        };

        for (.{ "path", "available", "authorize", "exchange" }) |field| {
            if (@hasField(Written, field)) {
                @field(made, field) = @field(written, field);
            }
        }

        if (@hasField(Written, "ask")) {
            made.ask = .{
                .field = written.ask.field,
                .label = written.ask.label,
                .send = written.ask.send,
            };
        }

        if (@hasField(Written, "browser")) {
            made.browser = .{
                .options = written.browser.options,
            };
        }

        if (@hasField(Written, "from_request")) {
            made.from_request = .{
                .header = written.from_request.header,
                .read = written.from_request.read,
                .organization_member = if (@hasField(
                    @TypeOf(written.from_request),
                    "organization_member",
                )) written.from_request.organization_member else null,
            };
        }

        return made;
    }
}

fn declared_one(comptime Plugin: type, comptime given: public.SignInProvider) model.Declared {
    comptime {
        std.debug.assert(given.name.len > 0);

        const step = struct {
            fn named(comptime Operation: ?type, comptime In: type, comptime Out: type) []const u8 {
                const Found = Operation orelse return "";

                return operation_of(Plugin, given.name, Found, In, Out);
            }
        };

        return .{
            .name = given.name,
            .path = given.path,
            .label = given.label,
            .icon = given.icon,
            .plugin = Plugin.manifest.name,
            .available = step.named(given.available, public.Offer, public.Available),
            .authorize = step.named(given.authorize, public.Authorize, public.Location),
            .exchange = step.named(given.exchange, public.Callback, public.Claims),
            .ask = if (given.ask) |asking| .{
                .field = asking.field,
                .label = asking.label,
                .send = step.named(asking.send, public.Send, public.Sent),
            } else null,
            .browser = if (given.browser) |prompt| .{
                .options = step.named(prompt.options, public.Challenge, public.Prompt),
            } else null,
            .from_request = if (given.from_request) |reading| .{
                .header = reading.header,
                .read = step.named(reading.read, public.Header, public.Read),
                .organization_member = step.named(
                    reading.organization_member,
                    public.Claims,
                    public.Member,
                ),
            } else null,
        };
    }
}

/// `<plugin>.<operation>`: one of the plugin's own `.operations`, taking `In`, answering
/// `Out`.
fn operation_of(
    comptime Plugin: type,
    comptime provider: []const u8,
    comptime Operation: type,
    comptime In: type,
    comptime Out: type,
) []const u8 {
    comptime {
        const plugin = Plugin.manifest.name;
        const where = "plugin " ++ plugin ++ ": sign-in provider `" ++ provider ++ "`: ";

        if (!@hasDecl(Operation, "In") or !@hasDecl(Operation, "Out")) {
            @compileError(where ++ "a step is an operation made with `publr.operation.define`");
        }

        const verb = if (@hasDecl(Operation, "verb")) Operation.verb else Operation.name;

        if (Operation.In != In or Operation.Out != Out) {
            @compileError(where ++ "`" ++ verb ++ "` takes `publr.sign_in." ++
                short(@typeName(In)) ++ "` and answers `publr.sign_in." ++
                short(@typeName(Out)) ++ "`");
        }

        for (plugin_define.get(Plugin, "operations")) |Listed| {
            const same = Listed == Operation or
                (@hasDecl(Listed, "definition") and Listed.definition == Operation);

            if (same) {
                return Listed.name;
            }
        }

        @compileError(where ++ "`" ++ verb ++ "` is not in the plugin's `.operations`");
    }
}

fn short(comptime name: []const u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return name;

    return name[dot + 1 ..];
}
