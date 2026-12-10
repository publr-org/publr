//! `http.fetch` in a test site's stubbed run (`job.run --fetched`): answered from the run's
//! stubs alone. Nothing leaves the machine and no secret is filled in, so the run needs no
//! `http.fetch` grant yet; an address with no stub fails, naming it.
const std = @import("std");
const sdk = @import("../sdk.zig");
const fetched = @import("../model/fetched.zig");
const request_log = @import("http_log.zig");
const public = @import("../publr/operations/http.zig");

const Ctx = sdk.Ctx;
const Error = sdk.Error;

/// Whether `plugin`'s fetch answers from the run's stubs: the run carries some and `plugin`
/// runs it. Every other fetch, another plugin's the run calls included, goes as it would.
pub fn applies(ctx: *const Ctx, plugin: []const u8) bool {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(ctx.fetched.len == 0 or ctx.job.len > 0);

    return ctx.fetched.len > 0 and fetched.sent_by_runner(ctx.job, plugin);
}

pub fn answer(ctx: *Ctx, plugin: []const u8, in: public.Fetch.In) Error!public.Fetch.Out {
    std.debug.assert(applies(ctx, plugin));
    std.debug.assert(in.url.len > 0);

    // Stubs never stand in for the network anywhere but a test site.
    if (!ctx.test_clock) {
        return ctx.fail(not_a_test_site);
    }

    // Dropped error: parsing allocates nothing; a malformed address is the caller's input.
    const uri = std.Uri.parse(in.url) catch return error.Invalid;
    const stubs = try fetched.parse(ctx.arena, ctx.fetched);
    const stub = fetched.answer_of(stubs, in.url) orelse {
        request_log.refused_because(ctx, plugin, in.method, uri, "no stub for this address");

        return ctx.fail(not_stubbed);
    };

    request_log.stubbed(ctx, plugin, in.method, uri, stub.status);

    return .{
        .status = stub.status,
        .body = stub.body,
    };
}

const not_stubbed: sdk.operation.Failure = .{
    .name = "NotStubbed",
    .status = 404,
    .message = "No stub in the run's --fetched answers names this address",
};

const not_a_test_site: sdk.operation.Failure = .{
    .name = "NotATestSite",
    .status = 409,
    .message = "Stubbed answers stand in only on a test site",
};
