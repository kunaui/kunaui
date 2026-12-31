const std = @import("std");
const W = @import("workspace.zig").Workspace;
const ui = @import("nanoui").ui;
const notes = @import("notes.zig");
const assembly = @import("assembly.zig");
const v = @import("style.zig");
const eq = std.mem.eql;

// 只接受当前函数内已解码的指令起点。
pub fn target(w: *const W) ?u64 {
    if (!w.canAnnotate() or (w.current.kind != .assembly and w.current.kind != .graph)) return null;
    const f = w.symbol() orelse return null;
    const address = if (assembly.selected(w)) |op| blk: {
        const ins = assembly.instruction(w, op) orelse return null;
        const branch = assembly.jumpDestination(ins) orelse return null;
        if (op.negative or op.value != branch or !(assembly.resolve(w, ins) orelse return null).matches(op)) return null;
        break :blk branch;
    } else w.selected_address;
    if (address <= f.address or address - f.address >= f.size) return null;
    if (w.map.function(w, address)) |other| if (other.address != f.address) return null;
    const n = w.book.at(address);
    if (n.data or (n.alias.len > 0 and n.owner != f.address)) return null;
    const p = w.page().?;
    const ins = if (w.current.kind == .assembly) p.instructions[p.instructionAt(address) orelse return null] else blk: {
        const pos = @import("graph.zig").Focus.find(p.blocks, address) orelse return null;
        break :blk p.blocks[pos.block].instructions[pos.row];
    };
    if (ins.address != address or @import("data_listing.zig").isData(w, ins)) return null;
    return address;
}

pub fn name(w: *const W, address: u64) ?[]const u8 {
    const n = w.book.at(address);
    return if (n.local()) n.alias else null;
}

pub fn caption(c: *ui.Context, n: notes.Note) void {
    if (n.local()) v.mono(c, c.print("  {s}:", .{n.alias}), 12, v.gold);
}

pub fn open(w: *W) void {
    const address = target(w).?;
    w.rename_target = address;
    w.input.set(name(w, address) orelse "");
    w.input.want_selection = .{ 0, w.input.text().len };
}

pub fn apply(w: *W, text: []const u8) bool {
    const address = w.rename_target orelse return false;
    if (address != target(w)) {
        w.dialog_error = "目标已变更，请重新选择。";
        return false;
    }
    return set(w, address, w.current.address, text);
}

pub fn set(w: *W, address: u64, owner: u64, text: []const u8) bool {
    var n = w.book.at(address);
    if (address <= owner or n.data or (n.alias.len != 0 and n.owner != owner)) return false;
    if (eq(u8, n.alias, text)) return true;
    @import("alias.zig").validateScoped(w, address, owner, text) catch |err| {
        w.dialog_error = if (err == error.InvalidName) "标签不能以数字开头或含空白、冒号，最多 128 字节。" else "同一函数或已有符号中存在此名称。";
        return false;
    };
    n.owner = owner;
    n.alias = text;
    @import("edit_history.zig").note(w, n);
    w.book.put(w.engine.gpa, n);
    notes.changed(w, false);
    return true;
}

// 同名时优先当前函数，跨函数允许用 函数名::标签 消歧。
pub fn jump(w: *W, text: []const u8) bool {
    const split = std.mem.findLast(u8, text, "::");
    const label = if (split) |i| text[i + 2 ..] else text;
    var found: ?notes.Note = null;
    var ambiguous = false;
    for (w.book.rows.items) |n| {
        if (!n.local() or !eq(u8, label, n.alias)) continue;
        if (split) |i| {
            const f = w.map.function(w, n.owner) orelse continue;
            if (f.address != n.owner or (!eq(u8, f.name, text[0..i]) and !eq(u8, w.book.name(f), text[0..i]))) continue;
        } else if (n.owner == w.current.address) {
            w.seekNote(n);
            return true;
        }
        if (found != null) ambiguous = true;
        found = n;
    }
    if (ambiguous) return false;
    w.seekNote(found orelse return false);
    return true;
}
