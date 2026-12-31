const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
const win = std.os.windows;
const pipe = @import("mcp_windows.zig");
const security = @import("mcp_windows_security.zig");
const expect = std.testing.expect;
const expectError = std.testing.expectError;
const equal = std.testing.expectEqualStrings;

fn label(buf: *[40]u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "Pipe-{d}", .{std.Thread.getCurrentId()});
}

test "MCP 命名管道 · 双向验证用户、拒绝重名与并发客户端、区分名称大小写" {
    if (!windows) return error.SkipZigTest;
    var buf: [40]u8 = undefined;
    const name = try label(&buf);
    try expectError(error.ChannelUnavailable, pipe.relay(name));
    const server = try pipe.listen(name);
    defer win.CloseHandle(server);
    try security.expectUserOnly(server);
    try expectError(error.ChannelInUse, pipe.listen(name));
    var lower: [40]u8 = undefined;
    const other = try pipe.listen(std.ascii.lowerString(&lower, name));
    defer win.CloseHandle(other);
    try expect(!pipe.accept(server));
    const client = try pipe.connect(name, false);
    defer win.CloseHandle(client);
    try expect(pipe.accept(server));
    try expectError(error.ChannelUnavailable, pipe.connect(name, false));
    // S-1-0-0 是合法 SID，不可能是当前用户。两个方向都必须拒绝它。
    var null_sid: [12]u8 align(4) = .{ 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try expectError(error.PermissionDenied, security.verify(server, .client, &null_sid));
    try expectError(error.PermissionDenied, security.verify(client, .server, &null_sid));
}

test "MCP 命名管道 · 空读与慢客户端不阻塞，断开后原名可重连" {
    if (!windows) return error.SkipZigTest;
    var buf: [40]u8 = undefined;
    const name = try label(&buf);
    const server = try pipe.listen(name);
    defer win.CloseHandle(server);
    for (0..2) |_| {
        {
            const client = try pipe.connect(name, false);
            defer win.CloseHandle(client);
            try expect(pipe.accept(server));
            var data: [64]u8 = undefined;
            try expectError(error.WouldBlock, pipe.read(server, &data));
            const request = "{\"method\":\"ping\"}\n";
            try expect(try pipe.write(client, request) == request.len);
            try equal(request, data[0..try pipe.read(server, &data)]);
            const block: [65536]u8 = @splat('a');
            try expect(try pipe.write(server, &block) > 0);
            // 内核可以将申请的配额向上取整，最终必须能读到背压信号。
            for (0..16) |_| {
                _ = pipe.write(server, &block) catch |err| switch (err) {
                    error.WouldBlock => break,
                    else => return err,
                };
            } else return error.NoBackpressure;
        }
        var data: [1]u8 = undefined;
        try expectError(error.Closed, pipe.read(server, &data));
        pipe.disconnect(server);
    }
}
