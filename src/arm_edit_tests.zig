const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const support = @import("test_support.zig");
const patch = @import("arm_patch.zig");
const assembler = @import("arm_assemble.zig");
const scan = @import("byte_scan.zig");
const kuna = @import("kuna.zig");
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const bad = std.testing.expectError;
const equal = std.testing.expectEqualSlices;
const fixture = @import("config").root ++ "/tests/fixtures/";
const elf = fixture ++ "field-offset-pointers/fields_aarch64.so";
const macho = fixture ++ "macho-lc-main/c-arm64-apple-stripped";
const nop = assembler.Bytes{ 0x1f, 0x20, 0x03, 0xd5 };

test "ARM64 汇编 · 单条指令编码和绝对目标地址" {
    var d: assembler.Diagnostic = .{};
    const pc = 0x100001008;
    try equal(u8, &nop, &try assembler.assemble(a, io, "nop", pc, &d));
    try equal(u8, &.{ 0x02, 0, 0, 0x14 }, &try assembler.assemble(a, io, "b 0x100001010", pc, &d));
    try equal(u8, &.{ 0xff, 0xff, 0xff, 0x97 }, &try assembler.assemble(a, io, "BL #0x100001004", pc, &d));
    try equal(u8, &.{ 0x40, 0, 0, 0xb5 }, &try assembler.assemble(a, io, "cbnz x0, 0x100001010", pc, &d));
    try equal(u8, &.{ 0x01, 0, 0, 0xb0 }, &try assembler.assemble(a, io, "adrp x1, 0x100002000", pc, &d));
    try bad(error.TargetOutOfRange, assembler.assemble(a, io, "b.eq 0x100101008", pc, &d));
    try bad(error.UnalignedTarget, assembler.assemble(a, io, "bl 0x100001009", pc, &d));
    try bad(error.InvalidTarget, assembler.assemble(a, io, "b label", pc, &d));
    try bad(error.NoEncoding, assembler.assemble(a, io, "mov x0, x99", pc, &d));
    try bad(error.AssemblyFailed, assembler.assemble(a, io, "mov x0, x1, x2", pc, &d));
    try expect(d.text().len > 0);
}

test "ARM64 汇编 · 禁止伪指令、标签、分隔符和文件访问" {
    var d: assembler.Diagnostic = .{};
    for ([_][]const u8{ "", ".include file", "\t.incbin file", ".word 0", "nop;ret", "nop\n.include file", "foo: ret", "nop\x00ret", "ldr x0, =1", "nop // text" }) |line| {
        try bad(error.InvalidInstruction, assembler.assemble(a, io, line, 0, &d));
    }
    const long: [257]u8 = @splat('a');
    try bad(error.InstructionTooLong, assembler.assemble(a, io, &long, 0, &d));
}

fn source(path: []const u8) !patch.Source {
    const stamp = try kuna.Stamp.read(io, path);
    return .{
        .path = path,
        .stamp = stamp,
        .digest = try kuna.fingerprint(io, path, stamp),
    };
}

fn save(src: patch.Source, patches: []const patch.Entry, path: []const u8) !void {
    const job = try patch.Job.save(a, io, src, patches, path, null);
    defer job.destroy();
    try job.finish();
}

const macho_patch = patch.Entry{
    .address = 0x100000560,
    .offset = 0x560,
    .before = .{ 0xff, 0x03, 0x01, 0xd1 },
    .after = nop,
    .text = "nop",
};

test "ARM64 汇编 · 拒绝向符号链接导出补丁" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(macho, tmp.dir, "input", io, .{});
    tmp.dir.symLink(io, "input", "input.new", .{}) catch |err| {
        if (@import("builtin").os.tag == .windows and (err == error.PermissionDenied or err == error.AccessDenied))
            return error.SkipZigTest;
        return err;
    };
    const path = try tmp.dir.realPathFileAlloc(io, "input", a);
    defer a.free(path);
    const result = try std.mem.concat(a, u8, &.{ path, ".new" });
    defer a.free(result);
    try bad(error.PathAlreadyExists, save(try source(path), &.{macho_patch}, result));
}

