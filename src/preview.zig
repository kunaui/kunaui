const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const assembly = @import("assembly.zig");
const pseudo = @import("pseudocode.zig");
const kuna = @import("kuna.zig");
const links = @import("field_link.zig");
const variables = @import("variables.zig");
const v = @import("style.zig");
const C = ui.Context;

fn show(c: *C, box: anytype, value: anytype) void {
    // 浮层在视图结束后绘制，只借用本帧数据。
    const T = @TypeOf(value);
    const p = c.alloc().create(T) catch @panic("OOM");
    p.* = value;
    _ = box.tooltipWith(@as(*const T, p), T.draw, .{ .delay = 0.35, .max_width = c.size.w, .background = v.panel, .border = v.border, .padding = .all(12), .radius = 10 });
}

fn code(c: *C, text: []const u8, color: ui.Color) void {
    ui.text(c, text, .{ .size = 13, .mono = true, .color = color, .truncate = .ellipsis });
}

fn names(w: *const W, c: *C, addr: u64, original: []const u8) void {
    const alias = w.book.at(addr).alias;
    if (alias.len != 0) code(c, alias, v.gold);
    if (original.len != 0 and !std.mem.eql(u8, original, alias)) {
        if (alias.len == 0) code(c, original, v.blue) else code(c, c.print("原名  {s}", .{original}), v.muted);
    }
}

fn metadata(w: *const W, c: *C, addr: u64, size: u64) void {
    const refs = w.pages.get(.{ .kind = .references, .address = addr });
    if (size == 0 and refs == null) return;
    const bar = ui.div(c).row().wFull().itemsCenter().gap(16);
    defer bar.end();
    if (size != 0) v.mono(c, c.print("{d} B", .{size}), 12, v.muted);
    if (refs) |p| v.text(c, c.print("交叉引用 {d} 处", .{p.references.len}), 12, v.mint);
}

fn function(w: *const W, c: *C, addr: u64, fallback: []const u8) void {
    const owner = w.map.function(w, addr);
    const exact = if (owner) |f| f.address == addr else false;
    const name = if (exact) owner.?.name else w.map.imports.get(addr) orelse fallback;
    names(w, c, addr, name);
    const methods = w.book.managed.at(addr);
    for (methods[0..@min(3, methods.len)]) |m| code(c, if (m.signature.len == 0) m.name else m.signature, v.mint);
    if (methods.len > 3) v.text(c, c.print("另有 {d} 个方法共享此入口", .{methods.len - 3}), 12, v.muted);
    if (w.cached(.object)) |page| if (page.virtual_methods.get(addr)) |pos| {
        const table = page.object.?.vtables.?[pos.table];
        code(c, c.print("虚表  {s}  #{d}  ·  {s}", .{ w.vtables.aliases.name(table), pos.slot, w.keys.hint(.vtables) }), v.mint);
    };
    if (w.pages.get(.{ .kind = .pseudocode, .address = addr })) |p| {
        if (p.lines.len > 0) ui.text(c, pseudo.lineText(w, c, p, 0, null), .{ .size = 13, .mono = true, .color = v.purple, .wrap = true, .max_lines = 3 });
    }
    metadata(w, c, addr, if (exact) owner.?.size else 0);
}

// 连续悬停只记索引或计数，不跨帧持有快照中的切片。
const Lookup = struct {
    frame: u64 = 0,
    page: usize = 0,
    target: u64 = 0,
    result: ?usize = null,

    fn changed(self: *Lookup, c: *C, page: *const kuna.Snapshot, target: u64) bool {
        const reset = self.frame + 1 < c.frame or self.page != page.generation or self.target != target;
        self.frame = c.frame;
        if (reset) {
            self.page = page.generation;
            self.target = target;
            self.result = null;
        }
        return reset;
    }
};

