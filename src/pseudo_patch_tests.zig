const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const support = @import("test_support.zig");
const patch = @import("arm_patch.zig");
const region = @import("arm_region.zig");
const expr = @import("arm_expression.zig");
const scan = @import("byte_scan.zig");
const kuna = @import("kuna.zig");
const seg = @import("segment.zig");
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const bad = std.testing.expectError;
const fixtures = @import("config").root ++ "/tests/fixtures/";
const elf = fixtures ++ "field-offset-pointers/fields_aarch64.so";
const android = fixtures ++ "android-jni/aarch64-linux-android.so";
const apple = fixtures ++ "macho-lc-main/go-arm64-stripped";

fn readWord(file: std.Io.File, offset: u64) !u32 {
    var b: [4]u8 = undefined;
    try equal(4, try file.readPositionalAll(io, &b, offset));
    return std.mem.readInt(u32, &b, .little);
}

fn branchTarget(pc: u64, word: u32) !u64 {
    try equal(5, word >> 26);
    const delta: i26 = @bitCast(@as(u26, @truncate(word)));
    return @intCast(@as(i128, pc) + 4 * @as(i128, delta));
}

test "伪代码补丁 · 不完整控制流或仅有反汇编时只复用入口，拒绝歧义和共享保护指令" {
    const assembly = try kuna.Snapshot.restore(a, .{ .path = "leaf", .kind = .assembly, .address = 4096 },
        \\{"truncated":false,"instructions":[{"address":4096,"bytes":"00008052","mnemonic":"mov","operands":"w0,#0"},{"address":4100,"bytes":"000080d2","mnemonic":"mov","operands":"x0,#0"},{"address":4104,"bytes":"c0035fd6","mnemonic":"ret","operands":""}]}
    );
    defer assembly.destroy();
    var words: [region.limit]u32 = undefined;
    const function: kuna.Function = .{ .name = "leaf", .address = 4096, .size = 12 };
    const site = @import("arm_site.zig");
    try std.testing.expectEqualSlices(u32, &.{0x52800000}, try site.assemblySite(assembly, function, &.{}, &words));
    const block: kuna.Block = .{ .start = 4096, .successors = &.{}, .instructions = assembly.instructions };
    var graph: kuna.Snapshot = .{ .arena = .init(a), .request = .{ .path = "leaf", .kind = .graph, .address = 4096 }, .blocks = &.{block} };
    defer graph.arena.deinit();
    try equal(3, (try site.methodSite(&graph, function, &.{}, &words)).len);
    graph.truncated = true;
    try equal(1, (try site.methodSite(&graph, function, &.{}, &words)).len);
    graph.blocks = &.{ block, block };
    try bad(error.AmbiguousEntry, site.methodSite(&graph, function, &.{}, &words));
    assembly.truncated = true;
    const large: kuna.Function = .{ .name = "large", .address = 4096, .size = 0x40000 };
    try equal(1, (try site.assemblySite(assembly, large, &.{}, &words)).len);
    const second = assembly.instructions[1];
    assembly.instructions = assembly.instructions[1..];
    try bad(error.UnknownEntry, site.assemblySite(assembly, large, &.{}, &words));
    const landing: kuna.Instruction = .{ .address = 4096, .bytes = "5f2403d5", .mnemonic = "bti", .operands = "c" };
    assembly.instructions = &.{landing};
    try bad(error.ProtectedEntry, site.assemblySite(assembly, large, &.{}, &words));
    assembly.instructions = &.{ landing, second };
    try equal(2, (try site.assemblySite(assembly, large, &.{}, &words)).len);
    try bad(error.ProtectedEntry, site.assemblySite(assembly, large, &.{.{ .name = "other", .address = 4100 }}, &words));
    assembly.request.address = 4100;
    try bad(error.EntryMismatch, site.assemblySite(assembly, large, &.{}, &words));
}

test "伪代码补丁 · 整数表达式不破坏标志或其他寄存器，拒绝不支持的语句" {
    const mul = try expr.compile("value * 3 + 20", "value", 1, 0, false);
    try std.testing.expectEqualSlices(u32, &.{ 0x0b010420, 0x11005000 }, mul.words());
    const shifted = try expr.compile("(v - 1) << 3", "v", 3, 4, true);
    try std.testing.expectEqualSlices(u32, &.{ 0xd1000464, 0xd37df084 }, shifted.words());
    const k = try expr.compile("0x12345678U", null, 0, 0, false);
    try std.testing.expectEqualSlices(u32, &.{ 0x528acf00, 0x72a24680 }, k.words());
    try bad(error.IntegerOutOfRange, expr.compile("0x100000000", null, 0, 0, false));
    try bad(error.IntegerOutOfRange, expr.compile("v << 64", "v", 1, 2, true));
    try bad(error.UnsupportedExpression, expr.compile("v + 1; call()", "v", 0, 0, true));
    try bad(error.UnsupportedMultiplier, expr.compile("v * 7", "v", 1, 0, true));
    try bad(error.ExpectedInteger, expr.compile("v + other", "v", 0, 0, false));
    const zero = try expr.compile("0", null, 0, 0, false);
    try equal(0x52800000, zero.words()[0]);
    const negative = try expr.compile("-1", null, 0, 0, true);
    try equal(0x92800000, negative.words()[0]);
    try bad(error.TargetOutOfRange, region.branch(0, 0x8000000));
    try equal(0x16000000, try region.branch(0x8000000, 0));
    try bad(error.TargetOutOfRange, region.branch(0x8000004, 0));
    try bad(error.UnalignedTarget, region.branch(0, 3));
    try bad(error.InvalidCodeSegment, (seg.Spec{ .name = ".wx", .size = 4, .writable = true, .executable = true }).validate());
}