test "ARM64 汇编 · Mach-O 按节换算文件偏移，拒绝覆盖与不一致的原文件" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(macho, tmp.dir, "input", io, .{});
    const path = try tmp.dir.realPathFileAlloc(io, "input", a);
    defer a.free(path);
    var src = try source(path);
    const index = try scan.mapped(a, io, path, null);
    defer index.deinit();
    const address = macho_patch.address;
    const offset = try patch.fileOffset(&index, address, src.stamp.size);
    try expect(offset == macho_patch.offset);
    try bad(error.UnmappedInstruction, patch.fileOffset(&index, 0, src.stamp.size));
    try bad(error.UnalignedTarget, patch.fileOffset(&index, address + 1, src.stamp.size));
    try bad(error.UnmappedInstruction, patch.fileOffset(&index, address, offset + 3));
    var entries = [_]patch.Entry{macho_patch};
    const p = &entries;
    const result = try std.mem.concat(a, u8, &.{ path, ".new" });
    defer a.free(result);
    try bad(error.PathAlreadyExists, save(src, p, path));
    try bad(error.InvalidDestination, save(src, p, "copy.kdb"));
    src.digest[0] ^= 1;
    try bad(error.SourceChanged, save(src, p, result));
    src.digest[0] ^= 1;
    entries[0].before[0] ^= 1;
    try bad(error.SourceChanged, save(src, p, result));
    entries[0].before[0] ^= 1;
    try bad(error.OverlappingPatches, save(src, &.{ entries[0], entries[0] }, result));
    var other = entries[0];
    other.address += 4;
    try bad(error.MappingChanged, save(src, &.{ entries[0], other }, result));
    other.offset += 4;
    try bad(error.SourceChanged, save(src, &.{ entries[0], other }, result));
    try bad(error.NoChange, save(src, &.{}, result));
    try save(src, p, result);
    try bad(error.PathAlreadyExists, save(src, p, result));
    try equal(u8, &src.digest, &try kuna.fingerprint(io, path, src.stamp));
    const expected = try tmp.dir.readFileAlloc(io, "input", a, .limited(src.stamp.size + 1));
    defer a.free(expected);
    @memcpy(expected[offset..][0..4], &nop);
    const actual = try tmp.dir.readFileAlloc(io, "input.new", a, .limited(src.stamp.size + 1));
    defer a.free(actual);
    try equal(u8, expected, actual);
}

