const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const kuna = @import("kuna.zig");
const v = @import("style.zig");
const offsets = @import("offset_view.zig");
const eql = std.ascii.eqlIgnoreCase;
const starts = std.ascii.startsWithIgnoreCase;

fn oneOf(word: []const u8, comptime list: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, list, ' ');
    while (it.next()) |item| if (eql(word, item)) return true;
    return false;
}

fn call(op: []const u8) bool {
    return oneOf(op, "call callq callf bl blx blr jal jalr bsr");
}

fn branch(op: []const u8) bool {
    return starts(op, "j") or starts(op, "b.") or starts(op, "loop") or oneOf(op, "b br bx bra beq bne bge bgt ble blt bgeu bltu bcs bcc bmi bpl bvs bvc bhi bls cbz cbnz tbz tbnz");
}

pub fn opcode(op: []const u8) ui.Color {
    if (call(op)) return v.mint;
    if (branch(op)) return v.purple;
    if (starts(op, "ret") or oneOf(op, "trap int3 ud2 brk hlt eret")) return v.red;
    if (oneOf(op, "cmp test cmn tst cmpq")) return v.gold;
    return v.blue;
}

fn register(word: []const u8) bool {
    if (word.len < 2 or word.len > 8) return false;
    if (oneOf(word, "sp fp lr pc ip xzr wzr wsp nzcv cpsr rip eip eflags rflags fs gs cs ds ss es ra zero gp tp")) return true;
    const bare = if (word.len >= 3 and (std.ascii.toLower(word[0]) == 'e' or std.ascii.toLower(word[0]) == 'r')) word[1..] else word;
    if (oneOf(bare, "ax bx cx dx si di bp sp al bl cl dl ah bh ch dh sil dil bpl spl")) return true;
    const first = std.mem.findAny(u8, word, "0123456789") orelse return false;
    if (!oneOf(word[0..first], "r x w s d q h b v z p f a t k xmm ymm zmm mm st cr dr")) return false;
    var end = first;
    while (end < word.len and std.ascii.isDigit(word[end])) end += 1;
    return end == word.len or oneOf(word[end..], "b d w");
}

fn wordChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

const Token = struct {
    start: usize,
    end: usize,
    kind: enum { register, number, qualifier, punctuation, comment },
};

// 着色和命中共用边界。跳过引号、注释和寄存器里的数字。
fn next(text: []const u8, cursor: *usize) ?Token {
    var i = cursor.*;
    defer cursor.* = i;
    while (i < text.len) {
        const start = i;
        const ch = text[i];
        i += 1;
        if (ch == ';' or std.mem.startsWith(u8, text[start..], "//")) {
            i = text.len;
            return .{ .start = start, .end = i, .kind = .comment };
        }
        if (ch == '\'' or ch == '"') {
            while (i < text.len) {
                const byte = text[i];
                i += 1;
                if (byte == ch) break;
                if (byte == '\\' and i < text.len) i += 1;
            }
            continue;
        }
        if (!wordChar(ch)) {
            if (std.mem.findScalar(u8, "[](),*+-!#%$:", ch) == null) continue;
            return .{ .start = start, .end = i, .kind = .punctuation };
        }
        while (i < text.len and wordChar(text[i])) i += 1;
        const word = text[start..i];
        if (std.ascii.isDigit(ch)) {
            if ((start > 0 and text[start - 1] == '.') or (i < text.len and text[i] == '.')) continue;
            return .{ .start = start, .end = i, .kind = .number };
        }
        if (eql(word, "st") and text.len - i >= 3 and text[i] == '(' and text[i + 1] >= '0' and text[i + 1] <= '7' and text[i + 2] == ')') {
            i += 3;
            return .{ .start = start, .end = i, .kind = .register };
        }
        if (register(word)) return .{ .start = start, .end = i, .kind = .register };
        if (oneOf(word, "ptr byte word dword qword xmmword ymmword zmmword short near far lsl lsr asr ror uxtw sxtw")) return .{ .start = start, .end = i, .kind = .qualifier };
    }
    return null;
}

