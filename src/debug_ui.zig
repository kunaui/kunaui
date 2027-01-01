const std = @import("std");
const ui = @import("nanoui").ui;
const W = @import("workspace.zig").Workspace;
const C = ui.Context;
const v = @import("style.zig");
const A = @import("commands.zig").Action;
const debug = @import("debug_session.zig");
const Session = debug.Session;
const windows = @import("builtin").os.tag == .windows;

pub fn available(w: *const W, action: A) bool {
    const s = &w.debugger;
    if (action == .debugger) return w.inventory != null and w.loading != .functions;
    if (s.due != null) return false;
    return switch (action) {
        .debug_resume, .debug_into, .debug_over, .debug_out => s.phase == .stopped,
        .debug_break => s.phase == .stopped and (w.current.kind == .assembly or w.current.kind == .graph or w.current.kind == .pseudocode) and w.page() != null,
        .debug_pause => s.phase == .running,
        .debug_detach => s.online(),
        else => false,
    };
}

pub fn execute(w: *W, c: *C, action: A) void {
    if (c.input.repeat or !available(w, action)) return;
    switch (action) {
        .debugger => w.openDialog(.debugger),
        .debug_resume => w.debugger.send(c, "resume", null),
        .debug_into => w.debugger.send(c, "into", null),
        .debug_over => w.debugger.send(c, "over", null),
        .debug_out => w.debugger.send(c, "out", null),
        .debug_pause => w.debugger.send(c, "pause", null),
        .debug_break => w.debugger.send(c, "toggle", w.selected_address),
        .debug_detach => w.debugger.send(c, "detach", null),
        else => unreachable,
    }
}

fn badge(s: *const Session, c: *C) void {
    const color = switch (s.phase) {
        .failed => v.red,
        .connecting, .stopped => v.gold,
        .running => v.mint,
        else => v.muted,
    };
    const title: []const u8 = switch (s.phase) {
        .idle => "未连接",
        .connecting => "正在连接",
        .stopped => "已暂停",
        .running => "运行中",
        .failed => "连接失败",
        .closed => "已断开",
    };
    const tag = ui.div(c).row().h(23).px(8).gap(6).itemsCenter().rounded(6).bg(color.alpha(0.10));
    defer tag.end();
    ui.div(c).size(6, 6).roundedFull().bg(color).end();
    v.text(c, title, 12, color);
}

fn controls(w: *W, c: *C, width: f32) void {
    const s = &w.debugger;
    const running = s.phase == .running;
    const actions = [_]A{ if (running) .debug_pause else .debug_resume, .debug_into, .debug_over, .debug_out, .debug_break, .debug_detach };
    const labels = [_][]const u8{ if (running) "暂停" else "继续", "步入", "步过", "步出", if (s.hasBreakpoint(w.selected_address)) "删断点" else "断点", "分离" };
    for (actions, labels) |a, name| {
        ui.key(c, @tagName(a));
        const enabled = available(w, a);
        const color = if (!enabled) v.faint else if (a == .debug_resume) v.mint else if (a == .debug_detach) v.red else v.ink;
        const box = ui.div(c).row().h(28).px(if (width < 300) 4 else if (width < 500) 7 else 10).gap(7).itemsCenter().bg(v.elevated).rounded(6).hover(if (enabled) v.hover else v.elevated).control().tooltip(w.keys.tip(c, w.keys.get(a).title, a), .{});
        defer box.end();
        v.text(c, name, 12, color);
        c.addA11y(box.index, .button, name, w.keys.hint(a), false, enabled);
        if (width >= 710) v.mono(c, w.keys.hint(a), 11, v.faint);
        if (enabled and box.clicked()) execute(w, c, a);
    }
}

