const std = @import("std");
const sdk = @import("../../sdk.zig");
const public = @import("../../publr/operations/media/upload.zig");
const model = @import("../../model.zig");
const store = @import("../../store.zig");
const registry = @import("../../server/registry.zig");
const files_module = @import("../../lib/files.zig");
const image = @import("../../lib/image.zig");
const sanitize = @import("../../lib/sanitize.zig");
const ids = @import("../../lib/id.zig");
const record = @import("../record.zig");
const library = @import("library.zig");
const media_base = @import("../../sdk/media_base.zig");
const vault = @import("../vault.zig");
const sealed_file = @import("../../model/sealed_file.zig");
const sealed_writing = @import("sealing.zig");
const Json = @import("../../publr/operation.zig").Json;

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;
const media = model.media;

pub const token_len_min = public.token_len_min;
pub const token_len_max = public.token_len_max;
pub const svg_bytes_max = public.svg_bytes_max;

pub const Upload = struct {
    pub const shape = public.Upload;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const find_words = shape.find_words;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.db.transaction_depth >= 1);

        if (!valid_token(in.upload) or !media.valid_filename(in.filename)) {
            return error.Invalid;
        }

        const def = (try library.media_type(ctx, in.type)).def;

        const files = try library.files_of(ctx);
        const limit = files_module.bytes_max;
        const allocator = library.file_allocator;
        const bytes = files.read(allocator, .incoming, in.upload, limit) catch |err| {
            return library.fail(err);
        };
        defer library.file_allocator.free(bytes);

        const item = try add(ctx, files, def, in.filename, bytes, in.folder);

        files.remove(.incoming, in.upload);

        return item;
    }
};

pub const Add = struct {
    pub const shape = public.Add;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const find_words = shape.find_words;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.db.transaction_depth >= 1);

        // Only the machine's operator names a path this process reads.
        if (ctx.caller != .system) {
            return ctx.fail(read_elsewhere);
        }

        if (in.file.len == 0 or in.file.len > 4096) {
            return error.Invalid;
        }

        const filename = in.filename orelse std.fs.path.basename(in.file);

        if (!media.valid_filename(filename)) {
            return error.Invalid;
        }

        const def = (try library.media_type(ctx, in.type)).def;
        const limit: std.Io.Limit = .limited(files_module.bytes_max);
        const allocator = library.file_allocator;
        const cwd = std.Io.Dir.cwd();
        const bytes = cwd.readFileAlloc(ctx.io, in.file, allocator, limit) catch |err| {
            return switch (err) {
                error.FileNotFound => error.NotFound,
                error.OutOfMemory => error.OutOfMemory,
                else => error.Invalid,
            };
        };
        defer library.file_allocator.free(bytes);

        return add(ctx, try library.files_of(ctx), def, filename, bytes, in.folder);
    }
};

pub fn valid_token(token: []const u8) bool {
    std.debug.assert(token_len_max > token_len_min);

    if (token.len < token_len_min or token.len > token_len_max) {
        return false;
    }

    for (token) |char| {
        if (!std.ascii.isLower(char) and !std.ascii.isDigit(char)) {
            return false;
        }
    }

    return true;
}

const read_elsewhere: sdk.operation.Failure = .{
    .name = "FileNotSent",
    .status = 422,
    .message = "The site does not read files from your computer. Run `publr media add --file " ++
        "<path>` with the `publr` command (with `--site <address>` for a site elsewhere): it " ++
        "sends the file",
};

const not_taken: sdk.operation.Failure = .{
    .name = "NotTaken",
    .status = 422,
    .message = "This media type does not take files of this kind",
};

const no_folders: sdk.operation.Failure = .{
    .name = "NoFolders",
    .status = 422,
    .message = "Only the media library files into folders",
};

const not_what_it_says: sdk.operation.Failure = .{
    .name = "NotWhatItSays",
    .status = 422,
    .message = "The file's contents are not what its extension says",
};

/// Checks the file is one the media type takes, keeps its bytes under a new key, and adds
/// its record and row.
pub fn add(
    ctx: *Ctx,
    files: files_module.Files,
    def: model.content_type.Def,
    filename: []const u8,
    bytes: []const u8,
    folder: ?[]const u8,
) Error!library.Item {
    std.debug.assert(bytes.len <= files_module.bytes_max);
    std.debug.assert(media.valid_filename(filename));
    std.debug.assert(def.kind == .media);

    const library_type = media.is_library(def.handle);

    return keep(ctx, files, def, filename, bytes, .{
        .folder = folder,
        .private = !library_type and !def.public,
    });
}

