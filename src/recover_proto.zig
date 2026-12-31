const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Snapshot = @import("kuna.zig").Snapshot;
const Cache = @import("project.zig").Cache;
const source = @import("source.zig");
const scan = @import("argument_scan.zig");
const convention = @import("convention.zig");
const v = @import("style.zig");
const A = std.mem.Allocator;
const C = ui.Context;
const eq = std.mem.eql;

pub const Evidence = struct {
    caller: u64,
    site: u64,
    type_name: []const u8,

    fn before(_: void, lhs: Evidence, rhs: Evidence) bool {
        if (lhs.caller != rhs.caller) return lhs.caller < rhs.caller;
        if (lhs.site != rhs.site) return lhs.site < rhs.site;
        return std.mem.lessThan(u8, lhs.type_name, rhs.type_name);
    }
};

pub const Row = struct {
    position: ?usize,
    name: []const u8,
    current: []const u8,
    inferred: ?[]const u8 = null,
    evidence: []const Evidence = &.{},
    conflict: bool = false,

    fn changed(row: Row) bool {
        return !sameType(row.current, row.inferred orelse return false);
    }
};

pub const Proposal = struct {
    address: u64 = 0,
    original: []const u8 = "",
    proposed: ?[]const u8 = null,
    reason: ?[]const u8 = null,
    rows: []const Row = &.{},
    calls: usize = 0,
    skipped: usize = 0,
    conflicts: usize = 0,

    fn blocked(p: Proposal, reason: []const u8) Proposal {
        var result = p;
        result.reason = reason;
        return result;
    }

    fn same(lhs: Proposal, rhs: Proposal) bool {
        if (lhs.address != rhs.address or lhs.calls != rhs.calls or lhs.skipped != rhs.skipped or
            lhs.rows.len != rhs.rows.len or !eq(u8, lhs.original, rhs.original) or
            !eq(u8, lhs.proposed orelse return false, rhs.proposed orelse return false)) return false;
        for (lhs.rows, rhs.rows) |l, r| {
            if (l.evidence.len != r.evidence.len) return false;
            for (l.evidence, r.evidence) |x, y| {
                if (x.caller != y.caller or x.site != y.site or !eq(u8, x.type_name, y.type_name)) return false;
            }
        }
        return true;
    }
};

// 只忽略空白差异，保留指针层数、限定符和有符号性。
fn typePart(rest: *[]const u8) []const u8 {
    const text = std.mem.trimStart(u8, rest.*, " ");
    if (text.len == 0) return "";
    const n = if (text[0] == '*') 1 else std.mem.findAny(u8, text, " *") orelse text.len;
    rest.* = text[n..];
    return text[0..n];
}

pub fn sameType(lhs: []const u8, rhs: []const u8) bool {
    if (eq(u8, lhs, rhs)) return true;
    var x = lhs;
    var y = rhs;
    while (true) {
        const part = typePart(&x);
        if (!eq(u8, part, typePart(&y))) return false;
        if (part.len == 0) return true;
    }
}

const Collector = struct {
    proposal: *Proposal,
    buckets: []std.ArrayList(Evidence),
    closes: std.ArrayList(u8) = .empty,

    fn observe(self: *Collector, a: A, page: *const Snapshot, call: usize, pos: usize, local: ?usize) A.Error!void {
        const index = &page.index;
        if (local) |id| {
            if (index.locals[id].token < call and scan.unique(index, id)) {
                if (scan.declared(page, id)) |kind| {
                    if (!eq(u8, kind, "void") and !convention.contains(kind)) {
                        try self.buckets[pos].append(a, .{
                            .caller = page.request.address,
                            .site = index.tokens[call].address.?,
                            .type_name = kind,
                        });
                        return;
                    }
                }
            }
        }
        self.proposal.skipped += 1;
    }

    fn collect(self: *Collector, a: A, page: *const Snapshot, args: []?usize) A.Error!void {
        const index = &page.index;
        const p = self.proposal;
        var depth: usize = 0;
        for (index.tokens, 0..) |t, i| {
            if (t.text.len == 1) switch (t.text[0]) {
                '(', '[' => depth += 1,
                ')', ']' => depth -|= 1,
                else => {},
            };
            if (t.function != p.address or t.decl != null or !t.is("function")) continue;
            // 递归调用不能独立证明自身原型。
            if (page.request.address == p.address or t.address == null) {
                p.skipped += 1;
                continue;
            }
            const close = try scan.parse(a, index, index.tokens[i + 1 ..], args, &self.closes) orelse {
                p.skipped += 1;
                continue;
            };
            p.calls += 1;
            for (args, 0..) |id, pos| try self.observe(a, page, i, pos, id);
            if (depth == 0) {
                if (scan.receiver(index, i, i + 1 + close)) |id| try self.observe(a, page, i, args.len, id);
            }
        }
    }
};