/// 只保存指令地址、字节区间和数值，不借用分析快照。
pub const Operand = struct {
    address: u64,
    start: usize,
    end: usize,
    value: u64,
    negative: bool,
    hex: bool,
    width: u8,

    fn parse(address: u64, text: []const u8, token: Token) ?Operand {
        const word = text[token.start..token.end];
        const hex = starts(word, "0x");
        const digits = if (hex) word[2..] else word;
        if (digits.len == 0 or std.mem.findScalar(u8, digits, '_') != null) return null;
        const value = std.fmt.parseInt(u64, digits, if (hex) 16 else 10) catch return null;
        var start = token.start;
        if (start > 0 and (text[start - 1] == '#' or text[start - 1] == '$')) start -= 1;
        const before = std.mem.trimEnd(u8, text[0..start], " \t");
        const minus = std.mem.endsWith(u8, before, "-");
        const negative = minus and value != 0;
        if (negative and value > 1 << 63) return null;
        if (minus and before.len == start) {
            start -= 1;
            if (start > 0 and (text[start - 1] == '#' or text[start - 1] == '$')) start -= 1;
        }
        // 仅按完整字节宽度给出补码解释，不推测目标寄存器宽度。
        const width: u8 = if (hex) switch (digits.len) {
            2, 4, 8, 16 => @intCast(digits.len * 4),
            else => 64,
        } else 64;
        return .{ .address = address, .start = start, .end = token.end, .value = value, .negative = negative, .hex = hex, .width = width };
    }

    pub fn signed(self: Operand) ?i64 {
        if (self.negative) return null;
        const shift: u6 = @intCast(64 - self.width);
        const n = @as(i64, @bitCast(self.value << shift)) >> shift;
        return if (n < 0) n else null;
    }

    pub fn ascii(self: Operand) ?u8 {
        if (self.negative or self.value < 0x20 or self.value > 0x7e) return null;
        return @intCast(self.value);
    }

    pub fn formatValue(self: Operand, c: *ui.Context, hex: bool) []const u8 {
        const sign: []const u8 = if (self.negative) "-" else "";
        if (hex) return c.print("{s}0x{x}", .{ sign, self.value });
        return c.print("{s}{d}", .{ sign, self.value });
    }
};

pub fn numberAt(address: u64, text: []const u8, start: usize) ?Operand {
    var i: usize = 0;
    while (next(text, &i)) |token| {
        if (token.kind != .number or token.end <= start) continue;
        const n = Operand.parse(address, text, token) orelse return null;
        return if (n.start == start) n else null;
    }
    return null;
}

const Hit = struct { reg: []const u8 = "", operand: ?Operand = null };

// 按实际字体和缩放测量，数字前的符号也可点选。
fn hit(w: *const W, c: *ui.Context, ins: kuna.Instruction, style: ui.TextStyle, x: f32) Hit {
    if (x < 0) return .{};
    const text = ins.operands;
    var i: usize = 0;
    while (next(text, &i)) |token| {
        if (token.kind != .register and token.kind != .number) continue;
        if (x >= ui.measureText(c, text[0..token.end], style, null).w) continue;
        const number = if (token.kind == .number) Operand.parse(ins.address, text, token) orelse return .{} else null;
        const start = if (number) |n| n.start else token.start;
        if (x < ui.measureText(c, text[0..start], style, null).w) return .{};
        if (number) |n| return .{ .operand = n };
        return .{ .reg = text[start..token.end] };
    }
    const labels = offsets.rows(w, ins);
    if (labels.len != 0) {
        var left = ui.measureText(c, text, style, null).w;
        for (labels) |row| {
            if (!row.active) continue;
            const right = left + ui.measureText(c, caption(c, row), style, null).w;
            if (x >= left and x < right) return .{ .operand = row.number };
            left = right;
        }
    }
    return .{};
}

pub fn pick(w: *W, c: *ui.Context, ins: kuna.Instruction, style: ui.TextStyle, x: f32) void {
    const picked = hit(w, c, ins, style, x);
    // 寄存器高亮可以跨页保留。
    const reg = w.listing.register[0..picked.reg.len];
    @memcpy(reg, picked.reg);
    w.register_name = reg;
    w.operand = picked.operand;
}

