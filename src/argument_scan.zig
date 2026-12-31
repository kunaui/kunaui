const std = @import("std");
const source = @import("source.zig");
const layout = @import("type_layout.zig");
const convention = @import("convention.zig");
const Cache = @import("project.zig").Cache;
const Snapshot = @import("kuna.zig").Snapshot;
const A = std.mem.Allocator;
const eq = std.mem.eql;

// position 为空表示调用结果。
const Origin = struct { site: u64, position: ?usize };

pub const Row = struct {
    caller: u64,
    site: u64,
    local: usize,
    position: ?usize,
    extra: []const Origin,
    old: []const u8,
    edit: source.Edit,
    uses: usize,
    returns: usize,
    selected: bool,

    pub fn before(_: void, lhs: Row, rhs: Row) bool {
        return if (lhs.caller == rhs.caller) lhs.local < rhs.local else lhs.caller < rhs.caller;
    }

    pub fn same(lhs: Row, rhs: Row) bool {
        if (lhs.extra.len != rhs.extra.len) return false;
        for (lhs.extra, rhs.extra) |l, r| if (l.site != r.site or l.position != r.position) return false;
        return lhs.caller == rhs.caller and lhs.local == rhs.local and lhs.site == rhs.site and
            lhs.position == rhs.position and lhs.uses == rhs.uses and lhs.edit.parameter == rhs.edit.parameter and
            eq(u8, lhs.old, rhs.old) and eq(u8, lhs.edit.target, rhs.edit.target) and eq(u8, lhs.edit.value, rhs.edit.value);
    }
};

// 引擎按变量名接收断言，编号唯一也不能改同名变量。
pub fn unique(index: *const source.Index, id: usize) bool {
    const decl = index.tokens[index.locals[id].token];
    if (index.localId(decl) != id) return false;
    for (index.locals, 0..) |other, j| {
        if (id != j and eq(u8, index.tokens[other.token].text, decl.text)) return false;
    }
    return true;
}

// 指针星号可能与类型分开输出，取完整声明中紧挨名字的类型。
pub fn declared(page: *const Snapshot, id: usize) ?[]const u8 {
    const index = &page.index;
    const local = index.locals[id];
    if (local.type_name.len == 0) return null;
    const row = index.row(local.line);
    const pos = local.token - index.starts[local.line];
    for (row[pos + 1 ..]) |token| {
        if (token.is("whitespace")) continue;
        if (std.mem.startsWith(u8, token.text, "[") or token.is("type")) return null;
        break;
    }
    var first = pos;
    while (first > 0) {
        const t = row[first - 1];
        if (!t.is("type") and !t.is("whitespace") and !eq(u8, t.text, "*")) break;
        first -= 1;
    }
    var start: usize = 0;
    for (row[0..first]) |t| start += t.text.len;
    var end = start;
    for (row[first..pos]) |t| end += t.text.len;
    const name = std.mem.trim(u8, page.lines[local.line][start..end], " \t");
    return if (layout.validType(name)) name else null;
}

pub fn matches(page: *const Snapshot, edit: source.Edit) bool {
    for (page.index.locals, 0..) |local, id| {
        const t = page.index.tokens[local.token];
        if (!eq(u8, t.text, edit.target)) continue;
        return t.is("parameter") == edit.parameter and unique(&page.index, id) and
            eq(u8, declared(page, id) orelse return false, edit.value);
    }
    return false;
}

pub const Prototype = struct {
    params: []const layout.Member,
    result: ?[]const u8,
    args: []?usize,

    // 无参函数可以只传播返回值，残缺的形参表不能当作无参。
    pub fn from(a: A, page: *const Snapshot) !?Prototype {
        const header = source.Header.from(page) orelse return null;
        const start = std.mem.findScalar(u8, header.line, '(') orelse return null;
        const name = std.mem.trimEnd(u8, header.line[header.position..start], " \t");
        if (!source.identifier(name)) return null;
        const head = convention.parse(header.line[0..header.position]) catch return null;
        const kind = if (head.pointers.len == 0) head.result else try std.mem.concat(a, u8, &.{ head.result, " ", head.pointers });
        const result = if (layout.validType(kind) and !eq(u8, kind, "void")) kind else null;
        const text = std.mem.trim(u8, header.line[start + 1 .. header.line.len - 1], " \t");
        var params: std.ArrayList(layout.Member) = .empty;
        if (text.len != 0 and !eq(u8, text, "void")) {
            if (std.mem.findAny(u8, text, "()[].") != null or convention.misplaced(text)) return null;
            var list = std.mem.splitScalar(u8, text, ',');
            while (list.next()) |part| {
                const param = layout.member(part) orelse return null;
                const id = params.items.len;
                if (id >= page.index.locals.len) return null;
                const local = page.index.locals[id];
                const t = page.index.tokens[local.token];
                if (local.line != 0 or !t.is("parameter") or !eq(u8, param.name, t.text) or !unique(&page.index, id)) return null;
                if (!eq(u8, param.kind, declared(page, id) orelse return null)) return null;
                try params.append(a, param);
            }
        }
        if (params.items.len == 0 and result == null) return null;
        return .{ .params = params.items, .result = result, .args = try a.alloc(?usize, params.items.len) };
    }
};

