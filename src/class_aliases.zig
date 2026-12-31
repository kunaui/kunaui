const std = @import("std");
const kuna = @import("kuna.zig");
const W = @import("workspace.zig").Workspace;
const Allocator = std.mem.Allocator;
const Table = kuna.VTable;
const eql = std.mem.eql;

// 无类型标识的旧表只按地址点改名，不能通过同名推断归属。
const Key = struct {
    id: u64,
    typed: bool,

    fn of(t: Table) Key {
        return .{ .id = t.type_id orelse t.address, .typed = t.type_id != null };
    }
};
pub const Entry = struct { key: Key, value: []const u8 };
const Names = std.AutoHashMapUnmanaged(u64, []const u8);

fn valid(value: []const u8) bool {
    if (value.len == 0 or value.len > 128 or !std.unicode.utf8ValidateSlice(value)) return false;
    if (std.mem.trim(u8, value, " ").len != value.len) return false;
    for (value) |ch| if (std.ascii.isControl(ch)) return false;
    return true;
}

pub const State = struct {
    entries: std.AutoHashMapUnmanaged(Key, []const u8) = .empty,
    slots: Names = .empty,
    methods: Names = .empty,

    fn clearLabels(s: *State, a: Allocator) void {
        s.methods.clearRetainingCapacity();
        var labels = s.slots.valueIterator();
        while (labels.next()) |label| a.free(label.*);
        s.slots.clearRetainingCapacity();
    }

    pub fn deinit(s: *State, a: Allocator) void {
        s.clearLabels(a);
        s.methods.deinit(a);
        s.slots.deinit(a);
        var it = s.entries.valueIterator();
        while (it.next()) |value| a.free(value.*);
        s.entries.deinit(a);
        s.* = .{};
    }

    pub fn save(s: *const State, a: Allocator) ![]const Entry {
        const rows = try a.alloc(Entry, s.entries.count());
        var it = s.entries.iterator();
        for (rows) |*row| {
            const entry = it.next().?;
            row.* = .{ .key = entry.key_ptr.*, .value = try a.dupe(u8, entry.value_ptr.*) };
        }
        return rows;
    }

    pub fn restore(s: *State, a: Allocator, entries: []const Entry) !void {
        for (entries) |entry| {
            if (!valid(entry.value) or s.entries.contains(entry.key)) return error.InvalidDatabase;
            const value = try a.dupe(u8, entry.value);
            errdefer a.free(value);
            try s.entries.put(a, entry.key, value);
        }
    }

    pub fn name(s: *const State, t: Table) []const u8 {
        return s.entries.get(Key.of(t)) orelse t.name;
    }

    pub fn baseName(s: *const State, base: kuna.VBase) []const u8 {
        const id = base.rtti orelse return base.name;
        return s.entries.get(.{ .typed = true, .id = id }) orelse base.name;
    }

    pub fn count(tables: []const Table, table: Table) usize {
        if (table.type_id == null) return 1;
        var n: usize = 0;
        for (tables) |t| if (t.type_id == table.type_id) {
            n += 1;
        };
        return n;
    }

    // 只替换明确的限定名前缀。共享入口保留各槽的独立标签。
    pub fn index(s: *State, w: *W, page: *const kuna.Snapshot) void {
        const a = w.engine.gpa;
        s.clearLabels(a);
        w.book.cpp = &s.methods;
        if (s.entries.count() == 0) return;
        for (page.object.?.vtables orelse return) |t| {
            const alias = s.entries.get(Key.of(t)) orelse continue;
            if (t.name.len == 0) continue;
            for (t.slots) |slot| {
                if (!std.mem.startsWith(u8, slot.name, t.name) or !std.mem.startsWith(u8, slot.name[t.name.len..], "::")) continue;
                const entry = s.slots.getOrPut(a, slot.address) catch @panic("OOM");
                if (entry.found_existing) continue;
                const label = std.mem.concat(a, u8, &.{ alias, slot.name[t.name.len..] }) catch @panic("OOM");
                entry.value_ptr.* = label;
                const addr = slot.target orelse continue;
                const pos = page.virtual_methods.get(addr) orelse continue;
                if (pos.count == 1) s.methods.put(a, addr, label) catch @panic("OOM");
            }
        }
    }

    pub fn apply(s: *State, w: *W, table: Table, value: []const u8) ?[]const u8 {
        if (w.database != null or w.busy()) return "请等待当前任务完成";
        const page = w.cached(.object).?;
        const key = Key.of(table);
        const a = w.engine.gpa;
        if (value.len == 0 or eql(u8, value, table.name)) {
            const old = s.entries.fetchRemove(key) orelse return null;
            a.free(old.value);
        } else {
            if (!valid(value)) return "类名最多 128 字节，不能含控制字符";
            if (eql(u8, value, s.name(table))) return null;
            for (page.object.?.vtables.?) |other| {
                if (std.meta.eql(key, Key.of(other))) continue;
                if (eql(u8, other.name, value) or eql(u8, s.name(other), value)) return "已有其他类使用此名称";
            }
            const owned = a.dupe(u8, value) catch @panic("OOM");
            if (s.entries.fetchPut(a, key, owned) catch @panic("OOM")) |old| a.free(old.value);
        }
        s.index(w, page);
        w.vtables.members.invalidate();
        w.find.pages = null;
        w.filter();
        if (w.current.symbol) |idx| w.highlight = std.mem.findScalar(usize, w.matches.items, idx) orelse 0;
        w.book.dirty = true;
        @import("notes.zig").changed(w, false);
        return null;
    }
};