pub fn selected(w: *const W) ?Operand {
    const n = w.operand orelse return null;
    if (w.current.kind != .assembly and w.current.kind != .graph) return null;
    return if (w.selected_address == n.address) n else null;
}

pub fn operands(c: *ui.Context, text: []const u8, size: f32, reg: []const u8) void {
    paint(c, text, .{ .size = size, .mono = true, .color = v.ink }, reg, null, null, &.{});
}

fn caption(c: *ui.Context, row: offsets.Row) []const u8 {
    return c.print("  → {s}", .{row.saved.label});
}

pub fn draw(w: *const W, c: *ui.Context, ins: kuna.Instruction, style: ui.TextStyle, mark: ?ui.Span) void {
    const number = if (w.operand != null and w.operand.?.address == ins.address) w.operand else null;
    const labels = offsets.rows(w, ins);
    paint(c, ins.operands, style, w.register_name, number, mark, labels);
    if (labels.len == 0) return;
    // 图节点按原指令定宽，只占剩余空间。完整字段名也显示在操作数栏。
    const box = ui.div(c).row().itemsCenter();
    defer box.end();
    if (w.current.kind == .graph) _ = box.w(0).grow().clip();
    for (labels) |row| {
        if (!row.active) continue;
        var font = style;
        font.color = if (number != null and number.?.start == row.number.start) v.gold else v.purple;
        ui.text(c, caption(c, row), font);
    }
}

fn paint(c: *ui.Context, text: []const u8, style: ui.TextStyle, reg: []const u8, number: ?Operand, mark: ?ui.Span, labels: []const offsets.Row) void {
    var spans: std.ArrayList(ui.Span) = .empty;
    var i: usize = 0;
    while (next(text, &i)) |token| {
        const tint = switch (token.kind) {
            .register => v.mint,
            .number => v.gold,
            .qualifier => v.purple,
            .punctuation => v.muted,
            .comment => v.faint,
        };
        const match = if (number) |n| token.start >= n.start and token.end <= n.end else token.kind == .register and eql(reg, text[token.start..token.end]);
        const field = for (labels) |row| {
            if (row.active and token.kind == .number and token.end == row.number.end) break true;
        } else false;
        spans.append(c.alloc(), .{ .start = @intCast(token.start), .end = @intCast(token.end), .color = if (match) v.gold else if (field) v.purple else tint, .background = if (match) v.gold.alpha(0.22) else null, .underline = match or field }) catch @panic("OOM");
    }
    if (mark) |span| spans.append(c.alloc(), span) catch @panic("OOM");
    ui.richText(c, text, spans.items, style);
}

fn chip(c: *ui.Context, width: f32, label: []const u8, value: []const u8, color: ui.Color) void {
    ui.key(c, label);
    const box = ui.div(c).row().h(26).maxW(@max(1, width - 16)).px(8).gap(7).itemsCenter().rounded(5).bg(v.elevated).hover(v.hover).clip().control().tooltip(c.print("复制{s}  {s}", .{ label, value }), .{});
    defer box.end();
    v.text(c, label, 12, v.muted);
    v.mono(c, value, 13, color);
    if (box.clicked()) c.clipboard.write(c.clipboard.ctx, value);
}

pub fn footer(w: *W, c: *ui.Context, width: f32) void {
    const n = selected(w) orelse return;
    v.rule(c);
    ui.key(c, "operand");
    const bar = ui.div(c).row().wFull().px(8).py(5).gap(6).itemsCenter().wrapRows(4).bg(v.panel).clip();
    defer bar.end();
    if (width >= 580) v.text(c, "操作数", 12, v.muted);
    chip(c, width, "十六进制", n.formatValue(c, true), v.gold);
    chip(c, width, "十进制", n.formatValue(c, false), v.mint);
    if (n.signed()) |s| chip(c, width, c.print("有符号 {d} 位", .{n.width}), c.print("{d}", .{s}), v.blue);
    if (n.ascii()) |ch| chip(c, width, "ASCII", c.print("{c}", .{ch}), v.purple);
    if (w.offset_view.entries.items.len != 0) {
        if (instruction(w, n)) |ins| {
            if (offsets.current(w, ins, n)) |row| chip(c, width, if (row.active) "结构体偏移" else "偏移已失效", row.saved.label, if (row.active) v.purple else v.gold);
        }
    }
    if (v.tool(c, "xmark", "清除操作数选择", true)) {
        w.operand = null;
        c.changed = true;
    }
}

