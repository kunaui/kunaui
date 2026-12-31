const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const v = @import("style.zig");
const W = @import("workspace.zig").Workspace;
const C = ui.Context;
const Writer = std.Io.Writer;

const Node = struct {
    space: []const u8,
    offset: u64,
    size: u32,

    fn write(n: Node, out: *Writer) !void {
        try out.print("{s}[0x{x}]:{d}", .{ n.space, n.offset, n.size });
    }

    fn matches(n: Node, q: []const u8) bool {
        return contains(n.space, q) or addressMatches(n.offset, q);
    }
};

pub const Op = struct {
    opcode: []const u8,
    output: ?Node = null,
    inputs: []const Node,

    fn write(op: Op, out: *Writer) !void {
        if (op.output) |n| {
            try n.write(out);
            try out.writeAll(" = ");
        }
        try out.writeAll(op.opcode);
        if (op.inputs.len != 0) try out.writeByte(' ');
    }

    fn inputsText(op: Op, out: *Writer) !void {
        for (op.inputs, 0..) |n, i| {
            if (i != 0) try out.writeAll(", ");
            try n.write(out);
        }
    }

    fn category(op: Op) Filter {
        if (std.mem.eql(u8, op.opcode, "LOAD") or std.mem.eql(u8, op.opcode, "STORE")) return .memory;
        inline for (.{ "CALL", "CALLIND", "CBRANCH", "BRANCH", "BRANCHIND", "RETURN" }) |name| {
            if (std.mem.eql(u8, op.opcode, name)) return .flow;
        }
        return .all;
    }

    fn matches(op: Op, q: []const u8) bool {
        if (contains(op.opcode, q)) return true;
        if (op.output) |n| if (n.matches(q)) return true;
        for (op.inputs) |n| if (n.matches(q)) return true;
        return false;
    }
};

fn contains(s: []const u8, q: []const u8) bool {
    return std.ascii.findIgnoreCase(s, q) != null;
}

fn addressMatches(addr: u64, q: []const u8) bool {
    var buf: [18]u8 = undefined;
    return contains(std.fmt.bufPrint(&buf, "0x{x}", .{addr}) catch unreachable, q);
}

// 旧图没有 ops。空数组则表示引擎没有为这条指令生成操作。
pub fn recorded(page: *const kuna.Snapshot) bool {
    return page.blocks.len != 0 and page.blocks[0].instructions[0].ops != null;
}

pub fn available(w: *const W) bool {
    return w.inventory != null and w.database == null and !w.busy() and @import("tab_sync.zig").code(w.current);
}

const Filter = enum { all, memory, flow };
const Hit = struct {
    block: u32,
    index: u32,
    first: u32,

    fn instruction(h: Hit, page: *const kuna.Snapshot) kuna.Instruction {
        return page.blocks[h.block].instructions[h.index];
    }
};

pub const State = struct {
    hits: std.ArrayList(Hit) = .empty,
    generation: ?usize = null,
    filter: Filter = .all,
    cursor: usize = 0,
    reveal: bool = false,
    reveal_ops: bool = false,
    count: usize = 0,
    total: usize = 0,

    pub fn deinit(s: *State, a: std.mem.Allocator) void {
        s.hits.deinit(a);
    }

    pub fn open(s: *State, w: *W) void {
        s.generation = null;
        s.filter = .all;
        w.input.focus();
    }

    fn select(s: *State, i: usize) void {
        s.cursor = i;
        s.reveal_ops = true;
    }

    fn collect(s: *State, w: *W, page: *const kuna.Snapshot) void {
        const focus = if (s.generation == page.generation and s.hits.items.len != 0) s.hits.items[s.cursor].instruction(page).address else w.selected_address;
        const q = std.mem.trim(u8, w.input.text(), " \t");
        s.generation = page.generation;
        s.hits.clearRetainingCapacity();
        s.count = 0;
        s.total = 0;
        s.select(0);
        s.reveal = true;
        for (page.blocks, 0..) |block, b| for (block.instructions, 0..) |ins, i| {
            const ops = ins.ops orelse &.{};
            s.count += 1;
            s.total += ops.len;
            const match = q.len == 0 or contains(ins.mnemonic, q) or contains(ins.operands, q) or addressMatches(ins.address, q);
            var first: ?usize = if (match and s.filter == .all) 0 else null;
            if (first == null) for (ops, 0..) |op, j| {
                if (s.filter != .all and s.filter != op.category()) continue;
                if (match or op.matches(q)) {
                    first = j;
                    break;
                }
            };
            if (first) |j| {
                if (ins.address == focus) s.select(s.hits.items.len);
                s.hits.append(w.engine.gpa, .{ .block = @intCast(b), .index = @intCast(i), .first = @intCast(j) }) catch @panic("OOM");
            }
        };
    }
};

fn reveal(c: *C, rect: ?ui.Rect, pending: *bool, index: usize, height: f32) ?f32 {
    if (!pending.*) return null;
    const r = rect orelse {
        c.frameIn(0);
        return null;
    };
    pending.* = false;
    return @max(0, @as(f32, @floatFromInt(index)) * height - r.h * 0.35);
}

