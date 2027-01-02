const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const seg = @import("segment.zig");
const patch = @import("arm_patch.zig");
const support = @import("test_support.zig");
const kuna = @import("kuna.zig");
const root = @import("config").root;
const elf = root ++ "/tests/fixtures/field-offset-pointers/fields_aarch64.so";
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const bad = std.testing.expectError;

fn source(path: []const u8) !patch.Source {
    const stamp = try kuna.Stamp.read(io, path);
    return .{ .path = path, .stamp = stamp, .digest = try kuna.fingerprint(io, path, stamp) };
}

fn waitJob(s: *State, t: *ui.Tester) !void {
    for (0..500) |_| {
        t.frame();
        if (s.workspace.arm_edit.job == null) {
            t.settle(0.1);
            return;
        }
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    return error.Timeout;
}

fn checkZeros(path: []const u8, offset: u64, size: usize) !void {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    try expect(try file.readPositionalAll(io, buf[0..size], offset) == size);
    try expect(std.mem.allEqual(u8, buf[0..size], 0));
}

test "新段 · ARM64 应用到自定义当前库并在副本中同时写入指令和加载段" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(elf, tmp.dir, "in.so", io, .{});
    const path = try tmp.dir.realPathFileAlloc(io, "in.so", a);
    defer a.free(path);
    const db = try std.mem.concat(a, u8, &.{ path, ".work.kdb" });
    defer a.free(db);
    const out = try std.mem.concat(a, u8, &.{ path, ".patched" });
    defer a.free(out);
    var s = State.init(a, io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, s.content(), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    const w = &s.workspace;
    w.open(path);
    try support.finish(&s, &t);
    try expect(w.jump("near_leaf"));
    try support.finish(&s, &t);
    w.save(db);
    try support.finish(&s, &t);
    w.openDialog(.arm_edit);
    t.settle(0.15);
    t.typeText("nop");
    t.key(.enter);
    try waitJob(&s, &t);
    try expect(!t.containsText("写入二进制") and !t.hasText("保存到数据库"));
    try t.clickText("应用");
    try support.finish(&s, &t);
    try expect(w.dialog == null and w.arm_edit.patches.rows.items.len == 1);
    try support.clickTop(&t, "编辑");
    try support.clickTop(&t, "补丁写入二进制");
    try expect(w.dialog == .patches);
    try equal(db, w.database_path.text());
    try bad(error.FileNotFound, tmp.dir.statFile(io, "in.so.kdb", .{}));
    try bad(error.FileNotFound, tmp.dir.statFile(io, "in.so.patched", .{}));
    try support.clickTop(&t, "创建新段");
    try support.clickTop(&t, "只读");
    const f = &w.arm_edit.segment;
    try expect(f.enabled and !f.writable);
    f.name.set(".kdata");
    f.size.set("0");
    try t.clickText("写入二进制");
    t.settle(0.15);
    try expect(w.dialog_error != null and w.arm_edit.job == null);
    f.size.set("0x200");
    try t.clickText("写入二进制");
    try waitJob(&s, &t);
    try equal(out, w.arm_edit.written.text());
    try checkZeros(out, w.arm_edit.segment_offset, 512);
    const address = w.arm_edit.segment_address;
    try t.clickText("打开副本");
    try support.finish(&s, &t);
    try expect(w.jump("near_leaf"));
    try support.finish(&s, &t);
    try equal("1f2003d5", w.page().?.instructions[0].bytes);
    w.openDialog(.memory);
    try support.finish(&s, &t);
    const obj = w.cached(.object).?.object.?;
    for (obj.sections) |item| {
        if (!std.mem.eql(u8, item.name, ".kdata")) continue;
        try expect(item.address == address and item.size == 512);
        break;
    } else return error.MissingSection;
    t.key(.escape);
    w.open(db);
    try support.finish(&s, &t);
    try equal("nop", w.arm_edit.patches.rows.items[0].text);
    try equal("02fc4fb9", w.page().?.instructions[0].bytes);
}

test "新段 · 空补丁列表直接写出，既有文件和重复段名不被覆盖" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(elf, tmp.dir, "input", io, .{});
    const path = try tmp.dir.realPathFileAlloc(io, "input", a);
    defer a.free(path);
    var s = State.init(a, io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, s.content(), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &s.workspace;
    w.open(path);
    try support.finish(&s, &t);
    try expect(t.shortcut(.{ .ctrl = true, .key = 'p' }));
    t.settle(0.2);
    try expect(w.dialog == .patches and t.hasText("创建新段"));
    try support.clickTop(&t, "创建新段");
    w.arm_edit.segment.name.set(".text");
    try t.clickText("写入二进制");
    try waitJob(&s, &t);
    try expect(w.dialog_error != null);
    try bad(error.FileNotFound, tmp.dir.statFile(io, "input.patched", .{}));
    w.arm_edit.segment.name.set(".extra");
    try t.clickText("写入二进制");
    try waitJob(&s, &t);
    try expect(t.hasText("打开副本") and w.database_path.text().len == 0);
    const output = w.arm_edit.written.text();
    try checkZeros(output, w.arm_edit.segment_offset, 4096);
    const job = try patch.Job.save(a, io, try source(path), &.{}, output, try w.arm_edit.segment.spec());
    defer job.destroy();
    try bad(error.PathAlreadyExists, job.finish());
}

test "新段 · PE32 和 PE32+ 节表含实际可读映射，写权限可选" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = root ++ "/decompiler/crates/kuna-analysis/tests/fixtures/";
    for ([_][]const u8{ dir ++ "aifnoppad_pe_i386.exe", dir ++ "callargs_twodoubles_pe_x86_64.exe" }, 0..) |input, i| {
        const name = std.fs.path.basename(input);
        try std.Io.Dir.cwd().copyFile(input, tmp.dir, name, io, .{});
        const path = try tmp.dir.realPathFileAlloc(io, name, a);
        defer a.free(path);
        const out = try std.mem.concat(a, u8, &.{ path, ".out" });
        defer a.free(out);
        const job = try patch.Job.save(a, io, try source(path), &.{}, out, .{ .name = ".kdata", .size = 777, .writable = i == 0 });
        defer job.destroy();
        try job.finish();
        try checkZeros(out, job.segment_offset, 777);
        const data = try std.Io.Dir.cwd().readFileAlloc(io, out, a, .limited(16 * 1024 * 1024));
        defer a.free(data);
        const at = std.mem.find(u8, data, ".kdata\x00\x00") orelse return error.MissingSection;
        try expect(std.mem.readInt(u32, data[at + 8 ..][0..4], .little) == 777);
        try expect(std.mem.readInt(u32, data[at + 20 ..][0..4], .little) == job.segment_offset);
        try expect(data[at + 39] == (if (i == 0) @as(u8, 0xc0) else 0x40));
        const idx = try @import("byte_scan.zig").mapped(a, io, out, null);
        defer idx.deinit();
        try expect(try patch.fileOffset(&idx, job.segment_address, data.len) == job.segment_offset);
    }
}

test "新段 · 限制名称和大小，拒绝无效格式" {
    var spec: seg.Spec = .{ .name = ".kdata", .size = 64 * 1024 * 1024, .writable = true };
    try spec.validate();
    spec.size += 1;
    try bad(error.InvalidSegmentSize, spec.validate());
    spec.size = 4096;
    for ([_][]const u8{ "", "123456789", "data/one", "a\x00b" }) |name| {
        spec.name = name;
        try bad(error.InvalidSegmentName, spec.validate());
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "other", .data = "unknown" });
    const file = try tmp.dir.openFile(io, "other", .{});
    defer file.close(io);
    spec.name = "x";
    try bad(error.UnsupportedFormat, seg.plan(a, io, file, 7, spec));
}
