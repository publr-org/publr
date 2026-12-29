//! `<mount>/_actions/app.<plugin>.<verb>`: an app's pages call any operation a plugin made
//! with `publr.operation.define`, as the visitor, with the app's own `ctx.app` and
//! `.plugins` fence. Credentials and `.authorize` decide who gets through: without
//! `.untrusted_callers` only a signed-in person it lets in, an administrator being just a
//! signed-in person here. Only `.untrusted_callers` operations answer other sites' pages,
//! without cookies. An island posts JSON (with `Publr-Request: 1`); a plain `<form>` posts
//! its fields and is sent back with a 303 to its `redirect` field, or to the page it came
//! from. Core's own operations are exposed on their own.

const std = @import("std");
const deps = @import("../../lib/deps.zig");
const http = @import("../../lib/http.zig");
const sdk = @import("../../sdk.zig");
const registry = @import("../../server/registry.zig");
const identity = @import("../rest/identity.zig");
const rest_auth = @import("../rest/auth.zig");
const cli = @import("../cli.zig");
const sandboxed_cli = @import("../cli/sandboxed_plugins.zig");
const context = @import("context.zig");
const visitor = @import("visitor.zig");
const framed = @import("framed.zig");
const languages = @import("languages.zig");
const Project = @import("../../server/project.zig").Project;
const Target = Project.Target;

const Request = http.Request;
const Response = http.Response;
const Form = http.Form;
const action_files = @import("action_files.zig");
const Sent = action_files.Sent;
const Given = action_files.Given;
const Kept = action_files.Kept;
const media = @import("../../operations/media.zig");
const record = @import("../../operations/record.zig");
const uploads = @import("../../sdk/uploads.zig");
const call_json = @import("../../sdk/call_json.zig");
const Json = sdk.operation.Json;
const Rule = @import("../../model.zig").upload.Rule;
const action_answer = @import("action_answer.zig");

/// Where an app's pages call: `<mount>/_actions/app.<plugin>.<verb>`, the operation's name in
/// the address so core knows it before reading a byte of the body.
pub const actions_prefix = "/_actions/";
pub const body_bytes_max: u32 = 1 << 20;
const word_bytes_max: u32 = 64;
/// `app.`, a plugin and a verb with a dot between: the longest name an address carries.
const action_bytes_max: u32 = "app.".len + word_bytes_max + 1 + word_bytes_max;
/// The header a fetch from the app's own pages sends: a page on another site cannot send
/// it without the browser asking first.
pub const request_header = "publr-request";