pub const Keeping = struct {
    folder: ?[]const u8 = null,
    /// Only whoever may read its type opens it.
    private: bool = false,
    /// The signed-in visitor who sent it: they open it too.
    sender: []const u8 = "",
};

/// `add`, its folder and privacy given: a visitor's file is private whatever its type.
pub fn keep(
    ctx: *Ctx,
    files: files_module.Files,
    def: model.content_type.Def,
    filename: []const u8,
    bytes: []const u8,
    keeping: Keeping,
) Error!library.Item {
    std.debug.assert(bytes.len <= files_module.bytes_max);
    std.debug.assert(def.kind == .media);

    const folder = keeping.folder;

    if (!media.is_library(def.handle) and folder != null and folder.?.len > 0) {
        return ctx.fail(no_folders);
    }

    if (!library.takes(def, media.kind_of(filename).?.family)) {
        return ctx.fail(not_taken);
    }

    const kept = try checked(ctx, filename, bytes);
    var random_hex: [ids.len]u8 = undefined;
    var key_buffer: [files_module.key_len_max]u8 = undefined;
    const random = ids.random(ctx.io, &random_hex)[0..media.random_len];
    const key = try ctx.arena.dupe(
        u8,
        media.key_of(&key_buffer, def.handle, ctx.now_ms, filename, random),
    );

    const sealing = try sealing_of(ctx, files, key, def, filename, kept);

    return added(ctx, .{
        .type = def.handle,
        .filename = filename,
        .key = key,
        .bytes = kept,
        .folder = folder,
        .private = keeping.private or sealing.holder.len > 0,
        .sender = keeping.sender,
        .vault = sealing.vault,
        .holder = sealing.holder,
    });
}

/// A file sealed on its sender's device, kept as it came: a file of a type whose vault is
/// end to end. Nobody here reads more than its size and which key opens it.
pub fn keep_sealed(
    ctx: *Ctx,
    files: files_module.Files,
    def: model.content_type.Def,
    sealed: []const u8,
) Error!library.Item {
    std.debug.assert(def.kind == .media);
    std.debug.assert(def.vault != null and def.vault.?.encrypted == .end_to_end);

    const head = sealed_file.head_of(sealed) orelse return error.Invalid;
    var random_hex: [ids.len]u8 = undefined;
    var key_buffer: [files_module.key_len_max]u8 = undefined;
    const random = ids.random(ctx.io, &random_hex)[0..media.random_len];
    const key = try ctx.arena.dupe(
        u8,
        media.key_of(&key_buffer, def.handle, ctx.now_ms, sealed_name, random),
    );
    const holder = std.fmt.bytesToHex(head.holder, .lower);

    files.write(.files, key, sealed) catch |err| return library.fail(err);

    return added(ctx, .{
        .type = def.handle,
        .filename = sealed_name,
        .key = key,
        .bytes = sealed,
        .private = true,
        .vault = def.vault.?.name,
        .holder = try ctx.arena.dupe(u8, &holder),
        .named = "Sealed file.sealed",
    });
}

/// What a sealed file is called here: its own name is sealed inside it.
pub const sealed_name = "sealed-file.sealed";

const Sealing = struct {
    vault: []const u8 = "",
    holder: []const u8 = "",
};

/// The file written as `key`: of a type in a vault Publr opens, sealed with the vault's key
/// as it is written; any other as it is.
fn sealing_of(
    ctx: *Ctx,
    files: files_module.Files,
    key: []const u8,
    def: model.content_type.Def,
    filename: []const u8,
    bytes: []const u8,
) Error!Sealing {
    std.debug.assert(def.kind == .media);
    std.debug.assert(bytes.len > 0);

    const into = def.vault orelse {
        files.write(.files, key, bytes) catch |err| return library.fail(err);

        return .{};
    };

    if (into.encrypted == .end_to_end) {
        // Only the holder's device seals these: a file in clear is never kept.
        return ctx.fail(sealed_on_device);
    }

    const vault_key = (try vault.key_of(ctx, into, .make)).?;
    // JSON at the edge: the file's name and type as its sealed copy stores them.
    const meta = try sdk.stringify(ctx.arena, .{
        .name = filename,
        .type = media.kind_of(filename).?.mime_type,
    });
    // Outside the call's memory, a run of pieces at a time: a file of any size seals.
    sealed_writing.write(ctx.io, files, key, vault_key, meta, bytes) catch |err| {
        return library.fail(err);
    };

    return .{
        .vault = into.name,
        .holder = try vault.holder_hex(ctx.arena, vault_key),
    };
}

