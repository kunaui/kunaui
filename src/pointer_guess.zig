const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Snapshot = @import("kuna.zig").Snapshot;
const source = @import("source.zig");
const layout = @import("type_layout.zig");
const Record = @import("struct_editor.zig").Record;
const access = @import("pointer_access.zig");
const v = @import("style.zig");
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;

pub const State = struct {
    arena: ?std.heap.ArenaAllocator = null,
    generation: usize = 0,
    revision: u64 = 0,
    token: usize = 0,
    abi: ?layout.Abi = null,
    current: []const u8 = "",
    rows: []access.Access = &.{},
    candidates: []const u8 = "",
    edit: ?source.Edit = null,
    problem: ?[]const u8 = null,

    pub fn deinit(s: *State, _: Allocator) void {
        if (s.arena) |arena| arena.deinit();
        s.* = .{};
    }

    fn preview(s: *State, w: *const W, page: *const Snapshot) !?[]const u8 {
        s.arena = .init(w.engine.gpa);
        const a = s.arena.?.allocator();
        const index = &page.index;
        const t = index.tokens[s.token];
        const ambiguous = "无法唯一确定变量声明。请检查同名变量或缺失的标记。";
        const id = index.localId(t) orelse return ambiguous;
        const local = index.locals[id];
        const decl = index.tokens[local.token];
        if (index.localId(decl) != id or !eq(u8, t.text, decl.text) or !eq(u8, t.kind, decl.kind)) return ambiguous;
        // 引擎按名称接收断言，编号不同也不能改重名变量。
        for (index.locals, 0..) |other, i| {
            if (i != id and eq(u8, index.tokens[other.token].text, decl.text)) return ambiguous;
        }
        s.current = access.declared(page, local) orelse return "无法读取完整的变量类型，数组或复杂声明请用 Y 手动修改。";
        s.abi = @import("field_link.zig").targetAbi(w);
        const abi = s.abi orelse return "目标 ABI 未知，无法核对字段偏移和宽度。";
        if (w.types.text.len == 0) return "请先在本地类型中声明并应用结构体。";
        if (existingPointer(w.types.text, s.current)) return "当前变量已有本地结构体指针类型。如需修改，请使用 Y。";
        s.rows = try access.collect(a, w, page, id, s.current, abi);
        if (s.rows.len == 0) return "没有可核对的直接内存访问。变量下标、间接寻址和单独的指针运算不参与推断。";
        for (s.rows) |item| {
            if (item.conflict) return "同一偏移的访问宽度或操作数标注冲突，无法确定结构体。";
            if (item.width == null and item.label == null) return "存在宽度未知的访问。请在反汇编中为对应偏移标注结构体字段。";
        }
        if (s.rows.len == 1 and s.rows[0].offset == 0 and s.rows[0].label == null) return "只有偏移 0 的访问，无法区分普通指针和结构体指针。";
        const records = try layout.index(a, abi, w.types.text);
        var matches: std.ArrayList([]const u8) = .empty;
        var iterator = records.iterator();
        while (iterator.next()) |entry| {
            if (!compatible(entry.key_ptr.*, entry.value_ptr, s.rows)) continue;
            try matches.append(a, entry.key_ptr.*);
        }
        if (matches.items.len == 0) {
            if (records.count() == 0) return "没有可计算布局的本地结构体。请检查结构体和成员声明。";
            return "没有结构体同时符合所有字段起点、访问宽度和有效标注。";
        }
        if (matches.items.len > 1) {
            std.mem.sort([]const u8, matches.items, {}, less);
            s.candidates = try std.mem.join(a, "、", matches.items);
            return "多个结构体符合这些访问。请在反汇编中标注具体字段后重试，或用 Y 手动指定。";
        }
        const name = matches.items[0];
        const record = records.getPtr(name).?;
        for (s.rows) |*row| {
            const field = record.at(row.offset).field;
            row.field = try std.fmt.allocPrint(a, "{s}.{s}", .{ name, field.name });
        }
        const edit: source.Edit = .{
            .kind = .type,
            .target = decl.text,
            .parameter = decl.is("parameter"),
            .value = try std.mem.concat(a, u8, &.{ name, " *" }),
        };
        if (!edit.valid()) return "变量名或结构体名称不适用于类型断言。";
        s.edit = edit;
        return null;
    }
};

fn less(_: void, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.lessThan(u8, lhs, rhs);
}

fn existingPointer(text: []const u8, kind: []const u8) bool {
    if (std.mem.findScalar(u8, kind, '*') == null) return false;
    var words = std.mem.tokenizeAny(u8, kind, " *");
    while (words.next()) |word| {
        if (eq(u8, word, "const") or eq(u8, word, "volatile") or eq(u8, word, "struct")) continue;
        return Record.find(text, word) != null;
    }
    return false;
}

fn compatible(name: []const u8, record: *const layout.Offsets, rows: []const access.Access) bool {
    if (record.total == null or record.slots.count() < rows.len) return false;
    for (rows) |item| {
        const field = switch (record.at(item.offset)) {
            .field => |field| field,
            else => return false,
        };
        if (field.start != item.offset) return false;
        if (item.width) |bytes| {
            if (record.slots.get(field.name).?.size.bytes != bytes) return false;
        }
        if (item.label) |label| {
            const dot = std.mem.findScalar(u8, label, '.') orelse return false;
            if (!eq(u8, name, label[0..dot]) or !eq(u8, field.name, label[dot + 1 ..])) return false;
        }
    }
    return true;
}

pub fn available(w: *const W) bool {
    if (w.current.kind != .pseudocode or w.show_list or !w.canAnnotate()) return false;
    const t = w.source.selected(w.page().?) orelse return false;
    return t.local();
}

