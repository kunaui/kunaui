const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const chat = @import("chat.zig");
const shared = @import("mcp_selection.zig");
const v = @import("style.zig");
const C = ui.Context;
const tasks = @import("chat_queue.zig");

pub fn badge(w: *W, c: *C) void {
    const s = &w.chat;
    const tip = w.keys.tip(c, "AI 对话", .chat);
    ui.key(c, "chat-toggle");
    const tag = ui.div(c).row().itemsCenter().px(10).gap(5).h(30).rounded(8).bg(if (s.visible) v.selected else v.elevated).hover(v.hover).control().tooltip(tip, .{});
    defer tag.end();
    c.addA11y(tag.index, .button, "AI 对话", tip, s.visible, true);
    if (s.job != null) ui.div(c).size(6, 6).roundedFull().bg(v.mint).end();
    ui.text(c, "AI", .{ .size = 14, .weight = .bold, .color = if (s.visible) v.accent else v.purple });
    if (tag.clicked() and w.database == null) s.toggle(c);
}

pub fn workspace(w: *W, c: *C, comptime draw: anytype) void {
    const s = &w.chat;
    if (!s.visible) return draw(w, c);
    if (!s.initialized) s.configure(w.engine.io);
    const width = s.codeWidth(c.size.w);
    const narrow = width == c.size.w;
    ui.key(c, "chat-layout");
    const row = ui.div(c).row().wFull().grow().clip();
    defer row.end();
    if (!narrow) {
        const main = ui.div(c).column().w(width).hFull().clip();
        draw(w, c);
        main.end();
        ui.div(c).w(1).hFull().bg(v.border).end();
    }
    ui.key(c, "assistant");
    const panel = ui.div(c).column().hFull().grow().bg(v.panel).clip();
    defer panel.end();
    header(w, c);
    v.rule(c);
    if (s.confirm_rewind or s.rewinding) {
        const bar = ui.div(c).column().wFull().p(12).gap(8).bg(v.elevated);
        defer bar.end();
        if (s.rewinding) return hint(c, "正在验证回退…", v.muted);
        const turn = &s.turns[s.count - 1];
        const n = turn.journal.count();
        hint(c, if (n == 0) "移除最后一轮问答，返回上一轮？" else c.print("返回上一轮并回滚 {d} 项修改？其他编辑会保留。", .{n}), v.ink);
        const summary = ui.div(c).column().wFull().maxH(@max(60, c.size.h - 385)).px(10).py(8).rounded(8).bg(v.bg).scrollY().gap(6);
        hint(c, turn.prompt, v.muted);
        if (turn.trace) |trace| for (trace.steps[0..trace.count]) |step| {
            if (step.change.len == 0 or !turn.journal.applied(step.transaction)) continue;
            v.text(c, step.label, 12, v.gold);
            hint(c, @import("chat_answer.zig").safeText(c, step.change) catch "无法显示更改", v.ink);
        };
        for (turn.review.items) |item| if (turn.journal.applied(item.id)) {
            v.text(c, item.title, 12, v.gold);
            hint(c, c.print("{s} → {s}", .{ item.before, item.after }), v.ink);
        };
        summary.end();
        const buttons = ui.div(c).row().itemsCenter().wFull().gap(6);
        defer buttons.end();
        if (v.button(c, "", "取消", "", false)) s.confirm_rewind = false;
        if (v.button(c, "", if (n > 0) "回滚并返回" else "确认返回", "", true)) s.rewind(w);
        return;
    }
    if (s.target_editor.visible) return s.target_editor.view(w, c);
    tasks.progress(w, c);
    if (s.queue.visible) return tasks.view(w, c);
    const records = @import("agent_history_ui.zig");
    records.access(w, c);
    if (s.archive.visible) return records.view(w, c);
    if (s.route.invalid or s.route.blocked) {
        const warning = ui.div(c).column().grow().wFull().px(14).py(14).gap(12).scrollY();
        defer warning.end();
        if (s.route.invalid) return hint(c, "无法读取 Magpie 的模型配置。请在 Magpie 中重新选择 Kunaui 的模型或断开连接。", v.gold);
        hint(c, "Magpie 已切换模型或断开连接。旧对话不会发送到新服务，清空会话后可继续提问。", v.gold);
        if (v.button(c, "", "清空并开始新对话", "", false)) {
            s.clear(w.engine.gpa);
            if (s.settings) s.model.focus() else s.draft.focus();
            c.changed = true;
            return;
        }
        conversation(w, c);
        return;
    }
    if (s.settings) return settings(w, c);
    conversation(w, c);
    compose(w, c);
}

