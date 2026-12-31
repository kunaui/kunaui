const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const kuna = @import("kuna.zig");
const source = @import("source.zig");
const layout = @import("type_layout.zig");
const cc = @import("convention.zig");
const v = @import("style.zig");
const A = std.mem.Allocator;
const C = ui.Context;
const eq = std.mem.eql;
const Reg = cc.Register;
const Page = kuna.Snapshot;

const Row = struct {
    declaration: []const u8,
    location: cc.Location,
    local: ?usize = null,
    uses: usize = 0,
};

const Hit = struct {
    address: ?u64,
    index: usize,
    line: ?usize = null,
    local: ?usize = null,
    regs: u32 = 0,
    returns: bool = false,

    fn matches(h: Hit, row: Row, result: bool) bool {
        if (h.returns and result) return true;
        if (h.line != null) return h.local != null and h.local == row.local;
        return row.location == .reg and h.regs & row.location.reg.bit() != 0;
    }
};

const Tab = enum { positions, all, stack, returns, argument };
const Generations = struct {
    address: u64,
    object: ?*const Page,
    assembly: ?[*]const kuna.Instruction,
    instructions: usize,
    code: ?usize,

    fn current(w: *const W) Generations {
        return .{
            .address = w.current.address,
            .object = w.cached(.object),
            .assembly = if (w.cached(.assembly)) |p| p.instructions.ptr else null,
            .instructions = if (w.cached(.assembly)) |p| p.instructions.len else 0,
            .code = if (w.cached(.pseudocode)) |p| p.generation else null,
        };
    }
};

