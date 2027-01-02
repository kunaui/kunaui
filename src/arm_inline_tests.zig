const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const support = @import("test_support.zig");
const kuna = @import("kuna.zig");
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const fixtures = @import("config").root ++ "/tests/fixtures/";
const elf = fixtures ++ "field-offset-pointers/fields_aarch64.so";

fn start(s: *State, t: *ui.Tester, path: []const u8, name: []const u8) !void {
    try t.init(a, .init(s, State.view), .{ .width = 1280, .height = 800, .scale = 1 });
    errdefer t.deinit();
    s.workspace.open(path);
    try support.finish(s, t);
    try expect(s.workspace.jump(name));
    try support.finish(s, t);
}

fn begin(t: *ui.Tester) !void {
    try expect(t.shortcut(.{ .key = 'e', .alt = true }));
    t.settle(0.1);
}

fn preview(s: *State, t: *ui.Tester) !void {
    for (0..500) |_| {
        t.frame();
        if (s.workspace.arm_edit.job == null) {
            t.settle(0.1);
            try expect(s.workspace.dialog == .arm_edit and s.workspace.arm_edit.line.target == null);
            return;
        }
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    return error.Timeout;
}

test "伪代码补丁 · Alt+Shift+E 居中当前行，重新打开时按首尾边界定位" {
    var s = State.init(a, io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try start(&s, &t, elf, "near_leaf");
    defer t.deinit();
    const w = &s.workspace;
    const addr = w.current.address;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(a);
    try source.appendSlice(a, "int near_leaf(int x) {\n");
    for (1..101) |i| try source.print(a, "    x = x + {d};\n", .{i});
    try source.appendSlice(a, "    return x;\n}");
    const data = try std.json.Stringify.valueAlloc(a, .{ .functions = .{.{ .code = source.items, .tokens = [_]@import("source.zig").Token{} }} }, .{});
    defer a.free(data);
    const page = try kuna.Snapshot.restore(a, .{ .path = elf, .kind = .pseudocode, .address = addr }, data);
    if (try w.pages.fetchPut(a, .{ .kind = .pseudocode, .address = addr }, page)) |old| old.value.destroy();
    w.switchTo(.pseudocode);
    try support.finish(&s, &t);
    for ([_]usize{ 65, 0, 102, 35 }) |line| {
        @import("pseudocode.zig").selectLine(w, page, line, null);
        try expect(t.shortcut(.{ .alt = true, .shift = true, .key = 'e' }));
        try support.finish(&s, &t);
        const box = t.ctx.rects.get(w.input.last_id) orelse return error.MissingEditor;
        const caret = (t.ctx.focused_text orelse return error.MissingCaret).caret_rect;
        const center = caret.y + caret.h / 2;
        try expect(center >= box.y and center <= box.y + box.h);
        if (line == 0) {
            try expect(center < box.y + caret.h);
        } else if (line == 102) {
            try expect(center > box.y + box.h - caret.h);
        } else {
            try expect(@abs(center - (box.y + box.h / 2)) <= caret.h / 2 + 1);
            const edit = t.ctx.edits.getPtr(w.input.last_id) orelse return error.MissingCaret;
            try equal(page.lines[line][4..], w.input.text()[@min(edit.caret, edit.anchor)..@max(edit.caret, edit.anchor)]);
            if (line == 65) try t.screenshot(".zig-cache/pseudo-centered.png");
        }
        t.key(.escape);
        t.settle(0.1);
    }
}

test "伪代码补丁 · Alt+E 从带缩进的下标开始编辑，预览报错保留插入点" {
    var s = State.init(a, io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try start(&s, &t, elf, "near_leaf");
    defer t.deinit();
    const w = &s.workspace;
    const prefix = "if (dat_1011d3564 <= ((float *)&v40)[";
    const suffix = "]) {";
    const indent = "        ";
    const raw = indent ++ prefix ++ "1" ++ suffix;
    const addr = w.current.address;
    const page = try kuna.Snapshot.restore(a, .{ .path = elf, .kind = .pseudocode, .address = addr },
        \\{"functions":[{"code":"void near_leaf(void) {\n        if (dat_1011d3564 <= ((float *)&v40)[1]) {\n        }\n}","tokens":[]}]}
    );
    if (try w.pages.fetchPut(a, .{ .kind = .pseudocode, .address = addr }, page)) |old| old.value.destroy();
    w.switchTo(.pseudocode);
    try support.finish(&s, &t);
    const rect = t.findText(raw) orelse return error.MissingSourceLine;
    const x = rect.x + ui.measureText(&t.ctx, indent ++ prefix, w.fonts.active.source.style(), null).w + 1;
    t.click(x, rect.y + rect.h / 2);
    try begin(&t);
    t.key(.right);
    t.key(.backspace);
    t.typeText("2");
    try equal(prefix ++ "2" ++ suffix, w.arm_edit.line.input.text());
    t.key(.enter);
    try support.finish(&s, &t);
    try expect(w.dialog == .pseudo_patch and w.dialog_error != null and w.arm_edit.expression.job == null);
    try t.screenshot(".zig-cache/pseudo-index-caret.png");
    t.typeText("0");
    try equal(prefix ++ "20" ++ suffix, w.input.text());
}

const prefix_float = "if (dat_1011d3564 <= ((float *)&v40)[";
const after_index = "]) {";

fn indexPage(address: u64, prefix: []const u8, shared: bool) !*kuna.Snapshot {
    const tokens = [_]@import("source.zig").Token{
        .{ .kind = "text", .text = prefix },
        .{ .kind = "constant", .text = "1", .address = address },
        .{ .kind = "text", .text = after_index },
        .{ .kind = "newline", .text = "\n" },
        .{ .kind = "text", .text = "}" },
    };
    const body = try std.mem.concat(a, u8, &.{ prefix, "1", after_index, "\n}" });
    defer a.free(body);
    const data = try std.json.Stringify.valueAlloc(a, .{ .functions = .{.{ .code = body, .tokens = tokens, .line_mappings = .{
        .{ .line_number = 1, .addresses = .{ address, address + 4 } },
        .{ .line_number = 2, .addresses = .{if (shared) address else address + 8} },
    } }} }, .{});
    defer a.free(data);
    return kuna.Snapshot.restore(a, .{ .path = elf, .kind = .pseudocode, .address = address }, data);
}

fn indexGraph(address: u64, bytes: []const u8) !*kuna.Snapshot {
    const data = try std.json.Stringify.valueAlloc(a, .{ .complete = true, .blocks = .{.{ .start = address, .successors = [_]kuna.Edge{}, .instructions = .{
        .{ .address = address, .bytes = bytes, .mnemonic = "ldr", .operands = "s1, [sp, #36]" },
        .{ .address = address + 4, .bytes = "0020211e", .mnemonic = "fcmp", .operands = "s0, s1" },
        .{ .address = address + 8, .bytes = "c0035fd6", .mnemonic = "ret", .operands = "" },
    } }} }, .{});
    defer a.free(data);
    return kuna.Snapshot.restore(a, .{ .path = elf, .kind = .graph, .address = address }, data);
}

test "伪代码补丁 · 浮点下标校验指令宽度、分量、共享地址和偏移边界" {
    const resolve = @import("arm_subscript.zig").resolve;
    const bad = std.testing.expectError;
    const page = try indexPage(4096, prefix_float, false);
    defer page.destroy();
    const shared = try indexPage(4096, prefix_float, true);
    defer shared.destroy();
    const to_two = prefix_float ++ "2" ++ after_index;
    const lane = try indexGraph(4096, "40040c5e");
    defer lane.destroy();
    const edit = (try resolve(page, lane, 0, to_two)).?;
    try expect(edit.after == 0x5e140440);
    var buf: [96]u8 = undefined;
    try equal("mov s0, v2.s[2]", @import("arm_expression.zig").describe(&buf, edit.after));
    try bad(error.SharedInstruction, resolve(shared, lane, 0, to_two));
    try bad(error.IndexOutOfRange, resolve(page, lane, 0, prefix_float ++ "4" ++ after_index));
    try expect(try resolve(page, lane, 0, prefix_float ++ "2] + 1) {") == null);
    const mismatch = try indexGraph(4096, "4004145e");
    defer mismatch.destroy();
    try bad(error.UnprovenMapping, resolve(page, mismatch, 0, to_two));
    const unscaled = try indexGraph(4096, "a3035ffc");
    defer unscaled.destroy();
    try bad(error.UnprovenMapping, resolve(page, unscaled, 0, to_two));
    const double = try indexPage(4096, "if (((double *)p)[", false);
    defer double.destroy();
    const updated = (try resolve(double, unscaled, 0, "if (((double *)p)[0x2]) {")).?;
    try expect(updated.after == 0xfc5f83a3);
    try equal("ldur d3, [x29, #-8]", @import("arm_expression.zig").describe(&buf, updated.after));
    try bad(error.IndexOutOfRange, resolve(double, unscaled, 0, "if (((double *)p)[50]) {"));
    const overflow = try indexGraph(4096, "e1ff7fbd");
    defer overflow.destroy();
    try bad(error.IndexOutOfRange, resolve(page, overflow, 0, to_two));
}

test "伪代码补丁 · 68 字节多块函数原地替换，拒绝共享、空洞与未解析边" {
    const site = @import("arm_site.zig");
    const regions = @import("arm_region.zig");
    const f: kuna.Function = .{ .name = "choose", .address = 4096, .size = 68 };
    var ins: [17]kuna.Instruction = undefined;
    for (&ins, 0..) |*item, i| item.* = .{ .address = 4096 + i * 4, .bytes = "1f2003d5", .mnemonic = "nop", .operands = "" };
    ins[0].bytes = "00010034";
    ins[7].bytes = "c0035fd6";
    ins[16].bytes = "c0035fd6";
    var blocks = [_]kuna.Block{
        .{ .start = 4128, .instructions = ins[8..], .successors = &.{} },
        .{ .start = 4096, .instructions = ins[0..1], .successors = &.{ .{ .kind = "true", .target = 4128 }, .{ .kind = "false", .target = 4100 } } },
        .{ .start = 4100, .instructions = ins[1..8], .successors = &.{} },
    };
    var g: kuna.Snapshot = .{ .arena = .init(a), .request = .{ .kind = .graph, .address = 4096, .path = "choose" }, .blocks = &blocks };
    defer g.arena.deinit();
    var buf: [regions.limit]u32 = undefined;
    const original = try site.methodSite(&g, f, &.{f}, &buf);
    try expect(original.len == 17);
    const shorter: regions.Region = .{ .method = .{ .owner = 4096, .code = "int choose(void){return 1;}", .whole = true }, .original = original, .words = &.{ 0x52800020, 0xd65f03c0 } };
    try shorter.validate(4096);
    const placed = try shorter.placed(a, 4096, 0, 0);
    try expect(!shorter.moved() and placed.site[0] == 0x52800020 and placed.site[1] == 0xd65f03c0);
    for (placed.site[2..17]) |word| try expect(word == regions.nop);
    var full = shorter;
    var words: [17]u32 = original[0..17].*;
    words[0] = regions.nop;
    full.words = &words;
    try full.validate(4096);
    try expect(!full.moved());
    try expect((try site.methodSite(&g, f, &.{.{ .address = 4128, .name = "other" }}, &buf)).len == 1);
    blocks[0].instructions = ins[9..];
    try expect((try site.methodSite(&g, f, &.{}, &buf)).len == 1);
    blocks[0].instructions = ins[8..];
    blocks[1].successors = &.{.{ .kind = "indirect" }};
    try expect((try site.methodSite(&g, f, &.{}, &buf)).len == 1);
}

test "伪代码补丁 · Mach-O 的 F5 按保存的机器码重建，忽略编辑稿中已消除的循环" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(fixtures ++ "macho-lc-main/c-arm64-apple-stripped", tmp.dir, "main", io, .{});
    const path = try tmp.dir.realPathFileAlloc(io, "main", a);
    defer a.free(path);
    var s = State.init(a, io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try start(&s, &t, path, "0x100000560");
    defer t.deinit();
    const w = &s.workspace;
    w.switchTo(.pseudocode);
    try support.finish(&s, &t);
    const addr = w.current.address;
    const file = try tmp.dir.openFile(io, "main", .{});
    defer file.close(io);
    var original: [2]u32 = undefined;
    try expect(try file.readPositionalAll(io, std.mem.sliceAsBytes(&original), 0x560) == 8);
    const words = [_]u32{ 0x52800020, 0xd65f03c0 };
    const region = @import("arm_region.zig");
    w.arm_edit.patches.save(w, addr, .{
        .address = addr,
        .offset = 0x560,
        .before = region.bytes(original[0]),
        .after = region.bytes(words[0]),
        .text = "return 1;",
        .region = .{ .original = &original, .words = &words, .method = .{
            .owner = addr,
            .whole = true,
            .code = "int main(int n) { while (n > 0) --n; return 1; }",
        } },
    });
    try support.finish(&s, &t);
    const result = w.page().?;
    try expect(result.patch_origin != null and result.request.address == addr);
    try expect(std.mem.find(u8, result.code, "return 1;") != null and std.mem.find(u8, result.code, "while") == null);
    try expect(result.sourceLine(addr) != null or result.sourceLine(addr + 4) != null);
    try t.screenshot(".zig-cache/macho-patched-f5.png");
}

test "伪代码补丁 · return v1 改成常量，在缺失独占映射时展示整函数原地预览" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(elf, tmp.dir, "leaf.so", io, .{});
    const path = try tmp.dir.realPathFileAlloc(io, "leaf.so", a);
    defer a.free(path);
    var s = State.init(a, io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try start(&s, &t, path, "near_leaf");
    defer t.deinit();
    const w = &s.workspace;
    const addr = w.current.address;
    const page = try kuna.Snapshot.restore(a, .{ .path = elf, .kind = .pseudocode, .address = addr },
        \\{"functions":[{"code":"int near_leaf(int x) {\n    int v1 = x + 2; if (x) v1 = x;\n    return v1;\n}","tokens":[]}]}
    );
    if (try w.pages.fetchPut(a, .{ .kind = .pseudocode, .address = addr }, page)) |old| old.value.destroy();
    w.switchTo(.pseudocode);
    try support.finish(&s, &t);
    @import("pseudocode.zig").selectLine(w, page, 2, null);
    try begin(&t);
    t.typeText("return 1;");
    t.key(.enter);
    try waitDraft(&s, &t);
    const job = w.arm_edit.expression.job.?;
    const r = job.draft.?.region.?;
    try expect(r.whole() and !r.moved() and r.name.len == 0 and t.containsText("无需段名"));
    try std.testing.expectEqualSlices(u32, &.{ 0x52800020, 0xd65f03c0 }, r.words);
    try expect(w.arm_edit.patches.rows.items.len == 0);
    try t.screenshot(".zig-cache/return-in-place.png");
    const count = r.original.len;
    try t.clickText("应用");
    try support.finish(&s, &t);
    try expect(t.shortcut(.{ .key = '\\', .ctrl = true }));
    try support.finish(&s, &t);
    try expect(w.panels.split(w.current));
    const view = w.cached(.assembly).?;
    try equal("20008052", view.instructions[0].bytes);
    try equal("ret", view.instructions[1].mnemonic);
    try expect(count > 2);
    for (view.instructions[2..count]) |ins| {
        try equal("nop", ins.mnemonic);
        try equal("1f2003d5", ins.bytes);
    }
    const lifted = w.cached(.pseudocode).?;
    try expect(lifted.patch_origin != null and lifted.index.tokens.len != 0);
    try expect(std.mem.find(u8, lifted.code, "return 1;") != null or std.mem.find(u8, lifted.code, "return 0x1;") != null);
    try expect(std.mem.find(u8, lifted.code, "v1") == null and std.mem.find(u8, lifted.code, "if (") == null);
    try expect(lifted.sourceLine(addr) != null or lifted.sourceLine(addr + 4) != null);
    try expect(t.containsText("return") and t.containsText("nop") and !t.containsText("v1 = x"));
    const compiled = try a.dupe(u8, lifted.code);
    defer a.free(compiled);
    try t.screenshot(".zig-cache/return-applied-split.png");
    const history = @import("edit_history.zig");
    history.run(w, false);
    try support.finish(&s, &t);
    try equal("    return v1;", w.cached(.pseudocode).?.lines[2]);
    try expect(w.cached(.assembly) == w.originalPage(.assembly));
    history.run(w, true);
    try support.finish(&s, &t);
    try equal(compiled, w.cached(.pseudocode).?.code);
    try equal("20008052", w.cached(.assembly).?.instructions[0].bytes);
    const db = try a.dupe(u8, w.database_path.text());
    defer a.free(db);
    w.open(db);
    try support.finish(&s, &t);
    try equal(compiled, w.cached(.pseudocode).?.code);
    try expect(t.shortcut(.{ .alt = true, .shift = true, .key = 'e' }));
    try support.finish(&s, &t);
    try expect(std.mem.find(u8, w.input.text(), "if (x)") != null);
}

fn waitDraft(s: *State, t: *ui.Tester) !void {
    try support.finish(s, t);
    const w = &s.workspace;
    for (0..500) |_| {
        t.frame();
        if (w.arm_edit.expression.ready) return t.settle(0.1);
        if (w.dialog_error) |err| {
            std.debug.print("{s} {s}\n", .{ err, w.arm_edit.expression.diagnostic.text() });
            return error.PreviewFailed;
        }
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    return error.Timeout;
}

test "伪代码补丁 · Alt+E 条件下标只改一条加载，导出保留比较和后续指令" {
    const patch = @import("arm_patch.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(elf, tmp.dir, "test.so", io, .{});
    const path = try tmp.dir.realPathFileAlloc(io, "test.so", a);
    defer a.free(path);
    var s = State.init(a, io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try start(&s, &t, elf, "near_leaf");
    defer t.deinit();
    const w = &s.workspace;
    const address = w.current.address;
    const index = try @import("byte_scan.zig").mapped(a, io, path, null);
    defer index.deinit();
    const before = [_]u32{ 0xbd4027e1, 0x1e212000, 0xd65f03c0 };
    const offset = blk: {
        const file = try tmp.dir.openFile(io, "test.so", .{ .mode = .read_write });
        defer file.close(io);
        const start_at = try patch.fileOffset(&index, address, try file.length(io));
        for (before, 0..) |word, i| try file.writePositionalAll(io, &@import("arm_region.zig").bytes(word), start_at + i * 4);
        break :blk start_at;
    };
    w.open(path);
    try support.finish(&s, &t);
    try expect(w.jump("near_leaf"));
    try support.finish(&s, &t);
    const page = try indexPage(address, prefix_float, false);
    if (try w.pages.fetchPut(a, .{ .kind = .pseudocode, .address = address }, page)) |old| old.value.destroy();
    const graph = try indexGraph(address, "e12740bd");
    if (try w.pages.fetchPut(a, .{ .kind = .graph, .address = address }, graph)) |old| old.value.destroy();
    w.switchTo(.pseudocode);
    try support.finish(&s, &t);
    @import("pseudocode.zig").selectLine(w, page, 0, address);
    try begin(&t);
    t.typeText(prefix_float ++ "2" ++ after_index);
    t.key(.enter);
    try waitDraft(&s, &t);
    try expect(t.containsText("ldr s1, [sp, #36]") and t.containsText("ldr s1, [sp, #40]"));
    try t.screenshot(".zig-cache/pseudo-index-preview.png");
    const draft = w.arm_edit.expression.job.?.draft.?;
    try expect(!draft.region.?.whole() and draft.size() == 4 and draft.address == address);
    const out = try std.mem.concat(a, u8, &.{ path, ".out" });
    defer a.free(out);
    const src = patch.Source.from(w.inventory.?).?;
    const copy = try patch.Job.save(a, io, src, &.{draft}, out, null);
    defer copy.destroy();
    try copy.finish();
    const file = try tmp.dir.openFile(io, "test.so.out", .{});
    defer file.close(io);
    var bytes: [12]u8 = undefined;
    try expect(try file.readPositionalAll(io, &bytes, offset) == 12);
    try expect(std.mem.readInt(u32, bytes[0..4], .little) == 0xbd402be1);
    try expect(std.mem.readInt(u32, bytes[4..8], .little) == before[1] and std.mem.readInt(u32, bytes[8..12], .little) == before[2]);
    try std.testing.expectEqual(src.digest, try kuna.fingerprint(io, path, src.stamp));
    const history = @import("edit_history.zig");
    try t.clickText("应用");
    try support.finish(&s, &t);
    const regenerated = try a.dupe(u8, w.page().?.code);
    defer a.free(regenerated);
    try expect(w.page().?.patch_origin != null and std.mem.find(u8, regenerated, "near_leaf") != null);
    try expect(std.mem.find(u8, regenerated, prefix_float) == null);
    try expect(std.mem.find(u8, w.arm_edit.patches.method(address).?.region.?.method.?.code, prefix_float ++ "2" ++ after_index) != null);
    try equal("e12b40bd", w.cached(.assembly).?.instructions[0].bytes);
    try equal("s1, [sp, #40]", w.cached(.assembly).?.instructions[0].operands);
    try expect(w.edits.past.len == 1 and w.edits.future.len == 0);
    try t.screenshot(".zig-cache/pseudo-applied.png");
    w.openDialog(.edit_history);
    t.settle(0.1);
    try expect(t.hasText("伪代码补丁"));
    try t.screenshot(".zig-cache/pseudo-history.png");
    try t.clickText("撤销此步");
    try support.finish(&s, &t);
    try expect(w.arm_edit.patches.rows.items.len == 0 and w.edits.future.len == 1);
    try equal(prefix_float ++ "1" ++ after_index, w.page().?.lines[0]);
    try equal("e12740bd", w.cached(.assembly).?.instructions[0].bytes);
    const db = try a.dupe(u8, w.database_path.text());
    defer a.free(db);
    w.open(db);
    try support.finish(&s, &t);
    try expect(w.edits.past.len == 0 and w.edits.future.len == 1);
    history.run(w, true);
    try support.finish(&s, &t);
    try expect(w.edits.past.len == 1 and w.edits.future.len == 0);
    try equal(regenerated, w.cached(.pseudocode).?.code);
    w.arm_edit.patches.save(w, address, null);
    try support.finish(&s, &t);
    try equal("e12740bd", w.cached(.assembly).?.instructions[0].bytes);
    try equal(prefix_float ++ "1" ++ after_index, w.cached(.pseudocode).?.lines[0]);
    try expect(w.edits.past.len == 2 and w.edits.past.at(0).patch.?.after == null);
    history.run(w, false);
    try support.finish(&s, &t);
    try equal("e12b40bd", w.cached(.assembly).?.instructions[0].bytes);
    try equal(regenerated, w.cached(.pseudocode).?.code);
}

test "伪代码补丁 · 无独立映射时保留单行草稿并显式预览整函数" {
    var s = State.init(a, io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try start(&s, &t, elf, "near_leaf");
    defer t.deinit();
    const w = &s.workspace;
    const addr = w.current.address;
    const page = try kuna.Snapshot.restore(a, .{ .path = elf, .kind = .pseudocode, .address = addr },
        \\{"functions":[{"code":"int near_leaf(float *p) {\n    if (p[1] > 0) {\n        return 3;\n    }\n    return 0;\n}","tokens":[]}]}
    );
    if (try w.pages.fetchPut(a, .{ .kind = .pseudocode, .address = addr }, page)) |old| old.value.destroy();
    w.switchTo(.pseudocode);
    try support.finish(&s, &t);
    @import("pseudocode.zig").selectLine(w, page, 1, null);
    try begin(&t);
    t.typeText("if (p[2] > 0) {");
    t.key(.enter);
    try support.finish(&s, &t);
    const editor = &w.arm_edit.expression;
    try expect(editor.job == null and t.hasText("整函数编译预览") and !t.hasText("应用"));
    const name = t.ctx.rects.get(editor.name.last_id) orelse return error.MissingSegmentField;
    t.click(name.x + name.w / 2, name.y + name.h / 2);
    t.typeText(".test");
    try t.clickText("整函数编译预览");
    try waitDraft(&s, &t);
    try equal("int near_leaf(float *p) {\n    if (p[2] > 0) {\n        return 3;\n    }\n    return 0;\n}", w.input.text());
    try expect(editor.line_number == null and editor.job.?.draft.?.region.?.whole());
    try expect(t.containsText("ldr") and t.containsText("整方法") and w.arm_edit.patches.rows.items.len == 0);
    try t.screenshot(".zig-cache/pseudo-index-whole.png");
}

test "ARM64 行内汇编 · 窄窗定位、文本键、取消、失焦与导航" {
    var s = State.init(a, io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try start(&s, &t, elf, "near_leaf");
    defer t.deinit();
    const w = &s.workspace;
    const line = &w.arm_edit.line;
    const first = w.selected_address;
    const second = w.page().?.instructions[1].address;
    t.resize(390, 680);
    t.settle(0.1);
    try begin(&t);
    const id = line.input.last_id;
    const rect = t.ctx.rects.get(id) orelse return error.MissingInlineField;
    var buf: [16]u8 = undefined;
    const addr = t.findText(try std.fmt.bufPrint(&buf, "{x:0>8}", .{first})) orelse return error.MissingAddress;
    try expect(t.ctx.focus == id and rect.x > addr.x + addr.w and rect.x + rect.w <= 390 and rect.w > 80);
    try expect(rect.y < addr.y + addr.h and rect.y + rect.h > addr.y);
    t.typeText("j");
    t.typeText("k");
    t.key(.left);
    t.typeText(";");
    try equal("j;k", line.input.text());
    try expect(w.dialog == null and w.selected_address == first);
    t.key(.escape);
    t.settle(0.1);
    try expect(w.dialog == null and w.current.kind == .assembly and w.selected_address == first and line.target == null);
    try begin(&t);
    t.typeText("nop");
    t.ctx.window_focused = false;
    t.frame();
    t.ctx.window_focused = true;
    try expect(line.target == null and t.ctx.focus != id);
    try begin(&t);
    t.typeText("nop");
    try t.clickText(try std.fmt.bufPrint(&buf, "{x:0>8}", .{second}));
    t.settle(0.1);
    try expect(w.selected_address == second and line.target == null);
    try begin(&t);
    t.typeText("nop");
    try expect(t.shortcut(.{ .key = 'e', .ctrl = true, .shift = true }));
    t.settle(0.1);
    try expect(w.dialog == .arm_edit and line.target == null and w.arm_edit.preview == null);
    try equal(w.arm_edit.original.text(), w.input.text());
    t.key(.escape);
    try begin(&t);
    t.typeText("nop");
    try expect(t.shortcut(.{ .key = ui.Shortcut.f(5) }));
    try support.finish(&s, &t);
    try expect(w.current.kind == .pseudocode and line.target == null and w.dialog == null);
    try expect(w.arm_edit.job == null and w.arm_edit.patches.rows.items.len == 0);
}

test "ARM64 行内汇编 · 无效指令不能暂存，回车预览后只保存数据库" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.Io.Dir.cwd().copyFile(elf, tmp.dir, "source.so", io, .{});
    const path = try tmp.dir.realPathFileAlloc(io, "source.so", a);
    defer a.free(path);
    const database = try std.mem.concat(a, u8, &.{ path, ".kdb" });
    defer a.free(database);
    var s = State.init(a, io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try start(&s, &t, path, "near_leaf");
    defer t.deinit();
    const w = &s.workspace;
    const first = w.selected_address;
    const digest = w.inventory.?.digest.?;
    const stamp = w.inventory.?.request.stamp.?;
    const patches = &w.arm_edit.patches;
    try begin(&t);
    t.typeText("nop;ret");
    t.key(.enter);
    try preview(&s, &t);
    try equal("nop;ret", w.input.text());
    try expect(w.dialog_error != null and w.arm_edit.preview == null and !t.hasText("应用"));
    try expect(patches.rows.items.len == 0 and w.database == null);
    t.key(.escape);
    try begin(&t);
    t.textOps(&.{ .{ .insert = "mov w2, #1" }, .{ .command = .insert_newline } });
    try preview(&s, &t);
    try expect(w.dialog_error == null and t.hasText("02 FC 4F B9") and t.hasText("22 00 80 52"));
    try expect(patches.rows.items.len == 0 and w.database == null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "source.so.kdb", .{}));
    try expect(!t.hasText("项目数据库") and !t.hasText("保存到数据库"));
    try t.clickText("应用");
    try support.finish(&s, &t);
    try expect(w.dialog == null and t.containsText("已修改"));
    try equal("mov", w.page().?.instructions[0].mnemonic);
    try equal("w2, #1", w.page().?.instructions[0].operands);
    try equal(database, w.database_path.text());
    try begin(&t);
    try equal("mov w2, #1", w.arm_edit.line.input.text());
    t.typeText("nop");
    try expect(t.shortcut(.{ .key = ui.Shortcut.enter }));
    try preview(&s, &t);
    try expect(t.hasText("1F 20 03 D5"));
    t.key(.escape);
    try equal("mov w2, #1", patches.find(first).?.text);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "source.so.patched", .{}));
    try std.testing.expectEqualSlices(u8, &digest, &try kuna.fingerprint(io, path, stamp));
    try tmp.dir.rename("source.so", tmp.dir, "detached", io);
    w.open(database);
    try support.finish(&s, &t);
    try expect(w.offline and patches.rows.items.len == 1);
    const saved = patches.find(first) orelse return error.MissingPatch;
    try equal("mov w2, #1", saved.text);
    try std.testing.expectEqualSlices(u8, &.{ 0x22, 0x00, 0x80, 0x52 }, &saved.after);
    _ = t.shortcut(.{ .key = 'e', .alt = true });
    t.settle(0.1);
    try expect(w.arm_edit.line.target == null and w.dialog == null);
}

test "ARM64 行内汇编 · 合并 ADRL 仍按选中地址预览第二条指令" {
    var s = State.init(a, io);
    defer s.deinit();
    var t: ui.Tester = undefined;
    try start(&s, &t, fixtures ++ "android-jni/aarch64-linux-android.so", "ordinary_lookup");
    defer t.deinit();
    const w = &s.workspace;
    try expect(t.shortcut(.{ .key = '1', .ctrl = true }));
    try expect(t.shortcut(.{ .key = 'a', .ctrl = true, .alt = true }));
    t.settle(0.1);
    try t.clickText("000048b4");
    try expect(t.shortcut(.{ .key = 'a', .ctrl = true, .alt = true }));
    try support.finish(&s, &t);
    try expect(t.hasText("ADRL") and !t.hasText("000048b4"));
    try begin(&t);
    try expect(t.hasText("+4 →"));
    t.typeText("nop");
    t.key(.enter);
    try preview(&s, &t);
    try expect(w.arm_edit.source.?.address == 0x48b4 and t.hasText("1F 20 03 D5"));
}