fn declaration(a: A, sig: source.Signature, rows: []const Row) error{WriteFailed}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const result = rows[rows.len - 1];
    const params = rows[0 .. rows.len - 1];
    const kind = if (result.changed()) result.inferred.? else result.current;
    try out.writer.print("{s} {s}{s}(", .{ kind, sig.model.token(), sig.name });
    if (params.len == 0 and !std.mem.endsWith(u8, sig.value, "()")) try out.writer.writeAll("void");
    for (params, 0..) |row, i| {
        if (i != 0) try out.writer.writeAll(", ");
        const arg = if (row.changed()) row.inferred.? else row.current;
        try out.writer.writeAll(arg);
        if (!std.mem.endsWith(u8, arg, "*")) try out.writer.writeByte(' ');
        try out.writer.writeAll(row.name);
    }
    try out.writer.writeByte(')');
    return out.written();
}

// 调用方提供预览或 MCP 请求的 arena。所有结果都独立于缓存页。
pub fn propose(a: A, page: *const Snapshot, pages: *const Cache) A.Error!Proposal {
    var p: Proposal = .{ .address = page.request.address };
    const bad_header = "无法确认现有原型。请用 Y 检查声明、参数名和调用约定。";
    const header = source.Header.from(page) orelse return p.blocked(bad_header);
    p.original = try std.mem.concat(a, u8, &.{ header.line[0..header.position], header.insert, header.line[header.position..] });
    const sig = source.Signature.parse(a, p.original) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return p.blocked(bad_header),
    };
    const proto = try scan.Prototype.from(a, page) orelse return p.blocked("仅支持带明确类型和名称的简单参数或非空返回值。跳过数组、回调和可变参数。");
    if (proto.result == null) {
        const head = convention.parse(header.line[0..header.position]) catch return p.blocked(bad_header);
        if (!eq(u8, head.result, "void") or head.pointers.len != 0) return p.blocked(bad_header);
    }
    const rows = try a.alloc(Row, proto.params.len + 1);
    for (proto.params, 0..) |param, i| {
        rows[i] = .{ .position = i, .name = try a.dupe(u8, param.name), .current = try a.dupe(u8, param.kind) };
    }
    rows[proto.params.len] = .{ .position = null, .name = "返回值", .current = try a.dupe(u8, proto.result orelse "void") };
    p.rows = rows;
    var collector: Collector = .{ .proposal = &p, .buckets = try a.alloc(std.ArrayList(Evidence), rows.len) };
    @memset(collector.buckets, .empty);
    var it = pages.ofKind(.pseudocode);
    while (it.next()) |item| try collector.collect(a, item.*, proto.args);
    var changes = false;
    var found = false;
    for (rows, collector.buckets) |*row, bucket| {
        if (bucket.items.len == 0) continue;
        found = true;
        std.mem.sortUnstable(Evidence, bucket.items, {}, Evidence.before);
        const first = try a.dupe(u8, bucket.items[0].type_name);
        for (bucket.items) |*e| {
            if (sameType(first, e.type_name)) {
                e.type_name = first;
            } else {
                e.type_name = try a.dupe(u8, e.type_name);
                row.conflict = true;
            }
        }
        row.evidence = bucket.items;
        if (row.conflict) p.conflicts += 1 else row.inferred = first;
        if (row.changed()) changes = true;
    }
    if (p.conflicts != 0) return p.blocked("同一位置的类型冲突，未生成新原型。请核对下列调用点。");
    if (!found) return p.blocked("没有可用的类型证据。请先用 F5 打开调用方，再回到此函数刷新预览。");
    if (!changes) return p.blocked("已知类型与当前原型一致，无需修改。");
    for (page.request.edits) |edit| {
        if (edit.kind == .prototype or (edit.kind == .type and edit.parameter)) return p.blocked("已手动指定原型或参数类型，请用 Y 编辑。不会覆盖现有修改。");
    }
    if (page.request.edits.len >= source.limit) return p.blocked("本函数已有 64 条修改，请先撤销或恢复。");
    const value = declaration(a, sig, rows) catch return error.OutOfMemory;
    const checked = source.Signature.parse(a, value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return p.blocked("生成的声明无效或超过 1024 字节。请用 Y 编辑。"),
    };
    p.proposed = checked.value;
    return p;
}

pub const State = struct {
    arena: ?std.heap.ArenaAllocator = null,
    proposal: Proposal = .{},
    stale: bool = false,
    lines: usize = 0,

    pub fn deinit(self: *State, _: A) void {
        if (self.arena) |arena| arena.deinit();
        self.* = .{};
    }
};

pub fn available(w: *const W) bool {
    return w.inventory != null and !w.busy() and w.database == null and !w.current.data_only and
        !w.current.kind.global() and w.cached(.pseudocode) != null;
}

pub fn open(w: *W) void {
    const s = &w.recover_proto;
    s.deinit(w.engine.gpa);
    const page = w.cached(.pseudocode) orelse {
        s.proposal.reason = "请先用 F5 查看当前函数的伪代码。";
        return;
    };
    s.arena = .init(w.engine.gpa);
    s.proposal = propose(s.arena.?.allocator(), page, &w.pages) catch {
        s.deinit(w.engine.gpa);
        s.proposal.reason = "内存不足，无法生成预览。";
        return;
    };
    for (s.proposal.rows) |row| s.lines += 1 + row.evidence.len;
}

