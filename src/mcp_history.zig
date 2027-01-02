const std = @import("std");
const W = @import("workspace.zig").Workspace;
const Note = @import("notes.zig").Note;
const Edit = @import("source.zig").Edit;
const A = std.mem.Allocator;
const eql = std.mem.eql;
const globals_edit = @import("global_types.zig");

fn Delta(comptime T: type) type {
    return struct {
        before: T,
        after: T,

        fn target(d: @This(), reverse: bool) T {
            return if (reverse) d.before else d.after;
        }
    };
}

pub const Code = struct { address: u64, edits: Delta([]const Edit) };
const Text = Delta([]const u8);
const Annotation = Delta(Note);
pub const Patch = Delta(?@import("arm_patch.zig").Entry);

fn sameBookmark(left: Note, right: Note) bool {
    return left.marked == right.marked and eql(u8, left.label, right.label);
}

pub fn sameEdits(left: []const Edit, right: []const Edit) bool {
    if (left.len != right.len) return false;
    for (left, right) |x, y| {
        if (x.kind != y.kind or x.line != y.line or x.site != y.site or x.parameter != y.parameter or !eql(u8, x.target, y.target) or !eql(u8, x.value, y.value)) return false;
        if (x.related.len != y.related.len) return false;
        for (x.related, y.related) |a, b| if (!eql(u8, a, b)) return false;
    }
    return true;
}

pub const Saved = struct {
    annotations: []const Annotation,
    functions: []const Code,
    library: ?Text = null,
    globals: []const globals_edit.Change = &.{},
    patch: ?Patch = null,

    fn validate(s: Saved, scratch: A, pages: *const @import("project.zig").Cache) !void {
        if (s.annotations.len > 1 or s.functions.len > @import("signatures.zig").max_count) return error.InvalidDatabase;
        // 桌面的一步只修改一类数据。
        const code = s.functions.len != 0;
        if (s.patch) |patch| {
            if (code or s.annotations.len != 0 or s.library != null or s.globals.len != 0 or
                (patch.before == null and patch.after == null)) return error.InvalidDatabase;
            for ([_]?@import("arm_patch.zig").Entry{ patch.before, patch.after }) |item| {
                if (item) |p| try @import("arm_changes.zig").validateEntry(p, std.math.maxInt(u64));
            }
            if (patch.before) |before| if (patch.after) |after| {
                if (before.address != after.address and !@import("arm_changes.zig").Store.sameMethod(before, after)) return error.InvalidDatabase;
            };
        } else if (s.globals.len > 0) {
            if (code or s.annotations.len != 0 or s.library != null or s.globals.len != 1) return error.InvalidDatabase;
            try s.globals[0].validateSaved();
        } else if (s.library != null) {
            if (code or s.annotations.len != 0) return error.InvalidDatabase;
        } else if (code == (s.annotations.len != 0)) return error.InvalidDatabase;
        for (s.annotations) |change| {
            if (change.before.address != change.after.address) return error.InvalidDatabase;
            for ([_]Note{ change.before, change.after }) |n| {
                if (!n.validAlias()) return error.InvalidDatabase;
                if (!Note.validLabel(n.label) or (!n.marked and n.label.len != 0)) return error.InvalidDatabase;
                try @import("notes.zig").validateComment(n.comment);
            }
        }
        if (s.library) |lib| {
            _ = try @import("source.zig").declarations(scratch, lib.before);
            _ = try @import("source.zig").declarations(scratch, lib.after);
        }
        for (s.functions, 0..) |item, i| {
            if (!pages.contains(.{ .kind = .pseudocode, .address = item.address })) return error.InvalidDatabase;
            for (s.functions[0..i]) |prev| if (prev.address == item.address) return error.InvalidDatabase;
        }
    }
};

