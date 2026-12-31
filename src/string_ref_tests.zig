const std = @import("std");
const kuna = @import("kuna.zig");
const strings = @import("strings.zig");
const Workspace = @import("workspace.zig").Workspace;
const a = std.testing.allocator;
const expect = std.testing.expect;
const req: kuna.Request = .{ .path = "demo.so", .kind = .strings };

fn install(w: *Workspace, data: []const u8) !void {
    const snap = try kuna.Snapshot.restore(a, req, data);
    errdefer snap.destroy();
    try w.pages.putNoClobber(a, .{ .kind = .strings, .address = 0 }, snap);
    strings.filter(w);
}

test "离线字符串索引切换目标保留真实指令、函数归属和空结果" {
    const source = try kuna.Snapshot.restore(a, req,
        \\{"strings":[
        \\ {"address":8192,"encoding":"ascii","text":"hello","xrefs":[
        \\   {"address":4104,"kind":"data","instruction":"add x0,x8,#0","from_function":{"address":4096,"name":"start"}},
        \\   {"address":4112,"kind":"read","instruction":"ldrb w1,[x0]","from_function":{"address":4096,"name":"start"}}]},
        \\ {"address":8200,"encoding":"ascii","text":"world","xrefs":[
        \\   {"address":4216,"kind":"data","instruction":"adr x2,0x2008"}]},
        \\ {"address":8208,"encoding":"ascii","text":"unused","xrefs":[]}]}
    );
    const payload = blk: {
        defer source.destroy();
        break :blk try source.encode(a);
    };
    defer a.free(payload);
    var w = Workspace.init(a, std.testing.io);
    defer w.deinit();
    w.offline = true;
    w.inventory = try kuna.Snapshot.restore(a, .{ .path = req.path, .kind = .functions },
        \\{"functions":[{"address":4096,"name":"start"}]}
    );
    try install(&w, payload);
    const page = w.cached(.strings).?;
    try expect(strings.lookup(page, 8192).?.xrefs_count == 2);
    try expect(strings.lookup(page, 8193) == null and strings.lookup(page, 8210) == null);
    const pinned = strings.indexed(&w, 8192, .dock).?;
    for ([_]usize{ 0, 1, 2, 1 }, [_]usize{ 2, 1, 0, 1 }) |i, count| {
        w.navigate(.{ .kind = .strings, .address = 0 });
        w.string_cursor = i;
        w.stringRefs();
        const refs = w.page() orelse return error.MissingIndexedReferences;
        try expect(w.loading == null and refs.request.address == page.strings[i].address);
        try expect(refs.references.len == count);
        if (i == 1) {
            try expect(refs.references[0].address == 4216 and refs.references[0].from_function == null);
            try std.testing.expectEqualStrings("adr x2,0x2008", refs.references[0].instruction);
        }
        try expect(pinned.request.address == 8192 and pinned.references.len == 2);
        try expect(pinned.references[1].address == 4112 and pinned.references[1].from_function.?.address == 4096);
        try std.testing.expectEqualStrings("read", pinned.references[1].kind);
        try std.testing.expectEqualStrings("start", pinned.references[1].from_function.?.name);
    }
    try expect(w.pages.count() == 1);
}

test "旧库字符串计数不冒充引用，已有独立引用仍可用" {
    var w = Workspace.init(a, std.testing.io);
    defer w.deinit();
    try install(&w,
        \\{"strings":[{"address":8192,"encoding":"ascii","text":"hello","xrefs_count":1,"functions":[{"address":4096,"name":"start"}]},
        \\ {"address":8200,"encoding":"ascii","text":"world","xrefs_count":0}]}
    );
    try expect(strings.indexed(&w, 8192, .dock) == null and strings.indexed(&w, 8200, .foreground) == null);
    w.current = .{ .kind = .references, .address = 8192 };
    try expect(w.page() == null);
    const standalone = try kuna.Snapshot.restore(a, .{ .path = req.path, .kind = .references, .address = 8192 },
        \\{"xrefs":[{"address":4104,"kind":"data","instruction":"adr x0,0x2000"}]}
    );
    w.pages.putNoClobber(a, .{ .kind = .references, .address = 8192 }, standalone) catch |err| {
        standalone.destroy();
        return err;
    };
    try expect(w.page().?.references[0].address == 4104);
}

test "旧库首次打开字符串时整表升级，连续查看不同地址和离线重开均不启动分析" {
    const ui = @import("nanoui").ui;
    const State = @import("app.zig").State;
    const finish = @import("test_support.zig").finish;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(@import("config").root ++ "/tests/fixtures/android-jni/x86_64-linux-gnu.so", tmp.dir, "app.so", io, .{});
    const file = try tmp.dir.realPathFileAlloc(io, "app.so", a);
    defer a.free(file);
    const path = try std.mem.concat(a, u8, &.{ file, ".kdb" });
    defer a.free(path);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1100, .height = 740, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(file);
    try finish(&state, &t);
    const page = w.cached(.strings).?;
    const rows = try page.arena.allocator().dupe(kuna.StringEntry, page.strings);
    for (rows) |*entry| entry.xrefs = null;
    page.strings = rows;
    w.save(path);
    try finish(&state, &t);
    w.open(path);
    try finish(&state, &t);
    w.switchTo(.strings);
    try expect(w.loading == .strings);
    w.openAt(0x2000, .references);
    try expect(w.loading == .strings);
    try finish(&state, &t);
    try expect(w.page().?.references[0].address == 0x113d);
    const upgraded = w.cached(.strings).?;
    for (upgraded.strings[0..3]) |item| {
        w.openAt(item.address, .references);
        try expect(w.loading == null and w.page().?.references.len == item.xrefs.?.len);
    }
    w.save(path);
    try finish(&state, &t);
    try tmp.dir.deleteFile(io, "app.so");
    w.open(path);
    try finish(&state, &t);
    w.openAt(0x2000, .references);
    try expect(w.offline and w.loading == null and w.page().?.references[0].address == 0x113d);
}