fn settle(s: *State, t: *ui.Tester) !void {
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

test "ARM64 汇编 · ELF 先存库、同址替换、离线恢复、批量写出并重新分析" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(elf, tmp.dir, "source.so", io, .{});
    const path = try tmp.dir.realPathFileAlloc(io, "source.so", a);
    defer a.free(path);
    const dest = try std.mem.concat(a, u8, &.{ path, ".edited.so" });
    defer a.free(dest);
    var s = State.init(a, io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&s, State.view), .{ .width = 1100, .height = 720, .scale = 1 });
    defer t.deinit();
    const w = &s.workspace;
    w.open(path);
    try support.finish(&s, &t);
    try expect(w.jump("near_leaf"));
    try support.finish(&s, &t);
    const digest = w.inventory.?.digest.?;
    const stamp = w.inventory.?.request.stamp.?;
    try expect(t.shortcut(.{ .key = 'e', .ctrl = true, .shift = true }));
    t.settle(0.1);
    try expect(w.dialog == .arm_edit and t.hasText("02 FC 4F B9"));
    t.typeText("nop");
    t.key(.enter);
    t.key(.escape);
    try expect(w.dialog == null and w.arm_edit.job == null);
    w.openDialog(.arm_edit);
    t.settle(0.1);
    t.typeText("mov w2, #1");
    t.key(.enter);
    try settle(&s, &t);
    try expect(w.dialog_error == null and t.hasText("22 00 80 52"));
    try expect(w.bytes.index != null);
    const database = try std.mem.concat(a, u8, &.{ path, ".kdb" });
    defer a.free(database);
    const rows = &w.arm_edit.patches.rows;
    const first = w.selected_address;
    const second = w.page().?.instructions[1].address;
    const invalid = try std.mem.concat(a, u8, &.{ path, "/bad.kdb" });
    defer a.free(invalid);
    w.database_path.set(invalid);
    try t.clickText("应用");
    try support.waitForJobs(&s, &t);
    try expect(w.dialog == .arm_edit and w.dialog_error != null and rows.items.len == 0);
    try expect(w.edits.past.len == 0 and w.edits.future.len == 0);
    w.database_path.clear();
    try t.clickText("应用");
    try support.finish(&s, &t);
    try expect(w.dialog == null and rows.items.len == 1 and !w.book.dirty);
    try std.testing.expectEqualStrings(database, w.database_path.text());
    try std.testing.expectEqualStrings("22008052", w.page().?.instructions[0].bytes);
    try expect(t.containsText("已修改"));
    w.selected_address = second;
    w.openDialog(.arm_edit);
    t.settle(0.15);
    t.typeText("mov w0, #3");
    t.key(.enter);
    try settle(&s, &t);
    try t.clickText("应用");
    try support.finish(&s, &t);
    try expect(rows.items.len == 2 and rows.items[1].address == second);
    try bad(error.FileNotFound, tmp.dir.statFile(io, "source.so.patched", .{}));
    try equal(u8, &digest, &try kuna.fingerprint(io, path, stamp));
    try expect(t.shortcut(.{ .ctrl = true, .key = 'p' }));
    t.settle(0.15);
    try expect(w.dialog == .patches and t.hasText("2 条补丁 · 8 字节"));
    try t.clickText("重新编辑");
    t.settle(0.15);
    try std.testing.expectEqualStrings("mov w0, #3", w.input.text());
    t.typeText("nop");
    t.key(.enter);
    try settle(&s, &t);
    try t.clickText("应用");
    try support.finish(&s, &t);
    try expect(rows.items.len == 2 and rows.items[0].address == first);
    try equal(u8, &nop, &rows.items[1].after);
    try tmp.dir.rename("source.so", tmp.dir, "detached", io);
    w.open(database);
    try support.finish(&s, &t);
    w.openDialog(.patches);
    t.settle(0.15);
    try expect(w.offline and t.hasText("nop") and !t.hasText("写入二进制"));
    t.key(.escape);
    try tmp.dir.rename("detached", tmp.dir, "source.so", io);
    w.open(database);
    try support.finish(&s, &t);
    try expect(!w.offline and rows.items.len == 2);
    try std.testing.expectEqualStrings("mov w2, #1", rows.items[0].text);
    w.openDialog(.patches);
    t.settle(0.15);
    w.arm_edit.path.set(path);
    try t.clickText("写入二进制");
    t.settle(0.1);
    try expect(w.dialog_error != null and w.dialog == .patches and rows.items.len == 2);
    w.arm_edit.path.set(dest);
    try t.clickText("写入二进制");
    try settle(&s, &t);
    try expect(w.dialog == .patches and rows.items.len == 2 and t.hasText("打开副本"));
    const expected = try tmp.dir.readFileAlloc(io, "source.so", a, .limited(stamp.size + 1));
    defer a.free(expected);
    for (rows.items) |row| @memcpy(expected[row.offset..][0..4], &row.after);
    const actual = try tmp.dir.readFileAlloc(io, "source.so.edited.so", a, .limited(stamp.size + 1));
    defer a.free(actual);
    try equal(u8, expected, actual);
    try t.clickText("打开副本");
    try support.finish(&s, &t);
    try expect(w.dialog == null and rows.items.len == 0);
    try std.testing.expectEqualStrings(dest, w.inventory.?.request.path);
    try expect(w.jump("near_leaf"));
    try support.finish(&s, &t);
    try std.testing.expectEqualStrings("22008052", w.page().?.instructions[0].bytes);
    try equal(u8, &digest, &try kuna.fingerprint(io, path, stamp));
    try std.testing.expectEqualStrings("1f2003d5", w.page().?.instructions[1].bytes);
    w.open(database);
    try support.finish(&s, &t);
    w.openDialog(.patches);
    t.settle(0.15);
    try t.clickText("移除");
    t.settle(0.15);
    try t.clickText("确认移除");
    try support.finish(&s, &t);
    t.key(.escape);
    w.open(database);
    try support.finish(&s, &t);
    try expect(rows.items.len == 1 and rows.items[0].address == second);
    w.openDialog(.patches);
    t.settle(0.15);
    try t.clickText("跳转");
    try support.finish(&s, &t);
    try expect(w.current.kind == .assembly and w.selected_address == second);
}