const Entry = struct {
    arena: std.heap.ArenaAllocator,
    review: @import("mcp_changes.zig").Batch = .{},
    chat_id: u64 = 0,
    prior_type: []const u8 = "",
    // 只缓存当前快照的声明编号，不持有页面。
    local_generation: usize = 0,
    local_id: ?usize = null,
    references: u8 = 1,
    undone: bool = false,
    annotations: []const Annotation,
    functions: []const Code,
    library: ?Text = null,
    globals: []const globals_edit.Change = &.{},
    patch: ?Patch = null,

    fn create(gpa: A, data: Saved) !*Entry {
        const entry = try gpa.create(Entry);
        entry.* = .{ .arena = .init(gpa), .annotations = &.{}, .functions = &.{} };
        errdefer entry.destroy();
        const a = entry.arena.allocator();
        const changes = try a.alloc(Annotation, data.annotations.len);
        for (changes, data.annotations) |*dest, item| dest.* = .{ .before = try item.before.copy(a), .after = try item.after.copy(a) };
        entry.annotations = changes;
        const saved = try a.alloc(Code, data.functions.len);
        for (saved, data.functions) |*dest, item| {
            const old = item.edits.before;
            const new = item.edits.after;
            const common = @min(old.len, new.len);
            const longer = try Edit.clone(a, if (old.len > new.len) old else new);
            const shorter = if (sameEdits(old[0..common], new[0..common])) longer[0..common] else try Edit.clone(a, if (old.len > new.len) new else old);
            dest.* = .{ .address = item.address, .edits = if (old.len > new.len) .{ .before = longer, .after = shorter } else .{ .before = shorter, .after = longer } };
        }
        entry.functions = saved;
        const globals = try a.alloc(globals_edit.Change, data.globals.len);
        for (globals, data.globals) |*dest, change| dest.* = try change.clone(a);
        entry.globals = globals;
        if (data.patch) |p| entry.patch = .{
            .before = if (p.before) |old| try old.clone(a) else null,
            .after = if (p.after) |new| try new.clone(a) else null,
        };
        if (data.library) |lib| entry.library = .{ .before = try a.dupe(u8, lib.before), .after = try a.dupe(u8, lib.after) };
        return entry;
    }

    fn destroy(e: *Entry) void {
        e.references -= 1;
        if (e.references != 0) return;
        const a = e.arena.child_allocator;
        e.arena.deinit();
        a.destroy(e);
    }
};

pub const History = struct {
    entries: [16]*Entry = undefined,
    len: usize = 0,
    serial: u64 = 0,

    pub fn batch(h: *const History, index: usize) *const @import("mcp_changes.zig").Batch {
        return &h.entries[h.len - 1 - index].review;
    }

    pub fn indexOf(h: *const History, id: u64) ?usize {
        if (id == 0) return null;
        for (0..h.len) |i| if (h.batch(i).id == id) return i;
        return null;
    }

    // 会话只保存编号。撤销、重做及历史淘汰都不会留下悬空指针。
    pub fn chatIndex(h: *const History, id: u64) ?usize {
        if (id == 0) return null;
        for (0..h.len) |i| if (h.entries[h.len - 1 - i].chat_id == id) return i;
        return null;
    }

    pub fn deinit(h: *History) void {
        for (h.entries[0..h.len]) |entry| entry.destroy();
        h.len = 0;
    }

    fn push(h: *History, entry: *Entry) void {
        if (h.len == h.entries.len) {
            h.entries[0].destroy();
            std.mem.copyForwards(*Entry, h.entries[0 .. h.len - 1], h.entries[1..]);
            h.len -= 1;
        }
        h.entries[h.len] = entry;
        h.len += 1;
    }

    pub fn at(h: *const History, index: usize) Saved {
        const item = h.entries[h.len - 1 - index];
        return .{ .annotations = item.annotations, .functions = item.functions, .library = item.library, .globals = item.globals, .patch = item.patch };
    }

    pub fn snapshot(h: *const History, a: A) ![]const Saved {
        const out = try a.alloc(Saved, h.len);
        for (out, 0..) |*dest, i| dest.* = h.at(h.len - 1 - i);
        return out;
    }

    pub fn restore(h: *History, gpa: A, scratch: A, pages: *const @import("project.zig").Cache, steps: []const Saved) !void {
        if (steps.len > h.entries.len) return error.InvalidDatabase;
        for (steps) |step| {
            try step.validate(scratch, pages);
            h.push(try Entry.create(gpa, step));
        }
    }

    pub fn replay(h: *const History, redo: bool) Transaction {
        return .{ .entry = h.entries[h.len - 1], .reverse = !redo, .origin = .desktop };
    }

    pub fn undo(h: *const History, allow_source: bool) !Transaction {
        if (h.len == 0) return error.NothingToUndo;
        const tx = Transaction{ .entry = h.entries[h.len - 1], .reverse = true };
        if (!allow_source and tx.needsSource()) return error.ReadOnly;
        return tx;
    }
};