pub const Target = struct {
    addr: u64,
    data: bool,
    start: usize,

    // 多操作数指令只允许跟随真正的目标字面量。
    pub fn matches(t: Target, number: ?Operand) bool {
        const n = number orelse return true;
        return t.start >= n.start and t.start < n.end and !n.negative and n.value == t.addr;
    }

    pub fn symbol(t: Target, w: *const W) ?[]const u8 {
        if (w.map.imports.get(t.addr)) |import| return import;
        if (t.data) return w.book.label(t.addr, if (w.types.managed.data.usage(t.addr)) |u| u.label else @import("globals.zig").original(w, t.addr) orelse return null);
        if (w.book.managed.name(t.addr)) |name| return w.book.label(t.addr, name);
        const f = w.map.function(w, t.addr) orelse return null;
        if (f.address == t.addr) return w.book.name(f);
        const n = w.book.at(t.addr);
        return if (n.local() and n.owner == f.address) n.alias else null;
    }

    // 右键点链接与点地址字面量选择同一操作数。
    pub fn pick(t: Target, w: *W, ins: kuna.Instruction) void {
        var cursor = t.start;
        const token = next(ins.operands, &cursor).?;
        w.operand = Operand.parse(ins.address, ins.operands, token);
        w.register_name = "";
    }

    pub fn visit(t: Target, w: *W) void {
        if (t.data) return w.navigate(.{ .kind = .hex, .address = t.addr, .data_only = true });
        if (w.current.kind == .graph) {
            if (w.page()) |p| for (p.blocks) |block| {
                if (block.start != t.addr) continue;
                var loc = w.current;
                loc.focus = t.addr;
                loc.byte = null;
                return w.navigate(loc);
            };
        }
        w.openAt(t.addr, .assembly);
    }
};

fn absolute(text: []const u8, begin: usize, end: usize) ?Target {
    const tail = std.mem.trimStart(u8, text[begin..end], " \t#");
    const s = std.mem.trimEnd(u8, tail, " \t");
    if (!starts(s, "0x") or s.len < 3) return null;
    for (s[2..]) |ch| if (!std.ascii.isHex(ch)) return null;
    const addr = std.fmt.parseInt(u64, s[2..], 16) catch return null;
    return .{ .addr = addr, .data = false, .start = end - tail.len };
}

fn lastAddress(text: []const u8) ?Target {
    const offset = if (std.mem.findScalarLast(u8, text, ',')) |pos| pos + 1 else 0;
    return absolute(text, offset, text.len);
}

pub fn jumpDestination(ins: kuna.Instruction) ?u64 {
    if (!branch(ins.mnemonic) or call(ins.mnemonic)) return null;
    return (lastAddress(ins.operands) orelse return null).addr;
}

// 仅接受直接跳转和绝对内存地址，不把位移或立即数当作指针。
pub fn resolve(w: *const W, ins: kuna.Instruction) ?Target {
    const text = ins.operands;
    const transfer = call(ins.mnemonic) or branch(ins.mnemonic);
    if (std.mem.findScalar(u8, text, '[')) |left| {
        const right = std.mem.findScalar(u8, text, ']') orelse return null;
        if (right <= left or std.mem.findScalar(u8, text[0..left], ':') != null) return null;
        var t = absolute(text, left + 1, right) orelse return null;
        if (!w.map.mapped(t.addr) and w.map.function(w, t.addr) == null) return null;
        t.data = !eql(ins.mnemonic, "lea") or (w.map.function(w, t.addr) == null and w.book.managed.name(t.addr) == null);
        return t;
    }
    if (!transfer and !oneOf(ins.mnemonic, "adr adrp adrl")) return null;
    // JALR 的最后一项是寄存器相对位移。
    if (eql(ins.mnemonic, "jalr")) return null;
    var t = lastAddress(text) orelse return null;
    if (transfer) return t;
    if (!w.map.mapped(t.addr) and !eql(ins.mnemonic, "adrl")) return null;
    t.data = w.map.function(w, t.addr) == null and w.book.managed.name(t.addr) == null;
    return t;
}

