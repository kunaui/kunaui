const std = @import("std");

// Windows 的长路径缓冲区可占近 100 KiB，主线程与测试保留相同栈空间。
const windows_stack_size = 16 * 1024 * 1024;

pub fn build(b: *std.Build) !void {
    var query = b.standardTargetOptionsQueryOnly(.{});
    const host = b.graph.host.result;
    if ((query.os_tag orelse host.os.tag) == .windows and query.abi == null) query.abi = .msvc;
    const target = b.resolveTargetQuery(query);
    const optimize = b.standardOptimizeOption(.{});
    const portable = b.option(bool, "portable", "Use portable text and CPU rendering") orelse false;
    const filters = b.option([]const []const u8, "test-filter", "Run only the tests whose names contain this") orelse &.{};

    const nanoui_pkg = @import("nanoui");
    const os = target.result.os.tag;
    const is_wasi = os == .wasi;
    const nanoui_dep = b.dependency("nanoui", .{
        .target = target,
        .optimize = optimize,
        .portable = if (is_wasi) true else portable,
    });
    const nanoui = nanoui_dep.module("nanoui");
    if (os == .linux and !target.result.abi.isAndroid()) try patchGtkScroll(b, nanoui_dep, nanoui);
    // portable 的 CPU 渲染器也会读回应用传入的 MTLTexture。
    if (os == .macos) try patchMetalReadback(b, nanoui_dep, nanoui);
    const kuna_root: std.Build.LazyPath = if (b.option([]const u8, "kuna-root", "Override bundled Kuna sources (absolute path)")) |path|
        .{ .cwd_relative = path }
    else
        b.path("kuna");
    const example = b.createModule(.{ .root_source_file = kuna_root.path(b, "tests/fixtures/field-offset-pointers/fields_x86_64.so") });

    const root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .single_threaded = if (is_wasi) true else null,
        .imports = &.{ .{ .name = "nanoui", .module = nanoui }, .{ .name = "example", .module = example } },
    });

    if (os == .ios) {
        const exe = b.addExecutable(.{ .name = "kunaui", .root_module = root_module });
        const opts: nanoui_pkg.ios.Options = .{ .name = "Kunaui", .id = "dev.nanoui.kunaui" };
        const bundle = nanoui_pkg.ios.app(b, exe, opts);
        b.getInstallStep().dependOn(&b.addInstallDirectory(.{
            .source_dir = bundle,
            .install_dir = .prefix,
            .install_subdir = "ios/Kunaui.app",
        }).step);
        const step = b.step("run", "Run Kunaui in the booted iOS Simulator");
        if (target.result.abi == .simulator) {
            const run = nanoui_pkg.ios.runInSimulator(b, bundle, opts, nanoui_dep.path("."));
            run.addPassthruArgs();
            step.dependOn(&run.step);
        } else {
            step.dependOn(&b.addFail("install on a device from Xcode or with `xcrun devicectl`").step);
        }
        return;
    }

    if (target.result.abi.isAndroid()) {
        const lib = nanoui_pkg.android.library(b, .{
            .name = "kunaui",
            .root_module = root_module,
            .nanoui = nanoui,
        });
        const opts: nanoui_pkg.android.Options = .{ .name = "Kunaui", .id = "dev.nanoui.kunaui" };
        const apk = nanoui_pkg.android.apk(b, lib, opts);
        b.getInstallStep().dependOn(&b.addInstallFileWithDir(apk, .prefix, "android/Kunaui.apk").step);
        const run = nanoui_pkg.android.runOnDevice(b, apk, opts, nanoui_dep.path("."));
        run.addPassthruArgs();
        b.step("run", "Run Kunaui on the Android device adb sees").dependOn(&run.step);
        return;
    }

    const exe = b.addExecutable(.{
        .name = "kunaui",
        .root_module = root_module,
        .win32_manifest = if (os == .windows) b.path("build-support/windows.manifest") else null,
        .linkage = if (os == .windows) .dynamic else null,
    });
    if (is_wasi) {
        b.getInstallStep().dependOn(nanoui_pkg.web.install(b, exe, nanoui_dep.path(".")));
        return;
    }

    const mac_slice = os == .macos and (target.result.cpu.arch == .aarch64 or target.result.cpu.arch == .x86_64);
    if (os != host.os.tag or (!mac_slice and target.result.cpu.arch != host.cpu.arch))
        return unavailable(b, "Build Kunaui on the target OS. Only macOS supports building for another CPU architecture.");
    if (os == .windows and target.result.abi != .msvc)
        return unavailable(b, "Windows requires the MSVC ABI. Use zig build without -Dtarget or select windows-msvc.");
    const windows = if (os == .windows) windowsLibraries(b, target.result.cpu.arch) orelse
        return unavailable(b, "Install curl and sqlite3 with vcpkg (x64-windows-static-md or arm64-windows-static-md). Set VCPKG_ROOT or -Dwindows-deps=<absolute triplet directory>.") else null;
    const sdk = if (os == .macos) macSdk(b, &target.result) orelse
        return unavailable(b, "Install the macOS SDK and Xcode Command Line Tools with xcode-select --install.") else null;

    // 应用和离屏测试共用 libcurl 的 C ABI，避免翻译 Windows SDK 头文件。
    const curl = b.createModule(.{
        .root_source_file = b.path("src/curl.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    if (windows) |libs| {
        curl.addObjectFile(libs.root.path(b, "lib/libcurl.lib"));
        curl.addObjectFile(libs.root.path(b, "lib/sqlite3.lib"));
        curl.addObjectFile(libs.zlib);
        for ([_][]const u8{ "ws2_32", "iphlpapi", "advapi32", "bcrypt", "crypt32", "secur32", "normaliz" }) |lib|
            curl.linkSystemLibrary(lib, .{ .use_pkg_config = .no });
        // 保留 C 运行时的 main 入口，GUI 启动时不创建控制台。
        exe.subsystem = .windows;
        exe.stack_size = windows_stack_size;
        exe.entry = .{ .symbol_name = "mainCRTStartup" };
        root_module.addWin32ResourceFile(.{
            .file = b.addWriteFiles().add("kunaui.rc", "1 ICON \"kunaui.ico\"\n"),
            .include_paths = &.{b.path("src/icons")},
        });
    } else if (sdk) |root| {
        curl.addLibraryPath(root.path(b, "usr/lib"));
        curl.linkSystemLibrary("curl", .{ .use_pkg_config = .no });
        curl.linkSystemLibrary("sqlite3", .{ .use_pkg_config = .no });
    } else {
        curl.linkSystemLibrary("curl", .{});
        curl.linkSystemLibrary("sqlite3", .{});
    }
    root_module.addImport("curl", curl);
    linkEngine(b, exe, kuna_root.path(b, "decompiler"));
    installDesktop(b, exe);
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run Kunaui (opens its window)").dependOn(&run.step);

    // 离屏测试。
    const options = b.addOptions();
    options.addOptionPathUntracked("root", kuna_root);
    options.addOptionPath("worker", exe.getEmittedBin());
    const config = options.createModule();
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "nanoui", .module = nanoui }, .{ .name = "example", .module = example }, .{ .name = "config", .module = config } },
        }),
        .filters = filters,
    });
    if (os == .windows) {
        tests.linkage = .dynamic;
        tests.stack_size = windows_stack_size;
    }
    tests.root_module.addImport("curl", curl);
    b.step("test", "Run the tests").dependOn(&b.addRunArtifact(tests).step);
}

