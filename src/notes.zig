const std = @import("std");
const Allocator = std.mem.Allocator;
const Function = @import("kuna.zig").Function;
const W = @import("workspace.zig").Workspace;

pub fn validateComment(text: []const u8) !void {
    if (text.len > 4096 or std.mem.findScalar(u8, text, 0) != null) return error.InvalidComment;
}

pub fn setComment(w: *W, target: Note, text: []const u8) !bool {
    try validateComment(text);
    if (std.mem.eql(u8, target.comment, text)) return false;
    var n = target;
    n.comment = text;
    @import("edit_history.zig").note(w, n);
    w.book.put(w.engine.gpa, n);
    @import("function_filters.zig").notesChanged(w);
    changed(w, n.data);
    return true;
}

pub fn changed(w: *W, data: bool) void {
    if (data) @import("globals.zig").annotationChanged(w);
    w.recovery.changed();
    w.saved = false;
}

pub const Note = struct {
    address: u64,
    owner: u64,
    alias: []const u8 = "",
    comment: []const u8 = "",
    marked: bool = false,
    label: []const u8 = "",
    data: bool = false,

    pub fn validLabel(label: []const u8) bool {
        return label.len <= 128 and std.mem.findAny(u8, label, "\r\n\t") == null;
    }

    pub fn local(n: Note) bool {
        return !n.data and n.owner < n.address and n.alias.len > 0;
    }

    pub fn validAlias(n: Note) bool {
        if (n.alias.len > 128) return false;
        if (n.alias.len == 0 or n.owner == n.address) return true;
        if (!n.local() or std.ascii.isDigit(n.alias[0])) return false;
        for (n.alias) |ch| if (ch <= ' ' or ch == 127 or ch == ':') return false;
        return true;
    }

    fn empty(n: Note) bool {
        return !n.marked and n.alias.len == 0 and n.comment.len == 0;
    }

    pub fn copy(n: Note, a: Allocator) !Note {
        var result = n;
        result.alias = try a.dupe(u8, n.alias);
        errdefer a.free(result.alias);
        result.comment = try a.dupe(u8, n.comment);
        errdefer a.free(result.comment);
        result.label = try a.dupe(u8, n.label);
        return result;
    }

    fn free(n: Note, a: Allocator) void {
        a.free(n.alias);
        a.free(n.comment);
        a.free(n.label);
    }
};

// 按地址排序，视图只查询可见行。
pub const Book = struct {
    managed: @import("il2cpp_symbols.zig").Index = .{},
    objc: ?*const std.AutoHashMapUnmanaged(u64, []const u8) = null,
    cpp: ?*const std.AutoHashMapUnmanaged(u64, []const u8) = null,
    rows: std.ArrayList(Note) = .empty,
    dirty: bool = false,
    revision: u64 = 0,

    pub fn deinit(b: *Book, a: Allocator) void {
        b.managed.deinit();
        for (b.rows.items) |n| n.free(a);
        b.rows.deinit(a);
        b.* = .{};
    }

    fn index(b: *const Book, address: u64) usize {
        var lo: usize = 0;
        var hi = b.rows.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (b.rows.items[mid].address < address) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    pub fn at(b: *const Book, address: u64) Note {
        const i = b.index(address);
        if (i < b.rows.items.len and b.rows.items[i].address == address) return b.rows.items[i];
        return .{ .address = address, .owner = address };
    }

    // 跳过当前位置，从另一端回绕时允许回到唯一的书签。
    pub fn adjacent(b: *const Book, address: u64, forward: bool) ?Note {
        const rows = b.rows.items;
        var i = b.index(address);
        if (forward and i < rows.len and rows[i].address == address) i += 1;
        for (0..rows.len) |_| {
            if (forward) {
                if (i == rows.len) i = 0;
            } else {
                if (i == 0) i = rows.len;
                i -= 1;
            }
            if (rows[i].marked) return rows[i];
            if (forward) i += 1;
        }
        return null;
    }

    pub fn label(b: *const Book, address: u64, original: []const u8) []const u8 {
        const alias = b.at(address).alias;
        return if (alias.len != 0) alias else original;
    }

    pub fn codeLabel(b: *const Book, address: u64, fallback: []const u8) []const u8 {
        return b.label(address, b.managed.name(address) orelse fallback);
    }

    pub fn hasLabels(b: *const Book) bool {
        return b.rows.items.len != 0 or b.managed.methods.len != 0;
    }

    pub fn name(b: *const Book, f: Function) []const u8 {
        const inferred = if (b.objc) |names| names.get(f.address) else null;
        const method = if (b.cpp) |names| names.get(f.address) else null;
        return b.codeLabel(f.address, inferred orelse method orelse f.name);
    }

    pub fn put(b: *Book, a: Allocator, value: Note) void {
        var n = value;
        if (!n.marked) n.label = "";
        const i = b.index(n.address);
        const found = i < b.rows.items.len and b.rows.items[i].address == n.address;
        if (n.empty()) {
            if (!found) return;
            b.rows.orderedRemove(i).free(a);
        } else if (found) {
            // 切换书签时复用原有别名和注释。
            const old = b.rows.items[i];
            inline for (.{ "alias", "comment", "label" }) |key| {
                const text = @field(n, key);
                if (text.ptr != @field(old, key).ptr or text.len != @field(old, key).len) @field(n, key) = a.dupe(u8, text) catch @panic("OOM");
            }
            inline for (.{ "alias", "comment", "label" }) |key| {
                if (@field(n, key).ptr != @field(old, key).ptr) a.free(@field(old, key));
            }
            b.rows.items[i] = n;
        } else {
            const owned = n.copy(a) catch @panic("OOM");
            b.rows.insert(a, i, owned) catch @panic("OOM");
        }
        b.revision +%= 1;
        b.dirty = true;
    }

    pub fn snapshot(b: *const Book, arena: Allocator) ![]const Note {
        const rows = try arena.alloc(Note, b.rows.items.len);
        for (rows, b.rows.items) |*dest, n| dest.* = try n.copy(arena);
        return rows;
    }

    pub fn restore(b: *Book, a: Allocator, rows: []const Note) !void {
        try b.rows.ensureTotalCapacity(a, rows.len);
        for (rows, 0..) |n, i| {
            if (n.empty() or (i > 0 and rows[i - 1].address >= n.address)) return error.InvalidDatabase;
            if (!n.validAlias() or n.comment.len > 4096) return error.InvalidDatabase;
            if (!Note.validLabel(n.label) or (!n.marked and n.label.len != 0)) return error.InvalidDatabase;
            b.rows.appendAssumeCapacity(try n.copy(a));
        }
    }
};
