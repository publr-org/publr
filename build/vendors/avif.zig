//! The AV1 decoder (dav1d) and the AVIF reader over it (libavif), compiled as C alone: no
//! assembly, one thread, reading only.

const std = @import("std");

const dav1d = "vendor/dav1d";
const libavif = "vendor/libavif";

/// Compiled once.
const dav1d_sources = [_][]const u8{
    "cdf.c",            "cpu.c",     "ctx.c",         "data.c",   "decode.c",
    "dequant_tables.c", "getbits.c", "intra_edge.c",  "itx_1d.c", "lf_mask.c",
    "lib.c",            "log.c",     "mem.c",         "msac.c",   "obu.c",
    "pal.c",            "picture.c", "qm.c",          "ref.c",    "refmvs.c",
    "scan.c",           "tables.c",  "thread_task.c", "warpmv.c", "wedge.c",
};

/// Compiled once for 8-bit pictures and once for deeper ones.
const dav1d_sources_by_depth = [_][]const u8{
    "cdef_apply_tmpl.c",      "cdef_tmpl.c",          "fg_apply_tmpl.c",
    "filmgrain_tmpl.c",       "ipred_prepare_tmpl.c", "ipred_tmpl.c",
    "itx_tmpl.c",             "lf_apply_tmpl.c",      "loopfilter_tmpl.c",
    "looprestoration_tmpl.c", "lr_apply_tmpl.c",      "mc_tmpl.c",
    "recon_tmpl.c",
};

const libavif_sources = [_][]const u8{
    "src/alpha.c",                                  "src/avif.c",
    "src/codec_dav1d.c",                            "src/colr.c",
    "src/colrconvert.c",                            "src/diag.c",
    "src/exif.c",                                   "src/gainmap.c",
    "src/io.c",                                     "src/mem.c",
    "src/obu.c",                                    "src/properties.c",
    "src/rawdata.c",                                "src/read.c",
    "src/reformat.c",                               "src/reformat_libsharpyuv.c",
    "src/reformat_libyuv.c",                        "src/sampletransform.c",
    "src/scale.c",                                  "src/stream.c",
    "src/utils.c",                                  "src/write.c",
    "third_party/libyuv/source/planar_functions.c", "third_party/libyuv/source/row_common.c",
    "third_party/libyuv/source/scale.c",            "third_party/libyuv/source/scale_any.c",
    "third_party/libyuv/source/scale_common.c",
};

/// What dav1d's own build would find out: a 64-bit little-endian Unix, and no assembly.
const config_h =
    \\#define ARCH_AARCH64 0
    \\#define ARCH_ARM 0
    \\#define ARCH_LOONGARCH 0
    \\#define ARCH_LOONGARCH32 0
    \\#define ARCH_LOONGARCH64 0
    \\#define ARCH_PPC64LE 0
    \\#define ARCH_RISCV 0
    \\#define ARCH_RV32 0
    \\#define ARCH_RV64 0
    \\#define ARCH_X86 0
    \\#define ARCH_X86_32 0
    \\#define ARCH_X86_64 0
    \\#define CONFIG_16BPC 1
    \\#define CONFIG_8BPC 1
    \\#define CONFIG_LOG 0
    \\#define ENDIANNESS_BIG 0
    \\#define HAVE_ALIGNED_ALLOC 0
    \\#define HAVE_ASM 0
    \\#define HAVE_C11_GENERIC 1
    \\#define HAVE_CLOCK_GETTIME 1
    \\#define HAVE_DLSYM 0
    \\#define HAVE_ELF_AUX_INFO 0
    \\#define HAVE_GETAUXVAL 0
    \\#define HAVE_IO_H 0
    \\#define HAVE_MEMALIGN 0
    \\#define HAVE_POSIX_MEMALIGN 1
    \\#define HAVE_PTHREAD_GETAFFINITY_NP 0
    \\#define HAVE_PTHREAD_NP_H 0
    \\#define HAVE_PTHREAD_SETAFFINITY_NP 0
    \\#define HAVE_PTHREAD_SETNAME_NP 0
    \\#define HAVE_PTHREAD_SET_NAME_NP 0
    \\#define HAVE_SYS_TYPES_H 1
    \\#define HAVE_UNISTD_H 1
    \\#define TRIM_DSP_FUNCTIONS 0
    \\
;

const version_h =
    \\#define DAV1D_VERSION "1.6.0"
    \\
;

pub fn add(builder: *std.Build, module: *std.Build.Module) void {
    const target = module.resolved_target.?.result;

    std.debug.assert(target.ptrBitWidth() == 64);
    std.debug.assert(target.cpu.arch.endian() == .little);

    const generated = builder.addWriteFiles();

    _ = generated.add("config.h", config_h);
    _ = generated.add("vcs_version.h", version_h);

    module.addIncludePath(generated.getDirectory());
    module.addIncludePath(builder.path(dav1d));
    module.addIncludePath(builder.path(dav1d ++ "/include"));
    module.addIncludePath(builder.path(libavif ++ "/include"));
    module.addIncludePath(builder.path(libavif ++ "/third_party/libyuv/include"));

    const language = [_][]const u8{ "-std=c11", "-D_GNU_SOURCE" };

    module.addCSourceFiles(.{
        .root = builder.path(dav1d ++ "/src"),
        .files = &dav1d_sources,
        .flags = &language,
    });

    inline for (.{ "8", "16" }) |depth| {
        module.addCSourceFiles(.{
            .root = builder.path(dav1d ++ "/src"),
            .files = &dav1d_sources_by_depth,
            .flags = &(language ++ [_][]const u8{"-DBITDEPTH=" ++ depth}),
        });
    }

    module.addCSourceFiles(.{
        .root = builder.path(libavif),
        .files = &libavif_sources,
        .flags = &(language ++ [_][]const u8{
            "-DAVIF_CODEC_DAV1D=1",
            // `src/lib/image/avif/work.zig` opens the decoder, with a limit on its work.
            "-Ddav1d_open=publr_dav1d_open",
        }),
    });
}