test "伪代码补丁 · iOS 原地修改也拒绝加密映像和命令越界" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "encrypted", .{ .read = true });
    defer file.close(io);
    try writeCode(file, 0, &.{ 0xfeedfacf, 0x100000c, 0, 6, 1, 24, 0, 0, 0x2c, 24, 0, 0, 1, 0, 0, 0 });
    try bad(error.EncryptedBinary, seg.checkCode(io, file, 64));
    try writeCode(file, 36, &.{32});
    try bad(error.InvalidBinary, seg.checkCode(io, file, 64));
}

test "伪代码补丁 · 同址共用和跳入合并常量中间的控制流都禁止写回" {
    const p = try kuna.Snapshot.restore(a, .{ .path = "leaf", .kind = .pseudocode, .address = 4096 },
        \\{"functions":[{"code":"return 0x12345678;\nreturn 0;","line_mappings":[{"line_number":1,"addresses":[4096,4100,4104]},{"line_number":2,"addresses":[4100]}]}]}
    );
    defer p.destroy();
    const g = try kuna.Snapshot.restore(a, .{ .path = "leaf", .kind = .graph, .address = 4096 },
        \\{"complete":true,"blocks":[{"start":4096,"successors":[],"instructions":[{"address":4096,"bytes":"00cf8a52","mnemonic":"mov","operands":"w0,#0x5678"},{"address":4100,"bytes":"8046a272","mnemonic":"movk","operands":"w0,#0x1234,lsl #16"},{"address":4104,"bytes":"c0035fd6","mnemonic":"ret","operands":""}]}]}
    );
    defer g.destroy();
    const resolve = @import("arm_site.zig").resolve;
    try bad(error.SharedInstruction, resolve(p, g, 0));
    const q = try kuna.Snapshot.restore(a, p.request,
        \\{"functions":[{"code":"return 0x12345678;","line_mappings":[{"line_number":1,"addresses":[4104]}]}]}
    );
    defer q.destroy();
    const site = try resolve(q, g, 0);
    try equal(2, site.len);
    const replacement = try site.compile("return 9;");
    try equal(0x52800120, replacement.words()[0]);
    const body = g.blocks[0];
    g.blocks = &.{ body, .{ .start = 4080, .instructions = &.{}, .successors = &.{.{ .kind = "jump", .target = 4100 }} } };
    try bad(error.SharedInstruction, resolve(q, g, 0));
}

fn source(path: []const u8) !patch.Source {
    const stamp = try kuna.Stamp.read(io, path);
    return .{ .path = path, .stamp = stamp, .digest = try kuna.fingerprint(io, path, stamp) };
}

fn writeCode(file: std.Io.File, offset: u64, words: []const u32) !void {
    for (words, 0..) |word, i| try file.writePositionalAll(io, &region.bytes(word), offset + i * 4);
}

fn exportRegions(path: []const u8) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(path, tmp.dir, "in", io, .{});
    const input = try tmp.dir.realPathFileAlloc(io, "in", a);
    defer a.free(input);
    const output = try std.mem.concat(a, u8, &.{ input, ".out" });
    defer a.free(output);
    const mapping = try scan.mapped(a, io, input, null);
    defer mapping.deinit();
    const text = for (mapping.value) |r| {
        if (r.size >= 32 and std.mem.endsWith(u8, r.name, "text")) break r;
    } else return error.MissingCode;
    const mov = 0x52800140;
    const ret = 0xd65f03c0;
    const old = [_]u32{ 0x528acf00, 0x72a24680 };
    {
        const file = try tmp.dir.openFile(io, "in", .{ .mode = .read_write });
        defer file.close(io);
        try writeCode(file, text.offset, &.{ mov, ret, old[0], old[1], ret, mov, ret, mov });
    }
    const src = try source(input);
    const cases = [_]region.Region{
        .{ .original = &.{mov}, .words = &old, .name = ".custom" },
        .{ .original = &old, .words = &.{mov} },
        .{ .original = &.{mov}, .words = &old, .name = ".custom", .delta = 12 },
        .{ .original = &.{mov}, .words = &.{0x52800280} },
    };
    const offsets = [_]u64{ 0, 8, 20, 28 };
    var entries: [cases.len]patch.Entry = undefined;
    var n: usize = 0;
    defer for (entries[0..n]) |e| e.deinit(a);
    for (cases, offsets) |r, delta| {
        const preview = try patch.Job.prepare(a, io, src, text.address + delta, "return 20;", r);
        defer preview.destroy();
        try preview.finish();
        entries[n] = try preview.draft.?.clone(a);
        n += 1;
    }
    var conflict = entries[2];
    conflict.region.?.delta = 4;
    try bad(error.OverlappingPatches, patch.Job.save(a, io, src, &.{ entries[0], conflict }, output, null));
    const job = try patch.Job.save(a, io, src, &entries, output, null);
    defer job.destroy();
    try job.finish();
    const file = try tmp.dir.openFile(io, "in.out", .{});
    defer file.close(io);
    try equal(mov, try readWord(file, text.offset + 8));
    try equal(region.nop, try readWord(file, text.offset + 12));
    try equal(ret, try readWord(file, text.offset + 16));
    try equal(0x52800280, try readWord(file, text.offset + 28));
    for ([_]usize{ 0, 2 }) |i| {
        const delta = cases[i].delta;
        const pc = text.address + offsets[i];
        const target = try branchTarget(pc, try readWord(file, text.offset + offsets[i]));
        try equal(job.segment_address + delta, target);
        try equal(old[0], try readWord(file, job.segment_offset + delta));
        try equal(old[1], try readWord(file, job.segment_offset + delta + 4));
        try equal(pc + 4, try branchTarget(target + 8, try readWord(file, job.segment_offset + delta + 8)));
    }
    const mapped = try scan.mapped(a, io, output, null);
    defer mapped.deinit();
    try equal(job.segment_offset, try patch.fileOffset(&mapped, job.segment_address, try file.length(io)));
    try std.testing.expectEqualSlices(u8, &src.digest, &(try source(input)).digest);
}

