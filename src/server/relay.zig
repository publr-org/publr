//! `publr relay --config <file>`: a relay for a plugin author's OAuth apps, so the owners of
//! sites running the author's plugins connect without registering an app of their own. It
//! keeps nothing: its round trip state rides sealed in OAuth's `state`, and tokens cross it
//! only on their way back to the site that asked. Each provider's client secret comes from
//! the environment, the key sealing the state from `PUBLR_RELAY_KEY`.

const std = @import("std");
const secrets = @import("../model/secrets.zig");
const provider_model = @import("../model/relay/provider.zig");
const environment = @import("../lib/environment.zig");
const answer = @import("relay/answer.zig");

pub const command = "relay";
pub const key_variable = "PUBLR_RELAY_KEY";
const file_bytes_max: u32 = 64 << 10;
const workers_max: u32 = 64;

const Options = struct {
    config: []const u8 = "",
    listen: []const u8 = "127.0.0.1",
    port: u16 = 8095,
    workers: u32 = 8,
};

pub fn run(init: std.process.Init, args: []const []const u8) !u8 {
    std.debug.assert(args.len <= 64);
    std.debug.assert(workers_max > 0);

    const arena = init.arena.allocator();
    const options = options_of(args) orelse {
        std.log.err("usage: publr relay --config <file> [--listen 127.0.0.1] [--port 8095] " ++
            "[--workers 8]", .{});
        return 2;
    };
    const service = try service_of(init.io, arena, options) orelse return 1;
    const address = try std.Io.net.IpAddress.parse(options.listen, options.port);
    var server = try address.listen(init.io, .{
        .reuse_address = true,
    });
    defer server.deinit(init.io);

    var threads: [workers_max]std.Thread = undefined;

    for (threads[0..options.workers]) |*thread| {
        thread.* = try std.Thread.spawn(.{}, answer.accept_all, .{ &service, &server });
    }

    std.log.info("relay for {d} providers at {s}, listening on {s}:{d}", .{
        service.file.providers.len,
        service.file.origin,
        options.listen,
        options.port,
    });

    for (threads[0..options.workers]) |thread| {
        thread.join();
    }

    return 0;
}

fn options_of(args: []const []const u8) ?Options {
    std.debug.assert(args.len <= 64);
    std.debug.assert(workers_max > 0);

    var options: Options = .{};
    var index: u32 = 0;

    while (index + 1 < args.len) : (index += 2) {
        const flag = args[index];
        const value = args[index + 1];

        if (std.mem.eql(u8, flag, "--config")) {
            options.config = value;
        } else if (std.mem.eql(u8, flag, "--listen")) {
            options.listen = value;
        } else if (std.mem.eql(u8, flag, "--port")) {
            options.port = std.fmt.parseInt(u16, value, 10) catch return null;
        } else if (std.mem.eql(u8, flag, "--workers")) {
            options.workers = std.fmt.parseInt(u32, value, 10) catch return null;
        } else {
            return null;
        }
    }

    const whole = index == args.len and options.config.len > 0 and options.workers > 0 and
        options.workers <= workers_max;

    return if (whole) options else null;
}

/// The file read and checked, each provider's secret and the key found; null, said why,
/// when any is missing.
fn service_of(io: std.Io, arena: std.mem.Allocator, options: Options) !?answer.Service {
    std.debug.assert(options.config.len > 0);
    std.debug.assert(file_bytes_max > 0);

    const cwd = std.Io.Dir.cwd();
    const limit: std.Io.Limit = .limited(file_bytes_max);
    const text = cwd.readFileAllocOptions(io, options.config, arena, limit, .of(u8), 0) catch {
        std.log.err("relay: cannot read {s}", .{options.config});
        return null;
    };
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const file = std.zon.parse.fromSlice(provider_model.File, .{
        .gpa = arena,
        .arena = arena,
        .source = text,
        .diagnostics = &diagnostics,
    }) catch {
        std.log.err("relay: {s} is not a relay file (origin, providers)", .{options.config});
        return null;
    };

    if (provider_model.file_problem(file)) |problem| {
        std.log.err("relay: {s}: {s}", .{ options.config, problem });
        return null;
    }

    const key = secrets.key_of(environment.get(key_variable) orelse "") orelse {
        std.log.err("relay: set {s} to 64 hex characters", .{key_variable});
        return null;
    };
    const client_secrets = try arena.alloc([]const u8, file.providers.len);

    for (file.providers, client_secrets) |provider, *secret| {
        const variable = try arena.dupeSentinel(u8, provider.client_secret_variable, 0);

        secret.* = environment.get(variable) orelse "";

        if (secret.len == 0) {
            std.log.err("relay: set {s}, {s}'s client secret", .{
                provider.client_secret_variable,
                provider.name,
            });
            return null;
        }
    }

    return .{
        .io = io,
        .file = file,
        .key = key,
        .client_secrets = client_secrets,
    };
}

test "a relay's flags read, or the usage is shown" {
    const read = options_of(&.{ "--config", "relay.zon", "--port", "9000" }).?;

    try std.testing.expectEqualStrings("relay.zon", read.config);
    try std.testing.expectEqual(@as(u16, 9000), read.port);
    try std.testing.expect(options_of(&.{}) == null);
    try std.testing.expect(options_of(&.{ "--config", "a", "--port" }) == null);
    try std.testing.expect(options_of(&.{ "--config", "a", "--workers", "0" }) == null);
    try std.testing.expect(options_of(&.{ "--colour", "a" }) == null);
}

test {
    _ = answer;
}