pub fn call(
    project: *const Project,
    target: Target,
    request: *Request,
    response: *Response,
    ctx: *http.Context,
    sent: ?*Sent,
) anyerror!void {
    std.debug.assert(ctx.user_data != null);

    std.debug.assert(std.mem.startsWith(u8, target.path, actions_prefix));

    const action = action_of(project, target.path[actions_prefix.len..]);
    const name = if (action) |found| found.name else null;

    // Another site's page asks first (OPTIONS) and calls without cookies, as an anonymous
    // visitor: only an operation for untrusted callers says yes.
    if (request.method() == .options) {
        const found = action orelse return not_found(response);

        return preflight(response, found.untrusted);
    }

    if (request.method() != .post) {
        return rest_auth.refuse(
            response,
            .method_not_allowed,
            "MethodNotAllowed",
            "Use POST: every operation is called with POST, reads too.",
        );
    }

    // The administrator's frame posts from an opaque origin, as a visitor (`framed.zig`).
    const same = identity.origin_of(request) == .same or framed.from_frame(request);
    const content_type = request.header("content-type") orelse "";
    const as_form = std.mem.startsWith(u8, content_type, "application/x-www-form-urlencoded");
    const from_script = std.mem.eql(u8, request.header(request_header) orelse "", "1");

    if (!as_form and sent == null and !from_script) {
        return rest_auth.refuse(
            response,
            .forbidden,
            "Forbidden",
            "Send the Publr-Request: 1 header.",
        );
    }

    const found = name orelse return not_found(response);

    try response.set_header("Access-Control-Allow-Origin", "*");

    if (request.body.len > body_bytes_max) {
        return rest_auth.refuse(
            response,
            .payload_too_large,
            "TooBig",
            "This is too big.",
        );
    }

    const app = target.app;
    // From another site: nobody signed in, whatever cookies came, and the visitor the page
    // names; from the app's own pages: the request's own.
    const caller: sdk.Caller = if (same)
        (try context.identify(project, app, ctx.arena, request)).caller
    else
        .anonymous;
    var sdk_ctx = identity.request_context(project, request, ctx.arena, caller);

    sdk_ctx.app = app.spec.name;
    sdk_ctx.app_plugins = app.spec.plugins;
    sdk_ctx.app_reach = app.spec.name;
    sdk_ctx.visitor = if (same)
        try visitor.ensure(project, request, response, ctx.arena)
    else
        visitor.of_header(request);

    // Words for the visitor are in the language of the page they are on.
    if (same) {
        sdk_ctx.cookies = request.header("cookie") orelse "";
        try speak_page_language(project, request, ctx.arena, target, &sdk_ctx);
    }

    if (!same and (as_form or sent != null)) {
        return rest_auth.refuse(
            response,
            .unsupported_media_type,
            "UnsupportedMediaType",
            "Send JSON from another site.",
        );
    }

    if (sent) |given| {
        return action_answer.answer(&sdk_ctx, found, request, response, target, given, .{
            .json = from_script,
            .index = if (same) app.index else null,
        });
    }

    if (!as_form) {
        const input = if (request.body.len == 0) "{}" else request.body;
        const before = app.index.revision() catch null;
        const output = registry.SDK.call_json(&sdk_ctx, found, input) catch |err| {
            return rest_auth.respond_error(response, err, &sdk_ctx);
        };

        try rest_auth.rate_headers(response, &sdk_ctx);

        // What the write changed, for the page to draw again the islands that read it.
        if (same) {
            if (before) |revision| {
                try changed_header(response, app.index, ctx.arena, revision);
            }
        }

        return response.set_body(.ok, "application/json", output);
    }

    return form_call(&sdk_ctx, found, request, response, target);
}

/// The language of the site's page that sent the call (its `Referer`, under `/pl`): what a
/// plugin's `ctx.t` speaks to the visitor, whatever the admin speaks. A call from no page
/// (the command line, a test, a referer left out) speaks the site's default language.
fn speak_page_language(
    project: *const Project,
    request: *Request,
    arena: std.mem.Allocator,
    target: Target,
    sdk_ctx: *sdk.Ctx,
) !void {
    std.debug.assert(target.path.len > 0);
    std.debug.assert(sdk_ctx.now_ms >= 0);

    const located = (try languages.read(project, arena)).locate(.{
        .app = target.app,
        .path = page_path(request.header("referer") orelse ""),
    });

    if (located.place.locale.len > 0) {
        sdk_ctx.language.locale = located.place.locale;
        sdk_ctx.address_code = located.place.code;
    }
}

/// The path of the page a `Referer` names; `/`, the site's first page, when it names none.
fn page_path(referer: []const u8) []const u8 {
    std.debug.assert(referer.len < 1 << 16);

    const scheme_end = std.mem.indexOf(u8, referer, "://") orelse return "/";
    const after_host = referer[scheme_end + 3 ..];
    const slash = std.mem.indexOfScalar(u8, after_host, '/') orelse return "/";
    const whole = after_host[slash..];
    const end = std.mem.indexOfAny(u8, whole, "?#") orelse whole.len;

    std.debug.assert(end > 0);

    return whole[0..end];
}