fn protected(page: *const Snapshot, decl: source.Token) bool {
    var name = decl.text;
    var i = page.request.edits.len;
    while (i > 0) {
        i -= 1;
        const edit = page.request.edits[i];
        switch (edit.kind) {
            .prototype => if (decl.is("parameter")) return true,
            .type => if (eq(u8, edit.target, name)) return true,
            .split, .merge => if (eq(u8, edit.value, name) or eq(u8, edit.target, name)) return true,
            .name, .local_name => if (eq(u8, edit.value, name)) {
                name = edit.target;
            },
        }
    }
    return false;
}

// 仅去掉包住整个变量的圆括号。转换、取址、成员和表达式均不传播。
fn argument(index: *const source.Index, tokens: []const source.Token) ?usize {
    var found: ?usize = null;
    for (tokens) |t| {
        if (t.is("whitespace") or t.is("newline")) continue;
        if (eq(u8, t.text, "(") and found == null) continue;
        if (eq(u8, t.text, ")") and found != null) continue;
        if (found != null or t.decl != null) return null;
        const id = index.localId(t) orelse return null;
        const decl = index.tokens[index.locals[id].token];
        if (!eq(u8, decl.text, t.text) or !eq(u8, decl.kind, t.kind)) return null;
        found = id;
    }
    return found;
}

// 先确认整次调用闭合且参数个数吻合，再使用任何一个实参。
pub fn parse(a: A, index: *const source.Index, tokens: []const source.Token, out: []?usize, closes: *std.ArrayList(u8)) !?usize {
    closes.clearRetainingCapacity();
    var opening: ?usize = null;
    var count: usize = 0;
    var empty = true;
    for (tokens, 0..) |t, i| {
        if (t.is("whitespace") or t.is("newline")) continue;
        if (opening == null) {
            if (!eq(u8, t.text, "(")) return null;
            opening = i + 1;
            continue;
        }
        if (eq(u8, t.text, ";") or eq(u8, t.text, "{") or eq(u8, t.text, "}")) return null;
        if (out.len == 0) return if (eq(u8, t.text, ")")) i else null;
        if (eq(u8, t.text, "(") or eq(u8, t.text, "[")) {
            try closes.append(a, if (t.text[0] == '(') ')' else ']');
            continue;
        }
        const close = eq(u8, t.text, ")");
        if (close or eq(u8, t.text, "]")) {
            if (closes.pop()) |expected| {
                if (expected != t.text[0]) return null;
                continue;
            }
            if (!close) return null;
        } else if (closes.items.len > 0 or !eq(u8, t.text, ",")) {
            empty = false;
            continue;
        }
        if (count == out.len or empty) return null;
        out[count] = argument(index, tokens[opening.?..i]);
        count += 1;
        if (close) return if (count == out.len) i else null;
        opening = i + 1;
        empty = true;
    }
    return null;
}

fn previous(tokens: []const source.Token, end: usize) ?usize {
    var i = end;
    while (i > 0) {
        i -= 1;
        if (!tokens[i].is("whitespace") and !tokens[i].is("newline")) return i;
    }
    return null;
}

// 只接受完整的「局部变量 = 直接调用(...);」语句。
pub fn receiver(index: *const source.Index, call: usize, close: usize) ?usize {
    const tokens = index.tokens;
    var end = close + 1;
    while (end < tokens.len and (tokens[end].is("whitespace") or tokens[end].is("newline"))) end += 1;
    if (end == tokens.len or !eq(u8, tokens[end].text, ";")) return null;
    const op = previous(tokens, call) orelse return null;
    if (!tokens[op].is("operator") or !eq(u8, tokens[op].text, "=")) return null;
    const pos = previous(tokens, op) orelse return null;
    const target = tokens[pos];
    if (target.decl != null or !target.is("variable")) return null;
    const before = tokens[previous(tokens, pos) orelse return null].text;
    if (!eq(u8, before, ";") and !eq(u8, before, "{") and !eq(u8, before, "}")) return null;
    const id = index.localId(target) orelse return null;
    const decl = index.locals[id].token;
    if (decl >= pos or !tokens[decl].is("variable") or !eq(u8, tokens[decl].text, target.text)) return null;
    return id;
}

