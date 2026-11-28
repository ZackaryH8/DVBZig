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
}