fn not_found(response: *Response) anyerror!void {
    std.debug.assert(actions_prefix.len > 0);

    return rest_auth.refuse(
        response,
        .not_found,
        "NotFound",
        "No operation has this name here.",
    );
}

const Action = struct {
    name: []const u8,
    untrusted: bool,
};

/// `app.cart.add`: the operation `cart.add` when cart makes it with `publr.operation.define`;
/// null for anything else.
fn action_of(project: *const Project, rest: []const u8) ?Action {
    std.debug.assert(actions_prefix.len > 0);

    const own = operation_named(rest) orelse return null;

    std.debug.assert(own.len < rest.len);

    // Unrolled once over every operation: the budget grows with the list.
    @setEvalBranchQuota(1000 + registry.SDK.operations.len * 8);

    inline for (registry.SDK.operations) |Operation| {
        const defined = comptime @hasDecl(Operation, "untrusted_callers");

        if (defined and std.mem.eql(u8, Operation.name, own)) {
            return .{
                .name = own,
                .untrusted = Operation.untrusted_callers,
            };
        }
    }

    const installed = project.sandboxed_plugins orelse return null;
    const found = installed.find(own) orelse return null;
    const untrusted = found.untrusted_callers orelse return null;

    return .{
        .name = own,
        .untrusted = untrusted,
    };
}

/// The answer to another site's page asking whether it may call: yes, without cookies,
/// for an operation for untrusted callers only.
fn preflight(response: *Response, public: bool) anyerror!void {
    std.debug.assert(request_header.len > 0);

    if (!public) {
        return rest_auth.refuse(
            response,
            .forbidden,
            "Forbidden",
            "Only operations for untrusted callers answer other sites.",
        );
    }

    try response.set_header("Access-Control-Allow-Origin", "*");
    try response.set_header("Access-Control-Allow-Methods", "POST");
    try response.set_header(
        "Access-Control-Allow-Headers",
        "content-type, " ++ request_header ++ ", " ++ visitor.header_name,
    );
    try response.set_header("Access-Control-Max-Age", "86400");

    return response.text(.no_content, "");
}

/// The `<plugin>.<verb>` of `app.<plugin>.<verb>`, each a word; null for anything else. The
/// address is the visitor's: any length and any bytes arrive here.
fn operation_named(rest: []const u8) ?[]const u8 {
    if (rest.len > action_bytes_max or !std.mem.startsWith(u8, rest, "app.")) {
        return null;
    }

    const own = rest["app.".len..];
    const dot = std.mem.indexOfScalar(u8, own, '.') orelse return null;

    if (!word(own[0..dot]) or !word(own[dot + 1 ..])) {
        return null;
    }

    std.debug.assert(own.len >= 3);
    std.debug.assert(own.len <= action_bytes_max);

    return own;
}

fn word(text: []const u8) bool {
    std.debug.assert(text.len <= action_bytes_max);

    if (text.len == 0 or text.len > word_bytes_max) {
        return false;
    }

    for (text) |char| {
        if (!std.ascii.isLower(char) and !std.ascii.isDigit(char) and char != '_') {
            return false;
        }
    }

    return true;
}

/// The longest `Publr-Changed`: past it, `*` (every island that read anything).
const changed_len_max: u32 = 4096;

/// `Publr-Changed`: the change keys written since `before`, so the page draws again each
/// island that read one (`Publr.call` in `islands.js`). Nothing when nothing changed.
pub fn changed_header(
    response: *Response,
    index: *deps.Index,
    arena: std.mem.Allocator,
    before: u64,
) !void {
    std.debug.assert(changed_len_max > 0);

    const text = changed_text(index, arena, before) catch return;

    if (text.len > 0) {
        try response.set_header("Publr-Changed", text);
    }
}