const sealed_on_device: sdk.operation.Failure = .{
    .name = "SealedOnDevice",
    .status = 422,
    .message = "Files of this type are sealed on the sender's own device before they are sent.",
};

/// A library file whose bytes come later (`fill`): its record and row made now, Pending
/// (no bytes yet), so it can be referenced at once. What `media.import` makes before
/// its download runs as queued work.
pub fn reserved(ctx: *Ctx, filename: []const u8, folder: ?[]const u8) Error!library.Item {
    std.debug.assert(media.valid_filename(filename));
    std.debug.assert(ctx.db.transaction_depth >= 1);

    const kind = media.kind_of(filename).?;
    var random_hex: [ids.len]u8 = undefined;
    var key_buffer: [files_module.key_len_max]u8 = undefined;
    const random = ids.random(ctx.io, &random_hex)[0..media.random_len];
    const key = try ctx.arena.dupe(
        u8,
        media.key_of(&key_buffer, media.type_handle, ctx.now_ms, filename, random),
    );
    const created = try registry.SDK.dispatch(ctx, record.Create, .{
        .type = media.type_handle,
        .document = try document_of(ctx, filename, folder),
    });

    _ = try registry.SDK.dispatch(ctx, record.Publish, .{
        .id = created.id,
    });

    const row: store.media.Row = .{
        .record = created.id,
        .filename = filename,
        .mime_type = kind.mime_type,
        .size = 0,
        .width = null,
        .height = null,
        .storage_key = key,
        .hash = "",
        .private = false,
        .created_at = ctx.now_ms,
        .pending = true,
    };

    try store.media.insert(ctx.db, row);

    return library.item_of(row, title_of(filename), try media_base.url(ctx, key));
}

/// A Pending file's bytes, checked as an upload's are, kept under its key, and its facts
/// filled in: no longer Pending.
pub fn fill(ctx: *Ctx, pending: store.media.Row, bytes: []const u8) Error!void {
    std.debug.assert(pending.pending);
    std.debug.assert(bytes.len <= files_module.bytes_max);

    const kept = try checked(ctx, pending.filename, bytes);
    const files = try library.files_of(ctx);

    files.write(.files, pending.storage_key, kept) catch |err| return library.fail(err);

    const size = try image.size_of(kept);
    const hash = hash_of(kept);

    try store.media.filled(ctx.db, pending.record, .{
        .size = @intCast(kept.len),
        .width = if (size) |known| known.width else null,
        .height = if (size) |known| known.height else null,
        .hash = &hash,
    });
}

/// The bytes the library keeps of a file: what its extension says they are, an SVG
/// cleaned of scripts.
pub fn checked(ctx: *Ctx, filename: []const u8, bytes: []const u8) Error![]const u8 {
    std.debug.assert(bytes.len <= files_module.bytes_max);
    std.debug.assert(media.valid_filename(filename));

    if (bytes.len == 0) {
        return error.Invalid;
    }

    const kind = media.kind_of(filename).?;

    if (!media.matches(kind, bytes)) {
        return ctx.fail(not_what_it_says);
    }

    return if (std.mem.eql(u8, kind.extension, "svg")) try clean_svg(ctx, bytes) else bytes;
}

pub const Kept = struct {
    /// The media type, by handle.
    type: []const u8 = media.type_handle,
    filename: []const u8,
    key: []const u8,
    bytes: []const u8,
    folder: ?[]const u8 = null,
    /// Taken in from the media folder rather than uploaded.
    unreviewed: bool = false,
    /// Only signed-in users may open it.
    private: bool = false,
    sender: []const u8 = "",
    vault: []const u8 = "",
    holder: []const u8 = "",
    /// The name its record is titled by, when not its file's: a sealed file's is sealed.
    named: ?[]const u8 = null,
};

