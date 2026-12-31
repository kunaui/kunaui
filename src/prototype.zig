const std = @import("std");
const ui = @import("nanoui").ui;
const C = ui.Context;
const W = @import("workspace.zig").Workspace;
const Snapshot = @import("kuna.zig").Snapshot;
const source = @import("source.zig");
const convention = @import("convention.zig");
const layout = @import("type_layout.zig");
const v = @import("style.zig");
const Buffer = ui.TextBuffer;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;
const trim = std.mem.trim;
const space = " \t";
const invalid = "请输入完整的 C 函数声明，如 int sum(int x, int y)。";
const unsupported = "此声明包含复杂或未命名的参数，请直接编辑 C 声明。";
const too_long = "请输入单行 C 声明，最多 1024 字节。";
const wrong_name = "请保留原函数名，使用 N 设置函数别名。";

const Param = struct {
    id: usize,
    kind: Buffer = .{},
    name: Buffer = .{},

    fn deinit(p: *Param) void {
        p.kind.deinit();
        p.name.deinit();
    }
};

fn reserved(word: []const u8) bool {
    const keywords = "auto break case char const continue default do double else enum extern float for goto if inline int long register restrict return short signed sizeof static struct switch typedef union unsigned void volatile while _Alignas _Alignof _Atomic _Bool _Complex _Generic _Imaginary _Noreturn _Static_assert _Thread_local bool true false";
    var it = std.mem.tokenizeScalar(u8, keywords, ' ');
    while (it.next()) |key| if (eq(u8, word, key)) return true;
    return false;
}

fn simpleType(text: []const u8) bool {
    if (!layout.validType(text)) return false;
    var words = std.mem.tokenizeAny(u8, text, " *");
    var base = false;
    while (words.next()) |word| {
        if (eq(u8, word, "const") or eq(u8, word, "volatile") or eq(u8, word, "restrict")) continue;
        if (eq(u8, word, "struct") or eq(u8, word, "union") or eq(u8, word, "enum")) {
            const tag = words.next() orelse return false;
            if (!source.identifier(tag) or reserved(tag)) return false;
        }
        base = true;
    }
    return base;
}

pub fn original(page: *const Snapshot) []const u8 {
    if (page.lines.len == 0) return "";
    for (page.index.row(0)) |t| if (t.is("function")) return t.text;
    // 旧数据库缺少标记，从原始声明读取名称。
    const first = page.lines[0];
    const end = std.mem.findScalar(u8, first, '(') orelse return "";
    const prefix = std.mem.trimEnd(u8, first[0..end], space);
    var start = prefix.len;
    while (start > 0 and std.mem.findScalar(u8, " *\t", prefix[start - 1]) == null) start -= 1;
    return prefix[start..];
}

pub fn value(text: []const u8) []const u8 {
    const line = trim(u8, text, space);
    return if (std.mem.endsWith(u8, line, ";")) std.mem.trimEnd(u8, line[0 .. line.len - 1], space) else line;
}

