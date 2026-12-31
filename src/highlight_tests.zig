const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const kuna = @import("kuna.zig");
const v = @import("style.zig");
const expect = std.testing.expect;
const a = std.testing.allocator;

const instructions =
    \\[{"address":4096,"bytes":"90","mnemonic":"add","operands":"eax, ebx"},
    \\ {"address":4097,"bytes":"90","mnemonic":"inc","operands":"rax"},
    \\ {"address":4098,"bytes":"90","mnemonic":"dec","operands":"rbx"},
    \\ {"address":4099,"bytes":"c3","mnemonic":"ret","operands":""}]
;

// 前两处使用共享地址，第三行映射另一个无精确标记的地址。最后一行刻意缺失对应映射。
const source =
    \\{"functions":[{"code":"int left;\nint right;\nleft + right;\nleft - left;\nreturn right;\nuse(right);\nbad(left);","tokens":[
    \\ {"kind":"type","text":"int "},{"kind":"variable","decl":"local","variable":1,"text":"left"},{"kind":"operator","text":";"},{"kind":"newline","text":"\n"},
    \\ {"kind":"type","text":"int "},{"kind":"variable","decl":"local","variable":2,"text":"right"},{"kind":"operator","text":";"},{"kind":"newline","text":"\n"},
    \\ {"kind":"variable","variable":1,"text":"left","address":4096},{"kind":"operator","text":" + "},{"kind":"variable","variable":2,"text":"right","address":4096},{"kind":"operator","text":";"},{"kind":"newline","text":"\n"},
    \\ {"kind":"variable","variable":1,"text":"left","address":4097},{"kind":"operator","text":" - "},{"kind":"variable","variable":1,"text":"left","address":4097},{"kind":"operator","text":";"},{"kind":"newline","text":"\n"},
    \\ {"kind":"keyword","text":"return "},{"kind":"variable","variable":2,"text":"right","address":4098},{"kind":"operator","text":";"},{"kind":"newline","text":"\n"},
    \\ {"kind":"text","text":"use("},{"kind":"variable","variable":2,"text":"right","address":4096},{"kind":"operator","text":");"},{"kind":"newline","text":"\n"},
    \\ {"kind":"text","text":"bad("},{"kind":"variable","variable":1,"text":"left","address":4098},{"kind":"operator","text":");"}],
    \\ "line_mappings":[{"line_number":3,"addresses":[4096,4099]},{"line_number":4,"addresses":[4097]},{"line_number":5,"addresses":[4098]},{"line_number":6,"addresses":[4096]},{"line_number":7,"addresses":[4099]}]}]}
;

fn setup(state: *State, kind: kuna.Kind) !void {
    const w = &state.workspace;
    w.inventory = try kuna.Snapshot.restore(a, .{ .path = "split.bin", .kind = .functions },
        \\{"functions":[{"name":"choose","address":4096,"size":4}]}
    );
    for ([_]kuna.Kind{ .assembly, .pseudocode, .graph }) |page_kind| {
        const payload: []const u8 = switch (page_kind) {
            .assembly => "{\"instructions\":" ++ instructions ++ "}",
            .pseudocode => source,
            .graph => "{\"complete\":true,\"blocks\":[{\"start\":4096,\"successors\":[],\"instructions\":" ++ instructions ++ "}]}",
            else => unreachable,
        };
        const p = try kuna.Snapshot.restore(a, .{ .path = "split.bin", .kind = page_kind, .address = 4096 }, payload);
        errdefer p.destroy();
        try w.pages.put(a, .{ .kind = page_kind, .address = 4096 }, p);
    }
    w.offline = true;
    w.layouts.hidden = true;
    w.filter();
    w.navigate(.{ .kind = .pseudocode, .address = 4096, .symbol = 0 });
    w.tabs.add(w);
    w.switchTo(kind);
    w.tabs.toggleSplit(w);
}

fn click(t: *ui.Tester, label: []const u8) !void {
    try t.clickText(label);
    t.settle(0.15);
}

fn token(t: *ui.Tester, right: bool) !void {
    const rect = t.findText("left + right;") orelse return error.MissingLine;
    t.click(rect.x + rect.w * (if (right) @as(f32, 0.73) else 0.16), rect.y + rect.h / 2);
    t.settle(0.15);
}

fn span(t: *ui.Tester, line: []const u8, index: usize) !ui.Span {
    for (t.ctx.nodes.items) |node| {
        if (node.content == .text and std.mem.eql(u8, node.content.text.str, line)) return node.content.text.spans[index];
    }
    return error.MissingLine;
}

fn gold(t: *ui.Tester, address: []const u8) !bool {
    for (t.ctx.nodes.items) |node| {
        if (node.content == .text and std.mem.eql(u8, node.content.text.str, address)) return std.meta.eql(node.content.text.color, v.gold);
    }
    return error.MissingInstruction;
}

