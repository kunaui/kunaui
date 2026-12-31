const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const layout = @import("type_layout.zig");
const draft = @import("class_draft.zig");
const visual = @import("class_layout.zig");
const v = @import("style.zig");
const W = @import("workspace.zig").Workspace;
const C = ui.Context;
const Table = kuna.VTable;
const Page = kuna.Snapshot;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const limit = 4096;

const Kind = enum { base, vptr, read, write, field };
pub const Row = struct {
    kind: Kind,
    offset: ?u64,
    width: ?u64 = null,
    table: usize,
    slot: usize = 0,
    page: ?*const Page = null,
    index: usize = 0,
    shared: bool = false,
    overlap: bool = false,

    fn less(_: void, a: Row, b: Row) bool {
        if (a.offset != b.offset) return b.offset == null or (a.offset != null and a.offset.? < b.offset.?);
        if (a.kind != b.kind) return @backingInt(a.kind) < @backingInt(b.kind);
        if (a.table != b.table) return a.table < b.table;
        if (a.slot != b.slot) return a.slot < b.slot;
        return a.index < b.index;
    }

    fn site(r: Row, tables: []const Table) ?u64 {
        const t = tables[r.table];
        switch (r.kind) {
            .base => return t.rtti orelse t.type_id,
            .vptr => return t.address,
            .read, .write => return r.page.?.instructions[r.index].address,
            .field => {
                const p = r.page.?;
                const m = p.index.members[r.index];
                if (p.index.tokens[m.token].address) |a| return a;
                const addresses = p.sourceAddresses(m.line);
                return if (addresses.len > 0) addresses[0] else null;
            },
        }
    }
};

// 按起点扫描重叠范围。宽度一致的重复访问保留各自的证据位置。
fn conflicts(rows: []Row) void {
    var start: usize = 0;
    var end: u64 = 0;
    var conflict = false;
    for (rows, 0..) |r, i| {
        const off = r.offset orelse break;
        const width = r.width orelse continue;
        if (off >= end) {
            start = i;
            conflict = false;
        } else {
            const prev = rows[start];
            if (!conflict and (prev.offset != off or prev.width != width or (prev.kind == .vptr and r.kind == .field))) {
                conflict = true;
                for (rows[start..i]) |*old| if (old.width != null) {
                    old.overlap = true;
                };
            }
            rows[i].overlap = conflict;
        }
        end = @max(end, off +| width);
    }
}

const Access = struct {
    offset: u64,
    width: u64,
    store: bool,
    clobbers: bool,
    paired: bool = false,
};

// 仅采信入口寄存器直接寻址。拒绝索引、负偏移、地址长度覆盖和段覆盖。
fn x86(bytes: []const u8, this_reg: u8) ?Access {
    var i: usize = 0;
    const half = bytes[0] == 0x66;
    if (half) i += 1;
    if (i >= bytes.len) return null;
    const rex = if (bytes[i] & 0xf0 == 0x40) bytes[i] else 0;
    if (rex & 1 != 0) return null;
    if (rex != 0) i += 1;
    if (i + 2 > bytes.len) return null;
    const op = bytes[i];
    i += 1;
    const wide = rex & 8 != 0;
    var width: u8 = if (wide) 8 else if (half) 2 else 4;
    const store = op == 0x88 or op == 0x89 or op == 0xc6 or op == 0xc7;
    switch (op) {
        0x88, 0x8a, 0xc6 => width = 1,
        // 寄存器作目标的算术指令也直接读取内存。
        0x03, 0x0b, 0x23, 0x2b, 0x33, 0x89, 0x8b, 0xc7 => {},
        0x63 => if (wide) {
            width = 4;
        } else return null,
        0x0f => {
            width = switch (bytes[i]) {
                0xb6, 0xbe => 1,
                0xb7, 0xbf => 2,
                else => return null,
            };
            i += 1;
            if (i == bytes.len) return null;
        },
        else => return null,
    }
    const modrm = bytes[i];
    i += 1;
    if (modrm & 7 != this_reg) return null;
    const reg = (modrm >> 3) & 7;
    const immediate = if (op == 0xc6 or op == 0xc7) @min(4, width) else 0;
    if (immediate != 0 and reg != 0) return null;
    const disp = switch (modrm >> 6) {
        0 => @as(usize, 0),
        1 => @as(usize, 1),
        2 => @as(usize, 4),
        else => return null,
    };
    if (bytes.len != i + disp + immediate) return null;
    const data = bytes[i..][0..disp];
    const offset: u32 = switch (disp) {
        0 => 0,
        1 => if (data[0] < 128) data[0] else return null,
        else => if (data[3] < 128) std.mem.readInt(u32, data[0..4], .little) else return null,
    };
    const high_byte = op == 0x8a and rex == 0 and reg == 4 + this_reg;
    return .{ .offset = offset, .width = width, .store = store, .clobbers = !store and rex & 4 == 0 and (reg == this_reg or high_byte) };
}