// 关闭检查器后保留会话操作条。
pub fn strip(w: *W, c: *C) void {
    const s = &w.debugger;
    if (s.link == null and s.phase != .failed) return;
    const bar = ui.div(c).row().wFull().h(39).px(10).gap(7).itemsCenter().bg(v.panel).clip();
    defer bar.end();
    const title = ui.div(c).row().gap(8).itemsCenter().px(6).h(30).rounded(5).hover(v.hover).control().tooltip(w.keys.tip(c, "查看远程调试会话", .debugger), .{});
    v.mono(c, "LLDB", 13, v.mint);
    badge(s, c);
    if (title.clicked()) w.openDialog(.debugger);
    title.end();
    if (s.status.text().len > 0 and (c.size.w > 700 or !s.online())) {
        const msg = ui.div(c).row().w(0).grow().clip().tooltip(s.status.text(), .{});
        v.text(c, s.status.text(), 12, v.red);
        msg.end();
    } else {
        if (s.pc()) |va| if (c.size.w >= 580) {
            const pc = ui.div(c).row().h(26).px(6).itemsCenter().hover(v.hover).control();
            v.mono(c, c.print("PC  0x{x}", .{va}), 12, v.gold);
            if (pc.clicked()) w.openAt(va, .assembly);
            pc.end();
        };
        v.space(c);
    }
    if (s.online() and c.size.w >= 510) controls(w, c, c.size.w - 300) else if (s.phase == .failed) {
        if (v.tool(c, "xmark", "隐藏连接错误", true)) s.phase = .idle;
    } else if (v.button(c, "", "调试详情", "", false)) w.openDialog(.debugger);
}

