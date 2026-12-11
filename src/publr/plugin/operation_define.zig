//! `publr.operation.define(In, Out, .{ .name, .kind, .authorize, .untrusted_callers,
//! .public_api, .validate, .destructive, .limit, .secret, .deprecated, .fields, .run })`: an
//! operation's parts, without its words. `Described` adds them when the plugin is bound to
//! its doc comments: the description, details, `Fails:` and `Example:` from the comment
//! above it (or its file's `//!`), each field's from the `///` on it.
const std = @import("std");
const public_operation = @import("../operation.zig");
const sdk = @import("../../sdk.zig");
const Error = @import("../operation.zig").Error;
const comptime_json = @import("../../model/comptime_json.zig");
const plugin_define = @import("define.zig");
const PluginCtx = @import("../../sdk/plugin/context.zig").PluginCtx;
const plugin_words = @import("words.zig");
const hint_words = @import("../hint.zig");
const upload_fields = @import("upload_fields.zig");

pub const Kind = public_operation.Kind;
pub const verb_len_max: u32 = 48;

const option_names = [_][]const u8{
    "name",        "kind",  "authorize", "untrusted_callers", "public_api", "validate",
    "destructive", "limit", "secret",    "deprecated",        "run",        "fields",
};

/// A ready answer to who may call, as data a site can read and override; the other kind of
/// `.authorize` is a function of the plugin's own taking the context and the input.
pub const Answer = @import("../authorize.zig").Answer;

pub const Limit = struct {
    per_minute: u32,
};

pub fn define(comptime Input: type, comptime Output: type, comptime options: anytype) type {
    comptime {
        const Options = @TypeOf(options);

        for (std.meta.fieldNames(Options)) |given| {
            if (!plugin_define.listed_in(&option_names, given)) {
                @compileError("operation " ++ options.name ++ ": no option `" ++ given ++ "`");
            }
        }

        const complete = @hasField(Options, "name") and @hasField(Options, "run") and
            @hasField(Options, "kind");

        if (!complete) {
            @compileError("an operation needs `.name`, `.kind` and `.run`");
        }

        if (options.name.len == 0 or options.name.len > verb_len_max) {
            @compileError("operation " ++ options.name ++ ": `.name` is a verb of 1 to 48 chars");
        }

        if (std.mem.indexOfScalar(u8, options.name, '.') != null) {
            @compileError("operation " ++ options.name ++ ": `.name` is the verb alone; " ++
                "the plugin's name goes in front of it");
        }

        if (@hasField(Options, "secret")) {
            for (options.secret) |field| {
                if (!@hasField(Input, @tagName(field))) {
                    @compileError("operation " ++ options.name ++ ": `.secret` names `" ++
                        @tagName(field) ++ "`, which is no field of its input");
                }
            }
        }

        return struct {
            pub const publr_operation_definition = true;
            pub const In = Input;
            pub const Out = Output;
            pub const verb = options.name;
            pub const given = options;
            /// The rule of each `publr.Upload` field of its input (`.fields`).
            pub const uploads = upload_fields.rules_of(options.name, Input, options);
        };
    }
}

pub fn is_definition(comptime Type: type) bool {
    return @typeInfo(Type) == .@"struct" and @hasDecl(Type, "publr_operation_definition");
}