test "伪代码补丁 · Android ELF64 原地、NOP、共用 RX 段和往返跳转" {
    try exportRegions(android);
}

test "伪代码补丁 · Apple Mach-O ARM64 原地、NOP、共用 RX 段和往返跳转" {
    try exportRegions(apple);
}

test "伪代码补丁 · F5 原始返回值、编译预览、存库、导出、重新分析与整组移除" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(elf, tmp.dir, "leaf.so", io, .{});
    const input = try tmp.dir.realPathFileAlloc(io, "leaf.so", a);
    defer a.free(input);
    const database = try std.mem.concat(a, u8, &.{ input, ".kdb" });
    defer a.free(database);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1000, .height = 730, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(elf);
    try support.finish(&state, &t);
    try expect(w.jump("near_leaf"));
    try support.finish(&state, &t);
    const addr = w.current.address;
    {
        const index = try scan.mapped(a, io, input, null);
        defer index.deinit();
        const file = try tmp.dir.openFile(io, "leaf.so", .{ .mode = .read_write });
        defer file.close(io);
        const offset = try patch.fileOffset(&index, addr, try file.length(io));
        try writeCode(file, offset, &.{ 0x52800140, 0xd65f03c0 });
    }
    w.open(input);
    try support.finish(&state, &t);
    try expect(w.jump("near_leaf"));
    try support.finish(&state, &t);
    w.switchTo(.pseudocode);
    try support.finish(&state, &t);
    const p = w.page().?;
    for (p.lines, 0..) |line, i| {
        if (std.mem.find(u8, line, "return") == null) continue;
        @import("pseudocode.zig").selectLine(w, p, i, addr);
        break;
    } else return error.MissingReturn;
    const selected = w.panels.code_line.?;
    const inline_state = &w.arm_edit.line;
    const e = &w.arm_edit.expression;
    try expect(t.shortcut(.{ .alt = true, .key = 'e' }));
    t.settle(0.1);
    try expect(t.ctx.focus == inline_state.input.last_id and t.hasText("回车预览"));
    try std.testing.expectEqualStrings(std.mem.trim(u8, p.lines[selected], " \t\r"), inline_state.input.text());
    t.typeText("return 42;");
    try t.screenshot(".zig-cache/pseudo-inline.png");
    t.key(.escape);
    try expect(inline_state.target == null and w.dialog == null);
    t.settle(0.1);
    const raw = p.lines[selected];
    const rect = t.findText(raw) orelse return error.MissingSourceLine;
    const prefix = raw[0..std.mem.find(u8, raw, "10;").?];
    t.click(rect.x + ui.measureText(&t.ctx, prefix, w.fonts.active.source.style(), null).w + 1, rect.y + rect.h / 2);
    try expect(t.shortcut(.{ .alt = true, .key = 'e' }));
    t.settle(0.1);
    t.typeText("42");
    try std.testing.expectEqualStrings("return 4210;", inline_state.input.text());
    t.key(.right);
    t.key(.right);
    t.key(.backspace);
    t.key(.backspace);
    t.key(.enter);
    try support.finish(&state, &t);
    for (0..500) |_| {
        t.frame();
        if (e.ready or w.dialog_error != null) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    try expect(w.dialog == .pseudo_patch and e.line_number == selected and e.ready);
    const preview_edit = t.ctx.edits.getPtr(w.input.last_id) orelse return error.MissingCaret;
    try equal("return 42".len, preview_edit.caret);
    try equal(preview_edit.caret, preview_edit.anchor);
    const local = e.job.?.draft.?;
    try equal(addr, local.address);
    try equal(4, local.size());
    try expect(!local.region.?.whole() and !local.region.?.moved());
    try equal(0x52800540, e.job.?.placement.?.site[0]);
    try expect(t.containsText("movz w0, #0xa") and t.containsText("movz w0, #0x2a"));
    try expect(w.arm_edit.patches.rows.items.len == 0);
    try t.screenshot(".zig-cache/pseudo-inline-preview.png");
    w.input.set("return 1;\nreturn 2;");
    try compilePreview(&state, &t);
    try expect(w.dialog_error != null and e.job == null and !t.hasText("应用"));
    w.input.set("return other_function();");
    try compilePreview(&state, &t);
    try expect(w.dialog_error != null and e.job == null and !e.ready);
    w.input.set("return 0x12345678;");
    try compilePreview(&state, &t);
    try expect(w.dialog_error != null and t.containsText("必填项") and e.job == null);
    t.key(.escape);
    t.settle(0.1);
    try expect(t.shortcut(.{ .alt = true, .shift = true, .key = 'e' }));
    try support.finish(&state, &t);
    try expect(w.dialog == .pseudo_patch);
    try std.testing.expectEqualStrings(p.code, w.input.text());
    const editor = &w.arm_edit.expression;
    try expect(editor.name.text().len == 0);
    editor.name.set(".comi");
    t.typeText("return 0x12345678;");
    try compilePreview(&state, &t);
    if (w.dialog_error) |err| std.debug.print("{s}\n{s}\n", .{ p.code, err });
    try expect(editor.ready and t.containsText(".comi · RX"));
    var label: [40]u8 = undefined;
    try expect(t.containsText("movk w0") and t.containsText(try std.fmt.bufPrint(&label, "b 0x{x}", .{addr + 4})));
    try t.clickText("应用");
    try support.finish(&state, &t);
    try expect(w.dialog == null);
    w.open(database);
    try support.finish(&state, &t);
    try equal(1, w.arm_edit.patches.rows.items.len);
    try std.testing.expectEqualStrings(".comi", w.arm_edit.patches.rows.items[0].region.?.name);
    const edited = try a.dupe(u8, w.arm_edit.patches.rows.items[0].region.?.method.?.code);
    defer a.free(edited);
    const regenerated = w.cached(.pseudocode).?;
    try expect(regenerated.patch_origin != null and regenerated.index.tokens.len != 0);
    try expect(memContains(regenerated.code, "0x12345678") or memContains(regenerated.code, "305419896"));
    try expect(w.jump("near_leaf"));
    try support.finish(&state, &t);
    w.switchTo(.pseudocode);
    try support.finish(&state, &t);
    w.panels.code_line = null;
    try expect(t.shortcut(.{ .alt = true, .shift = true, .key = 'e' }));
    try support.finish(&state, &t);
    try std.testing.expectEqualStrings(edited, w.input.text());
    try t.clickText("在代码中搜索");
    try support.finish(&state, &t);
    t.typeText("return");
    t.settle(0.1);
    try expect(t.containsText("搜索当前源码") and t.containsText("关闭"));
    try t.clickText("关闭");
    try t.clickText("原文");
    t.settle(0.1);
    try expect(editor.show_original);
    try t.clickText("编辑稿");
    t.settle(0.1);
    try expect(w.dialog == .pseudo_patch and !editor.show_original);
    const signature = try method.header(edited);
    const invalid = try std.fmt.allocPrint(a, "{s} {{\n  return missing;\n}}", .{signature});
    defer a.free(invalid);
    w.input.set(invalid);
    t.settle(0.1);
    try compilePreview(&state, &t);
    if (editor.diagnostic.line != 2) std.debug.print("{s}\n{s}\n", .{ invalid, w.dialog_error orelse "" });
    try equal(2, editor.diagnostic.line);
    try expect(t.containsText("missing") and !editor.ready);
    try std.testing.expectEqualStrings(edited, w.arm_edit.patches.rows.items[0].region.?.method.?.code);
    const helper = for (w.functions()) |f| {
        if (std.mem.eql(u8, f.name, "page_leaf")) break f.address;
    } else return error.MissingFunction;
    const revised =
        \\unsigned long page_leaf(void);
        \\unsigned long long near_leaf(void) {
        \\    static int times = 7;
        \\    static const char *volatile msg = "Kuna";
        \\    int y = page_leaf();
        \\    return y + msg[y & 3] + ++times;
        \\}
    ;
    w.input.set(revised);
    w.input.focus();
    w.input.want_caret = revised.len;
    t.settle(0.1);
    t.key(.enter);
    try expect(std.mem.endsWith(u8, w.input.text(), "}\n") and editor.job == null);
    try compilePreview(&state, &t);
    if (w.dialog_error) |err| std.debug.print("{s} {s}\n", .{ err, editor.diagnostic.text() });
    try expect(editor.ready and t.containsText("整方法"));
    try expect(t.containsText("bl 0x"));
    try expect(t.containsText("只读常量") and t.containsText("签名已修改"));
    try expect(t.containsText(".kdata") and editor.job.?.adapted);
    t.settle(0.1);
    try expect(coloredRow(&t, "    return y + msg[y & 3] + ++times;", "return", @import("style.zig").accent));
    try t.screenshot(".zig-cache/method-extended-preview.png");
    try t.clickText("已核对 ABI");
    t.settle(0.1);
    try t.clickText("应用");
    try support.finish(&state, &t);
    w.open(database);
    try support.finish(&state, &t);
    try equal(1, w.arm_edit.patches.rows.items.len);
    const saved = w.arm_edit.patches.rows.items[0].region.?;
    try expect(saved.whole() and memContains(saved.method.?.code, "int y = page_leaf();"));
    try expect(memContains(std.mem.sliceAsBytes(saved.pool), "Kuna\x00"));
    try expect(saved.refs.len >= 2);
    try equal(1, saved.pointers.len);
    try expect(std.mem.findScalar(u32, saved.data, 7) != null);
    try equal(1, saved.calls.len);
    try equal(helper, saved.calls[0].target);
    w.openDialog(.patches);
    t.settle(0.1);
    try t.clickText("写入二进制");
    for (0..500) |_| {
        t.frame();
        if (w.arm_edit.job == null) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    try t.clickText("打开副本");
    try support.finish(&state, &t);
    try expect(w.jump("near_leaf"));
    try support.finish(&state, &t);
    try expect(std.ascii.eqlIgnoreCase(w.page().?.instructions[0].mnemonic, "b"));
    w.open(database);
    try support.finish(&state, &t);
    w.openDialog(.patches);
    t.settle(0.1);
    try t.clickText("移除");
    t.settle(0.1);
    try t.clickText("确认移除");
    try support.finish(&state, &t);
    t.key(.escape);
    w.open(database);
    try support.finish(&state, &t);
    try equal(0, w.arm_edit.patches.rows.items.len);
}

test "伪代码补丁 · Mach-O 强制重建方法、保存数据库和导出地址" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(fixtures ++ "macho-lc-main/c-arm64-apple-stripped", tmp.dir, "main", io, .{});
    const input = try tmp.dir.realPathFileAlloc(io, "main", a);
    defer a.free(input);
    const database = try std.mem.concat(a, u8, &.{ input, ".kdb" });
    defer a.free(database);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1000, .height = 730, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(input);
    try support.finish(&state, &t);
    try expect(w.jump("0x100000560"));
    try support.finish(&state, &t);
    w.switchTo(.pseudocode);
    try support.finish(&state, &t);
    try expect(t.shortcut(.{ .alt = true, .shift = true, .key = 'e' }));
    try support.finish(&state, &t);
    try t.clickText("自动布局");
    w.arm_edit.expression.name.set(".comi");
    w.input.set("// @abi int main(int argc, char **argv)\nint main(int argc, char **argv) {\n    return argc + 42;\n}");
    t.settle(0.1);
    try compilePreview(&state, &t);
    if (w.dialog_error) |err| std.debug.print("{s} {s}\n", .{ err, w.arm_edit.expression.diagnostic.text() });
    try expect(t.containsText("强制重建") and t.containsText("Mach-O 重建") and t.containsText("0x100004560"));
    w.input.want_caret = (std.mem.find(u8, w.input.text(), "return") orelse return error.MissingReturn) + 6;
    t.settle(0.1);
    try t.screenshot(".zig-cache/macho-rebuild-preview.png");
    try t.clickText("已核对 ABI");
    t.settle(0.1);
    try t.clickText("应用");
    try support.finish(&state, &t);
    w.open(database);
    try support.finish(&state, &t);
    const entry = w.arm_edit.patches.rows.items[0];
    try expect(entry.region.?.force_rebuild);
    try equal(0x560, entry.offset);
    const lifted = w.cached(.pseudocode).?;
    try expect(lifted.patch_origin != null and lifted.patch_shift == 0x4000);
    try expect(memContains(lifted.code, "0x2a") or memContains(lifted.code, "42"));
    const output = try std.mem.concat(a, u8, &.{ input, ".patched" });
    defer a.free(output);
    const original = try source(input);
    const copy = try patch.Job.save(a, io, original, &.{entry}, output, null);
    defer copy.destroy();
    try copy.finish();
    try equal(0x4000, copy.shift);
    try equal(original.digest, (try source(input)).digest);
    const file = try tmp.dir.openFile(io, "main.patched", .{});
    defer file.close(io);
    try equal(copy.segment_address, try branchTarget(0x100004560, try readWord(file, 0x4560)));
    const idx = try scan.mapped(a, io, output, null);
    defer idx.deinit();
    try equal(0x4560, try patch.fileOffset(&idx, 0x100004560, try file.length(io)));
    try equal(copy.segment_offset, try patch.fileOffset(&idx, copy.segment_address, try file.length(io)));
}