/// The change keys written since `before`, space-separated; `*` for too many to name (every
/// island that read anything); empty for none. A write running beside it may add its own:
/// an island drawn once more, never one missed.
fn changed_text(index: *deps.Index, arena: std.mem.Allocator, before: u64) ![]const u8 {
    std.debug.assert(changed_len_max > 0);

    const changes = try index.changes_since(arena, before);

    if (changes.reset) {
        return "*";
    }

    var text: std.ArrayList(u8) = .empty;

    for (changes.keys) |key| {
        if (text.items.len + key.len + 1 > changed_len_max) {
            return "*";
        }

        if (text.items.len > 0) {
            try text.append(arena, ' ');
        }

        try text.appendSlice(arena, key);
    }

    return text.items;
}

/// A form's fields as the operation's flags, the way the CLI reads them; then a 303 back,
/// with `?error=<name>` when it was refused.
fn form_call(
    sdk_ctx: *sdk.Ctx,
    name: []const u8,
    request: *Request,
    response: *Response,
    target: Target,
) anyerror!void {
    std.debug.assert(name.len > 0);
    std.debug.assert(request.body.len <= body_bytes_max);

    const arena = sdk_ctx.arena;
    const form = Form.parse(arena, request.body) orelse {
        return rest_auth.refuse(
            response,
            .bad_request,
            "Invalid",
            "The form could not be read.",
        );
    };
    const back = back_of(&form, request, target);

    _ = call_form(sdk_ctx, name, &form, &.{}, .dropped) catch |err| {
        // A plugin's refusal in its own words carries its own name: `?error=NotEnoughStock`.
        const own = if (err == error.Failed) sdk_ctx.failure else null;
        const shown = if (own) |failure| failure.name else @errorName(err);

        return response.redirect(.see_other, try with_error(arena, back, shown));
    };

    return response.redirect(.see_other, back);
}

/// What `call_form` does with the operation's answer.
pub const Answer = enum {
    /// Written as JSON for the script that posted the form.
    written,
    /// Not wanted: a plain form goes back to its page.
    dropped,
};

/// Calls the operation `name` (one made for apps with `.untrusted_callers`, or one an
/// installed plugin brings) with a form's fields read by its declared input, the way the
/// CLI reads flags, and the files and sealed records core kept for it as they are: no JSON
/// between the form and the operation. Refused as `Invalid` when the fields do not fit it.
/// The answer is JSON text when `answer` is `.written`, else empty.
pub fn call_form(
    sdk_ctx: *sdk.Ctx,
    name: []const u8,
    form: *const Form,
    files: []const Given,
    answer: Answer,
) sdk.Error![]const u8 {
    std.debug.assert(name.len > 0);
    std.debug.assert(form.len <= Form.pairs_max);

    const arena = sdk_ctx.arena;
    const asked = call_json.routed(registry.SDK, sdk_ctx, name);
    const args = try args_of(arena, form, files);

    // Unrolled once over every operation: the budget grows with the list.
    @setEvalBranchQuota(1000 + registry.SDK.operations.len * 8);

    inline for (registry.SDK.operations) |Operation| {
        if (comptime @hasDecl(Operation, "untrusted_callers")) {
            if (std.mem.eql(u8, Operation.name, asked)) {
                const in = try compiled_in(Operation.In, sdk_ctx, args, files);
                const out = try registry.SDK.dispatch(sdk_ctx, Operation, in);

                if (answer == .dropped) {
                    return "";
                }

                // JSON at the edge: the answer goes to the script that posted the form.
                return sdk.stringify(arena, out);
            }
        }
    }

    return installed_call(sdk_ctx, name, asked, args, files, answer);
}

/// The form's fields as flags (`--<name> <value>`), its `redirect` and the fields of the
/// kept files left out.
fn args_of(
    arena: std.mem.Allocator,
    form: *const Form,
    files: []const Given,
) error{OutOfMemory}![]const []const u8 {
    std.debug.assert(form.len <= Form.pairs_max);

    var args: std.ArrayList([]const u8) = .empty;

    for (form.pairs[0..form.len]) |pair| {
        if (std.mem.eql(u8, pair.name, "redirect") or file_named(files, pair.name)) {
            continue;
        }

        try args.append(arena, try std.fmt.allocPrint(arena, "--{s}", .{pair.name}));
        try args.append(arena, pair.value);
    }

    std.debug.assert(args.items.len % 2 == 0);

    return args.items;
}

