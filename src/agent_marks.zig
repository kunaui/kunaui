const std = @import("std");
const ui = @import("nanoui").ui;
const v = @import("style.zig");
const W = @import("workspace.zig").Workspace;
const Page = @import("kuna.zig").Snapshot;
const history = @import("mcp_history.zig");
const eq = std.mem.eql;

const Kind = enum {
    alias,
    comment,
    name,
    type,

    fn label(kind: Kind) []const u8 {
        return switch (kind) {
            .alias => "函数名称",
            .comment => "地址注释",
            .name => "变量名称",
            .type => "变量类型",
        };
    }
};

pub const Mark = struct {
    round: u64,
    kind: Kind,
    address: u64,
    count: usize = 1,

    pub fn draw(mark: Mark, w: *W, c: *ui.Context, bar: anytype, height: f32, debug: bool, focus: []const u8) void {
        const s = &w.chat;
        const enabled = w.dialog == null and w.menu == null and w.database == null and !w.mcp.editing() and
            w.listing.comment.target == null and w.arm_edit.line.target == null and !s.target_editor.visible and
            !s.rewinding and !s.confirm_rewind and !(s.archive.visible and s.archive.confirm) and s.archive.pending == null;
        const label = c.print("AI 已修改 · {s} · 0x{x}", .{ mark.kind.label(), mark.address });
        const more = if (mark.count > 1) c.print(" 等 {d} 项", .{mark.count}) else "";
        const action = if (enabled) "\n点击查看修改记录" else "";
        const live = if (focus.len > 0) c.print("\n{s}", .{focus}) else "";
        _ = bar.tooltip(c.print("{s}{s}{s}{s}", .{ label, more, live, action }), .{});
        if (enabled) {
            _ = bar.control();
            c.addA11y(bar.index, .button, label, "查看修改记录", false, true);
            if (bar.clicked() and !c.input.shift and !w.listing.released_drag) {
                if (!s.visible) s.toggle(c);
                s.queue.visible = false;
                s.archive.open(w);
                s.archive.selected = mark.round;
                c.focusId(0);
                c.changed = true;
            }
        }
        // 复用原列，中段标出修改，两端保留断点、PC 和定位色。
        const h = height * (if (debug or focus.len > 0) @as(f32, 0.4) else @as(f32, 0.72));
        ui.div(c).absolute().offset(0, (height - h) / 2).size(3, h).rounded(1).bg(if (enabled and bar.hovered()) v.ink else v.mint).end();
        if (debug and focus.len > 0) ui.div(c).absolute().offset(0, height - 3).size(3, 3).bg(v.purple).end();
    }
};

// 逐项核对编辑前缀。后续修改其他变量不影响本项，同名重新出现不能冒领旧标记。
fn resolve(page: *const Page, code: history.Code) ?usize {
    const after = code.edits.after;
    const current = page.request.edits;
    if (current.len < after.len or !history.sameEdits(current[0..after.len], after)) return null;
    const edit = after[after.len - 1];
    const typed = edit.kind == .type;
    var name = if (typed) edit.target else edit.value;
    for (current[after.len..]) |later| {
        switch (later.kind) {
            .prototype => if (edit.parameter) return null,
            .split, .merge => if (eq(u8, later.target, name) or eq(u8, later.value, name)) return null,
            .name, .local_name => {
                if (eq(u8, later.value, name)) return null;
                if (!eq(u8, later.target, name)) continue;
                if (!typed or edit.parameter != later.parameter) return null;
                name = later.value;
            },
            .type => if (typed and eq(u8, later.target, name)) return null,
        }
    }
    const token = @import("mcp_source.zig").local(page, name) catch return null;
    if (token.is("parameter") != edit.parameter) return null;
    const id = page.index.localId(token).?;
    if (typed) {
        const actual = @import("argument_scan.zig").declared(page, id) orelse page.index.locals[id].type_name;
        if (!@import("recover_proto.zig").sameType(actual, edit.value)) return null;
    }
    return id;
}

const Row = struct {
    page: *const Page,
    i: usize,
    paired: bool,

    fn annotation(row: Row, w: *const W, entry: anytype, round: u64) ?Mark {
        const change = entry.annotations[0];
        const n = change.after;
        if (n.data or n.owner != row.page.request.address) return null;
        const alias = !eq(u8, change.before.alias, n.alias);
        if (row.page.request.kind == .assembly) {
            const ins = row.page.instructions;
            if (ins[row.i].address != n.address and !(row.paired and ins[row.i + 1].address == n.address)) return null;
        } else if (alias) {
            if (row.i != 0) return null;
        } else if (!row.page.sourceRelated(row.i, n.address) and !(row.i == 0 and n.address == n.owner and row.page.sourceLine(n.address) == null)) return null;
        const now = w.book.at(n.address);
        if (now.data or now.owner != n.owner) return null;
        if (alias and !eq(u8, now.alias, n.alias)) return null;
        if (!alias and !eq(u8, now.comment, n.comment)) return null;
        // 手动改回相同文字时，归属仍由最后一次写入该字段的步骤决定。
        const past = &w.edits.past;
        var i = past.len;
        while (i > 0) {
            i -= 1;
            const step = past.entries[i];
            if (step == entry) break;
            for (step.annotations) |later| {
                if (later.after.address != n.address) continue;
                if (alias and !eq(u8, later.before.alias, later.after.alias)) return null;
                if (!alias and !eq(u8, later.before.comment, later.after.comment)) return null;
            }
        }
        return .{ .round = round, .kind = if (alias) .alias else .comment, .address = n.address };
    }

    fn variable(row: Row, w: *const W, entry: anytype, round: u64) ?Mark {
        const code = entry.functions[0];
        if (code.address != row.page.request.address) return null;
        const asm_view = row.page.request.kind == .assembly;
        const page = if (asm_view) w.pages.get(.{ .kind = .pseudocode, .address = code.address }) orelse return null else row.page;
        if (entry.local_generation != page.generation) {
            entry.local_id = resolve(page, code);
            entry.local_generation = page.generation;
        }
        const id = entry.local_id orelse return null;
        const local = page.index.locals[id];
        if (asm_view) {
            const ins = row.page.instructions;
            const marks = @import("variables.zig").marks;
            if (!marks(local, ins[row.i].address) and !(row.paired and marks(local, ins[row.i + 1].address))) return null;
        } else if (local.line < row.i or local.line > row.i + page.folds.hidden(row.i)) {
            for (page.index.row(row.i)) |token| {
                if (page.index.localId(token) == id) break;
            } else return null;
        }
        const edits = code.edits.after;
        return .{ .round = round, .kind = if (edits[edits.len - 1].kind == .type) .type else .name, .address = code.address };
    }
};

pub fn find(w: *const W, page: *const Page, i: usize, paired: bool) ?Mark {
    const archive = &w.edits.agent;
    if (archive.len == 0 or (page.request.kind != .assembly and page.request.kind != .pseudocode)) return null;
    const row = Row{ .page = page, .i = i, .paired = paired };
    var result: ?Mark = null;
    var latest: u64 = 0;
    for (archive.rounds[0..archive.len]) |*round| {
        for (round.journal.entries.items) |entry| {
            if (entry.undone) continue;
            const hit = if (entry.annotations.len > 0) row.annotation(w, entry, round.id) else row.variable(w, entry, round.id);
            var mark = hit orelse continue;
            if (result) |*previous| {
                previous.count += 1;
                if (entry.chat_id < latest) continue;
                mark.count = previous.count;
            }
            latest = entry.chat_id;
            result = mark;
        }
    }
    return result;
}
