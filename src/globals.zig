const std = @import("std");
const W = @import("workspace.zig").Workspace;
const kuna = @import("kuna.zig");
const Item = kuna.Item;
const eql = std.mem.eql;

// 旧数据库也带有符号和节区描述。无类型符号只在数据节中收录。
pub fn index(w: *W, object: kuna.Object) void {
    const a = w.engine.gpa;
    var sections: std.StringHashMapUnmanaged(void) = .empty;
    defer sections.deinit(a);
    for (object.sections) |section| {
        if (section.address == null) continue;
        var parts = std.mem.splitSequence(u8, section.detail, " · ");
        _ = parts.next();
        const kind = parts.next() orelse continue;
        if (!eql(u8, kind, "Data") and !eql(u8, kind, "UninitializedData") and !eql(u8, kind, "ReadOnlyData") and !eql(u8, kind, "ReadOnlyString")) continue;
        const name = section.name;
        if (std.mem.startsWith(u8, name, ".got") or std.mem.startsWith(u8, name, ".igot") or eql(u8, name, ".idata") or eql(u8, name, "__got") or eql(u8, name, "__la_symbol_ptr") or eql(u8, name, "__nl_symbol_ptr")) continue;
        sections.put(a, name, {}) catch @panic("OOM");
    }
    const indices = &w.explorer.globals;
    indices.clearRetainingCapacity();
    w.explorer.by_address.clearRetainingCapacity();
    for (object.symbols, 0..) |item, i| {
        if (item.address == null or item.code or item.name.len == 0) continue;
        var parts = std.mem.splitSequence(u8, item.detail, " · ");
        const kind = parts.next().?;
        if (!eql(u8, kind, "Data") and !eql(u8, kind, "Unknown")) continue;
        if (!sections.contains(parts.rest())) continue;
        indices.append(a, i) catch @panic("OOM");
        const entry = w.explorer.by_address.getOrPut(a, item.address.?) catch @panic("OOM");
        if (!entry.found_existing) entry.value_ptr.* = i;
    }
}

pub fn at(w: *const W, addr: u64) ?Item {
    const idx = w.explorer.by_address.get(addr) orelse return null;
    const page = w.cached(.object) orelse return null;
    return page.object.?.symbols[idx];
}

pub fn original(w: *const W, addr: u64) ?[]const u8 {
    return (at(w, addr) orelse return null).name;
}

// 只接受引擎给出的地址和明确选中的绝对寻址操作数。
pub fn addressOf(w: *const W) ?u64 {
    const assembly = @import("assembly.zig");
    return switch (w.current.kind) {
        .object => (w.global() orelse return null).address,
        .pseudocode => (w.source.selected(w.page() orelse return null) orelse return null).data(),
        .assembly, .graph => blk: {
            const number = assembly.selected(w) orelse return null;
            const target = assembly.renameTarget(w, number) orelse return null;
            break :blk if (target.data and w.explorer.by_address.contains(target.addr)) target.addr else null;
        },
        else => null,
    };
}

pub fn selected(w: *const W) ?Item {
    if (w.global()) |item| return item;
    return at(w, addressOf(w) orelse return null);
}

pub fn bytes(w: *W, address: u64) void {
    w.navigate(.{ .kind = .hex, .address = address, .data_only = true });
}

pub fn locate(w: *W, address: ?u64, name: []const u8) bool {
    const page = w.cached(.object) orelse return false;
    const s = &w.explorer;
    for (s.globals.items) |idx| {
        const item = page.object.?.symbols[idx];
        if (address) |addr| {
            if (item.address != addr) continue;
        } else if (!eql(u8, name, item.name) and !eql(u8, name, w.book.at(item.address.?).alias)) continue;
        s.query.clear();
        s.group = .globals;
        s.filter(w);
        s.cursor = std.mem.findScalar(usize, s.matches.items, idx).?;
        w.switchTo(.object);
        w.show_list = false;
        return true;
    }
    return false;
}

pub fn conflicting(w: *const W, address: u64, name: []const u8) bool {
    if (name.len == 0) return false;
    const page = w.cached(.object) orelse return false;
    for (w.explorer.globals.items) |idx| {
        const item = page.object.?.symbols[idx];
        if (item.address == address) continue;
        if (eql(u8, item.name, name) or eql(u8, w.book.at(item.address.?).alias, name)) return true;
    }
    return false;
}

pub fn annotationChanged(w: *W) void {
    const s = &w.explorer;
    if (s.group != .globals or s.query.text().len == 0) return;
    if (w.global()) |item| return refresh(w, item.address.?);
    const old = s.cursor;
    s.filter(w);
    s.cursor = @min(old, s.matches.items.len -| 1);
}

fn refresh(w: *W, address: u64) void {
    const s = &w.explorer;
    if (s.query.text().len == 0) return;
    const idx = s.matches.items[s.cursor];
    s.filter(w);
    if (std.mem.findScalar(usize, s.matches.items, idx)) |cursor| {
        s.cursor = cursor;
    } else _ = locate(w, address, "");
}