fn file_named(files: []const Given, name: []const u8) bool {
    std.debug.assert(files.len <= Form.pairs_max);

    for (files) |given| {
        if (std.mem.eql(u8, given.field, name)) {
            return true;
        }
    }

    return false;
}

/// A compiled-in operation's input: its text fields read as the CLI reads flags (a key per
/// dimension gathered, a field it does not take refused), each file field the file core kept
/// for it. A file field is never read from text: a form cannot name a file it did not send.
fn compiled_in(
    comptime In: type,
    sdk_ctx: *sdk.Ctx,
    args: []const []const u8,
    files: []const Given,
) sdk.Error!In {
    comptime std.debug.assert(@typeInfo(In) == .@"struct");
    std.debug.assert(args.len % 2 == 0);

    const Read = Texts(In);
    var problem: cli.Problem = .{};
    const texts = cli.parse_in(Read, sdk_ctx.arena, args, &problem, .{}) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
    };

    if (comptime Read == In) {
        return texts;
    }

    var in: In = undefined;

    inline for (comptime std.meta.fieldNames(In), comptime std.meta.fieldTypes(In)) |field, Field| {
        if (comptime takes_file(Field)) {
            @field(in, field) = try file_in(Field, sdk_ctx, field, files);
        } else {
            @field(in, field) = @field(texts, field);
        }
    }

    return in;
}

const Upload = media.taken.Take.Out;
const Sealed = record.TakeSealed.Out;

/// Whether an input field takes a file or a sealed record, not text.
fn takes_file(comptime Field: type) bool {
    comptime {
        std.debug.assert(@sizeOf(Upload) > 0);

        const Child = switch (@typeInfo(Field)) {
            .optional => |optional| optional.child,
            else => Field,
        };

        return Child == Upload or Child == Sealed;
    }
}

/// `In` without its file fields: what a form's text fields are read into.
fn Texts(comptime In: type) type {
    comptime {
        const names = std.meta.fieldNames(In);
        const types = std.meta.fieldTypes(In);
        const attributes = @typeInfo(In).@"struct".field_attrs;

        std.debug.assert(names.len == types.len);

        var kept_names: [names.len][]const u8 = undefined;
        var kept_types: [names.len]type = undefined;
        var kept_attributes: [names.len]std.builtin.Type.Struct.FieldAttributes = undefined;
        var len: u32 = 0;

        for (names, types, attributes) |field, Field, attribute| {
            if (!takes_file(Field)) {
                kept_names[len] = field;
                kept_types[len] = Field;
                kept_attributes[len] = attribute;
                len += 1;
            }
        }

        if (len == names.len) {
            return In;
        }

        const done_names = kept_names[0..len].*;
        const done_types = kept_types[0..len].*;
        const done_attributes = kept_attributes[0..len].*;

        return @Struct(.auto, null, &done_names, &done_types, &done_attributes);
    }
}

/// The file or sealed record core kept for `field`; null for an optional one the form did
/// not send; refused when a required one is missing or is not of the field's kind.
fn file_in(
    comptime Field: type,
    sdk_ctx: *sdk.Ctx,
    field: []const u8,
    files: []const Given,
) sdk.Error!Field {
    std.debug.assert(field.len > 0);
    std.debug.assert(files.len <= sdk.operation.problems_max);

    const optional = @typeInfo(Field) == .optional;
    const Child = if (optional) @typeInfo(Field).optional.child else Field;

    for (files) |given| {
        if (!std.mem.eql(u8, given.field, field)) {
            continue;
        }

        try kept_here(sdk_ctx, field, given.kept.id(), given.kept == .sealed);

        return switch (given.kept) {
            .file => |file| if (Child == Upload) file else error.Invalid,
            .sealed => |sealed| if (Child == Sealed) sealed else error.Invalid,
        };
    }

    return if (optional) null else error.Invalid;
}