// 会话独立持有本轮记录，桌面撤销栈淘汰旧项后仍能回退。
pub const Journal = struct {
    entries: std.ArrayList(*Entry) = .empty,

    pub fn deinit(j: *Journal, a: A) void {
        for (j.entries.items) |e| e.destroy();
        j.entries.deinit(a);
        j.* = .{};
    }

    pub fn add(j: *Journal, a: A, tx: Transaction) void {
        // 新提交会清空重做栈，释放先前已撤销的记录。
        var n: usize = 0;
        for (j.entries.items) |e| {
            if (e.undone) {
                e.destroy();
            } else {
                j.entries.items[n] = e;
                n += 1;
            }
        }
        j.entries.items.len = n;
        tx.entry.references += 1;
        j.entries.append(a, tx.entry) catch @panic("OOM");
    }

    // 复用桌面历史对象，撤销与重做只维护一份状态。
    pub fn restoreStep(j: *Journal, a: A, scratch: A, pages: *const @import("project.zig").Cache, past: *History, future: *History, ref: @import("agent_history.zig").Link, id: u64, prior_type: []const u8) !u64 {
        const e = switch (ref) {
            .past => |i| if (i < past.len) past.entries[i] else return error.InvalidDatabase,
            .future => |i| if (i < future.len) future.entries[i] else return error.InvalidDatabase,
            .detached => |step| blk: {
                try step.validate(scratch, pages);
                break :blk try Entry.create(a, step);
            },
        };
        errdefer if (ref == .detached) e.destroy();
        if (e.chat_id != 0 or e.globals.len != 0 or e.library != null) return error.InvalidDatabase;
        const owner = if (e.annotations.len == 1) blk: {
            const n = e.annotations[0];
            const rename = !eql(u8, n.before.alias, n.after.alias);
            const comment = !eql(u8, n.before.comment, n.after.comment);
            if (rename == comment or n.after.data or !sameBookmark(n.before, n.after)) return error.InvalidDatabase;
            if (rename and n.after.owner != n.after.address) return error.InvalidDatabase;
            break :blk n.after.owner;
        } else blk: {
            if (e.functions.len != 1) return error.InvalidDatabase;
            const code = e.functions[0];
            const list = code.edits.after;
            const old = code.edits.before;
            if (list.len != old.len + 1 or !sameEdits(list[0..old.len], old)) return error.InvalidDatabase;
            switch (list[old.len].kind) {
                .name, .local_name, .type => {},
                else => return error.InvalidDatabase,
            }
            break :blk code.address;
        };
        if (prior_type.len > 4096) return error.InvalidDatabase;
        e.prior_type = try e.arena.allocator().dupe(u8, prior_type);
        try j.entries.append(a, e);
        if (ref != .detached) e.references += 1;
        e.chat_id = id;
        e.undone = ref == .future;
        return owner;
    }

    pub fn applied(j: *const Journal, id: u64) bool {
        for (j.entries.items) |e| if (e.chat_id == id) return !e.undone;
        return false;
    }

    pub fn count(j: *const Journal) usize {
        var n: usize = 0;
        for (j.entries.items) |e| n += @intFromBool(!e.undone);
        return n;
    }

    pub fn unlink(j: *const Journal, h: *History) void {
        var n: usize = 0;
        for (h.entries[0..h.len]) |e| {
            if (std.mem.findScalar(*Entry, j.entries.items, e) != null) {
                e.destroy();
            } else {
                h.entries[n] = e;
                n += 1;
            }
        }
        h.len = n;
    }

    // 先在临时副本中依次还原，任一字段冲突时不提交。
    pub fn inverse(j: *const Journal, w: *W) !?Transaction {
        var notes: std.ArrayList(Note) = .empty;
        var code: std.ArrayList(Code) = .empty;
        const a = w.engine.gpa;
        defer notes.deinit(a);
        defer code.deinit(a);
        var i = j.entries.items.len;
        while (i > 0) {
            i -= 1;
            const e = j.entries.items[i];
            if (e.undone) continue;
            for (e.annotations) |change| {
                const address = change.after.address;
                const note = for (notes.items) |*n| {
                    if (n.address == address) break n;
                } else blk: {
                    try notes.append(a, w.book.at(address));
                    break :blk &notes.items[notes.items.len - 1];
                };
                inline for (.{ "alias", "comment" }) |key| {
                    if (!eql(u8, @field(change.before, key), @field(change.after, key))) {
                        if (!eql(u8, @field(note, key), @field(change.after, key))) return if (comptime eql(u8, key, "alias")) error.AliasChanged else error.CommentChanged;
                        @field(note, key) = @field(change.before, key);
                    }
                }
            }
            for (e.functions) |change| {
                if (w.offline) return error.Offline;
                const item = for (code.items) |*f| {
                    if (f.address == change.address) break f;
                } else blk: {
                    const p = w.pages.get(.{ .kind = .pseudocode, .address = change.address }) orelse return error.EditConflict;
                    try code.append(a, .{ .address = change.address, .edits = .{ .before = p.request.edits, .after = p.request.edits } });
                    break :blk &code.items[code.items.len - 1];
                };
                if (!sameEdits(item.edits.after, change.edits.after)) return error.SourceChanged;
                item.edits.after = change.edits.before;
            }
        }
        var tx = try Transaction.create(w, notes.items, code.items, w.types.text) orelse return null;
        errdefer tx.abort();
        tx.origin = .rewind;
        try tx.check(w);
        return tx;
    }
};

