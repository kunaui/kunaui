const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const Snapshot = @import("kuna.zig").Snapshot;
const source = @import("source.zig");
const access = @import("access.zig");
const Record = @import("struct_editor.zig").Record;
const layout = @import("type_layout.zig");
const links = @import("field_link.zig");
const v = @import("style.zig");
const eql = std.mem.eql;
const unknown = "类型未知";

pub const Receiver = struct {
    raw: []const u8,
    name: []const u8,
    is_union: ?bool,

    fn parse(raw: []const u8) ?Receiver {
        var words = std.mem.tokenizeAny(u8, raw, " \t\r\n*");
        var name: ?[]const u8 = null;
        var is_union: ?bool = null;
        while (words.next()) |word| {
            if (eql(u8, word, "const") or eql(u8, word, "volatile") or eql(u8, word, "restrict")) continue;
            if (eql(u8, word, "struct") or eql(u8, word, "union")) {
                if (is_union != null or name != null) return null;
                is_union = eql(u8, word, "union");
                continue;
            }
            if (name != null or !source.identifier(word)) return null;
            name = word;
        }
        return .{ .raw = raw, .name = name orelse return null, .is_union = is_union };
    }

    pub fn record(self: Receiver, library: []const u8) ?Record {
        const r = Record.find(library, self.name) orelse return null;
        if (self.is_union) |tag| if (r.is_union != tag or !eql(u8, self.name, r.name)) return null;
        return r;
    }
};

// 只展开本地类型中能明确对应的成员，不靠字段名反推类型。
fn resolve(index: source.Index, token: usize, library: []const u8, depth: usize) ?Receiver {
    const base = index.receiver(token) orelse return null;
    const t = index.tokens[base];
    if (t.local()) return Receiver.parse((index.localFor(t) orelse return null).type_name);
    if (!t.is("field") or depth == 0 or library.len == 0) return null;
    const parent = resolve(index, base, library, depth - 1) orelse return null;
    const record = parent.record(library) orelse return null;
    const member = record.member(t.text) orelse return null;
    return Receiver.parse(member.kind);
}

pub fn receiver(index: source.Index, token: usize, library: []const u8) ?Receiver {
    return resolve(index, token, library, 32);
}

pub fn memberType(index: source.Index, token: usize, library: []const u8) ?[]const u8 {
    return (receiver(index, token, library) orelse return null).name;
}

fn definition(records: *const layout.Records, library: []const u8, owner: []const u8) ?*const layout.Offsets {
    const record = Record.find(library, owner) orelse return null;
    if (record.is_union) return null;
    return records.getPtr(record.name);
}

const Offset = struct {
    byte: ?u64,
    qualified: bool,
    record: ?*const layout.Offsets,

    fn parse(s: *const State, w: *const W, q: []const u8, addr: ?u64) ?Offset {
        const plus = std.mem.findScalar(u8, q, '+');
        const owner = if (plus) |i| std.mem.trimEnd(u8, q[0..i], " \t") else "";
        const byte = layout.parseOffset(if (plus) |i| q[i + 1 ..] else q);
        // 不带加号的数字仍优先匹配地址，避免覆盖原有的地址跳转。
        if (plus == null) {
            if (byte == null) return null;
            if (addr) |address| {
                for (s.all.items) |h| {
                    if (address == h.address() or address == h.page.request.address) return null;
                }
            }
        }
        return .{ .byte = byte, .qualified = owner.len != 0, .record = if (owner.len == 0) null else s.lookup(w.types.text, owner) };
    }

    fn matches(o: Offset, h: Hit) bool {
        if (o.qualified and o.record != h.record) return false;
        return o.byte != null and h.offset == o.byte;
    }

    fn message(o: Offset, c: *ui.Context, abi: ?layout.Abi) []const u8 {
        const byte = o.byte orelse return "请输入偏移，如 Pair+0x4 或 +4";
        if (abi == null) return "目标 ABI 未知，无法确定字段偏移";
        if (!o.qualified) return "没有引用该起点的字段，可用 类型+偏移 查看布局";
        const record = o.record orelse return "无法确定唯一的本地结构体";
        return switch (record.at(byte)) {
            .field => |f| if (byte == f.start) c.print("字段 {s} 在缓存中没有引用", .{f.name}) else c.print("位于 {s} 内部 +0x{x}，字段起点为 +0x{x}", .{ f.name, byte - f.start, f.start }),
            .padding => "该偏移位于字段间填充区",
            .tail => "该偏移位于结构体尾部填充区",
            .outside => "该偏移超出结构体范围",
            .unknown => "该位置的字段布局未知",
        };
    }
};