fn arm64(bytes: []const u8) ?Access {
    if (bytes.len != 4) return null;
    const word = std.mem.readInt(u32, bytes[0..4], .little);
    // 整数 LDP/STP，无回写、非负偏移。两个访问点对应同一条指令。
    if (word & 0x7fa003e0 == 0x29000000) {
        const unit: u64 = if (word >> 31 != 0) 8 else 4;
        const load = word & 0x00400000 != 0;
        const a = word & 31;
        const b = (word >> 10) & 31;
        if (load and a == b) return null;
        return .{ .offset = ((word >> 15) & 63) * unit, .width = unit, .store = !load, .clobbers = load and (a == 0 or b == 0), .paired = true };
    }
    if (word & 0x3b0003e0 != 0x39000000) return null; // [X0, #imm12]，无回写
    const simd = word & 0x04000000 != 0;
    const opc = (word >> 22) & 3;
    const size = word >> 30;
    if (simd and opc >= 2 and size != 0) return null;
    if (!simd and opc >= 2 and (size == 3 or (size == 2 and opc == 3))) return null;
    const width: u64 = if (simd and opc >= 2) 16 else @as(u64, 1) << @intCast(size);
    const store = if (simd) opc & 1 == 0 else opc == 0;
    return .{ .offset = ((word >> 10) & 4095) * width, .width = width, .store = store, .clobbers = !store and !simd and word & 31 == 0 };
}

const Machine = enum { arm, sysv, win, other };

fn machine(object: kuna.Object, abi: ?layout.Abi) Machine {
    if (abi == null) return .other;
    if (eql(u8, object.arch, "Aarch64")) return .arm;
    if (eql(u8, object.arch, "X86_64")) return if (abi == .llp64) .win else .sysv;
    return .other;
}

// 只越过明确不改变 this 的入口指令，遇到分支、调用或未知副作用即停。
fn prologue(cpu: Machine, bytes: []const u8) bool {
    if (cpu == .arm) {
        if (bytes.len != 4) return false;
        const word = std.mem.readInt(u32, bytes[0..4], .little);
        return word == 0xd503201f or word == 0xd503233f or word == 0xd503237f or word == 0xd503245f or
            word & 0xffc003ff == 0xd10003ff or word & 0xffc003ff == 0x910003fd or word & 0xffc003e0 == 0xa98003e0;
    }
    return eql(u8, bytes, "\xf3\x0f\x1e\xfa") or eql(u8, bytes, "\x90") or eql(u8, bytes, "\x55") or
        eql(u8, bytes, "\x48\x89\xe5") or eql(u8, bytes, "\x48\x8b\xec") or
        (bytes.len == 4 and eql(u8, bytes[0..3], "\x48\x83\xec"));
}

const Method = struct { address: u64, origin: u64 };
const Cached = struct {
    assembly: ?*const Page,
    code: ?*const Page,

    fn get(w: *const W, address: u64) Cached {
        return .{ .assembly = w.pages.get(.{ .kind = .assembly, .address = address }), .code = w.pages.get(.{ .kind = .pseudocode, .address = address }) };
    }
};

