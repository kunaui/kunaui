const std = @import("std");
const meta = @import("il2cpp_metadata.zig");
const loader = @import("il2cpp_load.zig");

test "IL2CPP 解析在开始阶段响应取消" {
    var cancel = std.atomic.Value(bool).init(true);
    var progress = std.atomic.Value(u8).init(0);
    var bytes: [8]u8 = undefined;
    @memset(&bytes, 0);
    try std.testing.expectError(error.Cancelled, meta.parseCancelable(std.testing.allocator, &bytes, &cancel, &progress));
    try std.testing.expectEqual(@as(u8, 0), progress.load(.acquire));
}

test "IL2CPP 加载任务取消后释放 Future" {
    var job = try loader.Job.start(std.testing.allocator, std.testing.io, "__kunaui_missing_global_metadata__.dat");
    job.cancel();
    job.destroy();
}

test "IL2CPP 失败任务可销毁并重新创建" {
    var first = try loader.Job.start(std.testing.allocator, std.testing.io, "__kunaui_missing_global_metadata__.dat");
    try std.testing.expectError(error.FileNotFound, first.finish());
    var second = try loader.Job.start(std.testing.allocator, std.testing.io, "__kunaui_missing_global_metadata__.dat");
    try std.testing.expectError(error.FileNotFound, second.finish());
}

test "IL2CPP 联合比较取消后释放已被工作区替换的原生快照" {
    const kuna = @import("kuna.zig");
    const a = std.testing.allocator;
    const page = try kuna.Snapshot.restore(a, .{ .path = "cached.dll", .kind = .object },
        \\{"format":"Pe","arch":"X86_64","sections":[],"symbols":[],"imports":[],"exports":[]}
    );
    const data: meta.Metadata = .{ .version = 39, .methods = &.{}, .fields = &.{}, .classes = &.{}, .images = &.{}, .literals = &.{} };
    const job = try loader.Job.launch(a, std.testing.io, "__kunaui_missing__.dat", data, .{ .cached = page, .current = page.request.path, .other = "new.dll" });
    page.destroy();
    job.cancel();
    try std.testing.expectError(error.Cancelled, job.finishComparison());
}