fn apply(w: *W, c: *C) void {
    const s = &w.recover_proto;
    c.changed = true;
    const page = w.cached(.pseudocode) orelse {
        s.stale = true;
        return;
    };
    const fresh = propose(c.alloc(), page, &w.pages) catch @panic("OOM");
    if (!s.proposal.same(fresh)) {
        s.stale = true;
        return;
    }
    if (w.current.kind != .pseudocode) w.navigate(.{ .kind = .pseudocode, .address = fresh.address, .symbol = w.current.symbol });
    if (!w.canAnnotate()) return;
    const old = page.request.edits;
    const edits = c.alloc().alloc(source.Edit, old.len + 1) catch @panic("OOM");
    @memcpy(edits[0..old.len], old);
    edits[old.len] = .{ .kind = .prototype, .value = fresh.proposed.? };
    w.recompile(edits);
    w.dismiss(c);
}

fn signatureLine(c: *C, label: []const u8, value: []const u8, tint: ui.Color) void {
    const text = c.print("{s}", .{value});
    const box = ui.div(c).row().wFull().gap(10).tooltip(text, .{});
    defer box.end();
    v.text(c, label, 13, tint);
    const body = ui.div(c).column().w(0).grow();
    defer body.end();
    ui.text(c, text, .{ .mono = true, .size = 14, .color = v.ink, .wrap = true, .max_lines = 4 });
}

fn list(c: *C, s: *const State) void {
    const box = ui.div(c).column().wFull().grow().h(44).clip().rounded(8).bg(v.bg);
    defer box.end();
    const height: f32 = if (c.size.w < 600) 54 else 40;
    var lines = ui.list(c, .{ .count = s.lines, .row_height = height });
    defer lines.end();
    var base: usize = 0;
    var idx: usize = 0;
    while (lines.next()) |i| {
        while (i > base + s.proposal.rows[idx].evidence.len) {
            base += 1 + s.proposal.rows[idx].evidence.len;
            idx += 1;
        }
        const row = s.proposal.rows[idx];
        if (i == base) {
            const name = if (row.position) |pos| c.print("参数 {d} · {s}", .{ pos + 1, row.name }) else row.name;
            const text = if (row.changed()) c.print("{s} · {s} → {s}", .{ name, row.current, row.inferred.? }) else c.print("{s} · {s}", .{ name, row.current });
            const line = ui.div(c).row().wFull().h(height).px(10).itemsCenter().gap(8).bg(v.elevated).tooltip(text, .{});
            defer line.end();
            const content = ui.div(c).column().grow().w(0).clip();
            ui.text(c, text, .{ .mono = true, .size = 13, .color = v.ink, .wrap = true, .max_lines = 2 });
            content.end();
            const status = if (row.conflict) "冲突" else if (row.changed()) "建议修改" else if (row.inferred == null) "无证据 · 保留" else "一致";
            v.text(c, status, 12, if (row.conflict) v.gold else if (row.changed()) v.mint else v.muted);
        } else {
            const item = row.evidence[i - base - 1];
            const text = c.print("0x{x} → 0x{x} · {s}", .{ item.caller, item.site, item.type_name });
            const line = ui.div(c).column().wFull().h(height).px(18).justifyCenter().clip().tooltip(text, .{});
            defer line.end();
            ui.text(c, text, .{ .mono = true, .size = 13, .color = if (row.conflict) v.gold else v.muted, .wrap = true, .max_lines = 2 });
        }
    }
}

pub fn view(w: *W, c: *C) void {
    const s = &w.recover_proto;
    const p = &s.proposal;
    if (p.original.len > 0) signatureLine(c, "当前", p.original, v.muted);
    if (p.proposed) |value| signatureLine(c, "建议", value, v.mint);
    ui.text(c, "根据已缓存的直接调用推断类型。跳过递归调用和无法确认的实参。", .{ .size = 13, .color = v.muted, .wrap = true });
    v.text(c, c.print("调用 {d} · 跳过 {d} · 冲突 {d}", .{ p.calls, p.skipped, p.conflicts }), 13, if (p.conflicts == 0) v.blue else v.gold);
    if (s.stale) {
        ui.text(c, "原型或调用点已变化，请刷新预览。", .{ .size = 13, .color = v.gold, .wrap = true });
    } else if (p.reason) |msg| {
        ui.text(c, msg, .{ .size = 13, .color = v.gold, .wrap = true });
    }
    if (s.lines > 0) list(c, s);
    const bar = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer bar.end();
    v.space(c);
    if (v.button(c, "", "刷新预览", "", false)) {
        open(w);
        c.changed = true;
        return;
    }
    if (p.proposed == null or s.stale) return;
    if (w.offline) {
        v.text(c, "离线 · 请先关联原文件", 12, v.gold);
    } else if (w.busy() or w.database != null) {
        v.text(c, "分析中…", 13, v.muted);
    } else if (v.button(c, "", "应用原型", if (c.size.w < 600) "" else "Ctrl+Enter", true) or
        (c.shortcut(.{ .key = ui.Shortcut.enter, .ctrl = true }) and !c.input.repeat))
    {
        apply(w, c);
    }
}