fn header(w: *W, c: *C) void {
    const s = &w.chat;
    const h = ui.div(c).row().wFull().h(45).px(10).gap(6).itemsCenter();
    defer h.end();
    ui.text(c, "AI 对话", .{ .size = 15, .weight = .semibold, .color = v.ink });
    const model = ui.div(c).row().w(0).grow().itemsCenter().gap(3).h(30).px(5).rounded(6).hover(v.hover).control().clip().tooltip("模型与服务地址", .{});
    ui.icon(c, "chevron.down", .{ .size = 10, .color = v.faint });
    v.text(c, if (s.settings) "连接设置" else if (s.route.active) c.print("Magpie · {s}", .{s.modelName()}) else s.modelName(), 12, if (s.route.active) v.mint else v.muted);
    if (model.clicked() and s.job == null) {
        s.queue.visible = false;
        s.target_editor.visible = false;
        s.archive.visible = false;
        s.settings = !s.settings or !s.ready();
        s.write_owner = null;
        c.focusId(0);
        if (!s.settings) s.draft.focus();
    }
    model.end();
    if (s.queue.len > 0 and !s.settings and !s.target_editor.visible and !s.archive.visible and !s.confirm_rewind and !s.rewinding) {
        if (v.button(c, "", c.print("{s} {d}", .{ if (s.queue.notice != null) "已暂停" else "队列", s.queue.len }), "", s.queue.visible)) {
            s.queue.visible = !s.queue.visible;
            c.focusId(0);
        }
    }
    if (s.count > 0 and !s.queue.visible and !s.settings and !s.archive.visible and !s.target_editor.visible and !s.confirm_rewind and !s.rewinding and !@import("chat_review.zig").busy(w)) {
        if (v.action(c, "", "上一轮", "", false, true)) s.confirm_rewind = true;
    }
    if (v.tool(c, "plus", "清空对话和等待队列，保留已应用的修改", !@import("chat_review.zig").busy(w) and !s.rewinding and (s.count > 0 or s.queue.len > 0))) {
        s.clear(w.engine.gpa);
        if (!s.settings) s.draft.focus();
    }
    if (v.tool(c, "xmark", w.keys.tip(c, "关闭 AI 对话", .chat), true)) s.toggle(c);
}

fn hint(c: *C, msg: []const u8, color: ui.Color) void {
    ui.text(c, msg, .{ .size = 13, .line_height = 20, .wrap = true, .color = color });
}