/// The record and row of a file whose bytes are kept under its key.
pub fn added(ctx: *Ctx, kept: Kept) Error!library.Item {
    std.debug.assert(kept.bytes.len > 0);
    std.debug.assert(files_module.valid_key(kept.key));

    const kind = media.kind_of(kept.filename).?;
    const size = try image.size_of(kept.bytes);
    const hash = hash_of(kept.bytes);
    const created = try registry.SDK.dispatch(ctx, record.Create, .{
        .type = kept.type,
        .document = try document_of(ctx, kept.named orelse kept.filename, kept.folder),
    });

    _ = try registry.SDK.dispatch(ctx, record.Publish, .{
        .id = created.id,
    });

    const row: store.media.Row = .{
        .record = created.id,
        .filename = kept.filename,
        .mime_type = kind.mime_type,
        .size = @intCast(kept.bytes.len),
        .width = if (size) |known| known.width else null,
        .height = if (size) |known| known.height else null,
        .storage_key = kept.key,
        .hash = &hash,
        .private = kept.private,
        .created_at = ctx.now_ms,
        .unreviewed = kept.unreviewed,
        .sender = kept.sender,
        .vault = kept.vault,
        .holder = kept.holder,
    };

    try store.media.insert(ctx.db, row);

    const url = try media_base.url(ctx, row.storage_key);

    return library.item_of(row, title_of(kept.filename), url);
}

fn clean_svg(ctx: *Ctx, bytes: []const u8) Error![]const u8 {
    std.debug.assert(bytes.len > 0);
    std.debug.assert(svg_bytes_max <= sanitize.input_bytes_max);

    if (bytes.len > svg_bytes_max) {
        return error.Invalid;
    }

    const cleaned = sanitize.sanitize(ctx.arena, bytes, .content) catch return error.Invalid;
    const start = std.mem.indexOf(u8, cleaned, "<svg") orelse return ctx.fail(not_what_it_says);

    return svg_case(ctx.arena, cleaned[start..]) catch error.OutOfMemory;
}

/// SVG's names that are not all lower case, as the HTML parser restores them (WHATWG HTML,
/// "adjust SVG attributes" and the SVG tag name table). The sanitizer writes names in lower
/// case, which a page's HTML reads back; a file served on its own is XML, where
/// `lineargradient` and `viewbox` mean nothing.
const svg_names = [_][]const u8{
    "altGlyph",           "altGlyphDef",         "altGlyphItem",        "animateColor",
    "animateMotion",      "animateTransform",    "clipPath",            "feBlend",
    "feColorMatrix",      "feComponentTransfer", "feComposite",         "feConvolveMatrix",
    "feDiffuseLighting",  "feDisplacementMap",   "feDistantLight",      "feDropShadow",
    "feFlood",            "feFuncA",             "feFuncB",             "feFuncG",
    "feFuncR",            "feGaussianBlur",      "feImage",             "feMerge",
    "feMergeNode",        "feMorphology",        "feOffset",            "fePointLight",
    "feSpecularLighting", "feSpotLight",         "feTile",              "feTurbulence",
    "foreignObject",      "glyphRef",            "linearGradient",      "radialGradient",
    "textPath",           "attributeName",       "attributeType",       "baseFrequency",
    "baseProfile",        "calcMode",            "clipPathUnits",       "diffuseConstant",
    "edgeMode",           "filterUnits",         "gradientTransform",   "gradientUnits",
    "kernelMatrix",       "kernelUnitLength",    "keyPoints",           "keySplines",
    "keyTimes",           "lengthAdjust",        "limitingConeAngle",   "markerHeight",
    "markerUnits",        "markerWidth",         "maskContentUnits",    "maskUnits",
    "numOctaves",         "pathLength",          "patternContentUnits", "patternTransform",
    "patternUnits",       "pointsAtX",           "pointsAtY",           "pointsAtZ",
    "preserveAlpha",      "preserveAspectRatio", "primitiveUnits",      "refX",
    "refY",               "repeatCount",         "repeatDur",           "requiredExtensions",
    "requiredFeatures",   "specularConstant",    "specularExponent",    "spreadMethod",
    "startOffset",        "stdDeviation",        "stitchTiles",         "surfaceScale",
    "systemLanguage",     "tableValues",         "targetX",             "targetY",
    "textLength",         "viewBox",             "viewTarget",          "xChannelSelector",
    "yChannelSelector",   "zoomAndPan",
};

/// The name as SVG spells it; itself when it is all lower case there.
fn svg_name(name: []const u8) []const u8 {
    std.debug.assert(name.len > 0);

    for (svg_names) |known| {
        if (std.ascii.eqlIgnoreCase(known, name)) {
            return known;
        }
    }

    return name;
}