pub fn instruction(w: *const W, number: Operand) ?kuna.Instruction {
    const page = w.page() orelse return null;
    const ins = switch (w.current.kind) {
        .assembly => @import("adrl.zig").index(w, page).instruction(page, page.instructionAt(number.address) orelse return null),
        .graph => blk: {
            const pos = w.diagram.focus orelse return null;
            break :blk page.blocks[pos.block].instructions[pos.row];
        },
        else => return null,
    };
    return if (ins.address == number.address) ins else null;
}

pub fn renameTarget(w: *const W, number: Operand) ?Target {
    const ins = instruction(w, number) orelse return null;
    const t = resolve(w, ins) orelse return null;
    if (!t.matches(number)) return null;
    if (t.data) {
        if (call(ins.mnemonic) or branch(ins.mnemonic) or w.map.imports.contains(t.addr)) return null;
    } else if (!call(ins.mnemonic)) return null;
    return t;
}

pub fn preview(w: *W, c: *ui.Context, ins: kuna.Instruction, style: ui.TextStyle, box: anytype, target: Target) void {
    const rect = c.rects.get(c.node(box.index).id) orelse return;
    if (!rect.contains(c.input.mouse)) return;
    if (target.matches(hit(w, c, ins, style, c.input.mouse.x - rect.x).operand)) @import("preview.zig").attach(w, c, box, target);
}

pub fn follow(w: *W) void {
    const p = w.page() orelse return;
    if (w.current.kind == .assembly) {
        const idx = p.instructionAt(w.selected_address) orelse return;
        const pairs = @import("adrl.zig").index(w, p);
        const ins = pairs.instruction(p, pairs.original(pairs.visual(idx)));
        if (@import("data_listing.zig").isData(w, ins)) return;
        if (resolve(w, ins)) |t| if (t.matches(selected(w))) t.visit(w);
    } else if (w.current.kind == .graph) {
        for (p.blocks) |block| for (block.instructions) |ins| {
            if (ins.address == w.selected_address) {
                if (resolve(w, ins)) |t| if (t.matches(selected(w))) t.visit(w);
                return;
            }
        };
    }
}

pub fn link(w: *W, c: *ui.Context, t: Target, index: usize, secondary: bool) enum { none, visit, select } {
    const label = t.symbol(w) orelse if (t.data) c.print("data_{x}", .{t.addr}) else c.print("loc_{x}", .{t.addr});
    const target = ui.div(c).row().pl(if (c.size.w < 740) 8 else 15).itemsCenter().gap(5).control();
    @import("preview.zig").attach(w, c, target, t);
    defer target.end();
    const color = if (target.interaction().hovered) v.ink else if (t.data) v.mint else v.blue;
    ui.icon(c, "arrow.right", .{ .size = 12, .color = color });
    const box = ui.div(c).row().maxW(if (w.book.managed.name(t.addr) != null or w.types.managed.data.usage(t.addr) != null) 380 else 140).clip();
    ui.text(c, label, .{ .size = 12, .color = color, .mono = true, .truncate = .ellipsis });
    box.end();
    if (secondary) {
        const rect = c.rects.get(target.id()) orelse return .none;
        if (rect.contains(c.input.mouse)) return .select;
    } else if (@import("context_menu.zig").open(w, c, target, .assembly, index)) return .select;
    if (!target.clicked()) return .none;
    c.focusId(0);
    return .visit;
}