fn setup(w: *W, c: *C, narrow: bool) void {
    const s = &w.debugger;
    const waiting = s.phase == .connecting;
    const remote = s.request_kind == .remote or s.request_kind == .reconnect;
    if (s.target_path.text().len == 0) s.target_path.set(w.inventory.?.request.path);
    const body = ui.div(c).column().wFull().grow().gap(10).scrollY();
    defer body.end();
    const card = ui.div(c).column().wFull().bg(v.bg).rounded(10).p(15).gap(11);
    const top = ui.div(c).row().wFull().itemsCenter().gap(9);
    v.mono(c, if (remote) "LLDB  /  gdb-remote" else if (windows) "Windows  /  LLDB" else "本地  /  LLDB", 14, v.mint);
    v.space(c);
    badge(s, c);
    top.end();
    v.text(c, std.fs.path.basename(s.target_path.text()), 14, v.ink);
    v.rule(c);
    if (!waiting) {
        const kinds = [_]debug.RequestKind{ .remote, .launch, .attach, .reconnect };
        const titles = [_][]const u8{ "远程连接", "启动进程", "附加 PID", "重新连接" };
        const columns: usize = if (narrow) 2 else 4;
        for (0..kinds.len / columns) |i| {
            const modes = ui.div(c).row().wFull().gap(6);
            defer modes.end();
            for (i * columns..(i + 1) * columns) |j| {
                if (v.button(c, "", titles[j], "", s.request_kind == kinds[j]) and s.request_kind != kinds[j]) {
                    s.request_kind = kinds[j];
                    s.status.clear();
                }
            }
        }
        const target = ui.div(c).column().wFull().gap(7);
        v.text(c, "目标文件路径", 12, v.muted);
        const path = ui.textField(c, &s.target_path, .{ .width = .fill, .mono = true, .size = 14, .select_all_on_focus = true });
        target.end();
        if (path.changed) s.status.clear();
        var submitted = path.submitted;
        if (s.request_kind == .launch) {
            const args = ui.div(c).column().wFull().gap(7);
            v.text(c, if (windows) "启动参数（含空格的参数请用双引号）" else "启动参数（可选，空格分隔）", 12, v.muted);
            const field = ui.textField(c, &s.arguments, .{ .width = .fill, .mono = true, .size = 14, .select_all_on_focus = true });
            args.end();
            if (field.changed) s.status.clear();
            const cwd = ui.div(c).column().wFull().gap(7);
            v.text(c, "工作目录（可选）", 12, v.muted);
            const dir = ui.textField(c, &s.working_directory, .{ .width = .fill, .mono = true, .size = 14, .select_all_on_focus = true });
            cwd.end();
            if (dir.changed) s.status.clear();
            submitted = submitted or field.submitted or dir.submitted;
        } else if (s.request_kind == .attach) {
            const field = ui.div(c).column().wFull().gap(7);
            v.text(c, "进程 PID", 12, v.muted);
            const pid = ui.textField(c, &s.pid, .{ .width = .fill, .mono = true, .size = 14, .select_all_on_focus = true });
            field.end();
            if (pid.changed) s.status.clear();
            submitted = submitted or pid.submitted;
        } else {
            const line = ui.div(c).row().wFull().gap(10);
            const host = ui.div(c).column().w(0).grow().gap(7);
            v.text(c, "主机地址", 12, v.muted);
            const h = ui.textField(c, &s.host, .{ .width = .fill, .mono = true, .size = 14, .select_all_on_focus = true });
            host.end();
            const port = ui.div(c).column().w(if (narrow) 86 else 122).gap(7);
            v.text(c, "端口", 12, v.muted);
            const p = ui.textField(c, &s.port, .{ .width = .fill, .mono = true, .size = 14, .select_all_on_focus = true });
            port.end();
            line.end();
            if (h.changed or p.changed) s.status.clear();
            submitted = submitted or h.submitted or p.submitted;
        }
        const row = ui.div(c).row().wFull().itemsCenter().gap(8);
        if (remote and v.button(c, "", "本地转发", "", false)) s.host.set("127.0.0.1");
        v.space(c);
        const action = switch (s.request_kind) {
            .remote, .reconnect => "连接设备",
            .launch => "启动调试",
            .attach => "附加进程",
        };
        if (!w.offline and (v.button(c, "", action, if (narrow) "" else "Enter", true) or submitted)) {
            c.focusId(0);
            s.connect(w, c);
        }
        row.end();
    } else {
        v.mono(c, switch (s.request_kind) {
            .remote, .reconnect => c.print("{s}  ·  {s}", .{ s.host.text(), s.port.text() }),
            .launch => "正在启动调试目标",
            .attach => c.print("正在附加 PID {s}", .{s.pid.text()}),
        }, 14, v.gold);
        if (v.button(c, "", "取消连接", "", false)) s.send(c, "detach", null);
    }
    card.end();
    if (w.offline or s.status.text().len != 0) ui.text(c, if (w.offline) "请先重新关联本地二进制文件。" else s.status.text(), .{ .size = 13, .color = v.red, .wrap = true });
    v.text(c, if (remote) "连接前准备" else "本地调试", 14, v.ink);
    ui.text(c, switch (s.request_kind) {
        .remote, .reconnect => "在设备上用 debugserver 或 lldb-server gdbserver 附加到已授权调试的进程。打开同一版本的本地文件，填写设备地址或本地转发端口。",
        .launch => "仅启动可信的本地可执行文件。程序会在入口暂停，设置断点后按继续运行。",
        .attach => "请填写已获调试授权的进程 PID，并确认目标文件与正在运行的程序一致。",
    }, .{ .size = 13, .color = v.muted, .wrap = true });
    if (remote) ui.text(c, "调试协议没有加密或身份验证。建议使用本地转发，避免向公网开放端口。", .{ .size = 13, .color = v.gold, .wrap = true });
    ui.text(c, if (windows) "需要 Python 3.8+ 和匹配的 LLDB Python 模块。可用 KUNA_PYTHON 指定 python.exe，KUNA_LLDB_PYTHON 指定模块目录。" else if (@import("builtin").os.tag == .macos) "需要 Python 3 和 LLDB Python 模块。Finder 启动时会检查 /usr/bin、Homebrew 和 Xcode LLDB，也可用绝对路径 KUNA_PYTHON、KUNA_LLDB_PYTHON 指定工具。" else "需要 Python 3 和 LLDB Python 模块", .{ .size = 12, .color = v.faint, .wrap = true });
}

fn watchesChanged(w: *W) void {
    w.saved = false;
    w.book.dirty = true;
    w.recovery.changed();
    w.debugger.watch_error = "";
}

fn addWatch(w: *W) void {
    const s = &w.debugger;
    s.watches.add(s.watch_input.text()) catch |err| {
        s.watch_error = switch (err) {
            error.DuplicateWatch => "已观察此地址",
            error.TooManyWatches => "最多观察 16 个地址",
            error.WatchExpressionTooLong => "地址过长",
            error.InvalidWatchExpression => "请输入地址或寄存器加减偏移",
        };
        return;
    };
    s.watch_input.clear();
    watchesChanged(w);
}

