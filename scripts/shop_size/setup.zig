//! The loader's first steps, as the load by hand on 2026-12-17 took them: a new Polish site,
//! a branch to load onto, the plugins (products with orders, pages), the `category`
//! taxonomy and the product's own fields.
const std = @import("std");
const steps = @import("steps.zig");

const Allocator = std.mem.Allocator;

/// The job an install queued, asked after every second this long.
const install_seconds_max: u32 = 600;

pub const admin_email = "sklep@example.com";

/// `publr new <name>` in `<work>/sites`, the config's default folder: the site's folder.
pub fn site(run: *steps.Run, work: []const u8, name: []const u8) ![]const u8 {
    std.debug.assert(name.len > 0);
    std.debug.assert(std.fs.path.isAbsolute(work));

    const folder = try std.fs.path.join(run.arena, &.{ work, "sites" });

    run.site.folder = work;
    run.begin("new site");
    _ = try run.call(&.{ "config", "folder", folder });
    _ = try run.call(&.{
        "new",          name,
        "--admin",      admin_email,
        "--admin-name", "Sklep",
        "--language",   "pl",
        "--time-zone",  "Europe/Warsaw",
        "--no-open",
    });
    try run.finish();
    run.site.folder = try std.fs.path.join(run.arena, &.{ folder, name });

    std.debug.assert(run.site.folder.len > folder.len);

    return run.site.folder;
}

/// `branch create`, then every command after it goes to the branch.
pub fn branch(run: *steps.Run, name: []const u8) !void {
    std.debug.assert(name.len > 0);
    std.debug.assert(run.site.branch == null);

    run.begin("branch");
    _ = try run.call(&.{ "branch", "create", "--name", name });
    _ = try run.call(&.{ "branch", "open", "--name", name });
    try run.finish();
    run.site.branch = name;

    std.debug.assert(run.site.branch != null);
}

pub fn plugins(run: *steps.Run) !void {
    std.debug.assert(run.site.folder.len > 0);
    std.debug.assert(install_seconds_max > 0);

    run.begin("plugins");

    for ([_][]const u8{ "products", "pages" }) |plugin| {
        const asked = try run.call(&.{ "plugin", "install", "--name", plugin });
        const job = field_of(run.arena, asked.stdout, "asked") orelse
            return run.fail("plugin install answered no job (`asked`)");

        try wait_for(run, job);
    }

    try run.finish();
}

fn wait_for(run: *steps.Run, job: []const u8) !void {
    std.debug.assert(job.len > 0);
    std.debug.assert(run.open != null);

    for (0..install_seconds_max) |_| {
        const answer = try run.call(&.{ "job", "answer", "--id", job });
        const state = field_of(run.arena, answer.stdout, "state") orelse "";

        if (std.mem.eql(u8, state, "done")) {
            return;
        }

        if (std.mem.eql(u8, state, "failed")) {
            return run.fail(try std.fmt.allocPrint(run.arena, "plugin install failed: {s}", .{
                answer.stdout,
            }));
        }

        try std.Io.sleep(run.io, .fromSeconds(1), .awake);
    }

    return run.fail("plugin install did not finish in 10 minutes");
}

const taxonomy =
    \\{"handle":"category","name":"Kategorie","title_field":"name","hierarchical":true,
    \\"public":true,"fields":[{"name":"name","label":"Nazwa","kind":"string",
    \\"validation":{"required":true}},{"name":"slug","label":"Slug","kind":"slug",
    \\"options":{"source":"name"}},{"name":"position","label":"Kolejność","kind":"integer"}]}
;

/// What the old store's products carried that `products.product` does not.
const product_fields =
    \\[{"name":"details","label":"Opis","kind":"richtext"},
    \\{"name":"maker","label":"Producent","kind":"string"},
    \\{"name":"model","label":"Symbol / model","kind":"string"},
    \\{"name":"parameters","label":"Parametry","kind":"repeater","fields":[
    \\{"name":"name","label":"Nazwa","kind":"string"},
    \\{"name":"value","label":"Wartość","kind":"string"}]},
    \\{"name":"legacy_id","label":"Stare ID","kind":"integer"},
    \\{"name":"legacy_url","label":"Stary adres","kind":"url"},
    \\{"name":"featured","label":"Polecany","kind":"boolean"}]
;

/// The `category` taxonomy, and the product's type given the old store's fields and it.
pub fn types(run: *steps.Run) !void {
    std.debug.assert(run.site.folder.len > 0);
    std.debug.assert(taxonomy.len > 0);

    run.begin("taxonomy and fields");
    _ = try run.call(&.{ "taxonomy", "create", "--definition", taxonomy });

    const got = try run.call(&.{ "content_type", "get", "--type", "products.product" });
    const definition = try extended(run.arena, got.stdout) orelse
        return run.fail("content_type get answered no definition");

    _ = try run.call(&.{
        "content_type", "update",   "--type", "products.product",
        "--definition", definition,
    });
    try run.finish();
}

/// The definition in a `content_type get` answer with the product fields and the taxonomy.
fn extended(arena: Allocator, answer: []const u8) !?[]const u8 {
    std.debug.assert(answer.len > 0);
    std.debug.assert(product_fields.len > 0);

    var parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, answer, .{}) catch {
        return null;
    };

    if (parsed != .object) {
        return null;
    }

    const definition = parsed.object.getPtr("definition") orelse return null;

    if (definition.* != .object) {
        return null;
    }

    const fields = definition.object.getPtr("fields") orelse return null;
    const taxonomies = definition.object.getPtr("taxonomies") orelse return null;
    const added = try std.json.parseFromSliceLeaky(std.json.Value, arena, product_fields, .{});
    const filed = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        "{\"taxonomy\":\"category\"}",
        .{},
    );

    if (fields.* != .array or taxonomies.* != .array) {
        return null;
    }

    try fields.array.appendSlice(added.array.items);
    try taxonomies.array.append(filed);

    return try std.json.Stringify.valueAlloc(arena, definition.*, .{});
}

/// The string `name` in a JSON answer's top object.
pub fn field_of(arena: Allocator, json: []const u8, name: []const u8) ?[]const u8 {
    std.debug.assert(name.len > 0);
    std.debug.assert(json.len < 1 << 30);

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch {
        return null;
    };

    if (parsed != .object) {
        return null;
    }

    return switch (parsed.object.get(name) orelse return null) {
        .string => |text| text,
        else => null,
    };
}

test "the product's definition gets the old store's fields and the taxonomy" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();

    const arena = state.allocator();
    const answer = "{\"id\":\"x\",\"definition\":{\"fields\":[{\"name\":\"title\"}]," ++
        "\"taxonomies\":[]}}";
    const definition = (try extended(arena, answer)).?;

    try std.testing.expect(std.mem.indexOf(u8, definition, "\"legacy_url\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, definition, "{\"taxonomy\":\"category\"}") != null);
    try std.testing.expectEqualStrings("x", field_of(arena, answer, "id").?);
    try std.testing.expect(field_of(arena, "[1]", "id") == null);
}
