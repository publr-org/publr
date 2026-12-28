//! The engine the test files run in: the runner's API (`runtime.js`) and the files on it,
//! what they ask of this side (`host`), and the loop that gives them the browser's messages
//! and the time. One context for a whole run: tests share what a file shares.

const std = @import("std");
const api = @import("javascript_api");
const syntax = @import("pjsx_syntax").template_syntax;
const Connection = @import("connection.zig").Connection;

const memory_bytes_max: u32 = 1 << 30;
const stack_bytes_max: u32 = 4 << 20;
const file_bytes_max: u32 = 4 << 20;
/// A script that gives nothing back for this long is stuck, not slow.
const stuck_ms: i64 = 30_000;
const runtime_name = "publr:test";
const runtime_source = @embedFile("runtime.js");
const page_source = @embedFile("page.js");
const compare_source = @embedFile("compare.js");
/// `pixels.js` as one expression, on `differences.js` the report's page reads too.
const pixels_source = "(() => {\n" ++ @embedFile("differences.js") ++ "\nconst pixels = " ++
    @embedFile("pixels.js") ++ ";\nreturn pixels;\n})()";
/// What an `import` of the runner answers, whichever name the file knows it by: a test
/// written for Playwright runs as it is.
const module_source =
    \\export const test = globalThis.__publr.test;
    \\export const expect = globalThis.__publr.expect;
    \\export default test;
;
const module_names = [_][]const u8{ "publr/test", "@playwright/test" };

pub const Error = error{ OutOfMemory, TestFile, EngineFailed };

/// What the engine asks of whoever runs it.
pub const Host = struct {
    /// The runner's options, as JSON (`runtime.js`, `given`).
    options: []const u8,
    /// Where a failed test's picture goes.
    results_dir: []const u8,
    /// Where the pictures of every step go (`runtime.js`, `given.record`).
    report_dir: []const u8,
    out: *std.Io.Writer,
    context: *anyopaque,
    /// One test's result, as JSON.
    report: *const fn (context: *anyopaque, text: []const u8) anyerror!void,
    /// The copy the tests run against, for the `publr` helpers; null when they run against
    /// an address (`--url`).
    site: ?Site = null,
};

/// What a test asks of the copy it runs against (`server/test_copy_helpers.zig`), answered as
/// JSON.
pub const Site = struct {
    context: *anyopaque,
    answer: *const fn (
        context: *anyopaque,
        arena: std.mem.Allocator,
        said: []const u8,
    ) anyerror![]const u8,
};