const Symbol = struct {
    workspace: *W,
    page: *const kuna.Snapshot,
    line: usize,
    token: usize,

    fn draw(self: *const Symbol, c: *C) void {
        const w = self.workspace;
        const page = self.page;
        const t = page.index.tokens[self.token];
        const field = t.is("field");
        const label = if (t.data() != null) "全局变量" else if (t.is("parameter")) "参数" else if (t.local()) "局部变量" else if (field) "字段" else "函数";
        const box = ui.div(c).column().w(@min(356, c.size.w - 52)).gap(8).clip();
        defer box.end();
        const top = ui.div(c).row().wFull().itemsCenter().gap(10);
        v.text(c, label, 13, v.mint);
        if (field or t.data() != null) @import("access.zig").classify(page.index.tokens, self.token).draw(c);
        if (t.data() orelse t.function) |addr| v.mono(c, c.print("0x{x}", .{addr}), 13, v.ink);
        if (pseudo.mapping(page, self.line, t.address)) |addr| {
            if (addr != t.function and (t.data() == null or c.size.w >= 460)) v.mono(c, c.print("映射 0x{x}", .{addr}), 12, v.muted);
        }
        v.space(c);
        if (t.local() or field or t.function != null or t.data() != null) {
            if ((t.function == null and t.data() == null) or c.size.w >= 460) v.text(c, if (t.local()) "使用位置" else "引用", 12, v.muted);
            v.keycap(c, w.keys.hint(.refs));
        }
        top.end();
        v.rule(c);
        if (t.data()) |addr| {
            const item = @import("globals.zig").at(w, addr);
            names(w, c, addr, if (item) |g| g.name else t.text);
            const kind = @import("global_types.zig").get(w, addr);
            if (kind.len > 0) code(c, kind, v.purple);
            metadata(w, c, addr, if (item) |g| g.size else 0);
            self.uses(c, null);
            const note = w.book.at(addr);
            if (note.comment.len != 0) v.text(c, note.comment, 12, v.gold);
        } else if (t.local()) {
            const local_id = page.index.localId(t) orelse return code(c, t.text, v.gold);
            const local = page.index.locals[local_id];
            const hint = w.variables.typeHint(w, c, page, local_id);
            const shown_type = if (hint.type_name.len != 0) hint.type_name else local.type_name;
            const identity = ui.div(c).row().wFull().itemsCenter().gap(8);
            if (shown_type.len != 0) code(c, shown_type, v.purple);
            code(c, t.text, v.gold);
            identity.end();
            const decl = pseudo.lineText(w, c, page, local.line, null);
            code(c, std.mem.trim(u8, decl, " \t"), v.ink);
            v.text(c, c.print("声明 L{d}    使用 {d} 次", .{ local.line + 1, local.uses }), 12, v.muted);
            if (hint.site) |site| {
                v.text(c, variables.explain(c, page, hint), 12, if (hint.confidence == .conflict) v.red else v.gold);
                if (site.line != local.line) code(c, std.mem.trim(u8, pseudo.lineText(w, c, page, site.line, null), " \t"), v.ink);
            }
        } else if (field) {
            const link = links.displayed(w, page, self.token) orelse {
                code(c, t.text, v.gold);
                return v.text(c, "类型未知", 12, v.muted);
            };
            code(c, c.print("{s}.{s}", .{ link.owner, link.name }), v.gold);
            if (link.definition) |def| code(c, c.print("{s} {s};", .{ def.member.kind, def.member.name }), v.purple);
            if (link.structure()) |def| self.layoutInfo(c, def);
            self.uses(c, link);
        } else if (t.function) |addr| {
            function(w, c, addr, t.text);
            self.uses(c, null);
            const note = w.book.at(addr);
            if (note.comment.len != 0) v.text(c, note.comment, 12, v.gold);
        } else code(c, t.text, v.blue);
    }

    fn layoutInfo(self: *const Symbol, c: *C, def: links.Definition) void {
        const w = self.workspace;
        const abi = links.targetAbi(w);
        const changed = c.state(Lookup, "field-layout").changed(c, self.page, self.token);
        const info = c.state(links.Measurement, "field-slot");
        if (changed or info.abi != abi) {
            info.* = .calculate(c.alloc(), abi, w.types.text, def);
        }
        if (info.slot) |slot| {
            v.text(c, c.print("{s} 估算 · +0x{x} · {d} B · 对齐 {d} B", .{ abi.?.label(), slot.offset, slot.size.bytes, slot.size.alignment }), 12, v.mint);
        } else if (abi) |target| {
            v.text(c, c.print("{s} · 字段布局未知", .{target.label()}), 12, v.gold);
        } else v.text(c, "目标 ABI 未知，无法估算布局。", 12, v.gold);
        const row = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer row.end();
        v.keycap(c, w.keys.hint(.follow));
        v.text(c, c.print("定位 {s}.{s}", .{ def.tag, self.page.index.tokens[self.token].text }), 12, v.muted);
    }

    fn uses(self: *const Symbol, c: *C, link: ?links.Link) void {
        const cache = c.state(Lookup, "symbol-uses");
        if (cache.changed(c, self.page, self.token)) {
            const index = self.page.index;
            const t = index.tokens[self.token];
            var count: usize = 0;
            if (link) |field| {
                for (index.members) |member| {
                    const name = links.displayName(self.workspace, self.page, member.token);
                    if (field.matches(&index, member.token, self.workspace.types.text, name)) count += 1;
                }
            } else {
                // 首行为签名，不计入本函数的调用位置。
                for (index.tokens[index.starts[1]..]) |other| {
                    if (t.same(other)) count += 1;
                }
            }
            cache.result = count;
        }
        v.text(c, c.print("本函数使用 {d} 次", .{cache.result.?}), 12, v.muted);
    }
};

