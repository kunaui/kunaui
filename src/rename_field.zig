const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const source = @import("source.zig");
const Record = @import("struct_editor.zig").Record;
const fields = @import("fields.zig");
const v = @import("style.zig");
const eql = std.mem.eql;

pub const Check = struct {
    record: Record,
    old: []const u8,
    new: []const u8,

    pub fn matches(check: Check, w: *const W, page: *const @import("kuna.zig").Snapshot) bool {
        const before = w.pages.get(.{ .kind = .pseudocode, .address = page.request.address }) orelse return true;
        for (before.index.members) |m| {
            if (!eql(u8, before.index.tokens[m.token].text, check.old)) continue;
            const owner = fields.memberType(before.index, m.token, w.types.text) orelse continue;
            const r = Record.find(w.types.text, owner) orelse continue;
            if (r.body.ptr != check.record.body.ptr) continue;
            if (m.token >= page.index.tokens.len) return false;
            const token = page.index.tokens[m.token];
            if (!token.is("field") or !eql(u8, token.text, check.new)) return false;
        }
        return true;
    }
};

pub const Target = struct {
    record: Record,
    name: []const u8,
    kind: []const u8,

    fn selected(w: *const W) ?Target {
        const page = w.cached(.pseudocode) orelse return null;
        const token = w.source.selected(page) orelse return null;
        if (!token.is("field")) return null;
        const owner = fields.memberType(page.index, w.source.token.?, w.types.text) orelse return null;
        return find(w, owner, token.text);
    }

    pub fn find(w: *const W, owner: []const u8, field: []const u8) ?Target {
        return inLibrary(w.types.text, owner, field);
    }

    pub fn inLibrary(text: []const u8, owner: []const u8, field: []const u8) ?Target {
        const record = Record.find(text, owner) orelse return null;
        if (record.is_union) return null;
        const member = record.member(field) orelse return null;
        return .{ .record = record, .name = member.name[0..field.len], .kind = member.kind };
    }

    pub fn validate(target: Target, text: []const u8, name: []const u8) ?[]const u8 {
        if (eql(u8, name, target.name)) return "请输入新名称。";
        if (!source.identifier(name) or keyword(name)) return "请使用合法的 C 标识符，最多 128 字节。";
        if (target.record.member(name) != null) return "该结构体中已有同名字段。";
        if (text.len - target.name.len + name.len > 32768) return "类型库不能超过 32 KiB。";
        return null;
    }

    pub fn replace(target: Target, a: std.mem.Allocator, text: []const u8, name: []const u8) ![]const u8 {
        // 字段切片来自声明，数组后缀、相邻声明和空白原样保留。
        const start = @intFromPtr(target.name.ptr) - @intFromPtr(text.ptr);
        return std.mem.concat(a, u8, &.{ text[0..start], name, text[start + target.name.len ..] });
    }

    fn submit(target: Target, w: *W, name: []const u8) ?[]const u8 {
        if (target.validate(w.types.text, name)) |reason| return reason;
        const input = target.replace(w.engine.gpa, w.types.text, name) catch @panic("OOM");
        const start = @intFromPtr(target.name.ptr) - @intFromPtr(w.types.text.ptr);
        w.types.applyDeclarations(w, input);
        if (w.types.batch) |*batch| batch.field = .{ .record = target.record, .old = target.name, .new = input[start..][0..name.len] };
        return null;
    }
};

pub fn keyword(name: []const u8) bool {
    const words = "auto break case char const continue default do double else enum extern float for goto if inline int long " ++
        "register restrict return short signed sizeof static struct switch typedef union unsigned void volatile while " ++
        "_Alignas _Alignof _Atomic _Bool _Complex _Generic _Imaginary _Noreturn _Static_assert _Thread_local _BitInt " ++
        "_Decimal32 _Decimal64 _Decimal128 alignas alignof bool constexpr false nullptr static_assert thread_local true typeof typeof_unqual";
    var it = std.mem.tokenizeScalar(u8, words, ' ');
    while (it.next()) |word| if (eql(u8, word, name)) return true;
    return false;
}

pub fn open(w: *W) void {
    w.types.success = false;
    w.types.message.clear();
    const page = w.cached(.pseudocode) orelse return;
    const token = w.source.selected(page) orelse return;
    if (!token.is("field")) return;
    w.input.set(token.text);
    w.input.want_selection = .{ 0, token.text.len };
}

pub fn view(w: *W, c: *ui.Context) void {
    if (w.types.success) return w.dismiss(c);
    const target = Target.selected(w);
    if (target) |field| {
        const row = ui.div(c).row().wFull().h(28).clip().itemsCenter().gap(10);
        defer row.end();
        v.mono(c, c.print("{s}.{s}", .{ field.record.name, field.name }), 15, v.gold);
        v.mono(c, field.kind, 13, v.purple);
    }
    if (w.types.batch) |batch| {
        v.mono(c, w.input.text(), 15, v.mint);
        v.text(c, c.print("正在验证函数 {d} / {d}，按 Esc 取消", .{ batch.done + 1, batch.requests.len }), 14, v.mint);
        return;
    }
    if (target == null or w.offline) {
        const reason = if (w.offline) "原文件不可用，请重新关联文件后再修改字段。" else "无法在本地类型中确认唯一的结构体字段。请先检查类型声明和变量类型。";
        w.dialog_error = reason;
        ui.text(c, reason, .{ .size = 14, .wrap = true, .color = v.gold });
        if (v.button(c, "", "关闭", "Esc", false)) w.dismiss(c);
        return;
    }
    const input = ui.textField(c, &w.input, .{ .width = .fill, .mono = true, .placeholder = "新字段名" });
    if (input.changed) {
        w.dialog_error = null;
        w.types.message.clear();
    }
    const message = w.dialog_error orelse w.types.message.text();
    const note = ui.div(c).column().wFull().h(42).scrollY();
    ui.text(c, if (message.len > 0) message else "更新本地类型并重新反编译所有缓存函数。验证失败将保留原结果。", .{ .size = 13, .wrap = true, .color = if (message.len > 0) v.red else v.muted });
    note.end();
    const actions = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer actions.end();
    v.space(c);
    if (v.button(c, "", "取消", "", false)) return w.dismiss(c);
    if (w.canAnnotate() and (v.button(c, "", "应用改名", if (c.size.w >= 460) "Enter" else "", true) or input.submitted)) {
        w.dialog_error = target.?.submit(w, w.input.text());
        if (w.dialog_error != null) w.input.focus();
    }
}