fn coloredRow(t: *ui.Tester, text: []const u8, keyword: []const u8, color: ui.Color) bool {
    const start = std.mem.find(u8, text, keyword) orelse unreachable;
    for (t.ctx.nodes.items) |node| {
        if (node.content != .text or !std.mem.eql(u8, node.content.text.str, text)) continue;
        for (node.content.text.spans) |span| {
            if (span.start == start and span.end == start + keyword.len and std.meta.eql(span.color orelse continue, color)) return true;
        }
    }
    return false;
}

test "伪代码补丁 · 大函数滚动至编辑位置保留高亮，缺少图入口时自动加载反汇编并编译" {
    const v = @import("style.zig");
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1000, .height = 730, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    w.open(elf);
    try support.finish(&state, &t);
    try expect(w.jump("near_leaf"));
    try support.finish(&state, &t);
    w.switchTo(.pseudocode);
    try support.finish(&state, &t);
    w.openDialog(.pseudo_patch);
    try support.finish(&state, &t);
    const graph = w.cached(.graph) orelse return error.NoGraph;
    graph.truncated = true;
    graph.blocks = &.{};
    t.key(.escape);
    t.settle(0.1);
    if (w.pages.fetchRemove(.{ .kind = .assembly, .address = w.current.address })) |old| old.value.destroy();
    w.openDialog(.pseudo_patch);
    try support.finish(&state, &t);
    try expect(w.cached(.assembly) != null);
    const editor = &w.arm_edit.expression;
    try expect(t.shortcut(.{ .key = ui.Shortcut.enter, .ctrl = true }));
    t.settle(0.1);
    try expect(editor.unchanged and editor.job == null and w.dialog_error == null);
    try expect(t.containsText("原始汇编 · 只读") and t.containsText("原文未修改") and !t.hasText("应用"));
    try expect(t.containsText(w.cached(.assembly).?.instructions[0].bytes));
    try t.screenshot(".zig-cache/pseudo-original-preview.png");
    editor.name.set(".large");
    const top = "unsigned long long near_leaf(void) {";
    const tail = "    return result + 0x1234;";
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(a);
    try body.appendSlice(a, top ++ "\n    unsigned long long result = 0;\n");
    for (0..440) |_| try body.appendSlice(a, "    result += 1; // increment counter\n");
    try body.appendSlice(a, "    const char *name = \"Kuna\";\n    if (name[0] == 'K') result += 42;\n" ++ tail ++ "\n}");
    w.input.set(body.items);
    w.input.focus();
    w.input.want_caret = 0;
    t.settle(0.1);
    try expect(coloredRow(&t, top, "unsigned", v.mint));
    w.input.want_caret = body.items.len;
    t.settle(0.1);
    try expect(coloredRow(&t, tail, "return", v.accent));
    try expect(coloredRow(&t, tail, "0x1234", v.gold));
    try t.screenshot(".zig-cache/pseudo-large-editor.png");
    try compilePreview(&state, &t);
    if (w.dialog_error) |err| std.debug.print("{s} {s}\n", .{ err, editor.diagnostic.text() });
    try expect(editor.ready);
    const draft = editor.job.?.draft.?;
    try expect(draft.region.?.whole() and draft.region.?.moved());
    try equal(4, draft.size());
    editor.cancel();
    body.clearRetainingCapacity();
    for (0..2500) |_| try body.appendSlice(a, "    undefined8 local_value;\n");
    try body.appendSlice(a, tail);
    w.input.set(body.items);
    w.input.focus();
    w.input.want_caret = body.items.len;
    t.settle(0.1);
    try expect(coloredRow(&t, "    undefined8 local_value;", "undefined8", v.mint));
    try expect(coloredRow(&t, tail, "return", v.accent));
}