pub fn symbol(w: *W, c: *C, box: anytype, page: *const kuna.Snapshot, line: usize, token: usize) void {
    // 同行切换标记时让上一条提示失效，再由控件重新计时。
    const hover = c.state(Lookup, "source-hover");
    const previous = hover.frame + 1 == c.frame and hover.page != 0;
    if (hover.changed(c, page, token) and previous and !c.input.pressed and !c.input.secondary) {
        c.frameIn(0);
        return;
    }
    show(c, box, Symbol{ .workspace = w, .page = page, .line = line, .token = token });
}

const Preview = struct {
    workspace: *const W,
    target: assembly.Target,

    fn draw(self: *const Preview, c: *ui.Context) void {
        const w = self.workspace;
        const target = self.target;
        const addr = target.addr;
        const box = ui.div(c).column().w(@min(416, c.size.w - 52)).gap(8).clip();
        defer box.end();
        const bar = ui.div(c).row().wFull().itemsCenter().gap(8);
        v.text(c, if (target.data) "数据预览" else "目标预览", 13, v.mint);
        v.mono(c, c.print("0x{x}", .{addr}), 13, v.ink);
        v.space(c);
        v.keycap(c, w.keys.hint(.follow));
        bar.end();
        v.rule(c);
        const note = w.book.at(addr);
        if (note.comment.len != 0) v.text(c, note.comment, 12, v.gold);
        if (target.data) return self.data(c);
        const owner = if (w.book.managed.name(addr) == null) w.map.function(w, addr) else null;
        if (owner != null and owner.?.address != addr) {
            code(c, c.print("{s} + 0x{x}", .{ w.book.name(owner.?), addr - owner.?.address }), v.blue);
            metadata(w, c, addr, 0);
        } else function(w, c, addr, "");
        const start = if (owner) |f| f.address else addr;
        const page = w.pages.get(.{ .kind = .assembly, .address = start }) orelse w.cached(.assembly);
        if (page) |p| {
            if (p.instructionAt(addr)) |idx| {
                const first = idx -| 1;
                for (p.instructions[first..@min(p.instructions.len, idx + 5)], first..) |ins, i| {
                    const row = ui.div(c).row().wFull().h(23).px(6).itemsCenter().gap(12).rounded(4).bg(if (i == idx) v.selected else v.panel).clip();
                    defer row.end();
                    v.mono(c, c.print("{x:0>8}", .{ins.address}), 12, if (i == idx) v.mint else v.faint);
                    v.mono(c, ins.mnemonic, 12, assembly.opcode(ins.mnemonic));
                    assembly.operands(c, ins.operands, 12, w.register_name);
                }
                return;
            }
        }
        v.text(c, c.print("目标尚未反汇编，按 {s} 打开。", .{w.keys.hint(.follow)}), 12, v.muted);
    }

    fn data(self: *const Preview, c: *ui.Context) void {
        const w = self.workspace;
        const addr = self.target.addr;
        if (w.map.imports.get(addr)) |import| {
            names(w, c, addr, import);
            metadata(w, c, addr, 0);
            v.text(c, c.print("导入槽 · 按 {s} 查看指针字节", .{w.keys.hint(.follow)}), 12, v.muted);
            return;
        }
        if (w.cached(.object)) |page| if (@import("vtables.zig").locate(page, addr)) |pos| {
            const table = page.object.?.vtables.?[pos.table];
            code(c, c.print("{s}  ·  {s}", .{ w.vtables.aliases.name(table), table.abi }), v.mint);
            if (table.rtti == addr) {
                code(c, "RTTI", v.purple);
            } else {
                const slot = table.slots[pos.slot];
                code(c, c.print("#{d}  {s}", .{ pos.slot, @import("vtables.zig").label(w, slot) }), v.blue);
                if (slot.target) |target| v.mono(c, c.print("→ 0x{x}", .{target}), 12, v.ink);
            }
            v.text(c, c.print("{d} 个槽位  ·  {s} 查看虚表", .{ table.slots.len, w.keys.hint(.vtables) }), 12, v.muted);
            return;
        };
        const item = dataSymbol(w, c, addr);
        names(w, c, addr, if (item) |s| s.name else "");
        const kind = @import("global_types.zig").get(w, addr);
        if (kind.len != 0) code(c, kind, v.purple);
        metadata(w, c, addr, if (item) |s| s.size else 0);
        if (w.pages.get(.{ .kind = .hex, .address = addr })) |p| {
            if (p.start == addr and p.hex.len > 0) v.mono(c, p.hex[0..@min(p.hex.len, 32)], 13, v.gold);
        }
        if (w.cached(.strings)) |page| {
            if (@import("strings.zig").lookup(page, addr)) |s| {
                v.mono(c, s.encoding, 11, v.faint);
                if (s.xrefs_count != 0 and !w.pages.contains(.{ .kind = .references, .address = addr })) {
                    v.text(c, c.print("交叉引用 {d} 处", .{s.xrefs_count}), 12, v.mint);
                }
                code(c, s.text, v.mint);
                return;
            }
        }
        v.text(c, c.print("按 {s} 查看目标字节。", .{w.keys.hint(.follow)}), 12, v.muted);
    }

    fn dataSymbol(w: *const W, c: *C, addr: u64) ?kuna.Item {
        const page = w.cached(.object) orelse return null;
        const symbols = page.object.?.symbols;
        const cache = c.state(Lookup, "data-symbol");
        if (cache.changed(c, page, addr)) {
            for (symbols, 0..) |item, i| {
                if (item.code or item.address != addr or item.name.len == 0) continue;
                cache.result = i;
                break;
            }
        }
        return if (cache.result) |i| symbols[i] else null;
    }
};

pub fn attach(w: *const W, c: *ui.Context, box: anytype, target: assembly.Target) void {
    if (w.dialog != null or w.menu != null) return;
    const rect = c.rects.get(c.node(box.index).id) orelse return;
    if (!rect.contains(c.input.mouse)) return;
    show(c, box, Preview{ .workspace = w, .target = target });
}