const Hit = struct {
    page: *const Snapshot,
    member: *const source.Member,
    mode: access.Kind,
    field: []const u8,
    owner: ?[]const u8,
    tag: ?[]const u8,
    record: ?*const layout.Offsets,
    offset: ?u64,
    function: []const u8,

    fn before(_: void, a: Hit, b: Hit) bool {
        if (a.page.request.address != b.page.request.address) return a.page.request.address < b.page.request.address;
        return a.member.token < b.member.token;
    }

    fn label(h: Hit, c: *ui.Context) []const u8 {
        return c.print("{s}.{s}", .{ h.owner orelse unknown, h.field });
    }

    fn caption(h: Hit, c: *ui.Context) void {
        v.mono(c, h.label(c), 13, if (h.owner == null) v.muted else v.gold);
        if (h.offset) |offset| v.mono(c, c.print("+0x{x}", .{offset}), 12, v.mint);
    }

    fn address(h: Hit) ?u64 {
        if (h.page.index.tokens[h.member.token].address) |addr| return addr;
        const addresses = h.page.sourceAddresses(h.member.line);
        return if (addresses.len == 0) null else addresses[0];
    }

    fn same(h: Hit, other: Hit) bool {
        return eql(u8, h.field, other.field) and eql(u8, h.tag orelse h.owner orelse "", other.tag orelse other.owner orelse "");
    }

    fn matches(h: Hit, w: *const W, query: []const u8, addr: ?u64) bool {
        if (query.len == 0) return true;
        if (addr != null and (addr == h.address() or addr == h.page.request.address)) return true;
        const owner = h.owner orelse unknown;
        const contains = std.ascii.findIgnoreCase;
        if (contains(h.field, query) != null or contains(owner, query) != null or contains(h.function, query) != null or contains(w.book.at(h.page.request.address).alias, query) != null) return true;
        const dot = std.mem.findScalar(u8, query, '.') orelse return false;
        return std.ascii.eqlIgnoreCase(owner, query[0..dot]) and std.ascii.startsWithIgnoreCase(h.field, query[dot + 1 ..]);
    }

    fn visit(h: Hit, w: *W, c: *ui.Context) void {
        w.dismiss(c);
        const addr = h.page.request.address;
        var symbol: ?usize = null;
        for (w.functions(), 0..) |f, i| {
            if (f.address == addr) {
                symbol = i;
                break;
            }
        }
        w.navigate(.{ .address = addr, .symbol = symbol, .kind = .pseudocode, .focus = h.address() });
        // 同一条指令可能映射到多行，优先恢复所选标记。
        w.panels.last_code = w.selected_address;
        w.panels.code_line = h.member.line;
        w.source = .{ .token = h.member.token, .reveal = h.member.line };
    }
};