pub const State = struct {
    generations: ?Generations = null,
    target: cc.Abi = .unknown,
    model: ?cc.Model = null,
    abi: cc.Abi = .unknown,
    signature: []const u8 = "",
    note: ?[]const u8 = null,
    rows: std.ArrayList(Row) = .empty,
    hits: std.ArrayList(Hit) = .empty,
    filtered: std.ArrayList(usize) = .empty,
    counts: std.EnumArray(Reg, usize) = .initFill(0),
    tab: Tab = .positions,
    selected: usize = 0,
    cursor: usize = 0,
    reveal: bool = true,

    pub fn deinit(s: *State, a: A) void {
        if (s.signature.len != 0) a.free(s.signature);
        s.rows.deinit(a);
        s.hits.deinit(a);
        s.filtered.deinit(a);
        s.* = .{};
    }

    pub fn collect(s: *State, a: A, target: cc.Target, darwin: bool, code: ?*const Page, assembly: ?*const Page) A.Error!void {
        s.target = .resolve(target, .automatic);
        s.abi = s.target;
        if (code) |page| {
            try s.describe(a, target, darwin, page);
            try s.sourceHits(a, page);
        }
        if (assembly) |page| {
            for (page.instructions, 0..) |ins, i| {
                const regs = operands(s.target, ins);
                const ret = returning(ins.mnemonic);
                if (regs == 0 and !ret) continue;
                try s.hits.append(a, .{ .index = i, .address = ins.address, .regs = regs, .returns = ret });
                var mask = regs;
                while (mask != 0) : (mask &= mask - 1) s.counts.getPtr(@fromBackingInt(@intCast(@ctz(mask)))).* += 1;
            }
        }
        if (s.rows.items.len == 0) s.tab = .all;
    }

    fn describe(s: *State, a: A, target: cc.Target, darwin: bool, page: *const Page) A.Error!void {
        s.note = "未能解析当前原型，保留可核对的证据。";
        s.abi = .unknown;
        const header = source.Header.from(page) orelse return;
        const text = try std.mem.concat(a, u8, &.{ header.line[0..header.position], header.insert, header.line[header.position..] });
        std.mem.replaceScalar(u8, text, '\t', ' ');
        s.signature = text;
        const sig = source.Signature.parse(a, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        s.model = sig.model;
        s.abi = .resolve(target, sig.model);
        const head = cc.parse(text[0..header.position]) catch return;
        const paren = std.mem.findScalar(u8, sig.value, '(').?;
        const args = std.mem.trim(u8, sig.value[paren + 1 .. sig.value.len - 1], " ");
        const complex = std.mem.findAny(u8, args, "()[].") != null;
        var plan: cc.Placement = .{ .abi = s.abi, .darwin = darwin };
        const result = plan.result(if (head.pointers.len > 0) .integer else scalar(head.result));
        const result_type = if (head.pointers.len > 0) "指针" else head.result;
        try s.rows.append(a, .{ .declaration = result_type, .location = result });
        s.note = null;
        if (complex) {
            s.note = "数组、回调或可变参数需单独核对，未推算参数位置。";
            return;
        }
        if (args.len != 0 and !eq(u8, args, "void")) {
            var parts = std.mem.splitScalar(u8, args, ',');
            while (parts.next()) |part| {
                const member = layout.member(part);
                const kind = if (member) |m| parameterKind(m) else .unknown;
                const id = if (member) |m| parameter(page, m.name, s.rows.items.len - 1) else null;
                try s.rows.append(a, .{
                    .declaration = std.mem.trim(u8, part, " "),
                    .location = plan.argument(kind),
                    .local = id,
                    .uses = if (id) |i| page.index.locals[i].uses else 0,
                });
            }
        }
        if (plan.stopped) s.note = "未知类型可能改变后续寄存器或引入隐藏参数，相关位置未推算。";
    }

    fn sourceHits(s: *State, a: A, page: *const Page) A.Error!void {
        const idx = &page.index;
        if (idx.tokens.len == 0) return;
        for (0..page.lines.len) |line| {
            for (idx.row(line), idx.starts[line]..) |token, i| {
                if (token.decl != null) continue;
                const ret = token.is("keyword") and eq(u8, token.text, "return");
                if (!ret and !token.is("parameter")) continue;
                const sites = page.sourceAddresses(line);
                const address = if (token.address) |ip| (if (page.sourceSlot(line, ip) != null) ip else null) else if (sites.len == 1) sites[0] else null;
                try s.hits.append(a, .{ .line = line, .index = i, .local = idx.localId(token), .address = address, .returns = ret });
            }
        }
    }

    fn show(s: *State, a: A, tab: Tab, pos: usize) void {
        s.tab = tab;
        s.selected = pos;
        s.cursor = if (tab == .positions) pos else 0;
        s.reveal = true;
        s.filtered.clearRetainingCapacity();
        if (tab == .positions or tab == .all) return;
        for (s.hits.items, 0..) |hit, i| {
            const keep = switch (tab) {
                .stack => hit.regs & Reg.stack.bit() != 0,
                .returns => if (s.rows.items.len == 0) hit.returns else hit.matches(s.rows.items[0], true),
                .argument => hit.matches(s.rows.items[pos], false),
                else => unreachable,
            };
            if (keep) s.filtered.append(a, i) catch @panic("OOM");
        }
    }

    fn hitAt(s: *const State, i: usize) Hit {
        return s.hits.items[if (s.tab == .all) i else s.filtered.items[i]];
    }
};

fn parameter(page: *const Page, name: []const u8, pos: usize) ?usize {
    const idx = &page.index;
    if (pos >= idx.locals.len or idx.locals[pos].line != 0) return null;
    const token = idx.tokens[idx.locals[pos].token];
    return if (token.is("parameter") and eq(u8, token.text, name) and idx.localId(token) == pos) pos else null;
}

// 没有名字的 long double 等声明不能拆成整数参数。
fn parameterKind(member: layout.Member) cc.Scalar {
    if (std.mem.startsWith(u8, member.name, "__int")) return .unknown;
    inline for (.{ "char", "signed", "unsigned", "short", "long", "int", "float", "double", "void", "const", "volatile", "restrict", "_Complex" }) |name| {
        if (eq(u8, member.name, name)) return .unknown;
    }
    return scalar(member.kind);
}

fn scalar(kind: []const u8) cc.Scalar {
    if (eq(u8, kind, "void")) return .none;
    // 空类型库只接受内建标量和指针，无法确认的别名不参与分配。
    const types: layout.Types = .{ .abi = .lp64 };
    _ = types.resolve(kind, "") orelse return .unknown;
    if (std.mem.findScalar(u8, kind, '*') != null) return .integer;
    var words = std.mem.tokenizeScalar(u8, kind, ' ');
    while (words.next()) |word| if (eq(u8, word, "float") or eq(u8, word, "double")) return .float;
    return .integer;
}

fn returning(op: []const u8) bool {
    inline for (.{ "ret", "retq", "retn", "retaa", "retab" }) |name| if (std.ascii.eqlIgnoreCase(op, name)) return true;
    return false;
}

fn operands(target: cc.Abi, ins: kuna.Instruction) u32 {
    if (target == .unknown) return 0;
    const text = ins.operands;
    var mask: u32 = 0;
    var cursor: usize = 0;
    while (cursor < text.len) {
        const ch = text[cursor];
        if (ch == ';' or ch == '"' or ch == '\'' or ch == '<' or std.mem.startsWith(u8, text[cursor..], "//")) break;
        if (!std.ascii.isAlphanumeric(ch) and ch != '_') {
            cursor += 1;
            continue;
        }
        const start = cursor;
        while (cursor < text.len and (std.ascii.isAlphanumeric(text[cursor]) or text[cursor] == '_')) cursor += 1;
        if (Reg.from(target, text[start..cursor])) |reg| mask |= reg.bit();
    }
    if (!target.arm()) {
        inline for (.{ "push", "pushq", "pop", "popq", "leave", "enter" }) |op| {
            if (std.ascii.eqlIgnoreCase(ins.mnemonic, op)) mask |= Reg.stack.bit();
        }
    }
    return mask;
}

pub fn available(w: *const W) bool {
    return w.inventory != null and w.database == null and !w.busy() and !w.current.data_only and !w.current.kind.global() and
        (w.cached(.assembly) != null or w.cached(.pseudocode) != null or !w.offline);
}

pub fn open(w: *W) void {
    const s = &w.abi_evidence;
    const a = w.engine.gpa;
    s.deinit(a);
    const obj = if (w.cached(.object)) |p| p.object else null;
    s.collect(a, .current(w), if (obj) |o| eq(u8, o.format, "MachO") else false, w.cached(.pseudocode), w.cached(.assembly)) catch {
        s.deinit(a);
        s.note = "内存不足，无法分析调用约定。";
    };
    s.generations = .current(w);
}

fn describeLocation(c: *C, abi: cc.Abi, location: cc.Location) []const u8 {
    return switch (location) {
        .unknown => "待核对",
        .none => "无返回值",
        .reg => |reg| @tagName(reg),
        .stack => |offset| if (offset) |n| c.print("[{s}+0x{x}]", .{ if (abi.arm()) "SP" else "RSP", n }) else "栈上传递",
    };
}

fn drawHeader(w: *const W, c: *C, s: *const State) void {
    const compact = c.size.w < 660;
    const defaults = c.print("目标默认 · {s}", .{s.target.label()});
    const model = if (s.model) |m| (if (m == .automatic) "原型 · 自动" else c.print("显式 · {s} → {s}", .{ m.label(), s.abi.label() })) else "原型 · 未知";
    const top = ui.div(c).wFull().gap(if (compact) 3 else 16);
    if (compact) _ = top.column() else _ = top.row().itemsCenter();
    v.text(c, defaults, 13, v.muted);
    v.text(c, model, 13, if (s.abi == .unknown) v.gold else v.mint);
    top.end();
    const info = if (s.signature.len != 0) c.print("0x{x}  {s}", .{ w.current.address, s.signature }) else c.print("0x{x} · 未缓存可用原型", .{w.current.address});
    const caption = ui.div(c).column().wFull().tooltip(info, .{});
    ui.text(c, info, .{ .size = 14, .color = v.ink, .mono = true, .wrap = true, .max_lines = 2 });
    caption.end();
    ui.text(c, s.abi.rule(), .{ .size = 12, .color = v.blue, .wrap = true });
    if (s.note) |msg| ui.text(c, msg, .{ .size = 12, .color = v.gold, .wrap = true });
    const pages = if (w.busy()) "读取中…" else if (w.cached(.assembly) == null) "无反汇编缓存" else if (w.cached(.assembly).?.truncated) "反汇编已截断" else if (w.cached(.pseudocode) == null) "无伪代码缓存" else if (w.offline) "离线缓存" else "当前函数";
    ui.text(c, c.print("{s} · 位置按原型推算。寄存器、栈帧引用仅作线索，不能证明参数或返回值。", .{pages}), .{ .size = 12, .color = v.muted, .wrap = true });
}

fn change(w: *W, c: *C, tab: Tab, pos: usize) void {
    w.abi_evidence.show(w.engine.gpa, tab, pos);
    c.changed = true;
}

fn activate(w: *W, c: *C, index: usize) void {
    const s = &w.abi_evidence;
    if (s.tab == .positions) return change(w, c, if (index == 0) .returns else .argument, index);
    if (w.busy() or w.database != null) return;
    const hit = s.hitAt(index);
    w.dismiss(c);
    w.navigate(.{ .kind = if (hit.line != null) .pseudocode else .assembly, .address = w.current.address, .symbol = w.current.symbol, .focus = hit.address });
    if (hit.line) |line| {
        w.panels.last_code = w.selected_address;
        w.panels.code_line = line;
        w.source = .{ .token = hit.index, .reveal = line };
    }
}

fn rowView(w: *const W, c: *C, i: usize, height: f32) bool {
    const s = &w.abi_evidence;
    const row = ui.div(c).column().wFull().h(height).px(10).justifyCenter().gap(3).bg(if (s.cursor == i) v.selected else v.bg).hover(v.hover).control();
    defer row.end();
    const top = ui.div(c).row().wFull().itemsCenter().gap(8);
    const text = if (s.tab == .positions) blk: {
        const item = s.rows.items[i];
        v.text(c, if (i == 0) "返回值" else c.print("参数 {d}", .{i}), 13, v.ink);
        v.mono(c, describeLocation(c, s.abi, item.location), 13, if (item.location == .unknown) v.gold else v.mint);
        v.space(c);
        if (item.local != null) v.text(c, c.print("使用 {d}", .{item.uses}), 12, v.muted);
        if (item.location == .reg and w.cached(.assembly) != null) v.text(c, c.print("寄存器 {d}", .{s.counts.get(item.location.reg)}), 12, v.muted);
        break :blk c.print("{s}", .{item.declaration});
    } else blk: {
        const hit = s.hitAt(i);
        if (hit.address) |ip| v.mono(c, c.print("0x{x}", .{ip}), 13, v.mint) else v.text(c, "无映射地址", 12, v.faint);
        if (hit.line) |line| {
            const page = w.cached(.pseudocode).?;
            v.text(c, c.print("L{d} · {s}", .{ line + 1, if (hit.returns) "返回" else page.index.tokens[hit.index].text }), 12, v.blue);
            break :blk c.print("{s}", .{std.mem.trim(u8, page.lines[line], " \t")});
        }
        const ins = w.cached(.assembly).?.instructions[hit.index];
        if (hit.returns) v.text(c, "返回指令", 12, v.gold);
        if (hit.regs & Reg.stack.bit() != 0) v.text(c, "栈帧线索", 12, v.blue);
        if (hit.regs & ~Reg.stack.bit() != 0) v.text(c, "寄存器", 12, v.muted);
        break :blk c.print("{s} {s}", .{ ins.mnemonic, ins.operands });
    };
    top.end();
    _ = row.tooltip(text, .{});
    ui.text(c, text, .{ .size = 13, .color = v.ink, .mono = true, .truncate = .ellipsis });
    return row.clicked();
}

fn list(w: *W, c: *C, count: usize) void {
    const s = &w.abi_evidence;
    const body = ui.div(c).column().wFull().grow().h(56).rounded(8).clip().bg(v.bg);
    defer body.end();
    if (count == 0) {
        _ = body.center();
        v.text(c, if (s.tab == .positions) "暂无可解析的原型" else "缓存中未找到对应证据", 13, v.muted);
        return;
    }
    const up = c.shortcut(.{ .key = ui.Shortcut.up }) or c.input.key == .up;
    const down = c.shortcut(.{ .key = ui.Shortcut.down }) or c.input.key == .down;
    if (up or down) {
        c.input.key = null;
        s.cursor = if (up) s.cursor -| 1 else @min(s.cursor + 1, count - 1);
        s.reveal = true;
        c.changed = true;
    }
    if (c.shortcut(.{ .key = ui.Shortcut.enter }) or c.input.key == .enter) {
        c.input.key = null;
        return activate(w, c, s.cursor);
    }
    const height: f32 = 49;
    var scroll: ?f32 = null;
    if (s.reveal) {
        if (body.interaction().rect) |r| {
            scroll = @max(0, @as(f32, @floatFromInt(s.cursor)) * height - r.h * 0.4);
            s.reveal = false;
        } else c.frameIn(0);
    }
    var rows = ui.list(c, .{ .count = count, .row_height = height, .scroll_to = scroll });
    defer rows.end();
    while (rows.next()) |i| if (rowView(w, c, i, height)) return activate(w, c, i);
}

pub fn view(w: *W, c: *C) void {
    const s = &w.abi_evidence;
    if (s.generations == null or !std.meta.eql(s.generations.?, Generations.current(w))) open(w);
    drawHeader(w, c, s);
    const tabs = ui.div(c).row().wFull().gap(4).p(3).rounded(6).bg(v.elevated);
    if (v.segment(c, "推算位置", s.tab == .positions)) change(w, c, .positions, s.selected);
    if (v.segment(c, "全部证据", s.tab == .all)) change(w, c, .all, 0);
    if (v.segment(c, "栈帧", s.tab == .stack)) change(w, c, .stack, 0);
    if (v.segment(c, "返回", s.tab == .returns)) change(w, c, .returns, 0);
    tabs.end();
    const count = switch (s.tab) {
        .positions => s.rows.items.len,
        .all => s.hits.items.len,
        else => s.filtered.items.len,
    };
    if (s.tab == .argument) {
        const item = s.rows.items[s.selected];
        v.text(c, c.print("参数 {d} · {s} · {s}", .{ s.selected, describeLocation(c, s.abi, item.location), item.declaration }), 13, v.mint);
    }
    const tab = s.tab;
    list(w, c, count);
    if (w.dialog != .abi_evidence or tab != s.tab) return;
    const bar = ui.div(c).row().wFull().gap(6).itemsCenter();
    defer bar.end();
    const compact = c.size.w < 640;
    if (count > 0) v.text(c, c.print("{d}/{d}", .{ s.cursor + 1, count }), 12, v.muted);
    if (!compact) v.text(c, "↑ ↓ 选择", 12, v.muted);
    v.space(c);
    const code = w.cached(.pseudocode);
    if (code != null and code.?.lines.len > 0 and !w.offline and !w.busy() and w.database == null) {
        if (v.button(c, "", "编辑签名", "", false)) {
            w.dismiss(c);
            if (w.current.kind != .pseudocode) w.navigate(.{ .kind = .pseudocode, .address = w.current.address, .symbol = w.current.symbol });
            w.openDialog(.signature);
            w.prototype.open(w, code.?);
            return;
        }
    }
    if (count > 0 and (tab == .positions or (!w.busy() and w.database == null)) and v.button(c, "", if (tab == .positions) "查看证据" else "跳转", if (compact) "" else "Enter", true)) activate(w, c, s.cursor);
}