/// Refuses a file the input names that core did not keep for this very call, in the words
/// `call_json` refuses it with (`sdk/uploads.zig`).
fn kept_here(sdk_ctx: *sdk.Ctx, field: []const u8, id: []const u8, sealed: bool) sdk.Error!void {
    std.debug.assert(field.len > 0);
    std.debug.assert(sdk_ctx.uploads.len <= sdk.operation.problems_max);

    for (sdk_ctx.uploads) |own| {
        if (id.len > 0 and std.mem.eql(u8, own, id)) {
            return;
        }
    }

    const message = if (sealed)
        "Send it with the form, which seals it in your browser."
    else
        "Send the file with the form.";

    return sdk_ctx.refuse(try uploads.problem(sdk_ctx, field, message));
}

/// An installed plugin's operation called with the form: its fields read by the manifest's
/// field shapes into a value beside the kept files, handed over with no JSON between.
fn installed_call(
    sdk_ctx: *sdk.Ctx,
    name: []const u8,
    asked: []const u8,
    args: []const []const u8,
    files: []const Given,
    answer: Answer,
) sdk.Error![]const u8 {
    std.debug.assert(asked.len > 0);
    std.debug.assert(args.len % 2 == 0);

    const arena = sdk_ctx.arena;
    const sandboxed = sdk_ctx.sandboxed_plugins orelse return error.Invalid;
    const found = sandboxed.find(asked) orelse return error.Invalid;
    var object: std.json.ObjectMap = .empty;

    for (files) |given| {
        try object.put(arena, given.field, try tree_of(arena, given.kept));
    }

    var problem: cli.Problem = .{};

    sandboxed_cli.fill(arena, found, args, .pairs, &problem, &object) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
    };

    try installed_files_kept(sdk_ctx, found.uploads, &object);

    const input = try Json.from_tree(arena, .{
        .object = object,
    });
    const out = try registry.SDK.call_named(sdk_ctx, name, Json, Json, input);

    if (answer == .dropped) {
        return "";
    }

    return out.to_text(arena);
}

/// Each file field of an installed operation's input names a file core kept for this call:
/// a text field the form sent under its name is refused, as `call_json` refuses it.
fn installed_files_kept(
    sdk_ctx: *sdk.Ctx,
    rules: []const Rule,
    object: *const std.json.ObjectMap,
) sdk.Error!void {
    std.debug.assert(rules.len <= Form.pairs_max);
    std.debug.assert(object.count() <= Form.pairs_max);

    for (rules) |rule| {
        const given = object.get(rule.field) orelse continue;

        if (given == .null) {
            continue;
        }

        const id = if (given == .object) given.object.get("id") else null;
        const named: []const u8 = if (id) |found| switch (found) {
            .string => |text| text,
            else => "",
        } else "";

        try kept_here(sdk_ctx, rule.field, named, rule.sealed);
    }
}

/// A kept file or sealed record as a tree, for an installed plugin's value.
fn tree_of(arena: std.mem.Allocator, kept: Kept) error{OutOfMemory}!std.json.Value {
    std.debug.assert(kept.id().len > 0);

    var object: std.json.ObjectMap = .empty;

    switch (kept) {
        .file => |file| {
            try object.put(arena, "id", .{
                .string = file.id,
            });
            try object.put(arena, "filename", .{
                .string = file.filename,
            });
            try object.put(arena, "mime_type", .{
                .string = file.mime_type,
            });
            try object.put(arena, "size", .{
                .integer = @intCast(file.size),
            });
        },
        .sealed => |sealed| {
            try object.put(arena, "id", .{
                .string = sealed.id,
            });
            try object.put(arena, "title", .{
                .string = sealed.title,
            });
            try object.put(arena, "sealed", .{
                .string = sealed.sealed,
            });
        },
    }

    return .{
        .object = object,
    };
}