pub const State = struct {
    rows: std.ArrayList(Row) = .empty,
    map: visual.Map = .{},
    methods: std.AutoHashMapUnmanaged(Method, Cached) = .empty,
    table: ?usize = null,
    types: u64 = 0,
    cursor: usize = 0,
    reveal: bool = true,
    height: f32 = 0,
    cached: usize = 0,
    accesses: usize = 0,
    limited: bool = false,

    pub fn deinit(s: *State, a: Allocator) void {
        s.rows.deinit(a);
        s.map.rows.deinit(a);
        s.methods.deinit(a);
    }

    pub fn invalidate(s: *State) void {
        s.rows.clearRetainingCapacity();
        s.methods.clearRetainingCapacity();
        s.map.reset(false);
        s.* = .{ .rows = s.rows, .methods = s.methods, .map = s.map };
    }

    fn current(s: *State, w: *const W, table: usize) bool {
        if (s.table != table or s.types != w.types.committed) return false;
        var it = s.methods.iterator();
        while (it.next()) |entry| {
            const now = Cached.get(w, entry.key_ptr.address);
            if (now.assembly != entry.value_ptr.assembly or now.code != entry.value_ptr.code) return false;
        }
        return true;
    }

    fn scan(s: *State, a: Allocator, cpu: Machine, page: *const Page, seed: Row, size: u64) !void {
        if (cpu == .other) return;
        const entry = page.request.address;
        var next = entry;
        for (page.instructions, 0..) |ins, i| {
            if (ins.address != next or ins.bytes.len == 0 or ins.bytes.len > 30 or ins.bytes.len % 2 != 0) break;
            if (size != 0 and next - entry + ins.bytes.len / 2 > size) break;
            if (i == 64 or s.rows.items.len == limit) {
                s.limited = true;
                break;
            }
            var buf: [15]u8 = undefined;
            const bytes = std.fmt.hexToBytes(&buf, ins.bytes) catch break;
            next +|= bytes.len;
            if (prologue(cpu, bytes)) continue;
            const access = (if (cpu == .arm) arm64(bytes) else x86(bytes, if (cpu == .win) 1 else 7)) orelse break;
            var row = seed;
            row.kind = if (access.store) .write else .read;
            row.page = page;
            row.index = i;
            row.offset = seed.offset.? + access.offset;
            row.width = access.width;
            try s.rows.append(a, row);
            s.accesses += 1;
            if (access.paired) {
                if (s.rows.items.len == limit) {
                    s.limited = true;
                    break;
                }
                row.offset = row.offset.? + access.width;
                try s.rows.append(a, row);
                s.accesses += 1;
            }
            if (access.clobbers) break;
        }
    }

    fn typed(s: *State, a: Allocator, page: *const Page, seed: Row, name: []const u8, offsets: ?*const layout.Offsets) !void {
        const idx = &page.index;
        if (seed.offset != 0 or idx.locals.len == 0 or !idx.tokens[idx.locals[0].token].is("parameter")) return;
        for (idx.members, 0..) |member, i| {
            if (i == 256 or s.rows.items.len == limit) {
                s.limited = true;
                break;
            }
            // 只认首参数 → 字段，排除数组下标、嵌套对象和解引用表达式。
            const recv = idx.receiver(member.token) orelse continue;
            if (idx.localId(idx.tokens[recv]) != 0) continue;
            var arrow = false;
            for (idx.tokens[recv + 1 .. member.token]) |token| {
                if (token.is("whitespace") or token.is("newline")) continue;
                if (arrow or !token.is("operator") or !eql(u8, token.text, "->")) {
                    arrow = false;
                    break;
                }
                arrow = true;
            }
            if (!arrow) continue;
            const owner = @import("fields.zig").memberType(idx.*, member.token, "") orelse continue;
            if (!eql(u8, name, owner)) continue;
            var row = seed;
            row.kind = .field;
            row.page = page;
            row.index = i;
            row.offset = null;
            if (offsets) |record| if (record.slots.get(idx.tokens[member.token].text)) |slot| {
                row.offset = slot.offset;
                row.width = slot.size.bytes;
            };
            try s.rows.append(a, row);
            s.accesses += 1;
        }
    }

    pub fn select(s: *State, w: *W, tables: []const Table, index: usize) !void {
        if (s.current(w, index)) return;
        const old = if (s.table == index) s.cursor else 0;
        const visible = s.map.visible;
        s.invalidate();
        s.map.visible = visible;
        const a = w.engine.gpa;
        const object = w.cached(.object).?;
        const obj = object.object.?;
        const abi = layout.Abi.detect(obj.format, obj.arch);
        const pointer: ?u64 = if (abi) |target| switch (target) {
            .lp64, .llp64 => 8,
            .ilp32, .i386_sysv => 4,
        } else null;
        const cpu = machine(obj, abi);
        const id = tables[index].type_id;
        var root = index;
        for (tables, 0..) |table, i| {
            if (index != i and (id == null or table.type_id != id)) continue;
            if (table.offset == 0 and tables[root].offset != 0) root = i;
            if (s.rows.items.len == limit) {
                s.limited = true;
                break;
            }
            const off = table.offset orelse 1;
            try s.rows.append(a, .{ .kind = .vptr, .offset = if (off <= 0) @abs(off) else null, .width = pointer, .table = i });
        }
        const pointers = s.rows.items.len;
        for (tables[root].bases, 0..) |base, i| {
            if (id != null and base.rtti == id) continue;
            if (s.rows.items.len == limit) {
                s.limited = true;
                break;
            }
            const offset = if (!base.virtual and base.offset != null) std.math.cast(u64, base.offset.?) else null;
            try s.rows.append(a, .{ .kind = .base, .offset = offset, .table = root, .slot = i });
        }
        w.map.prepare(w);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var records: ?layout.Records = null;
        var total: usize = 0;
        methods: for (0..pointers) |p| {
            const ptr = s.rows.items[p];
            const origin = ptr.offset orelse continue;
            const t = tables[ptr.table];
            for (t.slots, 0..) |slot, j| {
                if (total == limit or s.rows.items.len == limit) {
                    s.limited = true;
                    break :methods;
                }
                total += 1;
                const addr = slot.target orelse continue;
                if (w.map.imports.contains(addr)) continue;
                const f = w.map.function(w, addr);
                if (f != null and f.?.address != addr) continue;
                const entry = try s.methods.getOrPut(a, .{ .address = addr, .origin = origin });
                if (entry.found_existing) continue;
                const pages = Cached.get(w, addr);
                entry.value_ptr.* = pages;
                if (pages.code == null and pages.assembly == null) continue;
                s.cached += 1;
                const seed = Row{ .kind = .read, .offset = origin, .table = ptr.table, .slot = j, .shared = object.virtual_methods.get(addr).?.count > 1 };
                if (pages.assembly) |asm_page| try s.scan(a, cpu, asm_page, seed, if (f) |func| func.size else 0);
                const code = pages.code orelse continue;
                if (code.index.members.len == 0) continue;
                if (records == null and abi != null and w.types.text.len != 0) {
                    records = layout.index(arena.allocator(), abi.?, w.types.text) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => .empty,
                    };
                }
                try s.typed(a, code, seed, tables[root].name, if (records) |*map| map.getPtr(tables[root].name) else null);
                const alias = w.vtables.aliases.name(tables[root]);
                if (!eql(u8, alias, tables[root].name)) try s.typed(a, code, seed, alias, if (records) |*map| map.getPtr(alias) else null);
            }
        }
        std.mem.sortUnstable(Row, s.rows.items, {}, Row.less);
        conflicts(s.rows.items);
        s.cursor = @min(old, s.rows.items.len - 1);
        s.table = index;
        s.types = w.types.committed;
    }
};

