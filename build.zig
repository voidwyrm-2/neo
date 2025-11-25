const std = @import("std");

fn addProjectZon(b: *std.Build, root: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) void {
    const build_zig_zon = b.createModule(.{
        .root_source_file = b.path("build.zig.zon"),
        .target = target,
        .optimize = optimize,
    });

    root.addImport("build.zig.zon", build_zig_zon);
}

const appname = "zeo";

const dependencies = [_][]const u8{};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});

    const optimize = b.standardOptimizeOption(.{});

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });

    addProjectZon(b, exe_mod, target, optimize);

    const exe = b.addExecutable(.{
        .name = appname,
        .root_module = exe_mod,
    });

    for (dependencies) |d| {
        const dep = b.dependency(d, .{});
        exe.root_module.addImport(d, dep.module(d));
    }

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());

    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);
}