/// Where a form goes after: its `redirect` field when it is a path on this site, else the
/// page it was posted from, else the app's home.
pub fn back_of(form: *const Form, request: *Request, target: Target) []const u8 {
    std.debug.assert(form.len <= Form.pairs_max);
    std.debug.assert(target.path.len > 0);

    if (form.text("redirect")) |path| {
        if (local(path)) {
            return path;
        }
    }

    const referer = request.header("referer") orelse "";
    const host = request.header("host") orelse "";

    if (std.mem.indexOf(u8, referer, host)) |at| {
        if (host.len > 0) {
            const path = referer[at + host.len ..];

            if (local(path)) {
                return path;
            }
        }
    }

    return home_of(target);
}

/// The app's own home: its mount's path, or `/` on its subdomain.
fn home_of(target: Target) []const u8 {
    std.debug.assert(target.path.len > 0);

    const path = target.app.mount_path();

    return if (path.len > 0) path else "/";
}

fn local(path: []const u8) bool {
    std.debug.assert(path.len <= 1 << 16);

    if (path.len == 0 or path[0] != '/') {
        return false;
    }

    return path.len == 1 or (path[1] != '/' and path[1] != '\\');
}

pub fn with_error(arena: std.mem.Allocator, back: []const u8, name: []const u8) ![]const u8 {
    std.debug.assert(back.len > 0);
    std.debug.assert(name.len > 0);

    const joiner: []const u8 = if (std.mem.indexOfScalar(u8, back, '?') == null) "?" else "&";

    return std.fmt.allocPrint(arena, "{s}{s}error={s}", .{ back, joiner, name });
}

test "addresses: a plugin and a verb, each a word; a redirect only to the site" {
    try std.testing.expect(word("cart"));
    try std.testing.expect(word("add_line"));
    try std.testing.expect(!word("Cart"));
    try std.testing.expect(!word(".."));
    try std.testing.expect(!word(""));
    try std.testing.expectEqualStrings("cart.add", operation_named("app.cart.add").?);
    try std.testing.expect(operation_named("cart.add") == null);
    try std.testing.expect(operation_named("app.cart") == null);
    try std.testing.expect(operation_named("app.cart.add.more") == null);
    try std.testing.expect(operation_named("app.cart." ++ &@as([65]u8, @splat('a'))) == null);
    try std.testing.expect(operation_named("app.cart." ++ &@as([8000]u8, @splat('a'))) == null);
    try std.testing.expect(local("/shop/cart"));
    try std.testing.expect(!local("//evil.example"));
    try std.testing.expect(!local("https://evil.example/"));
}