pub const State = struct {
    form: bool = false,
    available: bool = false,
    result: Buffer = .{},
    target: convention.Target = .unknown,
    model: convention.Model = .automatic,
    params: std.ArrayList(Param) = .empty,
    serial: usize = 0,
    empty_parens: bool = false,
    reveal: ?usize = null,
    problem: ?[]const u8 = null,
    bad_row: ?usize = null,

    pub fn deinit(self: *State, a: Allocator) void {
        self.clear();
        self.params.deinit(a);
        self.result.deinit();
        self.* = .{};
    }

    fn clear(self: *State) void {
        for (self.params.items) |*p| p.deinit();
        self.params.clearRetainingCapacity();
        self.available = false;
        self.model = .automatic;
        self.problem = null;
        self.bad_row = null;
        self.reveal = null;
    }

    fn append(self: *State, a: Allocator, kind: []const u8, name: []const u8) void {
        const p = self.params.addOne(a) catch @panic("OOM");
        self.serial += 1;
        p.* = .{ .id = self.serial };
        p.kind.set(kind);
        p.name.set(name);
    }

    // 原文始终由输入框保管，只有实际修改表单才重写声明。
    fn parse(self: *State, a: Allocator, text: []const u8, name: []const u8) ?[]const u8 {
        self.clear();
        const decl = value(text);
        if (decl.len == 0) return invalid;
        if (!(source.Edit{ .kind = .prototype, .value = decl }).valid()) return too_long;
        const pos = std.mem.findScalar(u8, decl, '(') orelse return invalid;
        const prefix = std.mem.trimEnd(u8, decl[0..pos], space);
        if (name.len == 0 or prefix.len <= name.len or !std.mem.endsWith(u8, prefix, name)) return wrong_name;
        const start = prefix.len - name.len;
        if (std.mem.findScalar(u8, " *", prefix[start - 1]) == null) return wrong_name;
        var depth: usize = 0;
        for (decl[pos..], pos..) |ch, i| switch (ch) {
            '(' => depth += 1,
            ')' => if (depth == 0) return invalid else {
                depth -= 1;
                if (depth == 0 and i + 1 != decl.len) return invalid;
            },
            else => {},
        };
        if (depth != 0 or decl[decl.len - 1] != ')') return invalid;
        const head = convention.parse(prefix[0..start]) catch return convention.invalid;
        if (!self.target.accepts(head.model)) return convention.unsupported;
        self.model = head.model;
        const args = trim(u8, decl[pos + 1 .. decl.len - 1], space);
        if (convention.misplaced(args)) return convention.invalid;
        if (!simpleType(head.result)) return null;
        self.empty_parens = args.len == 0;
        if (!self.empty_parens and !eq(u8, args, "void")) {
            // 回调、数组与可变参数交给原生解析器，绝不拆成残缺的行。
            if (std.mem.findAny(u8, args, "()[].") != null) return null;
            var it = std.mem.splitScalar(u8, args, ',');
            while (it.next()) |arg| {
                if (trim(u8, arg, space).len == 0) return "逗号之间缺少参数。";
                const item = layout.member(arg) orelse return null;
                if (!simpleType(item.kind) or reserved(item.name)) return null;
                self.append(a, item.kind, item.name);
            }
        }
        self.result.set(head.result);
        if (head.pointers.len != 0 and self.result.insert(head.result.len, head.pointers) != head.pointers.len) @panic("OOM");
        self.available = true;
        return self.validate();
    }

    fn validate(self: *State) ?[]const u8 {
        self.bad_row = null;
        if (convention.contains(self.result.text())) return "请用调用约定选项设置，不要写入返回类型。";
        if (!simpleType(trim(u8, self.result.text(), space))) return "请输入返回类型，如 int 或 char *。";
        for (self.params.items, 0..) |*p, i| {
            self.bad_row = i;
            const kind = trim(u8, p.kind.text(), space);
            const name = trim(u8, p.name.text(), space);
            if (convention.contains(kind) or convention.contains(name)) return "参数类型和名称中不能使用调用约定。";
            if (!simpleType(kind) or eq(u8, kind, "void")) return "请输入有效的参数类型。无参数时请删除所有行。";
            if (!source.identifier(name) or reserved(name)) return "参数名须为 C 标识符，最多 128 字节。";
            for (self.params.items[0..i]) |*other| {
                if (eq(u8, trim(u8, other.name.text(), space), name)) return "参数名重复，请使用不同的名称。";
            }
        }
        self.bad_row = null;
        return null;
    }

    fn update(self: *State, w: *W, c: *C, name: []const u8) void {
        self.problem = self.validate();
        var out: std.Io.Writer.Allocating = .init(c.alloc());
        const result = trim(u8, self.result.text(), space);
        out.writer.print("{s} {s}{s}(", .{ result, self.model.token(), name }) catch @panic("OOM");
        if (self.params.items.len == 0 and !self.empty_parens) out.writer.writeAll("void") catch @panic("OOM");
        for (self.params.items, 0..) |*p, i| {
            if (i != 0) out.writer.writeAll(", ") catch @panic("OOM");
            const kind = trim(u8, p.kind.text(), space);
            out.writer.writeAll(kind) catch @panic("OOM");
            if (!std.mem.endsWith(u8, kind, "*")) out.writer.writeByte(' ') catch @panic("OOM");
            out.writer.writeAll(trim(u8, p.name.text(), space)) catch @panic("OOM");
        }
        out.writer.writeByte(')') catch @panic("OOM");
        if (out.written().len > 1024) self.problem = too_long;
        if (std.mem.endsWith(u8, trim(u8, w.input.text(), space), ";")) out.writer.writeByte(';') catch @panic("OOM");
        w.input.set(out.written());
        w.dialog_error = null;
    }

    pub fn open(self: *State, w: *W, page: *const Snapshot) void {
        self.deinit(w.engine.gpa);
        self.target = .current(w);
        if (source.Header.from(page)) |header| {
            w.input.set(header.line);
            if (header.insert.len != 0 and w.input.insert(header.position, header.insert) != header.insert.len) @panic("OOM");
        } else w.input.set(page.lines[0]);
        w.input.want_selection = .{ 0, w.input.text().len };
    }

    pub fn focus(self: *State, w: *W) void {
        if (!self.form) return w.input.focus();
        const target = if (self.bad_row) |i| blk: {
            self.reveal = i;
            const p = &self.params.items[i];
            const kind = trim(u8, p.kind.text(), space);
            break :blk if (!simpleType(kind) or eq(u8, kind, "void") or convention.contains(kind)) &p.kind else &p.name;
        } else &self.result;
        target.focus();
        target.want_selection = .{ 0, target.text().len };
    }

    pub fn view(self: *State, w: *W, c: *C, page: *const Snapshot) bool {
        const name = original(page);
        const top = ui.div(c).row().wFull().itemsCenter().gap(6);
        const raw = tab(c, "C 声明", !self.form);
        const form = tab(c, "参数表单", self.form);
        v.space(c);
        if (c.size.w > 540) v.text(c, "原函数名", 12, v.faint);
        const locked = ui.div(c).row().clip().tooltip(c.print("{s} · 原函数名只读，按 N 设置别名。", .{name}), .{});
        ui.text(c, name, .{ .size = 14, .color = v.gold, .mono = true, .truncate = .ellipsis });
        locked.end();
        top.end();
        if (form and !self.available) {
            w.dialog_error = self.problem orelse unsupported;
            w.input.focus();
        } else if (raw or form) {
            self.form = form;
            w.dialog_error = null;
            if (raw) {
                w.input.want_caret = null;
                w.input.want_selection = .{ 0, w.input.text().len };
            }
            self.focus(w);
        }
        var submitted = false;
        if (!self.form) {
            const reset = w.input.want_caret != null;
            const field = ui.textField(c, &w.input, .{ .width = .fill, .mono = true, .label = "完整 C 声明", .placeholder = "返回类型 函数名(参数列表)", .multiline = true, .max_lines = 3 });
            submitted = field.submitted;
            if (field.changed or reset) {
                self.problem = self.parse(w.engine.gpa, w.input.text(), name);
                w.dialog_error = null;
            }
        }
        const body = ui.div(c).column().wFull().grow().h(124).p(10).gap(8).bg(v.bg).rounded(9).border(v.border).clip();
        if (self.available) {
            self.table(w, c, name, &submitted);
        } else {
            v.text(c, if (self.problem == null) "保留 C 声明" else "声明未完成", 14, v.gold);
            ui.text(c, if (self.problem == null) "函数指针、数组、可变参数等由 Kuna 直接解析。" else "修正声明后可在此预览返回类型和参数。", .{ .size = 13, .wrap = true, .color = v.muted });
        }
        body.end();
        if (self.form) {
            const preview = ui.div(c).column().wFull().h(65).gap(4);
            v.text(c, "声明预览", 12, v.muted);
            const area = ui.div(c).column().wFull().grow().scrollY();
            ui.text(c, w.input.text(), .{ .size = 14, .color = v.mint, .mono = true, .wrap = true });
            area.end();
            preview.end();
        }
        const issue: ?[]const u8 = w.dialog_error orelse self.problem;
        const help = issue orelse if (!self.available) unsupported else "新签名会替换参数修改，保留局部变量修改。";
        const text = if (issue != null and self.bad_row != null) c.print("第 {d} 行 · {s}", .{ self.bad_row.? + 1, help }) else help;
        ui.text(c, text, .{ .size = 13, .color = if (issue != null) v.red else v.muted, .wrap = true });
        return submitted;
    }

    fn conventions(self: *State, c: *C) bool {
        var row = ui.div(c).row().wFull().itemsCenter().gap(5);
        defer row.end();
        v.text(c, "调用约定", 13, v.muted);
        const choices = self.target.choices();
        const custom = std.mem.findScalar(convention.Model, choices, self.model) == null;
        if (!self.form or custom) {
            v.mono(c, self.model.label(), 13, v.mint);
            if (!self.form) return false;
        }
        if (self.target == .unknown and !custom) {
            v.text(c, "自动 · 可在 C 声明中指定", 12, v.faint);
            return false;
        }
        const width = @min(@as(f32, 730), c.size.w - 30) - 56;
        var used: f32 = if (custom) 170 else 56;
        var changed = false;
        for (choices) |model| {
            const text = model.label();
            const size = ui.measureText(c, text, .{ .size = 12, .mono = true }, null).w + 14;
            if (used + 5 + size > width) {
                row.end();
                row = ui.div(c).row().wFull().itemsCenter().gap(5);
                used = 0;
            }
            used += size + 5;
            const active = self.model == model;
            ui.key(c, text);
            const b = ui.div(c).row().h(26).px(7).itemsCenter().rounded(5).bg(if (active) v.selected else v.elevated).hover(v.hover).control().tooltip(self.target.description(model), .{});
            v.mono(c, text, 12, if (active) v.mint else v.muted);
            if (b.clicked() and !active) {
                self.model = model;
                changed = true;
            }
            b.end();
        }
        return changed;
    }

    fn table(self: *State, w: *W, c: *C, name: []const u8, submitted: *bool) void {
        const small = c.size.w < 560;
        var changed = self.conventions(c);
        const head = ui.div(c).row().wFull().itemsCenter().gap(8).h(40);
        v.text(c, "返回类型", 13, v.muted);
        if (self.form) {
            changed = input(c, &self.result, "返回类型", submitted) or changed;
        } else {
            readOnly(c, self.result.text(), v.purple);
        }
        v.text(c, c.print("{d} 个参数", .{self.params.items.len}), 12, v.faint);
        const add = self.form and v.button(c, "plus", if (small) "添加" else "添加参数", "", false);
        head.end();
        if (add) {
            self.append(w.engine.gpa, "int", "");
            self.reveal = self.params.items.len - 1;
            self.params.items[self.reveal.?].name.focus();
            changed = true;
        }
        v.rule(c);
        if (self.params.items.len == 0) {
            v.text(c, if (self.empty_parens) "空参数列表  ( )" else "无参数  (void)", 13, v.faint);
        } else {
            const columns = ui.div(c).row().wFull().gap(5).itemsCenter();
            ordinal(c, "#");
            readOnly(c, "参数类型", v.faint);
            readOnly(c, "参数名", v.faint);
            if (self.form) ui.div(c).w(if (small) 76 else 94).end();
            columns.end();
        }
        const list = ui.div(c).column().wFull().grow().clip();
        const h: f32 = if (self.form) 46 else 34;
        var rows = ui.list(c, .{ .count = self.params.items.len, .row_height = h, .scroll_to = if (self.reveal) |i| @as(f32, @floatFromInt(i)) * h else null });
        self.reveal = null;
        var swap: ?usize = null;
        var remove: ?usize = null;
        while (rows.next()) |i| {
            const p = &self.params.items[i];
            ui.keyInt(c, p.id);
            const row = ui.div(c).row().wFull().h(h).gap(5).itemsCenter();
            defer row.end();
            ordinal(c, c.print("{d}", .{i + 1}));
            if (!self.form) {
                readOnly(c, p.kind.text(), v.purple);
                readOnly(c, p.name.text(), v.blue);
                continue;
            }
            changed = input(c, &p.kind, c.print("参数 {d} 类型", .{i + 1}), submitted) or changed;
            changed = input(c, &p.name, c.print("参数 {d} 名称", .{i + 1}), submitted) or changed;
            const actions = ui.div(c).row().itemsCenter().gap(2);
            defer actions.end();
            if (action(c, "chevron.up", "上移", i != 0, small)) {
                swap = i - 1;
                self.reveal = i - 1;
            }
            if (action(c, "chevron.down", "下移", i + 1 < self.params.items.len, small)) {
                swap = i;
                self.reveal = i + 1;
            }
            if (action(c, "xmark", "删除参数", true, small)) remove = i;
        }
        rows.end();
        list.end();
        if (swap) |i| std.mem.swap(Param, &self.params.items[i], &self.params.items[i + 1]);
        if (remove) |i| {
            var old = self.params.orderedRemove(i);
            old.deinit();
        }
        if (swap != null or remove != null) {
            c.focusId(0);
            changed = true;
        }
        if (changed) self.update(w, c, name);
    }
};

