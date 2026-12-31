const std = @import("std");
const ui = @import("nanoui").ui;
const State = @import("app.zig").State;
const convention = @import("convention.zig");
const source = @import("source.zig");
const finish = @import("test_support.zig").finish;
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;
const a = std.testing.allocator;
const file = @import("config").root ++ "/tests/fixtures/got-slot-noreturn/status_x86_64.so";

fn joined(state: *State, t: *ui.Tester) !void {
    const w = &state.workspace;
    w.open(file);
    try finish(state, t);
    try expect(w.jump("joined"));
    t.key(.f5);
    try finish(state, t);
}

fn open(t: *ui.Tester) !void {
    t.typeText("y");
    t.settle(0.1);
    try expect(t.hasText("编辑函数签名") and t.hasText("参数表单"));
}

fn click(t: *ui.Tester, label: []const u8) !void {
    try t.clickText(label);
    t.settle(0.1);
}

// 从参数名输入框定位同一行的操作，避免依赖窗口位置。
fn field(t: *ui.Tester, label: []const u8, action: enum { edit, up, remove }) !void {
    for (t.ctx.a11y_items.items) |item| {
        if (item.role != .text_field or !std.mem.eql(u8, item.label, label)) continue;
        const r = t.ctx.nodes.items[item.node_index].rect;
        const x = switch (action) {
            .edit => r.x + r.w / 2,
            .up => r.x + r.w + 20,
            .remove => r.x + r.w + 84,
        };
        t.click(x, r.y + r.h / 2);
        t.settle(0.1);
        return;
    }
    return error.MissingField;
}

test "签名表单编辑并重排参数，原生重编译保留局部修改且可撤销" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    try joined(&state, &t);
    w.recompile(&.{.{ .kind = .name, .target = "status", .value = "result" }});
    try finish(&state, &t);
    const original = try a.dupe(u8, w.page().?.code);
    defer a.free(original);
    try open(&t);
    const raw = "int  joined( const char *data );";
    t.typeText(raw);
    try click(&t, "参数表单");
    try expect(t.hasText("声明预览"));
    try click(&t, "C 声明");
    try equal(raw, w.input.text());
    try click(&t, "参数表单");
    t.typeText("unsigned int");
    try field(&t, "参数 1 类型", .edit);
    t.typeText("unsigned int");
    try field(&t, "参数 1 名称", .edit);
    t.typeText("extra");
    try click(&t, "添加参数");
    t.typeText("extra");
    t.key(.enter);
    try expect(w.dialog == .signature and w.dialog_error != null and w.loading == null);
    try expect(t.containsText("参数名重复"));
    try click(&t, "C 声明");
    try click(&t, "参数表单");
    t.typeText("flag");
    t.settle(0.1);
    try field(&t, "参数 2 名称", .up);
    try expect(t.hasText("unsigned int joined(int flag, unsigned int extra);"));
    try field(&t, "参数 2 名称", .remove);
    try click(&t, "C 声明");
    try equal("unsigned int joined(int flag);", w.input.text());
    try click(&t, "参数表单");
    t.key(.enter);
    try finish(&state, &t);
    try expect(w.dialog == null and t.containsText("unsigned int joined(int flag)") and t.containsText("result = (flag)"));
    try expect(t.shortcut(.{ .key = 'z', .ctrl = true }));
    try finish(&state, &t);
    try equal(original, w.page().?.code);
}

test "窄屏签名保护函数名，复杂参数保留原文并允许回到 C 声明提交" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    try joined(&state, &t);
    try open(&t);
    t.typeText("int not_joined(int x)");
    t.key(.enter);
    try expect(w.dialog_error != null and t.containsText("保留原函数名") and w.loading == null);
    const complex = "int joined(int (*cb)(int, int), ...);";
    w.input.set(complex);
    t.settle(0.1);
    try click(&t, "参数表单");
    try expect(t.containsText("保留 C 声明") and !t.hasText("声明预览"));
    try equal(complex, w.input.text());
    try click(&t, "C 声明");
    t.typeText("int joined(void)");
    try click(&t, "参数表单");
    try expect(t.containsText("无参数"));
    try click(&t, "添加");
    t.typeText("9flag");
    t.key(.enter);
    try expect(w.dialog_error != null and w.dialog == .signature and t.containsText("C 标识符"));
    const button = t.findText("重新反编译") orelse return error.NoButton;
    try expect(button.x >= 0 and button.x + button.w <= 390 and button.y + button.h <= 680);
    t.key(.escape);
    try open(&t);
    t.typeText("int joined(int enabled);");
    t.key(.enter);
    try finish(&state, &t);
    try expect(w.dialog == null and t.containsText("int joined(int enabled)") and t.containsText("status = (enabled)"));
}

