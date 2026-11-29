const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const httpz = b.dependency("httpz", .{ .target = target, .optimize = optimize });

    const exe = b.addExecutable(.{
        .name = "dvbzig",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    exe.root_module.addImport("httpz", httpz.module("httpz"));
    exe.root_module.linkSystemLibrary("sqlite3", .{});
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    const run_step = b.step("run", "Run DVBZig");
    run_step.dependOn(&run.step);

    const test_step = b.step("test", "Run unit tests");

    // `src/schema.sql` is the copy the binary embeds and `db/schema.sql` is the
    // one people read; @embedFile cannot reach outside the source package root,
    // so the file exists twice. Nothing stops the two from drifting apart
    // except this check, and a drifted schema is invisible until a query fails
    // against a database built from the wrong copy.
    const schema_lockstep = b.addSystemCommand(&.{ "cmp", "--" });
    schema_lockstep.addFileArg(b.path("src/schema.sql"));
    schema_lockstep.addFileArg(b.path("db/schema.sql"));
    schema_lockstep.setName("cmp schema copies");
    test_step.dependOn(&schema_lockstep.step);

    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    unit_tests.root_module.addImport("httpz", httpz.module("httpz"));
    unit_tests.root_module.linkSystemLibrary("sqlite3", .{});
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);

    // ---- browser decoder (src/wasm) ----
    // The /tv/ web app plays MPEG-TS in a plain browser with this freestanding
    // WebAssembly decoder; the server never transcodes or remuxes. It is built
    // into web/tv/public so Vite serves it in development and copies it into
    // the bundle. Always optimised: a Debug decoder cannot keep up with live TV.
    const wasm_optimize = b.option(std.builtin.OptimizeMode, "wasm-optimize", "Optimisation for the browser decoder (default ReleaseFast)") orelse .ReleaseFast;
    const wasm = b.addExecutable(.{
        .name = "dvbzig-decoder",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wasm/main.zig"),
            .target = b.resolveTargetQuery(.{
                .cpu_arch = .wasm32,
                .os_tag = .freestanding,
                .cpu_features_add = std.Target.wasm.featureSet(&.{ .simd128, .bulk_memory }),
            }),
            .optimize = wasm_optimize,
            .strip = true,
        }),
    });
    wasm.entry = .disabled;
    wasm.rdynamic = true;
    const wasm_update = b.addUpdateSourceFiles();
    wasm_update.addCopyFileToSource(wasm.getEmittedBin(), "web/tv/public/dvbzig-decoder.wasm");
    const wasm_step = b.step("wasm", "Build the browser decoder into web/tv/public");
    wasm_step.dependOn(&wasm_update.step);

    const decoder_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wasm/player.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(decoder_tests).step);

    const check = b.addExecutable(.{
        .name = "decoder-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wasm/check.zig"),
            .target = target,
            .optimize = .ReleaseFast,
        }),
    });
    const check_run = b.addRunArtifact(check);
    if (b.args) |args| check_run.addArgs(args);
    const check_step = b.step("decoder-check", "Decode a TS file natively with the browser decoder");
    check_step.dependOn(&check_run.step);
}