fn compilePreview(state: *State, t: *ui.Tester) !void {
    const w = &state.workspace;
    try expect(t.shortcut(.{ .key = ui.Shortcut.enter, .ctrl = true }));
    try expect(w.dialog == .pseudo_patch and (w.arm_edit.expression.job != null or w.dialog_error != null));
    for (0..500) |_| {
        t.frame();
        if (w.arm_edit.expression.ready or w.dialog_error != null) return;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    return error.PreviewTimeout;
}

const method = @import("method_compile.zig");
const code =
    \\int *compute(int *p, const int **values) {
    \\    if (p == NULL) return NULL;
    \\    *p = helper(**values);
    \\    p[1] = helper(*p + 4);
    \\    return p + 1;
    \\}
;

fn exportMethod(path: []const u8, ios: bool) !void {
    const src = try source(path);
    const mapping = try scan.mapped(a, io, path, null);
    defer mapping.deinit();
    const text = for (mapping.value) |r| {
        if (r.size >= 4 and std.mem.endsWith(u8, r.name, "text")) break r;
    } else return error.MissingCode;
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const original = try readWord(file, text.offset);
    const target = text.address + 8;
    const old = [_]u32{ original, try readWord(file, text.offset + 4) };
    const protected = region.landing(&old) != null;
    const request: method.Request = .{ .address = text.address, .owner = text.address, .original = old[0..if (protected) @as(usize, 2) else 1], .ios = ios, .name = ".custom", .delta = 16, .code = code, .symbols = &.{.{ .name = "helper", .address = target }}, .preamble = "int helper(int);\n" };
    const preview = try patch.Job.compileMethod(a, io, src, request);
    defer preview.destroy();
    preview.finish() catch |err| {
        std.debug.print("{s}: {s}\n", .{ path, preview.compiler_error.text() });
        return err;
    };
    const draft = preview.draft.?;
    const r = draft.region.?;
    try expect(r.whole() and r.moved());
    try equal(2, r.calls.len);
    try equal(r.delta + r.words.len * 4, r.end());
    const inline_region: region.Region = .{ .original = &(@as([region.limit]u32, @splat(region.nop))), .words = r.words, .method = r.method, .calls = r.calls };
    const inline_plan = try inline_region.placed(a, text.address, 0, 0);
    for (r.calls) |call| {
        const bl = inline_plan.site[call.index];
        try equal(0x94000000, bl & 0xfc000000);
        try equal(target, try branchTarget(text.address + call.index * 4, bl & 0x7fffffff));
    }
    try bad(error.TargetOutOfRange, inline_region.placed(a, text.address + 0x10000000, 0, 0));
    var invalid = inline_region;
    invalid.calls = &.{ r.calls[0], r.calls[0] };
    try bad(error.InvalidRegion, invalid.validate(text.address));
    invalid.calls = &.{.{ .index = r.words.len, .target = target }};
    try bad(error.InvalidRegion, invalid.validate(text.address));
    try std.testing.expectEqualStrings(code, r.method.?.code);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const output = try std.fs.path.join(a, &.{ dir, "edited" });
    defer a.free(output);
    const job = try patch.Job.save(a, io, src, &.{draft}, output, null);
    defer job.destroy();
    try job.finish();
    const out = try tmp.dir.openFile(io, "edited", .{});
    defer out.close(io);
    if (protected) try equal(region.landing(&old).?, try readWord(out, text.offset));
    const skip: u64 = if (protected) 4 else 0;
    try equal(job.segment_address + r.delta, try branchTarget(text.address + skip, try readWord(out, text.offset + skip)));
    for (r.words, 0..) |word, i| {
        const actual = try readWord(out, job.segment_offset + r.delta + 4 * i);
        if (word != 0x94000000) {
            try equal(word, actual);
        } else {
            try equal(0x94000000, actual & 0xfc000000);
            try equal(target, try branchTarget(job.segment_address + r.delta + 4 * i, actual & 0x7fffffff));
        }
    }
    try equal(original, try readWord(file, text.offset));
}

test "伪代码补丁 · 独立方法编译并写入 Android 和 iOS 映像，方法直接返回" {
    try exportMethod(android, false);
    try exportMethod(apple, true);
}

test "伪代码补丁 · 双平台接受反编译器生成的内存操作和 noinline" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const body =
        \\__attribute__((noinline)) unsigned f(unsigned *p) {
        \\    unsigned *q = __builtin_alloca(8);
        \\    __builtin_memset(q, 0, 8);
        \\    __builtin_memcpy(q, p, 4);
        \\    __builtin_memmove(q + 1, q, 4);
        \\    return q[1] + 1;
        \\}
    ;
    for ([_]bool{ false, true }) |ios| {
        var diag: method.Diagnostic = .{};
        const result = try method.compile(arena.allocator(), io, .{ .address = 4096, .owner = 4096, .original = &.{0xd65f03c0}, .ios = ios, .name = ".test", .delta = 0, .code = body }, &diag);
        try expect(memContains(result.assembly, "ldr") and memContains(result.assembly, "add"));
    }
}