pub fn describe(c: *C, w: *const W, tables: []const Table, r: Row) []const u8 {
    const addr = if (r.site(tables)) |value| c.print("0x{x}", .{value}) else "—";
    const t = tables[r.table];
    switch (r.kind) {
        .base => return c.print("RTTI {s}  ·  {s}", .{ addr, w.vtables.aliases.baseName(t.bases[r.slot]) }),
        .vptr => return c.print("{s}  ·  表 {s}  ·  {s}", .{ t.abi, addr, w.vtables.aliases.name(t) }),
        .field => {
            const idx = r.page.?.index;
            const m = idx.members[r.index];
            return c.print("{s}.{s}  ·  L{d}  ·  {s}  ·  {s}", .{ w.vtables.aliases.name(t), idx.tokens[m.token].text, m.line + 1, addr, @import("vtables.zig").label(w, t.slots[r.slot]) });
        },
        .read, .write => {
            const ins = r.page.?.instructions[r.index];
            return c.print("{s}  {s} {s}  ·  {s}", .{ addr, ins.mnemonic, ins.operands, @import("vtables.zig").label(w, t.slots[r.slot]) });
        },
    }
}

// 表和类型信息复用虚表窗口的十六进制导航，代码证据直接恢复指令或标记。
fn visit(w: *W, c: *C, tables: []const Table, r: Row) ?u64 {
    const site = r.site(tables);
    const p = r.page orelse {
        if (site == null) w.vtables.message = "缺少 RTTI 地址";
        return site;
    };
    const addr = p.request.address;
    const symbol: ?usize = for (w.functions(), 0..) |f, i| {
        if (f.address == addr) break i;
    } else null;
    w.dismiss(c);
    w.navigate(.{ .kind = p.request.kind, .address = addr, .focus = site, .symbol = symbol });
    if (r.kind == .field) {
        const m = p.index.members[r.index];
        w.panels.last_code = w.selected_address;
        w.panels.code_line = m.line;
        w.source = .{ .token = m.token, .reveal = m.line };
    }
    return null;
}