fn line(c: *C, text: []const u8, color: ui.Color) void {
    const clipped = ui.div(c).row().w(0).grow().clip().tooltip(text, .{});
    defer clipped.end();
    ui.text(c, text, .{ .size = 13, .mono = true, .color = color, .truncate = .ellipsis });
}

fn instructions(s: *State, c: *C, page: *const kuna.Snapshot, compact: bool) bool {
    const height: f32 = if (compact) 34 else 51;
    ui.key(c, "ir-instructions");
    const rows: f32 = @floatFromInt(@min(3, s.hits.items.len));
    const pane = (if (compact) ui.div(c).wFull().h(@min(rows * height + 2, c.size.h * 0.19)) else ui.div(c).w(@min(284, c.size.w * 0.32)).hFull()).column().clip().rounded(6).bg(v.bg).border(v.border);
    defer pane.end();
    const scroll = reveal(c, pane.interaction().rect, &s.reveal, s.cursor, height);
    var list = ui.list(c, .{ .count = s.hits.items.len, .row_height = height, .scroll_to = scroll });
    defer list.end();
    while (list.next()) |i| {
        const ins = s.hits.items[i].instruction(page);
        const active = i == s.cursor;
        const row = (if (compact) ui.div(c).row().itemsCenter().gap(10) else ui.div(c).column().justifyCenter().gap(4)).h(height).wFull().px(10).clip().bg(if (active) v.selected else v.bg).hover(v.hover).control();
        defer row.end();
        const address = c.print("0x{x}", .{ins.address});
        if (!compact) {
            const head = ui.div(c).row().itemsCenter().wFull();
            v.mono(c, address, 13, if (active) v.accent else v.muted);
            v.space(c);
            if (ins.ops) |ops| v.text(c, c.print("{d} 项", .{ops.len}), 11, v.faint);
            head.end();
        } else v.mono(c, address, 12, if (active) v.accent else v.muted);
        const desc = c.print("{s} {s}", .{ ins.mnemonic, ins.operands });
        if (compact) line(c, desc, v.ink) else {
            const body = ui.div(c).row().wFull();
            line(c, desc, v.ink);
            body.end();
        }
        c.addA11y(row.index, .button, address, desc, active, true);
        if (row.clicked()) {
            s.select(i);
            c.changed = true;
            if (c.input.click_count == 2) return true;
        }
    }
    return false;
}

fn operations(s: *State, c: *C, page: *const kuna.Snapshot, compact: bool, q: []const u8) void {
    const hit = s.hits.items[s.cursor];
    const ins = hit.instruction(page);
    ui.key(c, "ir-ops");
    const pane = (if (compact) ui.div(c).wFull().h(0) else ui.div(c).w(0).hFull()).column().grow().clip().rounded(6).bg(v.bg).border(v.border);
    defer pane.end();
    const head = ui.div(c).row().wFull().px(10).itemsCenter().gap(10).h(34).bg(v.elevated);
    v.mono(c, c.print("0x{x}", .{ins.address}), 13, v.accent);
    line(c, c.print("{s} {s}", .{ ins.mnemonic, ins.operands }), v.ink);
    if (!compact) v.mono(c, c.print("块 0x{x}", .{page.blocks[hit.block].start}), 12, v.faint);
    head.end();
    const ops = ins.ops orelse return v.text(c, "该指令缺少 P-code 记录", 13, v.gold);
    if (ops.len == 0) return v.text(c, "该指令没有 P-code 操作", 13, v.muted);
    const height: f32 = if (compact) 62 else 48;
    const scroll = reveal(c, pane.interaction().rect, &s.reveal_ops, hit.first, height);
    var list = ui.list(c, .{ .count = ops.len, .row_height = height, .scroll_to = scroll });
    defer list.end();
    while (list.next()) |i| {
        const op = ops[i];
        const category = op.category();
        const color = switch (category) {
            .memory => v.mint,
            .flow => v.gold,
            .all => v.purple,
        };
        const marked = (s.filter != .all and category == s.filter) or (q.len > 0 and op.matches(q));
        var text: Writer.Allocating = .init(c.alloc());
        op.write(&text.writer) catch return;
        const start = text.written().len;
        op.inputsText(&text.writer) catch return;
        const full = text.written();
        const row = ui.div(c).column().wFull().h(height).px(10).gap(3).justifyCenter().clip().bg(if (marked) v.selected else v.bg).hover(v.hover).control().tooltip(c.print("{s}\n点击复制此操作", .{full}), .{});
        defer row.end();
        const first = ui.div(c).row().wFull().gap(9).itemsCenter().clip();
        v.mono(c, c.print("{d:0>2}", .{i}), 12, v.faint);
        v.mono(c, op.opcode, 13, color);
        if (op.output) |out| line(c, c.print("→ {s}[0x{x}]:{d}", .{ out.space, out.offset, out.size }), v.blue);
        first.end();
        const args = ui.div(c).column().wFull().pl(24).clip();
        const inputs = if (op.inputs.len == 0) "无输入" else full[start..];
        if (compact) {
            ui.text(c, inputs, .{ .size = 12, .mono = true, .color = v.muted, .wrap = true, .max_lines = 2 });
        } else {
            ui.text(c, inputs, .{ .size = 13, .mono = true, .color = v.muted, .truncate = .ellipsis });
        }
        args.end();
        if (row.clicked()) c.clipboard.write(c.clipboard.ctx, full);
    }
}