pub const Engine = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    runtime: *api.JSRuntime,
    context: *api.JSContext,
    connection: *Connection,
    host: Host,
    /// When a script was last entered.
    entered_ms: i64 = 0,
    /// Why the last file or call failed.
    failure: []const u8 = "",
    host_error: ?anyerror = null,
    /// Pages a comparison did not look at.
    left: u32 = 0,

    pub fn start(
        engine: *Engine,
        io: std.Io,
        gpa: std.mem.Allocator,
        arena: std.mem.Allocator,
        connection: *Connection,
        host: Host,
    ) !void {
        std.debug.assert(host.options.len > 0);

        const runtime = api.JS_NewRuntime() orelse return error.OutOfMemory;
        errdefer api.JS_FreeRuntime(runtime);
        const context = api.JS_NewContext(runtime) orelse return error.OutOfMemory;
        errdefer api.JS_FreeContext(context);

        engine.* = .{
            .io = io,
            .gpa = gpa,
            .arena = arena,
            .runtime = runtime,
            .context = context,
            .connection = connection,
            .host = host,
        };

        api.JS_SetMemoryLimit(runtime, memory_bytes_max);
        api.JS_SetMaxStackSize(runtime, stack_bytes_max);
        api.JS_SetInterruptHandler(runtime, interrupt, engine);
        api.JS_SetModuleLoaderFunc(runtime, module_name, load_module, engine);
        api.JS_SetContextOpaque(context, engine);

        const global = api.JS_GetGlobalObject(context);
        defer api.JS_FreeValue(context, global);
        const called = api.JS_NewCFunction(context, dispatch, "host", 2);

        if (api.JS_SetPropertyStr(context, global, "__host", called) < 0) {
            return error.OutOfMemory;
        }

        const ran = try engine.eval(runtime_source, runtime_name, api.JS_EVAL_TYPE_GLOBAL);

        api.JS_FreeValue(context, ran);
    }

    pub fn deinit(engine: *Engine) void {
        std.debug.assert(api.JS_GetRuntime(engine.context) == engine.runtime);

        api.JS_FreeContext(engine.context);
        api.JS_FreeRuntime(engine.runtime);
        engine.* = undefined;
    }

    /// The file's tests declared. `failure` says why not.
    pub fn load(engine: *Engine, path: []const u8) !void {
        std.debug.assert(path.len > 0);

        const source = try engine.source_of(path);
        const value = try engine.eval(source, path, api.JS_EVAL_TYPE_MODULE);
        defer api.JS_FreeValue(engine.context, value);

        try engine.finish(value);
    }

    /// Every test declared, run. Each says how it went through `Host.report`.
    pub fn run(engine: *Engine) !void {
        const value = try engine.helper("run", &.{});
        defer api.JS_FreeValue(engine.context, value);

        try engine.finish(value);
    }

    /// The two sites the options name, compared page by page (`compare.js`). Each page says how
    /// it went through `Host.report`.
    pub fn compare(engine: *Engine) !void {
        std.debug.assert(api.JS_GetRuntime(engine.context) == engine.runtime);

        const ran = try engine.eval(compare_source, runtime_name, api.JS_EVAL_TYPE_GLOBAL);

        api.JS_FreeValue(engine.context, ran);

        const value = try engine.helper("compare", &.{});
        defer api.JS_FreeValue(engine.context, value);

        try engine.finish(value);
    }

    /// The loop: scripts go on, then wait for the browser or a timer, until `promise` ends.
    fn finish(engine: *Engine, promise: api.JSValue) !void {
        std.debug.assert(api.JS_IsPromise(promise));

        while (true) {
            try engine.jobs();

            switch (api.JS_PromiseState(engine.context, promise)) {
                api.JS_PROMISE_PENDING => {},
                api.JS_PROMISE_REJECTED => {
                    const reason = api.JS_PromiseResult(engine.context, promise);
                    defer api.JS_FreeValue(engine.context, reason);

                    engine.failure = try engine.words(reason);
                    return error.TestFile;
                },
                else => return,
            }

            const due = try engine.number("due");
            const wait: ?u32 = if (due < 0) null else @intFromFloat(@min(due + 0.999, 60_000));

            // Nothing to wait for: the script waits for what never comes.
            if (wait == null and !api.JS_IsJobPending(engine.runtime)) {
                try engine.one_message(60_000);
            } else {
                try engine.one_message(wait);
            }

            const ticked = try engine.helper("tick", &.{});

            api.JS_FreeValue(engine.context, ticked);
        }
    }

    fn one_message(engine: *Engine, wait_ms: ?u32) !void {
        std.debug.assert(engine.host_error == null);

        var wait = wait_ms;

        // What has come already is all taken in before the scripts go on.
        while (try engine.connection.receive(wait)) |message| {
            wait = 0;

            const given = api.JS_NewStringLen(engine.context, message.ptr, message.len);
            defer api.JS_FreeValue(engine.context, given);
            const took = try engine.helper("receive", &.{given});

            api.JS_FreeValue(engine.context, took);
            try engine.jobs();
        }
    }

    fn jobs(engine: *Engine) !void {
        std.debug.assert(api.JS_GetRuntime(engine.context) == engine.runtime);

        while (true) {
            var context: ?*api.JSContext = null;

            engine.enter();

            const count = api.JS_ExecutePendingJob(engine.runtime, @ptrCast(&context));

            if (engine.host_error) |err| {
                return err;
            }

            if (count < 0) {
                return engine.failed();
            }

            if (count == 0) {
                return;
            }
        }
    }

    fn number(engine: *Engine, name: [:0]const u8) !f64 {
        std.debug.assert(name.len > 0);

        const value = try engine.helper(name, &.{});
        defer api.JS_FreeValue(engine.context, value);
        var out: f64 = 0;

        if (api.JS_ToFloat64(engine.context, &out, value) < 0) {
            return engine.failed();
        }

        std.debug.assert(!std.math.isNan(out));

        return out;
    }

    /// `__publr.<name>(...)`, its answer the caller's to free.
    fn helper(engine: *Engine, name: [:0]const u8, args: []const api.JSValue) !api.JSValue {
        std.debug.assert(name.len > 0);

        const context = engine.context;
        const global = api.JS_GetGlobalObject(context);
        defer api.JS_FreeValue(context, global);
        const helpers = api.JS_GetPropertyStr(context, global, "__publr");
        defer api.JS_FreeValue(context, helpers);
        const function = api.JS_GetPropertyStr(context, helpers, name);
        defer api.JS_FreeValue(context, function);

        engine.enter();

        return engine.checked(api.JS_Call(
            context,
            function,
            helpers,
            @intCast(args.len),
            @constCast(args.ptr),
        ));
    }

    fn eval(engine: *Engine, source: []const u8, name: []const u8, kind: c_int) !api.JSValue {
        std.debug.assert(name.len > 0);

        const source_z = try engine.arena.dupeSentinel(u8, source, 0);
        const name_z = try engine.arena.dupeSentinel(u8, name, 0);

        engine.enter();

        return engine.checked(api.JS_Eval(engine.context, source_z, source.len, name_z, kind));
    }

    fn enter(engine: *Engine) void {
        std.debug.assert(engine.host_error == null);

        engine.entered_ms = engine.now_ms();
    }

    fn now_ms(engine: *const Engine) i64 {
        return std.Io.Timestamp.now(engine.io, .awake).toMilliseconds();
    }

    fn checked(engine: *Engine, value: api.JSValue) !api.JSValue {
        std.debug.assert(engine.entered_ms > 0);

        if (engine.host_error) |err| {
            return err;
        }

        if (!api.JS_IsException(value)) {
            return value;
        }

        return engine.failed();
    }

    fn failed(engine: *Engine) Error {
        std.debug.assert(api.JS_HasException(engine.context));

        const exception = api.JS_GetException(engine.context);
        defer api.JS_FreeValue(engine.context, exception);

        engine.failure = engine.words(exception) catch return error.OutOfMemory;

        return error.TestFile;
    }

    /// An error as people read it, with the line of the test it came from.
    fn words(engine: *Engine, value: api.JSValue) ![]const u8 {
        std.debug.assert(api.JS_GetRuntime(engine.context) == engine.runtime);

        const message = try engine.text(value);
        const stack = api.JS_GetPropertyStr(engine.context, value, "stack");
        defer api.JS_FreeValue(engine.context, stack);

        if (api.JS_IsUndefined(stack) or api.JS_IsException(stack)) {
            return message;
        }

        return std.mem.trimEnd(u8, try std.fmt.allocPrint(engine.arena, "{s}\n{s}", .{
            message,
            try engine.text(stack),
        }), "\n");
    }

    fn text(engine: *Engine, value: api.JSValue) ![]const u8 {
        std.debug.assert(api.JS_GetRuntime(engine.context) == engine.runtime);

        var len: usize = 0;
        const bytes = api.JS_ToCStringLen(engine.context, &len, value);

        if (bytes == null) {
            return error.OutOfMemory;
        }

        defer api.JS_FreeCString(engine.context, bytes);

        return engine.arena.dupe(u8, bytes[0..len]);
    }

    /// A file's JavaScript: its types taken out, every line where it was.
    fn source_of(engine: *Engine, path: []const u8) ![]const u8 {
        std.debug.assert(path.len > 0);

        const cwd = std.Io.Dir.cwd();
        const source = try cwd.readFileAlloc(
            engine.io,
            path,
            engine.arena,
            .limited(file_bytes_max),
        );

        if (!std.mem.endsWith(u8, path, ".ts")) {
            return source;
        }

        return syntax.dom.stripTypes(engine.arena, source, path, .{}) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => {
                engine.failure = try engine.arena.dupe(u8, syntax.lastError());
                return error.TestFile;
            },
        };
    }

    fn interrupt(_: ?*api.JSRuntime, userdata: ?*anyopaque) callconv(.c) c_int {
        const engine: *Engine = @ptrCast(@alignCast(userdata.?));

        return @intFromBool(engine.now_ms() - engine.entered_ms > stuck_ms);
    }

    fn module_name(
        context: ?*api.JSContext,
        base: [*c]const u8,
        name: [*c]const u8,
        userdata: ?*anyopaque,
    ) callconv(.c) [*c]u8 {
        const engine: *Engine = @ptrCast(@alignCast(userdata.?));
        // Dropped error: the test's author reads what may be imported, whatever the reason.
        const found = engine.resolve(std.mem.span(base), std.mem.span(name)) catch {
            _ = api.JS_ThrowReferenceError(
                context,
                "cannot import \"%s\": a test imports \"publr/test\" and files beside it",
                name,
            );
            return null;
        };
        const target = api.js_malloc(context, found.len + 1) orelse return null;
        const bytes: [*]u8 = @ptrCast(target);

        @memcpy(bytes[0..found.len], found);
        bytes[found.len] = 0;

        return bytes;
    }

    fn resolve(engine: *Engine, base: []const u8, name: []const u8) ![]const u8 {
        std.debug.assert(base.len > 0);

        for (module_names) |known| {
            if (std.mem.eql(u8, name, known)) {
                return module_names[0];
            }
        }

        if (!std.mem.startsWith(u8, name, "./") and !std.mem.startsWith(u8, name, "../")) {
            return error.NoSuchModule;
        }

        const folder = std.fs.path.dirname(base) orelse ".";
        const path = try std.fs.path.join(engine.arena, &.{ folder, name });

        for ([_][]const u8{ "", ".ts", ".js" }) |extension| {
            const tried = try std.mem.concat(engine.arena, u8, &.{ path, extension });

            // Dropped error: a name not there is tried with the next ending.
            std.Io.Dir.cwd().access(engine.io, tried, .{}) catch continue;

            if (std.mem.endsWith(u8, tried, ".ts") or std.mem.endsWith(u8, tried, ".js") or
                std.mem.endsWith(u8, tried, ".mjs"))
            {
                return tried;
            }
        }

        return error.NoSuchModule;
    }

    fn load_module(
        context: ?*api.JSContext,
        name: [*c]const u8,
        userdata: ?*anyopaque,
    ) callconv(.c) ?*api.JSModuleDef {
        const engine: *Engine = @ptrCast(@alignCast(userdata.?));
        const path = std.mem.span(name);
        const source = if (std.mem.eql(u8, path, module_names[0]))
            module_source
        else
            engine.source_of(path) catch |err| {
                // Dropped error: thrown into the script instead, under its own name.
                _ = api.JS_ThrowReferenceError(
                    context,
                    "cannot read %s: %s",
                    name,
                    @errorName(err).ptr,
                );
                return null;
            };
        // Dropped error: thrown into the script instead, as out of memory.
        const source_z = engine.arena.dupeSentinel(u8, source, 0) catch {
            _ = api.JS_ThrowOutOfMemory(context);
            return null;
        };
        const code = api.JS_Eval(
            context,
            source_z,
            source.len,
            name,
            api.JS_EVAL_TYPE_MODULE | api.JS_EVAL_FLAG_COMPILE_ONLY,
        );

        if (api.JS_IsException(code)) {
            return null;
        }

        const module = api.publr_js_module(code);

        api.JS_FreeValue(context, code);

        return module;
    }

    fn dispatch(
        context: ?*api.JSContext,
        _: api.JSValue,
        count: c_int,
        args: [*c]api.JSValue,
    ) callconv(.c) api.JSValue {
        const engine: *Engine = @ptrCast(@alignCast(api.JS_GetContextOpaque(context).?));

        if (count != 2) {
            return api.JS_ThrowTypeError(context, "host(name, text)");
        }

        return engine.answer(args[0], args[1]) catch |err| {
            // Pictures that cannot be written are said where they were asked for; a lost
            // browser ends the run.
            if (err == error.BrowserClosed or err == error.WriteFailed) {
                engine.host_error = err;
            }

            return api.JS_ThrowInternalError(context, "%s", @errorName(err).ptr);
        };
    }

    fn answer(engine: *Engine, asked: api.JSValue, given: api.JSValue) !api.JSValue {
        std.debug.assert(engine.entered_ms > 0);
        const context = engine.context;
        var len: usize = 0;
        const name_c = api.JS_ToCString(context, asked);

        if (name_c == null) {
            return error.OutOfMemory;
        }

        defer api.JS_FreeCString(context, name_c);
        const bytes = api.JS_ToCStringLen(context, &len, given);

        if (bytes == null) {
            return error.OutOfMemory;
        }

        defer api.JS_FreeCString(context, bytes);
        const said: []const u8 = bytes[0..len];
        const Name = enum {
            send,
            now,
            options,
            print,
            report,
            write,
            path,
            results,
            @"report-file",
            @"page-source",
            @"pixels-source",
            left,
            site,
        };
        const name = std.meta.stringToEnum(Name, std.mem.span(name_c)) orelse return error.Unknown;

        switch (name) {
            .send => try engine.connection.send(said),
            .now => return api.publr_js_number(context, @floatFromInt(engine.now_ms())),
            .options => return engine.string(engine.host.options),
            .@"page-source" => return engine.string(page_source),
            .@"pixels-source" => return engine.string(pixels_source),
            .left => engine.left = try std.fmt.parseInt(u32, said, 10),
            .site => {
                const site = engine.host.site orelse return engine.string("{\"refused\":" ++
                    "\"There is no copy here: the tests run against an address (--url)\"}");

                // Asked again and again while a test waits: each answer's memory goes after it.
                var arena_state = std.heap.ArenaAllocator.init(engine.gpa);
                defer arena_state.deinit();

                return engine.string(try site.answer(site.context, arena_state.allocator(), said));
            },
            .print => {
                try engine.host.out.writeAll(said);
                try engine.host.out.flush();
            },
            .report => try engine.host.report(engine.host.context, said),
            .write => try engine.write_picture(said),
            .path => return engine.string(try engine.absolute(said)),
            .@"report-file" => return engine.string(try std.fs.path.join(engine.arena, &.{
                engine.host.report_dir,
                said,
            })),
            .results => return engine.string(try std.fs.path.join(engine.arena, &.{
                engine.host.results_dir,
                said,
            })),
        }

        return api.publr_js_undefined();
    }

    fn string(engine: *Engine, said: []const u8) api.JSValue {
        return api.JS_NewStringLen(engine.context, said.ptr, said.len);
    }

    fn absolute(engine: *Engine, path: []const u8) ![]const u8 {
        std.debug.assert(path.len > 0);

        if (std.fs.path.isAbsolute(path)) {
            return path;
        }

        const cwd = std.Io.Dir.cwd();
        const found = try cwd.realPathFileAlloc(engine.io, path, engine.arena);

        return found;
    }

    fn write_picture(engine: *Engine, said: []const u8) !void {
        std.debug.assert(said.len > 0);

        const Picture = struct {
            path: []const u8,
            base64: []const u8,
        };
        var arena_state = std.heap.ArenaAllocator.init(engine.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        // JSON at the edge: the script's own words to this side.
        const picture = try std.json.parseFromSliceLeaky(Picture, arena, said, .{});
        const decoder = std.base64.standard.Decoder;
        const bytes = try arena.alloc(u8, try decoder.calcSizeForSlice(picture.base64));

        try decoder.decode(bytes, picture.base64);

        const cwd = std.Io.Dir.cwd();

        if (std.fs.path.dirname(picture.path)) |folder| {
            try cwd.createDirPath(engine.io, folder);
        }

        try cwd.writeFile(engine.io, .{
            .sub_path = picture.path,
            .data = bytes,
        });
    }
};