fn settings(w: *W, c: *C) void {
    const s = &w.chat;
    const area = ui.div(c).column().wFull().grow().scrollY().px(15).py(18).gap(12);
    defer area.end();
    if (s.route.active) {
        ui.text(c, "由 Magpie 管理", .{ .size = 19, .weight = .semibold, .color = v.ink });
        hint(c, s.modelName(), v.mint);
        hint(c, protocol(s), v.muted);
        hint(c, "在 Magpie 的 Agents 页面选择 Kunaui，可更换模型或断开连接。断开后恢复手动配置。", v.muted);
        thinkingSettings(s, c, w.engine.io);
        if (v.button(c, "", "返回对话", "", true)) {
            s.settings = false;
            s.draft.focus();
        }
        return;
    }
    ui.text(c, "连接模型", .{ .size = 19, .weight = .semibold, .color = v.ink });
    hint(c, "可由 Magpie 管理，或填写以 /responses 或 /chat/completions 结尾的接口地址。", v.muted);
    v.text(c, "服务地址", 13, v.ink);
    if (s.count == 0) {
        _ = ui.textField(c, &s.url, .{ .width = .fill, .size = 13, .placeholder = "https://…/v1/chat/completions" });
    } else {
        hint(c, s.url.text(), v.muted);
        hint(c, "切换服务前，请先点右上角加号清空会话。", v.gold);
    }
    v.text(c, protocol(s), 12, v.accent);
    v.text(c, "模型名称", 13, v.ink);
    const input = ui.textField(c, &s.model, .{ .width = .fill, .size = 14, .placeholder = "填写服务中可用的模型名" });
    if (!@import("chat_transport.zig").validEndpoint(chat.trim(s.url.text()))) {
        hint(c, "请填写完整接口地址，不要包含密码、参数或片段。", v.red);
    } else if (s.authenticated()) {
        hint(c, "已配置密钥，仅发送给指定的服务。", v.mint);
    } else {
        hint(c, "当前不发送密钥。如需鉴权，请在启动前设置 KUNA_CHAT_URL 和 KUNA_CHAT_API_KEY。", v.muted);
    }
    thinkingSettings(s, c, w.engine.io);
    hint(c, "发送时附上最近的对话。Agent 可按需查询项目，聊天记录仅保留在当前项目窗口中。", v.muted);
    if (s.ready() and (v.button(c, "", "开始对话", "", true) or input.submitted)) {
        s.settings = false;
        s.draft.focus();
        c.changed = true;
    }
}

fn protocol(s: *const chat.State) []const u8 {
    return if (@import("chat_transport.zig").isResponses(s.endpoint())) "Responses" else "Chat Completions";
}

fn thinkingSettings(s: *chat.State, c: *C, io: std.Io) void {
    var changed = false;
    v.rule(c);
    v.text(c, "思考模式", 13, v.ink);
    hint(c, "开启后发送 reasoning_effort，Responses 接口会转换为 reasoning.effort。", v.muted);
    const mode = ui.div(c).row().wFull().h(31).gap(5);
    if (v.segment(c, "关闭", !s.thinking_enabled)) {
        s.thinking_enabled = false;
        changed = true;
    }
    if (v.segment(c, "开启", s.thinking_enabled)) {
        s.thinking_enabled = true;
        changed = true;
    }
    mode.end();
    const level = ui.div(c).row().wFull().h(31).gap(5);
    v.text(c, "强度", 12, v.muted);
    if (v.segment(c, "低", s.thinking_level == 0)) {
        s.thinking_level = 0;
        changed = true;
    }
    if (v.segment(c, "中", s.thinking_level == 1)) {
        s.thinking_level = 1;
        changed = true;
    }
    if (v.segment(c, "高", s.thinking_level >= 2)) {
        s.thinking_level = 2;
        changed = true;
    }
    level.end();
    if (changed) {
        s.saveThinking(io);
        c.changed = true;
    }
}

fn suggestion(s: *chat.State, c: *C, title: []const u8, prompt: []const u8) void {
    ui.key(c, title);
    const button = ui.div(c).row().itemsCenter().wFull().h(40).px(12).rounded(9).bg(v.bg).hover(v.hover).control();
    defer button.end();
    v.text(c, title, 13, v.ink);
    v.space(c);
    ui.icon(c, "chevron.right", .{ .size = 12, .color = v.faint });
    if (button.clicked()) {
        s.draft.set(prompt);
        s.draft.focus();
    }
}