fn memoryPanel(w: *W, c: *C, width: f32) void {
    const s = &w.debugger;
    const input = ui.div(c).row().wFull().itemsCenter().gap(8);
    const field = ui.textField(c, &s.watch_input, .{ .width = .fill, .label = "内存地址", .placeholder = "0x1000 或 $sp+0x10", .mono = true, .size = 13 });
    if (field.changed) s.watch_error = "";
    if (v.button(c, "", "添加观察", "", true) or field.submitted) addWatch(w);
    input.end();
    if (s.watch_error.len > 0) {
        v.text(c, s.watch_error, 12, v.red);
    } else {
        v.text(c, "暂停时读取 16 字节，单步后自动刷新", 12, v.muted);
    }
    const scroll = ui.div(c).column().wFull().grow().gap(6).scrollY();
    defer scroll.end();
    var remove: ?usize = null;
    for (0..s.watches.len) |i| {
        ui.keyInt(c, i);
        const row = ui.div(c).column().wFull().p(8).gap(5).bg(v.bg).rounded(6);
        defer row.end();
        const reading = s.reading(i);
        const line = ui.div(c).row().wFull().itemsCenter().gap(6);
        const text = s.watches.expression(i);
        const name = ui.div(c).row().w(0).grow().clip().tooltip(text, .{});
        v.mono(c, text, 13, v.blue);
        name.end();
        if (reading) |r| if (r.address) |addr| {
            v.mono(c, c.print("0x{x}", .{addr}), 12, v.muted);
        };
        if (v.discardButton(c, "移除")) remove = i;
        line.end();
        const value = reading orelse {
            v.text(c, if (s.phase == .running) "等待暂停" else "读取中", 12, v.faint);
            continue;
        };
        if (value.message.len != 0) {
            ui.text(c, value.message, .{ .size = 12, .color = v.red, .wrap = true });
            continue;
        }
        const bytes = ui.div(c).column().wFull().gap(3).hover(v.hover).control().tooltip("复制字节", .{});
        if (width < 410 and value.value.len == 47) {
            v.mono(c, value.value[0..23], 12, v.ink);
            v.mono(c, value.value[24..], 12, v.ink);
        } else v.mono(c, value.value, 12, v.ink);
        if (bytes.clicked()) c.clipboard.write(c.clipboard.ctx, value.value);
        bytes.end();
    }
    if (remove) |index| {
        s.watches.remove(index);
        watchesChanged(w);
    }
}