fn unavailable(b: *std.Build, message: []const u8) void {
    const fail = b.addFail(message);
    b.getInstallStep().dependOn(&fail.step);
    b.step("run", "Run Kunaui").dependOn(&fail.step);
    b.step("test", "Run the tests").dependOn(&fail.step);
}

const WindowsLibraries = struct { root: std.Build.LazyPath, zlib: std.Build.LazyPath };

fn windowsLibraries(b: *std.Build, arch: std.Target.Cpu.Arch) ?WindowsLibraries {
    const triplet = switch (arch) {
        .x86_64 => "x64-windows-static-md",
        .aarch64 => "arm64-windows-static-md",
        else => return null,
    };
    // vcpkg 目录及已安装的库可以在两次构建之间变化。
    b.graph.poisonCache();
    const path = b.option([]const u8, "windows-deps", "Absolute vcpkg installed/<arch>-windows-static-md directory") orelse blk: {
        const vcpkg = b.graph.environ_map.get("VCPKG_ROOT") orelse
            std.Io.Dir.path.dirname(b.findProgram(.{ .names = &.{"vcpkg"} }) orelse return null) orelse return null;
        break :blk b.pathJoin(&.{ vcpkg, "installed", triplet });
    };
    if (!std.Io.Dir.path.isAbsolute(path)) return null;
    const dir = std.Io.Dir.openDirAbsolute(b.graph.io, path, .{}) catch return null;
    defer dir.close(b.graph.io);
    for ([_][]const u8{ "lib/libcurl.lib", "lib/sqlite3.lib" }) |file|
        dir.access(b.graph.io, file, .{}) catch return null;
    const root: std.Build.LazyPath = .{ .cwd_relative = path };
    for ([_][]const u8{ "lib/zs.lib", "lib/libzs.lib", "lib/zlib.lib", "lib/zlibstatic.lib" }) |file| {
        dir.access(b.graph.io, file, .{}) catch continue;
        return .{ .root = root, .zlib = root.path(b, file) };
    }
    return null;
}

