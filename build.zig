const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const options = b.addOptions();
    options.addOption([]const u8, "version", @import("build.zig.zon").version);

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addOptions("build_options", options);
    mod.linkSystemLibrary("tree-sitter", .{});

    const c = b.addTranslateC(.{
        .root_source_file = b.path("src/syntax/c.h"),
        .target = target,
        .optimize = optimize,
    });
    c.linkSystemLibrary("tree-sitter", .{});
    mod.addImport("c", c.createModule());

    const exe = b.addExecutable(.{
        .name = "sf",
        .root_module = mod,
    });
    b.installArtifact(exe);
    // Next to the executable, where the runtime lookup finds it.
    b.installDirectory(.{
        .source_dir = b.path("runtime"),
        .install_dir = .prefix,
        .install_subdir = "share/sif/runtime",
    });
    // A symlink into the Nix store, made by `nix develop`; installed on its
    // own because installDirectory does not follow symlinks inside a tree.
    b.installDirectory(.{
        .source_dir = b.path("runtime/grammars"),
        .install_dir = .prefix,
        .install_subdir = "share/sif/runtime/grammars",
    });

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run sf");
    run_step.dependOn(&run_cmd.step);

    const tests = b.addTest(.{ .root_module = mod });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    const gen_step = b.step("gen-unicode", "Regenerate Unicode tables (-Ducd=path)");
    if (b.option([]const u8, "ucd", "Unicode Character Database directory")) |ucd| {
        const gen = b.addExecutable(.{
            .name = "gen_unicode",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/gen_unicode.zig"),
                .target = b.graph.host,
                .imports = &.{.{
                    .name = "unicode_props",
                    .module = b.createModule(.{ .root_source_file = b.path("src/buffer/unicode_props.zig") }),
                }},
            }),
        });
        const update = b.addUpdateSourceFiles();
        for ([_][2][]const u8{
            .{ "tables", "src/buffer/unicode_tables.zig" },
            .{ "tests", "src/buffer/grapheme_test_data.zig" },
            .{ "case", "src/buffer/case_tables.zig" },
        }) |job| {
            const run = b.addRunArtifact(gen);
            run.addArgs(&.{ ucd, job[0] });
            update.addCopyFileToSource(run.captureStdOut(.{}), job[1]);
        }
        gen_step.dependOn(&update.step);
    }
}