pub const State = struct {
    all: std.ArrayList(Hit) = .empty,
    hits: std.ArrayList(usize) = .empty,
    pages: usize = 0,
    current: ?*const Snapshot = null,
    cached: usize = 0,
    target: ?usize = null,
    scoped: bool = false,
    exact: bool = false,
    cursor: usize = 0,
    reveal: bool = true,
    storage: ?std.heap.ArenaAllocator = null,
    records: layout.Records = .empty,
    abi: ?layout.Abi = null,
    query: ?Offset = null,
    modes: access.Filter = .{},

    pub fn deinit(s: *State, a: std.mem.Allocator) void {
        if (s.storage) |storage| storage.deinit();
        s.all.deinit(a);
        s.hits.deinit(a);
        s.* = .{};
    }

    fn lookup(s: *const State, library: []const u8, owner: []const u8) ?*const layout.Offsets {
        if (definition(&s.records, library, owner)) |record| return record;
        // 优先精确拼写，大小写不同时只接受唯一候选。
        var candidate: ?*const layout.Offsets = null;
        var names = s.records.keyIterator();
        while (names.next()) |name| {
            if (!std.ascii.eqlIgnoreCase(name.*, owner)) continue;
            if (candidate != null) return null;
            candidate = definition(&s.records, library, name.*) orelse return null;
        }
        return candidate;
    }

    fn collect(s: *State, w: *W) void {
        s.all.clearRetainingCapacity();
        s.cached = 0;
        s.pages = w.pages.count();
        s.current = w.cached(.pseudocode);
        s.target = null;
        s.abi = links.targetAbi(w);
        if (s.storage) |storage| storage.deinit();
        s.storage = .init(w.engine.gpa);
        const arena = s.storage.?.allocator();
        s.records = if (s.abi) |abi| layout.index(arena, abi, w.types.text) catch |err| switch (err) {
            error.OutOfMemory => @panic("OOM"),
            else => .empty,
        } else .empty;
        var owners: std.StringHashMapUnmanaged(?[]const u8) = .empty;
        var iter = w.pages.ofKind(.pseudocode);
        while (iter.next()) |ptr| {
            const p = ptr.*;
            s.cached += 1;
            if (p.index.members.len == 0) continue;
            const function = for (p.index.row(0)) |t| {
                if (t.is("function")) break t.text;
            } else "";
            for (p.index.members) |*member| {
                const owner = memberType(p.index, member.token, w.types.text);
                var tag: ?[]const u8 = null;
                if (owner != null and w.types.text.len != 0) {
                    const entry = owners.getOrPut(arena, owner.?) catch @panic("OOM");
                    if (!entry.found_existing) {
                        const def = Record.find(w.types.text, owner.?);
                        entry.value_ptr.* = if (def) |r| r.name else null;
                    }
                    tag = entry.value_ptr.*;
                }
                const record = if (tag) |name| s.records.getPtr(name) else null;
                const slot = if (record) |r| r.slots.get(p.index.tokens[member.token].text) else null;
                s.all.append(w.engine.gpa, .{
                    .page = p,
                    .member = member,
                    .mode = access.classify(p.index.tokens, member.token),
                    .field = links.displayName(w, p, member.token),
                    .owner = owner,
                    .tag = tag,
                    .record = record,
                    .offset = if (slot) |item| item.offset else null,
                    .function = function,
                }) catch @panic("OOM");
            }
        }
        std.mem.sortUnstable(Hit, s.all.items, {}, Hit.before);
        if (w.current.kind == .pseudocode and w.source.token != null) {
            for (s.all.items, 0..) |h, i| {
                if (h.page == s.current and h.member.token == w.source.token) {
                    s.target = i;
                    break;
                }
            }
        }
    }

    // 从结构体窗口进入时，按完整字段名匹配，别名归到同一声明。
    fn memberHits(s: *State, w: *W, q: []const u8) void {
        s.query = null;
        s.target = null;
        const dot = std.mem.findScalar(u8, q, '.') orelse return;
        const owner = q[0..dot];
        const field = q[dot + 1 ..];
        for (s.all.items, 0..) |h, i| {
            const tag = h.tag orelse continue;
            if (!eql(u8, owner, tag) or !eql(u8, field, h.field)) continue;
            if (!s.modes.include(h.mode)) continue;
            s.hits.append(w.engine.gpa, i) catch @panic("OOM");
        }
    }

    fn filter(s: *State, w: *W) void {
        s.hits.clearRetainingCapacity();
        s.modes.reset();
        s.cursor = 0;
        s.reveal = true;
        const q = std.mem.trim(u8, w.input.text(), " \t");
        if (s.exact) return s.memberHits(w, q);
        const addr = std.fmt.parseInt(u64, if (std.ascii.startsWithIgnoreCase(q, "0x")) q[2..] else q, 16) catch null;
        s.query = Offset.parse(s, w, q, addr);
        for (s.all.items, 0..) |h, i| {
            if (s.query) |o| {
                if (!o.matches(h)) continue;
            } else {
                if (s.scoped and !h.same(s.all.items[s.target.?])) continue;
                if (!h.matches(w, q, addr)) continue;
            }
            if (!s.modes.include(h.mode)) continue;
            if (i == s.target) s.cursor = s.hits.items.len;
            s.hits.append(w.engine.gpa, i) catch @panic("OOM");
        }
    }
};

pub fn open(w: *W) void {
    const s = &w.fields;
    s.modes = .{};
    s.exact = false;
    s.collect(w);
    s.scoped = s.target != null;
    s.filter(w);
}

pub fn openMember(w: *W, c: *ui.Context, owner: []const u8, field: []const u8) void {
    w.openDialog(.fields);
    if (w.dialog != .fields) return;
    w.input.set(c.print("{s}.{s}", .{ owner, field }));
    w.input.want_selection = .{ 0, w.input.text().len };
    w.fields.scoped = false;
    w.fields.exact = true;
    w.fields.filter(w);
    c.changed = true;
}

