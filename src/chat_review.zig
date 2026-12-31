const std = @import("std");
const ui = @import("nanoui").ui;
const answer = @import("chat_answer.zig");
const history = @import("mcp_history.zig");
const edits = @import("mcp_source.zig");
const source = @import("source.zig");
const sameType = @import("recover_proto.zig").sameType;
const Note = @import("notes.zig").Note;
const Snapshot = @import("kuna.zig").Snapshot;
const W = @import("workspace.zig").Workspace;
const A = std.mem.Allocator;
const Value = std.json.Value;
const eql = std.mem.eql;

pub const Status = enum { pending, applied, dismissed, invalid, conflict, undone };
const Kind = enum { rename, set_comment, rename_variable, set_variable_type };
const outside = "只能修改附件函数或其中已确认的指令。";
const offline = "请先重新关联原文件，再修改伪代码。";
const stale = "原值或目标已变化，请重新获取建议。";
const later = "请先撤销后续修改。";
const expired = "这条修改已移出撤销历史。";

pub fn busy(w: *W) bool {
    return w.busy() or w.database != null or w.dialog != null or w.menu != null or w.chat.job != null;
}

fn reason(err: anyerror) []const u8 {
    return switch (err) {
        error.OutOfScope, error.UnknownAddress, error.NotSymbolStart => outside,
        error.NotRead => "此函数未在本轮范围内成功读取，不能应用建议。",
        error.NotCached => "请先打开附件函数对应的代码页。",
        error.UnknownVariable, error.AmbiguousVariable => "找不到唯一匹配的变量。",
        error.InvalidName, error.ReservedIdentifier => "名称不合法或使用了保留字。",
        error.FunctionConflict, error.ImportConflict, error.GlobalConflict, error.NameInUse => "名称已被占用。",
        error.InvalidComment => "注释无效或超过 4096 字节。",
        error.EmptyValue => "请填写建议值。",
        error.InvalidType, error.InvalidEdit => "变量声明不合法。",
        error.TooManyEdits => "修改已达上限，请先撤销。",
        error.Unchanged => "与原值相同。",
        error.UnsafeText => "建议中含有不可见控制字符。",
        error.EditConflict => stale,
        error.Unsupported => "不支持此操作。",
        error.OutOfMemory => "内存不足，无法处理建议。",
        else => "建议参数不符合要求。",
    };
}

fn field(object: Value, key: []const u8) ![]const u8 {
    const v = object.object.get(key) orelse return error.InvalidArguments;
    if (v != .string or v.string.len == 0) return error.InvalidArguments;
    return v.string;
}

fn declared(page: *const Snapshot, token: source.Token) []const u8 {
    const id = page.index.localId(token).?;
    return @import("argument_scan.zig").declared(page, id) orelse page.index.locals[id].type_name;
}

// 反编译器可能移除变量，不能将没有落在目标声明上的修改记为成功。
pub fn matches(tx: history.Transaction, page: *const Snapshot) bool {
    const step = tx.functions()[0];
    const edit = step.edits.after[step.edits.before.len];
    const rename = edit.kind == .name or edit.kind == .local_name;
    const token = edits.local(page, if (rename) edit.value else edit.target) catch return false;
    if (token.is("parameter") != edit.parameter) return false;
    return rename or sameType(declared(page, token), edit.value);
}