const Evidence = struct {
    kind: []const u8,
    first: Origin,
    extra: std.ArrayList(Origin) = .empty,
    returns: usize = 0,
    conflict: bool = false,
};

pub const Scanner = struct {
    callee: u64,
    prototype: Prototype,
    pages: *const Cache,
    others: std.AutoHashMapUnmanaged(u64, ?Prototype) = .empty,
    closes: std.ArrayList(u8) = .empty,
    evidence: std.array_hash_map.Auto(usize, Evidence) = .empty,
    skipped: usize = 0,
    conflicts: usize = 0,
    unchanged: usize = 0,

    pub fn init(a: A, page: *const Snapshot, pages: *const Cache) !?Scanner {
        const prototype = try Prototype.from(a, page) orelse return null;
        return .{ .callee = page.request.address, .prototype = prototype, .pages = pages };
    }

    fn other(s: *Scanner, a: A, address: u64) !?Prototype {
        const page = s.pages.get(.{ .kind = .pseudocode, .address = address }) orelse return null;
        const entry = try s.others.getOrPut(a, address);
        if (!entry.found_existing) entry.value_ptr.* = try Prototype.from(a, page);
        return entry.value_ptr.*;
    }

    fn observe(s: *Scanner, a: A, id: usize, kind: []const u8, origin: Origin, check_only: bool) !void {
        if (check_only) {
            const e = s.evidence.getPtr(id) orelse return;
            if (!eq(u8, e.kind, kind)) e.conflict = true;
            return;
        }
        const entry = try s.evidence.getOrPut(a, id);
        const e = entry.value_ptr;
        if (!entry.found_existing) {
            e.* = .{ .kind = kind, .first = origin };
        } else if (!eq(u8, e.kind, kind)) {
            e.conflict = true;
        } else {
            try e.extra.append(a, origin);
        }
        if (origin.position == null) e.returns += 1;
    }

    fn calls(s: *Scanner, a: A, index: *const source.Index, check_only: bool) !void {
        var depth: usize = 0;
        for (index.tokens, 0..) |t, i| {
            if (t.text.len == 1) switch (t.text[0]) {
                '(', '[' => depth += 1,
                ')', ']' => depth -|= 1,
                else => {},
            };
            const target = t.function orelse continue;
            const is_other = target != s.callee;
            if (is_other != check_only or t.decl != null or !t.is("function")) continue;
            const proto = if (check_only) try s.other(a, target) orelse continue else s.prototype;
            const site = t.address orelse {
                if (!check_only) s.skipped += 1;
                continue;
            };
            const close = try parse(a, index, index.tokens[i + 1 ..], proto.args, &s.closes) orelse {
                if (!check_only) s.skipped += 1;
                continue;
            };
            for (proto.args, 0..) |arg, pos| {
                const id = arg orelse {
                    if (!check_only) s.skipped += 1;
                    continue;
                };
                try s.observe(a, id, proto.params[pos].kind, .{ .site = site, .position = pos }, check_only);
            }
            if (proto.result) |result| {
                if (depth != 0) continue;
                const id = receiver(index, i, i + 1 + close) orelse continue;
                try s.observe(a, id, result, .{ .site = site, .position = null }, check_only);
            }
        }
    }

    pub fn collect(s: *Scanner, a: A, page: *const Snapshot, rows: *std.ArrayList(Row)) !void {
        s.evidence.clearRetainingCapacity();
        const index = &page.index;
        try s.calls(a, index, false);
        if (s.evidence.count() == 0) return;
        // 其他已缓存原型只能否决矛盾的推断，不能新增修改。
        try s.calls(a, index, true);
        for (s.evidence.keys(), s.evidence.values()) |id, e| {
            const decl = index.tokens[index.locals[id].token];
            const old = declared(page, id) orelse {
                s.skipped += 1;
                continue;
            };
            const kind = e.kind;
            const edit: source.Edit = .{ .kind = .type, .target = decl.text, .value = kind, .parameter = decl.is("parameter") };
            if (e.conflict) {
                s.conflicts += 1;
            } else if (eq(u8, old, kind)) {
                s.unchanged += 1;
            } else if (!edit.valid() or !unique(index, id) or protected(page, decl) or page.request.edits.len >= source.limit) {
                s.skipped += 1;
            } else {
                try rows.append(a, .{
                    .caller = page.request.address,
                    .site = e.first.site,
                    .local = id,
                    .position = e.first.position,
                    .extra = e.extra.items,
                    .old = old,
                    .edit = edit,
                    .uses = 1 + e.extra.items.len,
                    .returns = e.returns,
                    .selected = e.returns == 0,
                });
            }
        }
    }
};