test "a visitor's call: in the sandbox as that visitor, kept for the app, fenced by it" {
    const internal = @import("../../operations/internal.zig");
    var project: internal.TestProject = undefined;
    try project.init();
    defer project.deinit();

    var first = project.ctx(.anonymous);
    first.app = "www";
    first.app_plugins = &.{"greeter"};
    first.visitor = "aaaaaaaaaaaaaaaaaaaaaaaa";

    _ = try registry.SDK.call_json(&first, "greeter.wave", "{}");
    const again = try registry.SDK.call_json(&first, "greeter.wave", "{}");
    try std.testing.expect(std.mem.indexOf(u8, again, "\"waves\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, again, "aaaaaaaaaaaaaaaaaaaaaaaa") != null);

    var second = first;
    second.visitor = "bbbbbbbbbbbbbbbbbbbbbbbb";
    const other = try registry.SDK.call_json(&second, "greeter.wave", "{}");
    try std.testing.expect(std.mem.indexOf(u8, other, "\"waves\":1") != null);

    var system = project.ctx(.system);
    const kept = try registry.SDK.dispatch(&system, internal.Find, .{
        .plugin = "greeter",
        .kind = "visit",
        .app = "www",
    });
    try std.testing.expectEqual(@as(usize, 3), kept.records.len);

    var nobody = project.ctx(.anonymous);
    nobody.app = "www";
    nobody.app_plugins = &.{"greeter"};
    const refused_in_words = registry.SDK.call_json(&nobody, "greeter.wave", "{}");
    try std.testing.expectError(error.Failed, refused_in_words);
    try std.testing.expectEqualStrings("NoVisitor", nobody.failure.?.name);
    try std.testing.expect(std.mem.indexOf(u8, nobody.failure.?.message, "no visitor") != null);

    var fenced = first;
    fenced.app_plugins = &.{"sampler"};
    const refused = registry.SDK.call_json(&fenced, "greeter.wave", "{}");
    try std.testing.expect(std.meta.isError(refused));
}

test "core reading for a page asks as the system, never fenced by the app's plugins" {
    const internal = @import("../../operations/internal.zig");
    var project: internal.TestProject = undefined;
    try project.init();
    defer project.deinit();

    // A page of an app that lists another plugin: what core reads on its way (the site's
    // languages, a page's site pieces) is still answered.
    var page = project.ctx(.anonymous);
    page.app = "www";
    page.app_plugins = &.{"sampler"};

    var kept_fence = page;
    kept_fence.caller = .system;
    const refused = registry.SDK.call_json(&kept_fence, "greeter.count", "{}");
    try std.testing.expect(std.meta.isError(refused));

    const before = page.as_system();
    _ = try registry.SDK.call_json(&page, "greeter.count", "{}");
    page.ask_as(before);

    try std.testing.expect(page.caller == .anonymous);
    try std.testing.expectEqualStrings("sampler", page.app_plugins.?[0]);
}

test "untrusted callers: an installed operation says so itself; the rest never are" {
    const internal = @import("../../operations/internal.zig");
    var project: internal.TestProject = undefined;
    try project.init();
    defer project.deinit();

    var anyone = project.ctx(.anonymous);
    anyone.app = "www";
    anyone.app_plugins = &.{"greeter"};
    anyone.visitor = "0123456789abcdef01234567";

    const installed = anyone.sandboxed_plugins.?;
    try std.testing.expect(installed.find("greeter.hail").?.untrusted_callers.?);
    try std.testing.expect(installed.find("greeter.wave").?.untrusted_callers.?);
    try std.testing.expect(!installed.find("greeter.count").?.untrusted_callers.?);

    // Called as the visitor a page elsewhere names.
    const hailed = try registry.SDK.call_json(&anyone, "greeter.hail", "{}");
    try std.testing.expect(std.mem.indexOf(u8, hailed, "0123456789abcdef01234567") != null);
}

test "a visitor's write names what it changed; a read names nothing" {
    const internal = @import("../../operations/internal.zig");
    var project: internal.TestProject = undefined;
    try project.init();
    defer project.deinit();

    var visitor_ctx = project.ctx(.anonymous);
    visitor_ctx.app = "www";
    visitor_ctx.app_plugins = &.{"greeter"};
    visitor_ctx.visitor = "aaaaaaaaaaaaaaaaaaaaaaaa";

    var index: deps.Index = .{
        .db = visitor_ctx.db,
        .options = .{
            .quiet_ms = deps.quiet_ms,
        },
    };
    const before = try index.revision();

    try std.testing.expectEqualStrings("", try changed_text(&index, visitor_ctx.arena, before));

    _ = try registry.SDK.call_json(&visitor_ctx, "greeter.wave", "{}");

    const changed = try changed_text(&index, visitor_ctx.arena, before);

    try std.testing.expect(changed.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, changed, "greeter") != null or
        std.mem.eql(u8, changed, "*"));
}