pub const Item = struct {
    title: []const u8 = "无法识别的建议",
    before: []const u8 = "",
    after: []const u8 = "",
    message: []const u8 = "",
    status: Status = .invalid,
    working: bool = false,

    kind: Kind = .rename,
    owner: u64 = 0,
    address: u64 = 0,
    args: Value = .null,
    variable: []const u8 = "",
    parameter: bool = false,
    variable_id: ?usize = null,
    id: u64 = 0,
    sequence: u64 = 0,
    failure: []const u8 = "",
    skipped: Status = .invalid,
    expanded: bool = false,
    draft: ?ui.TextBuffer = null,
    issue: []const u8 = "",
    revised: bool = false,

    fn isCode(self: *const Item) bool {
        return self.kind == .rename_variable or self.kind == .set_variable_type;
    }

    fn page(self: *const Item, w: *W) ?*const Snapshot {
        return w.pages.get(.{ .kind = .pseudocode, .address = self.owner });
    }

    fn checkScope(self: *const Item, w: *W) !void {
        if (w.inventory == null) return error.OutOfScope;
        w.map.prepare(w);
        const f = w.map.function(w, self.address) orelse return error.OutOfScope;
        if (f.address != self.owner or w.map.imports.contains(self.owner)) return error.OutOfScope;
        if (self.kind != .set_comment and self.address != self.owner) return error.OutOfScope;
    }

    // 复用地址、指令边界、名称与注释校验，不进入 MCP 请求或审批队列。
    fn note(self: *const Item, w: *W) !Note {
        var slot: [1]Note = undefined;
        var notes: std.ArrayList(Note) = .initBuffer(&slot);
        try @import("mcp_tools.zig").stageNote(w.engine.gpa, w, @tagName(self.kind), self.args, &notes);
        if (slot[0].data or slot[0].owner != self.owner) return error.OutOfScope;
        return slot[0];
    }

    fn edit(self: *const Item, p: *const Snapshot) !source.Edit {
        if (p.request.edits.len >= source.limit) return error.TooManyEdits;
        var change = try edits.variableEdit(p, self.kind == .rename_variable, self.args, &.{});
        if (change.kind == .name and !change.parameter and @import("local_rewrite.zig").linked(p.request.edits, change.target)) change.kind = .local_name;
        if (!change.valid()) return error.InvalidEdit;
        return change;
    }

    fn inspect(self: *Item, a: A, w: *W, raw: Value, allowed: ?[]const u64) !void {
        if (raw != .object or raw.object.count() != 2) return error.InvalidArguments;
        self.kind = std.meta.stringToEnum(Kind, try field(raw, "name")) orelse return error.Unsupported;
        self.args = raw.object.get("arguments") orelse return error.InvalidArguments;
        const count: usize = if (self.isCode()) 3 else 2;
        if (self.args != .object or self.args.object.count() != count) return error.InvalidArguments;
        self.address = try edits.address(self.args.object.get("address") orelse return error.InvalidArguments);
        if (self.isCode()) {
            self.variable = try field(self.args, "variable");
            if (!source.identifier(self.variable)) return error.InvalidName;
        }
        const label: []const u8 = switch (self.kind) {
            .rename => "函数名称",
            .set_comment => "地址注释",
            .rename_variable => "变量名称",
            .set_variable_type => "变量类型",
        };
        self.title = if (self.isCode()) try std.fmt.allocPrint(a, "{s} · {s} · 0x{x}", .{ label, self.variable, self.address }) else try std.fmt.allocPrint(a, "{s} · 0x{x}", .{ label, self.address });
        if (allowed) |owners| {
            w.map.prepare(w);
            const f = w.map.function(w, self.address) orelse return error.NotRead;
            if (std.mem.findScalar(u64, owners, f.address) == null) return error.NotRead;
            self.owner = f.address;
        }
        try self.checkScope(w);
        if (self.isCode()) {
            const p = self.page(w) orelse return error.NotCached;
            const token = try edits.local(p, self.variable);
            self.parameter = token.is("parameter");
            self.variable_id = token.variable;
            self.before = if (self.kind == .rename_variable) self.variable else try a.dupe(u8, declared(p, token));
        } else self.before = try a.dupe(u8, self.annotation(w));
        self.after = try self.proposed(a, w);
        self.status = .pending;
        self.sync(w);
    }

    fn valueKey(self: *const Item) []const u8 {
        return switch (self.kind) {
            .rename, .rename_variable => "name",
            .set_variable_type => "type",
            .set_comment => "comment",
        };
    }

    fn proposed(self: *const Item, a: A, w: *W) ![]const u8 {
        const value = if (self.isCode()) (try self.edit(self.page(w) orelse return error.NotCached)).value else blk: {
            const text = try field(self.args, self.valueKey());
            const n = try self.note(w);
            break :blk if (self.kind == .rename) std.mem.trim(u8, text, " \t\r\n") else n.comment;
        };
        if (!eql(u8, value, try answer.clean(a, value))) return error.UnsafeText;
        if (if (self.kind == .set_variable_type) sameType(self.before, value) else eql(u8, self.before, value)) return error.Unchanged;
        return value;
    }

    fn annotation(self: *const Item, w: *W) []const u8 {
        if (self.kind == .set_comment) return w.book.at(self.address).comment;
        const f = w.map.function(w, self.address) orelse return "";
        return w.book.label(self.address, f.name);
    }

    fn unchanged(self: *const Item, w: *W) bool {
        if (!self.isCode()) return eql(u8, self.before, self.annotation(w));
        const p = self.page(w) orelse return false;
        const token = edits.local(p, self.variable) catch return false;
        if (self.parameter != token.is("parameter") or self.variable_id != token.variable) return false;
        return self.kind == .rename_variable or sameType(self.before, declared(p, token));
    }

    fn transaction(self: *const Item, w: *W) !history.Transaction {
        try self.checkScope(w);
        if (!self.unchanged(w)) return error.EditConflict;
        if (!self.isCode()) return try history.Transaction.create(w, &.{try self.note(w)}, &.{}, w.types.text) orelse error.Unchanged;
        const p = self.page(w).?;
        const old = p.request.edits;
        const change = try self.edit(p);
        var next: [source.limit]source.Edit = undefined;
        next[old.len] = change;
        @memcpy(next[0..old.len], old);
        const code = history.Code{ .address = self.owner, .edits = .{ .before = old, .after = next[0 .. old.len + 1] } };
        return (try history.Transaction.create(w, &.{}, &.{code}, w.types.text)).?;
    }

    pub fn ready(self: *const Item, w: *W) bool {
        return (self.status == .pending or self.status == .undone) and !self.working and !busy(w) and
            w.inventory != null and !(self.isCode() and w.offline) and self.unchanged(w);
    }

    pub fn canApply(self: *const Item, w: *W) bool {
        return self.draft == null and self.ready(w);
    }

    pub fn beginEdit(self: *Item, w: *W) void {
        self.sync(w);
        if (!self.canApply(w)) return;
        self.draft = .{};
        self.draft.?.set(self.after);
        self.draft.?.want_selection = .{ 0, self.draft.?.text().len };
        self.draft.?.focus();
    }

    pub fn cancelEdit(self: *Item) void {
        if (self.draft) |*draft| draft.deinit();
        self.draft = null;
        self.issue = "";
    }

    pub fn confirmEdit(self: *Item, w: *W) void {
        self.sync(w);
        if (self.draft == null or !self.ready(w)) return;
        self.revise(w, self.draft.?.text()) catch |err| {
            self.issue = reason(err);
            self.draft.?.focus();
            return;
        };
        self.cancelEdit();
    }

    // 只替换值参数。目标、授权函数和冲突检测的原值沿用解析时的记录。
    fn revise(self: *Item, w: *W, text: []const u8) !void {
        try self.checkScope(w);
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) return error.EmptyValue;
        const slot = self.args.object.getPtr(self.valueKey()).?;
        const prior = slot.*;
        slot.* = .{ .string = text };
        errdefer slot.* = prior;
        const gpa = w.engine.gpa;
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const value = try self.proposed(scratch.allocator(), w);
        if (eql(u8, value, self.after)) {
            slot.* = prior;
            return;
        }
        const saved = try gpa.dupe(u8, value);
        if (self.revised) gpa.free(self.after);
        self.after = saved;
        slot.* = .{ .string = saved };
        self.revised = true;
        self.failure = "";
        self.message = "";
        // 重做旧事务不能把新建议标为已应用。
        self.id = 0;
        self.status = .pending;
    }

    pub fn apply(self: *Item, w: *W) void {
        self.sync(w);
        if (!self.canApply(w)) return;
        self.commit(w, null);
    }

    // 已授权的调用也必须通过范围、原值和反编译校验。
    pub fn execute(self: *Item, w: *W, a: A, owner: u64, name: []const u8, args: []const u8, id: *u64) !void {
        if (self.working) {
            self.sync(w);
            return;
        }
        if (w.database != null or w.busy() or w.dialog != null or w.menu != null) return error.Busy;
        const params = try std.json.parseFromSliceLeaky(Value, a, args, .{});
        var obj: Value = .{ .object = .empty };
        try obj.object.put(a, "name", .{ .string = name });
        try obj.object.put(a, "arguments", params);
        self.* = .{ .owner = owner };
        try self.inspect(a, w, obj, null);
        if (self.isCode() and w.offline) return error.Offline;
        self.commit(w, id);
    }

    fn commit(self: *Item, w: *W, id: ?*u64) void {
        var tx = self.transaction(w) catch |err| {
            self.failure = reason(err);
            self.message = self.failure;
            return;
        };
        self.id = tx.fromChat(w, if (self.kind == .set_variable_type) self.before else "");
        if (id) |out| out.* = self.id;
        self.failure = "";
        self.message = "";
        w.error_message.clear();
        if (tx.needsSource()) {
            w.types.applyTransaction(w, tx, &.{});
            self.working = true;
            self.sequence = w.types.sequence;
        } else tx.commit(w);
        self.sync(w);
    }

    pub fn canUndo(self: *const Item, w: *W) bool {
        return self.status == .applied and !self.working and !busy(w) and w.inventory != null and
            !(self.isCode() and w.offline) and w.edits.past.chatIndex(self.id) == 0 and self.undoMatches(w);
    }

    fn undoMatches(self: *const Item, w: *W) bool {
        if (!self.isCode()) return eql(u8, self.after, self.annotation(w));
        w.edits.past.replay(false).check(w) catch return false;
        return true;
    }

    pub fn undo(self: *Item, w: *W) void {
        self.sync(w);
        if (!self.canUndo(w)) return;
        self.failure = "";
        @import("edit_history.zig").run(w, false);
        if (self.isCode()) {
            self.working = true;
            self.sequence = w.types.sequence;
        } else if (w.edits.past.chatIndex(self.id) != null) self.failure = stale;
        self.sync(w);
    }

    pub fn dismiss(self: *Item) void {
        if (self.working or self.status == .applied or self.draft != null) return;
        self.skipped = self.status;
        self.status = .dismissed;
    }

    pub fn restore(self: *Item, w: *W) void {
        if (self.status != .dismissed) return;
        self.status = self.skipped;
        self.sync(w);
    }

    // 回合可被移动或清空。后台只持有事务副本，结果从桌面历史取回。
    fn sync(self: *Item, w: *W) void {
        if (self.status == .invalid or self.status == .dismissed) return;
        if (self.working and self.sequence == w.types.sequence and w.types.batch != null) return;
        const index = w.edits.past.chatIndex(self.id);
        const reversed = index == null and w.edits.future.chatIndex(self.id) != null;
        if (self.working) {
            self.working = false;
            const undoing = self.status == .applied;
            if ((undoing and !reversed) or (!undoing and index == null and !reversed)) {
                self.failure = if (undoing) "撤销失败或已取消，原修改仍保留。" else "验证失败或已取消，未应用修改。";
                if (!undoing) self.id = 0;
            }
        }
        self.message = self.failure;
        if (index) |i| {
            if (self.draft != null) self.cancelEdit();
            self.status = .applied;
            if (i != 0) self.message = later else if (!self.undoMatches(w)) self.message = stale else if (self.isCode() and w.offline) self.message = offline;
            return;
        }
        if (reversed) {
            self.status = .undone;
            self.failure = "";
            self.message = "";
        } else if (self.id != 0 and self.status != .undone) {
            self.status = .conflict;
            self.message = expired;
            return;
        } else self.id = 0;
        if (!self.unchanged(w)) {
            self.status = .conflict;
            self.message = stale;
        } else {
            if (self.status == .conflict) self.status = .pending;
            if (self.isCode() and w.offline) self.message = offline;
        }
    }
};