fn inspect(w: *W, c: *C, width: f32) void {
    const s = &w.debugger;
    const data = s.data;
    const head = ui.div(c).row().wFull().itemsCenter().gap(9).clip();
    badge(s, c);
    v.mono(c, c.print("PID {d}", .{data.pid}), 12, v.ink);
    if (width >= 570) v.mono(c, c.print("{s}:{s}", .{ s.host.text(), s.port.text() }), 12, v.muted);
    v.space(c);
    if (v.button(c, "", if (s.follow) "跟随 PC" else "独立浏览", "", false)) {
        s.follow = !s.follow;
        s.seek = if (s.follow) s.pc() else null;
    }
    head.end();
    const bar = ui.div(c).row().wFull().gap(6).itemsCenter();
    controls(w, c, width);
    bar.end();
    if (s.status.text().len > 0) ui.text(c, s.status.text(), .{ .color = v.red, .size = 13, .wrap = true });
    const tabs = ui.div(c).row().wFull().gap(5);
    inline for (.{ .stack, .threads, .registers, .breaks, .memory }, .{ "调用栈", "线程", "寄存器", "断点列表", "内存" }) |section, title| {
        const active = s.section == section;
        const tab = ui.div(c).row().h(30).px(if (width < 300) 4 else if (width < 480) 8 else 13).itemsCenter().rounded(6).bg(if (active) v.selected else v.panel).hover(v.hover).control();
        v.text(c, title, 13, if (active) v.mint else v.muted);
        c.addA11y(tab.index, .button, title, if (active) "已选择" else "", false, true);
        if (tab.clicked()) s.section = section;
        tab.end();
    }
    tabs.end();
    if (data.frames.len > 0 and (s.section == .registers or s.section == .memory)) {
        v.text(c, c.print("栈帧 #{d}", .{data.frame}), 13, v.gold);
    } else if (data.reason.len != 0) v.text(c, data.reason, 13, v.gold);
    ui.key(c, @tagName(s.section));
    const count = switch (s.section) {
        .stack => data.frames.len,
        .threads => data.threads.len,
        .registers => data.registers.len,
        .breaks => data.breaks.len,
        .memory => return memoryPanel(w, c, width),
    };
    const area = ui.div(c).column().wFull().grow().rounded(8).bg(v.bg).clip();
    defer area.end();
    if (count == 0) {
        const empty = ui.div(c).sizeFull().center();
        v.text(c, if (s.phase == .running) "暂停后查看线程与寄存器" else if (s.section == .breaks) "在反汇编视图用 Shift+F2 切换断点" else "没有可用记录", 13, v.muted);
        empty.end();
        return;
    }
    const row_height: f32 = if (s.section == .stack) 54 else 36;
    var rows = ui.list(c, .{ .count = count, .row_height = row_height });
    defer rows.end();
    while (rows.next()) |i| {
        ui.keyInt(c, i);
        const selected = (s.section == .stack and i == data.frame) or (s.section == .threads and data.threads[i].id == data.tid);
        const line = ui.div(c).row().wFull().h(row_height).px(10).gap(8).itemsCenter().bg(if (selected) v.selected else v.bg).hover(v.hover).control();
        defer line.end();
        switch (s.section) {
            .stack => {
                const f = data.frames[i];
                v.mono(c, c.print("#{d}", .{i}), 12, v.faint);
                const col = ui.div(c).column().w(0).grow().gap(4).clip().control();
                v.text(c, if (f.name.len != 0) f.name else f.module, 13, if (f.va != null) v.mint else v.ink);
                v.mono(c, if (f.va) |va| c.print("0x{x}  →  0x{x}", .{ f.pc, va }) else c.print("0x{x}  {s}", .{ f.pc, f.module }), 11, v.muted);
                col.end();
                if (v.button(c, "", if (selected) "当前帧" else "选帧", "", false) and s.due == null) {
                    if (!selected) s.send(c, "frame", i);
                    s.section = .registers;
                    return;
                }
                if (col.clicked()) {
                    if (f.va) |va| {
                        w.dismiss(c);
                        s.seek = null;
                        w.openAt(va, .assembly);
                    } else c.clipboard.write(c.clipboard.ctx, c.print("0x{x}", .{f.pc}));
                }
            },
            .threads => {
                const thread = data.threads[i];
                v.mono(c, c.print("0x{x}", .{thread.id}), 13, if (selected) v.mint else v.ink);
                v.text(c, thread.name, 13, v.muted);
                if (line.clicked()) s.send(c, "thread", thread.id);
            },
            .registers => {
                const reg = data.registers[i];
                v.mono(c, reg.name, 13, v.blue);
                v.mono(c, reg.value, 13, v.ink);
                if (line.clicked()) c.clipboard.write(c.clipboard.ctx, reg.value);
            },
            .breaks => {
                const address = data.breaks[i];
                const enabled = s.marked(address);
                const jump = ui.div(c).row().w(0).grow().hFull().itemsCenter().control().clip();
                v.mono(c, c.print("0x{x}", .{address}), 13, if (enabled) v.red else v.muted);
                jump.end();
                if (jump.clicked()) {
                    w.dismiss(c);
                    s.seek = null;
                    w.openAt(address, .assembly);
                }
                if (s.phase == .stopped and s.due == null) {
                    if (v.button(c, "", if (enabled) "禁用" else "启用", "", false)) s.send(c, if (enabled) "disable" else "enable", address);
                    if (v.discardButton(c, "删除")) s.send(c, "delete", address);
                } else v.text(c, if (enabled) "已启用" else "已禁用", 12, v.muted);
            },
            .memory => unreachable,
        }
    }
}

pub fn view(w: *W, c: *C) void {
    if (!debug.supported) return v.text(c, "LLDB 调试仅支持 Windows、Linux 和 macOS。", 14, v.muted);
    const width = @min(760, c.size.w - 30) - 36;
    if (w.debugger.online()) return inspect(w, c, width);
    setup(w, c, width < 480);
}