pub fn open(w: *W) void {
    const s = &w.pointer_guess;
    s.deinit(w.engine.gpa);
    s.generation = w.page().?.generation;
    s.token = w.source.token.?;
    s.revision = w.types.committed;
}

fn blocked(w: *const W, page: *const Snapshot) ?[]const u8 {
    if (w.offline) return "离线只读，请先重新关联原文件。";
    if (page.request.edits.len >= source.limit) return "本函数已有 64 条修改，请先撤销或恢复。";
    if (!w.canAnnotate()) return "正在分析或保存，请稍候。";
    return null;
}

fn apply(w: *W, c: *ui.Context, page: *const Snapshot, edit: source.Edit) void {
    const edits = page.request.edits;
    const next = c.alloc().alloc(source.Edit, edits.len + 1) catch @panic("OOM");
    @memcpy(next[0..edits.len], edits);
    next[edits.len] = edit;
    w.recompile(next);
    w.dismiss(c);
}

fn list(c: *ui.Context, page: *const Snapshot, rows: []const access.Access) void {
    const box = ui.div(c).column().wFull().h(0).grow().clip().rounded(7).bg(v.bg);
    defer box.end();
    const step = 60;
    var items = ui.list(c, .{ .count = rows.len, .row_height = step });
    defer items.end();
    while (items.next()) |i| {
        const item = rows[i];
        const line = std.mem.trim(u8, page.lines[item.line], " \t");
        const label = item.label orelse item.field orelse "";
        const width = if (item.width) |n| c.print("{d} B", .{n}) else "宽度未知";
        const location = if (item.address) |addr| c.print("操作数 0x{x}", .{addr}) else c.print("第 {d} 行", .{item.line + 1});
        const tip = c.print("{s} · {s} · {d} 处\n{s}", .{ label, location, item.uses, line });
        ui.keyInt(c, i);
        const row = ui.div(c).column().wFull().h(step).px(10).py(7).gap(5).clip().hover(v.hover).tooltip(tip, .{});
        defer row.end();
        const info = ui.div(c).row().wFull().itemsCenter().gap(10);
        v.mono(c, c.print("+0x{x}", .{item.offset}), 14, if (item.conflict) v.red else v.blue);
        v.mono(c, width, 13, v.ink);
        const field = ui.div(c).row().grow().w(0).clip();
        ui.text(c, label, .{ .size = 14, .mono = true, .color = if (item.label != null) v.gold else v.mint, .truncate = .ellipsis });
        field.end();
        if (c.size.w >= 620) {
            v.text(c, location, 12, if (item.label != null) v.gold else v.muted);
            v.text(c, c.print("{d} 处", .{item.uses}), 12, v.muted);
        }
        info.end();
        ui.text(c, line, .{ .size = 12, .mono = true, .color = v.muted, .truncate = .ellipsis });
    }
}

pub fn view(w: *W, c: *ui.Context) void {
    const s = &w.pointer_guess;
    const page = w.cached(.pseudocode) orelse return w.dismiss(c);
    if (w.current.kind != .pseudocode or page.generation != s.generation or w.source.token != s.token or w.types.committed != s.revision) return w.dismiss(c);
    if (s.arena == null) {
        if (w.busy()) {
            v.text(c, if (w.loading == .object) "正在读取目标 ABI…" else "正在核对指令和操作数…", 14, v.muted);
            return;
        }
        s.problem = s.preview(w, page) catch |err| switch (err) {
            error.OutOfMemory => @panic("OOM"),
            else => "无法读取本地类型，请检查 C 声明。",
        };
    }
    const t = page.index.tokens[s.token];
    const target = c.print("{s}  {s}  ·  {s}", .{ if (t.is("parameter")) "参数" else "局部变量", t.text, s.current });
    const heading = ui.div(c).row().wFull().gap(8).itemsCenter().clip().tooltip(target, .{});
    const name = ui.div(c).row().w(0).grow().clip();
    ui.text(c, target, .{ .size = 15, .mono = true, .color = v.ink, .truncate = .ellipsis });
    name.end();
    if (s.abi) |abi| v.text(c, c.print("{s} 估算", .{abi.label()}), 12, v.muted);
    heading.end();
    if (s.problem) |msg| {
        ui.text(c, msg, .{ .size = 14, .color = v.gold, .wrap = true });
        if (s.candidates.len != 0) {
            const box = ui.div(c).column().wFull().maxH(70).scrollY();
            ui.text(c, s.candidates, .{ .mono = true, .size = 13, .color = v.ink, .wrap = true });
            box.end();
        }
    } else if (s.edit) |edit| {
        const proposal = ui.div(c).row().wFull().gap(10).itemsCenter().clip();
        v.text(c, "建议类型", 14, v.muted);
        v.mono(c, edit.value, 16, v.mint);
        proposal.end();
        ui.text(c, "所有已识别的访问均与字段布局相符。应用后将重新反编译当前函数，可撤销。", .{ .size = 13, .color = v.muted, .wrap = true });
    }
    if (s.rows.len > 0) list(c, page, s.rows) else v.space(c);
    const reason = blocked(w, page);
    if (reason) |text| ui.text(c, text, .{ .size = 13, .color = v.gold, .wrap = true });
    const footer = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer footer.end();
    v.space(c);
    if (v.button(c, "", "关闭", "Esc", false)) return w.dismiss(c);
    if (reason == null) {
        if (s.edit) |edit| {
            if (v.button(c, "", "应用指针类型", if (c.size.w >= 520) "Ctrl+Enter" else "", true) or
                (c.shortcut(.{ .key = ui.Shortcut.enter, .ctrl = true }) and !c.input.repeat))
            {
                apply(w, c, page, edit);
            }
        }
    }
}