const Block = struct { start: usize, end: usize, json: []const u8 };

// 跳过普通代码块中的示例。只接收一个独占行、完整闭合的专用围栏。
fn block(text: []const u8) !?Block {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var found: ?Block = null;
    while (lines.index) |start| {
        const line = std.mem.trim(u8, lines.next().?, " \t\r");
        const fence = answer.Fence.open(line) orelse continue;
        const dedicated = eql(u8, line, "```kunaui");
        const body = lines.index orelse text.len;
        while (lines.index) |stop| {
            const close = std.mem.trim(u8, lines.next().?, " \t\r");
            if (!std.mem.startsWith(u8, close, fence.marker)) continue;
            if (std.mem.trimStart(u8, close, fence.marker[0..1]).len != 0) continue;
            if (dedicated) {
                if (found != null or !eql(u8, close, "```")) return error.InvalidFence;
                found = .{ .start = start, .end = lines.index orelse text.len, .json = text[body..stop] };
            }
            break;
        } else if (dedicated) return error.InvalidFence;
    }
    return found;
}

pub const Review = struct {
    items: []Item = &.{},
    message: []const u8 = "",
    serial: u64 = 0,
    start: usize = 0,
    end: usize = 0,
    memory: std.heap.ArenaAllocator.State = .init,

    threadlocal var next_serial: u64 = 0;

    pub fn deinit(self: *Review, a: A) void {
        for (self.items) |*item| {
            item.cancelEdit();
            if (item.revised) a.free(item.after);
        }
        self.memory.promote(a).deinit();
        self.* = .{};
    }

    pub fn editing(self: *const Review, c: *ui.Context) bool {
        if (c.focus == 0) return false;
        for (self.items) |*item| {
            if (item.draft) |*draft| if (c.focus == draft.last_id) return true;
        }
        return false;
    }

    pub fn parse(self: *Review, w: *W, owner: u64, text: []const u8) void {
        self.parseBounded(w, owner, null, text);
    }

    pub fn parseTargets(self: *Review, w: *W, seen: []const u64, text: []const u8) void {
        self.parseBounded(w, 0, seen, text);
    }

    fn parseBounded(self: *Review, w: *W, owner: u64, allowed: ?[]const u64, text: []const u8) void {
        const gpa = w.engine.gpa;
        self.deinit(gpa);
        const found = (block(text) catch {
            self.message = "建议需要一个完整的 kunaui 代码块。";
            return;
        }) orelse return;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer {
            if (self.items.len == 0) arena.deinit() else self.memory = arena.state;
        }
        const a = arena.allocator();
        const raw = std.json.parseFromSliceLeaky(Value, a, found.json, .{}) catch {
            self.message = "建议 JSON 无效，未应用任何修改。";
            return;
        };
        if (raw != .array or raw.array.items.len == 0 or raw.array.items.len > 12) {
            self.message = "建议必须是包含 1 至 12 项的数组。";
            return;
        }
        self.items = a.alloc(Item, raw.array.items.len) catch {
            self.message = reason(error.OutOfMemory);
            return;
        };
        next_serial += 1;
        self.serial = next_serial;
        self.start = found.start;
        self.end = found.end;
        for (self.items, raw.array.items) |*item, row| {
            item.* = .{ .owner = owner };
            item.inspect(a, w, row, allowed) catch |err| {
                item.message = reason(err);
            };
        }
    }

    pub fn sync(self: *Review, w: *W) void {
        for (self.items) |*item| item.sync(w);
    }
};