fn conversation(w: *W, c: *C) void {
    const s = &w.chat;
    ui.key(c, "chat-history");
    const history = ui.div(c).column().wFull().grow().scrollY().px(14).py(16).gap(10);
    defer history.end();
    if (s.count == 0) {
        if (s.targets.len > 0) {
            ui.text(c, "一起分析所选函数", .{ .size = 19, .weight = .semibold, .color = v.ink });
            hint(c, "Agent 只能查询范围内的函数。建议会显示在回答下方，等待你确认。", v.muted);
            suggestion(s, c, "比较函数", "逐个读取所选函数，比较参数、返回值和主要分支，给出对应地址。 ");
            suggestion(s, c, "分析调用关系", "读取每个目标的伪代码和交叉引用，说明调用关系，区分已确认和推测的连接。 ");
            suggestion(s, c, "生成修改建议", "逐个读取所选函数，根据证据为各函数提出命名和注释建议，供我逐项审查。 ");
            return;
        }
        if (s.agent_mode) {
            ui.text(c, "从哪里开始分析？", .{ .size = 19, .weight = .semibold, .color = v.ink });
            hint(c, "Agent 可查找函数和字符串，读取伪代码、反汇编、变量和交叉引用。每次提问最多查询 12 次。", v.muted);
            suggestion(s, c, "梳理当前函数", "请读取当前函数的伪代码和变量，结合反汇编解释各分支，标出关键地址。 ");
            suggestion(s, c, "查找调用位置", "请查询当前函数入口的交叉引用，结合调用处的代码说明它的用途。 ");
            if (s.write_owner != null) {
                suggestion(s, c, "为当前函数添加注释", "请读取当前函数，核实用途后为函数入口写入简短中文注释。");
            } else suggestion(s, c, "生成修改建议", "请先读取当前函数的伪代码和变量，再给出有证据的改名和注释建议，供我逐项审查。");
            return;
        }
        ui.text(c, "想了解哪段代码？", .{ .size = 19, .weight = .semibold, .color = v.ink });
        hint(c, "按需附加选区或当前函数。点击下面的问题可填入草稿。", v.muted);
        suggestion(s, c, "解释这段代码", "请解释这段代码的输入、输出和关键分支，并标出对应的代码位置。");
        suggestion(s, c, "梳理数据流", "请沿着数据流说明各个值的来源、用途和最后一次使用位置。");
        suggestion(s, c, "建议变量名", "请给出更清晰的变量名，并说明判断依据和不确定之处。");
        suggestion(s, c, "生成修改建议", review_question);
        return;
    }
    // 按本次排版的高度跟随底部，向上翻阅时保留当前位置。
    c.node(history.index).style.follow_end = true;
    if (s.reveal != 0) {
        ui.scrollToEnd(c, history.id());
        s.reveal -= 1;
        c.changed = true;
    }
    for (s.turns[0..s.count], 0..) |*t, i| {
        ui.keyInt(c, i);
        const item = ui.div(c).column().wFull().gap(6);
        defer item.end();
        const prompt = ui.div(c).column().wFull().px(12).py(10).gap(5).rounded(11).bg(v.selected);
        if (t.task_id) |id| v.text(c, c.print("队列任务 #{d}", .{id}), 12, v.accent);
        if (t.context) |ctx| v.text(c, ctx.label(c), 12, v.accent);
        if (t.trace) |trace| if (trace.targets.len > 0) {
            const scope = ui.div(c).row().itemsCenter().wFull().gap(5);
            v.text(c, c.print("已读取 {d} / {d} 个函数", .{ trace.seen.len, trace.targets.len }), 12, v.accent);
            v.space(c);
            if (s.job == null and v.button(c, "", "复用范围", "", false)) {
                s.target_editor.open(w, c, false);
                s.target_editor.staged = trace.targets;
            }
            scope.end();
            if (trace.targets.sites) |sites| for (sites[0 .. trace.targets.len - 1], 0..) |site, j| {
                hint(c, c.print("0x{x} @ 0x{x} → 0x{x}", .{ trace.targets.entries[j], site, trace.targets.entries[j + 1] }), v.muted);
            };
            for (trace.targets.addresses()) |addr| if (!trace.seen.contains(addr)) {
                v.mono(c, c.print("0x{x} · 未读取代码或变量", .{addr}), 12, v.gold);
            };
        };
        ui.text(c, t.prompt, .{ .size = 14, .line_height = 21, .color = v.ink, .wrap = true });
        prompt.end();
        const title = ui.div(c).row().wFull().h(30).itemsCenter().gap(6);
        const busy = i + 1 == s.count and s.job != null;
        const reading = busy and s.run != null and s.run.?.pending.len != 0;
        v.text(c, if (!busy) (if (t.trace != null) "Agent" else "AI") else if (s.stopping) "正在停止…" else if (reading) "正在查询项目…" else if (t.len == 0) "等待模型回复…" else "正在生成…", 13, v.purple);
        v.space(c);
        if (t.len > 0 and v.tool(c, "doc.on.doc", "复制完整回答", true)) {
            if (@import("chat_answer.zig").safeText(c, t.answer())) |text| c.clipboard.write(c.clipboard.ctx, text) else |_| s.problem = "无法复制回答。";
        }
        title.end();
        if (t.trace) |trace| if (trace.count > 0) evidence(w, c, trace, &t.journal);
        const answer = @import("chat_answer.zig");
        const batch = &t.review;
        const cards = for (batch.items) |proposal| {
            if (proposal.status != .invalid) break true;
        } else false;
        if (cards) {
            const leading = chat.trim(t.answer()[0..batch.start]);
            const trailing = chat.trim(t.answer()[batch.end..]);
            if (leading.len > 0) answer.view(c, leading);
            if (trailing.len > 0) answer.view(c, trailing);
        } else if (t.len != 0) answer.view(c, t.answer());
        @import("chat_review_ui.zig").view(w, c, batch);
        if (t.problem) |problem| {
            hint(c, problem, v.gold);
            if (i + 1 == s.count and s.draft.text().len == 0 and s.context == null and s.targets.len == 0 and v.button(c, "arrow.clockwise", "恢复到草稿", "", false)) {
                if (t.trace) |trace| {
                    s.agent_mode = true;
                    s.write_owner = null;
                    s.targets = trace.targets;
                }
                s.draft.set(t.prompt);
                s.draft.focus();
                if (t.context) |ctx| {
                    s.context = ctx;
                    s.turns[i].context = null;
                }
            }
        }
    }
}