fn tab(c: *C, label: []const u8, active: bool) bool {
    ui.key(c, label);
    const b = ui.div(c).row().h(32).px(12).itemsCenter().rounded(6).bg(if (active) v.selected else v.elevated).hover(v.hover).control();
    defer b.end();
    v.text(c, label, 13, if (active) v.mint else v.muted);
    return b.clicked();
}

fn ordinal(c: *C, text: []const u8) void {
    const cell = ui.div(c).row().w(21);
    defer cell.end();
    v.mono(c, text, 12, v.faint);
}

fn readOnly(c: *C, text: []const u8, color: ui.Color) void {
    const cell = ui.div(c).row().w(0).grow().clip();
    defer cell.end();
    ui.text(c, text, .{ .size = 13, .mono = true, .color = color, .truncate = .ellipsis });
}

fn input(c: *C, buffer: *Buffer, label: []const u8, submitted: *bool) bool {
    const cell = ui.div(c).row().w(0).grow().clip();
    defer cell.end();
    const event = ui.textField(c, buffer, .{ .width = .fill, .size = 13, .mono = true, .label = label, .placeholder = label, .select_all_on_focus = true });
    if (event.submitted) submitted.* = true;
    return event.changed;
}

fn action(c: *C, icon: []const u8, label: []const u8, enabled: bool, small: bool) bool {
    if (!small) return v.tool(c, icon, label, enabled);
    ui.key(c, label);
    const b = ui.div(c).size(24, 30).center().rounded(5).hover(if (enabled) v.hover else v.bg).control().tooltip(label, .{});
    defer b.end();
    ui.icon(c, icon, .{ .size = 14, .color = if (enabled) v.muted else v.border });
    return enabled and b.clicked();
}