fn generate(w: *W, c: *C, table: Table) void {
    const s = &w.vtables.members;
    const obj = w.cached(.object).?.object.?;
    const abi = layout.Abi.detect(obj.format, obj.arch) orelse {
        w.vtables.message = "目标 ABI 未知，无法推算结构布局";
        return;
    };
    if (w.types.batch != null) {
        w.vtables.message = "类型验证中，请稍后再试";
        return;
    }
    var owner = table;
    owner.name = w.vtables.aliases.name(table);
    const result = draft.build(c.alloc(), w.types.text, owner, abi, s.rows.items) catch |err| {
        w.vtables.message = switch (err) {
            error.SpanTooLarge => "结构范围超过 1 MiB",
            error.TooManyMembers => "草稿超过 128 个字段（含空隙）",
            error.LibraryTooLarge, error.TooManyDeclarations => "类型库上限为 128 条声明、32 KiB",
            error.NoEvidence => "没有偏移和宽度可靠的成员",
            error.OutOfMemory, error.WriteFailed => @panic("OOM"),
            else => "请先检查本地类型声明",
        };
        return;
    };
    w.openDialog(.types);
    if (w.dialog != .types) {
        w.vtables.message = "暂时无法打开本地类型";
        return;
    }
    const start = w.types.text.len;
    if (w.input.insert(start, result.append) != result.append.len) @panic("OOM");
    w.input.want_caret = start + @as(usize, @intFromBool(result.append[0] == '\n'));
    w.types.message.set(c.print("{s} 草稿 · 未应用。仅推测已知范围，gap 为未知字节（{d} 段）。{s}{s}", .{
        result.name, result.gaps,
        if (result.inherited) "未展开基类。" else "",
        if (result.skipped or s.limited) "已略过不确定的证据。" else "",
    }));
    w.types.success = true;
    c.focusId(0);
    c.changed = true;
}