/// The operation the core runs: the definition with its words, named `<plugin>.<verb>`.
pub fn Described(comptime Definition: type, comptime plugin: []const u8, comptime Docs: type) type {
    comptime {
        const options = Definition.given;
        const Options = @TypeOf(options);
        const full_name = plugin ++ "." ++ Definition.verb;
        const words = plugin_define.words(Docs, "operation:" ++ Definition.verb) orelse
            @compileError("operation " ++ full_name ++ ": needs words: a `//!` comment at the " ++
                "top of its file, or `///` right above it");
        const untrusted = @hasField(Options, "untrusted_callers") and options.untrusted_callers;

        if (@hasField(Options, "authorize") and @TypeOf(options.authorize) == Answer) {
            if (options.authorize == .visitor) {
                @compileError("operation " ++ full_name ++ ": leave `.authorize` out; " ++
                    "`.untrusted_callers = true` alone lets anyone call");
            }

            if (options.authorize == .signed_in and !untrusted) {
                @compileError("operation " ++ full_name ++ ": `user_is_signed_in` needs " ++
                    "`.untrusted_callers = true`");
            }
        }

        return struct {
            // Read where it is first used, each operation's words on their own.
            const parsed = sections(full_name, words);

            pub const definition = Definition;
            pub const name = full_name;
            pub const description = parsed.description;
            pub const details = parsed.details;
            pub const find_words = parsed.find_words;
            pub const hint = parsed.hint;
            pub const kind: Kind = options.kind;
            pub const In = Definition.In;
            pub const Out = Definition.Out;
            // JSON at the edge: the example written in the plugin's source, read when it is built.
            pub const example: In = comptime_json.parse(In, parsed.example_in);
            // JSON at the edge: the example written in the plugin's source, read when it is built.
            pub const example_out: Out = comptime_json.parse(Out, parsed.example_out);
            /// The example as written: what an installed plugin's build runs.
            pub const example_json = parsed.example_in;
            pub const example_out_json = parsed.example_out;
            pub const field_docs: public_operation.Docs(In) = field_words(full_name, In, Docs);
            pub const output_docs: public_operation.Docs(Out) = field_words(full_name, Out, Docs);
            pub const failures: []const public_operation.Failure = parsed.failures;
            pub const open = @hasField(Options, "authorize") or untrusted;
            pub const destroys = @hasField(Options, "destructive") and options.destructive;
            pub const untrusted_callers = untrusted;
            pub const public_api = @hasField(Options, "public_api") and options.public_api;
            pub const answer: ?Answer = answer_of(options, untrusted);
            pub const limit: ?Limit = if (@hasField(Options, "limit")) .{
                .per_minute = options.limit.per_minute,
            } else null;
            pub const secret: []const []const u8 = secret_names(options);
            /// The rule of each file its input takes: what core checks a visitor's file
            /// against before it runs.
            pub const uploads = Definition.uploads;
            pub const deprecated: ?public_operation.Deprecated = deprecated_of(options);
            /// The `.validate` function's `///`: what is checked, the "Checked" line.
            pub const checked: []const u8 = plugin_define.words(
                Docs,
                "operation:" ++ Definition.verb ++ ":validate",
            ) orelse "";
            /// The "Who may call it" line: a ready answer in words, or the `.authorize`
            /// function's `///`.
            pub const who_may_call: []const u8 = who_of(
                full_name,
                answer,
                @hasField(Options, "authorize") and @TypeOf(options.authorize) != Answer,
                plugin_define.words(Docs, "operation:" ++ Definition.verb ++ ":authorize"),
            );

            pub fn run(ctx: *PluginCtx, in: In, granted: *const sdk.Grant) Error!Out {
                std.debug.assert(name.len > 0);
                std.debug.assert(granted.allows());
                comptime std.debug.assert(@hasField(Options, "run"));

                const custom = comptime @hasField(Options, "authorize") and
                    @TypeOf(options.authorize) != Answer;

                if (custom) {
                    if (!options.authorize(ctx, in)) {
                        return error.Denied;
                    }
                }

                if (comptime @hasField(Options, "validate")) {
                    var problems: Problems(In) = .{};

                    options.validate(in, &problems);

                    if (!problems.is_empty()) {
                        return problems.refuse(ctx);
                    }
                }

                return options.run(ctx, in);
            }
        };
    }
}

/// Whether the ready answer lets this caller through. Administrators pass every answer,
/// except through an app's address, where they are signed-in people like any other.
/// `plugin_code` is whether a plugin's code made the call: an installed plugin (the caller is
/// the plugin) or a compiled-in one (the caller is still whoever the request is for).
pub fn admits(answer: Answer, caller: sdk.Caller, through_app: bool, plugin_code: bool) bool {
    std.debug.assert(@backingInt(caller) <= @backingInt(sdk.Caller.plugin));
    std.debug.assert(@backingInt(answer) <= @backingInt(Answer.plugin_calls));

    if (!through_app and (caller == .system or held(caller, "admin"))) {
        return true;
    }

    return switch (answer) {
        .visitor => true,
        .signed_in => caller.is_authenticated() and
            (caller != .plugin or caller.person() != null),
        .roles => |names| for (names) |wanted| {
            if (caller == .system or held(caller, wanted)) {
                break true;
            }
        } else false,
        .plugin_calls => caller == .plugin or plugin_code,
    };
}