fn evidence(w: *W, c: *C, trace: *@import("chat_agent.zig").Trace, journal: *const @import("mcp_history.zig").Journal) void {
    const box = ui.div(c).column().wFull().rounded(10).bg(v.bg).p(5);
    defer box.end();
    const head = ui.div(c).row().wFull().h(28).px(7).gap(6).itemsCenter().rounded(6).hover(v.hover).control();
    ui.icon(c, if (trace.expanded) "chevron.down" else "chevron.right", .{ .size = 11, .color = v.muted });
    v.text(c, c.print("{s} · {d}", .{ if (trace.writable) "查询与修改" else "只读查询", trace.count }), 12, v.muted);
    v.space(c);
    if (v.button(c, "scope", "证据面板", "", trace.count != 0)) {
        w.evidence.ingestTrace(w.engine.gpa, trace) catch {};
        w.openDialog(.evidence);
    }
    if (head.clicked()) trace.expanded = !trace.expanded;
    head.end();
    if (!trace.expanded) return;
    for (trace.steps[0..trace.count], 0..) |step, index| {
        ui.keyInt(c, index);
        const jump = step.kind != null and step.address != null and step.count != null and !w.busy() and w.database == null;
        const row = ui.div(c).row().wFull().h(30).itemsCenter().px(7).gap(6).rounded(6);
        if (jump) _ = row.hover(v.hover).control().tooltip("定位到查询地址", .{});
        ui.div(c).size(6, 6).roundedFull().bg(if (step.failure != null) v.gold else if (step.count != null) v.mint else v.purple).end();
        v.text(c, step.label, 13, v.ink);
        const info = ui.div(c).row().w(0).grow().clip();
        if (step.address) |addr| {
            v.mono(c, c.print("0x{x}", .{addr}), 12, if (jump) v.accent else v.muted);
        } else ui.text(c, step.query, .{ .size = 12, .color = v.muted, .truncate = .ellipsis });
        info.end();
        if (step.failure) |problem| {
            v.text(c, problem, 12, v.gold);
        } else if (step.change.len > 0) {
            v.text(c, if (journal.applied(step.transaction)) "已写入" else "已撤销", 12, v.mint);
        } else if (step.count) |count| {
            v.text(c, c.print("{d} 条{s}", .{ count, if (step.more) " · 部分" else "" }), 12, v.muted);
        } else v.text(c, "查询中…", 12, v.purple);
        if (jump) {
            ui.icon(c, "chevron.right", .{ .size = 10, .color = v.faint });
            if (row.clicked()) {
                w.openAt(step.address.?, step.kind.?);
                if (w.chat.codeWidth(c.size.w) == c.size.w) w.chat.toggle(c);
            }
        }
        row.end();
        if (step.change.len > 0) {
            const detail = ui.div(c).column().wFull().px(10).py(4);
            hint(c, @import("chat_answer.zig").safeText(c, step.change) catch "无法显示更改", v.muted);
            detail.end();
        }
    }
}

