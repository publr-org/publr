//! Merging: a branch's review, its conflicts settled, accepted into the copy it was made from
//! or left; and the unit engine it compares and writes with, the calls a plugin moving a
//! site's data between copies builds on (`merge.changes`, `merge.write`, `merge.capture`,
//! `merge.compare`, ...). The work is `server/merge/`; these are the calls. Where the process
//! keeps no copies (the browser build) every one refuses: branches are unavailable here.
const std = @import("std");
const sdk = @import("../sdk.zig");
const public = @import("../publr/operations/merge.zig");
const branch = @import("branch.zig");
const reviews = @import("../server/merge/operations.zig");
const settling = @import("../server/merge/settling.zig");
const units = @import("../server/merge/unit_operations.zig");
const HostApi = @import("../sdk/plugin/context.zig").HostApi;

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;

pub const namespace = public.namespace;

/// The call as the merge's own code takes it; refused as unavailable where the process
/// keeps no copies.
fn bridged(ctx: *Ctx) Error!HostApi {
    std.debug.assert(ctx.now_ms >= 0);

    _ = try branch.host(ctx);

    return .{
        .inner = ctx,
    };
}

pub const Review = struct {
    pub const shape = public.Review;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const failures = shape.failures;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.now_ms >= 0);

        var api = try bridged(ctx);

        return reviews.review(api.ctx(), in);
    }
};

pub const Accept = struct {
    pub const shape = public.Accept;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const failures = shape.failures;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.now_ms >= 0);

        var api = try bridged(ctx);

        return reviews.accept(api.ctx(), in);
    }
};

pub const Pull = struct {
    pub const shape = public.Pull;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const failures = shape.failures;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.now_ms >= 0);

        var api = try bridged(ctx);

        return reviews.pull(api.ctx(), in);
    }
};

pub const Status = struct {
    pub const shape = public.Status;
    pub const name = shape.name;
    pub const waited = shape.waited;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const failures = shape.failures;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.now_ms >= 0);

        var api = try bridged(ctx);

        return reviews.status(api.ctx(), in);
    }
};

pub const Mark = struct {
    pub const shape = public.Mark;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const failures = shape.failures;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.now_ms >= 0);

        var api = try bridged(ctx);

        return reviews.mark(api.ctx(), in);
    }
};

pub const Inspect = struct {
    pub const shape = public.Inspect;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const failures = shape.failures;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.now_ms >= 0);

        var api = try bridged(ctx);

        return settling.inspect(api.ctx(), in);
    }
};

pub const Settle = struct {
    pub const shape = public.Settle;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const failures = shape.failures;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.now_ms >= 0);

        var api = try bridged(ctx);

        return settling.settle(api.ctx(), in);
    }
};

pub const Changes = struct {
    pub const shape = public.Changes;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const failures = shape.failures;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.now_ms >= 0);

        var api = try bridged(ctx);

        return units.changes(api.ctx(), in);
    }
};

pub const Write = struct {
    pub const shape = public.Write;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const failures = shape.failures;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.now_ms >= 0);

        var api = try bridged(ctx);

        return units.write(api.ctx(), in);
    }
};

pub const Capture = struct {
    pub const shape = public.Capture;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const failures = shape.failures;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.now_ms >= 0);

        var api = try bridged(ctx);

        return units.capture(api.ctx(), in);
    }
};

pub const ResolveUnit = struct {
    pub const shape = public.ResolveUnit;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const failures = shape.failures;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.now_ms >= 0);

        var api = try bridged(ctx);

        return units.resolve(api.ctx(), in);
    }
};

pub const InspectUnit = struct {
    pub const shape = public.InspectUnit;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const failures = shape.failures;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.now_ms >= 0);

        var api = try bridged(ctx);

        return units.inspect_unit(api.ctx(), in);
    }
};

pub const Compare = struct {
    pub const shape = public.Compare;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const failures = shape.failures;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.now_ms >= 0);

        var api = try bridged(ctx);

        return units.compare_unit(api.ctx(), in);
    }
};

pub const Affected = struct {
    pub const shape = public.Affected;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const failures = shape.failures;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.now_ms >= 0);

        var api = try bridged(ctx);

        return units.affected(api.ctx(), in);
    }
};

pub const operations = [_]type{
    Review,
    Accept,
    Pull,
    Status,
    Mark,
    Inspect,
    Settle,
    Changes,
    Write,
    Capture,
    ResolveUnit,
    InspectUnit,
    Compare,
    Affected,
};

test "where no copies are kept, every call refuses: branches are unavailable here" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    const registry = @import("../server/registry.zig");
    var system = harness.ctx(.system);

    try std.testing.expectError(error.Failed, registry.SDK.dispatch(&system, Review, .{
        .branch = "add-courses",
    }));
    try std.testing.expectEqualStrings(public.unavailable_here.name, system.failure.?.name);
}
