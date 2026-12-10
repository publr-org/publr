//! An installed plugin's queued work, on the test plugin `sampler`: a job its hooks queue on
//! every write to a note, moved by taking the waiting run back; a job whose result the plugin
//! reads; one a page waits on; and a webhook's delivery checked, kept and run in its sandbox.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const http = @import("../../lib/http.zig");
const registry = @import("../registry.zig");
const store = @import("../../store.zig");
const job_queue = @import("../../store/job_queue.zig");
const plugin_log = @import("../../operations/plugin/log.zig");
const webhooks = @import("../../adapters/rest/webhooks.zig");
const scenarios = @import("scenarios.zig");
const scenarios_remotes = @import("scenarios_remotes.zig");

const Scenario = scenarios.Scenario;
const Project = @import("../project.zig").Project;
const admin = scenarios.admin;
const module = @embedFile("sandboxed_plugin_sampler");

/// Sampler added and enabled.
fn install(scenario: *Scenario) !void {
    std.debug.assert(module.len > 0);

    _ = try scenarios_remotes.put(scenario, "sampler.wasm", module);
    try scenarios_remotes.enable(scenario, "sampler");
}

/// Whether one of sampler's Log lines says `text`.
fn logged(scenario: *Scenario, text: []const u8) !bool {
    var reading = scenario.ctx(.system);
    const log = try registry.SDK.dispatch(&reading, plugin_log.Log, .{
        .name = "sampler",
        .limit = 200,
    });

    std.debug.assert(text.len > 0);

    for (log.lines) |line| {
        if (std.mem.eql(u8, line.line, text)) {
            return true;
        }
    }

    return false;
}

test "an installed plugin's job queued by its hook on every write, moved by taking it back" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    try install(&scenario);

    const now = scenario.ctx(.system).now_ms;
    const hour_ms: i64 = 60 * 60 * 1000;
    const arena = scenario.harness.fixed.allocator();
    const input = try std.fmt.allocPrint(
        arena,
        "{{\"type\":\"sampler.sample_note\",\"document\":" ++
            "{{\"note\":\"Call Ada\",\"remind_at\":{d}}}}}",
        .{now + 2 * hour_ms},
    );
    const made = try scenario.call(admin, "record.create", input);
    const Made = struct {
        id: []const u8,
    };
    const note = try std.json.parseFromSliceLeaky(Made, arena, made, .{
        .ignore_unknown_fields = true,
    });

    // Half an hour before the note's time, and not before.
    var worker = scenario.ctx(.system);
    const waiting = try job_queue.list(worker.db, worker.arena, 8);

    try std.testing.expectEqual(1, waiting.len);
    try std.testing.expectEqualStrings("sampler", waiting[0].plugin);
    try std.testing.expectEqualStrings("remind", waiting[0].name);
    try std.testing.expectEqual(now + 2 * hour_ms - 30 * 60 * 1000, waiting[0].due_at);

    // Its time moved a day on: the waiting run taken back, one queued for the new time.
    const saved = try std.fmt.allocPrint(
        arena,
        "{{\"id\":\"{s}\",\"document\":{{\"note\":\"Call Ada\",\"remind_at\":{d}}}}}",
        .{ note.id, now + 26 * hour_ms },
    );

    _ = try scenario.call(admin, "record.save", saved);

    const moved = try job_queue.list(worker.db, worker.arena, 8);

    try std.testing.expectEqual(1, moved.len);
    try std.testing.expectEqual(now + 26 * hour_ms - 30 * 60 * 1000, moved[0].due_at);

    // In the trash it reminds of nothing; restored, it is queued again for its time.
    const trash = try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\",\"transition\":\"trash\"}}", .{
        note.id,
    });

    _ = try scenario.call(admin, "record.transition", trash);
    try std.testing.expectEqual(0, (try job_queue.list(worker.db, worker.arena, 8)).len);

    const restore = try std.fmt.allocPrint(
        arena,
        "{{\"id\":\"{s}\",\"transition\":\"restore\"}}",
        .{note.id},
    );

    _ = try scenario.call(admin, "record.transition", restore);

    const restored = try job_queue.list(worker.db, worker.arena, 8);

    try std.testing.expectEqual(1, restored.len);
    try std.testing.expectEqual(moved[0].due_at, restored[0].due_at);
    try std.testing.expectEqual(0, try registry.SDK.jobs.drain(&worker, 8));

    worker.now_ms = moved[0].due_at;
    try std.testing.expectEqual(1, try registry.SDK.jobs.drain(&worker, 8));
    try std.testing.expect(try logged(&scenario, "job remind: Call Ada is due"));
    try std.testing.expectEqual(0, (try job_queue.list(worker.db, worker.arena, 8)).len);
}

