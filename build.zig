const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const ghostty = b.dependency("ghostty", .{
        .target = target,
        .optimize = optimize,
        .@"emit-lib-vt" = true,
        .@"emit-xcframework" = false,
        .@"emit-macos-app" = false,
    });
    const vt = ghostty.module("ghostty-vt");
    // Local builds carry the git revision, e.g. 0.0.0-dev.3af1a9f (or
    // 3af1a9f-dirty with uncommitted changes); pass -Dversion=1.2.3 for a release.
    const version = b.option([]const u8, "version", "Version to report") orelse
        b.fmt("{s}-dev.{s}", .{ @import("build.zig.zon").version, gitRev(b) });

    const exe_opts = b.addOptions();
    exe_opts.addOption([]const u8, "version", version);

    const exe = b.addExecutable(.{
        .name = "den",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "ghostty-vt", .module = vt },
                .{ .name = "build_options", .module = exe_opts.createModule() },
            },
        }),
    });
    b.installArtifact(exe);

    // Tests get the built binary's path so the end-to-end test can drive it.
    const opts = b.addOptions();
    opts.addOption([]const u8, "version", version);
    opts.addOptionPath("den_bin", exe.getEmittedBin());
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "ghostty-vt", .module = vt },
            .{ .name = "build_options", .module = opts.createModule() },
        },
    }) });
    b.step("test", "Run tests").dependOn(&b.addRunArtifact(tests).step);
}

/// The short git revision, or "unknown" outside a git checkout.
fn gitRev(b: *std.Build) []const u8 {
    var code: u8 = undefined;
    const out = b.runAllowFail(&.{ "git", "describe", "--always", "--dirty", "--exclude=*" }, &code, .ignore) catch return "unknown";
    return std.mem.trim(u8, out, "\n");
}