test "调用约定解析区分指针、前置标记、嵌套回调和无效标记" {
    const S = source.Signature;
    const first = try S.parse(a, "0x1000: MSABI const char *joined(int flag)");
    try expect(first.model == .MSABI and first.address == 0x1000);
    try equal("joined", first.name);
    const after = try S.parse(a, "const char *__stdcall joined(int a, int (*cb)(int, int))");
    try expect(after.model == .__stdcall);
    try equal("joined", after.name);
    const plain = try S.parse(a, "int joined(int (__stdcall *cb)(int), int syscall_count)");
    try expect(plain.model == .automatic);
    const ptr = try convention.parse("int MSABI *");
    try equal("int", ptr.result);
    try equal("*", ptr.pointers);
    const sysv = convention.Target.detect("Elf", "X86_64");
    const win = convention.Target.detect("Pe", "I386");
    try expect(sysv.accepts(.MSABI) and !sysv.accepts(.__cdecl));
    try expect(win.accepts(.__cdecl) and win.accepts(.__fastcall) and !win.accepts(.MSABI));
    for ([_][]const u8{
        "MSABI int __stdcall joined(int flag)",
        "int __vectorcall joined(int flag)",
        "unsigned MSABI int joined(int flag)",
        "MSABI joined(int flag)",
        "int joined(int MSABI flag)",
        "int joined(int (*cb)(int), int __stdcall flag)",
        "int joined(int syscall[3])",
    }) |bad| try std.testing.expectError(error.InvalidConvention, S.parse(a, bad));
}

test "调用约定表单改变原生参数来源，重新打开和撤销保留约定" {
    var state = State.init(a, std.testing.io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 390, .height = 680, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    try joined(&state, &t);
    try open(&t);
    t.typeText("int __cdecl joined(int flag)");
    t.key(.enter);
    try expect(w.dialog == .signature and w.loading == null and t.containsText("当前目标不支持"));
    w.input.set("int joined(int MSABI flag)");
    t.settle(0.1);
    t.key(.enter);
    try expect(w.dialog == .signature and w.loading == null and t.containsText("请只写一个调用约定"));
    w.input.set("int joined(int flag);");
    t.settle(0.1);
    try click(&t, "参数表单");
    try expect(t.hasText("调用约定") and t.hasText("自动") and !t.hasText("__cdecl"));
    try click(&t, "MSABI");
    try click(&t, "C 声明");
    try equal("int MSABI joined(int flag);", w.input.text());
    try click(&t, "参数表单");
    try expect(w.prototype.model == .MSABI);
    try equal("int", w.prototype.result.text());
    const button = t.findText("重新反编译") orelse return error.NoButton;
    try expect(button.x >= 0 and button.x + button.w <= 390 and button.y + button.h <= 680);
    try click(&t, "重新反编译");
    try finish(&state, &t);
    // joined 读取 EDI。MSABI 把 flag 放在 ECX，因此不再用 flag 计算 status。
    const code = w.page().?.code;
    try expect(std.mem.find(u8, code, "int joined(int flag)") != null);
    try expect(std.mem.find(u8, code, "status = (") != null and std.mem.find(u8, code, "status = (flag)") == null);
    try open(&t);
    try equal("int MSABI joined(int flag)", w.input.text());
    try click(&t, "参数表单");
    try click(&t, "自动");
    try equal("int joined(int flag)", w.input.text());
    try click(&t, "重新反编译");
    try finish(&state, &t);
    try expect(std.mem.find(u8, w.page().?.code, "status = (flag)") != null);
    try open(&t);
    try equal("int joined(int flag)", w.input.text());
    t.key(.escape);
    try expect(t.shortcut(.{ .key = 'z', .ctrl = true }));
    try finish(&state, &t);
    try open(&t);
    try equal("int MSABI joined(int flag)", w.input.text());
}

test "调用约定在数据库和批量签名中保留后续参数改名，允许切回自动" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const db = try std.fs.path.join(a, &.{ dir, "convention.kdb" });
    defer a.free(db);
    var state = State.init(a, io);
    defer state.deinit();
    var t: ui.Tester = undefined;
    try t.init(a, .init(&state, State.view), .{ .width = 1200, .height = 780, .scale = 1 });
    defer t.deinit();
    const w = &state.workspace;
    try joined(&state, &t);
    w.recompile(&.{
        .{ .kind = .prototype, .value = "MSABI int joined(int flag)" },
        .{ .kind = .name, .target = "flag", .value = "enabled", .parameter = true },
    });
    try finish(&state, &t);
    w.save(db);
    try finish(&state, &t);
    w.open(db);
    try finish(&state, &t);
    try open(&t);
    try equal("int MSABI joined(int enabled)", w.input.text());
    t.key(.escape);
    try expect(t.shortcut(.{ .key = 'y', .ctrl = true, .shift = true }));
    t.settle(0.1);
    try click(&t, "导入当前");
    try equal("0x1000: int MSABI joined(int enabled);", w.input.text());
    try expect(t.hasText("未变化"));
    w.input.set("int joined(int enabled);");
    t.settle(0.1);
    try expect(t.hasText("更新签名"));
    try click(&t, "应用签名");
    try finish(&state, &t);
    try expect(w.types.success and std.mem.find(u8, w.page().?.code, "status = (enabled)") != null);
}