// 只保留修改过的数据，不持有请求缓冲或反编译页面。
pub const Transaction = struct {
    entry: *Entry,
    reverse: bool = false,
    origin: enum { mcp, desktop, restored, arguments, global_type, chat, rewind, archived } = .mcp,

    pub fn forPatch(a: A, change: Patch) !Transaction {
        return .{ .entry = try Entry.create(a, .{ .annotations = &.{}, .functions = &.{}, .patch = change }) };
    }

    pub fn patchChange(tx: Transaction) ?Patch {
        const p = tx.entry.patch orelse return null;
        return if (tx.reverse) .{ .before = p.after, .after = p.before } else p;
    }

    // Borrow the entries in a temporary stack for serialization. Only commit
    // the real stack (and release evicted entries) after publication succeeds.
    pub fn projectPatch(tx: Transaction, past: *History, future: *History) void {
        if (tx.origin == .desktop) {
            const from = if (tx.reverse) past else future;
            from.len -= 1;
        } else future.len = 0;
        const to = if (tx.reverse) future else past;
        if (to.len == to.entries.len) {
            std.mem.copyForwards(*Entry, to.entries[0 .. to.len - 1], to.entries[1..]);
            to.len -= 1;
        }
        to.entries[to.len] = tx.entry;
        to.len += 1;
    }

    pub fn fromChat(tx: *Transaction, w: *W, prior_type: []const u8) u64 {
        if (prior_type.len <= 4096) tx.entry.prior_type = tx.entry.arena.allocator().dupe(u8, prior_type) catch @panic("OOM");
        tx.origin = .chat;
        w.edits.past.serial += 1;
        tx.entry.chat_id = w.edits.past.serial;
        return tx.entry.chat_id;
    }

    pub fn create(w: *W, notes: []const Note, code: []const Code, library: []const u8) !?Transaction {
        return withGlobals(w, notes, code, library, &.{});
    }

    pub fn withGlobals(w: *W, notes: []const Note, code: []const Code, library: []const u8, changes_global: []const globals_edit.Change) !?Transaction {
        var single: [1]Annotation = undefined;
        const changes = if (notes.len > 1) try w.engine.gpa.alloc(Annotation, notes.len) else single[0..];
        defer if (notes.len > 1) w.engine.gpa.free(changes);
        var count: usize = 0;
        for (notes) |after| {
            const before = w.book.at(after.address);
            if (eql(u8, before.alias, after.alias) and eql(u8, before.comment, after.comment) and sameBookmark(before, after)) continue;
            changes[count] = .{ .before = before, .after = after };
            count += 1;
        }
        const text: ?Text = if (eql(u8, library, w.types.text)) null else .{ .before = w.types.text, .after = library };
        if (text == null and code.len == 0 and count == 0 and changes_global.len == 0) return null;
        return .{ .entry = try Entry.create(w.engine.gpa, .{ .annotations = changes[0..count], .functions = code, .library = text, .globals = changes_global }) };
    }

    // 摘要跟随事务释放，反编译前保留旧类型。
    pub fn prepareReview(tx: Transaction, w: *const W) !void {
        if (w.mcp.listener < 0 or tx.reverse) return;
        const e = tx.entry;
        e.review.rows = try @import("mcp_changes.zig").collect(e.arena.allocator(), w, .{ .annotations = e.annotations, .functions = e.functions, .globals = e.globals, .library = e.library });
    }

    pub fn preview(tx: Transaction) []const @import("mcp_changes.zig").Row {
        return tx.entry.review.rows;
    }

    pub fn globalChanges(tx: Transaction) []const globals_edit.Change {
        return tx.entry.globals;
    }

    pub fn needsSource(tx: Transaction) bool {
        return tx.entry.functions.len != 0 or tx.entry.library != null or tx.entry.globals.len != 0;
    }

    pub fn libraryText(tx: Transaction) ?[]const u8 {
        return if (tx.entry.library) |lib| lib.target(tx.reverse) else null;
    }

    pub fn functions(tx: Transaction) []const Code {
        return tx.entry.functions;
    }

    pub fn edits(tx: Transaction, item: Code) []const Edit {
        return item.edits.target(tx.reverse);
    }

    pub fn remember(tx: Transaction, w: *W) void {
        w.edits.future.deinit();
        w.edits.past.push(tx.entry);
    }

    pub fn abort(tx: Transaction) void {
        if (tx.origin != .desktop and !(tx.origin == .mcp and tx.reverse)) tx.entry.destroy();
    }

    // 面板可能在后台验证期间改动标注，提交前重新核对。
    pub fn check(tx: Transaction, w: *const W) !void {
        if (tx.origin == .desktop) {
            const stack = if (tx.reverse) &w.edits.past else &w.edits.future;
            if (stack.len == 0 or stack.entries[stack.len - 1] != tx.entry) return error.EditConflict;
        }
        for (tx.entry.globals) |change| {
            const expected = if (tx.reverse) change.after else change.before;
            if (!eql(u8, expected, globals_edit.get(w, change.address))) return error.EditConflict;
        }
        if (tx.entry.library) |lib| if (!eql(u8, lib.target(!tx.reverse), w.types.text)) return error.EditConflict;
        for (tx.entry.functions) |item| {
            const page = w.pages.get(.{ .kind = .pseudocode, .address = item.address }) orelse return error.EditConflict;
            if (!sameEdits(page.request.edits, item.edits.target(!tx.reverse))) return error.EditConflict;
        }
        for (tx.entry.annotations) |change| {
            const expected = change.target(!tx.reverse);
            const dest = change.target(tx.reverse);
            const now = w.book.at(expected.address);
            if (!eql(u8, expected.alias, dest.alias)) {
                if (!eql(u8, now.alias, expected.alias)) return error.EditConflict;
                @import("alias.zig").validateScoped(w, dest.address, dest.owner, dest.alias) catch return error.EditConflict;
            }
            if (!eql(u8, expected.comment, dest.comment) and !eql(u8, now.comment, expected.comment)) return error.EditConflict;
            if (!sameBookmark(expected, dest) and !sameBookmark(expected, now)) return error.EditConflict;
        }
    }

    pub fn commit(tx: Transaction, w: *W) void {
        var globals = false;
        var names = false;
        for (tx.entry.annotations) |change| {
            const dest = change.target(tx.reverse);
            var note = w.book.at(dest.address);
            if (!eql(u8, change.before.comment, change.after.comment)) note.comment = dest.comment;
            if (!eql(u8, change.before.alias, change.after.alias)) {
                note.alias = dest.alias;
                if (dest.alias.len != 0) note.owner = dest.owner;
                names = true;
            }
            const bookmark = !sameBookmark(change.before, change.after);
            if (bookmark) {
                note.marked = dest.marked;
                note.label = dest.label;
            }
            if ((bookmark and dest.marked) or (!note.marked and (dest.alias.len != 0 or dest.comment.len != 0))) {
                note.owner = dest.owner;
                note.data = dest.data;
            }
            globals = globals or change.before.data or change.after.data;
            w.book.put(w.engine.gpa, note);
        }
        if (tx.entry.annotations.len > 0) {
            if (names) {
                w.filter();
                if (w.current.symbol) |idx| w.highlight = std.mem.findScalar(usize, w.matches.items, idx) orelse 0;
            } else @import("function_filters.zig").notesChanged(w);
            @import("notes.zig").changed(w, globals);
        }
        if (tx.origin == .rewind or tx.origin == .archived) {
            tx.entry.destroy();
            if (tx.origin == .archived) w.chat.archive.finish(w) else w.chat.finishRewind(w);
            return;
        }
        if (tx.origin == .chat) w.chat.record(w, tx.entry.chat_id, tx);
        if (tx.origin == .arguments or tx.origin == .global_type or tx.origin == .chat) return tx.remember(w);
        if (tx.origin != .mcp) {
            // 重编译成功才移动历史游标，失败仍可重试。
            if (tx.origin == .desktop) {
                tx.entry.undone = tx.reverse;
                if (tx.entry.chat_id != 0) w.edits.agent.dirty = true;
                const from = if (tx.reverse) &w.edits.past else &w.edits.future;
                from.len -= 1;
            }
            const to = if (tx.reverse) &w.edits.future else &w.edits.past;
            to.push(tx.entry);
            return;
        }
        const h = &w.mcp.history;
        if (tx.reverse) {
            h.len -= 1;
            tx.entry.destroy();
        } else {
            h.serial += 1;
            tx.entry.review.id = h.serial;
            h.push(tx.entry);
        }
    }
};
