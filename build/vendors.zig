const std = @import("std");
const repository = @import("repository.zig");

pub const Pin = struct {
    name: []const u8,
    version: []const u8,
    upstream: []const u8,
    archive: []const u8,
    keep: []const []const u8,
};

pub const pins = [_]Pin{
    .{
        .name = "stb",
        .version = "2c980bb59875b0d32144a71867fbdebb2f77cd20",
        .upstream = "https://github.com/nothings/stb/archive/" ++
            "2c980bb59875b0d32144a71867fbdebb2f77cd20.tar.gz",
        .archive = "stb-2c980bb59875b0d32144a71867fbdebb2f77cd20.tar.gz",
        .keep = &.{ "stb_image.h", "stb_image_resize2.h", "stb_image_write.h", "LICENSE" },
    },
    .{
        .name = "libwebp",
        .version = "1.6.0",
        .upstream = "https://storage.googleapis.com/downloads.webmproject.org/releases/webp/" ++
            "libwebp-1.6.0.tar.gz (+ .asc signature)",
        .archive = "libwebp-1.6.0.tar.gz",
        .keep = &.{ "src", "sharpyuv", "COPYING", "PATENTS", "AUTHORS" },
    },
    .{
        .name = "dav1d",
        .version = "1.6.0",
        .upstream = "https://downloads.videolan.org/pub/videolan/dav1d/1.6.0/" ++
            "dav1d-1.6.0.tar.xz (+ .sha256)",
        .archive = "dav1d-1.6.0.tar.xz",
        // Its assembly stays out: x86's needs an assembler Zig does not have.
        .keep = &.{ "src/*", "include", "COPYING", "THANKS.md" },
    },
    .{
        .name = "libavif",
        .version = "1.4.2",
        .upstream = "https://github.com/AOMediaCodec/libavif/archive/refs/tags/v1.4.2.tar.gz",
        .archive = "libavif-1.4.2.tar.gz",
        .keep = &.{ "src", "include", "third_party/libyuv", "LICENSE" },
    },
};

pub fn add_cache_check_step(builder: *std.Build) void {
    std.debug.assert(pins.len > 0);
    std.debug.assert(builder.graph.zig_exe.len > 0);

    const run = builder.addRunArtifact(vendor_tool(builder));

    run.addArgs(&.{ "cache-check", builder.graph.zig_exe, repository.path(builder, ".") });
    run.has_side_effects = true;

    const step = builder.step("vendor-cache-check", "Prove a no-op build recompiles no vendor C");

    step.dependOn(&run.step);
}

pub fn add_import_step(builder: *std.Build) void {
    std.debug.assert(pins.len > 0);

    const archives_dir = builder.option(
        []const u8,
        "archives",
        "Directory holding the upstream archives",
    ) orelse ".vendor-archives";
    const step = builder.step(
        "vendor-import",
        "Re-import vendor/ from locally verified upstream archives",
    );
    const importer = vendor_tool(builder);

    std.debug.assert(archives_dir.len > 0);

    for (pins) |pin| {
        const archive_relative = builder.fmt("{s}/{s}", .{ archives_dir, pin.archive });
        const archive = repository.path(builder, archive_relative);
        const run = builder.addRunArtifact(importer);

        run.addArg("import");
        run.addArg(archive);
        run.addArg(repository.path(builder, builder.fmt("vendor/{s}", .{pin.name})));
        run.addArgs(&.{ pin.name, pin.version, pin.upstream });
        run.addArgs(pin.keep);
        run.has_side_effects = true;

        step.dependOn(&run.step);
    }
}

const libwebp_dirs = [_][]const u8{
    "src/dec", "src/demux", "src/dsp", "src/enc", "src/mux", "src/utils", "sharpyuv",
};
const libwebp_files_max: u32 = 512;

/// Only the formats it is asked to read: what is not compiled in cannot be reached by a file.
const stb_impl_c =
    \\#define STBI_ONLY_JPEG
    \\#define STBI_ONLY_PNG
    \\#define STBI_ONLY_BMP
    \\#ifndef __wasi__
    \\#include <stddef.h>
    \\void *publr_image_malloc(size_t size);
    \\void *publr_image_realloc(void *pointer, size_t size);
    \\void publr_image_free(void *pointer);
    \\#define STBI_MALLOC(size) publr_image_malloc(size)
    \\#define STBI_REALLOC(pointer, size) publr_image_realloc(pointer, size)
    \\#define STBI_FREE(pointer) publr_image_free(pointer)
    \\#define STBIR_MALLOC(size, context) ((void)(context), publr_image_malloc(size))
    \\#define STBIR_FREE(pointer, context) ((void)(context), publr_image_free(pointer))
    \\#define STBIW_MALLOC(size) publr_image_malloc(size)
    \\#define STBIW_REALLOC(pointer, size) publr_image_realloc(pointer, size)
    \\#define STBIW_FREE(pointer) publr_image_free(pointer)
    \\#endif
    \\#define STB_IMAGE_IMPLEMENTATION
    \\#define STB_IMAGE_RESIZE_IMPLEMENTATION
    \\#define STB_IMAGE_WRITE_IMPLEMENTATION
    \\#define STBI_NO_STDIO
    \\#define STBI_WRITE_NO_STDIO
    \\#include "stb_image.h"
    \\#include "stb_image_resize2.h"
    \\#include "stb_image_write.h"
    \\