test "伪代码补丁 · 拒绝外部依赖并定位编译错误" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var d: method.Diagnostic = .{};
    try bad(error.UnsupportedSource, method.validate("int f(void) {\n#include <x>\n}", &d));
    try equal(2, d.line);
    try equal(1, d.column);
    try bad(error.UnsupportedSource, method.validate("int f(void) {\n  __builtin_trap();\n}", &d));
    try equal(2, d.line);
    try equal(3, d.column);
    try expect(memContains(d.text(), "__builtin_trap"));
    try bad(error.UnsupportedSource, method.validate("__attribute__((constructor)) void f(void) {}", &d));
    try bad(error.UnsupportedSource, method.validate("void f(void) { __asm__(\"nop\"); }", &d));
    try method.validate("#define ADD_ONE(x) ((x) + 1)\n#if defined(__aarch64__)\nint f(int x) { return ADD_ONE(x); }\n#endif", &d);
    try method.validate("int f(void) {} int g(void) {}", &d);
    try method.validate("int f(int *p) { return *p; }", &d);
    try method.validate("int f(int (*fn)(int)) { return fn(0); }", &d);
    try bad(error.UnterminatedLiteral, method.validate("int f(void) { return \"oops; }", &d));
    var request: method.Request = .{ .address = 0, .owner = 0, .original = &.{0}, .ios = false, .name = ".test", .delta = 0, .code = "int f(int x) {\n  return missing + 1;\n}" };
    try bad(error.MethodCompileFailed, method.compile(arena.allocator(), io, request, &d));
    try equal(2, d.line);
    try equal(10, d.column);
    try expect(memContains(d.text(), "missing"));
    request.code = "int f(int x) { int g(int); return g(x); }";
    try bad(error.ExternalReference, method.compile(arena.allocator(), io, request, &d));
    try expect(memContains(d.text(), "函数 g"));
    request.code = "int f(const int *p) { return undeclared(p); }";
    try bad(error.MethodCompileFailed, method.compile(arena.allocator(), io, request, &d));
    try expect(memContains(d.text(), "undeclared"));
    request.code = "int f(int *p) { int (*op)(int) = (int (*)(int))p; return op(2); }";
    const indirect = try method.compile(arena.allocator(), io, request, &d);
    try expect(memContains(indirect.assembly, "blr"));
    request.code = "int f(void) { static int mutable; return ++mutable; }";
    const counter = try method.compile(arena.allocator(), io, request, &d);
    try std.testing.expectEqualSlices(u32, &.{0}, counter.data);
}