pub fn view(w: *W, c: *C, tables: []const Table, enter: bool) ?u64 {
    const s = &w.vtables.members;
    const header = ui.div(c).row().wFull().h(32).itemsCenter().gap(8).clip();
    const summary = ui.div(c).row().grow().w(0).itemsCenter().gap(8).clip();
    if (s.map.visible) {
        v.text(c, "总大小未知", 12, v.gold);
    } else if (s.accesses == 0) {
        v.text(c, if (s.cached == 0) "暂无方法缓存" else "未发现可靠的成员访问", 12, v.gold);
    } else v.text(c, c.print("{d} 处访问", .{s.accesses}), 12, v.mint);
    if (s.limited) v.text(c, "部分结果", 12, v.gold);
    v.space(c);
    v.text(c, c.print("{s} {d}/{d}", .{ if (w.offline) "离线" else "已缓存", s.cached, s.methods.count() }), 12, v.muted);
    summary.end();
    const toggle = v.button(c, "", if (s.map.visible) "列表" else "布局", "", false);
    const create = v.button(c, "", "生成结构", "", false);
    header.end();
    if (create) {
        generate(w, c, tables[s.table.?]);
        if (w.dialog != .vtables) return null;
    }
    if (toggle) {
        s.map.reset(!s.map.visible);
        s.reveal = true;
        w.vtables.message = null;
        c.focusId(0);
        c.changed = true;
        return null;
    }
    if (s.map.visible) {
        if (visual.view(w, c, tables, enter)) return visit(w, c, tables, s.rows.items[s.cursor]);
        return null;
    }
    const body = ui.div(c).column().wFull().grow().h(52).clip().rounded(8).bg(v.bg);
    defer body.end();
    const h = if (body.interaction().rect) |r| r.h else 0;
    if (h != s.height) s.reveal = true;
    s.height = h;
    var rows = ui.list(c, .{ .row_height = 52, .count = s.rows.items.len, .scroll_to = if (s.reveal) @max(0, @as(f32, @floatFromInt(s.cursor)) * 52 - (h - 52) / 2) else null });
    defer rows.end();
    s.reveal = h == 0;
    while (rows.next()) |i| {
        const r = s.rows.items[i];
        const desc = describe(c, w, tables, r);
        const title: []const u8 = switch (r.kind) {
            .base => if (tables[r.table].bases[r.slot].virtual) "虚基类" else "基类",
            .vptr => "vptr",
            .field => "伪代码 · 类型推算",
            .read => "读 · this?",
            .write => "写 · this?",
        };
        const off = if (r.offset) |value| c.print("+0x{x}", .{value}) else "偏移未知";
        const width = if (r.width) |value| c.print("{d} B", .{value}) else "宽度未知";
        const active = s.cursor == i;
        ui.keyInt(c, i);
        const row = ui.div(c).column().wFull().h(52).px(9).py(6).gap(3).clip().bg(if (active) v.selected else v.bg).hover(v.hover).control().tooltip(desc, .{});
        defer row.end();
        const meta = ui.div(c).row().wFull().gap(8).itemsCenter().clip();
        v.mono(c, off, 13, v.mint);
        v.text(c, width, 12, v.muted);
        v.text(c, title, 12, if (r.page == null) v.purple else v.blue);
        if (r.shared) v.text(c, "共享", 11, v.gold);
        if (r.overlap) v.text(c, "重叠", 11, v.gold);
        meta.end();
        ui.text(c, desc, .{ .mono = true, .size = 12, .color = if (active) v.ink else v.muted, .truncate = .ellipsis });
        c.addA11y(row.index, .button, c.print("{s} {s} {s}", .{ off, width, title }), desc, active, true);
        if (row.clicked()) {
            s.cursor = i;
            c.focusId(0);
            return visit(w, c, tables, r);
        }
    }
    if (enter) return visit(w, c, tables, s.rows.items[s.cursor]);
    return null;
}