/// What sampler's `price` answers for `input`, read for `text`.
fn priced(scenario: *Scenario, input: []const u8, text: []const u8) !bool {
    std.debug.assert(input.len > 0);
    std.debug.assert(text.len > 0);

    const answer = try scenario.call(admin, "sampler.price", input);

    return std.mem.indexOf(u8, answer, text) != null;
}

test "an installed plugin reads its own job's result: waiting, done, kept until asked again" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    try install(&scenario);

    const tea = "{\"item\":\"tea\"}";

    try std.testing.expect(try priced(&scenario, tea, "\"state\":\"none\""));
    try std.testing.expect(try priced(
        &scenario,
        "{\"item\":\"tea\",\"ask\":true}",
        "\"state\":\"waiting\"",
    ));

    var worker = scenario.ctx(.system);

    try std.testing.expectEqual(1, try registry.SDK.jobs.drain(&worker, 8));
    try std.testing.expect(try priced(&scenario, tea, "\"state\":\"done\""));
    try std.testing.expect(try priced(&scenario, tea, "\"cents\":300"));

    // Kept with no time limit: a year on it still reads.
    worker.now_ms += 365 * 24 * 60 * 60 * 1000;
    try std.testing.expectEqual(0, try registry.SDK.jobs.drain(&worker, 8));
    try std.testing.expect(try priced(&scenario, tea, "\"cents\":300"));

    // Asked twice before the worker came: the first run was taken back, one waits.
    const milk = "{\"item\":\"milk\",\"ask\":true}";

    try std.testing.expect(try priced(&scenario, milk, "\"state\":\"waiting\""));
    try std.testing.expect(try priced(&scenario, milk, "\"state\":\"waiting\""));
    try std.testing.expectEqual(1, (try job_queue.list(worker.db, worker.arena, 8)).len);
}

test "an installed plugin's webhook: a signed delivery runs in its sandbox, once" {
    const Environment = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };

    try std.testing.expectEqual(0, Environment.setenv("SAMPLER_KEY", "s4mpler", 1));
    defer _ = Environment.unsetenv("SAMPLER_KEY");
    const from_environment = "PUBLR_SECRETS_FROM_ENVIRONMENT";

    try std.testing.expectEqual(0, Environment.setenv(from_environment, "SAMPLER_KEY", 1));
    defer _ = Environment.unsetenv(from_environment);

    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    try install(&scenario);

    var project: Project = .{
        .connection = &scenario.harness.fixture.connection,
        .auth = &scenario.harness.auth,
        .io = std.testing.io,
        .sandboxed_plugins = scenario.host.sandboxed_plugins(),
    };
    var app = http.App.offline(.{});
    app.user_data = &project;
    webhooks.Receive(&.{}, &.{}).register(app.router());

    const arena = scenario.harness.fixed.allocator();
    const body = "{\"id\":\"d1\",\"text\":\"Hello\"}";
    const signed = "POST /_webhooks/sampler.ping HTTP/1.1\r\nHost: h\r\n" ++
        "X-Sampler-Key: s4mpler\r\nContent-Length: 26\r\n\r\n";
    const forged = "POST /_webhooks/sampler.ping HTTP/1.1\r\nHost: h\r\n" ++
        "X-Sampler-Key: guess\r\nContent-Length: 26\r\n\r\n";

    try std.testing.expectEqual(200, (try send(&app, arena, signed, body)).status.code());
    try std.testing.expectEqual(200, (try send(&app, arena, signed, body)).status.code());
    try std.testing.expectEqual(401, (try send(&app, arena, forged, body)).status.code());

    // Opened in a browser: the address exists, but only takes POST; an unknown one is not
    // there at all.
    const known = "GET /_webhooks/sampler.ping HTTP/1.1\r\nHost: h\r\n\r\n";
    const opened = try send(&app, arena, known, "");

    try std.testing.expectEqual(405, opened.status.code());
    try std.testing.expectEqualStrings("POST", opened.header("Allow").?);

    const unknown = "GET /_webhooks/sampler.nope HTTP/1.1\r\nHost: h\r\n\r\n";

    try std.testing.expectEqual(404, (try send(&app, arena, unknown, "")).status.code());

    // One run queued, the repeat dropped: it runs in the sandbox with the body as its event.
    var worker = scenario.ctx(.system);

    worker.now_ms = sdk.context.wall_clock_ms(std.testing.io) + 1000;
    try std.testing.expectEqual(1, try registry.SDK.jobs.drain(&worker, 8));
    try std.testing.expectEqual(0, try registry.SDK.jobs.drain(&worker, 8));

    const listed = try store.webhook_deliveries.list(worker.db, arena, "sampler", 8);

    try std.testing.expectEqual(2, listed.len);
    try std.testing.expectEqualStrings("refused", listed[0].result);
    try std.testing.expectEqualStrings("ran", listed[1].result);
    try std.testing.expect(try logged(&scenario, "webhook ping: Hello"));
}