pub fn view(w: *W, c: *ui.Context) void {
    const s = &w.fields;
    if (s.pages != w.pages.count() or s.current != w.cached(.pseudocode)) {
        s.collect(w);
        s.scoped = s.scoped and s.target != null;
        s.filter(w);
    }
    const up = c.shortcut(.{ .key = ui.Shortcut.up }) or c.input.key == .up;
    const down = c.shortcut(.{ .key = ui.Shortcut.down }) or c.input.key == .down;
    if (up or down) {
        c.input.key = null;
        s.cursor = if (up) s.cursor -| 1 else @min(s.cursor + 1, s.hits.items.len -| 1);
        s.reveal = true;
        c.changed = true;
    }
    const input = ui.textField(c, &w.input, .{ .width = .fill, .placeholder = if (c.size.w < 540) "字段、地址、类型+0x4 或 +4" else "筛选类型、字段、函数、地址或偏移，如 Pair+0x4 或 +4" });
    if (input.changed) {
        s.exact = false;
        s.filter(w);
    }
    if (s.exact) {
        v.text(c, "仅此字段，修改筛选可搜索全部字段。", 12, v.muted);
    } else if (s.query != null) {
        if (s.abi) |abi| v.text(c, c.print("{s} 估算 · 按字段起点查找", .{abi.label()}), 12, v.muted);
    } else if (s.target) |target| {
        const row = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer row.end();
        const text = ui.div(c).row().w(0).grow().itemsCenter().gap(8).clip();
        const h = s.all.items[target];
        h.caption(c);
        text.end();
        if (v.button(c, "", if (s.scoped) "全部字段" else if (h.owner == null) "仅同名未知字段" else "仅此字段", "", false)) {
            s.scoped = !s.scoped;
            s.filter(w);
            w.input.focus();
        }
    }
    if (s.modes.draw(c)) {
        s.filter(w);
        w.input.focus();
    }
    const hits = s.hits.items;
    if (input.submitted and hits.len != 0) return s.all.items[hits[s.cursor]].visit(w, c);
    const body = ui.div(c).column().wFull().h(90).grow().bg(v.bg).rounded(8).clip();
    if (hits.len == 0) {
        const empty = ui.div(c).column().grow().wFull().center().gap(10);
        defer empty.end();
        ui.icon(c, "magnifyingglass", .{ .size = 24, .color = v.mint });
        const message = if (s.modes.total > 0) "没有此类访问，选择「全部」查看其余位置。" else if (s.query) |o| o.message(c, s.abi) else if (s.cached == 0) "用 F5 反编译函数后查看字段引用" else if (s.all.items.len == 0) "缓存的伪代码中没有字段标记" else "没有匹配的字段引用";
        ui.text(c, message, .{ .size = 13, .color = v.muted, .wrap = true });
    } else {
        const height = if (body.interaction().rect) |r| r.h else 0;
        const top = @as(f32, @floatFromInt(s.cursor)) * row_height - height * 0.4;
        var rows = ui.list(c, .{ .count = hits.len, .row_height = row_height, .scroll_to = if (s.reveal) @max(0, top) else null });
        defer rows.end();
        s.reveal = false;
        while (rows.next()) |i| {
            const h = s.all.items[hits[i]];
            ui.keyInt(c, hits[i]);
            if (result(w, c, h, i == s.cursor)) {
                h.visit(w, c);
                break;
            }
        }
    }
    body.end();
    const footer = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer footer.end();
    v.text(c, c.print("{d} 处引用 · 已缓存 {d} 个函数", .{ hits.len, s.cached }), 12, v.muted);
    v.space(c);
    if (c.size.w >= 540) v.text(c, "↑ ↓ 选择    Enter 跳转", 12, v.faint);
}

const row_height = 62;

fn result(w: *const W, c: *ui.Context, h: Hit, active: bool) bool {
    const member = h.member;
    const spans = c.alloc().alloc(ui.Span, h.page.index.row(member.line).len) catch @panic("OOM");
    const code = @import("pseudocode.zig").lineText(w, c, h.page, member.line, spans);
    const address = if (h.address()) |addr| c.print("0x{x}", .{addr}) else "地址未知";
    const alias = w.book.at(h.page.request.address).alias;
    const function = if (alias.len != 0) alias else if (h.function.len != 0) h.function else c.print("0x{x}", .{h.page.request.address});
    const row = ui.div(c).column().wFull().h(row_height).px(10).py(8).gap(5).bg(if (active) v.selected else v.bg).hover(v.hover).control();
    defer row.end();
    if (row.hovered()) {
        const offset = if (h.offset) |value| c.print(" · 偏移 +0x{x}（{s} 估算）", .{ value, w.fields.abi.?.label() }) else "";
        _ = row.tooltip(c.print("{s}{s}    {s}\n{s}", .{ h.label(c), offset, function, code }), .{});
    }
    const head = ui.div(c).row().wFull().itemsCenter().gap(9);
    h.mode.draw(c);
    const names = ui.div(c).row().w(0).grow().itemsCenter().gap(9).clip();
    h.caption(c);
    v.mono(c, function, 13, v.blue);
    names.end();
    v.mono(c, c.print("{s}  L{d}", .{ address, member.line + 1 }), 12, v.muted);
    head.end();
    const snippet = ui.div(c).row().wFull().clip();
    const field = spans[member.token - h.page.index.starts[member.line]];
    const span: ui.Span = .{ .start = field.start, .end = field.end, .color = v.gold, .background = v.gold.alpha(0.16) };
    ui.richText(c, code, &.{span}, .{ .size = 13, .color = v.ink, .mono = true, .truncate = .ellipsis });
    snippet.end();
    return row.clicked();
}