/// The caller holds the role, or the person a built-in plugin acts for does (`as_person`).
fn held(caller: sdk.Caller, name: []const u8) bool {
    std.debug.assert(name.len > 0);

    return caller.holds(name) or caller.person_holds(name);
}

/// What `.validate` fills: `problems.add(.page, "Must start with /")`. Every problem is told
/// at once, each beside its field.
pub fn Problems(comptime In: type) type {
    return struct {
        const Self = @This();

        items: [sdk.operation.problems_max]public_operation.Problem = undefined,
        len: u32 = 0,

        pub fn add(self: *Self, comptime field: std.meta.FieldEnum(In), reason: []const u8) void {
            std.debug.assert(reason.len > 0);
            std.debug.assert(self.len <= sdk.operation.problems_max);

            if (self.len == sdk.operation.problems_max) {
                return;
            }

            self.items[self.len] = .{
                .field = @tagName(field),
                .message = plugin_words.kept(reason),
            };
            self.len += 1;
        }

        pub fn slice(self: *const Self) []const public_operation.Problem {
            std.debug.assert(self.len <= sdk.operation.problems_max);
            std.debug.assert(self.items.len == sdk.operation.problems_max);

            return self.items[0..self.len];
        }

        pub fn is_empty(self: *const Self) bool {
            std.debug.assert(self.len <= sdk.operation.problems_max);

            return self.len == 0;
        }

        /// Refuses the call with every problem: `Invalid`, answered with a `problems` list.
        pub fn refuse(self: *const Self, ctx: *PluginCtx) error{ Invalid, OutOfMemory } {
            std.debug.assert(!self.is_empty());
            std.debug.assert(self.len <= sdk.operation.problems_max);

            return ctx.refuse(self.slice());
        }
    };
}

const Sections = struct {
    description: []const u8,
    details: []const u8,
    /// The `Find:` line: more words `publr find` matches it by.
    find_words: []const u8,
    /// The `Hint:` line: the fields it is the better fit for.
    hint: ?hint_words.Hint,
    failures: []const public_operation.Failure,
    example_in: []const u8,
    example_out: []const u8,
};

/// An operation's words cut into their parts: the first line, the paragraphs after it, and
/// the `Fails:` and `Example:` sections.
fn sections(comptime full_name: []const u8, comptime words: []const u8) Sections {
    comptime {
        @setEvalBranchQuota(words.len * 50 + 10_000);

        var lines = std.mem.splitScalar(u8, words, '\n');
        const first = std.mem.trim(u8, lines.next().?, " ");
        var details: []const u8 = "";
        var failures: []const public_operation.Failure = &.{};
        var example_in: []const u8 = "";
        var example_out: []const u8 = "";
        var find_words: []const u8 = "";
        var hint: ?hint_words.Hint = null;
        var section: enum { details, fails, example } = .details;
        var reading: enum { none, in, out } = .none;

        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " ");

            if (section == .details and std.mem.startsWith(u8, line, "Find:")) {
                find_words = std.mem.trim(u8, line["Find:".len..], " ");
                continue;
            }

            if (section == .details and std.mem.startsWith(u8, line, "Hint:")) {
                hint = hint_words.parse(std.mem.trim(u8, line["Hint:".len..], " ")) orelse
                    @compileError("operation " ++ full_name ++ ": a `Hint:` line names its " ++
                        "fields, then `: ` and what fits better");
                continue;
            }

            if (std.mem.eql(u8, line, "Fails:")) {
                section = .fails;
                continue;
            }

            if (std.mem.eql(u8, line, "Example:")) {
                section = .example;
                continue;
            }

            switch (section) {
                .details => details = details ++ (if (details.len > 0) "\n" else "") ++ raw,
                .fails => if (line.len > 0) {
                    failures = failures ++ [_]public_operation.Failure{failure(full_name, line)};
                },
                .example => {
                    if (std.mem.startsWith(u8, line, "in:")) {
                        reading = .in;
                        example_in = line["in:".len..];
                    } else if (std.mem.startsWith(u8, line, "out:")) {
                        reading = .out;
                        example_out = line["out:".len..];
                    } else if (reading == .in) {
                        example_in = example_in ++ "\n" ++ line;
                    } else if (reading == .out) {
                        example_out = example_out ++ "\n" ++ line;
                    }
                },
            }
        }

        if (first.len == 0) {
            @compileError("operation " ++ full_name ++ ": the first line of its words is its " ++
                "description");
        }

        if (example_in.len == 0 or example_out.len == 0) {
            @compileError("operation " ++ full_name ++ ": needs `Example:` with an `in:` and " ++
                "an `out:` line of JSON");
        }

        return .{
            .description = first,
            .details = std.mem.trim(u8, details, " \n"),
            .find_words = find_words,
            .hint = hint,
            .failures = failures,
            .example_in = example_in,
            .example_out = example_out,
        };
    }
}