const extended =
    \\extern int counter;
    \\int strcmp(const char *, const char *);
    \\int compute(int (*cb)(int), const char *s) {
    \\    int step = strcmp(s, "Kuna{中文} /*ok*/") == 0 ? 3 : 5;
    \\    counter += cb(step);
    \\    return counter;
    \\}
;

test "伪代码补丁 · Android 和 iOS 的数据页地址、只读常量、回调和导入槽" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    for ([_]bool{ false, true }) |ios| {
        var diag: method.Diagnostic = .{};
        const result = try method.compile(arena.allocator(), io, .{ .ios = ios, .owner = 0x8000, .address = 0x8000, .original = &.{region.nop}, .name = ".comi", .delta = 0, .code = extended, .symbols = &.{ .{ .name = "counter", .address = 0x11234, .kind = .data }, .{ .name = "strcmp", .address = 0x20588, .kind = .slot } } }, &diag);
        const r: region.Region = .{ .original = &.{region.nop}, .words = result.words, .name = ".comi", .delta = 0xff4, .pool = result.pool, .calls = result.calls, .refs = result.refs, .method = .{ .owner = 0x8000, .whole = true, .code = extended } };
        try r.validate(0x8000);
        try expect(r.moved() and r.poolOffset() % 16 == 0);
        try expect(memContains(std.mem.sliceAsBytes(r.pool), "Kuna{中文} /*ok*/\x00"));
        try expect(memContains(result.assembly, "blr"));
        try equal(1, r.calls.len);
        const call = r.calls[0];
        const stub = call.stub.?;
        for ([_]u64{ 0x40000, 0x80000 }) |base| {
            const placed = try r.placed(arena.allocator(), 0x8000, base, 0);
            const pc = base + r.delta;
            try equal(pc + stub * 4, try branchTarget(pc + call.index * 4, placed.body[call.index] & 0x7fffffff));
            try equal(0xf9400210 | (0x588 / 8 << 10), placed.body[stub + 1]);
            try equal(0xd61f0200, placed.body[stub + 2]);
            var seen: u3 = 0;
            for (result.refs) |ref| {
                const word = placed.body[ref.index];
                const target: u64 = switch (ref.target.location) {
                    .code, .data, .binding => return error.UnexpectedCode,
                    .image => 0x11234,
                    .slot => 0x20588,
                    .pool => base + r.poolOffset(),
                };
                switch (ref.kind) {
                    .page => {
                        const imm: i21 = @bitCast(@as(u21, @truncate(((word >> 5) & 0x7ffff) << 2 | (word >> 29 & 3))));
                        try equal(@as(i128, target >> 12), @as(i128, (pc + ref.index * 4) >> 12) + imm);
                        seen |= switch (ref.target.location) {
                            .pool => @as(u3, 1),
                            .slot => @as(u3, 2),
                            else => @as(u3, 4),
                        };
                    },
                    .got, .offset => if (ref.target.location != .slot) {
                        try equal(0x91000000, word & 0xffc00000);
                        try equal(target & 4095, (word >> 10) & 4095);
                    },
                    else => return error.UnexpectedKind,
                }
            }
            try equal(7, seen);
        }
    }
}