/// Where the name or quoted value starting at `start` inside a tag ends.
fn token_end(text: []const u8, start: u32) u32 {
    std.debug.assert(start < text.len);

    const first = text[start];

    if (first == '"' or first == '\'') {
        const close = std.mem.indexOfScalarPos(u8, text, start + 1, first) orelse text.len - 1;

        return @intCast(close + 1);
    }

    var end = start;

    while (end < text.len and name_char(text[end])) {
        end += 1;
    }

    std.debug.assert(end > start);

    return end;
}

/// The sanitizer's SVG as a file of its own: each element's and attribute's name inside a
/// tag spelled as SVG spells it; text and quoted values as they are.
fn svg_case(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    std.debug.assert(text.len <= svg_bytes_max);

    var out: std.ArrayList(u8) = .empty;
    var at: u32 = 0;
    var in_tag = false;
    var tag_name = false;

    try out.ensureTotalCapacity(arena, text.len);

    while (at < text.len) {
        const byte = text[at];
        const word = in_tag and (std.ascii.isAlphabetic(byte) or byte == '"' or byte == '\'');

        if (!word) {
            in_tag = if (byte == '<') true else if (byte == '>') false else in_tag;
            tag_name = byte == '<' or (tag_name and byte == '/');
            out.appendAssumeCapacity(byte);
            at += 1;
            continue;
        }

        const end = token_end(text, at);
        const token = text[at..end];
        const named = std.ascii.isAlphabetic(byte) and
            (tag_name or (end < text.len and text[end] == '='));

        out.appendSliceAssumeCapacity(if (named) svg_name(token) else token);
        at = end;
        tag_name = false;
    }

    std.debug.assert(out.items.len == text.len);

    return out.items;
}

test "svg_case: an uploaded drawing keeps SVG's own spelling, its text as it is" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const given = "<svg viewbox=\"0 0 1 1\"><lineargradient id=\"svg-g\" " ++
        "gradientunits=\"userSpaceOnUse\"/></lineargradient>" ++
        "<text>viewbox lineargradient</text></svg>";
    const wanted = "<svg viewBox=\"0 0 1 1\"><linearGradient id=\"svg-g\" " ++
        "gradientUnits=\"userSpaceOnUse\"/></linearGradient>" ++
        "<text>viewbox lineargradient</text></svg>";
    const spelled = try svg_case(arena.allocator(), given);

    try std.testing.expectEqualStrings(wanted, spelled);
}

fn hash_of(bytes: []const u8) [64]u8 {
    std.debug.assert(bytes.len > 0);

    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;

    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});

    const hex = std.fmt.bytesToHex(digest, .lower);

    std.debug.assert(hex.len == 64);

    return hex;
}

/// A file is titled after its name, without the extension.
fn title_of(filename: []const u8) []const u8 {
    std.debug.assert(filename.len > 0);

    const dot = std.mem.lastIndexOfScalar(u8, filename, '.') orelse filename.len;
    const title = std.mem.trim(u8, filename[0..dot], " ");

    return if (title.len == 0) filename else title;
}

fn document_of(ctx: *Ctx, filename: []const u8, folder: ?[]const u8) Error!Json {
    std.debug.assert(filename.len > 0);
    std.debug.assert(folder == null or folder.?.len <= 64);

    const Document = struct {
        title: []const u8,
        media_folders: ?[]const u8,
    };
    const filed = if (folder) |chosen| (if (chosen.len > 0) chosen else null) else null;

    return Json.document(ctx.arena, Document{
        .title = title_of(filename),
        .media_folders = filed,
    });
}

test "valid_token: lowercase letters and digits, 8 to 40" {
    try std.testing.expect(valid_token("u7f3a9c2e1"));
    try std.testing.expect(!valid_token("short"));
    try std.testing.expect(!valid_token("../../etc"));
    try std.testing.expect(!valid_token("UPPERCASE1"));
}

test "title_of: the name without its extension" {
    try std.testing.expectEqualStrings("Harbour at dawn", title_of("Harbour at dawn.jpg"));
    try std.testing.expectEqualStrings(".jpg", title_of(".jpg"));
}

/// A character of an SVG name: a letter, a digit, a dash or a colon.
fn name_char(char: u8) bool {
    return std.ascii.isAlphanumeric(char) or char == '-' or char == ':';
}