fn macSdk(b: *std.Build, target: *const std.Target) ?std.Build.LazyPath {
    b.graph.poisonCache();
    const darwin = std.zig.system.darwin;
    if (!darwin.isSdkInstalled(b.allocator, b.graph.io)) return null;
    return .{ .cwd_relative = darwin.getSdk(b.allocator, b.graph.io, target) orelse return null };
}

fn rustTriple(target: *const std.Target) ?[]const u8 {
    return switch (target.os.tag) {
        .windows => if (target.cpu.arch == .aarch64) "aarch64-pc-windows-msvc" else "x86_64-pc-windows-msvc",
        .macos => if (target.cpu.arch == .aarch64) "aarch64-apple-darwin" else "x86_64-apple-darwin",
        else => null,
    };
}

fn cargoRelease(b: *std.Build, command: *std.Build.Step.Run, target: *const std.Target) []const u8 {
    const triple = rustTriple(target) orelse return "target/release";
    command.addArgs(&.{ "--target", triple });
    return b.pathJoin(&.{ "target", triple, "release" });
}

fn linkEngine(b: *std.Build, exe: *std.Build.Step.Compile, dir: std.Build.LazyPath) void {
    const target = exe.rootModuleTarget();
    const os = target.os.tag;
    const cargo = b.findProgramLazy(.{ .names = &.{"cargo"} });
    const compiler = b.addRunFile(cargo);
    const engine = b.addRunFile(cargo);
    for ([_]*std.Build.Step.Run{ compiler, engine }) |command| {
        command.setCwd(dir);
        command.addArgs(&.{ "build", "--release", "--locked" });
        command.setEnvironmentVariable("CARGO_PROFILE_RELEASE_LTO", "false");
        command.setEnvironmentVariable("CARGO_TARGET_DIR", "target");
    }
    // slacomp 在构建机上运行，只有静态库跟随应用的目标架构。
    const host_release = cargoRelease(b, compiler, &b.graph.host.result);
    const release = cargoRelease(b, engine, &target);
    compiler.addArgs(&.{ "-p", "kuna-slacomp", "--bin", "slacomp" });
    engine.addArgs(&.{ "-p", "kuna-cli", "--lib", "--features", "embed-specs" });

    // 先生成规格，再让 Cargo 收集并嵌入它们。
    const specs = b.addRunArtifact(b.addExecutable(.{
        .name = "kunaui-specs",
        .root_module = b.createModule(.{
            .root_source_file = b.path("build-support/specs.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSmall,
        }),
    }));
    specs.setCwd(dir);
    specs.addArg(b.pathJoin(&.{ host_release, if (os == .windows) "slacomp.exe" else "slacomp" }));
    specs.step.dependOn(&compiler.step);
    engine.step.dependOn(&specs.step);
    exe.step.dependOn(&engine.step);
    // MSVC 下 kuna_worker.lib 已包含 Rust compiler_builtins，重复链接 Zig compiler_rt 会产生同名 COFF 符号。
    if (os == .windows) exe.bundle_compiler_rt = false;
    const archive = if (os == .windows) "kuna_worker.lib" else "libkuna_worker.a";
    exe.root_module.addObjectFile(dir.path(b, b.pathJoin(&.{ release, archive })));
    switch (os) {
        .windows => for ([_][]const u8{ "kernel32", "ntdll", "userenv", "dbghelp" }) |lib|
            exe.root_module.linkSystemLibrary(lib, .{ .use_pkg_config = .no }),
        .macos => exe.root_module.linkSystemLibrary("iconv", .{ .use_pkg_config = .no }),
        .linux => exe.root_module.linkSystemLibrary("gcc_s", .{}),
        else => {},
    }
}

fn installDesktop(b: *std.Build, exe: *std.Build.Step.Compile) void {
    const os = exe.rootModuleTarget().os.tag;
    const contents = "Kunaui.app/Contents/";
    b.installArtifact(exe);
    inline for (.{ "kunaui.agent.js", "install.sh", "install.ps1" }) |file| {
        b.installFile("plugins/" ++ file, "share/kunaui/plugins/" ++ file);
        if (os == .macos) b.installFile("plugins/" ++ file, contents ++ "Resources/plugins/" ++ file);
    }
    b.installFile("LICENSE.txt", "share/kunaui/licenses/LICENSE.txt");
    b.installFile("kuna/LICENSE", "share/kunaui/licenses/kuna-LICENSE");
    b.installFile("kuna/NOTICE", "share/kunaui/licenses/kuna-NOTICE");
    if (os == .macos) {
        b.installFile("LICENSE.txt", contents ++ "Resources/licenses/LICENSE.txt");
        b.installFile("kuna/LICENSE", contents ++ "Resources/licenses/kuna-LICENSE");
        b.installFile("kuna/NOTICE", contents ++ "Resources/licenses/kuna-NOTICE");
    }
    if (os == .linux) {
        b.installFile("src/icons/kunaui.desktop", "share/applications/kunaui.desktop");
        b.installFile("src/icons/kunaui.svg", "share/icons/hicolor/scalable/apps/kunaui.svg");
        b.installFile("src/icons/kunaui.png", "share/icons/hicolor/256x256/apps/kunaui.png");
    } else if (os == .macos) {
        const version = @import("build.zig.zon").version;
        const plist = b.addWriteFiles().add("Info.plist", b.fmt(@embedFile("build-support/Info.plist.in"), .{ version, version }));
        const install = b.getInstallStep();
        install.dependOn(&b.addInstallArtifact(exe, .{ .dest_dir = .{ .override = .{ .custom = contents ++ "MacOS" } } }).step);
        install.dependOn(&b.addInstallFile(plist, contents ++ "Info.plist").step);
        b.installFile("src/icons/kunaui.icns", contents ++ "Resources/kunaui.icns");
    }
}

// nanoui 0.16 强制使用 Intel 和 AMD GPU 不支持的 shared 纹理。
// 让 Metal 选择默认存储模式，托管纹理读回前先同步到 CPU。
fn patchMetalReadback(b: *std.Build, dep: *std.Build.Dependency, module: *std.Build.Module) !void {
    const shared =
        \\        objc.msg(void, desc, "setStorageMode:", .{@as(objc.NSUInteger, 0)});
    ;
    const offscreen =
        \\    objc.msg(void, desc, "setStorageMode:", .{@as(objc.NSUInteger, 0)}); // shared
        \\    const texture = objc.msg(objc.Object, self.device, "newTextureWithDescriptor:", .{desc});
    ;
    const allocate =
        \\    const texture = objc.msg(?objc.Object, self.device, "newTextureWithDescriptor:", .{desc}) orelse return error.MetalTextureCreationFailed;
    ;
    const encode =
        \\    const cmd = self.encode(texture, buffer, instances, atlas, size, clear, &held);
    ;
    const sync =
        \\    if (objc.msg(objc.NSUInteger, texture, "storageMode", .{}) == 1) { // MTLStorageModeManaged
        \\        const blit = objc.msg(objc.Object, cmd, "blitCommandEncoder", .{});
        \\        objc.msg(void, blit, "synchronizeResource:", .{texture});
        \\        objc.msg(void, blit, "endEncoding", .{});
        \\    }
    ;
    // 复用 readBack 的 blit 编码器，在复制完成后同步目标纹理。
    const copy =
        \\        objc.msg(void, blit, "copyFromTexture:toTexture:", .{ tex, staging.? });
    ;
    const sync_staging =
        \\        if (objc.msg(objc.NSUInteger, staging.?, "storageMode", .{}) == 1)
        \\            objc.msg(void, blit, "synchronizeResource:", .{staging.?});
    ;
    const patches = .{
        .{ "metal_offscreen.zig", .{
            .{ offscreen, allocate, 2 },
            .{ encode, encode ++ "\n" ++ sync, 2 },
        } },
        .{ "metal_app.zig", .{
            .{ shared ++ "\n", "", 1 },
            .{ copy, copy ++ "\n" ++ sync_staging, 1 },
        } },
        .{ "metal_texture.zig", .{.{ shared ++ "\n", "", 1 }} },
    };
    const files = b.addWriteFiles();
    const io = b.graph.io;
    const dir = try dep.builder.root.openDir(io, "src/ui", .{});
    defer dir.close(io);
    var excluded: [patches.len][]const u8 = undefined;
    inline for (patches, 0..) |patch, i| {
        excluded[i] = "ui/" ++ patch[0];
        const path = "src/ui/" ++ patch[0];
        b.dependOnFileContents(dep.path(path));
        var source = try dir.readFileAlloc(io, patch[0], b.allocator, .unlimited);
        inline for (patch[1]) |replacement| {
            const before, const after, const expected = replacement;
            const count = std.mem.count(u8, source, before);
            if (count != expected) {
                std.debug.print("{s}: expected {d} matches, found {d} for `{s}`\n", .{ path, expected, count, before });
                return error.NanouiMetalReadbackChanged;
            }
            source = try std.mem.replaceOwned(u8, b.allocator, source, before, after);
        }
        _ = files.add(path, source);
    }
    const src = files.addCopyDirectory(dep.path("src"), "src", .{ .exclude_extensions = &excluded });
    module.root_source_file = src.path(b, "nanoui.zig");
    // 应用通过静态运行库截图，ui.Tester 则直接使用 nanoui 模块。
    for (module.link_objects.items) |obj| {
        if (obj == .other_step and std.mem.eql(u8, obj.other_step.name, "nanoui-rt")) {
            obj.other_step.root_module.root_source_file = src.path(b, "rt.zig");
            return;
        }
    }
    return error.NanouiRuntimeMissing;
}

// nanoui 0.16 的 GTK 回调丢弃横向增量。仅在构建缓存里替换这两个回调。
fn patchGtkScroll(b: *std.Build, dep: *std.Build.Dependency, module: *std.Build.Module) !void {
    const files = b.addWriteFiles();
    const src = files.addCopyDirectory(dep.path("src"), "src", .{
        .exclude_extensions = &.{ "linux/surface.zig", "linux/surface_gtk4.zig" },
    });
    _ = files.addCopyFile(b.path("src/scroll_input.zig"), "src/linux/scroll_input.zig");
    const io = b.graph.io;
    const dir = try dep.builder.root.openDir(io, "src/linux", .{});
    defer dir.close(io);
    inline for (.{
        .{
            "surface.zig", "fn onActive(",
            \\fn onScroll(_: *gtk.Widget, e: *gtk.Event, data: ?*anyopaque) callconv(.c) c_int {
            \\    const s = of(data);
            \\    _ = s.setMouse(e);
            \\    var dx: f64 = 0;
            \\    var dy: f64 = 0;
            \\    if (gtk.v3.gdk_event_get_scroll_deltas(e, &dx, &dy) != 0) {
            \\        @import("scroll_input.zig").smooth(s, dx, dy);
            \\    } else {
            \\        var dir: c_int = 0;
            \\        if (gtk.v3.gdk_event_get_scroll_direction(e, &dir) != 0)
            \\            @import("scroll_input.zig").discrete(s, dir);
            \\    }
            \\    return 1;
            \\}
        },
        .{
            "surface_gtk4.zig", "fn onKey(",
            \\fn onScroll(controller: *anyopaque, dx: f64, dy: f64, data: ?*anyopaque) callconv(.c) c_int {
            \\    const s = of(data);
            \\    const mouse = s.ctx.input.mouse;
            \\    at(s, controller, mouse.x, mouse.y);
            \\    @import("scroll_input.zig").smooth(s, dx, dy);
            \\    return 1;
            \\}
        },
    }) |patch| {
        const path = "src/linux/" ++ patch[0];
        b.dependOnFileContents(dep.path(path));
        const source = try dir.readFileAlloc(io, patch[0], b.allocator, .unlimited);
        const start = std.mem.indexOf(u8, source, "fn onScroll(") orelse return error.NanouiScrollCallbackMissing;
        const end = std.mem.indexOfPos(u8, source, start, patch[1]) orelse return error.NanouiScrollCallbackChanged;
        _ = files.add(path, b.fmt("{s}{s}\n\n{s}", .{ source[0..start], patch[2], source[end..] }));
    }
    module.root_source_file = src.path(b, "nanoui.zig");
}