test "伪代码补丁 · 浮点和栈参数、自定义结构体、只读数组与回调" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var diag: method.Diagnostic = .{};
    const draft =
        \\typedef struct { double scale; } Weight;
        \\double compute(Weight *w, int a, int b, int c, int d, int e, int f, int g, int h, int (*accept)(int)) {
        \\    static const double values[] = { 1.75, -2.25, 3.125, 0.875 };
        \\    return w->scale * values[accept(a+b+c+d+e+f+g+h) & 3];
        \\}
    ;
    for ([_]bool{ false, true }) |ios| {
        const compiled = try method.compile(arena.allocator(), io, .{ .ios = ios, .owner = 0x4000, .address = 0x4000, .original = &.{region.nop}, .name = ".comi", .delta = 0, .code = draft }, &diag);
        try expect(memContains(compiled.assembly, "blr") and memContains(compiled.assembly, "fmul"));
        const r: region.Region = .{ .original = &.{region.nop}, .words = compiled.words, .name = ".comi", .pool = compiled.pool, .refs = compiled.refs, .method = .{ .owner = 0x4000, .whole = true, .code = draft } };
        try r.validate(0x4000);
        const placed = try r.placed(arena.allocator(), 0x4000, 0xc000, 0);
        try equal(0xc000, try branchTarget(0x4000, placed.site[0]));
        try expect(memContains(std.mem.sliceAsBytes(r.pool), &std.mem.toBytes(@as(f64, 3.125))));
    }
}

fn memContains(s: []const u8, value: []const u8) bool {
    return std.mem.find(u8, s, value) != null;
}