;

pub fn add_library(builder: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Step.Compile {
    std.debug.assert(pins.len > 0);
    std.debug.assert(libwebp_dirs.len > 0);

    const lib = builder.addLibrary(.{
        .name = "publr_vendors",
        .linkage = .static,
        .root_module = builder.createModule(.{
            .target = target,
            .optimize = .fast,
            .link_libc = true,
        }),
    });

    const stb_impl = builder.addWriteFiles().add("stb_impl.c", stb_impl_c);
    const module = lib.root_module;

    module.addIncludePath(builder.path("vendor/stb"));
    module.addCSourceFile(.{
        .file = stb_impl,
        .flags = &.{},
    });
    module.addIncludePath(builder.path("vendor/libwebp"));
    module.addCSourceFiles(.{
        .root = builder.path("vendor/libwebp"),
        .files = libwebp_sources(builder),
        // Copies are made on several threads at once: its tables are set up behind a lock.
        // It starts no thread of its own unless asked.
        .flags = &.{"-DWEBP_USE_THREAD=1"},
    });

    if (reads_avif(target)) {
        @import("vendors/avif.zig").add(builder, module);
    }

    return lib;
}

/// The browser shows an AVIF itself; its build leaves them as they are.
fn reads_avif(target: std.Build.ResolvedTarget) bool {
    std.debug.assert(pins.len > 0);

    return target.result.os.tag != .wasi;
}

pub fn add_image_api(builder: *std.Build, module: *std.Build.Module) void {
    std.debug.assert(module.resolved_target != null);
    std.debug.assert(module.root_source_file != null);

    const target = module.resolved_target.?;
    const text = if (reads_avif(target)) image_api_h ++ avif_api_h else image_api_h;
    const header = builder.addWriteFiles().add("image_api.h", text);
    const api = builder.addTranslateC(.{
        .root_source_file = header,
        .target = target,
        .optimize = module.optimize orelse .debug,
    });

    api.addIncludePath(builder.path("vendor/stb"));
    api.addIncludePath(builder.path("vendor/libwebp"));
    api.addIncludePath(builder.path("vendor/libavif/include"));
    api.addIncludePath(builder.path("vendor/dav1d/include"));
    module.addImport("image_api", api.createModule());
}

const image_api_h =
    \\#include "stb_image.h"
    \\#include "stb_image_resize2.h"
    \\#include "stb_image_write.h"
    \\#include "src/webp/encode.h"
    \\#include "src/webp/decode.h"
    \\#include "src/webp/demux.h"
    \\#include "src/webp/mux.h"
    \\
;

const avif_api_h =
    \\#include "avif/avif.h"
    \\#include "dav1d/dav1d.h"
    \\
;

fn libwebp_sources(builder: *std.Build) []const []const u8 {
    const io = builder.graph.io;
    const root = std.Io.Dir.cwd().openDir(io, repository.path(builder, "vendor/libwebp"), .{}) catch
        @panic("vendor/libwebp missing: run `zig build vendor-import`");

    var files = std.ArrayList([]const u8).empty;

    for (libwebp_dirs) |dir_name| {
        const dir = root.openDir(io, dir_name, .{
            .iterate = true,
        }) catch
            @panic("libwebp dir missing");
        var iterator = dir.iterate();

        while (iterator.next(io) catch @panic("libwebp dir unreadable")) |entry| {
            if (entry.kind != .file) {
                continue;
            }
            if (!std.mem.endsWith(u8, entry.name, ".c")) {
                continue;
            }
            if (files.items.len == libwebp_files_max) {
                @panic("libwebp has too many sources");
            }

            const file = builder.fmt("{s}/{s}", .{ dir_name, entry.name });

            files.append(builder.allocator, file) catch @panic("OOM");
        }
    }

    std.debug.assert(files.items.len > 100);
    std.debug.assert(files.items.len <= libwebp_files_max);
    std.mem.sort([]const u8, files.items, {}, string_less_than);

    return files.items;
}

fn string_less_than(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.order(u8, left, right) == .lt;
}

fn vendor_tool(builder: *std.Build) *std.Build.Step.Compile {
    std.debug.assert(builder.root.sub_path.len == 0);
    std.debug.assert(builder.graph.zig_exe.len > 0);

    return builder.addExecutable(.{
        .name = "vendor",
        .root_module = builder.createModule(.{
            .root_source_file = builder.path("scripts/vendor.zig"),
            .target = builder.graph.host,
            .optimize = .debug,
        }),
    });
}