/// `- NotEnoughStock (409): fewer left than asked`; the status defaults to 409. 401 and 429
/// keep core's meaning and no 5xx is a plugin's.
fn failure(comptime full_name: []const u8, comptime line: []const u8) public_operation.Failure {
    comptime {
        const body = std.mem.trim(u8, std.mem.trimStart(u8, line, "-"), " ");
        const colon = std.mem.indexOfScalar(u8, body, ':') orelse
            @compileError("operation " ++ full_name ++ ": a `Fails:` line is " ++
                "`- Name (status): what it means`");
        const head = std.mem.trim(u8, body[0..colon], " ");
        const message = std.mem.trim(u8, body[colon + 1 ..], " ");
        const open = std.mem.indexOfScalar(u8, head, '(');
        const failure_name = std.mem.trim(u8, if (open) |at| head[0..at] else head, " ");
        const status: u16 = if (open) |at|
            std.fmt.parseInt(u16, std.mem.trim(u8, head[at + 1 ..], " )"), 10) catch
                @compileError("operation " ++ full_name ++ ": `" ++ head ++ "` needs a status")
        else
            409;

        if (status == 401 or status == 429 or status < 400 or status > 499) {
            @compileError("operation " ++ full_name ++ ": failure " ++ failure_name ++
                " takes a 4xx status other than 401 and 429");
        }

        const found: public_operation.Failure = .{
            .name = failure_name,
            .status = status,
            .message = message,
        };

        if (!sdk.operation.valid_failure(found)) {
            @compileError("operation " ++ full_name ++ ": failure `" ++ failure_name ++
                "` needs a name of letters starting upper-case and a description");
        }

        return found;
    }
}

/// Every field's `///`, a missing one failing the build.
fn field_words(
    comptime full_name: []const u8,
    comptime Shape: type,
    comptime Docs: type,
) public_operation.Docs(Shape) {
    comptime {
        var docs: public_operation.Docs(Shape) = .{};

        for (std.meta.fieldNames(Shape)) |field_name| {
            // A shape the SDK hands over (`publr.ai.Completion.In`) carries its own words.
            if (@hasDecl(Shape, "field_docs")) {
                @field(docs, field_name) = @field(Shape.field_docs, field_name);
                continue;
            }

            const key = @typeName(Shape) ++ "." ++ field_name;
            const text = plugin_define.words(Docs, key) orelse
                @compileError("operation " ++ full_name ++ ": field `" ++ field_name ++
                    "` of " ++ @typeName(Shape) ++ " needs a `///` comment");

            @field(docs, field_name) = text;
        }

        const done = docs;

        return done;
    }
}