const review_question = "请为附件提出函数改名、局部变量类型和注释修改建议，给出依据和可逐项审查的 kunaui 建议。";

fn thinkingControl(w: *W, c: *C) void {
    const s = &w.chat;
    const label = if (!s.thinking_enabled) "思考" else switch (@min(s.thinking_level, 2)) {
        0 => "思考·低",
        1 => "思考·中",
        else => "思考·高",
    };
    const control = ui.div(c).row().itemsCenter().h(24).px(5).gap(3).rounded(6).bg(if (s.thinking_enabled) v.selected else v.elevated).hover(v.hover).control().tooltip("点击切换思考强度，详细设置可在连接设置中调整", .{});
    ui.icon(c, "sparkles", .{ .size = 10, .color = if (s.thinking_enabled) v.accent else v.muted });
    v.text(c, label, 11, if (s.thinking_enabled) v.accent else v.muted);
    if (control.clicked() and s.job == null) {
        if (!s.thinking_enabled) {
            s.thinking_enabled = true;
            s.thinking_level = 1;
        } else if (s.thinking_level < 2) {
            s.thinking_level += 1;
        } else s.thinking_enabled = false;
        s.saveThinking(w.engine.io);
        c.changed = true;
    }
    control.end();
}

fn contextLabel(c: *C, tokens: usize) []const u8 {
    if (tokens >= 1000) return c.print("上下文 {d}.{d}k", .{ tokens / 1000, (tokens % 1000) / 100 });
    return c.print("上下文 {d}", .{tokens});
}