fn send(
    app: *http.App,
    arena: std.mem.Allocator,
    head: []const u8,
    body: []const u8,
) !http.Response {
    std.debug.assert(head.len > 0);

    const parsed = try http.parse(head);
    const wire = parsed.complete;
    var request: http.Request = .{
        .inner = &wire,
        .body = body,
    };

    return app.handle(arena, &request);
}

/// One wait for sampler's `quote`, as a template's `call` queues it.
fn asked(worker: *sdk.Ctx, ticket: []const u8, item: []const u8) !i64 {
    std.debug.assert(ticket.len > 0);

    const timeout_at = worker.now_ms + 10_000;
    const input = try std.fmt.allocPrint(worker.arena, "{{\"item\":\"{s}\"}}", .{item});

    _ = try store.job_answers.ask(worker.db, .{
        .ticket = ticket,
        .plugin = "sampler",
        .name = "quote",
        .now_ms = worker.now_ms,
        .timeout_at_ms = timeout_at,
    });
    try job_queue.push(worker.db, .{
        .plugin = "sampler",
        .name = "quote",
        .input = input,
        .due_at_ms = worker.now_ms,
        .now_ms = worker.now_ms,
        .timeout_at_ms = timeout_at,
        .ticket = ticket,
    });

    return timeout_at;
}

test "an installed plugin's job answers a page waiting, or fails once its time is up" {
    var scenario: Scenario = undefined;
    try scenario.init();
    defer scenario.deinit();

    try install(&scenario);

    var worker = scenario.ctx(.system);

    _ = try asked(&worker, "t_tea", "tea");
    try std.testing.expectEqual(1, try registry.SDK.jobs.drain(&worker, 8));

    const answered = (try store.job_answers.find(worker.db, worker.arena, "t_tea")).?;

    try std.testing.expectEqualStrings("answered", answered.state);
    try std.testing.expectEqualStrings("{\"item\":\"tea\",\"cents\":300}", answered.answer);
    try std.testing.expectEqual(0, (try job_queue.list(worker.db, worker.arena, 8)).len);

    // A run that fails tries again within a second, never past its time; then it fails.
    const timeout_at = try asked(&worker, "t_none", "none");

    try std.testing.expectEqual(1, try registry.SDK.jobs.drain(&worker, 8));
    try std.testing.expectEqualStrings(
        "pending",
        (try store.job_answers.find(worker.db, worker.arena, "t_none")).?.state,
    );

    const waiting = try job_queue.list(worker.db, worker.arena, 8);

    try std.testing.expectEqual(1, waiting.len);
    try std.testing.expectEqual(worker.now_ms + 1000, waiting[0].due_at);

    worker.now_ms = timeout_at;
    try std.testing.expectEqual(1, try registry.SDK.jobs.drain(&worker, 8));

    const failed = (try store.job_answers.find(worker.db, worker.arena, "t_none")).?;

    try std.testing.expectEqualStrings("failed", failed.state);
    try std.testing.expectEqualStrings("Timed out", failed.@"error");
    // Nothing of a run a page waited on is kept failed in the queue.
    try std.testing.expectEqual(0, (try job_queue.list(worker.db, worker.arena, 8)).len);
}