test "分屏高亮 · 同址候选可点选，切换变量不移动地址，忽略不匹配的行映射" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    try setup(&state, .assembly);
    const w = &state.workspace;
    const p = w.cached(.pseudocode).?;
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1440, .height = 820, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    try expect(t.hasText("多个变量") and w.source.token == null);
    try expect((try span(&t, "left + right;", 0)).underline and (try span(&t, "left + right;", 2)).underline);
    try expect((try span(&t, "use(right);", 1)).background != null);
    try expect((try span(&t, "bad(left);", 1)).background == null);
    try click(&t, "00001001");
    try expect(t.hasText("变量 left") and w.panels.code_line == 3);
    try expect((try span(&t, "left - left;", 2)).background != null);
    try token(&t, true);
    try expect(w.current.kind == .pseudocode and w.selected_address == 4096);
    try std.testing.expectEqualStrings("right", w.source.selected(p).?.text);
    try expect(try gold(&t, "00001002"));
    try expect(!try gold(&t, "00001001"));
    try token(&t, false);
    try expect(w.selected_address == 4096 and try gold(&t, "00001001"));
    try expect(!try gold(&t, "00001002"));
    try expect(!try gold(&t, "00001003"));
    try click(&t, "00001002");
    try expect(w.current.kind == .assembly and w.selected_address == 4098 and w.panels.code_line == 4);
    try std.testing.expectEqualStrings("right", w.source.selected(p).?.text);
    try click(&t, "00001003");
    try expect(w.source.token == null and !t.hasText("多个变量"));
    try expect((try span(&t, "bad(left);", 1)).background == null);
    try click(&t, "00001000");
    w.variables.toggle(w);
    t.settle(0.2);
    try expect(t.hasText("候选"));
    try click(&t, "right");
    try expect(w.current.kind == .pseudocode and w.panels.code_line == 1);
    try expect(try gold(&t, "00001002"));
    try expect(!try gold(&t, "00001001"));
}

test "分屏高亮 · 控制流图保留寄存器，独立窗格冻结原选择，恢复同步后同址重选" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    try setup(&state, .graph);
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1440, .height = 820, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    try click(&t, "rax");
    try expect(w.selected_address == 4097 and t.hasText("变量 left"));
    try std.testing.expectEqualStrings("rax", w.register_name);
    try expect((try span(&t, "left - left;", 0)).underline);
    w.panels.toggleLink(w);
    try click(&t, "00001002");
    try expect(w.selected_address == 4098 and t.hasText("变量 right"));
    try expect((try span(&t, "left - left;", 0)).underline);
    try expect((try span(&t, "return right;", 1)).background == null);
    try token(&t, false);
    try expect(w.current.kind == .pseudocode and w.selected_address == 4096);
    try expect(try gold(&t, "00001002"));
    try expect(!try gold(&t, "00001001"));
    w.panels.toggleLink(w);
    t.settle(0.2);
    try expect(try gold(&t, "00001001"));
    try expect(!try gold(&t, "00001002"));
    try click(&t, "00001000");
    try expect(w.current.kind == .graph and w.source.token == null and t.hasText("多个变量"));
    try expect((try span(&t, "left + right;", 2)).underline);
}

test "分屏高亮 · 显式选择跨视图保留，离开同步组后不沿用重编译前的标记" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    try setup(&state, .assembly);
    const w = &state.workspace;
    var t: ui.Tester = undefined;
    try t.init(a, state.content(), .{ .width = 1440, .height = 820, .scale = 1 });
    defer t.deinit();
    t.settle(0.2);
    try token(&t, true);
    w.switchTo(.graph);
    t.settle(0.2);
    try expect(w.selected_address == 4096 and t.hasText("变量 right"));
    w.switchTo(.pseudocode);
    t.settle(0.2);
    try expect((try span(&t, "left + right;", 2)).underline);
    w.tabs.tree.setLinks(@import("tab_layout.zig").bit(0));
    w.tabs.activate(w, 1);
    t.settle(0.2);
    try click(&t, "00001001");
    try expect((try span(&t, "left + right;", 2)).underline);
    const entry = w.pages.getPtr(.{ .kind = .pseudocode, .address = 4096 }).?;
    for (0..2) |_| {
        const old = entry.*;
        entry.* = try kuna.Snapshot.restore(a, old.request, source);
        old.destroy();
    }
    w.visit(w.current);
    t.settle(0.2);
    try expect((try span(&t, "left + right;", 2)).background == null);
    w.tabs.activate(w, 0);
    t.settle(0.2);
    try expect(w.source.token == null);
}