fn compose(w: *W, c: *C) void {
    const s = &w.chat;
    const bottom = ui.div(c).column().wFull().px(12).py(10).gap(7);
    defer bottom.end();
    if (s.problem) |msg| hint(c, msg, v.red);
    const grouped = s.targets.len > 0;
    if (s.agent_mode and !grouped) {
        const owner = s.target(w);
        const active = if (s.run) |run| (if (run.trace.writable) run.trace.owner else null) else s.write_owner;
        if (active) |addr| {
            hint(c, c.print("本轮可改 0x{x} 的名称、注释和变量。{s}", .{ addr, if (w.database_path.text().len > 0) "结束后保存当前库。" else "按 Ctrl+S 保存新库。" }), v.gold);
        } else hint(c, "只读 · 当前项目的查询结果会发送给所选模型。", v.muted);
        if (s.job == null) {
            const options = ui.div(c).row().wFull().itemsCenter().gap(5);
            if (v.action(c, "", "分析范围", "", false, true)) s.target_editor.open(w, c, false);
            if (owner != null and v.action(c, "", if (active == null) "允许本轮写入" else "改为只读", "", active != null, true)) {
                s.write_owner = if (active == null) owner else null;
                s.draft.focus();
            }
            options.end();
        }
    }
    const attachments = ui.div(c).row().wFull().itemsCenter().gap(6);
    if (grouped) {
        if (v.button(c, "", c.print("{s} · {d} 个函数", .{ if (s.targets.sites == null) "分析范围" else "调用链", s.targets.len }), "", false)) s.target_editor.open(w, c, false);
        v.text(c, "只读", 12, v.mint);
        v.space(c);
        if (v.tool(c, "xmark", "移除分析范围", true)) s.targets = .{};
    } else if (s.context) |ctx| {
        const toggle = ui.div(c).row().grow().h(30).px(6).gap(6).itemsCenter().rounded(7).bg(v.selected).hover(v.hover).control();
        ui.icon(c, if (s.preview) "chevron.down" else "chevron.right", .{ .size = 11, .color = v.accent });
        v.text(c, ctx.label(c), 12, v.accent);
        if (toggle.clicked()) s.preview = !s.preview;
        toggle.end();
        if (s.count > 0 and s.draft.text().len == 0 and v.button(c, "", "生成建议", "", false)) {
            s.draft.set(review_question);
            s.draft.focus();
        }
        if (v.tool(c, "xmark", "移除附件", true)) s.detach(w.engine.gpa);
    } else {
        const code = (w.current.kind == .assembly or w.current.kind == .pseudocode) and w.page() != null;
        if (code) {
            v.text(c, "附加", 12, v.muted);
            if (shared.selectedPage(w) != null and v.button(c, "", "选区", "", false)) s.attach(w, c, false);
            if (v.button(c, "", "当前函数", "", false)) s.attach(w, c, true);
        } else v.text(c, "在反汇编或伪代码中可附加代码", 12, v.muted);
    }
    attachments.end();
    if (s.preview) if (s.context) |ctx| {
        const box = ui.div(c).column().wFull().maxH(108).scrollY().px(8).py(5).rounded(6).bg(v.bg);
        ui.text(c, ctx.text, .{ .mono = true, .size = 12, .line_height = 18, .color = v.ink, .wrap = true });
        box.end();
    };
    const box = ui.div(c).column().wFull().px(10).py(8).gap(8).rounded(12).bg(v.bg).border(if (s.editing(c)) v.accent else v.border);
    defer box.end();
    const input = ui.textField(c, &s.draft, .{ .width = .fill, .bare = true, .size = 14, .multiline = true, .max_lines = 4, .placeholder = "输入问题…" });
    const foot = ui.div(c).row().wFull().itemsCenter().gap(5);
    defer foot.end();
    thinkingControl(w, c);
    const mode = ui.div(c).row().itemsCenter().h(28).gap(5).px(8).rounded(7).bg(if (s.agent_mode) v.selected else v.elevated).hover(v.hover).control().tooltip("允许模型按需查询当前项目，只读结果将发送到上方模型", .{});
    c.addA11y(mode.index, .button, "Agent", "只读查询项目", s.agent_mode, s.job == null);
    if (s.agent_mode) ui.icon(c, "checkmark", .{ .size = 11, .color = v.accent });
    v.text(c, "Agent", 13, if (s.agent_mode) v.accent else v.muted);
    if (s.job == null and mode.clicked()) {
        s.agent_mode = !s.agent_mode;
        s.write_owner = null;
        s.targets = .{};
        s.draft.focus();
    }
    mode.end();
    v.text(c, contextLabel(c, s.contextEstimate()), 11, v.faint);
    const service = ui.div(c).row().w(0).grow().h(28).itemsCenter().clip().control().tooltip(if (s.route.active) s.modelName() else s.url.text(), .{});
    if (s.route.active) {
        v.text(c, "Magpie", 12, v.mint);
    } else if (std.Uri.parse(s.endpoint())) |uri| {
        if (uri.host) |host| v.text(c, host.toRawMaybeAlloc(c.alloc()) catch "", 12, v.faint);
    } else |_| v.text(c, "连接设置", 12, v.gold);
    if (service.clicked() and s.job == null) {
        s.write_owner = null;
        s.settings = true;
    }
    service.end();
    if (s.agent_mode and s.context == null and s.write_owner == null and chat.trim(s.draft.text()).len != 0 and v.button(c, "", "排队", "", false)) s.queue.enqueue(w);
    if (s.job != null) {
        if (v.discardButton(c, if (s.stopping) "停止中" else "停止生成")) s.stop();
    } else if (v.button(c, "", "发送", "Enter", true) or input.submitted) {
        s.send(w, c);
    }
}