/// The ready answer: the one written, else anyone when untrusted callers were promised,
/// else none (the default: administrators and the roles they granted).
fn answer_of(comptime options: anytype, comptime untrusted: bool) ?Answer {
    comptime {
        const Options = @TypeOf(options);

        const written = @hasField(Options, "authorize");
        const found: ?Answer = if (!written)
            (if (untrusted) .visitor else null)
        else if (@TypeOf(options.authorize) == Answer)
            options.authorize
        else
            null;

        // Anyone only ever where untrusted callers were promised.
        std.debug.assert(found == null or found.? != .visitor or untrusted);

        return found;
    }
}

/// Who may call, as `--help` says it.
fn who_of(
    comptime full_name: []const u8,
    comptime answer: ?Answer,
    comptime custom: bool,
    comptime function_words: ?[]const u8,
) []const u8 {
    comptime {
        if (custom) {
            return function_words orelse "the plugin's own check";
        }

        const ready = answer orelse return "administrators, and roles granted " ++ full_name;

        return switch (ready) {
            .visitor => "anyone",
            .signed_in => "anyone signed in",
            .plugin_calls => "other plugins",
            .roles => |names| roles: {
                var joined: []const u8 = "administrators, and anyone with the role ";

                for (names, 0..) |role, index| {
                    joined = joined ++ (if (index == 0) "" else " or ") ++ role;
                }

                break :roles joined;
            },
        };
    }
}

/// `.deprecated` as written: `.since`, `.removed_on`, `.migration`, and `.instead` when given.
fn deprecated_of(comptime options: anytype) ?public_operation.Deprecated {
    comptime {
        if (!@hasField(@TypeOf(options), "deprecated")) {
            return null;
        }

        const given = options.deprecated;
        var found: public_operation.Deprecated = .{
            .since = given.since,
            .removed_on = given.removed_on,
            .migration = given.migration,
        };

        for (std.meta.fieldNames(@TypeOf(given))) |field| {
            @field(found, field) = @field(given, field);
        }

        const kept = found;

        std.debug.assert(kept.since.len > 0);

        return kept;
    }
}

/// The input fields `.secret` names, masked wherever the call's input is shown.
fn secret_names(comptime options: anytype) []const []const u8 {
    comptime {
        if (!@hasField(@TypeOf(options), "secret")) {
            return &.{};
        }

        var names: [options.secret.len][]const u8 = undefined;

        for (options.secret, 0..) |field, index| {
            names[index] = @tagName(field);
        }

        const kept = names;

        std.debug.assert(kept.len > 0);

        return &kept;
    }
}

test "an operation described from its words" {
    const In = struct {
        page: []const u8,
    };
    const Out = struct {
        yes: u32,
    };
    const Docs = @import("define.zig").Words(.{
        .{ "operation:answer", "Records an answer.\n\nOne per visitor.\n\nFails:\n" ++
            "- Closed (410): answers are closed\n\nExample:\n  in: { \"page\": \"/a\" }\n" ++
            "  out: { \"yes\": 1 }" },
        .{ @typeName(In) ++ ".page", "The page" },
        .{ @typeName(Out) ++ ".yes", "Yes answers" },
    });
    const Definition = define(In, Out, .{
        .name = "answer",
        .kind = .write,
        .untrusted_callers = true,
        .secret = &.{.page},
        .deprecated = .{
            .since = "0.4.0",
            .removed_on = "2027-03-01",
            .instead = "helpful.rate",
            .migration = "Send the rating as `stars`.",
        },
        .run = struct {
            fn run(_: *PluginCtx, _: In) Error!Out {
                return .{
                    .yes = 1,
                };
            }
        }.run,
    });
    const Operation = Described(Definition, "helpful", Docs);

    try std.testing.expectEqualStrings("helpful.answer", Operation.name);
    try std.testing.expectEqualStrings("Records an answer.", Operation.description);
    try std.testing.expectEqualStrings("One per visitor.", Operation.details);
    try std.testing.expectEqualStrings("Closed", Operation.failures[0].name);
    try std.testing.expectEqual(410, Operation.failures[0].status);
    try std.testing.expectEqualStrings("/a", Operation.example.page);
    try std.testing.expectEqual(1, Operation.example_out.yes);
    try std.testing.expectEqualStrings("The page", Operation.field_docs.page);
    try std.testing.expect(Operation.open and Operation.untrusted_callers);
    try std.testing.expectEqual(Answer.visitor, Operation.answer.?);
    try std.testing.expectEqualStrings("page", Operation.secret[0]);
    try std.testing.expectEqualStrings(
        "helpful.answer is deprecated since 0.4.0 and removed on 2027-03-01; " ++
            "call helpful.rate instead. Send the rating as `stars`.",
        comptime sdk.operation.deprecation_text(Operation),
    );
    try std.testing.expectEqualStrings("anyone", Operation.who_may_call);
}