fn jump(w: *W, c: *C, addr: u64, kind: kuna.Kind) void {
    w.dismiss(c);
    w.navigate(.{ .address = w.current.address, .symbol = w.current.symbol, .kind = kind, .focus = addr, .byte = if (kind == .assembly) addr else null });
}

fn copy(c: *C, ins: kuna.Instruction) void {
    var out: Writer.Allocating = .init(c.alloc());
    out.writer.print("0x{x}  {s} {s}\n", .{ ins.address, ins.mnemonic, ins.operands }) catch return;
    for (ins.ops orelse return, 0..) |op, i| {
        out.writer.print("{d:0>2}  ", .{i}) catch return;
        op.write(&out.writer) catch return;
        op.inputsText(&out.writer) catch return;
        out.writer.writeByte('\n') catch return;
    }
    c.clipboard.write(c.clipboard.ctx, out.written());
}

pub fn view(w: *W, c: *C) void {
    const s = &w.pcode;
    const data = w.cached(.graph);
    if (data == null or !recorded(data.?)) {
        if (w.offline) return v.text(c, "离线库没有 P-code，请重新关联原文件。", 13, v.gold);
        if (w.loading != null) return v.text(c, "正在提取指令和 P-code…", 14, v.muted);
        ui.text(c, if (w.error_message.text().len != 0) w.error_message.text() else "当前函数没有可用的 P-code。", .{ .size = 13, .color = v.gold, .wrap = true });
        if (v.button(c, "", "重新提取", "", false)) w.openDialog(.pcode);
        return;
    }
    const page = data.?;
    const compact = c.size.w < 740;
    const up = c.shortcut(.{ .key = ui.Shortcut.up }) or c.input.key == .up;
    const down = c.shortcut(.{ .key = ui.Shortcut.down }) or c.input.key == .down;
    if (up or down) c.input.key = null;
    const field = ui.textField(c, &w.input, .{ .width = .fill, .placeholder = "查找地址、指令、操作码或地址空间" });
    var refresh = field.changed or s.generation != page.generation;
    const bar = ui.div(c).row().wFull().itemsCenter().gap(8).clip();
    const tabs = ui.div(c).row().w(if (compact) 192 else 256).p(3).gap(3).rounded(6).bg(v.elevated);
    inline for (.{ Filter.all, Filter.memory, Filter.flow }, .{ "全部", "访存", "控制流" }) |filter, title| {
        if (v.segment(c, title, s.filter == filter)) {
            s.filter = filter;
            refresh = true;
            c.changed = true;
        }
    }
    tabs.end();
    if (refresh) s.collect(w, page);
    v.space(c);
    if (page.truncated) v.text(c, "不完整", 12, v.gold);
    v.mono(c, c.print("{d}/{d}", .{ s.hits.items.len, s.count }), 12, v.mint);
    if (!compact) v.text(c, c.print("条指令   共 {d} 项操作", .{s.total}), 12, v.muted);
    bar.end();
    if (s.hits.items.len == 0) return v.text(c, "没有匹配的指令", 14, v.muted);
    if (up or down) {
        s.select(if (up) s.cursor -| 1 else @min(s.cursor + 1, s.hits.items.len - 1));
        s.reveal = true;
        c.changed = true;
    }
    const body = (if (compact) ui.div(c).column() else ui.div(c).row()).wFull().h(0).grow().clip().gap(8);
    const activate = instructions(s, c, page, compact);
    operations(s, c, page, compact, std.mem.trim(u8, w.input.text(), " \t"));
    body.end();
    const ins = s.hits.items[s.cursor].instruction(page);
    v.text(c, if (compact) "空间[偏移]:字节数  ·  点击操作复制" else "SLEIGH 原始操作   ·   空间[偏移]:字节数   ·   unique 为指令内临时值   ·   点击操作复制", 12, v.faint);
    const foot = ui.div(c).row().wFull().gap(6).itemsCenter().clip();
    defer foot.end();
    if (!compact) v.text(c, "↑ ↓ 选择指令    双击或 Enter 定位", 12, v.muted);
    v.space(c);
    if (ins.ops != null and v.button(c, "", "复制整条", "", false)) copy(c, ins);
    if (v.button(c, "", "控制流图", "", false)) return jump(w, c, ins.address, .graph);
    const kind: kuna.Kind = if (w.offline and w.cached(.assembly) == null) .graph else .assembly;
    if ((kind == .assembly and v.button(c, "", "反汇编", if (compact) "" else "Enter", true)) or activate or field.submitted or c.input.key == .enter) jump(w, c, ins.address, kind);
}