test "--help says what is checked and who may call, in the functions' words" {
    const In = struct {
        page: []const u8,
    };
    const Out = struct {
        yes: u32,
    };
    const Docs = @import("define.zig").Words(.{
        .{ "operation:answer", "Records an answer.\n\nExample:\n  in: { \"page\": \"/a\" }\n" ++
            "  out: { \"yes\": 1 }" },
        .{ "operation:answer:validate", "A page of 1 to 200 characters." },
        .{ "operation:answer:authorize", "The person whose page it is." },
        .{ @typeName(In) ++ ".page", "The page" },
        .{ @typeName(Out) ++ ".yes", "Yes answers" },
    });
    const parts = struct {
        fn run(_: *PluginCtx, _: In) Error!Out {
            return .{
                .yes = 1,
            };
        }

        fn own(_: *PluginCtx, _: In) bool {
            return true;
        }

        fn check(_: In, _: *Problems(In)) void {}
    };
    const Own = Described(define(In, Out, .{
        .name = "answer",
        .kind = .write,
        .authorize = parts.own,
        .validate = parts.check,
        .run = parts.run,
    }), "helpful", Docs);
    const Roles = Described(define(In, Out, .{
        .name = "answer",
        .kind = .write,
        .authorize = Answer{
            .roles = &.{ "moderator", "editor" },
        },
        .run = parts.run,
    }), "helpful", Docs);
    const Default = Described(define(In, Out, .{
        .name = "answer",
        .kind = .write,
        .run = parts.run,
    }), "other", @import("define.zig").Words(.{
        .{ "operation:answer", "Records an answer.\n\nExample:\n  in: { \"page\": \"/a\" }\n" ++
            "  out: { \"yes\": 1 }" },
        .{ @typeName(In) ++ ".page", "The page" },
        .{ @typeName(Out) ++ ".yes", "Yes answers" },
    }));
    var buffer: [2048]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);

    try sdk.help.command(Own, &out);
    try std.testing.expect(std.mem.indexOf(
        u8,
        out.buffered(),
        "\nChecked: A page of 1 to 200 characters.\n" ++
            "Who may call it: The person whose page it is.\n",
    ) != null);
    try std.testing.expectEqualStrings(
        "administrators, and anyone with the role moderator or editor",
        Roles.who_may_call,
    );
    try std.testing.expectEqualStrings("", Default.checked);
    try std.testing.expectEqualStrings(
        "administrators, and roles granted other.answer",
        Default.who_may_call,
    );
}

test "ready answers" {
    const admin: sdk.Caller = .{
        .user = .{
            .id = "ada",
        },
    };
    const editor: sdk.Caller = .{
        .user = .{
            .id = "bo",
            .roles = &.{"editor"},
        },
    };

    try std.testing.expect(admits(.signed_in, editor, true, false));
    try std.testing.expect(!admits(.signed_in, .anonymous, true, false));
    try std.testing.expect(admits(.{
        .roles = &.{"editor"},
    }, editor, false, false));
    try std.testing.expect(!admits(.plugin_calls, admin, true, false));
    try std.testing.expect(admits(.plugin_calls, admin, false, false));
    // A compiled-in plugin's code calling for a visitor: the caller is the visitor.
    try std.testing.expect(!admits(.plugin_calls, .anonymous, true, false));
    try std.testing.expect(admits(.plugin_calls, .anonymous, true, true));
}
